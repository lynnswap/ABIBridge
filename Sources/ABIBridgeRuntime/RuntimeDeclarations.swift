import Foundation

/// The source language of a native declaration.
public enum NativeLanguage: Sendable, Hashable {
    /// A Swift declaration, including its module qualification.
    case swift
    /// An Objective-C selector, interpreted through the Objective-C runtime.
    case objc
    /// A C linker name, without the leading Mach-O underscore.
    case c
    /// A demangled C++ declaration.
    case cxx
}

/// The storage expected at a native symbol's address.
public enum NativeSymbolKind: Sendable, Hashable {
    /// Code in a section marked as containing instructions.
    case function
    /// Non-instruction storage, excluding thread-local descriptors and templates. This does not establish a value's layout.
    case data
    /// Constant data holding a C++ virtual table.
    case vtable
}

/// Identifies one load of an image in the current process.
///
/// A generation distinguishes an unloaded image from a later image at the same address. Constructing this value does not acquire a loader reference.
public struct NativeImageIdentity: Sendable, Hashable {
    /// The address of the loaded Mach-O header.
    public let headerAddress: UInt64
    /// The displacement added to the image's unslid virtual addresses.
    public let slide: Int64
    /// The process-local generation assigned when the image was loaded.
    public let loadGeneration: UInt64
    /// The build UUID, when the image contains an LC_UUID command.
    public let uuid: UUID?

    /// Creates an identity from information supplied by a loader.
    ///
    /// - Parameters:
    ///   - headerAddress: The in-process Mach-O header address.
    ///   - slide: The displacement from link-time virtual addresses.
    ///   - loadGeneration: An identifier for this particular load.
    ///   - uuid: The image's optional build UUID.
    public init(headerAddress: UInt64, slide: Int64, loadGeneration: UInt64, uuid: UUID? = nil) {
        self.headerAddress = headerAddress
        self.slide = slide
        self.loadGeneration = loadGeneration
        self.uuid = uuid
    }
}

/// How a symbol name is represented, independently of its source language.
public enum NativeSymbolNameForm: Int32, Sendable, Hashable {
    /// A source-level declaration, interpreted using its language.
    case source = 0
    /// An exact linker spelling, such as a mangled C++ or Swift name. Mach-O's leading underscore is added exactly once without inspecting the name.
    case linker = 1
    /// An exact symbol-table spelling, including Mach-O's leading underscore.
    case machO = 2
}

// Swift String equality merges canonically equivalent spellings. Native
// declaration lookup and its prepared results must agree on the original bytes.
package struct NativeSymbolSpelling: Sendable, Hashable {
    private let name: String

    package init(_ name: String) { self.name = name }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        var bytes = name
        bytes.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

/// A name, representation, language, and storage requirement for symbol lookup.
///
/// Prefer complete source-level declarations for C++ and Swift. Source lookup normalizes punctuation spacing while preserving identifier boundaries. Exact-name initializers bypass that normalization. A name alone does not determine calling convention or ownership. Equality and hashing preserve the name's UTF-8 bytes, even for canonically equivalent Unicode strings.
public struct NativeDeclaration: Sendable, Hashable {
    /// The name or complete declaration to match.
    public let name: String
    /// The language used for source lookup; metadata only for exact spellings.
    public let language: NativeLanguage
    /// The required storage kind.
    public let kind: NativeSymbolKind
    /// Whether the name is a source declaration or an exact native spelling.
    public let nameForm: NativeSymbolNameForm

    /// Describes a symbol to resolve.
    ///
    /// - Parameters:
    ///   - name: A C name, demangled Swift/C++ declaration, or selector.
    ///   - language: The declaration's source language.
    ///   - kind: The storage requirement, defaulting to executable code.
    public init(
        name: String,
        language: NativeLanguage,
        kind: NativeSymbolKind = .function
    ) {
        self.init(name: name, language: language, kind: kind, nameForm: .source)
    }

    /// Describes an exact linker spelling without demangling or normalization.
    ///
    /// Use the source-level initializer for ordinary lookup. This escape hatch distinguishes ABI variants with identical demangled declarations.
    /// - Parameters:
    ///   - linkerName: The exact linker name; any existing underscore is preserved.
    ///   - language: The declaration's source language, retained as metadata.
    ///   - kind: The required storage kind.
    public init(linkerName: String, language: NativeLanguage, kind: NativeSymbolKind = .function) {
        self.init(name: linkerName, language: language, kind: kind, nameForm: .linker)
    }

    /// Describes the literal spelling stored in a Mach-O symbol table.
    ///
    /// No prefix is added or removed, and no name normalization is performed.
    /// - Parameters:
    ///   - machOName: The complete symbol-table spelling.
    ///   - language: The declaration's source language, retained as metadata.
    ///   - kind: The required storage kind.
    public init(machOName: String, language: NativeLanguage, kind: NativeSymbolKind = .function) {
        self.init(name: machOName, language: language, kind: kind, nameForm: .machO)
    }

    package init(
        name: String,
        language: NativeLanguage,
        kind: NativeSymbolKind,
        nameForm: NativeSymbolNameForm
    ) {
        self.name = name
        self.language = language
        self.kind = kind
        self.nameForm = nameForm
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.language == rhs.language, lhs.kind == rhs.kind, lhs.nameForm == rhs.nameForm
        else { return false }
        return NativeSymbolSpelling(lhs.name) == NativeSymbolSpelling(rhs.name)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(language)
        hasher.combine(kind)
        hasher.combine(nameForm)
        hasher.combine(NativeSymbolSpelling(name))
    }

    /// Describes a C++ vtable using its qualified source-level type name.
    ///
    /// The resolver supplies the descriptive symbol spelling. The resulting address is the vtable symbol, not an inferred address point or first slot.
    /// - Parameter typeName: A qualified C++ type name, such as `Example::Renderer`.
    public init(vtableFor typeName: String) {
        self.init(name: "vtable for \(typeName)", language: .cxx, kind: .vtable)
    }
}

/// Failures encountered while locating images, declarations, or ABI information.
public enum ABIResolutionError: Error, Sendable, Hashable {
    /// The catalog or a registered image is not currently available for lookup.
    case imageUnavailable
    /// No currently loaded image matches the requested scope.
    case imageNotLoaded
    /// dyld could not acquire an explicit target. The original loader diagnostic is preserved.
    case imageLoadFailed(target: String, message: String)
    /// More than one image matches a framework name; select a concrete path.
    case ambiguousImage(candidates: [String])
    /// A target cannot be represented as a framework name or executable file URL.
    case invalidImageTarget(String)
    /// None of the available symbol sources contains the declaration.
    case declarationNotFound(NativeDeclaration)
    /// The receiver's Objective-C class hierarchy has no ivar with this name.
    case ivarNotFound(name: String, className: String)
    /// Multiple distinct definitions match; candidates identify the competing symbols or images.
    case ambiguousDeclaration(NativeDeclaration, candidates: [String])
    /// Available signature information disagrees with the requested signature.
    case signatureMismatch(SignatureMismatch)

    /// Structured details about a requested signature that cannot be prepared.
    public struct SignatureMismatch: Sendable, Hashable {
        /// The part of the signature that disagrees with the available metadata.
        public enum Position: Sendable, Hashable {
            /// The complete signature, labels, layout, or calling convention.
            case signature
            /// A zero-based explicit argument, excluding an implicit receiver.
            case argument(Int)
            case result
            case argumentCount
            /// The implicit receiver, `self`.
            case receiver
        }

        /// The original request, when the failure occurred during declaration lookup.
        public let declaration: NativeDeclaration?
        public let position: Position
        /// The caller's requested type or other signature requirement.
        public let expected: String
        /// Available native encodings, signature descriptions, or diagnostics.
        public let found: [String]

        public init(
            declaration: NativeDeclaration? = nil,
            position: Position = .signature,
            expected: String,
            found: [String]
        ) {
            self.declaration = declaration
            self.position = position
            self.expected = expected
            self.found = found
        }

        package func inContext(_ declaration: NativeDeclaration, at position: Position) -> Self {
            .init(declaration: declaration, position: position, expected: expected, found: found)
        }

        package func at(_ position: Position) -> Self {
            .init(declaration: declaration, position: position, expected: expected, found: found)
        }
    }
    /// The operation cannot interpret this kind of declaration.
    ///
    /// When Swift function or member lookup rejects a candidate for this
    /// reason, the message begins with the candidate's declaration.
    case unsupportedDeclaration(String)
    /// Requested native metadata is unavailable.
    ///
    /// When Swift function or member lookup rejects a candidate for this
    /// reason, the message begins with the candidate's declaration.
    case metadataUnavailable(String)
    /// An image was unloaded or replaced before a loader reference could be acquired.
    case imageChanged
    /// A native address is null, unreadable, or outside the storage required by the operation.
    case invalidAddress
}

extension ABIResolutionError: LocalizedError, CustomStringConvertible {
    /// A message that names the image or declaration involved and the details
    /// the case carries.
    ///
    /// A signature mismatch reports its position and what was expected and
    /// found. ``unsupportedDeclaration(_:)`` and ``metadataUnavailable(_:)``
    /// report their messages unchanged, including any missing evidence and
    /// the ABI description to supply.
    public var description: String {
        switch self {
        case .imageUnavailable:
            "The image catalog or a registered image is not currently available for lookup."
        case .imageNotLoaded:
            "No loaded image matches the requested scope."
        case .imageLoadFailed(let target, let message):
            "Cannot load \(target): \(message)"
        case .ambiguousImage(let candidates):
            "More than one image matches the framework name: "
                + candidates.joined(separator: ", ") + ". Select one by its path."
        case .invalidImageTarget(let target):
            "The image target \(target) is not a valid framework name, install name, or file URL."
        case .declarationNotFound(let declaration):
            "Cannot find \(declaration.name)."
        case .ivarNotFound(let name, let className):
            "\(className) and its superclasses have no ivar named \(name)."
        case .ambiguousDeclaration(let declaration, let candidates):
            "More than one definition matches \(declaration.name): "
                + candidates.joined(separator: ", ") + "."
        case .signatureMismatch(let mismatch):
            mismatch.description
        case .unsupportedDeclaration(let reason), .metadataUnavailable(let reason):
            reason
        case .imageChanged:
            "The image was unloaded or replaced before a loader reference could be acquired."
        case .invalidAddress:
            "The address of the matching symbol does not hold the requested kind of storage."
        }
    }

    /// The same message as ``description``.
    public var errorDescription: String? { description }

    /// The loader's diagnostic for ``imageLoadFailed(target:message:)``, or
    /// nil for the other cases.
    public var failureReason: String? {
        guard case .imageLoadFailed(_, let message) = self else { return nil }
        return message
    }
}

extension ABIResolutionError.SignatureMismatch: CustomStringConvertible {
    /// A message that names the declaration, when known, the position, and
    /// what was expected and found.
    public var description: String {
        let subject =
            declaration.map { "\($0.name) does not match the requested signature" }
            ?? "The requested signature does not match"
        let text = subject + position.phrase + ": " + difference
        return text.hasSuffix(".") ? text : text + "."
    }

    /// The mismatch as one entry of a list that compares several
    /// declarations with the request.
    package var summary: String {
        (declaration?.name ?? "The requested signature") + position.phrase + ": " + difference
    }

    private var difference: String {
        found.isEmpty
            ? "expected \(expected)"
            : "expected \(expected), found \(found.joined(separator: "; "))"
    }
}

extension ABIResolutionError.SignatureMismatch.Position {
    /// Where the mismatch is, as a phrase that follows the signature.
    fileprivate var phrase: String {
        switch self {
        case .signature: ""
        case .argument(let index): " at argument \(index)"
        case .result: " at the result"
        case .argumentCount: " in the argument count"
        case .receiver: " at self"
        }
    }
}
