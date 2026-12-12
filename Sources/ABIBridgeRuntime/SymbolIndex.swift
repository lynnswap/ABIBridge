import ABIBridgeCore
import ABIBridgeCore.Backend
import Foundation
import Darwin
import MachO
import MachOKit
import Synchronization

package struct IndexedSymbol: Hashable, Sendable {
    package let name: String
    package let address: UInt64
    package let source: RuntimeSymbol.Source

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.address == rhs.address && lhs.source == rhs.source
            && lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(address)
        hasher.combine(source)
    }
}

package struct SymbolSection {
    package let range: Range<UInt64>
    package let code: Bool
    package let vtable: Bool
    package let threadLocal: Bool

    package func accepts(_ kind: RuntimeSymbolKind) -> Bool {
        guard !threadLocal else { return false }
        switch kind {
        case .function: return code
        case .data: return !code
        case .vtable: return vtable
        }
    }
}

package enum DeclarationKey {
    // These are exactly the prefixes accepted by the native demanglers.
    package static func symbolPrefixes(for language: RuntimeLanguage) -> [String] {
        switch language {
        case .cxx: ["__Z", "_Z"]
        case .swift: ["_$s", "_$S", "$s", "$S"]
        default: []
        }
    }

    package static func fingerprint(_ key: [UInt8]) -> Int {
        var hasher = Hasher()
        key.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    package static func make(_ declaration: String, language: RuntimeLanguage) -> [UInt8] {
        make(language == .swift ? canonicalCollections(declaration) : declaration)
    }

    private static let collectionSpelling = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.])Swift\.(Array|Dictionary|Optional)\s*<"#
    )

    // Swift runtime and toolchain demanglers use both nominal and sugared
    // spellings. Normalize only Swift's three language-defined type sugars.
    private static func canonicalCollections(_ source: String) -> String {
        guard source.contains("Swift.") else { return source }
        var remaining = source
        var result = ""
        while let match = collectionSpelling.firstMatch(
            in: remaining,
            range: NSRange(remaining.startIndex..., in: remaining)
        ),
            let range = Range(match.range, in: remaining),
            let kindRange = Range(match.range(at: 1), in: remaining)
        {
            let opening = remaining.index(before: range.upperBound)
            var depth = 0
            var previous: Character?
            var closing: String.Index?
            for index in remaining[opening...].indices {
                let character = remaining[index]
                if character == "<" {
                    depth += 1
                } else if character == ">", previous != "-" {
                    depth -= 1
                    if depth == 0 { closing = index; break }
                }
                previous = character
            }
            guard let closing else { break }
            let fields = SwiftGenericSyntax.split(remaining[range.upperBound..<closing]).map {
                canonicalCollections($0.trimmingCharacters(in: .whitespaces))
            }
            let replacement: String
            switch remaining[kindRange] {
            case "Array" where fields.count == 1: replacement = "[" + fields[0] + "]"
            case "Dictionary" where fields.count == 2:
                replacement = "[" + fields[0] + ": " + fields[1] + "]"
            case "Optional" where fields.count == 1:
                let wrapped = fields[0]
                replacement =
                    (SwiftFormalSyntax.topLevelArrow(in: wrapped) == nil
                        ? wrapped : "(" + wrapped + ")") + "?"
            default: return result + remaining
            }
            result += remaining[..<range.lowerBound] + replacement
            remaining = String(remaining[remaining.index(after: closing)...])
        }
        return result + remaining
    }

    package static func make(_ declaration: String) -> [UInt8] {
        var key: [UInt8] = []
        key.reserveCapacity(declaration.utf8.count * 2)
        var inIdentifier = false
        for byte in declaration.utf8 {
            if (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122) || byte == 95
            {
                if !inIdentifier { key.append(0) }
                key.append(byte)
                inIdentifier = true
            } else if (byte >= 9 && byte <= 13) || byte == 32 {
                inIdentifier = false
            } else {
                key.append(0)
                key.append(byte)
                inIdentifier = false
            }
        }
        return key
    }

    package static func demangle(_ raw: String, language: RuntimeLanguage) -> String? {
        switch language {
        case .c: return raw.hasPrefix("_") ? String(raw.dropFirst()) : raw
        case .cxx, .swift:
            let decoded = raw.withCString {
                language == .cxx ? ABICopyDemangledCXXName($0) : ABICopyDemangledSwiftName($0)
            }
            guard let decoded else { return nil }
            defer { ABIFreeString(decoded) }
            return String(cString: decoded)
        case .objectiveC: return nil
        }
    }
}

// Coverage describes names read from a source, independently of symbol kind.
// A filtered scan must not mark other names or owners as already loaded.
package enum SymbolCandidateScope: Hashable {
    case exact([UInt8])
    case language(RuntimeLanguage)
    case swiftModule(String)
    case swiftFallback
    case cxxOwner(String)
}

package struct SymbolQuery {
    package let declaration: RuntimeDeclaration
    package let exactName: String?
    package let key: [UInt8]
    package let fingerprint: Int
    package let filter: CXXSymbolFilter?
    package let swiftModule: SwiftModuleFilter?
    package let candidateScope: SymbolCandidateScope
    private let exactNeedle: [CChar]
    private let prefixes: [[CChar]]

    package init(_ declaration: RuntimeDeclaration) {
        self.init(declaration, module: nil)
    }

    /// - Parameter module: The module whose symbols a Swift source-name query
    ///   reads instead of the declaration's own, such as the module of a
    ///   conforming type, whose name starts the mangling of its witnesses.
    package init(_ declaration: RuntimeDeclaration, module: String?) {
        self.declaration = declaration
        swiftModule =
            declaration.language == .swift && declaration.nameForm == .source
            ? module.flatMap(SwiftModuleFilter.init(module:)) ?? SwiftModuleFilter(declaration.name)
            : nil
        if declaration.nameForm != .source || declaration.language == .c {
            let name = declaration.nameForm == .machO ? declaration.name : "_" + declaration.name
            exactName = name
            key = Array(name.utf8)
            fingerprint = 0
            filter = nil
            candidateScope = .exact(key)
            exactNeedle = key.contains(0) ? [] : Array(name.utf8CString)
        } else {
            exactName = nil
            key = DeclarationKey.make(declaration.name, language: declaration.language)
            fingerprint = DeclarationKey.fingerprint(key)
            filter = declaration.language == .cxx ? CXXSymbolFilter(declaration.name) : nil
            if let module = swiftModule?.module {
                candidateScope = .swiftModule(module)
            } else if let owner = filter?.fragments.first {
                candidateScope = .cxxOwner(owner)
            } else {
                candidateScope = .language(declaration.language)
            }
            exactNeedle = []
        }
        prefixes = DeclarationKey.symbolPrefixes(for: declaration.language).map {
            Array($0.utf8CString)
        }
    }

    package func acceptsCandidate(_ raw: UnsafePointer<CChar>) -> Bool {
        if exactName != nil {
            return !exactNeedle.isEmpty
                && exactNeedle.withUnsafeBufferPointer { strcmp(raw, $0.baseAddress!) == 0 }
        }
        guard
            prefixes.contains(where: { prefix in
                prefix.withUnsafeBufferPointer { strncmp(raw, $0.baseAddress!, $0.count - 1) == 0 }
            })
        else { return false }
        return (swiftModule?.matches(raw) ?? true) && (filter?.matchesOwner(raw) ?? true)
    }
}

package struct SymbolCandidateMatcher {
    private var storage: [CChar] = [0]
    private var exactOffsets: [Int] = []
    private var ownerOffsets: [Int] = []
    private var allCXX = false
    private var swiftQueries: [SymbolQuery] = []

    package init(_ queries: [SymbolQuery]) {
        for query in queries {
            switch query.candidateScope {
            case .exact(let bytes):
                guard !bytes.contains(0) else { continue }
                exactOffsets.append(storage.count)
                storage += bytes.map { CChar(bitPattern: $0) } + [0]
            case .cxxOwner(let owner):
                ownerOffsets.append(storage.count)
                storage += owner.utf8CString
            case .language(.cxx):
                allCXX = true
            case .swiftModule, .swiftFallback, .language(.swift):
                swiftQueries.append(query)
            default:
                break
            }
        }
    }

    package func withMatcher<Value>(
        _ body: (_ accepts: (UnsafePointer<CChar>) -> Bool) -> Value
    ) -> Value {
        storage.withUnsafeBufferPointer { bytes in
            let strings = bytes.baseAddress!
            return body { name in
                for offset in exactOffsets {
                    if strcmp(name, strings + offset) == 0 { return true }
                }
                if name.pointee == 95,
                    name[1] == 90 || (name[1] == 95 && name[2] == 90)
                {
                    if allCXX { return true }
                    for offset in ownerOffsets {
                        if strstr(name, strings + offset) != nil { return true }
                    }
                    return false
                }
                var swiftName = name
                if swiftName.pointee == 95 { swiftName += 1 }
                guard swiftName.pointee == 36,
                    swiftName[1] == 115 || swiftName[1] == 83
                else { return false }
                return swiftQueries.contains { $0.acceptsCandidate(name) }
            }
        }
    }
}

package struct SwiftModuleFilter {
    package let module: String
    private let prefix: [CChar]

    package init?(_ declaration: String) {
        var name = declaration.trimmingCharacters(in: .whitespacesAndNewlines)
        let markers = [
            "nominal type descriptor for ", "protocol descriptor for ",
            "type metadata accessor for ", "type metadata for ",
            "async function pointer to ", "property descriptor for ",
            "method descriptor for ", "dispatch thunk of ", "static ",
        ]
        while let marker = markers.first(where: { name.hasPrefix($0) }) {
            name.removeFirst(marker.count)
        }
        // An extension's mangling starts with the extended type's module.
        name = SymbolIndex.extensionMemberName(name) ?? name
        guard let dot = name.firstIndex(of: ".") else { return nil }
        self.init(module: String(name[..<dot]))
    }

    package init?(module: String) {
        guard module.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
        else { return nil }
        self.module = module
        prefix = Array((String(module.utf8.count) + module).utf8CString)
    }

    // Nil also describes an incomplete trie edge. Standard module and type
    // substitutions have known roots; compressed identifiers stay conservative.
    package static func knownModulePrefix(_ name: UnsafePointer<CChar>) -> Bool? {
        var body = name
        if body.pointee == 95 { body += 1 }
        guard body.pointee == 36, body[1] == 115 || body[1] == 83 else { return nil }
        body += 2
        guard body.pointee != 0 else { return nil }
        if body.pointee == 83 { return body[1] == 0 ? nil : true }
        return body.pointee == 115 || (body.pointee >= 49 && body.pointee <= 57)
    }

    package func matches(_ raw: String) -> Bool {
        raw.withCString { matches($0) }
    }

    package func matches(_ name: UnsafePointer<CChar>, partial: Bool = false) -> Bool {
        var body = name
        if body.pointee == 95 { body += 1 }
        guard body.pointee == 36, body[1] == 115 || body[1] == 83 else { return true }
        body += 2
        if body.pointee == 115 { return module == "Swift" }
        if body.pointee == 83 {
            // S alone can be an unfinished trie edge. So and SC are modules;
            // other standard substitutions name types from the Swift module.
            guard body[1] != 0 else { return true }
            if body[1] == 111 { return module == "__C" }
            if body[1] == 67 { return module == "__C_Synthesized" }
            return module == "Swift"
        }
        guard body.pointee >= 49 && body.pointee <= 57 else { return true }
        return prefix.withUnsafeBufferPointer { expected in
            let count = partial ? min(strlen(body), expected.count - 1) : expected.count - 1
            return strncmp(body, expected.baseAddress!, count) == 0
        }
    }
}

package struct CXXSymbolFilter {
    package let fragments: [String]
    private let needles: [[CChar]]

    package init(_ declaration: String) {
        var prefix = String(declaration.prefix { $0 != "(" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s*::\\s*", with: "::", options: .regularExpression)
        // A leading return type can precede parentheses in anonymous namespaces
        // or decltype expressions. Keep the original unfiltered path unless a
        // qualified name is present; typeinfo spellings also remain unfiltered.
        let hasQualification = prefix.contains("::")
        var isTypeName = false
        if let marker = prefix.range(of: "^vtable\\s+for\\s+", options: .regularExpression) {
            prefix.removeSubrange(marker)
            isTypeName = true
        }
        // Operator spellings are encoded as ABI codes, not literal identifiers.
        // The enclosing ordinary class name can still narrow the candidates.
        if let operation = prefix.range(of: "::operator") {
            prefix = String(prefix[..<operation.lowerBound])
            isTypeName = true
        }
        guard hasQualification,
            prefix.range(
                of: "^(?:[A-Za-z_][A-Za-z0-9_]*::)*~?[A-Za-z_][A-Za-z0-9_]*$",
                options: .regularExpression
            ) != nil
        else {
            fragments = []
            needles = []
            return
        }
        let substitutions: Set<String> = [
            "std", "__1", "allocator", "basic_string", "string",
            "basic_istream", "basic_ostream", "basic_iostream", "istream", "ostream", "iostream",
        ]
        var names = Array(
            prefix.replacingOccurrences(of: "~", with: "")
                .components(separatedBy: "::").suffix(2)
        )
        // Group type metadata and operators with the class's ordinary members.
        if isTypeName { names.reverse() }
        var selected: [String] = []
        for name in names where !substitutions.contains(name) && !selected.contains(name) {
            selected.append(name)
        }
        fragments = selected
        needles = selected.map { Array($0.utf8CString) }
    }

    package func matchesOwner(_ rawName: String) -> Bool {
        rawName.withCString { matchesOwner($0) }
    }

    package func matchesOwner(_ raw: UnsafePointer<CChar>) -> Bool {
        guard let needle = needles.first else { return true }
        return needle.withUnsafeBufferPointer { strstr(raw, $0.baseAddress!) != nil }
    }

    package func matches(_ rawName: String) -> Bool {
        if needles.isEmpty { return true }
        return rawName.withCString { raw in
            needles.allSatisfy { needle in
                needle.withUnsafeBufferPointer { strstr(raw, $0.baseAddress!) != nil }
            }
        }
    }
}

/// One image's symbol tables, built on demand and shared by overlapping lookups.
///
/// Lookups of the same image wait for each other's table construction; other
/// images remain available. Construction only reads the retained image, so no
/// loader, runtime metadata, or resolver work runs behind this lock.
package final class SymbolIndex: Sendable {
    package let image: RuntimeImage
    // Retirement frees the tables after their owner releases the image.
    private final class Storage: RetiredSymbolTables {
        let tables = Mutex<SymbolTables?>(nil)
        func freeTables() { tables.withLock { $0 = nil } }
    }
    private let storage = Storage()
    private let retirement: SymbolTableRetirement?
    #if DEBUG
    private let reading: (@Sendable (RuntimeImage) -> Void)?
    private let freed: (@Sendable () -> Void)?
    #endif

    /// - Parameter retirement: Releases the tables after the index; without
    ///   one, the thread that releases the index also frees its tables.
    package init(image: RuntimeImage, retirement: SymbolTableRetirement? = nil) {
        self.image = image
        self.retirement = retirement
        #if DEBUG
        reading = nil
        freed = nil
        #endif
    }

    #if DEBUG
    /// - Parameters:
    ///   - reading: Called while the lookup holds this index's tables.
    ///   - freed: Called by the tables' deinitializer.
    init(
        image: RuntimeImage,
        retirement: SymbolTableRetirement?,
        whileReading reading: (@Sendable (RuntimeImage) -> Void)?,
        whenTablesAreFreed freed: (@Sendable () -> Void)?
    ) {
        self.image = image
        self.retirement = retirement
        self.reading = reading
        self.freed = freed
    }

    package var hasSharedCacheWaiters: Bool {
        storage.tables.withLock { $0?.hasSharedCacheWaiters ?? false }
    }
    #endif

    deinit {
        guard let retirement else { return }
        let weight = storage.tables.withLock { $0?.weight ?? 0 }
        // Tables that hold no symbols cost no more to free than to retire.
        if weight > 0 { retirement.retire(storage, weight: weight) }
    }

    private func withTables<Result: Sendable, Failure: Error>(
        _ body: (SymbolTables) throws(Failure) -> Result
    ) throws(Failure) -> Result {
        let (result, grew) = try storage.tables.withLock {
            tables throws(Failure) -> (Result, Bool) in
            #if DEBUG
            reading?(image)
            #endif
            let current = tables ?? SymbolTables(identity: image.identity)
            #if DEBUG
            if tables == nil { current.freed = freed }
            #endif
            tables = current
            let weight = current.weight
            return (try body(current), current.weight > weight)
        }
        if grew { retirement?.relieve() }
        return result
    }

    package var hasSharedSwiftFallback: Bool { withTables { $0.hasSharedSwiftFallback } }

    package func hasSharedCacheSymbols(for query: SymbolQuery) -> Bool {
        withTables { $0.hasSharedCacheSymbols(for: query) }
    }

    /// The scan that reads `sources` for the query, or nil when this index
    /// already holds the shared cache's symbols for it.
    package func sharedCacheScan(
        for query: SymbolQuery,
        source: SharedCacheSymbols.Source,
        includingSwiftFallback: Bool,
        capturing sources: SharedCacheSymbols.CapturedSymbols,
        relatedQueries: [SymbolQuery] = []
    ) -> SharedCacheSymbolScan? {
        withTables { tables in
            if tables.hasSharedCacheSymbols(for: query) { return nil }
            return tables.sharedCacheScan(
                for: query,
                source: source,
                includingSwiftFallback: includingSwiftFallback,
                capturing: sources,
                relatedQueries: relatedQueries
            )
        }
    }

    /// Adds a completed shared-cache read unless another lookup already
    /// added the query's symbols, and returns the query's retired scans.
    package func publishSharedCacheSymbols(
        _ symbols: [IndexedSymbol],
        matching coveredQueries: [SymbolQuery],
        for query: SymbolQuery
    ) -> [SharedCacheSymbolScan] {
        withTables { tables in
            if !tables.hasSharedCacheSymbols(for: query) {
                tables.appendSharedCacheSymbols(symbols, matching: coveredQueries)
            }
            return tables.removeSharedCacheScans(for: query)
        }
    }

    package func appendSharedCacheSymbols(_ more: [IndexedSymbol], matching query: SymbolQuery) {
        withTables { $0.appendSharedCacheSymbols(more, matching: [query]) }
    }

    package func appendSharedCacheSymbols(_ more: [IndexedSymbol], matching queries: [SymbolQuery])
    {
        withTables { $0.appendSharedCacheSymbols(more, matching: queries) }
    }

    package func exportedSymbols(
        withPrefix prefix: String,
        endingWith suffixes: [String] = []
    ) -> [IndexedSymbol] {
        withTables { $0.exportedSymbols(withPrefix: prefix, endingWith: suffixes) }
    }

    package func exportedSwiftTypeDeclaration(at address: UInt64) -> String? {
        withTables { $0.exportedSwiftTypeDeclaration(at: address) }
    }

    package func swiftTypeDeclaration(at address: UInt64) -> String? {
        withTables { $0.swiftTypeDeclaration(at: address) }
    }

    package func hasTrivialStoredVariableDescriptor(declaredBy module: String) -> Bool {
        withTables { $0.hasTrivialStoredVariableDescriptor(declaredBy: module) }
    }

    package func swiftPropertyDeclarations(ofTypeAt address: UInt64) -> [String: Bool] {
        withTables { $0.swiftPropertyDeclarations(ofTypeAt: address) }
    }

    package func matches(_ declaration: RuntimeDeclaration) -> [IndexedSymbol] {
        withTables { $0.matches(SymbolQuery(declaration)) }
    }

    package func swiftDeclarationCandidates(
        _ query: SymbolQuery,
        source: RuntimeSymbol.Source,
        extensionsOnly: Bool
    ) -> [RuntimeSwiftCandidate] {
        guard let match = SwiftMemberMatch(declaration: query.declaration.name) else { return [] }
        return swiftDeclarationCandidates(
            match,
            query: query,
            source: source,
            extensionsOnly: extensionsOnly
        )
    }

    package func swiftDeclarationCandidates(
        _ match: SwiftMemberMatch,
        query: SymbolQuery,
        source: RuntimeSymbol.Source,
        extensionsOnly: Bool
    ) -> [RuntimeSwiftCandidate] {
        withTables {
            $0.swiftDeclarationCandidates(
                match,
                query: query,
                source: source,
                extensionsOnly: extensionsOnly,
                image: image
            )
        }
    }

    package func swiftWitnesses(ofConformanceAt descriptor: UInt64) -> [RuntimeSwiftCandidate] {
        withTables { $0.swiftWitnesses(ofConformanceAt: descriptor, image: image) }
    }

    package func swiftConformanceDescriptor(named name: String) -> UInt64? {
        withTables { $0.swiftConformanceDescriptor(named: name) }
    }

    package func swiftMethodDescriptorRequirements(at address: UInt64) -> Set<String> {
        withTables { $0.swiftMethodDescriptorRequirements(at: address) }
    }

    package func swiftNominalTypeName(
        at address: UInt64,
        matching query: SymbolQuery,
        source: RuntimeSymbol.Source
    ) throws -> String? {
        try withTables { try $0.swiftNominalTypeName(at: address, matching: query, source: source) }
    }

    package func resolve(
        _ declaration: RuntimeDeclaration,
        source: RuntimeSymbol.Source
    ) throws -> RuntimeSymbol? {
        try resolve(SymbolQuery(declaration), source: source)
    }

    package func resolve(
        _ query: SymbolQuery,
        source: RuntimeSymbol.Source
    ) throws -> RuntimeSymbol? {
        switch try resolveCandidate(query, source: source) {
        case .missing: return nil
        case .kindMismatch: throw RuntimeResolutionError.invalidAddress
        case .symbol(let symbol): return symbol
        }
    }

    enum Resolution {
        case missing
        case kindMismatch
        case symbol(RuntimeSymbol)
    }

    func resolveCandidate(
        _ query: SymbolQuery,
        source: RuntimeSymbol.Source
    ) throws -> Resolution {
        try withTables { try $0.resolveCandidate(query, source: source, image: image) }
    }
}

final class SymbolTables {
    let identity: RuntimeImageIdentity
    let sections: [SymbolSection]
    /// The symbols and entries stored so far. Replaced tables keep their
    /// count, so the weight only grows with the work that built the tables.
    private(set) var weight = 0
    #if DEBUG
    var freed: (@Sendable () -> Void)?
    deinit { freed?() }
    #endif
    private let macho: MachOImage
    private lazy var exportTrie = macho.exportTrie
    private var localSymbols: [IndexedSymbol] = []
    private var swiftTableIndices: [Int]?
    private var swiftFallbackTableIndices: [Int] = []
    private var swiftDescriptorTableIndices: [DescriptorKind: [Int]] = [:]
    private enum DescriptorKind: UInt8 { case nominalType = 110, protocolType = 112 }
    private struct SourceScope: Hashable {
        let candidates: SymbolCandidateScope
        let descriptorKind: DescriptorKind?
    }
    private var sourceSymbols: [SourceScope: [IndexedSymbol]] = [:]
    // Loaded definitions remain valid when shared-cache locals extend an index.
    private var imageSymbols: [SourceScope: [IndexedSymbol]] = [:]
    private var sharedCacheScopes: Set<SymbolCandidateScope> = []
    private struct SharedCacheScanKey: Hashable {
        let candidates: SymbolCandidateScope
        let source: SharedCacheSymbols.Source
    }
    private var sharedCacheScans: [SharedCacheScanKey: SharedCacheSymbolScan] = [:]
    #if DEBUG
    package var hasSharedCacheWaiters: Bool {
        sharedCacheScans.values.contains { $0.waitingCallerCount > 0 }
    }
    #endif
    private enum SwiftBucket { case knownModule, fallback }
    private struct Scope: Hashable, Sendable {
        let language: RuntimeLanguage
        let fragments: [String]
        let swiftFallback: Bool
    }
    private static let swiftFallbackScope = Scope(
        language: .swift,
        fragments: [],
        swiftFallback: true
    )
    private var decoded: [Scope: [Int: [IndexedSymbol]]] = [:]
    private var linkerNames: [[UInt8]: [IndexedSymbol]] = [:]
    private var imageLinkerNames: [[UInt8]: [IndexedSymbol]] = [:]
    private struct SwiftMemberScope: Hashable {
        let symbols: Scope
        let entry: SwiftMemberMatch.Entry
    }
    private struct SwiftMemberIndex {
        let members: [[UInt8]: [IndexedSymbol]]
        var matches: [SwiftMemberMatch: [IndexedSymbol]] = [:]
    }
    private var swiftMembers: [SwiftMemberScope: SwiftMemberIndex] = [:]
    private var swiftRecords: [IndexedSymbol: RuntimeSwiftDeclaration?] = [:]
    // The owner supplies the image when a cached result is returned, so tables
    // released after the owner never retain a loader reference.
    private enum CachedResolution {
        case missing
        case kindMismatch
        case symbol(Range<UInt64>, RuntimeSymbol.Source, UInt64, String)
    }
    private typealias CachedResult = Result<CachedResolution, RuntimeResolutionError>
    private var resolutions: [RuntimeDeclaration: [RuntimeSymbol.Source: CachedResult]] = [:]

    init(identity: RuntimeImageIdentity) {
        self.identity = identity
        let macho = MachOImage(
            ptr: UnsafePointer<mach_header>(bitPattern: UInt(identity.headerAddress))!
        )
        self.macho = macho
        let slide = identity.slide
        sections = macho.sections.compactMap { section in
            guard section.address >= 0, section.size > 0,
                let start = SymbolIndex.slid(UInt64(section.address), by: slide),
                UInt64(section.size) <= UInt64.max - start
            else { return nil }
            let threadLocal: Bool
            switch section.flags.type {
            case .some(.thread_local_regular), .some(.thread_local_zerofill),
                .some(.thread_local_variables), .some(.thread_local_variable_pointers),
                .some(.thread_local_init_function_pointers):
                threadLocal = true
            default: threadLocal = false
            }
            return SymbolSection(
                range: start..<(start + UInt64(section.size)),
                code: section.flags.attributes.contains(.pure_instructions)
                    || section.flags.attributes.contains(.some_instructions),
                vtable: section.sectionName == "__const"
                    && (section.segmentName.hasPrefix("__DATA")
                        || section.segmentName.hasPrefix("__AUTH")),
                threadLocal: threadLocal
            )
        }
    }

    package var hasSharedSwiftFallback: Bool {
        sharedCacheScopes.contains(.swiftFallback) || sharedCacheScopes.contains(.language(.swift))
    }

    package func hasSharedCacheSymbols(for query: SymbolQuery) -> Bool {
        if sharedCacheScopes.contains(query.candidateScope) { return true }
        switch query.candidateScope {
        case .swiftModule: return sharedCacheScopes.contains(.language(.swift))
        case .cxxOwner: return sharedCacheScopes.contains(.language(.cxx))
        case .exact(let name):
            if hasSharedSwiftFallback,
                query.exactName?.withCString({ SwiftModuleFilter.knownModulePrefix($0) == false })
                    == true
            {
                return true
            }
            return [RuntimeLanguage.swift, .cxx].contains { language in
                sharedCacheScopes.contains(.language(language))
                    && DeclarationKey.symbolPrefixes(for: language).contains {
                        name.starts(with: $0.utf8)
                    }
            }
        default: return false
        }
    }

    package func sharedCacheScan(
        for query: SymbolQuery,
        source: SharedCacheSymbols.Source,
        includingSwiftFallback: Bool,
        capturing sources: SharedCacheSymbols.CapturedSymbols,
        relatedQueries: [SymbolQuery] = []
    ) -> SharedCacheSymbolScan {
        let key = SharedCacheScanKey(
            candidates: query.candidateScope,
            source: source
        )
        // Fallback coverage only grows within an index, so an existing scan's
        // choice also satisfies callers with an older coverage observation.
        if let scan = sharedCacheScans[key] { return scan }
        let scan = SharedCacheSymbolScan(
            sources: sources,
            query: query,
            includingSwiftFallback: includingSwiftFallback,
            relatedQueries: sources.imageIdentity == identity ? relatedQueries : []
        )
        sharedCacheScans[key] = scan
        return scan
    }

    package func removeSharedCacheScans(for query: SymbolQuery) -> [SharedCacheSymbolScan] {
        let keys = sharedCacheScans.keys.filter { $0.candidates == query.candidateScope }
        return keys.compactMap { sharedCacheScans.removeValue(forKey: $0) }
    }

    package func appendSharedCacheSymbols(_ more: [IndexedSymbol], matching query: SymbolQuery) {
        appendSharedCacheSymbols(more, matching: [query])
    }

    package func appendSharedCacheSymbols(_ more: [IndexedSymbol], matching queries: [SymbolQuery])
    {
        let hasFallback = hasSharedSwiftFallback
        // The first Swift module read already includes all uncertain roots.
        // Concurrent or broader reads must not append that same payload again.
        let additions =
            hasFallback
            ? more.filter {
                $0.name.withCString { SwiftModuleFilter.knownModulePrefix($0) != false }
            } : more
        let changesFallback =
            !hasFallback
            && additions.contains {
                $0.name.withCString { SwiftModuleFilter.knownModulePrefix($0) == false }
            }
        for query in queries {
            sharedCacheScopes.insert(query.candidateScope)
            switch query.candidateScope {
            case .swiftModule, .language(.swift): sharedCacheScopes.insert(.swiftFallback)
            default: break
            }
        }
        guard !additions.isEmpty else { return }
        resolutions.removeAll()
        let fallback = (
            sourceSymbols.filter { $0.key.candidates == .swiftFallback },
            decoded[Self.swiftFallbackScope],
            swiftMembers.filter { $0.key.symbols == Self.swiftFallbackScope }
        )
        localSymbols += additions
        weight += additions.count
        sourceSymbols.removeAll()
        decoded.removeAll()
        swiftMembers.removeAll()
        linkerNames.removeAll()
        if !changesFallback {
            sourceSymbols = fallback.0
            decoded[Self.swiftFallbackScope] = fallback.1
            swiftMembers = fallback.2
        }
    }

    private func imageSymbol(name: String, offset: Int) -> IndexedSymbol? {
        let base = identity.headerAddress
        guard offset >= 0, UInt64(offset) <= UInt64.max - base else { return nil }
        return IndexedSymbol(name: name, address: base + UInt64(offset), source: .image)
    }

    private func sectionSymbol(name: UnsafePointer<CChar>, value: UInt64) -> IndexedSymbol? {
        guard let address = SymbolIndex.slid(value, by: identity.slide) else { return nil }
        return IndexedSymbol(name: String(cString: name), address: address, source: .image)
    }

    private func tableSymbols(matching predicate: (UnsafePointer<CChar>) -> Bool) -> [IndexedSymbol]
    {
        if let table = macho.symbols64 {
            var result: [IndexedSymbol] = []
            var index = 0
            while index < table.numberOfSymbols {
                let entry = table.symbols[index]
                index += 1
                guard case .sect = Nlist64(layout: entry).value else { continue }
                let name = table.stringBase.advanced(by: Int(entry.n_un.n_strx))
                guard predicate(name) else { continue }
                if let symbol = sectionSymbol(name: name, value: entry.n_value) {
                    result.append(symbol)
                }
            }
            return result
        }
        func collect(_ symbols: some Sequence<MachOImage.Symbol>) -> [IndexedSymbol] {
            symbols.compactMap { symbol in
                guard case .sect(let value) = symbol.value, predicate(symbol.nameC) else {
                    return nil
                }
                return sectionSymbol(name: symbol.nameC, value: value)
            }
        }
        if let symbols = macho.symbols32 { return collect(symbols) }
        return []
    }

    // Keep offsets rather than names: another module can reuse the language
    // scan without materializing unrelated strings or pinning a second copy.
    private func swiftSymbols(
        in bucket: SwiftBucket? = nil,
        descriptorKind: DescriptorKind? = nil,
        matching predicate: (UnsafePointer<CChar>) -> Bool
    ) -> [IndexedSymbol] {
        guard let table = macho.symbols64 else { return tableSymbols(matching: predicate) }
        if swiftTableIndices == nil {
            var indexes: [Int] = []
            var fallbackIndexes: [Int] = []
            var descriptors: [DescriptorKind: [Int]] = [:]
            var index = 0
            while index < table.numberOfSymbols {
                let entry = table.symbols[index]
                let current = index
                index += 1
                guard case .sect = Nlist64(layout: entry).value else { continue }
                let name = table.stringBase.advanced(by: Int(entry.n_un.n_strx))
                var prefix = name
                if prefix.pointee == 95 { prefix += 1 }
                guard prefix.pointee == 36 && (prefix[1] == 115 || prefix[1] == 83) else {
                    continue
                }
                indexes.append(current)
                if SwiftModuleFilter.knownModulePrefix(name) == false {
                    fallbackIndexes.append(current)
                }
                let count = strlen(name)
                if count >= 2, name[count - 2] == 77 {
                    if name[count - 1] == CChar(DescriptorKind.nominalType.rawValue) {
                        descriptors[.nominalType, default: []].append(current)
                    } else if name[count - 1] == CChar(DescriptorKind.protocolType.rawValue) {
                        descriptors[.protocolType, default: []].append(current)
                    }
                }
            }
            swiftTableIndices = indexes
            swiftFallbackTableIndices = fallbackIndexes
            swiftDescriptorTableIndices = descriptors
            weight += indexes.count
        }
        let selected: [Int]
        if let descriptorKind {
            selected = swiftDescriptorTableIndices[descriptorKind] ?? []
        } else {
            selected = bucket == .fallback ? swiftFallbackTableIndices : swiftTableIndices!
        }
        var matches: [IndexedSymbol] = []
        for index in selected {
            let entry = table.symbols[index]
            let name = table.stringBase.advanced(by: Int(entry.n_un.n_strx))
            guard predicate(name),
                let symbol = sectionSymbol(name: name, value: entry.n_value)
            else { continue }
            matches.append(symbol)
        }
        return matches
    }

    private func exactSymbols(named name: String, key: [UInt8]) -> [IndexedSymbol] {
        guard !key.contains(0) else { return [] }
        if let cached = linkerNames[key] { return cached }
        var matches: [IndexedSymbol]
        if let cached = imageLinkerNames[key] {
            matches = cached
        } else {
            matches = name.withCString { name in tableSymbols { strcmp($0, name) == 0 } }
            if let offset = exportedOffset(named: key),
                let symbol = imageSymbol(name: name, offset: offset)
            {
                matches.append(symbol)
            }
            imageLinkerNames[key] = matches
            weight += 1 + matches.count
        }
        matches += localSymbols.filter { $0.name.utf8.elementsEqual(key) }
        linkerNames[key] = matches
        weight += 1 + matches.count
        return matches
    }

    // Export names are byte strings. String-based trie lookup would equate
    // canonically equivalent Unicode spellings that the linker keeps distinct.
    private func exportedOffset(named name: [UInt8]) -> Int? {
        guard let trie = exportTrie, !name.isEmpty else { return nil }
        var offset = 0
        var remaining = name[...]
        while offset < trie.exportSize {
            guard
                let node = TrieNode<ExportTrieNodeContent>.readNext(
                    basePointer: trie.basePointer.assumingMemoryBound(to: UInt8.self),
                    trieSize: trie.exportSize,
                    nextOffset: &offset
                )
            else { return nil }
            if remaining.isEmpty {
                return node.content?.symbolOffset.map { Int(bitPattern: $0) }
            }
            guard
                let child = node.children.first(where: {
                    !$0.label.isEmpty && remaining.starts(with: $0.label.utf8)
                }), let childOffset = Int(exactly: child.offset)
            else { return nil }
            remaining = remaining.dropFirst(child.label.utf8.count)
            offset = childOffset
        }
        return nil
    }

    /// The symbols this image exports with names starting with `prefix` and,
    /// unless `suffixes` is empty, ending with one of them. The walk visits
    /// only the trie's subtree for the prefix, such as one Swift declaration
    /// or module context, and makes a string only for the names it returns.
    package func exportedSymbols(
        withPrefix prefix: String,
        endingWith suffixes: [String] = []
    ) -> [IndexedSymbol] {
        let prefix = Array(prefix.utf8)
        let suffixes = suffixes.map { Array($0.utf8) }
        var symbols: [IndexedSymbol] = []
        forEachExport(
            descendingInto: { name in
                let shared = min(name.count, prefix.count)
                return name.prefix(shared).elementsEqual(prefix.prefix(shared))
            },
            { name, offset in
                guard name.count >= prefix.count,
                    suffixes.isEmpty
                        || suffixes.contains(where: {
                            name.count >= $0.count && name.suffix($0.count).elementsEqual($0)
                        }),
                    let symbol = imageSymbol(
                        name: String(decoding: name, as: UTF8.self),
                        offset: offset
                    )
                else { return }
                symbols.append(symbol)
            }
        )
        return symbols
    }

    /// Calls `visit` with the name and image offset of each symbol this image
    /// exports, entering a child's subtree only when `enters` accepts the
    /// child's name. One buffer holds the name being read and is cut back to
    /// the parent's length before each sibling, as LLVM's `ExportEntry` does,
    /// so the walk copies no name per node. Names are the trie's bytes, since
    /// an edge can split a UTF-8 sequence, and a NUL follows each name so that
    /// a C string filter can read it.
    /// https://github.com/llvm/llvm-project/blob/main/llvm/lib/Object/MachOObjectFile.cpp
    private func forEachExport(
        descendingInto enters: (_ name: UnsafeBufferPointer<UInt8>) -> Bool,
        _ visit: (_ name: UnsafeBufferPointer<UInt8>, _ offset: Int) -> Void
    ) {
        guard let trie = exportTrie else { return }
        let base = trie.basePointer.assumingMemoryBound(to: UInt8.self)
        let size = trie.exportSize
        func readULEB128(at offset: inout Int) -> UInt? {
            var value: UInt = 0
            var shift = 0
            while offset < size {
                let byte = base[offset]
                offset += 1
                value |= UInt(byte & 0x7f) << shift
                shift += 7
                if byte < 0x80 { return value }
            }
            return nil
        }
        struct Edge {
            let node: Int
            let label: Int
            let labelCount: Int
            let parentCount: Int
        }
        var name: [UInt8] = []
        func withTerminatedName<Result>(
            _ body: (UnsafeBufferPointer<UInt8>) -> Result
        ) -> Result {
            name.append(0)
            defer { name.removeLast() }
            return name.withUnsafeBufferPointer {
                body(UnsafeBufferPointer(rebasing: $0.dropLast()))
            }
        }
        var pending = [Edge(node: 0, label: 0, labelCount: 0, parentCount: 0)]
        while let edge = pending.popLast() {
            name.removeSubrange(edge.parentCount...)
            name.append(
                contentsOf: UnsafeBufferPointer(start: base + edge.label, count: edge.labelCount)
            )
            let count = name.count
            var offset = edge.node
            guard let terminalSize = readULEB128(at: &offset),
                let terminalCount = Int(exactly: terminalSize)
            else { continue }
            if terminalCount != 0 {
                // A re-export or a stub with a resolver has no address in this image.
                var content = offset
                if let flags = readULEB128(at: &content),
                    flags
                        & UInt(EXPORT_SYMBOL_FLAGS_REEXPORT | EXPORT_SYMBOL_FLAGS_STUB_AND_RESOLVER)
                        == 0,
                    let value = readULEB128(at: &content)
                {
                    withTerminatedName { visit($0, Int(bitPattern: value)) }
                }
            }
            var child = offset.addingReportingOverflow(terminalCount)
            guard !child.overflow, child.partialValue < size else { continue }
            let childCount = base[child.partialValue]
            child.partialValue += 1
            for _ in 0..<childCount where child.partialValue < size {
                let label = child.partialValue
                while child.partialValue < size, base[child.partialValue] != 0 {
                    child.partialValue += 1
                }
                let labelCount = child.partialValue - label
                child.partialValue += 1
                guard let target = readULEB128(at: &child.partialValue) else { break }
                name.append(contentsOf: UnsafeBufferPointer(start: base + label, count: labelCount))
                let entered = withTerminatedName(enters)
                name.removeSubrange(count...)
                guard entered, let node = Int(exactly: target) else { continue }
                pending.append(
                    Edge(node: node, label: label, labelCount: labelCount, parentCount: count)
                )
            }
        }
    }

    /// The declaration, such as `8ProbeLib5PointV`, under which this image
    /// exports the Swift nominal type descriptor at `address`. Nil when the
    /// image exports no such descriptor, or exports it under two names.
    package func exportedSwiftTypeDeclaration(at address: UInt64) -> String? {
        exportedTypeDescriptors.names[address].map(Self.declaration(ofDescriptor:))
    }

    /// The declaration under which this image names the Swift nominal type
    /// descriptor at `address`, in its exports or its symbol table. The
    /// symbol table keeps local symbols, such as the descriptors of private
    /// and local types, until the image is stripped. Exports take precedence;
    /// each source omits addresses named by distinct descriptor symbols. Nil
    /// when neither source supplies an unambiguous name for the descriptor.
    package func swiftTypeDeclaration(at address: UInt64) -> String? {
        swiftTypeDescriptorSymbol(at: address).map(Self.declaration(ofDescriptor:))
    }

    /// The symbol, such as `$s8ProbeLib5PointVMn`, under which this image
    /// names the Swift nominal type descriptor at `address`, in its exports
    /// or its symbol table.
    private func swiftTypeDescriptorSymbol(at address: UInt64) -> String? {
        exportedTypeDescriptors.names[address] ?? tableTypeDescriptors.names[address]
    }

    /// The address of the Swift nominal type descriptor that this image names
    /// `name`, such as `$s8ProbeLib5PointVMn`, in its exports or its symbol
    /// table.
    private func swiftTypeDescriptor(named name: String) -> UInt64? {
        exportedTypeDescriptors.addresses[name] ?? tableTypeDescriptors.addresses[name]
    }

    private static func declaration(ofDescriptor name: String) -> String {
        String(name.dropFirst(2).dropLast(2))
    }

    /// Nominal type descriptor symbols, without their leading underscores.
    /// A name or address that two symbols spell differently is left out.
    private struct TypeDescriptorSymbols {
        var names: [UInt64: String] = [:]
        var addresses: [String: UInt64] = [:]

        init(_ symbols: [IndexedSymbol]) {
            var ambiguousNames: Set<String> = [], ambiguousAddresses: Set<UInt64> = []
            for symbol in symbols where symbol.name.hasPrefix("_$s") && symbol.name.hasSuffix("Mn")
            {
                let name = String(symbol.name.dropFirst())
                if let other = names.updateValue(name, forKey: symbol.address), other != name {
                    ambiguousAddresses.insert(symbol.address)
                }
                if let other = addresses.updateValue(symbol.address, forKey: name),
                    other != symbol.address
                {
                    ambiguousNames.insert(name)
                }
            }
            for address in ambiguousAddresses { names[address] = nil }
            for name in ambiguousNames { addresses[name] = nil }
        }
    }

    private lazy var exportedTypeDescriptors: TypeDescriptorSymbols = {
        let descriptors = TypeDescriptorSymbols(
            exportedSymbols(withPrefix: "_$s", endingWith: ["Mn"])
        )
        weight += descriptors.names.count
        return descriptors
    }()

    // Only the names that end in `Mn` become strings.
    private lazy var tableTypeDescriptors: TypeDescriptorSymbols = {
        let descriptors = TypeDescriptorSymbols(
            swiftSymbols { name in
                let count = strlen(name)
                return count > 2 && name[count - 2] == 77 && name[count - 1] == 110
            }
        )
        weight += descriptors.names.count
        return descriptors
    }()

    // MARK: Stored properties

    /// Whether this image holds a trivial property descriptor for a stored
    /// `var` of a struct or class that `module` declares: a `…vpMV` symbol,
    /// in the exports or the symbol table, whose first word is 0 and whose
    /// type's field records mark the property as a `var`. A type declared in
    /// an extension belongs to the extension's module.
    package func hasTrivialStoredVariableDescriptor(declaredBy module: String) -> Bool {
        if let cached = trivialStoredVariableModules[module] { return cached }
        let found = trivialPropertyDescriptors.contains { property in
            guard property.module == module, !property.isStatic,
                let address = swiftTypeDescriptor(named: property.typeDescriptor),
                let descriptor = UnsafeRawPointer(bitPattern: UInt(address))
            else { return false }
            return ABISwiftDescriptorStoredProperty(descriptor, property.name)
                == ABISwiftStoredPropertyVar
        }
        trivialStoredVariableModules[module] = found
        weight += 1
        return found
    }

    private var trivialStoredVariableModules: [String: Bool] = [:]

    // Swift mangles a property descriptor with the suffix `MV`. A trivial
    // descriptor's first word, its key-path component header, is 0.
    private lazy var trivialPropertyDescriptors: [RuntimeSwiftPropertySymbol] = {
        let properties = swiftSymbols(endingWith: (77, 86)).compactMap {
            symbol -> RuntimeSwiftPropertySymbol? in
            guard symbol.name.hasSuffix("vpMV"),
                let descriptor = UnsafeRawPointer(bitPattern: UInt(symbol.address)),
                descriptor.loadUnaligned(as: UInt32.self) == 0,
                let property = RuntimeSwiftPropertySymbol(linkageName: symbol.name),
                property.isDescriptor
            else { return nil }
            return property
        }
        weight += properties.count
        return properties
    }()

    /// The instance properties of the struct, enum, or class whose nominal
    /// type descriptor is at `address` that a symbol in this image's exports
    /// or symbol table spells: a property descriptor, an accessor, or a
    /// variable initializer. Each is mapped to whether a spelled declared type
    /// contains an opaque type. Empty when the image does not name the
    /// descriptor.
    package func swiftPropertyDeclarations(ofTypeAt address: UInt64) -> [String: Bool] {
        if let cached = propertyDeclarations[address] { return cached }
        var result: [String: Bool] = [:]
        if let descriptor = swiftTypeDescriptorSymbol(at: address) {
            // A member's symbols start with its type's context, which the
            // descriptor's symbol spells before its suffix; their trees
            // decide which ones belong to the type.
            let prefix = "_" + descriptor.dropLast(2)
            let bytes = Array(prefix.utf8CString)
            let table = swiftSymbols { name in strncmp(name, bytes, bytes.count - 1) == 0 }
            let exports = exportedSymbols(withPrefix: prefix)
            for symbol in Set(table + exports) {
                guard let property = RuntimeSwiftPropertySymbol(linkageName: symbol.name),
                    !property.isStatic, property.typeDescriptor == descriptor
                else { continue }
                result[property.name, default: false] =
                    result[property.name, default: false] || property.declaresOpaqueType
            }
        }
        propertyDeclarations[address] = result
        weight += 1 + result.count
        return result
    }

    private var propertyDeclarations: [UInt64: [String: Bool]] = [:]

    private func symbols(
        for query: SymbolQuery,
        swiftBucket: SwiftBucket?,
        descriptorKind: DescriptorKind? = nil
    ) -> [IndexedSymbol] {
        let scope = SourceScope(
            candidates: swiftBucket == .fallback ? .swiftFallback : query.candidateScope,
            descriptorKind: descriptorKind
        )
        if let cached = sourceSymbols[scope] { return cached }
        let prefixes = DeclarationKey.symbolPrefixes(for: query.declaration.language)
        let accepts: (UnsafePointer<CChar>) -> Bool = { raw in
            guard query.acceptsCandidate(raw) else { return false }
            if let swiftBucket,
                SwiftModuleFilter.knownModulePrefix(raw) != (swiftBucket == .knownModule)
            {
                return false
            }
            if let descriptorKind {
                let count = strlen(raw)
                guard count >= 2, raw[count - 2] == 77,
                    raw[count - 1] == CChar(descriptorKind.rawValue)
                else { return false }
            }
            return true
        }
        var symbols: [IndexedSymbol]
        if let cached = imageSymbols[scope] {
            symbols = cached
        } else {
            symbols =
                query.declaration.language == .swift
                ? swiftSymbols(in: swiftBucket, descriptorKind: descriptorKind, matching: accepts)
                : tableSymbols(matching: accepts)
            symbols += filteredExports(
                prefixes: prefixes,
                query: query,
                swiftBucket: swiftBucket,
                accepts: accepts
            )
            imageSymbols[scope] = symbols
            weight += 1 + symbols.count
        }
        symbols += localSymbols.filter { $0.name.withCString(accepts) }
        // Definitions commonly occur in both nlist and the export trie.
        // Demangle each distinct spelling/address/source only once.
        var seen = Set<IndexedSymbol>()
        symbols = symbols.filter { seen.insert($0).inserted }
        sourceSymbols[scope] = symbols
        weight += 1 + symbols.count
        return symbols
    }

    // An owner substring can occur later in a C++ name, so only Swift's proven
    // known module prefix may prune a subtree. Other filters apply at terminals.
    private func filteredExports(
        prefixes: [String],
        query: SymbolQuery,
        swiftBucket: SwiftBucket?,
        accepts: (UnsafePointer<CChar>) -> Bool
    ) -> [IndexedSymbol] {
        let prefixes = prefixes.map { Array($0.utf8) }
        var symbols: [IndexedSymbol] = []
        func cString(_ name: UnsafeBufferPointer<UInt8>) -> UnsafePointer<CChar> {
            UnsafeRawPointer(name.baseAddress!).assumingMemoryBound(to: CChar.self)
        }
        forEachExport(
            descendingInto: { name in
                guard prefixes.contains(where: { name.starts(with: $0) || $0.starts(with: name) }),
                    query.swiftModule?.matches(cString(name), partial: true) ?? true
                else { return false }
                if let swiftBucket,
                    let known = SwiftModuleFilter.knownModulePrefix(cString(name)),
                    known != (swiftBucket == .knownModule)
                {
                    return false
                }
                return true
            },
            { name, offset in
                guard accepts(cString(name)),
                    let symbol = imageSymbol(
                        name: String(decoding: name, as: UTF8.self),
                        offset: offset
                    )
                else { return }
                symbols.append(symbol)
            }
        )
        return symbols
    }

    func matches(_ query: SymbolQuery) -> [IndexedSymbol] {
        let declaration = query.declaration
        if let name = query.exactName {
            return exactSymbols(named: name, key: query.key)
        }
        if declaration.language == .swift {
            let name = declaration.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let descriptor: DescriptorKind? =
                name.hasPrefix("protocol descriptor for ")
                ? .protocolType
                : name.hasPrefix("nominal type descriptor for ") ? .nominalType : nil
            if let descriptor {
                // Mp and Mn identify descriptors in Swift's stable mangling.
                // Descriptor coverage must not hide later ordinary declarations.
                let candidates =
                    symbols(for: query, swiftBucket: .knownModule, descriptorKind: descriptor)
                    + symbols(for: query, swiftBucket: .fallback, descriptorKind: descriptor)
                return SymbolIndex.matching(candidates, query: query)
            }
            return indexedMatches(query, swiftBucket: .knownModule)
                + indexedMatches(query, swiftBucket: .fallback)
        }
        return indexedMatches(query, swiftBucket: nil)
    }

    private func indexedMatches(
        _ query: SymbolQuery,
        swiftBucket: SwiftBucket?
    ) -> [IndexedSymbol] {
        let declaration = query.declaration
        let filter = query.filter
        let scope =
            swiftBucket == .fallback
            ? Self.swiftFallbackScope
            : Scope(
                language: declaration.language,
                fragments: filter?.fragments ?? query.swiftModule.map { [$0.module] } ?? [],
                swiftFallback: false
            )
        if decoded[scope] == nil {
            let candidates = symbols(for: query, swiftBucket: swiftBucket)
            var index: [Int: [IndexedSymbol]] = [:]
            for symbol in candidates {
                guard filter?.matches(symbol.name) ?? true else { continue }
                guard
                    let name = DeclarationKey.demangle(symbol.name, language: declaration.language)
                else { continue }
                var names = [name]
                if declaration.language == .swift {
                    if let alias = SymbolIndex.operatorAlias(name) { names.append(alias) }
                    names += SymbolIndex.nominalDescriptorAliases(name)
                }
                for name in names {
                    index[
                        DeclarationKey.fingerprint(
                            DeclarationKey.make(name, language: declaration.language)
                        ),
                        default: []
                    ].append(symbol)
                }
                weight += names.count
            }
            decoded[scope] = index
            weight += 1
        }
        return SymbolIndex.matching(decoded[scope]?[query.fingerprint] ?? [], query: query)
    }

    // A dispatch thunk is keyed by the member it dispatches, so one query
    // returns a declaration's code and its thunk together. A conformance's
    // witness is keyed by the requirement it serves. The syntax supplies the
    // coarse member key; only matching members need complete declaration records
    // and demangled spellings to verify their owners and calling conventions.
    func swiftDeclarationCandidates(
        _ match: SwiftMemberMatch,
        query: SymbolQuery,
        source: RuntimeSymbol.Source,
        extensionsOnly: Bool,
        image: RuntimeImage
    ) -> [RuntimeSwiftCandidate] {
        var symbols: [IndexedSymbol] = []
        for bucket in [SwiftBucket.knownModule, .fallback] {
            let scope =
                bucket == .fallback
                ? Self.swiftFallbackScope
                : Scope(
                    language: .swift,
                    fragments: query.swiftModule.map { [$0.module] } ?? [],
                    swiftFallback: false
                )
            let memberScope = SwiftMemberScope(symbols: scope, entry: match.entry)
            if swiftMembers[memberScope] == nil {
                var members: [[UInt8]: [IndexedSymbol]] = [:]
                for symbol in self.symbols(for: query, swiftBucket: bucket) {
                    guard let member = RuntimeSwiftMemberIndex(linkageName: symbol.name),
                        member.isPropertyDescriptor == (match.entry == .propertyDescriptor)
                    else { continue }
                    let keys: [[UInt8]]
                    if member.requiresDeclarationSpelling {
                        guard let record = record(of: symbol), let name = memberName(of: symbol)
                        else { continue }
                        var spellingKeys: Set<[UInt8]> = []
                        for name in [name, SymbolIndex.operatorAlias(name)].compactMap({ $0 }) {
                            if let path = SwiftMemberPath(declaration: name) {
                                spellingKeys.insert(path.member)
                            }
                            if record.kind == .allocator,
                                let path = SwiftMemberPath(declaration: name, allocates: true)
                            {
                                spellingKeys.insert(path.member)
                            }
                        }
                        keys = Array(spellingKeys)
                    } else {
                        keys = member.memberKeys
                    }
                    for key in keys {
                        members[key, default: []].append(symbol)
                    }
                    weight += keys.count
                }
                swiftMembers[memberScope] = SwiftMemberIndex(members: members)
                weight += 1
            }
            if let cached = swiftMembers[memberScope]?.matches[match] {
                symbols += cached
            } else {
                let candidates = swiftMembers[memberScope]?.members[match.path.member] ?? []
                let selected = candidates.filter { symbol in
                    guard let record = record(of: symbol), match.accepts(record) else {
                        return false
                    }
                    if match.ownerIdentity != nil { return true }
                    guard let name = memberName(of: symbol) else { return false }
                    return (SwiftMemberLookup.owner(of: name).map(SwiftMemberLookup.ownerKey) ?? [])
                        == match.path.owner
                }
                swiftMembers[memberScope]?.matches[match] = selected
                weight += 1 + selected.count
                symbols += selected
            }
        }
        var addresses: Set<UInt64> = []
        var witnesses: Set<IndexedSymbol> = []
        return symbols.compactMap { symbol in
            guard symbol.source == source,
                let record = record(of: symbol),
                extensionsOnly == record.context.isExtension,
                let name = memberName(of: symbol),
                let section = sections.first(where: { $0.range.contains(symbol.address) }),
                section.accepts(query.declaration.kind),
                let spelling = DeclarationKey.demangle(symbol.name, language: .swift)
            else { return nil }
            // A linker folds identical witness thunks of different
            // conformances into one address. Each still serves its own
            // conformance, which selection compares.
            if case .witness = record.role {
                guard witnesses.insert(symbol).inserted else { return nil }
            } else {
                guard addresses.insert(symbol.address).inserted else { return nil }
            }
            return candidate(
                symbol,
                record: record,
                name: name,
                spelling: spelling,
                section: section,
                kind: query.declaration.kind,
                image: image
            )
        }
    }

    /// The witnesses that this image's symbol table holds for the
    /// conformance whose descriptor is at `descriptor`.
    func swiftWitnesses(
        ofConformanceAt descriptor: UInt64,
        image: RuntimeImage
    ) -> [RuntimeSwiftCandidate] {
        guard let names = conformanceDescriptors.byAddress[descriptor] else { return [] }
        // Swift mangles a witness with the suffix `TW`.
        let symbols = swiftSymbols { name in
            let length = strlen(name)
            return length > 2 && name[length - 2] == 84 && name[length - 1] == 87
        }
        return symbols.compactMap { symbol in
            guard let record = record(of: symbol),
                case .witness(let conformance) = record.role,
                names.contains(conformance),
                let name = memberName(of: symbol),
                let section = sections.first(where: { $0.range.contains(symbol.address) }),
                let spelling = DeclarationKey.demangle(symbol.name, language: .swift)
            else { return nil }
            return candidate(
                symbol,
                record: record,
                name: name,
                spelling: spelling,
                section: section,
                image: image
            )
        }
    }

    /// The address of the protocol conformance descriptor that this image
    /// names `name`, as the remangler spells it, in its exports or symbol table.
    package func swiftConformanceDescriptor(named name: String) -> UInt64? {
        conformanceDescriptors.byName[name]
    }

    /// The requirements that method descriptor symbols name at `address`, in
    /// this image's exports or symbol table, as the remangler spells them.
    package func swiftMethodDescriptorRequirements(at address: UInt64) -> Set<String> {
        methodDescriptors[address] ?? []
    }

    // Swift mangles a conformance descriptor with the suffix `Mc` and a method
    // descriptor with `Tq`. Records compare the names that the remangler
    // produces from each symbol's tree.
    private lazy var conformanceDescriptors:
        (byName: [String: UInt64], byAddress: [UInt64: Set<String>]) = {
            var result: (byName: [String: UInt64], byAddress: [UInt64: Set<String>]) = ([:], [:])
            for symbol in swiftSymbols(endingWith: (77, 99)) {
                guard
                    let name = RuntimeSwiftDeclaration.conformanceDescriptor(
                        linkageName: symbol.name
                    )
                else { continue }
                result.byName[name] = symbol.address
                result.byAddress[symbol.address, default: []].insert(name)
            }
            weight += result.byName.count
            return result
        }()

    private lazy var methodDescriptors: [UInt64: Set<String>] = {
        var result: [UInt64: Set<String>] = [:]
        for symbol in swiftSymbols(endingWith: (84, 113)) {
            guard
                let requirement = RuntimeSwiftDeclaration.methodDescriptorRequirement(
                    linkageName: symbol.name
                )
            else { continue }
            result[symbol.address, default: []].insert(requirement)
        }
        weight += result.count
        return result
    }()

    /// The Swift symbols of this image's exports and symbol table whose names
    /// end with the two characters of `suffix`.
    private func swiftSymbols(endingWith suffix: (CChar, CChar)) -> [IndexedSymbol] {
        let table = swiftSymbols { name in
            let length = strlen(name)
            return length > 2 && name[length - 2] == suffix.0 && name[length - 1] == suffix.1
        }
        let exports = exportedSymbols(
            withPrefix: "_$s",
            endingWith: [String(decoding: [UInt8(suffix.0), UInt8(suffix.1)], as: UTF8.self)]
        )
        var seen = Set<IndexedSymbol>()
        return (table + exports).filter { seen.insert($0).inserted }
    }

    private func candidate(
        _ symbol: IndexedSymbol,
        record: RuntimeSwiftDeclaration,
        name: String,
        spelling: String,
        section: SymbolSection,
        kind: RuntimeSymbolKind = .function,
        image: RuntimeImage
    ) -> RuntimeSwiftCandidate {
        RuntimeSwiftCandidate(
            symbol: RuntimeSymbol(
                declaration: .init(name: spelling, language: .swift, kind: kind),
                image: image,
                sectionRange: section.range,
                source: symbol.source,
                address: symbol.address,
                linkageName: symbol.name
            ),
            record: record,
            declaration: .init(name: name, language: .swift),
            memberName: SymbolIndex.extensionMemberName(name) ?? name
        )
    }

    private func record(of symbol: IndexedSymbol) -> RuntimeSwiftDeclaration? {
        if let cached = swiftRecords[symbol] { return cached }
        let record = RuntimeSwiftDeclaration(linkageName: symbol.name)
        swiftRecords[symbol] = record
        weight += 1
        return record
    }

    // The source name of the declaration a symbol defines, dispatches, or
    // witnesses. Swift mangles a dispatch thunk as its declaration followed by
    // `Tj`, and a protocol witness thunk with the suffix `TW`.
    private func memberName(of symbol: IndexedSymbol) -> String? {
        // A property descriptor, mangled with the suffix `MV`, is filed with
        // its storage's members under the spelling of the getter it describes.
        if symbol.name.hasSuffix("MV"), let record = record(of: symbol),
            record.role == .propertyDescriptor
        {
            return record.describedGetter.flatMap {
                DeclarationKey.demangle($0, language: .swift)
            }
        }
        if symbol.name.hasSuffix("TW"), let record = record(of: symbol),
            case .witness = record.role, let requirement = record.requirement
        {
            return DeclarationKey.demangle(requirement, language: .swift)
        }
        let mangled =
            symbol.name.hasSuffix("Tj") ? String(symbol.name.dropLast(2)) : symbol.name
        return DeclarationKey.demangle(mangled, language: .swift)
    }

    package func swiftNominalTypeName(
        at address: UInt64,
        matching query: SymbolQuery,
        source: RuntimeSymbol.Source
    ) throws -> String? {
        let candidates =
            query.swiftModule == nil
            ? symbols(for: query, swiftBucket: nil, descriptorKind: .nominalType)
            : symbols(for: query, swiftBucket: .knownModule, descriptorKind: .nominalType)
                + symbols(for: query, swiftBucket: .fallback, descriptorKind: .nominalType)
        let marker = "nominal type descriptor for "
        var names = Set<String>()
        for candidate in candidates where candidate.address == address && candidate.source == source
        {
            guard let name = DeclarationKey.demangle(candidate.name, language: .swift),
                name.hasPrefix(marker)
            else { continue }
            names.insert(String(name.dropFirst(marker.count)))
        }
        guard names.count <= 1 else {
            throw RuntimeResolutionError.ambiguousDeclaration(
                query.declaration,
                candidates: names.sorted()
            )
        }
        return names.first
    }

    func resolveCandidate(
        _ query: SymbolQuery,
        source: RuntimeSymbol.Source,
        image: RuntimeImage
    ) throws -> SymbolIndex.Resolution {
        let result: CachedResult
        if let cached = resolutions[query.declaration]?[source] {
            result = cached
        } else {
            do {
                result = .success(try findCandidate(query, source: source, image: image))
            } catch let failure as RuntimeResolutionError {
                result = .failure(failure)
            }
            resolutions[query.declaration, default: [:]][source] = result
            weight += 1
        }
        switch try result.get() {
        case .missing: return .missing
        case .kindMismatch: return .kindMismatch
        case .symbol(let sectionRange, let source, let address, let linkageName):
            return .symbol(
                RuntimeSymbol(
                    declaration: query.declaration,
                    image: image,
                    sectionRange: sectionRange,
                    source: source,
                    address: address,
                    linkageName: linkageName
                )
            )
        }
    }

    private func findCandidate(
        _ query: SymbolQuery,
        source: RuntimeSymbol.Source,
        image: RuntimeImage
    ) throws -> CachedResolution {
        let declaration = query.declaration
        let candidates = matches(query).filter { $0.source == source }
        guard !candidates.isEmpty else { return .missing }
        var addresses: [UInt64: (IndexedSymbol, SymbolSection)] = [:]
        var hasInvalidAddress = false
        for candidate in candidates {
            guard candidate.address != 0,
                let section = sections.first(where: { $0.range.contains(candidate.address) })
            else {
                hasInvalidAddress = true
                continue
            }
            if section.accepts(declaration.kind) {
                addresses[candidate.address] = (candidate, section)
            }
        }
        guard !addresses.isEmpty else {
            if hasInvalidAddress { throw RuntimeResolutionError.invalidAddress }
            return .kindMismatch
        }
        let definitions = addresses.sorted { $0.key < $1.key }.map { address, match in
            RuntimeSymbol(
                declaration: declaration,
                image: image,
                sectionRange: match.1.range,
                source: match.0.source,
                address: address,
                linkageName: match.0.name
            )
        }
        let definition: RuntimeSymbol
        if definitions.count == 1 {
            definition = definitions[0]
        } else if let representative = try RuntimeUniquedRecord.representative(of: definitions) {
            definition = representative
        } else {
            throw RuntimeResolutionError.ambiguousDeclaration(
                declaration,
                candidates: candidates.map(\.name).sorted()
            )
        }
        return .symbol(
            definition.sectionRange,
            definition.source,
            definition.address,
            definition.linkageName
        )
    }
}

extension SymbolIndex {
    // Fingerprints keep the index compact; the full normalized spelling is
    // always checked before a candidate can affect resolution or ambiguity.
    package static func matching(
        _ candidates: [IndexedSymbol],
        query: SymbolQuery
    ) -> [IndexedSymbol] {
        candidates.filter { symbol in
            guard
                let name = DeclarationKey.demangle(
                    symbol.name,
                    language: query.declaration.language
                )
            else { return false }
            var names = [name]
            if query.declaration.language == .swift {
                if let alias = operatorAlias(name) { names.append(alias) }
                names += nominalDescriptorAliases(name)
            }
            return names.contains {
                DeclarationKey.make($0, language: query.declaration.language) == query.key
            }
        }
    }

    package static func nominalDescriptorAliases(_ name: String) -> [String] {
        let marker = "nominal type descriptor for "
        guard name.hasPrefix(marker) else { return [] }
        let original = String(name.dropFirst(marker.count))
        var nominal = original
        // A nominal declaration is selected before its arguments are bound.
        // Its descriptor retains the extension constraints for runtime validation.
        for group in SwiftGenericSyntax.groups(in: nominal).reversed() {
            nominal.removeSubrange(group.range)
        }
        guard let unqualified = extensionMemberName(nominal) else { return [] }
        // Removing constraints must preserve the module that declares a nested
        // type, while existing unqualified requests retain their lookup alias.
        return nominal == original
            ? [marker + unqualified]
            : [marker + nominal, marker + unqualified]
    }

    package static func operatorAlias(_ name: String) -> String? {
        for fixity in [" infix", " prefix", " postfix"] {
            for suffix in ["(", "<"] {
                guard let offset = byteOffset(of: fixity + suffix, in: name) else { continue }
                return String(decoding: name.utf8.prefix(offset), as: UTF8.self)
                    + String(
                        decoding: name.utf8.dropFirst(offset + fixity.utf8.count),
                        as: UTF8.self
                    )
            }
        }
        return nil
    }

    package static func extensionMemberName(_ name: String) -> String? {
        let isStatic = name.hasPrefix("static ")
        let declaration = isStatic ? String(name.dropFirst(7)) : name
        guard declaration.hasPrefix("(extension in "),
            let offset = byteOffset(of: "):", in: declaration)
        else { return nil }
        return (isStatic ? "static " : "")
            + String(decoding: declaration.utf8.dropFirst(offset + 2), as: UTF8.self)
    }

    // Demangler markers are ASCII. Avoid locale-aware substring search on
    // every Swift symbol while retaining the spelling of Unicode identifiers.
    static func byteOffset(of marker: String, in name: String) -> Int? {
        name.withCString { start in
            marker.withCString { marker in strstr(start, marker).map { start.distance(to: $0) } }
        }
    }

    package static func slid(_ value: UInt64, by slide: Int64) -> UInt64? {
        if slide >= 0 {
            let result = value.addingReportingOverflow(UInt64(slide))
            return result.overflow ? nil : result.partialValue
        }
        let result = value.subtractingReportingOverflow(slide.magnitude)
        return result.overflow ? nil : result.partialValue
    }
}
