import ABIBridgeCore
import Foundation

extension SwiftGenericDeclaration {
    /// The declaration a symbol defines or reaches, its accessor, and the
    /// protocol that declares it as a requirement.
    ///
    /// A requirement is reached through the protocol's dispatch thunk or a
    /// conformance's witness thunk. Both take the requirement's convention,
    /// which passes Self's metadata and witness table after the arguments.
    static func callable(
        in syntax: SwiftSyntax
    ) throws -> (
        declaration: SwiftSyntax.Node, accessor: String?, protocolRequirement: SwiftSyntax.Node?
    ) {
        var entry = syntax.root
        while ["Global", "Static", "DispatchThunk", "ProtocolWitness"].contains(entry.kind) {
            let children = entry.children()
            // A witness names its conformance before the requirement it serves.
            guard let child = entry.kind == "ProtocolWitness" ? children.last : children.first
            else { return (entry, nil, nil) }
            entry = child
        }
        var accessor: String?
        if ["Getter", "Setter"].contains(entry.kind) {
            accessor = entry.kind
            entry = try entry.requiredChild()
        }
        let owner = entry.children().first
        return (entry, accessor, owner?.kind == "Protocol" ? owner : nil)
    }

    init(
        linkageName: String,
        enclosing context: SwiftGenericTypeContext? = nil,
        declaredSignature: SwiftDeclaredSignature? = nil,
        caller: SwiftFunctionSignature? = nil
    ) throws {
        let (declaration, accessor, protocolRequirement) = try Self.callable(
            in: SwiftSyntax(symbol: linkageName)
        )
        // Protocol members omit Self from the function's generic signature.
        // Member parameters start at the depth after that implicit parameter.
        let protocolName = try
            (protocolRequirement
            ?? declaration.child(kind: "Extension")?.child(kind: "Protocol"))?.name()
        let context = protocolName == nil ? context : nil
        protocolSelf = protocolName.map { _ in .named("A", []) }
        dispatchProtocol = try protocolRequirement?.name()
        // A nominal ~Copyable parameter may have a Copyable-only member.
        // Swift emits that member with the default requirement; members that
        // preserve suppression encode it in their own generic context.
        var requirements = context?.requirements.filter {
            if case .invertedProtocols = $0 { return false }
            return true
        } ?? []
        var implicitRequirements = context?.requirements ?? []
        func collectContext(_ node: SwiftSyntax.Node) throws {
            for child in node.children() {
                if child.kind == "DependentGenericSignature" {
                    requirements += try Self.requirements(child)
                } else if child.kind != "Type" {
                    try collectContext(child)
                }
            }
        }
        guard ["Function", "Allocator", "Constructor", "Variable", "Subscript"].contains(declaration.kind),
              let type = declaration.child(kind: "Type") else {
            throw ABIResolutionError.unsupportedDeclaration("The Swift symbol does not describe a callable declaration: " + linkageName)
        }
        for child in declaration.children() where child.kind != "Type" { try collectContext(child) }
        var value = try type.requiredChild()
        var parameters =
            protocolName == nil ? context?.parameters ?? [] : [.init(name: "A", isPack: false)]
        if value.kind == "DependentGenericType" {
            let signature = try value.requiredChild(kind: "DependentGenericSignature")
            requirements += try Self.requirements(signature)
            let firstDepth = (parameters.map { Int($0.name.drop(while: { $0.isLetter })) ?? 0 }.max() ?? -1) + 1
            let packs = try Set(signature.children().filter { $0.kind == "DependentGenericParamPackMarker" }
                .map { try SwiftFormalType($0.requiredChild()).spelling })
            let counts = signature.children().filter { $0.kind == "DependentGenericParamCount" }
            for (offset, count) in counts.enumerated() {
                for index in 0..<Int(count.index!) {
                    let name = SwiftFormalType.parameterName(depth: firstDepth + offset, index: index)
                    parameters.append(.init(name: name, isPack: packs.contains(name)))
                }
            }
            value = try value.requiredChild(kind: "Type").requiredChild()
        }
        if let protocolName, let protocolSelf {
            let requirement = Requirement.conformance(protocolSelf, protocolName)
            if !requirements.contains(requirement) {
                requirements.append(requirement)
                implicitRequirements.append(requirement)
            }
        }
        self.parameters = parameters
        consumesArguments = accessor == "Setter" || ["Allocator", "Constructor"].contains(declaration.kind)
        self.requirements = requirements.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        if let accessor {
            let property: SwiftFormalType
            let indices: [SwiftFormalType]
            let type = try SwiftFormalType(value)
            if declaration.kind == "Subscript" {
                guard case .function(let parameters, let element, _, let attributes) = type else {
                    throw ABIResolutionError.unsupportedDeclaration(
                        "The Swift subscript is missing its function type."
                    )
                }
                indices = attributes.loweredParameters(parameters)
                property = element
            } else {
                indices = []
                property = type
            }
            // Subscripts encode an index-to-element function; a function-valued
            // property still has no indices. Setters receive newValue first.
            arguments = accessor == "Setter" ? [property] + indices : indices
            result = accessor == "Setter" ? .tuple([]) : property
            if accessor == "Getter" {
                if let getterSignature = declaredSignature?.function {
                    guard
                        case .function(let parameters, _, let failure, let attributes) =
                            getterSignature,
                        declaration.kind == "Subscript" || parameters.isEmpty
                    else {
                        throw ABIResolutionError.signatureMismatch(.init(expected: "A zero-argument declared getter signature", found: [getterSignature.spelling]))
                    }
                    self.failure = failure
                    self.isAsync = attributes.isAsync
                } else if let caller, caller.failure != Never.self {
                    // Without generic parameters, the error type cannot
                    // depend on them, so the caller's error type applies.
                    guard parameters.isEmpty else {
                        throw ABIResolutionError.unsupportedDeclaration("A throwing generic getter requires declaredAs: with its source function type; its symbol does not encode the formal error type.")
                    }
                    failure = try SwiftFormalType(swiftNativeTypeName(caller.failure))
                    isAsync = caller.isAsync
                } else {
                    failure = nil
                    isAsync = caller?.isAsync ?? false
                }
            } else {
                failure = nil
                isAsync = false
            }
        } else {
            guard case .function(let arguments, let result, let failure, let attributes) = try SwiftFormalType(value) else {
                throw ABIResolutionError.unsupportedDeclaration("The Swift declaration is missing its function type.")
            }
            self.arguments = attributes.loweredParameters(arguments)
            self.result = result
            self.failure = failure
            self.isAsync = attributes.isAsync
        }
        self.implicitRequirements = implicitRequirements
        if case .function(_, _, _, let attributes) = declaredSignature?.function {
            borrowedInputs = attributes.borrowedInputs
        }
        abiRequirements = try declaredSignature?.requirements(for: self)
        if let abiRequirements {
            self.requirements += abiRequirements.filter { !self.requirements.contains($0) }
        }
    }

    static func requirements(_ signature: SwiftSyntax.Node) throws -> [Requirement] {
        try signature.children().compactMap { node in
            switch node.kind {
            case "DependentGenericConformanceRequirement":
                let children = node.children()
                let subject = try SwiftFormalType(children[0])
                let constraint = try SwiftFormalType(children[1])
                let target = try children[1].requiredChild()
                if ["Class", "BoundGenericClass"].contains(target.kind) { return .superclass(subject, constraint) }
                return .conformance(subject, constraint.spelling)
            case "DependentGenericSameTypeRequirement", "DependentGenericSameShapeRequirement":
                let children = node.children()
                let left = try SwiftFormalType(children[0]), right = try SwiftFormalType(children[1])
                return node.kind == "DependentGenericSameTypeRequirement" ? .sameType(left, right) : .sameShape(left, right)
            case "DependentGenericLayoutRequirement":
                let children = node.children()
                guard children[1].text() == "C" else {
                    throw ABIResolutionError.unsupportedDeclaration("The Swift generic layout requirement is not a class constraint.")
                }
                return .conformance(try SwiftFormalType(children[0]), "Swift.AnyObject")
            case "DependentGenericInverseConformanceRequirement":
                let children = node.children()
                guard let index = children[1].index, index < 16 else {
                    throw ABIResolutionError.unsupportedDeclaration("Unknown Swift invertible protocol.")
                }
                return .invertedProtocols(try SwiftFormalType(children[0]), 1 << UInt16(index))
            case "DependentGenericParamCount", "DependentGenericParamPackMarker":
                return nil
            default:
                throw ABIResolutionError.unsupportedDeclaration("Cannot decode the Swift " + node.kind + " requirement.")
            }
        }
    }
}

extension SwiftFormalType {
    static func parameterName(depth: Int, index: Int) -> String {
        var position = index, name = ""
        repeat {
            name.append(Character(UnicodeScalar(65 + position % 26)!))
            position /= 26
        } while position != 0
        if depth != 0 { name += String(depth) }
        return name
    }

    init(_ node: SwiftSyntax.Node) throws {
        let children = node.children()
        switch node.kind {
        case "Type", "ArgumentTuple", "ReturnType", "TupleElement", "PackElement", "DynamicSelf":
            self = try Self(node.requiredChild(kind: "Type", fallingBackToFirst: true))
        case "ConstrainedExistential":
            let composition = try children[0].requiredChild()
            let superclass: Self?
            let base: String
            if composition.kind == "ProtocolListWithClass" {
                superclass = try Self(composition.requiredChild(kind: "Type"))
                base = try composition.requiredChild(kind: "ProtocolList").name()
            } else {
                superclass = nil
                base = try children[0].name()
            }
            let requirements = try children[1].children().map { requirement -> ExistentialConstraint in
                guard requirement.kind == "DependentGenericSameTypeRequirement" else {
                    throw ABIResolutionError.unsupportedDeclaration("Unknown constrained existential requirement: " + requirement.kind)
                }
                let parts = requirement.children()
                func subject(_ part: SwiftSyntax.Node) throws -> String {
                    // A substituted associated-type path can reuse an outer
                    // parameter node. This requirement's subject still names
                    // the existential's Self, not that outer generic argument.
                    if part.kind == "ConstrainedExistentialSelf" || part.kind == "DependentGenericParamType" { return "Self" }
                    if part.kind == "DependentMemberType" {
                        let nodes = part.children()
                        let reference = nodes[1]
                        let qualifier = try reference.child(kind: "Type").map { try $0.name() + "." } ?? ""
                        return try subject(nodes[0]) + "." + qualifier + reference.requiredChild(kind: "Identifier").requiredText()
                    }
                    return try subject(part.requiredChild())
                }
                return .init(subject: try subject(parts[0]), value: try Self(parts[1]))
            }
            self = .constrainedExistential(base: "any " + base, superclass: superclass, constraints: requirements, shape: try node.constrainedExistentialShapeName())
        case "OpaqueReturnType":
            self = .opaqueResult(index: node.child(kind: "OpaqueReturnTypeIndex")?.index.map { Int($0) + 1 } ?? 0)
        case "DependentGenericParamType":
            self = .named(Self.parameterName(depth: Int(children[0].index!), index: Int(children[1].index!)), [])
        case "DependentMemberType":
            let base = try Self(children[0])
            let member = try children[1].requiredChild(kind: "Identifier").requiredText()
            let qualifier = try children[1].children().first {
                $0.kind == "Protocol" || $0.kind == "ProtocolSymbolicReference"
            }.map { try Self($0).spelling }
            self = .associated(base, member, protocolName: qualifier)
        case "Structure", "Enum", "Class", "Protocol", "TypeAlias":
            let nameNode = children[1]
            guard nameNode.kind != "LocalDeclName" else {
                // A function-local type has no qualified name for metadata
                // lookup, so only a host representation can lower it.
                self = .nominal(try node.name(), [])
                break
            }
            let name = try nameNode.kind == "Identifier" ? nameNode.requiredText() : nameNode.name()
            var context = children[0]
            let extensionModule: String?
            if context.kind == "Extension" {
                extensionModule = try context.children()[0].requiredText()
                context = context.children()[1]
            } else {
                extensionModule = nil
            }
            if context.kind == "Module" {
                let module = try context.requiredText()
                self = node.kind == "Class" && module == "__C"
                    ? .objectiveCClass(module + "." + name) : .nominal(module + "." + name, [])
            } else {
                self = .nested(try Self(context), name, [], extensionModule: extensionModule)
            }
        case "BoundGenericStructure", "BoundGenericEnum", "BoundGenericClass", "BoundGenericTypeAlias", "BoundGenericOtherNominalType":
            let base = try Self(children[0])
            let arguments = try children[1].children().map(Self.init)
            switch base {
            case .reference(let descriptor, _): self = .reference(descriptor, arguments)
            case .nominal(let name, _): self = .nominal(name, arguments)
            case .nested(let parent, let name, _, let module):
                self = .nested(parent, name, arguments, extensionModule: module)
            // Objective-C lightweight generics share their unspecialized runtime class.
            case .objectiveCClass: self = base
            default: throw ABIResolutionError.unsupportedDeclaration("The bound Swift nominal type has no declaration.")
            }
        case "TypeSymbolicReference":
            self = .reference(
                try RuntimeNominalDescriptor(
                    address: UnsafeRawPointer(bitPattern: UInt(node.index!))!
                ),
                []
            )
        case "ProtocolSymbolicReference":
            let descriptor = try SwiftProtocolDescriptor(address: UnsafeRawPointer(bitPattern: UInt(node.index!))!)
            self = .nominal(try descriptor.name(), [])
        case "Tuple":
            let labels = children.map { $0.child(kind: "TupleElementName")?.text() ?? "" }
            self = .tuple(try children.map(Self.init), labels: labels.contains(where: { !$0.isEmpty }) ? labels : nil)
        case "PackExpansion":
            self = .pack(try Self(children[0]), shape: try Self(children[1]))
        case "Pack":
            self = .packValue(try children.map(Self.init))
        case "Metatype":
            self = .metatype(try Self(node.requiredChild(kind: "Type", fallingBackToFirst: true)))
        case "ExistentialMetatype":
            self = .existentialMetatype(try Self(node.requiredChild(kind: "Type", fallingBackToFirst: true)))
        case "InOut": self = .inoutValue(try Self(node.requiredChild()))
        case "Shared": self = .borrowing(try Self(node.requiredChild()))
        case "Owned": self = .consuming(try Self(node.requiredChild()))
        case "CFunctionPointer", "ObjCBlock", "EscapingObjCBlock":
            let input = try Self(node.requiredChild(kind: "ArgumentTuple"))
            let arguments: [Self]
            if case .tuple(let elements, _) = input { arguments = elements } else { arguments = [input] }
            self = .foreignFunction(node.kind == "CFunctionPointer" ? .c : .block,
                arguments, try Self(node.requiredChild(kind: "ReturnType")))
        case "FunctionType", "NoEscapeFunctionType", "UncurriedFunctionType", "AutoClosureType", "EscapingAutoClosureType":
            let input = try node.requiredChild(kind: "ArgumentTuple").requiredChild(kind: "Type", fallingBackToFirst: true).requiredChild()
            let parameters = try (input.kind == "Tuple" ? input.children() : [input]).map(Self.functionParameter)
            let failure: Self?
            if let typed = node.child(kind: "TypedThrowsAnnotation") {
                failure = try Self(typed.requiredChild())
            } else {
                failure = node.child(kind: "ThrowsAnnotation") == nil ? nil : .nominal("Swift.Error", [])
            }
            var attributes = SwiftFunctionAttributes(isAsync: node.child(kind: "AsyncAnnotation") != nil,
                isEscaping: !["NoEscapeFunctionType", "AutoClosureType"].contains(node.kind),
                isSendable: node.child(kind: "ConcurrentFunctionType") != nil,
                hasSendingResult: node.child(kind: "SendingResultFunctionType") != nil,
                parameterFlags: parameters.map(\.flags))
            if attributes.parameterFlags.allSatisfy({ $0 == 0 }) { attributes.parameterFlags = [] }
            if node.child(kind: "IsolatedAnyFunctionType") != nil { attributes.isolation = .isolatedAny }
            if node.child(kind: "NonIsolatedCallerFunctionType") != nil { attributes.isolation = .caller }
            if let actor = node.child(kind: "GlobalActorFunctionType") {
                attributes.globalActor = try Self(actor.requiredChild())
            }
            if let differentiable = node.child(kind: "DifferentiableFunctionType") {
                switch differentiable.index {
                case 102: attributes.differentiability = .forward
                case 114: attributes.differentiability = .reverse
                case 100: attributes.differentiability = .normal
                case 108: attributes.differentiability = .linear
                default: throw ABIResolutionError.metadataUnavailable("Unknown Swift function differentiability.")
                }
            }
            self = .function(parameters.map(\.type), try Self(node.requiredChild(kind: "ReturnType")),
                failure: failure, attributes: attributes)
        case "ProtocolListWithClass":
            self = .constrainedExistential(
                base: "any " + (try node.requiredChild(kind: "ProtocolList").name()),
                superclass: try Self(node.requiredChild(kind: "Type")),
                constraints: [],
                shape: nil
            )
        case "ProtocolList", "ProtocolListWithAnyObject":
            self = .constrainedExistential(
                base: "any " + (try node.name()),
                superclass: nil,
                constraints: [],
                shape: nil
            )
        case "BuiltinTypeName":
            self = .nominal(try node.name(), [])
        case "SugaredOptional": self = .nominal("Swift.Optional", [try Self(node.requiredChild())])
        case "SugaredArray": self = .nominal("Swift.Array", [try Self(node.requiredChild())])
        case "SugaredDictionary": self = .nominal("Swift.Dictionary", try children.map(Self.init))
        default:
            throw ABIResolutionError.unsupportedDeclaration("Cannot decode the Swift " + node.kind + " formal type.")
        }
    }

    private static func functionParameter(_ node: SwiftSyntax.Node) throws -> (type: Self, flags: UInt32) {
        var value = node, flags: UInt32 = 0
        while ["Type", "TupleElement", "Sending", "Isolated", "NoDerivative"].contains(value.kind) {
            switch value.kind {
            case "TupleElement": if value.child(kind: "VariadicMarker") != nil { flags |= 0x80 }
            case "Sending": flags |= 0x800
            case "Isolated": flags |= 0x400
            case "NoDerivative": flags |= 0x200
            default: break
            }
            value = try value.requiredChild(kind: "Type", fallingBackToFirst: true)
        }
        if ["AutoClosureType", "EscapingAutoClosureType"].contains(value.kind) { flags |= 0x100 }
        return (try Self(value), flags)
    }

    /// The wrapped type of `Swift.Optional<Wrapped>`.
    var optionalWrapped: Self? {
        if case .named("Swift.Optional", let arguments) = self, arguments.count == 1 {
            return arguments[0]
        }
        guard let (name, arguments) = nominalDeclaration, name == "Swift.Optional",
            arguments.count == 1
        else { return nil }
        return arguments[0]
    }

    var nominalDeclaration: (name: String, arguments: [Self])? {
        switch self {
        case .nominal(let name, let arguments): return (name, arguments)
        case .reference(let descriptor, let arguments): return (descriptor.name, arguments)
        case .objectiveCClass(let name): return (name, [])
        case .nested(let parent, let name, let arguments, let module):
            guard let context = parent.nominalDeclaration else { return nil }
            return (
                (module.map { "(extension in " + $0 + "):" } ?? "") + context.name + "." + name,
                context.arguments + arguments
            )
        default: return nil
        }
    }
}

extension SwiftSyntax.Node {
    func requiredChild(kind: String? = nil, fallingBackToFirst: Bool = false) throws -> Self {
        if let kind, let child = child(kind: kind) { return child }
        if (kind == nil || fallingBackToFirst), let child = children().first { return child }
        throw ABIResolutionError.unsupportedDeclaration("The Swift " + self.kind + " node is missing " + (kind ?? "its type") + ".")
    }

    func requiredText() throws -> String {
        guard let value = text() else {
            throw ABIResolutionError.unsupportedDeclaration("The Swift " + kind + " node is missing its name.")
        }
        return value
    }
}
