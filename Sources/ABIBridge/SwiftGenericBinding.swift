import ABIBridgeRuntime
import ABIBridgeCore
import ABIBridgeCore.Backend
import Darwin
import Foundation
import ObjectiveC
import Synchronization

/// Immutable metadata/witness words. Native calls only borrow this buffer.
final class SwiftGenericArgumentBuffer: @unchecked Sendable {
    private let storage: NativeValueStorage
    let count: Int
    var address: UInt { UInt(bitPattern: storage.address) }
    var addresses: some RandomAccessCollection<UnsafeMutableRawPointer?> {
        (0..<count).lazy.map { [storage] index in
            storage.address.advanced(by: index * MemoryLayout<UInt>.stride)
        }
    }
    init(_ words: [UInt]) {
        count = words.count
        storage = NativeValueStorage(
            size: max(1, words.count) * MemoryLayout<UInt>.stride,
            alignment: MemoryLayout<UInt>.alignment
        )
        for (index, word) in words.enumerated() {
            storage.address.storeBytes(
                of: word,
                toByteOffset: index * MemoryLayout<UInt>.stride,
                as: UInt.self
            )
        }
    }
}

private final class SwiftBoundTypeStorage: Sendable {
    let metadata = Mutex<[ObjectIdentifier: SwiftGenericTypeMetadata]>([:])
}

struct SwiftGenericBinding: Sendable {
    struct BoundArgument: Sendable {
        let types: [Any.Type]
        let isPack: Bool
    }
    struct Conformance: Sendable {
        let subject: SwiftFormalType
        let name: String
        let descriptor: SwiftProtocolDescriptor?
        var objectiveC: SwiftObjectiveCProtocol? = nil
    }

    let declaration: SwiftGenericDeclaration
    var opaqueResults: [Int: SwiftOpaqueResultPlan] = [:]
    let arguments: [String: BoundArgument]
    let conformances: [Conformance]
    let typeOwners: [NativeSwiftType]
    private let boundTypes = SwiftBoundTypeStorage()
    private let knownTypes: [[UInt8]: Any.Type]
    /// The descriptors of the private and local types that the caller's
    /// types name, keyed by the declarations that establish them.
    private let anonymousContextDescriptors: [[UInt8]: RuntimeNominalDescriptor]
    /// The caller's private and local types whose declarations are not
    /// established.
    private let undeclaredTypes: [Any.Type]
    private let valueABIs: [ObjectIdentifier: NativeType]
    private let resolver: SymbolResolver
    private var packElementIndex: Int?

    func selectingPackElement(at index: Int) -> Self {
        var binding = self
        binding.packElementIndex = index
        return binding
    }
    enum MetadataSource: Sendable {
        case shape(Set<String>)
        case parameter(String)
        case conformance(Int)
    }
    private var metadataWords: [(source: MetadataSource, value: UInt)] = []
    var metadataArguments: [UInt] { metadataWords.map(\.value) }
    private(set) var images: [NativeImage] = []
    private(set) var packs: [SwiftGenericArgumentBuffer] = []

    init(
        declaration: SwiftGenericDeclaration,
        arguments: [NativeSwiftGenericArgument],
        signature: SwiftFunctionSignature,
        resolver: SymbolResolver,
        enclosing context: SwiftGenericTypeContext? = nil,
        image: NativeImage? = nil,
        valueABIs: [NativeSwiftType: NativeType] = [:]
    ) throws {
        guard arguments.count == declaration.parameters.count else {
            throw ABIResolutionError.signatureMismatch(
                .init(
                    expected: "\(declaration.parameters.count) generic arguments",
                    found: ["\(arguments.count) generic arguments"]
                )
            )
        }
        self.declaration = declaration
        self.resolver = resolver
        self.valueABIs = Dictionary(
            uniqueKeysWithValues: valueABIs.map { (ObjectIdentifier($0.key.metadata), $0.value) }
        )
        if let image { images.append(image) }
        var bound: [String: BoundArgument] = [:]
        var owners = Array(valueABIs.keys)
        var known: [[UInt8]: Any.Type] = [:]
        func remember(_ type: Any.Type) throws {
            if let argument = type as? any SwiftConventionArgument.Type {
                try remember(argument.wrappedType)
                return
            }
            if let closure = type as? any SwiftClosureValue.Type {
                let function = try SwiftFunctionSignature(closure.swiftFunctionType)
                for type in function.parameters { try remember(type) }
                try remember(function.result)
                return
            }
            known[try Self.key(swiftNativeTypeName(type))] = type
            if let tuple = RuntimeTupleMetadata(type) {
                for element in tuple.elements { try remember(element.type) }
            }
            if let optional = type as? any NativeOptionalValue.Type {
                try remember(optional.wrappedType)
            }
            if let metatype = RuntimeMetatypeMetadata(type), let instance = metatype.instance {
                try remember(instance)
            }
        }
        for type in valueABIs.keys { try remember(type.metadata) }
        for (parameter, argument) in zip(declaration.parameters, arguments) {
            let types: [Any.Type]
            switch argument.storage {
            case .type(let type, let owner):
                guard !parameter.isPack else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: "A type pack for " + parameter.name,
                            found: [String(reflecting: type)]
                        )
                    )
                }
                types = [type]
                if let owner { owners.append(owner) }
            case .pack(let elements):
                guard parameter.isPack else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: "A scalar type for " + parameter.name,
                            found: ["A type pack"]
                        )
                    )
                }
                types = try elements.map { element in
                    guard case .type(let type, let owner) = element.storage else {
                        throw ABIResolutionError.signatureMismatch(
                            .init(
                                expected: "Scalar elements in a Swift type pack",
                                found: ["A nested pack"]
                            )
                        )
                    }
                    if let owner { owners.append(owner) }
                    return type
                }
            }
            for type in types { try remember(type) }
            bound[parameter.name] = BoundArgument(types: types, isPack: parameter.isPack)
        }
        for type in signature.parameters { try remember(type) }
        try remember(signature.result)
        try remember(signature.failure)
        self.arguments = bound
        typeOwners = owners
        knownTypes = known
        // The runtime names a private or local type by its anonymous
        // context's address. Its declaration, which a declared type spells,
        // comes from the same evidence as a closure discriminator's.
        var declared: [[UInt8]: RuntimeNominalDescriptor] = [:]
        var undeclared: [Any.Type] = []
        let roots =
            valueABIs.keys.map(\.metadata) + bound.values.flatMap(\.types) + signature.parameters
            + [signature.result, signature.failure]
        for type in roots.flatMap({ (try? Self.anonymousContextTypes(in: $0)) ?? [] }) {
            guard let declaration = swiftAnonymousContextDeclaration(type) else {
                if !undeclared.contains(where: { $0 == type }) { undeclared.append(type) }
                continue
            }
            // A declaration that this cannot key leaves the symbol lookup.
            let metadata = unsafeBitCast(type, to: UnsafeRawPointer.self)
            if let name = DeclarationKey.demangle("$s" + declaration, language: .swift),
                let key = try? Self.key(name),
                let address = ABISwiftTypeDescriptor(metadata),
                let descriptor = try? RuntimeNominalDescriptor(address: address)
            {
                declared[key] = descriptor
            }
        }
        anonymousContextDescriptors = declared
        undeclaredTypes = undeclared
        let invertibleProtocols = [
            (name: "Swift.Copyable", mask: UInt16(1), accepts: SwiftCopyability.accepts),
            (name: "Swift.Escapable", mask: UInt16(2), accepts: SwiftEscapability.accepts),
        ]
        var conformances = context?.conformances ?? []
        for requirement in declaration.requirements {
            guard case .conformance(let subject, let name) = requirement else { continue }
            if conformances.contains(where: { $0.subject == subject && $0.name == name }) {
                continue
            }
            // Marker protocols have no runtime witness table. Invertible
            // requirements are checked against native metadata below.
            if [
                "AnyObject", "Swift.AnyObject", "Swift.Sendable", "Swift.Copyable",
                "Swift.Escapable",
            ].contains(name) {
                conformances.append(Conformance(subject: subject, name: name, descriptor: nil))
                continue
            }
            if let protocolValue = NSProtocolFromString(
                name.hasPrefix("__C.") ? String(name.dropFirst(4)) : name
            ) {
                conformances.append(
                    Conformance(
                        subject: subject,
                        name: name,
                        descriptor: nil,
                        objectiveC: try SwiftObjectiveCProtocol(protocolValue)
                    )
                )
                continue
            }
            conformances.append(
                Conformance(
                    subject: subject,
                    name: name,
                    descriptor: try SwiftProtocolDescriptor(
                        resolver.runtime.resolve(
                            .init(
                                name: "protocol descriptor for " + name,
                                language: .swift,
                                kind: .data
                            ),
                            in: .automatic,
                            loading: .loadedOnly
                        )
                    )
                )
            )
        }
        self.conformances = conformances
        var witnessesByConformance: [Int: [UInt]] = [:]
        for (index, conformance) in conformances.enumerated() {
            let types = try types(conformance.subject)
            if let descriptor = conformance.descriptor {
                if let image = descriptor.image { images.append(image) }
                var witnesses: [UInt] = []
                for type in types {
                    let pointer = unsafeBitCast(type, to: UnsafeRawPointer.self)
                    let witness = unsafe descriptor.withUnsafeAddress {
                        ABISwiftConformance(pointer, $0)
                    }
                    guard let witness else {
                        throw ABIResolutionError.signatureMismatch(
                            .init(
                                expected: conformance.subject.spelling + ": " + conformance.name,
                                found: [String(reflecting: type)]
                            )
                        )
                    }
                    witnesses.append(UInt(bitPattern: witness))
                    if let address = ABISwiftConformanceDescriptor(witness),
                        let image = try runtimeImplementationImage(containing: address)
                    {
                        images.append(image)
                    }
                }
                witnessesByConformance[index] = witnesses
            } else if let objectiveC = conformance.objectiveC {
                if let image = objectiveC.image { images.append(image) }
                guard types.allSatisfy(objectiveC.accepts) else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: conformance.name,
                            found: types.map { String(reflecting: $0) }
                        )
                    )
                }
            } else if ["AnyObject", "Swift.AnyObject"].contains(conformance.name) {
                guard types.allSatisfy({ RuntimeObjectType($0) != nil }) else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(expected: "A class type", found: types.map { String(reflecting: $0) })
                    )
                }
            } else if let requirement = invertibleProtocols.first(where: {
                $0.name == conformance.name
            }) {
                guard types.allSatisfy(requirement.accepts) else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: conformance.subject.spelling + ": " + requirement.name,
                            found: types.map { String(reflecting: $0) }
                        )
                    )
                }
            }
        }
        for requirement in declaration.requirements {
            switch requirement {
            case .sameType(let left, let right):
                let lhs = try types(left), rhs = try types(right)
                guard lhs.count == rhs.count, zip(lhs, rhs).allSatisfy({ $0 == $1 }) else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: try spelling(left),
                            found: [try spelling(right)]
                        )
                    )
                }
            case .sameShape(let left, let right):
                guard try types(left).count == types(right).count else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(
                            expected: "Equal type pack lengths",
                            found: [left.spelling, right.spelling]
                        )
                    )
                }
            case .superclass(let subject, let constraint):
                guard let expected = try types(constraint).first as? AnyClass else {
                    throw ABIResolutionError.metadataUnavailable(
                        "The superclass constraint does not identify a class: "
                            + constraint.spelling
                    )
                }
                for type in try types(subject) {
                    guard RuntimeObjectType(type)?.isSubclass(of: expected) == true else {
                        throw ABIResolutionError.signatureMismatch(
                            .init(expected: constraint.spelling, found: [String(reflecting: type)])
                        )
                    }
                }
            case .conformance, .invertedProtocols: break
            }
        }
        for parameter in declaration.parameters {
            let subject = SwiftFormalType.named(parameter.name, [])
            let equivalents = try equivalentTypes(of: subject)
            let suppressed = declaration.requirements.reduce(UInt16(0)) {
                if case .invertedProtocols(let type, let mask) = $1, equivalents.contains(type) {
                    return $0 | mask
                }
                return $0
            }
            for requirement in invertibleProtocols where suppressed & requirement.mask == 0 {
                for type in bound[parameter.name]!.types {
                    guard requirement.accepts(type) else {
                        throw ABIResolutionError.signatureMismatch(
                            .init(
                                expected: parameter.name + ": " + requirement.name,
                                found: [String(reflecting: type)]
                            )
                        )
                    }
                }
            }
        }
        var shapeClasses: [Set<String>] = []
        for parameter in declaration.parameters where parameter.isPack {
            var shape: Set<String> = [parameter.name]
            for requirement in declaration.requirements {
                guard case .sameShape(let left, let right) = requirement else { continue }
                if left.spelling == parameter.name { shape.insert(right.spelling) }
                if right.spelling == parameter.name { shape.insert(left.spelling) }
            }
            let overlapping = shapeClasses.indices.filter {
                !shapeClasses[$0].isDisjoint(with: shape)
            }
            if let first = overlapping.first {
                shapeClasses[first].formUnion(shape)
                for index in overlapping.dropFirst().reversed() {
                    shapeClasses[first].formUnion(shapeClasses.remove(at: index))
                }
            } else {
                shapeClasses.append(shape)
            }
        }
        for shape in shapeClasses {
            let parameter = declaration.parameters.first { shape.contains($0.name) }!
            metadataWords.append((.shape(shape), UInt(bound[parameter.name]!.types.count)))
        }
        for (index, parameter) in declaration.parameters.enumerated() {
            if let context, context.parameters.contains(where: { $0.name == parameter.name }),
                !context.keyParameters.contains(parameter.name)
            {
                continue
            }
            let equivalents = try equivalentTypes(of: .named(parameter.name, []))
            if equivalents.contains(where: { !isArchetype($0) }) { continue }
            if declaration.parameters[..<index].contains(where: {
                equivalents.contains(.named($0.name, []))
            }) {
                continue
            }
            let argument = bound[parameter.name]!
            let metadata = argument.types.map { unsafeBitCast($0, to: UInt.self) }
            if argument.isPack {
                metadataWords.append((.parameter(parameter.name), appendPack(metadata)))
            } else {
                metadataWords.append((.parameter(parameter.name), metadata[0]))
            }
        }
        for index in try canonicalWitnessIndices() {
            let witnesses = witnessesByConformance[index]!
            if isPack(conformances[index].subject) {
                metadataWords.append((.conformance(index), appendPack(witnesses)))
            } else {
                metadataWords.append(contentsOf: witnesses.map { (.conformance(index), $0) })
            }
        }
        if let protocolName = declaration.dispatchProtocol,
            let protocolSelf = declaration.protocolSelf,
            case .named(let name, []) = protocolSelf
        {
            let witnessIndex = conformances.firstIndex {
                $0.subject == protocolSelf && $0.name == protocolName
            }!
            // Requirement thunks keep every generic argument and append their
            // fixed Self metadata and owner witness after the method's arguments.
            metadataWords.removeAll { source, _ in
                switch source {
                case .parameter(let parameter): parameter == name
                case .conformance(let index): index == witnessIndex
                case .shape: false
                }
            }
            metadataWords.append(
                (.parameter(name), unsafeBitCast(bound[name]!.types[0], to: UInt.self))
            )
            metadataWords.append(
                (.conformance(witnessIndex), witnessesByConformance[witnessIndex]![0])
            )
        } else {
            // A tuple borrowed as one address has no expanded class field
            // from which the callee can obtain a generic metadata argument.
            let directArguments = try declaration.arguments.enumerated().filter { index, argument in
                guard declaration.borrowedInputs?.contains(.argument(index)) == true else {
                    return true
                }
                let value = try canonicalType(of: argument.argumentConvention?.value ?? argument)
                guard case .tuple = value else { return true }
                let native = try? types(value).first
                if case .sets = try SwiftBorrowedInputs.addressability(
                    of: value,
                    native: native,
                    binding: self
                ) {
                    return false
                }
                return true
            }.map(\.element)
            let fulfilled = try argumentFulfillments(directArguments)
            metadataWords = try metadataWords.filter { try !isFulfilled($0.source, by: fulfilled) }
        }
    }

    func metadataArguments(
        fulfilledBy context: SwiftGenericTypeContext?,
        additionallyFulfilledBy fulfilled: Fulfillments? = nil
    ) throws -> [UInt] {
        try unfulfilledMetadata(in: context, additionallyFulfilledBy: fulfilled).map(\.value)
    }

    enum HookMetadataArgument: Sendable {
        case value(UInt)
        case pack([UInt])
        case witness
    }

    func hookMetadataArguments(
        fulfilledBy context: SwiftGenericTypeContext?,
        additionallyFulfilledBy fulfilled: Fulfillments? = nil
    ) throws -> [HookMetadataArgument] {
        try unfulfilledMetadata(in: context, additionallyFulfilledBy: fulfilled).map {
            source,
            value in
            switch source {
            case .shape: return .value(value)
            case .parameter(let name):
                let argument = arguments[name]!
                if argument.isPack {
                    return .pack(argument.types.map { unsafeBitCast($0, to: UInt.self) })
                }
                return .value(value)
            case .conformance:
                // Type metadata selects the binding. Forward the caller's own
                // conformance witnesses instead of substituting cached witnesses.
                return .witness
            }
        }
    }

    private func unfulfilledMetadata(
        in context: SwiftGenericTypeContext?,
        additionallyFulfilledBy fulfilled: Fulfillments? = nil
    ) throws -> [(source: MetadataSource, value: UInt)] {
        if declaration.dispatchProtocol != nil { return metadataWords }
        let parameters = Set(context?.parameters.map(\.name) ?? [])
        return try metadataWords.filter { source, _ in
            if let fulfilled, try isFulfilled(source, by: fulfilled) { return false }
            guard let context else { return true }
            switch source {
            case .shape(let names): return !names.isSubset(of: parameters)
            case .parameter(let name): return !parameters.contains(name)
            case .conformance(let index):
                let conformance = conformances[index]
                return try !context.conformances.contains { source in
                    guard
                        try equivalentTypes(of: conformance.subject).contains(where: {
                            try sameFormalType($0, source.subject)
                        })
                    else {
                        return false
                    }
                    return try source.descriptor?.qualifiedNames().contains(conformance.name)
                        ?? (source.name == conformance.name)
                }
            }
        }
    }

    private func isFulfilled(_ source: MetadataSource, by fulfilled: Fulfillments) throws -> Bool {
        switch source {
        case .parameter(let name):
            return try equivalentTypes(of: .named(name, [])).contains {
                fulfilled.types.contains($0)
            }
        case .shape(let names): return !names.isDisjoint(with: fulfilled.shapes)
        case .conformance(let index):
            let conformance = conformances[index]
            return try equivalentTypes(of: conformance.subject).contains { subject in
                fulfilled.conformances.contains {
                    $0.0 == subject && $0.1.contains(conformance.name)
                }
            }
        }
    }

    func validateMetadataArguments(
        fulfilledBy context: SwiftGenericTypeContext?,
        additionallyFulfilledBy fulfilled: Fulfillments? = nil
    ) throws {
        guard declaration.abiRequirements == nil else { return }
        // Runtime availability cannot recover the provider's imports, dependency
        // versions, or proofs of conditional conformance, so it cannot establish
        // whether a remaining implicit superclass witness was omitted.
        for requirement in declaration.requirements {
            guard case .superclass(let subject, let superclass) = requirement else { continue }
            for (source, _) in try unfulfilledMetadata(
                in: context,
                additionallyFulfilledBy: fulfilled
            ) {
                guard case .conformance(let index) = source else { continue }
                let conformance = conformances[index]
                guard let descriptor = conformance.descriptor,
                    declaration.implicitRequirements.contains(
                        .conformance(conformance.subject, conformance.name)
                    ),
                    try equivalentTypes(of: subject).contains(where: {
                        try sameFormalType($0, conformance.subject)
                    })
                else { continue }
                for type in try types(superclass) {
                    if unsafe descriptor.withUnsafeAddress({
                        ABISwiftConformance(unsafeBitCast(type, to: UnsafeRawPointer.self), $0)
                    }) != nil {
                        throw ABIResolutionError.unsupportedDeclaration(
                            "The superclass conformance " + superclass.spelling + ": "
                                + conformance.name
                                + " may have been omitted from this member's generic ABI. Supply declaredAs: with the provider's complete canonical generic signature, including its <...> clause."
                        )
                    }
                }
            }
        }
    }

    /// Swift's canonical generic signature orders dependent subjects, removes refined protocols, and then orders protocol declarations by context/name. See Swift 6.3 GenericSignature.cpp, Requirement.cpp, and TypeDecl::compare.
    private func canonicalWitnessIndices() throws -> [Int] {
        if let requirements = declaration.abiRequirements {
            return try requirements.compactMap { requirement in
                guard case .conformance(let subject, let name) = requirement else { return nil }
                return try conformances.indices.first { index in
                    let conformance = conformances[index]
                    return try conformance.descriptor != nil && conformance.name == name
                        && sameFormalType(conformance.subject, subject)
                }
            }
        }
        func protocolLess(_ left: String, _ right: String) -> Bool {
            let lhs = left.split(separator: "."), rhs = right.split(separator: ".")
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        func subjectLess(_ left: SwiftFormalType, _ right: SwiftFormalType) -> Bool {
            switch (left, right) {
            case (.named(let lhs, []), .named(let rhs, [])):
                return declaration.parameters.firstIndex { $0.name == lhs }! < declaration
                    .parameters.firstIndex { $0.name == rhs }!
            case (.named, .associated): return true
            case (.associated, .named): return false
            case (
                .associated(let lhs, let leftName, let leftProtocol),
                .associated(let rhs, let rightName, let rightProtocol)
            ):
                if lhs != rhs { return subjectLess(lhs, rhs) }
                if leftName != rightName {
                    return leftName.utf8.lexicographicallyPrecedes(rightName.utf8)
                }
                return protocolLess(leftProtocol ?? "", rightProtocol ?? "")
            default: return false
            }
        }
        var sources:
            [(
                index: Int, subject: SwiftFormalType, name: String, inherited: Set<String>,
                path: [String]
            )] = []
        for (index, conformance) in conformances.enumerated() {
            guard let descriptor = conformance.descriptor else { continue }
            let subject = try canonicalType(of: conformance.subject)
            guard isArchetype(subject) else { continue }
            let name = try descriptor.name()
            let representative = try equivalentTypes(of: subject).min(by: subjectLess) ?? subject
            sources.append(
                (
                    index, representative, name, try descriptor.qualifiedNames(),
                    try descriptor.orderingPath()
                )
            )
        }
        var required = try sources.filter { source in
            try !sources.contains { other in
                guard source.index != other.index,
                    try sameFormalType(source.subject, other.subject),
                    other.inherited.contains(source.name)
                else { return false }
                return source.name != other.name || other.index < source.index
            }
        }
        required = try required.sorted { left, right in
            if try !sameFormalType(left.subject, right.subject) {
                return subjectLess(left.subject, right.subject)
            }
            if left.path.count != right.path.count { return left.path.count < right.path.count }
            return left.path.lexicographicallyPrecedes(right.path) {
                $0.utf8.lexicographicallyPrecedes($1.utf8)
            }
        }
        // A same-type alias can receive a conformance through another
        // parameter's associated-type requirements. Derive it only from
        // witnesses that remain, so cycles cannot remove every source.
        for position in required.indices.reversed() {
            let candidate = required[position]
            let others = Set(required.map(\.index)).subtracting([candidate.index])
            let aliases = try equivalentTypes(of: conformances[candidate.index].subject)
            if try aliases.contains(where: { subject in
                try associatedConformances(for: subject, from: others).contains(where: {
                    try $0.descriptor!.qualifiedNames().contains(candidate.name)
                })
            }) {
                required.remove(at: position)
            }
        }
        return required.map(\.index)
    }

    private static func key(_ name: String) throws -> [UInt8] {
        DeclarationKey.make(try SwiftFormalType(name).spelling)
    }

    private mutating func appendPack(_ words: [UInt]) -> UInt {
        let buffer = SwiftGenericArgumentBuffer(words)
        packs.append(buffer)
        // An untagged pack is borrowed storage; the plan owns it for every call.
        return buffer.address
    }

    func isPack(_ type: SwiftFormalType) -> Bool {
        switch type {
        case .pack, .packValue: true
        case .named(let name, _): arguments[String(name.prefix { $0 != "." })]?.isPack == true
        case .associated(let base, _, _): isPack(base)
        default: false
        }
    }

    private func sameFormalType(_ left: SwiftFormalType, _ right: SwiftFormalType) throws -> Bool {
        if left == right { return true }
        guard case .associated(let leftBase, let leftMember, let leftProtocol) = left,
            case .associated(let rightBase, let rightMember, let rightProtocol) = right,
            leftMember == rightMember, try sameFormalType(leftBase, rightBase)
        else { return false }
        if leftProtocol == rightProtocol { return true }
        guard let qualifier = leftProtocol ?? rightProtocol,
            leftProtocol == nil || rightProtocol == nil
        else { return false }
        var origins: Set<String> = []
        for conformance in try conformances(for: leftBase) {
            for descriptor in try conformance.descriptor!.protocolsDeclaring(leftMember) {
                origins.insert(try descriptor.name())
            }
        }
        return origins == [qualifier]
    }

    /// Formal identities from the provider, before substituting the caller's generic arguments.
    func compareDeclaredTypes(
        arguments: [SwiftFormalType],
        result: SwiftFormalType,
        failure: SwiftFormalType?
    ) -> SwiftDeclaredTypeMatch {
        var match = SwiftDeclaredTypeMatch.exact
        func compare(
            _ stated: SwiftFormalType,
            _ native: SwiftFormalType,
            at position: ABIResolutionError.SignatureMismatch.Position
        ) {
            if case .mismatch = match { return }
            if case .named(let name, []) = stated, case .nominal(let provider, []) = native,
                DeclarationKey.make(name) == DeclarationKey.make(provider)
            {
                return
            }
            guard let expected = declaredTypeName(stated), let found = declaredTypeName(native)
            else {
                match = .unchecked
                return
            }
            if DeclarationKey.make(expected) != DeclarationKey.make(found) {
                match = .mismatch(
                    .init(position: position, expected: stated.spelling, found: [native.spelling])
                )
            }
        }
        // Expanded packs can shift even a fixed argument when the two counts agree.
        if arguments.count == declaration.arguments.count,
            !arguments.contains(where: isPack), !declaration.arguments.contains(where: isPack)
        {
            for index in arguments.indices {
                compare(arguments[index], declaration.arguments[index], at: .argument(index))
            }
        } else {
            match = .unchecked
        }
        compare(result, declaration.result, at: .result)
        switch (failure, declaration.failure) {
        case (let stated?, let native?): compare(stated, native, at: .signature)
        case (nil, nil): break
        default: if case .exact = match { match = .unchecked }
        }
        return match
    }

    private func declaredTypeName(_ type: SwiftFormalType) -> String? {
        let formal: SwiftFormalType
        if case .named(let name, []) = type, arguments[name] != nil {
            guard let canonical = try? canonicalType(of: type) else { return nil }
            formal = canonical
        } else {
            formal = type
        }
        switch formal {
        case .tuple([], _): return "()"
        case .nominal(let name, []) where name.contains("."): return name
        case .named(let name, []):
            if name == "()" { return name }
            if arguments[name] != nil {
                // An extension's A == B requirement leaves both as archetypes.
                // Use one representative even when neither has a concrete type.
                return try? equivalentTypes(of: formal).compactMap { alias -> String? in
                    guard case .named(let other, []) = alias, arguments[other] != nil else {
                        return nil
                    }
                    return other
                }.min()
            }
            // An alias or associated-type projection has no nominal descriptor of its own.
            guard name.contains("."),
                (try? resolver.runtime.resolve(
                    .init(
                        name: "nominal type descriptor for " + name,
                        language: .swift,
                        kind: .data
                    ),
                    in: .automatic,
                    loading: .loadedOnly
                )) != nil
            else { return nil }
            return name
        default: return nil
        }
    }

    func equivalentTypes(of type: SwiftFormalType) throws -> [SwiftFormalType] {
        var types = [type], index = 0
        while index < types.count {
            let current = types[index]
            for requirement in declaration.requirements {
                guard case .sameType(let left, let right) = requirement else { continue }
                let other =
                    try sameFormalType(left, current)
                    ? right : sameFormalType(right, current) ? left : nil
                if let other, !types.contains(other) { types.append(other) }
            }
            index += 1
        }
        return types
    }

    func isArchetype(_ type: SwiftFormalType) -> Bool {
        if case .associated(let base, _, _) = type { return isArchetype(base) }
        guard case .named(let name, let arguments) = type, arguments.isEmpty else { return false }
        return self.arguments[String(name.prefix { $0 != "." })] != nil
    }

    func canonicalType(of type: SwiftFormalType) throws -> SwiftFormalType {
        let type = try equivalentTypes(of: type).first { !isArchetype($0) } ?? type
        guard case .associated(let base, let member, let protocolName) = type else { return type }
        let canonicalBase = try canonicalType(of: base)
        if isArchetype(canonicalBase) {
            return .associated(canonicalBase, member, protocolName: protocolName)
        }
        let metadata = try types(canonicalBase)[0]
        let context = try SwiftGenericTypeContext(metadata: metadata)
        let parameters: [SwiftFormalType]
        switch canonicalBase {
        case .reference(_, let arguments), .named(_, let arguments): parameters = arguments
        default: parameters = canonicalBase.nominalDeclaration?.arguments ?? []
        }
        guard context.parameters.count == parameters.count else {
            throw ABIResolutionError.metadataUnavailable(
                "Cannot recover the formal arguments of " + canonicalBase.spelling + "."
            )
        }
        let substitutions = Dictionary(
            uniqueKeysWithValues: zip(context.parameters.map(\.name), parameters)
        )
        var matches: [SwiftFormalType] = []
        for candidate in try conformances(for: canonicalBase, qualifiedBy: protocolName) {
            let handle = unsafe candidate.descriptor!.withUnsafeAddress { address in
                member.withCString {
                    ABICopySwiftAssociatedTypeSyntax(
                        unsafeBitCast(metadata, to: UnsafeRawPointer.self),
                        address,
                        $0
                    )
                }
            }
            if let handle {
                // Nominal metadata may omit conditional and associated conformance requirements.
                // Keep unresolved witness references for the declaration's binding.
                let witness = try SwiftFormalType(SwiftSyntax(adopting: handle).root)
                    .qualifyingAssociatedTypes(
                        using: context.conformances,
                        requiringKnownProtocols: false
                    )
                    .substituting(substitutions)
                if !matches.contains(witness) { matches.append(witness) }
            }
        }
        guard matches.count == 1 else {
            throw ABIResolutionError.metadataUnavailable(
                "Cannot recover the formal associated type " + type.spelling + "."
            )
        }
        return try canonicalType(of: matches[0])
    }

    /// Escapability at the declaration's abstraction, before a suppressed
    /// generic parameter is replaced by an escapable caller type.
    func mayBeNonescapable(_ formal: SwiftFormalType) throws -> Bool {
        try mayLackInvertibleProtocol(formal, mask: 2)
    }

    private func mayLackInvertibleProtocol(_ formal: SwiftFormalType, mask: UInt16) throws -> Bool {
        let formal = try canonicalType(of: formal)
        if case .opaqueResult(let index) = formal {
            guard let plan = opaqueResults[index] else {
                throw ABIResolutionError.metadataUnavailable(
                    "The opaque result's declaration has not been resolved."
                )
            }
            return plan.invertedProtocols & mask != 0
        }
        if case .tuple(let fields, _) = formal {
            for field in fields where try mayLackInvertibleProtocol(field, mask: mask) {
                return true
            }
            return false
        }
        if case .pack(let pattern, _) = formal {
            return try mayLackInvertibleProtocol(pattern, mask: mask)
        }
        if isArchetype(formal) {
            if try isClassBound(formal) { return false }
            let equivalents = try equivalentTypes(of: formal)
            for requirement in declaration.requirements {
                if case .invertedProtocols(let subject, let flags) = requirement,
                    flags & mask != 0, equivalents.contains(subject)
                {
                    return true
                }
            }
            if case .associated(let base, let member, let protocolName) = formal {
                for conformance in try conformances(for: base, qualifiedBy: protocolName) {
                    for requirement in try conformance.descriptor!.associatedRequirements(
                        of: member
                    ) {
                        if case .invertedProtocols(_, let flags) = requirement.value,
                            flags & mask != 0
                        {
                            return true
                        }
                    }
                }
            }
            return false
        }
        guard let native = try types(formal).first else { return false }
        let accepts = mask == 2 ? SwiftEscapability.accepts : SwiftCopyability.accepts
        if !accepts(native) { return true }
        guard dependsOnParameters(formal) else { return false }
        let parameters: [SwiftFormalType]
        switch formal {
        case .reference(_, let arguments), .named(_, let arguments): parameters = arguments
        default: parameters = formal.nominalDeclaration?.arguments ?? []
        }
        // A function or metatype has its own unconditional conformances;
        // only a nominal container queries conditions on its parameters.
        guard !parameters.isEmpty else { return false }
        let context = try SwiftGenericTypeContext(metadata: native)
        let conditions = context.conditionalInvertibleRequirements[mask] ?? []
        guard !conditions.isEmpty else { return false }
        guard parameters.count == context.parameters.count else {
            throw ABIResolutionError.metadataUnavailable(
                "Cannot recover the conditional conformance arguments of " + formal.spelling + "."
            )
        }
        let substitutions = Dictionary(
            uniqueKeysWithValues: zip(context.parameters.map(\.name), parameters)
        )
        for condition in conditions {
            guard case .invertedProtocols(let subject, let disabled) = condition else {
                throw ABIResolutionError.unsupportedDeclaration(
                    "A conditional invertible conformance depends on a requirement other than Copyable or Escapable."
                )
            }
            for requirement: UInt16 in [1, 2] where disabled & requirement == 0 {
                if try mayLackInvertibleProtocol(
                    subject.substituting(substitutions),
                    mask: requirement
                ) {
                    return true
                }
            }
        }
        return false
    }

    func isClassBound(_ type: SwiftFormalType) throws -> Bool {
        for type in try equivalentTypes(of: type) {
            if declaration.requirements.contains(where: {
                if case .superclass(let subject, _) = $0 { return subject == type }
                return false
            }) {
                return true
            }
            if case .associated(let base, let member, let protocolName) = type {
                for conformance in try conformances(for: base, qualifiedBy: protocolName) {
                    for requirement in try conformance.descriptor!.associatedRequirements(
                        of: member
                    ) {
                        if case .superclass = requirement.value { return true }
                        if case .conformance(_, let name) = requirement.value,
                            name == "Swift.AnyObject" || requirement.objectiveC != nil
                        {
                            return true
                        }
                    }
                }
            }
            let candidates =
                try conformances(for: type)
                + conformances.filter { $0.subject == type && $0.descriptor == nil }
            for conformance in candidates {
                if ["AnyObject", "Swift.AnyObject"].contains(conformance.name)
                    || conformance.objectiveC != nil
                {
                    return true
                }
                if let descriptor = conformance.descriptor,
                    unsafe descriptor.withUnsafeAddress({
                        $0.loadUnaligned(as: UInt32.self) & 0x10000 == 0
                    })
                {
                    return true
                }
            }
        }
        return false
    }

    private func associatedConformances(
        for subject: SwiftFormalType,
        from sources: Set<Int>? = nil
    ) throws -> [Conformance] {
        var result: [Conformance] = []
        if case .associated(let parent, let member, let qualifier) = subject {
            for conformance in try conformances(for: parent, qualifiedBy: qualifier, from: sources)
            {
                for descriptor in try conformance.descriptor!.associatedConformances(of: member) {
                    result.append(
                        try Conformance(
                            subject: subject,
                            name: descriptor.name(),
                            descriptor: descriptor
                        )
                    )
                }
            }
        }
        return result
    }

    private func conformances(
        for subject: SwiftFormalType,
        qualifiedBy protocolName: String? = nil,
        from sources: Set<Int>? = nil
    ) throws -> [Conformance] {
        var result =
            try conformances.enumerated().filter { index, conformance in
                try (sources?.contains(index) ?? true) && conformance.descriptor != nil
                    && sameFormalType(conformance.subject, subject)
            }.map(\.element) + associatedConformances(for: subject, from: sources)
        if let protocolName {
            result = try result.filter {
                try $0.descriptor!.qualifiedNames().contains(protocolName)
            }
            if result.isEmpty && !isArchetype(subject) {
                let descriptor = SwiftProtocolDescriptor(
                    try resolver.runtime.resolve(
                        .init(
                            name: "protocol descriptor for " + protocolName,
                            language: .swift,
                            kind: .data
                        ),
                        in: .automatic,
                        loading: .loadedOnly
                    )
                )
                result = [.init(subject: subject, name: protocolName, descriptor: descriptor)]
            }
        }
        return result
    }

    func types(_ type: SwiftFormalType, packIndex: Int? = nil) throws -> [Any.Type] {
        let packIndex = packIndex ?? packElementIndex
        if case .objectiveCClass(let name) = type {
            guard let type = NSClassFromString(String(name.dropFirst(4))) else {
                throw ABIResolutionError.metadataUnavailable(
                    "The Objective-C class is unavailable: " + name
                )
            }
            return [type]
        }
        if case .pack(let pattern, let shape) = type {
            return try (0..<packCount(in: shape ?? pattern)).flatMap {
                try types(pattern, packIndex: $0)
            }
        }
        if case .packValue(let elements) = type {
            return try elements.flatMap { try types($0, packIndex: packIndex) }
        }
        func elements(of argument: BoundArgument) throws -> [Any.Type] {
            if let packIndex, argument.isPack {
                guard argument.types.indices.contains(packIndex) else {
                    throw ABIResolutionError.signatureMismatch(
                        .init(expected: "Equal lengths for the expanded packs", found: [])
                    )
                }
                return [argument.types[packIndex]]
            }
            return argument.types
        }
        if case .named(let name, let parameters) = type, parameters.isEmpty {
            if let direct = arguments[name] { return try elements(of: direct) }
            let components = name.split(separator: ".").map(String.init)
            if let root = components.first, arguments[root] != nil, components.count > 1 {
                return try types(
                    components.dropFirst().reduce(.named(root, [])) { .associated($0, $1) },
                    packIndex: packIndex
                )
            }
        }
        if case .associated(let base, let member, let protocolName) = type {
            let candidates = try conformances(for: base, qualifiedBy: protocolName)
            return try types(base, packIndex: packIndex).map { metadata in
                var matches: [Any.Type] = []
                for candidate in candidates {
                    let found = unsafe candidate.descriptor!.withUnsafeAddress { protocolAddress in
                        member.withCString {
                            ABISwiftAssociatedType(
                                unsafeBitCast(metadata, to: UnsafeRawPointer.self),
                                protocolAddress,
                                $0
                            )
                        }
                    }
                    if let found {
                        let type = unsafeBitCast(found, to: Any.Type.self)
                        if !matches.contains(where: { $0 == type }) { matches.append(type) }
                    }
                }
                guard matches.count == 1 else {
                    throw ABIResolutionError.metadataUnavailable(
                        "Cannot resolve associated type " + type.spelling + "."
                    )
                }
                return matches[0]
            }
        }
        func constrainedMetadata(
            base: String,
            superclass: SwiftFormalType?,
            constraints: [SwiftFormalType.ExistentialConstraint],
            shape: String?,
            metatypeDepth: Int = 0
        ) throws -> Any.Type {
            // Swift 6.3 cannot instantiate the textual constrained existential
            // form. Reuse compiler-emitted metadata supplied by the signature
            // after checking the complete bound same-type requirements.
            // MetadataLookup.cpp: createConstrainedExistentialType.
            let expected = try constraints.map { try types($0.value, packIndex: packIndex)[0] }
            let expectedSuperclass = try superclass.map { try types($0, packIndex: packIndex)[0] }
            guard let shape else {
                let name = String(base.dropFirst(4))
                if constraints.isEmpty, superclass == nil, metatypeDepth == 0,
                    let known = knownTypes[try Self.key(name)]
                {
                    return known
                }
                let protocols = name.split(separator: "&").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                let classBound = protocols.contains {
                    ["AnyObject", "Swift.AnyObject"].contains($0)
                }
                let references: [(UnsafeRawPointer, Any)] = try protocols.filter {
                    !["Any", "Swift.Any", "AnyObject", "Swift.AnyObject"].contains($0)
                }.map { name in
                    if let protocolValue = NSProtocolFromString(
                        name.hasPrefix("__C.") ? String(name.dropFirst(4)) : name
                    ) {
                        let reference =
                            UInt(
                                bitPattern: unsafeBitCast(protocolValue, to: UnsafeRawPointer.self)
                            ) | 1
                        return (UnsafeRawPointer(bitPattern: reference)!, protocolValue)
                    }
                    let descriptor = try SwiftProtocolDescriptor(
                        resolver.runtime.resolve(
                            .init(
                                name: "protocol descriptor for " + name,
                                language: .swift,
                                kind: .data
                            ),
                            in: .automatic,
                            loading: .loadedOnly
                        )
                    )
                    return (unsafe descriptor.withUnsafeAddress { $0 }, descriptor)
                }
                let addresses = references.map { Optional($0.0) }
                var metadata = withExtendedLifetime(references) {
                    addresses.withUnsafeBufferPointer {
                        unsafeBitCast(
                            ABISwiftExistentialTypeMetadata(
                                expectedSuperclass.map {
                                    unsafeBitCast($0, to: UnsafeRawPointer.self)
                                },
                                $0.baseAddress,
                                $0.count,
                                classBound
                            )!,
                            to: Any.Type.self
                        )
                    }
                }
                for _ in 0..<metatypeDepth {
                    metadata = unsafeBitCast(
                        ABISwiftExistentialMetatypeMetadata(
                            unsafeBitCast(metadata, to: UnsafeRawPointer.self)
                        )!,
                        to: Any.Type.self
                    )
                }
                var images = try references.compactMap { reference -> NativeImage? in
                    if let descriptor = reference.1 as? SwiftProtocolDescriptor {
                        return descriptor.image
                    }
                    if let protocolValue = reference.1 as? Protocol {
                        return try SwiftObjectiveCProtocol(protocolValue).image
                    }
                    return nil
                }
                if let expectedSuperclass {
                    images += try SwiftGenericTypeMetadata(metadata: expectedSuperclass).images
                }
                let retained = try SwiftGenericTypeMetadata(metadata: metadata, retaining: images)
                boundTypes.metadata.withLock { $0[ObjectIdentifier(metadata)] = retained }
                return metadata
            }
            let superclassMetadata = try expectedSuperclass.map {
                try SwiftGenericTypeMetadata(metadata: $0)
            }
            let shapeName: String
            if metatypeDepth == 0 {
                shapeName = shape
            } else {
                let syntax = try SwiftSyntax(symbol: shape)
                let node = try syntax.root.requiredChild().requiredChild().requiredChild(
                    kind: "Type"
                ).requiredChild()
                shapeName = try node.constrainedExistentialShapeName(metatypeDepth: metatypeDepth)
            }
            let generalization = SwiftExtendedExistentialMetadata.Generalization(
                shape: shapeName,
                arguments: (superclassMetadata?.arguments ?? [])
                    + expected.map {
                        .type($0)
                    }
            )
            for metadata in knownTypes.values
            where runtimeMetadataKind(metadata) == .extendedExistential {
                if try SwiftExtendedExistentialMetadata.Generalization(metadata: metadata)
                    == generalization
                {
                    return metadata
                }
            }
            let superclassArguments: [Any.Type] =
                try superclassMetadata?.arguments.map {
                    guard case .type(let type, _) = $0.storage else {
                        throw ABIResolutionError.unsupportedDeclaration(
                            "The extended existential shape has a superclass parameter pack."
                        )
                    }
                    return type
                } ?? []
            let generalizedArguments = superclassArguments + expected
            let request = NativeDeclaration(linkerName: shapeName, language: .swift, kind: .data)
            if let image = images.first {
                do {
                    let descriptor = try resolver.runtime.resolve(
                        request,
                        in: image,
                        loading: .loadedOnly
                    )
                    return try SwiftExtendedExistentialMetadata(
                        descriptor: descriptor,
                        arguments: generalizedArguments,
                        resolver: resolver
                    ).value
                } catch ABIResolutionError.declarationNotFound {}
            }
            return try SwiftExtendedExistentialMetadata.metadata(
                shape: shapeName,
                constraints: constraints,
                arguments: generalizedArguments,
                superclass: superclassMetadata,
                resolver: resolver
            )
        }
        switch type {
        case .constrainedExistential(let base, let superclass, let constraints, let shape):
            return [
                try constrainedMetadata(
                    base: base,
                    superclass: superclass,
                    constraints: constraints,
                    shape: shape
                )
            ]
        case .function(let parameters, let result, let failure, let attributes):
            return [
                try functionType(
                    parameters: parameters,
                    result: result,
                    failure: failure,
                    attributes: attributes,
                    packIndex: packIndex
                )
            ]
        case .opaqueResult(let index):
            guard let opaqueResult = opaqueResults[index] else {
                throw ABIResolutionError.unsupportedDeclaration(
                    "An opaque result requires its resolved runtime value representation."
                )
            }
            return [opaqueResult.value.valueType.metadata]
        case .metatype(let instance), .existentialMetatype(let instance):
            if case .existentialMetatype = type {
                var underlying = instance
                var depth = 1
                while case .existentialMetatype(let nested) = underlying {
                    underlying = nested; depth += 1
                }
                if case .constrainedExistential(
                    let base,
                    let superclass,
                    let constraints,
                    let shape
                ) = underlying {
                    return [
                        try constrainedMetadata(
                            base: base,
                            superclass: superclass,
                            constraints: constraints,
                            shape: shape,
                            metatypeDepth: depth
                        )
                    ]
                }
            }
            let metadata = unsafeBitCast(
                try types(instance, packIndex: packIndex)[0],
                to: UnsafeRawPointer.self
            )
            let result: UnsafeRawPointer?
            if case .existentialMetatype = type {
                result = ABISwiftExistentialMetatypeMetadata(metadata)
            } else {
                result = ABISwiftMetatypeMetadata(metadata)
            }
            guard let result else {
                throw ABIResolutionError.metadataUnavailable(
                    "An existential metatype requires an existential instance type."
                )
            }
            return [unsafeBitCast(result, to: Any.Type.self)]
        default: break
        }
        if case .reference = type {
        } else if !Self.containsFunctionMetadata(type) {
            let name = try spelling(type, packIndex: packIndex)
            if let known = knownTypes[try Self.key(name)] { return [known] }
        }
        if case .tuple(let fields, let labels) = type {
            let groups = try fields.map { try types($0, packIndex: packIndex) }
            let elements = groups.flatMap { $0 }
            let names = groups.enumerated().flatMap { index, types in
                Array(repeating: labels?[index] ?? "", count: types.count)
            }
            let pointers = elements.map { Optional(unsafeBitCast($0, to: UnsafeRawPointer.self)) }
            let metadata = pointers.withUnsafeBufferPointer { pointers in
                if names.allSatisfy(\.isEmpty) {
                    return ABISwiftTupleTypeMetadata(pointers.baseAddress, pointers.count, nil)
                }
                return (names.joined(separator: " ") + " ").withCString {
                    ABISwiftTupleTypeMetadata(pointers.baseAddress, pointers.count, $0)
                }
            }
            guard let metadata else {
                throw ABIResolutionError.metadataUnavailable(
                    "The tuple exceeds Swift's metadata element count."
                )
            }
            return [unsafeBitCast(metadata, to: Any.Type.self)]
        }
        let descriptor: RuntimeNominalDescriptor
        let parameters: [SwiftFormalType]
        if case .reference(let reference, let arguments) = type {
            descriptor = reference
            parameters = arguments
        } else {
            let nominal = type.nominalDeclaration
            let declarationName: String
            if let nominal {
                declarationName = nominal.name; parameters = nominal.arguments
            } else if case .named(let name, let arguments) = type {
                declarationName = name; parameters = arguments
            } else {
                throw ABIResolutionError.metadataUnavailable(
                    "Cannot construct metadata for " + type.spelling + "."
                )
            }
            if let type = NSClassFromString(
                declarationName.hasPrefix("__C.")
                    ? String(declarationName.dropFirst(4)) : declarationName
            ),
                parameters.isEmpty
            {
                return [type]
            }
            if let declared = (try? Self.key(declarationName)).flatMap({
                anonymousContextDescriptors[$0]
            }) {
                descriptor = declared
            } else {
                do {
                    descriptor = try RuntimeNominalDescriptor(
                        resolver.runtime.resolve(
                            .init(
                                name: "nominal type descriptor for " + declarationName,
                                language: .swift,
                                kind: .data
                            ),
                            in: .automatic,
                            loading: .loadedOnly
                        )
                    )
                } catch ABIResolutionError.declarationNotFound where !undeclaredTypes.isEmpty {
                    // An undeclared caller type can be the one it declares.
                    throw ABIResolutionError.metadataUnavailable(
                        "Cannot resolve \(declarationName): no loaded image has the symbol of its "
                            + "nominal type descriptor. The requested signature names "
                            + undeclaredTypes.map { String(reflecting: $0) }.joined(separator: ", ")
                            + ", which the runtime spells by an anonymous context's address, as a "
                            + "private, fileprivate, or local declaration or a type within one, "
                            + "and whose declaration ABIBridge cannot establish. "
                            + swiftMissingAnonymousContextDeclaration
                            + " Keep the image's local symbols, or pass the value as a "
                            + "NativeSwiftValue or NativeSwiftBorrowedValue, which takes its type "
                            + "from the declaration."
                    )
                }
            }
        }
        let arguments: [NativeSwiftGenericArgument] = try parameters.map { parameter in
            let values = try types(parameter, packIndex: packIndex).map {
                NativeSwiftGenericArgument.type($0)
            }
            switch parameter {
            case .pack, .packValue: return .pack(values)
            default: if packIndex == nil && isPack(parameter) { return .pack(values) }
            }
            guard values.count == 1 else {
                throw ABIResolutionError.signatureMismatch(
                    .init(expected: "One type for " + parameter.spelling, found: [])
                )
            }
            return values[0]
        }
        let metadata = try SwiftGenericTypeMetadata(descriptor: descriptor, arguments: arguments)
        boundTypes.metadata.withLock { $0[ObjectIdentifier(metadata.value)] = metadata }
        return [metadata.value]
    }

    private static func containsFunctionMetadata(_ type: SwiftFormalType) -> Bool {
        switch type {
        case .function: true
        case .tuple(let fields, _): fields.contains(where: containsFunctionMetadata)
        default: false
        }
    }

    private func functionType(
        parameters: [SwiftFormalType],
        result: SwiftFormalType,
        failure: SwiftFormalType?,
        attributes: SwiftFunctionAttributes,
        packIndex: Int?
    ) throws -> Any.Type {
        var inputs: [Any.Type] = [], parameterFlags: [UInt32] = []
        func append(_ parameter: SwiftFormalType, flags: UInt32, packIndex: Int?) throws {
            if case .pack(let pattern, let shape) = parameter {
                for index in 0..<(try packCount(in: shape ?? pattern)) {
                    try append(pattern, flags: flags, packIndex: index)
                }
                return
            }
            if case .packValue(let fields) = parameter {
                for field in fields { try append(field, flags: flags, packIndex: packIndex) }
                return
            }
            let value: SwiftFormalType, ownership: UInt32
            switch parameter {
            case .inoutValue(let pointee): value = pointee; ownership = 1
            case .borrowing(let pointee): value = pointee; ownership = 2
            case .consuming(let pointee): value = pointee; ownership = 3
            default: value = parameter; ownership = 0
            }
            let values = try types(value, packIndex: packIndex)
            inputs += values
            parameterFlags += Array(repeating: flags | ownership, count: values.count)
        }
        for (index, parameter) in parameters.enumerated() {
            try append(
                parameter,
                flags: attributes.parameterFlags.isEmpty ? 0 : attributes.parameterFlags[index],
                packIndex: packIndex
            )
        }
        let results = try types(result, packIndex: packIndex)
        guard results.count == 1 else {
            throw ABIResolutionError.metadataUnavailable("A function requires one result type.")
        }
        let error = try failure.map { type in
            type.spelling == "Swift.Error" || type.spelling == "Error"
                ? (any Error).self : try types(type, packIndex: packIndex)[0]
        }
        let actor = try attributes.globalActor.map { try types($0, packIndex: packIndex)[0] }
        return try Self.functionType(
            parameters: inputs,
            parameterFlags: parameterFlags,
            result: results[0],
            failure: error,
            attributes: attributes,
            globalActor: actor
        )
    }

    static func functionType(
        parameters: [Any.Type],
        parameterFlags: [UInt32],
        result: Any.Type,
        failure: Any.Type?,
        attributes: SwiftFunctionAttributes,
        globalActor: Any.Type?
    ) throws -> Any.Type {
        guard parameters.count <= 0xffff else {
            throw ABIResolutionError.metadataUnavailable(
                "The function exceeds Swift's metadata parameter count."
            )
        }
        var flags = UInt(parameters.count)
        if attributes.isEscaping { flags |= 0x04000000 }
        if attributes.isAsync { flags |= 0x20000000 }
        if attributes.isSendable { flags |= 0x40000000 }
        if attributes.differentiability != .none { flags |= 0x08000000 }
        let hasParameterFlags = parameterFlags.contains { $0 != 0 }
        if hasParameterFlags { flags |= 0x02000000 }
        var extended = attributes.isolation.rawValue | (attributes.hasSendingResult ? 0x10 : 0)
        var thrownError: UnsafeRawPointer?
        if let failure, failure != Never.self {
            flags |= 0x01000000
            if failure != (any Error).self {
                extended |= 1
                thrownError = unsafeBitCast(failure, to: UnsafeRawPointer.self)
            }
        }
        if extended != 0 { flags |= 0x80000000 }
        if globalActor != nil { flags |= 0x10000000 }
        let pointers = parameters.map { Optional(unsafeBitCast($0, to: UnsafeRawPointer.self)) }
        let metadata = pointers.withUnsafeBufferPointer { inputs in
            parameterFlags.withUnsafeBufferPointer { parameterFlags in
                ABISwiftFunctionTypeMetadata(
                    flags,
                    inputs.baseAddress,
                    hasParameterFlags ? parameterFlags.baseAddress : nil,
                    unsafeBitCast(result, to: UnsafeRawPointer.self),
                    extended,
                    thrownError,
                    attributes.differentiability.rawValue,
                    globalActor.map { unsafeBitCast($0, to: UnsafeRawPointer.self) }
                )
            }
        }
        guard let metadata else {
            throw ABIResolutionError.metadataUnavailable(
                "The Swift runtime could not construct the function type."
            )
        }
        return unsafeBitCast(metadata, to: Any.Type.self)
    }

    func packCount(in type: SwiftFormalType) throws -> Int {
        var counts: [Int] = []
        func visit(_ type: SwiftFormalType) {
            switch type {
            case .objectiveCClass, .opaqueResult: break
            case .constrainedExistential(_, let superclass, let constraints, _):
                if let superclass { visit(superclass) }
                constraints.forEach { visit($0.value) }
            case .named(let name, let parameters):
                if let argument = arguments[String(name.prefix { $0 != "." })], argument.isPack {
                    counts.append(argument.types.count)
                }
                parameters.forEach(visit)
            case .nominal(_, let parameters), .reference(_, let parameters):
                parameters.forEach(visit)
            case .nested(let parent, _, let parameters, _): visit(parent); parameters.forEach(visit)
            case .associated(let base, _, _): visit(base)
            case .tuple(let fields, _), .packValue(let fields): fields.forEach(visit)
            case .function(let parameters, let result, let failure, let attributes):
                parameters.forEach(visit); visit(result); if let failure { visit(failure) }
                if let actor = attributes.globalActor { visit(actor) }
            case .foreignFunction(_, let parameters, let result):
                parameters.forEach(visit); visit(result)
            case .pack(let value, let shape): visit(shape ?? value)
            case .borrowing(let value), .consuming(let value), .inoutValue(let value),
                .metatype(let value), .existentialMetatype(let value):
                visit(value)
            }
        }
        visit(type)
        guard let count = counts.first, counts.allSatisfy({ $0 == count }) else {
            throw ABIResolutionError.signatureMismatch(
                .init(
                    expected: "Equal lengths for the packs in " + type.spelling,
                    found: counts.map(String.init)
                )
            )
        }
        return count
    }

    func spelling(_ type: SwiftFormalType, packIndex: Int? = nil) throws -> String {
        let packIndex = packIndex ?? packElementIndex
        switch type {
        case .constrainedExistential:
            return try swiftNativeTypeName(types(type, packIndex: packIndex)[0])
        case .objectiveCClass(let name): return name
        case .opaqueResult: return "some"
        case .named(let name, let parameters):
            if parameters.isEmpty && arguments[String(name.prefix { $0 != "." })] != nil {
                let resolved = try types(type, packIndex: packIndex)
                return try resolved.map(swiftNativeTypeName).joined(separator: ", ")
            }
            return name
                + (parameters.isEmpty
                    ? ""
                    : "<"
                        + (try parameters.map { try spelling($0, packIndex: packIndex) }).joined(
                            separator: ", "
                        ) + ">")
        case .nominal(let name, let parameters):
            return name
                + (parameters.isEmpty
                    ? ""
                    : "<"
                        + (try parameters.map { try spelling($0, packIndex: packIndex) }).joined(
                            separator: ", "
                        ) + ">")
        case .reference:
            return try types(type, packIndex: packIndex).map(swiftNativeTypeName).joined(
                separator: ", "
            )
        case .associated:
            return try types(type, packIndex: packIndex).map(swiftNativeTypeName).joined(
                separator: ", "
            )
        case .nested(let parent, let name, let parameters, let module):
            return try (module.map { "(extension in " + $0 + "):" } ?? "")
                + spelling(parent, packIndex: packIndex) + "." + name
                + (parameters.isEmpty
                    ? ""
                    : "<"
                        + parameters.map { try spelling($0, packIndex: packIndex) }.joined(
                            separator: ", "
                        ) + ">")
        case .tuple(let values, let labels):
            let fields = try values.enumerated().map { index, value in
                let type = try spelling(value, packIndex: packIndex)
                if type.isEmpty { return "" }
                return (labels?[index].isEmpty == false ? labels![index] + ": " : "") + type
            }
            return "(" + fields.filter { !$0.isEmpty }.joined(separator: ", ") + ")"
        case .pack(let value, let shape):
            return try (0..<packCount(in: shape ?? value)).map {
                try spelling(value, packIndex: $0)
            }.joined(separator: ", ")
        case .packValue(let elements):
            return "Pack{"
                + (try elements.map { try spelling($0, packIndex: packIndex) }).filter {
                    !$0.isEmpty
                }.joined(separator: ", ") + "}"
        case .inoutValue(let value), .borrowing(let value), .consuming(let value):
            return try spelling(value, packIndex: packIndex)
        case .metatype, .existentialMetatype:
            return try swiftNativeTypeName(types(type, packIndex: packIndex)[0])
        case .function(let values, let result, let failure, let attributes):
            let error = try failure.map { try spelling($0, packIndex: packIndex) }
            var attributes = attributes
            attributes.globalActor = try attributes.globalActor.map {
                try SwiftFormalType(spelling($0, packIndex: packIndex))
            }
            let parameters = try values.enumerated().map { index, value -> String in
                let name: String
                if let convention = value.argumentConvention {
                    let prefix =
                        switch convention.convention {
                        case .inoutValue: "inout "
                        case .borrowing: "__shared "
                        case .consuming: "__owned "
                        }
                    name = prefix + (try spelling(convention.value, packIndex: packIndex))
                } else {
                    name = try spelling(value, packIndex: packIndex)
                }
                return SwiftFormalType.parameterSpelling(
                    name,
                    flags: attributes.parameterFlags.isEmpty ? 0 : attributes.parameterFlags[index]
                )
            }
            return attributes.spelling + "(" + parameters.joined(separator: ", ") + ")"
                + (attributes.isAsync ? " async" : "")
                + (error.map {
                    $0 == "Swift.Never"
                        ? "" : $0 == "Swift.Error" ? " throws" : " throws(" + $0 + ")"
                } ?? "")
                + " -> " + (attributes.hasSendingResult ? "sending " : "")
                + (try spelling(result, packIndex: packIndex))
        case .foreignFunction(let convention, let values, let result):
            return "@convention(" + convention.rawValue + ") ("
                + (try values.map { try spelling($0, packIndex: packIndex) }).joined(
                    separator: ", "
                )
                + ") -> " + (try spelling(result, packIndex: packIndex))
        }
    }

    /// Whether a call converts a class reference between the requested type
    /// and the native type at this position.
    ///
    /// A call can pass a subclass instance where the native parameter takes a
    /// superclass, and wrap a nonoptional reference in Optional; a result
    /// converts the other way. Class references share one representation, so
    /// the conversion needs no lowering. Other types must match exactly.
    func convertsReference(
        _ actual: Any.Type,
        for formal: SwiftFormalType,
        isResult: Bool
    ) -> Bool {
        guard let native = try? types(formal).first else { return false }
        let nativeOptional = native as? any NativeOptionalValue.Type
        let requestedOptional = actual as? any NativeOptionalValue.Type
        let requested = requestedOptional?.wrappedType ?? actual
        // A result can also erase a native class reference to AnyObject.
        if isResult, requested == AnyObject.self, (nativeOptional?.wrappedType ?? native) is AnyClass {
            return nativeOptional == nil || requestedOptional != nil
        }
        // An adapter class marshals through its own representation, not as a
        // reference to itself.
        guard let nativeClass = (nativeOptional?.wrappedType ?? native) as? AnyClass,
            let requestedClass = requested as? AnyClass,
            !(requested is any ABIBridgeValue.Type),
            !(requested is any ABIBridgeSwiftValue.Type)
        else { return false }
        let (source, target) = isResult ? (nativeClass, requestedClass) : (requestedClass, nativeClass)
        let sourceIsOptional = (isResult ? nativeOptional : requestedOptional) != nil
        let targetIsOptional = (isResult ? requestedOptional : nativeOptional) != nil
        guard !sourceIsOptional || targetIsOptional,
            RuntimeObjectType(source)?.isSubclass(of: target) == true
        else { return false }
        return source != target || sourceIsOptional != targetIsOptional
    }

    func resultType(_ actual: Any.Type, for formal: SwiftFormalType) throws -> Any.Type {
        if SwiftGenericCallPlan.runtimeHandle(actual) != nil {
            return try types(formal)[0]
        }
        let canonical = try canonicalType(of: formal)
        if case .tuple = canonical {
            let plan = try SwiftGenericCallPlan.tuple(
                canonical,
                actual: actual,
                binding: self,
                position: .result
            )
            try plan.validateOwnedResult()
            return plan.nativeMetadata
        }
        if try closureFunction(canonical, for: actual) != nil {
            try validateArgument(actual, for: canonical, position: .result)
            return try types(canonical)[0]
        }
        let optional = actual as? any NativeOptionalValue.Type
        if (optional?.wrappedType ?? actual) == AnyObject.self {
            let native = try types(formal)[0]
            let nativeOptional = native as? any NativeOptionalValue.Type
            if (optional != nil) == (nativeOptional != nil),
                (nativeOptional?.wrappedType ?? native) is AnyClass
            {
                return native
            }
        }
        try validate(actual, for: formal)
        return actual
    }

    func validate(_ type: Any.Type, for formal: SwiftFormalType, packIndex: Int? = nil) throws {
        switch formal {
        case .objectiveCClass, .opaqueResult:
            guard try type == types(formal)[0] else {
                throw ABIResolutionError.signatureMismatch(
                    .init(expected: formal.spelling, found: [String(reflecting: type)])
                )
            }
            return
        default: break
        }
        if let convention = formal.argumentConvention {
            guard let argument = type as? any SwiftConventionArgument.Type,
                argument.convention == convention.convention
            else {
                throw ABIResolutionError.signatureMismatch(
                    .init(
                        expected: formal.spelling + " with its Swift argument wrapper",
                        found: [String(reflecting: type)]
                    )
                )
            }
            return try validate(argument.wrappedType, for: convention.value, packIndex: packIndex)
        }
        let expected = try spelling(formal, packIndex: packIndex)
        let actual: String
        if case .function = formal {
            actual = try swiftFunctionTypeName(type)
        } else {
            actual = try swiftNativeTypeName(type)
        }
        guard try Self.key(expected) != Self.key(actual) else { return }
        // Names that disagree can still name one type: the runtime spells a
        // private or local type by its anonymous context's address, and a
        // declaration by its private or local discriminator. The metadata
        // that the declared type resolves to decides, the same resolution
        // that reference conversions and closure plans make before this.
        let mismatch = ABIResolutionError.signatureMismatch(
            .init(expected: expected, found: [actual])
        )
        let host = (type as? any SwiftClosureValue.Type)?.swiftFunctionType ?? type
        let native: Any.Type
        do {
            native = try types(formal, packIndex: packIndex)[0]
        } catch {
            // Neither names nor metadata decide for a private host type whose
            // declaration is not established.
            let names = (try? Self.anonymousContextTypes(in: host)) ?? []
            if names.contains(where: { type in undeclaredTypes.contains { $0 == type } }) {
                throw error
            }
            throw mismatch
        }
        guard native == host else { throw mismatch }
    }

    /// The structs, enums, and classes that anonymous contexts declare and
    /// that `type` names, as itself or within its generic arguments, tuple
    /// elements, function types, metatypes, or parameterized existentials.
    private static func anonymousContextTypes(in type: Any.Type) throws -> [Any.Type] {
        if let tuple = RuntimeTupleMetadata(type) {
            return try tuple.elements.flatMap { try anonymousContextTypes(in: $0.type) }
        }
        if runtimeMetadataKind(type) == .function {
            let info = try RuntimeFunctionMetadata(type)
            let failure: [Any.Type] = info.extendedFlags & 1 != 0 ? [info.failure] : []
            let actor: [Any.Type] = info.globalActor.map { [$0] } ?? []
            return try ([info.result] + info.parameters + failure + actor)
                .flatMap(anonymousContextTypes)
        }
        if let metatype = RuntimeMetatypeMetadata(type), let instance = metatype.instance {
            return try anonymousContextTypes(in: instance)
        }
        let pointer = unsafeBitCast(type, to: UnsafeRawPointer.self)
        var failure: OpaquePointer?
        guard let metadata = ABICopySwiftTypeMetadata(pointer, &failure) else {
            throw ABIResolutionError.metadataUnavailable(
                consumeRuntimeCallFailure(failure, domain: "ABIBridge.SwiftMetadata")
                    .localizedDescription
            )
        }
        defer { ABIReleaseSwiftTypeMetadata(metadata) }
        // The arguments of a generic nominal type or a parameterized
        // existential, with each pack's elements.
        let arguments = (0..<ABISwiftTypeMetadataArgumentCount(metadata)).flatMap { index in
            (0..<ABISwiftTypeMetadataArgumentElementCount(metadata, index)).map { element in
                unsafeBitCast(
                    ABISwiftTypeMetadataArgumentElement(metadata, index, element)!,
                    to: Any.Type.self
                )
            }
        }
        var types = try arguments.flatMap(anonymousContextTypes)
        if ABISwiftTypeIsDeclaredInAnonymousContext(pointer) { types.append(type) }
        return types
    }

    /// The `valueABIs` layout of a closed value of a host type. Class
    /// references keep passing as pointers, with their reference conversions.
    func explicitHostValueType(_ type: Any.Type) throws -> RuntimeValueType? {
        type is AnyClass ? nil : try explicitValueType(type)
    }

    /// The storage of a closed host Optional whose payload, within any
    /// Optionals, has a `valueABIs` layout or is a tuple with an element that
    /// has one, as runtime values lower such an Optional. Call it after
    /// `validateInferredHostValue`: an adapter payload's Optional need not
    /// match the native Optional's layout.
    func explicitHostOptionalType(_ type: Any.Type) throws -> RuntimeValueType? {
        guard let optional = type as? any NativeOptionalValue.Type else { return nil }
        let wrapped = optional.wrappedType
        guard let payload = try explicitHostLayout(wrapped) ?? explicitHostTupleType(wrapped)
        else { return nil }
        return try SwiftValueSchema.optionalStorage(
            of: type,
            wrapped: payload,
            wrappedType: wrapped
        )
    }

    /// The storage of a closed host tuple with an element that has a
    /// `valueABIs` layout, as an Optional payload stores it: the tuple's
    /// other elements keep their own Swift storage.
    private func explicitHostTupleType(_ type: Any.Type) throws -> RuntimeValueType? {
        guard let tuple = RuntimeTupleMetadata(type), try hasExplicitHostField(type) else {
            return nil
        }
        func field<Element>(_ element: Element.Type) throws -> RuntimeValueType {
            if let explicit = try explicitHostLayout(element) ?? explicitHostTupleType(element) {
                return explicit
            }
            guard !(element is any ABIBridgeValue.Type) || element is any ABIBridgeSwiftValue.Type,
                !(element is any SwiftClosureValue.Type)
            else {
                throw ABIResolutionError.unsupportedDeclaration(
                    "Tuple elements require their native Swift storage representation."
                )
            }
            return try SwiftValueSchema.host(Element.self, position: .nested).type
        }
        let fields = try tuple.elements.map { try _openExistential($0.type, do: field) }
        func layout<Value>(_ value: Value.Type) throws -> RuntimeValueType {
            try tuple.layout(for: value, fields: fields)
        }
        return try _openExistential(type, do: layout)
    }

    /// The `valueABIs` layout of a validated closed host value: its own
    /// entry, or its Optional payload's.
    func explicitHostLayout(_ type: Any.Type) throws -> RuntimeValueType? {
        try explicitHostValueType(type) ?? explicitHostOptionalType(type)
    }

    /// Inference reads the metadata it lowers, so it describes a declaration
    /// only through the declaration's own formal type. A closed host value
    /// can be an adapter with another Swift name, which says nothing about the
    /// declaration's convention. A tuple element's `valueABIs` layout
    /// describes it; an Optional payload lowers through its type's own codec.
    func validateInferredHostValue(_ type: Any.Type, for formal: SwiftFormalType) throws {
        guard SwiftInferredValue.lowersByInference(type) else { return }
        func validate(_ host: Any.Type, _ native: Any.Type, inOptional: Bool) throws {
            if host == native { return }
            if let host = RuntimeTupleMetadata(host), let native = RuntimeTupleMetadata(native),
                host.elements.count == native.elements.count
            {
                for (host, native) in zip(host.elements, native.elements) {
                    try validate(host.type, native.type, inOptional: inOptional)
                }
                return
            }
            if let host = host as? any NativeOptionalValue.Type,
                let native = native as? any NativeOptionalValue.Type
            {
                return try validate(host.wrappedType, native.wrappedType, inOptional: true)
            }
            guard SwiftInferredValue.lowersByInference(host),
                try inOptional || explicitHostValueType(host) == nil
            else { return }
            throw ABIResolutionError.metadataUnavailable(
                "ABIBridge infers the Swift calling convention of a value only from its declaration's formal type, \(String(reflecting: native)); the host type \(String(reflecting: host)) is an adapter. Describe it with \(inOptional ? "" : "valueABIs or ")an ABIBridgeSwiftValue conformance."
            )
        }
        try validate(type, types(formal)[0], inOptional: false)
    }

    func hasExplicitHostField(_ type: Any.Type) throws -> Bool {
        guard let tuple = RuntimeTupleMetadata(type) else { return false }
        return try tuple.elements.contains {
            try explicitHostLayout($0.type) != nil || hasExplicitHostField($0.type)
        }
    }

    /// The native type of the closed formal type `formal` when the caller's
    /// types include it, which establishes it without a lookup or a metadata
    /// accessor. Nil for another type, and for a type that is spelled through
    /// its metadata, such as a metatype or an existential.
    func knownType(_ formal: SwiftFormalType) -> Any.Type? {
        func isSpelledByName(_ type: SwiftFormalType) -> Bool {
            switch type {
            case .named(let name, let arguments):
                (!arguments.isEmpty || self.arguments[String(name.prefix { $0 != "." })] == nil)
                    && arguments.allSatisfy(isSpelledByName)
            case .nominal(_, let arguments): arguments.allSatisfy(isSpelledByName)
            case .nested(let parent, _, let arguments, _):
                isSpelledByName(parent) && arguments.allSatisfy(isSpelledByName)
            case .tuple(let fields, _): fields.allSatisfy(isSpelledByName)
            case .objectiveCClass: true
            default: false
            }
        }
        guard isSpelledByName(formal), !dependsOnParameters(formal),
            let key = try? Self.key(formal.spelling)
        else { return nil }
        return knownTypes[key]
    }

    func explicitValueType(_ type: Any.Type) throws -> RuntimeValueType? {
        guard let abi = valueABIs[ObjectIdentifier(type)] else { return nil }
        // Without this entry, an Optional's storage follows its payload's.
        let wrapped = (type as? any NativeOptionalValue.Type)?.wrappedType
        return try SwiftValueSchema.explicitValueLayout(
            of: type,
            abi: abi,
            source: "The valueABIs entry"
        ) {
            try wrapped.flatMap { try explicitHostLayout($0) ?? explicitHostTupleType($0) }
        }
    }

    func runtimeValuePlan(
        metadata: Any.Type,
        type: RuntimeValueType,
        nativeTuple: SwiftTupleValuePlan? = nil,
        nativeClosure: SwiftGenericClosurePlan? = nil
    ) throws -> SwiftRuntimeValuePlan {
        try SwiftRuntimeValuePlan(
            metadata: metadata,
            type: type,
            resolver: resolver,
            retaining: images + typeOwners.flatMap(\.codeImages),
            knownTypes: typeOwners,
            nativeTuple: nativeTuple,
            nativeClosure: nativeClosure
        )
    }

    func storedClosurePlan(metadata: Any.Type, as host: Any.Type) throws -> SwiftGenericClosurePlan {
        try SwiftGenericClosurePlan.storedValue(
            swiftStoredFunction(metadata) ?? metadata, as: host,
            resolver: resolver, retaining: images + typeOwners.flatMap(\.codeImages)
        )
    }

    /// The function type that a host closure lowers, unwrapping the formal
    /// Optional of an Optional closure.
    func closureFunction(
        _ formal: SwiftFormalType,
        for actual: Any.Type
    ) throws -> (function: SwiftFormalType, closure: any SwiftClosureValue.Type)? {
        guard let closure = actual as? any SwiftClosureValue.Type else { return nil }
        var function = formal
        if closure.isOptional {
            let wrappedHost = (actual as? any NativeOptionalValue.Type)?.wrappedType
            guard (wrappedHost as? any SwiftClosureValue.Type)?.isOptional != true else {
                throw ABIResolutionError.unsupportedDeclaration(
                    "Nested Optional closures are unsupported: \(String(reflecting: actual))."
                )
            }
            let canonical = try canonicalType(of: formal)
            guard let wrapped = canonical.optionalWrapped else {
                // An Optional handle could pass nil to a nonoptional closure.
                if case .function = canonical {
                    throw ABIResolutionError.signatureMismatch(
                        .init(expected: canonical.spelling, found: [String(reflecting: actual)])
                    )
                }
                return nil
            }
            function = try canonicalType(of: wrapped)
        }
        guard case .function = function else { return nil }
        return (function, closure)
    }

    /// - Parameter position: `.parameter` for a whole argument, or the
    ///   position of a tuple element.
    func validateArgument(
        _ actual: Any.Type,
        for formal: SwiftFormalType,
        position: SwiftValuePosition
    ) throws {
        if let (function, closure) = try closureFunction(formal, for: actual) {
            _ = try SwiftGenericCallPlan.closure(
                function,
                signature: SwiftFunctionSignature(closure.swiftFunctionType),
                binding: self
            )
        } else if SwiftGenericCallPlan.runtimeHandle(actual) != nil {
            _ = try types(formal)
        } else {
            let canonical = try canonicalType(of: formal)
            if case .tuple = canonical {
                _ = try SwiftGenericCallPlan.tuple(
                    canonical,
                    actual: actual,
                    binding: self,
                    position: position
                )
                return
            }
            try validate(actual, for: formal)
        }
    }
}
