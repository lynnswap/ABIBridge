import ABIBridgeTestSupport
#if os(macOS)
#if DEBUG
@testable import ABIBridge
import ABIBridgeRuntime
import Synchronization
#else
import ABIBridge
#endif
import ABIBridgeCore
import Darwin
import Foundation
import Testing

@Suite(.serialized)
struct SymbolResolutionTests {
    #if DEBUG
    @Test func preparedTypeSkipsUnrelatedCatalogRefreshAndDetectsNewAmbiguity() async throws {
        let module = "CachedType_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let source = "public struct Value { public var number: Int = 0 }"
        let first = try FixtureLibrary(swiftModule: module, swiftSource: source)
        let unrelated = try FixtureLibrary(load: false)
        let second = try FixtureLibrary(load: false, swiftModule: module, swiftSource: source)
        defer { first.cleanup(); unrelated.cleanup(); second.cleanup() }
        let publications = Mutex(0)
        let backend = RuntimeSymbolResolver(beforePublishingCache: { publication, _ in
            if case .automaticScope = publication { publications.withLock { $0 += 1 } }
        })
        let runtime = ABIRuntime(resolver: SymbolResolver(backend))
        let request = NativeRequest.swift(NativeSwiftTypeRequest.type(module + ".Value"))
        _ = try await runtime.resolve(request)
        let prepared = try await runtime.resolve(request)
        let before = publications.withLock { $0 }
        try unrelated.load()
        let repeated = try await runtime.resolve(request)
        #expect(repeated === prepared)
        #expect(publications.withLock { $0 } == before)
        try second.load()
        do {
            _ = try await runtime.resolve(request)
            Issue.record("A newly loaded definition must invalidate the prepared type lookup")
        } catch ABIResolutionError.ambiguousDeclaration(_, let candidates) {
            #expect(candidates.count == 2)
        }
        let explicit = try await runtime.resolve(request, in: .path(second.libraryURL))
        #expect(explicit.image != prepared.image)
    }

    @MainActor @Test func completedSwiftLookupDoesNotWaitForAnotherImagesIndexRead() async throws {
        let module = "CompletedType_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let fixture = try FixtureLibrary(swiftModule: module, swiftSource: "public struct Value {}")
        let gated = try FixtureLibrary()
        defer { fixture.cleanup(); gated.cleanup() }
        let gatedIdentity = try #require(
            try RuntimeSymbolResolver().images(matching: .path(gated.libraryURL)).first
        ).identity
        let armed = Mutex(false), released = Mutex(false)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let backend = RuntimeSymbolResolver(whileReadingIndex: { image in
            guard image.identity == gatedIdentity, armed.withLock({ $0 }) else { return }
            entered.continuation.yield(())
            _ = release.wait(timeout: .now() + 10)
            released.withLock { $0 = true }
        })
        let runtime = ABIRuntime(resolver: SymbolResolver(backend))
        let request = NativeRequest.swift(NativeSwiftTypeRequest.type(module + ".Value"))
        let type = try runtime.resolveAndWait(request)
        armed.withLock { $0 = true }
        let function = NativeRequest.cxx(
            .function(gated.namespace + "::add(int, int)", as: ((Int32, Int32) -> Int32).self)
        )
        let scope = ImageSelector.path(gated.libraryURL)
        let blocked = Task.detached { try runtime.resolveAndWait(function, in: scope) }
        var reads = entered.stream.makeAsyncIterator()
        _ = await reads.next()
        #expect(try runtime.resolveAndWait(request) === type)
        #expect(!released.withLock { $0 })
        release.signal()
        #expect(try await unsafe blocked.value.unsafeInvoke(19, 23) == 42)
    }
    #endif

    @Test func preparedTypesDistinguishCanonicallyEquivalentUTF8() async throws {
        let module = "CachedType_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let fixture = try FixtureLibrary(
            swiftModule: module,
            swiftSource: "public struct \u{00E9} {}"
        )
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        _ = try await runtime.resolve(.swift(.type(module + ".\u{00E9}")))
        do {
            _ = try await runtime.resolve(.swift(.type(module + ".e\u{0301}")))
            Issue.record("A cached type must not match a different UTF-8 spelling")
        } catch ABIResolutionError.declarationNotFound {}
    }

    @Test func preparedSwiftDeclarationsDistinguishCanonicallyEquivalentUTF8() throws {
        let module = "CachedNames_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let fixture = try FixtureLibrary(
            swiftModule: module,
            swiftSource: """
                public func \(composed)() -> Int { 42 }
                public final class Root {
                    private var storage = 0
                    public var \(composed): Int {
                        get { storage }
                        set { storage = newValue }
                    }
                }
                """,
            linkArguments: ["-parse-as-library", "-enable-library-evolution"]
        )
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let root = try runtime.resolveAndWait(.swift(.type(module + ".Root")))
        let int = try runtime.resolveAndWait(.swift(.type("Swift.Int")))
        func function(_ name: String) throws -> NativeSwiftFunction<() -> Int> {
            try runtime.resolveAndWait(
                .swift(.function(module + "." + name + "() -> Swift.Int", as: (() -> Int).self))
            )
        }
        _ = try function(composed)
        _ = try root.resolveAndWait(.swift(.getter(composed, as: (() -> Int).self)))
        _ = try root.resolveAndWait(.swift(.writableKeyPath(composed, valueType: int)))

        do {
            _ = try function(decomposed)
            Issue.record("A different function spelling reused a cached function")
        } catch ABIResolutionError.declarationNotFound {}
        do {
            _ = try root.resolveAndWait(.swift(.getter(decomposed, as: (() -> Int).self)))
            Issue.record("A different property spelling reused a cached getter")
        } catch ABIResolutionError.declarationNotFound {}
        do {
            _ = try root.resolveAndWait(.swift(.writableKeyPath(decomposed, valueType: int)))
            Issue.record("A different property spelling reused a cached key path")
        } catch ABIResolutionError.declarationNotFound {}
    }

    @Test(arguments: [false, true])
    func exactSpellingsPreserveCXXVariantsAndUnderscores(stripped: Bool) async throws {
        let fixture = try FixtureLibrary(stripped: stripped)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let scope = ImageSelector.path(fixture.libraryURL)
        let prefix = "_ZN\(fixture.namespace.utf8.count)\(fixture.namespace)7Counter"
        let deleting = NativeDeclaration(linkerName: prefix + "D0Ev", language: .cxx)
        let complete = NativeDeclaration(machOName: "_" + prefix + "D1Ev", language: .cxx)
        let deletingSymbol = try runtime.resolveAndWait(
            .cxx(.symbol(linkerName: deleting.name, kind: deleting.kind)),
            in: scope
        )
        let completeSymbol = try runtime.resolveAndWait(
            .cxx(.symbol(machOName: complete.name, kind: complete.kind)),
            in: scope
        )
        #expect(deletingSymbol.declaration.nameForm == .linker)
        #expect(completeSymbol.declaration.nameForm == .machO)
        #expect(
            unsafe deletingSymbol.withUnsafeAddress { first in
                completeSymbol.withUnsafeAddress { second in first != second }
            }
        )
        let library = try #require(dlopen(fixture.libraryURL.path, RTLD_NOW | RTLD_LOCAL))
        defer { dlclose(library) }
        #expect(unsafe deletingSymbol.withUnsafeAddress { $0 == dlsym(library, prefix + "D0Ev") })
        #expect(unsafe completeSymbol.withUnsafeAddress { $0 == dlsym(library, prefix + "D1Ev") })
        let results = runtime.resolveAndWait([
            NativeSymbolRequest(
                deleting,
                alternatives: [
                    .init(machOName: "_" + prefix + "D0Ev", language: .cxx)
                ],
                in: [scope]
            ),
            .init(deleting, alternatives: [complete], in: [scope]),
            .init(
                .init(linkerName: "_ABIFixtureUnderscore", language: .c, kind: .data),
                in: [scope]
            ),
            .init(
                .init(machOName: "__ABIFixtureUnderscore", language: .c, kind: .data),
                in: [scope]
            ),
        ])
        #expect(try results[0].get().declaration == deleting)
        do {
            _ = try results[1].get()
            Issue.record("Distinct destructor variants must not be treated as aliases")
        } catch ABIResolutionError.ambiguousDeclaration {}
        for index in [2, 3] {
            #expect(
                try unsafe results[index].get().withUnsafeAddress { $0.load(as: Int32.self) } == 73
            )
        }
        #expect(throws: ABIResolutionError.invalidAddress) {
            _ = try runtime.resolveAndWait(
                .cxx(.symbol(linkerName: prefix + "D0Ev", kind: .data)),
                in: scope
            )
        }
        for query in [
            NativeDeclaration(machOName: prefix + "D0Ev", language: .cxx),
            .init(linkerName: "_" + prefix + "D0Ev", language: .cxx),
            .init(linkerName: prefix + "D0Ev ", language: .cxx),
            .init(linkerName: prefix + "D0Ev\0suffix", language: .cxx),
        ] {
            do {
                _ = try runtime.resolveAndWait(NativeSymbolRequest(query, in: [scope]))
                Issue.record("Exact lookup must not guess prefixes or normalize whitespace")
            } catch ABIResolutionError.declarationNotFound {}
        }
    }

    @Test(arguments: [false, true])
    func exactSpellingsDistinguishCanonicallyEquivalentUTF8(stripped: Bool) async throws {
        let fixture = try FixtureLibrary(stripped: stripped)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let composed = NativeDeclaration(
            machOName: "_ABIBridgeUTF8_\u{00E9}",
            language: .c,
            kind: .data
        )
        let decomposed = NativeDeclaration(
            machOName: "_ABIBridgeUTF8_e\u{0301}",
            language: .c,
            kind: .data
        )
        #expect(composed.name == decomposed.name)  // Swift canonical string equality.
        #expect(composed != decomposed)
        #expect(Set([composed, decomposed]).count == 2)
        let sourceComposed = NativeDeclaration(
            name: "ABIBridgeUTF8_\u{00E9}",
            language: .c,
            kind: .data
        )
        let sourceDecomposed = NativeDeclaration(
            name: "ABIBridgeUTF8_e\u{0301}",
            language: .c,
            kind: .data
        )
        #expect(sourceComposed != sourceDecomposed)
        let scope = ImageSelector.path(fixture.libraryURL)
        let first = try runtime.resolveAndWait(
            .c(.symbol(machOName: composed.name, kind: composed.kind)),
            in: scope
        )
        let second = try runtime.resolveAndWait(
            .c(.symbol(machOName: decomposed.name, kind: decomposed.kind)),
            in: scope
        )
        #expect(unsafe first.withUnsafeAddress { $0.load(as: Int32.self) } == 31)
        #expect(unsafe second.withUnsafeAddress { $0.load(as: Int32.self) } == 32)
        let linker = NativeDeclaration(
            linkerName: "ABIBridgeUTF8_e\u{0301}",
            language: .c,
            kind: .data
        )
        let source = try runtime.resolveAndWait(
            .c(.symbol(sourceDecomposed.name, kind: sourceDecomposed.kind)),
            in: scope
        )
        #expect(unsafe source.withUnsafeAddress { $0.load(as: Int32.self) } == 32)
        let alias = try runtime.resolveAndWait(
            .c(.symbol(linkerName: linker.name, kind: linker.kind)),
            in: scope
        )
        #expect(unsafe alias.withUnsafeAddress { $0.load(as: Int32.self) } == 32)
    }

    @Test func fixtureCompilerSupportsSwift64() async throws {
        let module = "Compiler_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let fixture = try FixtureLibrary(
            swiftModule: module,
            swiftSource: """
                public func compilerGeneration() -> Int32 {
                    #if compiler(>=6.4)
                    return 64
                    #else
                    return 63
                    #endif
                }
                """
        )
        defer { fixture.cleanup() }
        let function = try await ABIRuntime().resolve(
            .swift(
                .function(
                    module + ".compilerGeneration()",
                    as: (() -> Int32).self
                )
            ),
            in: .path(fixture.libraryURL)
        )
        #expect(try unsafe function.unsafeInvoke() == 64)
    }

    @Test func exactSwiftSpellingsUseTheSameRetainedImage() async throws {
        let module = "Exact_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let fixture = try FixtureLibrary(swiftModule: module)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let exported = try fixture.exportedSymbols().filter { $0.hasPrefix("_$s") }
        #expect(exported.count == 1)
        let machOName = try #require(exported.first)
        let mangled = String(machOName.dropFirst())
        let scope = ImageSelector.path(fixture.libraryURL)
        let symbol = try runtime.resolveAndWait(
            .swift(.symbol(linkerName: mangled)),
            in: scope
        )
        let literal = try runtime.resolveAndWait(
            .swift(.symbol(machOName: "_" + mangled)),
            in: scope
        )
        #expect(symbol.image.identity == literal.image.identity)
        #expect(
            unsafe symbol.withUnsafeAddress { first in literal.withUnsafeAddress { $0 == first } }
        )
        #expect(symbol.declaration.language == .swift)
        fixture.close()
        runtime.removeCachedResults()
        #expect(
            unsafe symbol.withUnsafeAddress { address in
                var info = Dl_info()
                return dladdr(address, &info) != 0
            }
        )
    }

    @Test func resolvesSwiftDeclarationsFromExportsWithoutASymbolTable() async throws {
        let module = "Stripped_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let fixture = try FixtureLibrary(swiftModule: module, stripped: true)
        defer { fixture.cleanup() }
        #expect(try fixture.exportedSymbols().isEmpty)
        let runtime = ABIRuntime()
        let function = try await runtime.resolve(
            .swift(
                .function(
                    module + ".echo()",
                    as: (() -> Void).self
                )
            ),
            in: .path(fixture.libraryURL)
        )
        try unsafe function.unsafeInvoke()
    }

    @Test func protocolDescriptorsKeepWholeProcessAmbiguityAndRetainedImages() async throws {
        let module = "Descriptor_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let source = "public protocol Value {}"
        let first = try FixtureLibrary(swiftModule: module, swiftSource: source)
        let second = try FixtureLibrary(swiftModule: module, swiftSource: source)
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let declaration = NativeDeclaration(
            name: "protocol descriptor for " + module + ".Value",
            language: .swift,
            kind: .data
        )
        do {
            _ = try runtime.resolveAndWait(
                .swift(.symbol(declaration.name, kind: declaration.kind)),
                loading: .loadedOnly
            )
            Issue.record("Protocol descriptors in both loaded images must remain ambiguous")
        } catch ABIResolutionError.ambiguousDeclaration(_, let candidates) {
            #expect(candidates.count == 2)
        }
        let identity = try #require(
            try runtime.resolveImagesAndWait(matching: .path(first.libraryURL)).first
        ).identity
        let symbol = try runtime.resolveAndWait(
            .swift(.symbol(declaration.name, kind: declaration.kind)),
            in: .path(first.libraryURL),
            loading: .loadedOnly
        )
        #expect(symbol.image.identity == identity)
        first.close()
        runtime.removeCachedResults()
        #expect(
            unsafe symbol.withUnsafeAddress { address in
                var info = Dl_info()
                return dladdr(address, &info) != 0
            }
        )
    }

    // Like modules linked into one image, each object defines its own local
    // copy of every record. Only the records named distinct differ.
    @Test func copiesThatTheSwiftRuntimeIdentifiesResolveToOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let distinct = [
            (shape: "ST_px7ElementSTRts_XP", type: "ABIBridgeFirstType"),
            (shape: "SJ_px7ElementSJRts_XP", type: "ABIBridgeOtherType"),
        ]
        let objects = try distinct.enumerated().map { index, distinct in
            let source = directory.appendingPathComponent("records\(index).s")
            let object = directory.appendingPathComponent("records\(index).o")
            // A non-unique shape holds its cache, flags, and existential type;
            // a context descriptor its flags, parent, and name.
            try """
                .section __TEXT,__const
                .p2align 2
            "_$slSl_px7ElementRts_XPXGMq":
                .long 0, 0x1900, Lcollection - .
            "_$slST_px7ElementRts_XPXGMq":
                .long 0, 0x1900, Lsequence - .
            Limported:
                .long 0, 0, Limported_name - .
            Lmodule:
                .long 0, 0, Lmodule_name - .
            "_$sSo20ABIBridgeUniquedTypeVMn":
                .long 0x11, Limported - ., Luniqued_name - .
            "_$sSo21ABIBridgeDistinctTypeVMn":
                .long 0x11, Limported - ., Ldistinct_name - .
            "_$s7Fixture10UniqueTypeVMn":
                .long 0x51, Lmodule - ., Lunique_name - .
            Lcollection:
                .asciz "Sl_px7ElementSlRts_XP"
            Lsequence:
                .asciz "\(distinct.shape)"
            Limported_name:
                .asciz "__C"
            Lmodule_name:
                .asciz "Fixture"
            Luniqued_name:
                .asciz "ABIBridgeUniquedType"
            Ldistinct_name:
                .asciz "\(distinct.type)"
            Lunique_name:
                .asciz "UniqueType"

            """.write(to: source, atomically: true, encoding: .utf8)
            try FixtureLibrary.run([
                "--sdk", "macosx", "clang", "-arch", "arm64", "-c", source.path, "-o", object.path,
            ])
            return object.path
        }
        let fixture = try FixtureLibrary(
            cxxSource: "int ABIBridgeRecordFixture() { return 0; }",
            linkArguments: objects
        )
        defer { fixture.cleanup() }
        let defined = try fixture.definedSymbols()
        for name in [
            "_$slSl_px7ElementRts_XPXGMq", "_$slST_px7ElementRts_XPXGMq",
            "_$sSo20ABIBridgeUniquedTypeVMn", "_$sSo21ABIBridgeDistinctTypeVMn",
            "_$s7Fixture10UniqueTypeVMn",
        ] {
            #expect(defined.filter { $0 == name }.count == 2)
        }
        let runtime = ABIRuntime()
        func resolve(_ declaration: NativeDeclaration) throws -> ResolvedSymbol {
            try runtime.resolveAndWait(
                NativeSymbolRequest(
                    declaration,
                    in: [.path(fixture.libraryURL)],
                    loading: .loadedOnly
                )
            )
        }
        func name(at field: UnsafeRawPointer) -> String {
            String(
                cString: field.advanced(by: Int(field.loadUnaligned(as: Int32.self)))
                    .assumingMemoryBound(to: CChar.self)
            )
        }
        let shape = try resolve(
            .init(linkerName: "$slSl_px7ElementRts_XPXGMq", language: .swift, kind: .data)
        )
        #expect(unsafe shape.withUnsafeAddress { name(at: $0 + 8) } == "Sl_px7ElementSlRts_XP")
        let type = try resolve(
            .init(
                name: "nominal type descriptor for __C.ABIBridgeUniquedType",
                language: .swift,
                kind: .data
            )
        )
        #expect(unsafe type.withUnsafeAddress { name(at: $0 + 8) } == "ABIBridgeUniquedType")
        for (declaration, identities) in [
            (
                NativeDeclaration(
                    linkerName: "$slST_px7ElementRts_XPXGMq",
                    language: .swift,
                    kind: .data
                ),
                distinct.map { " (" + $0.shape + ")" }
            ),
            (
                NativeDeclaration(
                    name: "nominal type descriptor for __C.ABIBridgeDistinctType",
                    language: .swift,
                    kind: .data
                ),
                []
            ),
            // Unique descriptors are distinct even with one name.
            (
                NativeDeclaration(
                    name: "nominal type descriptor for Fixture.UniqueType",
                    language: .swift,
                    kind: .data
                ),
                []
            ),
        ] {
            do {
                _ = try resolve(declaration)
                Issue.record("Copies that the runtime tells apart must remain ambiguous")
            } catch ABIResolutionError.ambiguousDeclaration(_, let candidates) {
                #expect(candidates.count == 2)
                for identity in identities {
                    #expect(candidates.contains { $0.hasSuffix(identity) })
                }
            }
        }
    }

    @Test func batchLookupPreservesOrderFallbackAliasesAndLifetime() async throws {
        let first = try FixtureLibrary()
        let other = try FixtureLibrary()
        defer { first.cleanup(); other.cleanup() }
        let runtime = ABIRuntime()
        let counter = NativeDeclaration(
            name: "\(first.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        let add = NativeDeclaration(name: "\(first.namespace)::add(int, int)", language: .cxx)
        let missing = NativeDeclaration(name: "\(first.namespace)::missing()", language: .cxx)
        let scope = ImageSelector.path(first.libraryURL)
        let fallback: [ImageSelector] = [
            .path(first.directory.appendingPathComponent("absent")), .path(other.libraryURL), scope,
        ]
        let requests: [NativeSymbolRequest] = [
            .init(counter, in: fallback, loading: .loadedOnly),
            .init(missing, in: [scope]),
            .init(
                add,
                alternatives: [.init(name: "\(first.namespace)::add( int,int )", language: .cxx)],
                in: [scope]
            ),
            .init(missing, alternatives: [counter], in: [scope]),
            .init(counter, in: []),
        ]
        let results = runtime.resolveAndWait(requests)
        #expect(results.count == requests.count)
        #expect(try results[0].get().declaration == counter)
        do {
            _ = try results[1].get()
            Issue.record("A missing request must fail independently")
        } catch ABIResolutionError.declarationNotFound(let declaration) {
            #expect(declaration == missing)
        }
        #expect(try results[2].get().declaration == add)
        #expect(try results[3].get().declaration == counter)
        do {
            _ = try results[4].get()
            Issue.record("Empty scopes must not search all images")
        } catch ABIResolutionError.imageNotLoaded {}
        #expect(runtime.resolveAndWait([NativeSymbolRequest]()).isEmpty)
        let again = try runtime.resolveAndWait(requests[0])
        #expect(try results[0].get().image.identity == again.image.identity)
        first.close()
        other.close()
        runtime.removeCachedResults()
        #expect(try unsafe results[0].get().withUnsafeAddress { $0.load(as: Int32.self) } == 42)
    }

    @Test func alternativesAndScopeFallbackDoNotHideInvalidOrAmbiguousMatches() async throws {
        let first = try FixtureLibrary()
        let second = try FixtureLibrary(namespace: first.namespace)
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let scope = ImageSelector.path(first.libraryURL)
        let add = NativeDeclaration(name: "\(first.namespace)::add(int, int)", language: .cxx)
        let counter = NativeDeclaration(
            name: "\(first.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        let wrongKind = NativeDeclaration(name: counter.name, language: .cxx)
        let requests: [NativeSymbolRequest] = [
            .init(add, alternatives: [counter], in: [scope]),
            .init(add, alternatives: [wrongKind], in: [scope, .path(second.libraryURL)]),
            .init(add, in: [.automatic, scope]),
        ]
        let results = runtime.resolveAndWait(requests)
        for index in [0, 2] {
            do {
                _ = try results[index].get()
                Issue.record("Ambiguity must stop lookup")
            } catch ABIResolutionError.ambiguousDeclaration {}
        }
        do {
            _ = try results[1].get()
            Issue.record("Invalid storage must stop lookup")
        } catch ABIResolutionError.invalidAddress {}
    }

    @Test func lazyNamesShortCircuitAndTakePriorityOverScopes() async throws {
        let first = try FixtureLibrary()
        let second = try FixtureLibrary()
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let firstCounter = NativeDeclaration(
            name: "\(first.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        let secondCounter = NativeDeclaration(
            name: "\(second.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        let exact = NativeDeclaration(
            linkerName: "_ZN\(second.namespace.utf8.count)\(second.namespace)7counterE",
            language: .cxx,
            kind: .data
        )
        let missing = NativeDeclaration(linkerName: "ABIBridgeLazyMissing", language: .cxx)
        let unsupported = NativeDeclaration(name: "selector:", language: .objc)
        let scopes: [ImageSelector] = [.path(first.libraryURL), .path(second.libraryURL)]
        let results = runtime.resolveAndWait([
            NativeSymbolRequest(exact, fallbacks: [firstCounter, unsupported], in: scopes),
            .init(missing, fallbacks: [secondCounter, firstCounter, unsupported], in: scopes),
            .init(missing, alternatives: [exact], fallbacks: [unsupported], in: scopes),
        ])
        #expect(try results[0].get().declaration == exact)
        #expect(try results[1].get().declaration == secondCounter)
        #expect(try results[2].get().declaration == exact)
        #expect(try results[0].get().image.identity == results[1].get().image.identity)
        first.close()
        second.close()
        runtime.removeCachedResults()
        for result in results {
            #expect(try unsafe result.get().withUnsafeAddress { $0.load(as: Int32.self) } == 42)
        }
    }

    @Test func lazyNamesStopOnSubstantiveErrorsAndPreserveMissingIdentity() async throws {
        let first = try FixtureLibrary()
        let second = try FixtureLibrary(namespace: first.namespace)
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let scope = ImageSelector.path(first.libraryURL)
        let add = NativeDeclaration(name: "\(first.namespace)::add(int, int)", language: .cxx)
        let counter = NativeDeclaration(
            name: "\(first.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        let wrongKind = NativeDeclaration(name: counter.name, language: .cxx)
        let missing = NativeDeclaration(name: "ABIBridgeLazyMissing", language: .c)
        let results = runtime.resolveAndWait([
            NativeSymbolRequest(missing, fallbacks: [add, counter], in: [.automatic, scope]),
            .init(add, alternatives: [counter], fallbacks: [add], in: [scope]),
            .init(wrongKind, fallbacks: [add], in: [scope]),
            .init(missing, fallbacks: [wrongKind, add], in: [scope]),
            .init(add, fallbacks: [wrongKind], in: [scope]),
            .init(
                missing,
                fallbacks: [.init(name: "ABIBridgeAlsoMissing", language: .c)],
                in: [scope]
            ),
            .init(missing, fallbacks: [add], in: []),
        ])
        for index in [0, 1] {
            do {
                _ = try results[index].get()
                Issue.record("Ambiguity must stop candidate fallback")
            } catch ABIResolutionError.ambiguousDeclaration {}
        }
        for index in [2, 3] {
            #expect(throws: ABIResolutionError.invalidAddress) { try results[index].get() }
        }
        #expect(try results[4].get().declaration == add)
        do {
            _ = try results[5].get()
            Issue.record("Exhausted fallbacks must report the primary missing declaration")
        } catch ABIResolutionError.declarationNotFound(let declaration) {
            #expect(declaration == missing)
        }
        #expect(throws: ABIResolutionError.imageNotLoaded) { try results[6].get() }
    }

    @Test func handedOffSymbolsOwnTheImageAfterOriginalOwnersRelease() async throws {
        let fixture = try FixtureLibrary()
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let declaration = NativeDeclaration(
            name: "\(fixture.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        var original: ResolvedSymbol? = try runtime.resolveAndWait(
            .cxx(.symbol(declaration.name, kind: declaration.kind)),
            in: .path(fixture.libraryURL)
        )
        let exported = unsafe original!.copyNativeHandle()
        original = nil
        fixture.close()
        runtime.removeCachedResults()

        let retained = try #require(ABIRetainResolvedSymbol(exported))
        ABIReleaseResolvedSymbol(exported)
        #expect(ABIResolvedSymbolGetAddress(retained).load(as: Int32.self) == 42)
        var restored: ResolvedSymbol? = unsafe ResolvedSymbol(retainingNativeHandle: retained)
        ABIReleaseResolvedSymbol(retained)
        #expect(restored!.declaration == declaration)
        #expect(unsafe restored!.withUnsafeAddress { $0.load(as: Int32.self) } == 42)
        restored = nil
    }

    @Test func inheritedSwiftMembersUseTheConcreteSuperclassImage() async throws {
        let module = "Inheritance_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let source = """
            import Foundation
            @objc(\(module)_ParentA) public class Parent: NSObject {
                public override init() { super.init() }
                @inline(never) public func answer() -> Int { 42 }
            }
            @objc(\(module)_ChildA) public final class Child: Parent {}
            """
        let first = try FixtureLibrary(swiftModule: module, swiftSource: source)
        defer { first.cleanup() }
        let other = source.replacingOccurrences(of: "_ParentA", with: "_ParentB")
            .replacingOccurrences(of: "_ChildA", with: "_ChildB")
            .replacingOccurrences(of: "{ 42 }", with: "{ 7 }")
        let second = try FixtureLibrary(swiftModule: module, swiftSource: other)
        defer { second.cleanup() }
        let runtime = ABIRuntime()
        do {
            _ = try runtime.resolveAndWait(
                .swift(.symbol(module + ".Parent.answer() -> Swift.Int"))
            )
            Issue.record("The parent source name exists in both images")
        } catch ABIResolutionError.ambiguousDeclaration {}
        let type = try await runtime.resolve(
            .swift(.type(module + ".Child")),
            in: .path(first.libraryURL)
        )
        let initialize = try await type.resolve(
            .swift(
                .initializer(
                    "init()",
                    as: (() -> AnyObject).self
                )
            )
        )
        let child = try unsafe initialize.unsafeInvoke()
        let method = try await type.resolve(.swift(.method("answer()", as: (() -> Int).self)))
        #expect(method.symbol.image.identity == type.image.identity)
        #expect(try unsafe method.unsafeInvoke(on: child) == 42)
        let bound = try await runtime.object(child).resolve(
            .swift(
                .method(
                    "answer()",
                    as: (() -> Int).self
                )
            )
        )
        #expect(try unsafe bound.unsafeInvoke() == 42)
        let otherType = try await runtime.resolve(
            .swift(.type(module + ".Child")),
            in: .path(second.libraryURL)
        )
        let otherInitialize = try await otherType.resolve(
            .swift(
                .initializer(
                    "init()",
                    as: (() -> AnyObject).self
                )
            )
        )
        let otherChild = try unsafe otherInitialize.unsafeInvoke()
        for (object, expected) in [(child, 42), (otherChild, 7), (child, 42)] {
            let method = try await runtime.object(object).resolve(
                .swift(
                    .method(
                        "answer()",
                        as: (() -> Int).self
                    )
                )
            )
            #expect(try unsafe method.unsafeInvoke() == expected)
        }
    }

    @Test func automaticLookupToleratesUnrelatedLoaderChurn() async throws {
        let fixture = try FixtureLibrary(load: false)
        defer { fixture.cleanup() }
        let path = fixture.libraryURL.path
        let runtime = ABIRuntime()
        try await withThrowingTaskGroup(of: Int.self) { group in
            let (started, signal) = AsyncStream<Void>.makeStream()
            group.addTask {
                defer { signal.finish() }
                var count = 0
                while !Task.isCancelled {
                    guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
                        throw NSError(domain: "ABIBridgeTests.Loader", code: 1)
                    }
                    dlclose(handle)
                    count += 1
                    if count == 1 { signal.yield(()); signal.finish() }
                    // Let the query acquire dyld's unfair lock between cycles.
                    try? await Task.sleep(for: .microseconds(100))
                }
                return count
            }
            var startup = started.makeAsyncIterator()
            guard await startup.next() != nil else {
                try await group.waitForAll()
                throw NSError(domain: "ABIBridgeTests.Loader", code: 2)
            }
            for _ in 0..<8 {
                runtime.removeCachedResults()
                let function = try runtime.resolveAndWait(
                    .c(.function("getpid", as: (() -> Int32).self))
                )
                #expect(try unsafe function.unsafeInvoke() == getpid())
            }
            group.cancelAll()
            #expect(try await group.next() ?? 0 > 0)
        }
        runtime.removeCachedResults()
    }

    @Test(arguments: [false, true])
    func resolvesFunctionsDataAndVTablesByDeclaration(stripped: Bool) async throws {
        let fixture = try FixtureLibrary(stripped: stripped)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let images = try runtime.resolveImagesAndWait(matching: .path(fixture.libraryURL))
        let image = try #require(images.first)
        #expect(images.count == 1)
        #expect(image.identity.uuid != nil)

        let function = try runtime.resolveAndWait(
            .cxx(.symbol("\(fixture.namespace)::add(int, int)")),
            in: .image(image)
        )
        let expected = try fixture.address(kind: 0)
        let actual = unsafe function.withUnsafeAddress { UInt(bitPattern: $0) }
        #expect(actual == expected)
        #expect(function.source == .image)

        let data = try runtime.resolveAndWait(
            .cxx(.symbol("\(fixture.namespace)::counter", kind: .data)),
            in: .image(image)
        )
        #expect(unsafe data.withUnsafeAddress { $0.load(as: Int32.self) } == 42)
        // A retained image is a scope wherever a selector is accepted.
        #expect(try runtime.resolveImagesAndWait(matching: .image(image)) == [image])
        let requested = try runtime.resolveAndWait(
            NativeSymbolRequest(
                .init(name: "\(fixture.namespace)::counter", language: .cxx, kind: .data),
                in: [.image(image)],
                loading: .loadedOnly
            )
        )
        #expect(requested.image == image)
        let vtable = try runtime.resolveAndWait(
            .cxx(.symbol(vtableFor: "\(fixture.namespace)::Counter")),
            in: .image(image)
        )
        let legacyVTable = try runtime.resolveAndWait(
            .cxx(.symbol("vtable for \(fixture.namespace)::Counter", kind: .vtable)),
            in: .image(image)
        )
        var failure: OpaquePointer?
        let nativeRuntime = try #require(ABICreateSymbolRuntime())
        defer { ABIReleaseSymbolRuntime(nativeRuntime) }
        let native = "\(fixture.namespace)::Counter".withCString { typeName in
            fixture.libraryURL.path.withCString { path in
                ABIResolveCXXVTable(
                    nativeRuntime,
                    typeName,
                    ABIImageSelector(scope: Int32(ABIImagePath), selector: path),
                    Int32(ABIImageLoadIfNeeded),
                    &failure
                )
            }
        }
        let nativeVTable = try #require(native)
        defer { ABIReleaseResolvedSymbol(nativeVTable) }
        #expect(failure == nil)
        #expect(
            unsafe legacyVTable.withUnsafeAddress {
                $0 == ABIResolvedSymbolGetAddress(nativeVTable)
            }
        )
        let expectedVTable = try fixture.address(kind: 2)
        #expect(unsafe vtable.withUnsafeAddress { UInt(bitPattern: $0) } == expectedVTable)
        let member = try runtime.resolveAndWait(
            .cxx(.symbol("\(fixture.namespace)::Counter::value() const")),
            in: .image(image)
        )
        #expect(unsafe member.withUnsafeAddress { UInt(bitPattern: $0) } != expectedVTable)

        let again = try runtime.resolveAndWait(
            .cxx(.symbol(function.declaration.name, kind: function.declaration.kind)),
            in: .image(image)
        )
        #expect(unsafe again.withUnsafeAddress { UInt(bitPattern: $0) } == actual)
        runtime.removeCachedResults()
        let rebuilt = try runtime.resolveAndWait(
            .cxx(.symbol(function.declaration.name, kind: function.declaration.kind)),
            in: .image(image)
        )
        #expect(unsafe rebuilt.withUnsafeAddress { UInt(bitPattern: $0) } == actual)
        #expect(rebuilt.image.identity == image.identity)
    }

    @Test func typedCXXFunctionsRetainImagesAndReuseScopes() async throws {
        let fixture = try FixtureLibrary()
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let name = "\(fixture.namespace)::add(int, int)"
        let function = try runtime.resolveAndWait(
            .cxx(.function(name, as: ((Int32, Int32) -> Int32).self)),
            in: .path(fixture.libraryURL)
        )
        let image = function.symbol.image
        let again = try runtime.resolveAndWait(
            .cxx(.function(name, as: ((Int32, Int32) -> Int32).self)),
            in: .image(image)
        )
        let address = try runtime.resolveAndWait(
            .c(.function("ABIFixtureAddress", as: ((Int32) -> UInt).self)),
            in: .image(image)
        )
        let expectedAddress = try fixture.address(kind: 0)
        #expect(try unsafe address.unsafeInvoke(0) == expectedAddress)
        #expect(function.symbol.image.identity == again.symbol.image.identity)
        fixture.close()
        runtime.removeCachedResults()
        #expect(try unsafe function.unsafeInvoke(20, 22) == 42)
        #expect(try unsafe again.unsafeInvoke(12, 30) == 42)
    }

    @Test func missingWrongKindAndAmbiguousDeclarationsRemainDistinct() async throws {
        let first = try FixtureLibrary()
        defer { first.cleanup() }
        let second = try FixtureLibrary(namespace: first.namespace)
        defer { second.cleanup() }
        let runtime = ABIRuntime()
        let declaration = NativeDeclaration(
            name: "\(first.namespace)::add(int, int)",
            language: .cxx
        )

        #expect(
            throws: ABIResolutionError.declarationNotFound(
                .init(name: "doesNotExist", language: .c)
            )
        ) {
            _ = try runtime.resolveAndWait(
                .c(.symbol("doesNotExist")),
                in: .path(first.libraryURL)
            )
        }
        #expect(throws: ABIResolutionError.invalidAddress) {
            _ = try runtime.resolveAndWait(
                .cxx(.symbol(declaration.name, kind: .data)),
                in: .path(first.libraryURL)
            )
        }
        do {
            _ = try runtime.resolveAndWait(.cxx(.symbol(declaration.name, kind: declaration.kind)))
            Issue.record("Expected two distinct definitions to be ambiguous")
        } catch ABIResolutionError.ambiguousDeclaration(_, let candidates) {
            #expect(candidates.count == 2)
        }
        runtime.removeCachedResults()
    }

    @Test func lookupRetriesAfterLoadAndImageHandlesKeepAddressesAlive() async throws {
        let fixture = try FixtureLibrary(load: false)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let request = NativeDeclaration(
            name: "\(fixture.namespace)::counter",
            language: .cxx,
            kind: .data
        )
        #expect(throws: ABIResolutionError.imageNotLoaded) {
            _ = try runtime.resolveAndWait(
                .cxx(.symbol(request.name, kind: request.kind)),
                in: .path(fixture.libraryURL),
                loading: .loadedOnly
            )
        }
        try fixture.load()
        let resolved = try runtime.resolveAndWait(
            .cxx(.symbol(request.name, kind: request.kind)),
            in: .path(fixture.libraryURL)
        )
        fixture.close()
        runtime.removeCachedResults()
        #expect(unsafe resolved.withUnsafeAddress { $0.load(as: Int32.self) } == 42)
    }

    @Test func pathSelectorsFollowRetargetedSymlinks() async throws {
        let first = try FixtureLibrary()
        let second = try FixtureLibrary()
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let alias = first.directory.appendingPathComponent("alias.dylib")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first.libraryURL)
        let firstGeneration = try await generation(of: first.libraryURL, runtime: runtime)
        #expect(try await generation(of: alias, runtime: runtime) == firstGeneration)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second.libraryURL)
        let secondGeneration = try await generation(of: second.libraryURL, runtime: runtime)
        #expect(firstGeneration != secondGeneration)
        #expect(try await generation(of: alias, runtime: runtime) == secondGeneration)
    }

    @Test func cachedSwiftFunctionsFollowExplicitlyInvalidatedSymlinks() async throws {
        let module = "CachedAlias_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let first = try FixtureLibrary(
            swiftModule: module,
            swiftSource: "public func answer() -> Int64 { 42 }"
        )
        let second = try FixtureLibrary(
            swiftModule: module,
            swiftSource: "public func answer() -> Int64 { 84 }"
        )
        defer { first.cleanup(); second.cleanup() }
        let runtime = ABIRuntime()
        let alias = first.directory.appendingPathComponent("alias.dylib")
        let request = NativeRequest.swift(.function(module + ".answer()", as: (() -> Int64).self))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first.libraryURL)
        let original = try await runtime.resolve(request, in: .path(alias))
        #expect(try unsafe original.unsafeInvoke() == 42)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second.libraryURL)
        runtime.removeCachedResults()
        let updated = try runtime.resolveAndWait(request, in: .path(alias))
        #expect(updated.symbol.image.identity != original.symbol.image.identity)
        #expect(try unsafe updated.unsafeInvoke() == 84)
        #expect(try unsafe original.unsafeInvoke() == 42)
    }

    @Test func aLoadedImageFoundByItsPathDoesNotAnswerALoadOfTheFileThatReplacedIt() async throws {
        let module = "ReplacedPath_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let first = try FixtureLibrary(
            load: false,
            swiftModule: module,
            swiftSource: "public func answer() -> Int64 { 42 }"
        )
        let second = try FixtureLibrary(
            load: false,
            swiftModule: module,
            swiftSource: "public func answer() -> Int64 { 84 }"
        )
        defer { first.cleanup(); second.cleanup() }
        let path = first.directory.appendingPathComponent("current.dylib")
        let request = NativeRequest.swift(.function(module + ".answer()", as: (() -> Int64).self))
        try FileManager.default.copyItem(at: first.libraryURL, to: path)
        let original = try ABIRuntime().resolveAndWait(request, in: .path(path))
        try FileManager.default.removeItem(at: path)
        try FileManager.default.copyItem(at: second.libraryURL, to: path)
        // The first image is still loaded under the path, so a search of the loaded images finds it.
        let runtime = ABIRuntime()
        let found = try runtime.resolveAndWait(request, in: .path(path), loading: .loadedOnly)
        #expect(found.symbol.image.identity == original.symbol.image.identity)
        // The loader may be unable to tell the two images of one path apart, so the load can fail. It never
        // returns the image of the file that is no longer there.
        let replacement = try? runtime.resolveAndWait(request, in: .path(path))
        #expect(replacement?.symbol.image.identity != original.symbol.image.identity)
        #expect(try unsafe original.unsafeInvoke() == 42)
    }

    @Test func lazyLibrarySnapshotsCopyMatchingDiagnostics() async throws {
        let fixture = try FixtureLibrary()
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        var image =
            try #require(
                try runtime.resolveImagesAndWait(matching: .path(fixture.libraryURL)).first
            )
            as NativeImage?
        let generation = image!.identity.loadGeneration
        let swift = try await runtime.resolveLazyLibraries(in: image!)
        var error: OpaquePointer?
        let native = try #require(ABICopyLazyLibrariesForImage(generation, &error))
        defer { ABIReleaseLazyLibraryList(native) }
        #expect(error == nil)
        #expect(ABILazyLibraryListGetCount(native) == swift.count)
        image = nil
        fixture.close()
        #expect(ABILazyLibraryListGetCount(native) == swift.count)
    }

    @Test func quickStartAndFrameworkScopeUseLoadedSystemImages() async throws {
        let runtime = ABIRuntime()
        let foundations = try runtime.resolveImagesAndWait(
            matching: .framework(named: "Foundation")
        )
        #expect(foundations.count == 1)
        let symbol = try runtime.resolveAndWait(.c(.symbol("getpid")))
        #expect(symbol.source == .image)
    }

    @Test func resolvesSwiftSourceDeclarations() async throws {
        #expect(swiftFixtureEcho(41) == 42)
        let path = try #require(Bundle(for: FixtureBundleMarker.self).executableURL)
        let runtime = ABIRuntime()
        let symbol = try runtime.resolveAndWait(
            .swift(.symbol("ABIBridgeTests.swiftFixtureEcho(Swift.Int32) -> Swift.Int32")),
            in: .path(path)
        )
        #expect(symbol.source == .image)
    }

    @Test func threadLocalDescriptorsAreNotReturnedAsOrdinaryData() async throws {
        let fixture = try FixtureLibrary(threadLocal: true)
        defer { fixture.cleanup() }
        let address = try fixture.address(kind: 3)
        let pointer = try #require(UnsafeRawPointer(bitPattern: address))
        #expect(pointer.load(as: Int32.self) == 42)
        let runtime = ABIRuntime()
        #expect(throws: ABIResolutionError.invalidAddress) {
            _ = try runtime.resolveAndWait(
                .cxx(.symbol("\(fixture.namespace)::localCounter", kind: .data)),
                in: .path(fixture.libraryURL)
            )
        }
    }

    @Test(arguments: ["FooFoo", "Cafe\u{301}", "ModuleWithLongName"])
    func resolvesSwiftModuleEncodings(module: String) async throws {
        let fixture = try FixtureLibrary(swiftModule: module, stripped: true)
        defer { fixture.cleanup() }
        let runtime = ABIRuntime()
        let symbol = try runtime.resolveAndWait(
            .swift(.symbol(module + ".echo() -> ()")),
            in: .path(fixture.libraryURL)
        )
        #expect(symbol.source == .image)
    }

    @Test func nativeModuleSupportsBackendFixtures() throws {
        let fixture = try FixtureLibrary(load: false)
        defer { fixture.cleanup() }
        let include = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ABIBridgeCore/include")
        let client = fixture.directory.appendingPathComponent("consumer.mm")
        try """
        @import ABIBridgeCore;
        static_assert(abi_bridge::image_identity{1, 2, 3}.load_generation == 3);
        """.write(to: client, atomically: true, encoding: .utf8)
        try FixtureLibrary.run([
            "--sdk", "macosx", "clang++", "-std=c++20", "-fmodules", "-fcxx-modules",
            "-fmodule-map-file=" + include.appendingPathComponent("module.modulemap").path,
            "-fmodules-cache-path=" + fixture.directory.appendingPathComponent("ModuleCache").path,
            "-I", include.path, "-fsyntax-only", client.path,
        ])
    }

    @Test func processLifetimeImagesDoNotRequireAReopenablePath() throws {
        let fixture = try FixtureLibrary(load: false)
        defer { fixture.cleanup() }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let core = root.appendingPathComponent("Sources/ABIBridgeCore")
        let object = fixture.directory.appendingPathComponent("LoadedImages.o")
        let executable = fixture.directory.appendingPathComponent("image-lease-test")
        try FixtureLibrary.run([
            "--sdk", "macosx", "clang++", "-std=c++20", "-mmacosx-version-min=15.4",
            "-I", core.appendingPathComponent("include").path,
            "-Ddlopen=ABIImageLeaseTestDlopen", "-c",
            core.appendingPathComponent("LoadedImages.cpp").path,
            "-o", object.path,
        ])
        try FixtureLibrary.run([
            "--sdk", "macosx", "clang++", "-std=c++20", "-mmacosx-version-min=15.4",
            "-I", core.appendingPathComponent("include").path,
            root.appendingPathComponent("Tests/NativeConsumer/ImageLeaseFixture.cpp").path,
            object.path, core.appendingPathComponent("NativeFailure.cpp").path,
            "-L/usr/lib/swift", "-lswiftCore", "-o", executable.path,
        ])
        try FixtureLibrary.run([executable.path, fixture.libraryURL.path])
    }

    private func generation(of url: URL, runtime: ABIRuntime) async throws -> UInt64 {
        let images = try runtime.resolveImagesAndWait(matching: .path(url))
        return try #require(images.first).identity.loadGeneration
    }
}

private final class FixtureBundleMarker: NSObject {}

@inline(never)
public func swiftFixtureEcho(_ value: Int32) -> Int32 { value + 1 }

#endif
