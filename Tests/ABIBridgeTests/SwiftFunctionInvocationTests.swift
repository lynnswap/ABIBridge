import ABIBridge
import ABIBridgeTestSupport
import CoreGraphics
import Foundation
import Testing

@inline(never) public func swiftABIMixedLabels(_ value: Int64, increment: Int64) -> Int64 {
    value + increment
}
@inline(never) public func swiftABIAllNamed(value: Int64, increment: Int64) -> Int64 {
    value + increment
}
@inline(never) public func swiftABIAllUnnamed(_ value: Int64, _ increment: Int64) -> Int64 {
    value + increment
}
@inline(never) @concurrent public func swiftABIAsyncMixedLabels(
    _ value: Int64,
    increment: Int64
) async -> Int64 { await Task.yield(); return value + increment }
@inline(never) @concurrent public func swiftABIAsyncAllNamed(
    value: Int64,
    increment: Int64
) async -> Int64 { await Task.yield(); return value + increment }
@inline(never) @concurrent public func swiftABIAsyncAllUnnamed(
    _ value: Int64,
    _ increment: Int64
) async -> Int64 { await Task.yield(); return value + increment }

@inline(never) public func swiftABIVoid(_ value: Void) -> Int32 { 42 }
@inline(never) public func swiftABIStore(_ pointer: UnsafeMutablePointer<Int32>) {
    pointer.pointee = 42
}
@inline(never) public func swiftABIAnswer() -> Int32 { 42 }
@inline(never) public func swiftABINegative(_ value: Int8) -> Int8 { value - 1 }
@inline(never) public func swiftABINegate(_ value: Bool) -> Bool { !value }
@inline(never) public func swiftABIPointSum(_ point: (Double, Double)) -> Double {
    point.0 + point.1
}
@inline(never) public func swiftABIPairSum(_ pair: (Int32, Int32)) -> Int32 { pair.0 &+ pair.1 }
@inline(never) public func swiftABIApplyForeignPair(
    _ pair: (@convention(c) (Int64) -> Int64, Int64)
) -> Int64 { pair.0(pair.1) }
public typealias SwiftABIForeignBody = @convention(c) (Int64) -> Int64
@inline(never) public func swiftABIMakeForeignPair() -> (SwiftABIForeignBody?, Int64) {
    ({ $0 * 2 }, 21)
}
@inline(never) public func swiftABIString(_ value: String) -> String { value + "!" }
@inline(never) public func swiftABIImportedObject(_ value: NSString) -> NSString { value }
@inline(never) public func swiftABIOptionalImportedObject(_ value: NSString?) -> NSString? { value }
@inline(never) public func swiftABIRect(_ value: CGRect) -> CGRect {
    CGRect(x: value.minX + 1, y: value.minY + 2, width: value.width + 3, height: value.height + 4)
}
@inline(never) public func swiftABIMany(
    _ a0: Int32,
    _ a1: Int32,
    _ a2: Int32,
    _ a3: Int32,
    _ a4: Int32,
    _ a5: Int32,
    _ a6: Int32,
    _ a7: Int32,
    _ a8: Int8,
    _ a9: Int16,
    _ a10: Float,
    _ a11: Float,
    _ a12: Float,
    _ a13: Float,
    _ a14: Float,
    _ a15: Float,
    _ a16: Float,
    _ a17: Float,
    _ a18: Float,
    _ a19: Double
) -> Double {
    var result = 0.0
    result += Double(a0)
    result += Double(a1)
    result += Double(a2)
    result += Double(a3)
    result += Double(a4)
    result += Double(a5)
    result += Double(a6)
    result += Double(a7)
    result += Double(a8)
    result += Double(a9)
    result += Double(a10)
    result += Double(a11)
    result += Double(a12)
    result += Double(a13)
    result += Double(a14)
    result += Double(a15)
    result += Double(a16)
    result += Double(a17)
    result += Double(a18)
    result += Double(a19)
    return result
}

public final class SwiftABIObject {
    let value: Int
    init(_ value: Int) { self.value = value }
}
@inline(never) public func swiftABIObject(_ value: SwiftABIObject?) -> SwiftABIObject? { value }
@inline(never) public func swiftABICreateObject(_ value: Int) -> SwiftABIObject { .init(value) }

@frozen public struct SwiftABIFour: BitwiseCopyable {
    public var a, b, c, d: Int64
}
@frozen public struct SwiftABIFive: BitwiseCopyable {
    public var a, b, c, d, e: Int64
}
@frozen public struct SwiftABISmall: BitwiseCopyable {
    public var a: Int8
    public var b: Int16
    public var c: Int32
    public var d: Double
}
@inline(never) public func swiftABIFour(_ value: SwiftABIFour) -> SwiftABIFour {
    .init(a: value.a + 1, b: value.b + 2, c: value.c + 3, d: value.d + 4)
}
@inline(never) public func swiftABIFive(_ value: SwiftABIFive) -> SwiftABIFive {
    .init(a: value.a + 1, b: value.b + 2, c: value.c + 3, d: value.d + 4, e: value.e + 5)
}
@inline(never) public func swiftABISmall(_ value: SwiftABISmall) -> SwiftABISmall {
    .init(a: value.a - 1, b: value.b + 2, c: value.c + 3, d: value.d + 4)
}

extension SwiftABIFour: ABIBridgeValue {
    public static let abiType = try! NativeType.structure(
        named: "Four",
        fields: Array(repeating: .int64, count: 4)
    )
    public init(nativeValue: NativeValue) throws {
        self = try unsafe nativeValue.read(as: Self.self)
    }
    public static func nativeValue(from value: Self) throws -> NativeValue {
        try .init(copying: value, as: abiType)
    }
}
extension SwiftABIFive: ABIBridgeValue {
    public static let abiType = try! NativeType.structure(
        named: "Five",
        fields: Array(repeating: .int64, count: 5)
    )
    public init(nativeValue: NativeValue) throws {
        self = try unsafe nativeValue.read(as: Self.self)
    }
    public static func nativeValue(from value: Self) throws -> NativeValue {
        try .init(copying: value, as: abiType)
    }
}
extension SwiftABISmall: ABIBridgeValue {
    public static let abiType = try! NativeType.structure(
        named: "Small",
        fields: [.int8, .int16, .int32, .double]
    )
    public init(nativeValue: NativeValue) throws {
        self = try unsafe nativeValue.read(as: Self.self)
    }
    public static func nativeValue(from value: Self) throws -> NativeValue {
        try .init(copying: value, as: abiType)
    }
}

private final class ForeignSwiftFour: ABIBridgeValue {
    static let abiType = SwiftABIFour.abiType
    let storage: NativeValue
    init(nativeValue: NativeValue) { storage = nativeValue }
    static func nativeValue(from value: ForeignSwiftFour) -> NativeValue { value.storage }
}

/// Formally indirect stand-ins for a resilient one-word value and a
/// five-word value.
private struct IndirectWord: ABIBridgeSwiftValue {
    var value: Int64
    static var swiftABIType: NativeType { try! .opaque(named: "IndirectWord") }
}
private struct IndirectBlock: ABIBridgeSwiftValue {
    var a, b, c, d, e: Int64
    static var swiftABIType: NativeType { try! .opaque(named: "IndirectBlock") }
}

@Suite(LookupBatch())
struct SwiftFunctionInvocationTests {
    #if os(macOS)
    @Test func completeNamesKeepTheRoleOfEachResultAddress() async throws {
        let module = "ResultRoles_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let library = try FixtureLibrary(
            swiftModule: module,
            swiftSource: """
                public struct Token {
                    public var value: Int64
                }
                @inline(never) public func tokenAndWords() -> (Token, Int64, Int64, Int64, Int64, Int64) {
                    (Token(value: 7), 1, 2, 3, 4, 5)
                }
                """,
            linkArguments: ["-enable-library-evolution"]
        )
        defer { library.cleanup() }
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let token = try await runtime.resolve(
                .swift(.type(module + ".Token")),
                in: .path(library.libraryURL)
            )
            let valueABIs: [NativeSwiftType: NativeType] = [token: try .opaque(named: token.name)]
            let name =
                "\(module).tokenAndWords() -> (\(module).Token, Swift.Int64, Swift.Int64, Swift.Int64, Swift.Int64, Swift.Int64)"
            // The token's output passes as an ordinary pointer, and the five words
            // as the indirect result.
            let call = try await runtime.resolve(
                .swift(
                    .function(
                        name,
                        as: (() -> (IndirectWord, Int64, Int64, Int64, Int64, Int64)).self,
                        valueABIs: valueABIs
                    )
                ),
                in: .path(library.libraryURL)
            )
            let (word, a, b, c, d, e) = try unsafe call.unsafeInvoke()
            #expect([word.value, a, b, c, d, e] == [7, 1, 2, 3, 4, 5])
            // Two outputs pass as two ordinary pointers, which leaves the indirect
            // result unset.
            do {
                _ = try await runtime.resolve(
                    .swift(
                        .function(
                            name,
                            as: (() -> (IndirectWord, IndirectBlock)).self,
                            valueABIs: valueABIs
                        )
                    ),
                    in: .path(library.libraryURL)
                )
                Issue.record("Two output addresses stood for an output and the indirect result")
            } catch let ABIResolutionError.signatureMismatch(mismatch) {
                #expect(mismatch.position == .result)
            }
        }
    }
    #endif

    @Test func labelOnlyLookupHandlesMixedNamedAndUnnamedArguments() async throws {
        for name in [
            "swiftABIMixedLabels(_:increment:)", "swiftABIAllNamed(value:increment:)",
            "swiftABIAllUnnamed(_:_:)",
        ] {
            let function = try await ABIRuntime.shared.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests." + name,
                        as: ((Int64, Int64) -> Int64).self
                    )
                )
            )
            #expect(try unsafe function.unsafeInvoke(35, 7) == 42)
        }
    }

    @Test func asyncLabelOnlyLookupHandlesMixedNamedAndUnnamedArguments() async throws {
        for name in [
            "swiftABIAsyncMixedLabels(_:increment:)", "swiftABIAsyncAllNamed(value:increment:)",
            "swiftABIAsyncAllUnnamed(_:_:)",
        ] {
            let function = try await ABIRuntime.shared.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests." + name,
                        as: (@concurrent (Int64, Int64) async -> Int64).self
                    )
                )
            )
            #expect(try unsafe await function.unsafeInvoke(35, 7) == 42)
        }
    }

    @MainActor @Test func labelOnlyNamesUseCanonicalImportedClassNames() async throws {
        let function = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIImportedObject(_:)",
                    as: ((NSString) -> NSString).self
                )
            )
        )
        let value = NSString(string: "value")
        #expect(try unsafe function.unsafeInvoke(value) === swiftABIImportedObject(value))
        let optional = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIOptionalImportedObject(_:)",
                    as: ((NSString?) -> NSString?).self
                )
            )
        )
        #expect(try unsafe optional.unsafeInvoke(value) === swiftABIOptionalImportedObject(value))
        #expect(try unsafe optional.unsafeInvoke(nil) == nil)
    }

    @Test func voidValuesPointersAndReusableImageScopes() async throws {
        typealias EmptyArgument = ()
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let symbol = try runtime.resolveAndWait(
                .swift(.symbol("ABIBridgeTests.swiftABIAnswer() -> Swift.Int32"))
            )
            let empty = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIVoid(_:)",
                        as: ((EmptyArgument) -> Int32).self
                    )
                ),
                in: .image(symbol.image)
            )
            #expect(try unsafe empty.unsafeInvoke(()) == swiftABIVoid(()))
            let store = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIStore(_:)",
                        as: ((UnsafeMutablePointer<Int32>) -> Void).self
                    )
                ),
                in: .path(URL(fileURLWithPath: symbol.image.path))
            )
            var value: Int32 = 0
            try withUnsafeMutablePointer(to: &value) { try unsafe store.unsafeInvoke($0) }
            #expect(value == 42)
        }
    }

    @Test func foreignClassWrappersUseTheirDeclaredValueLayout() async throws {
        let function = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIFour(ABIBridgeTests.SwiftABIFour) -> ABIBridgeTests.SwiftABIFour",
                    as: ((ForeignSwiftFour) -> ForeignSwiftFour).self
                )
            )
        )
        let input = ForeignSwiftFour(
            nativeValue: try .init(
                copying: SwiftABIFour(a: 1, b: 2, c: 3, d: 4),
                as: SwiftABIFour.abiType
            )
        )
        let output = try unsafe function.unsafeInvoke(input)
        let value = try unsafe output.storage.read(as: SwiftABIFour.self)
        #expect([value.a, value.b, value.c, value.d] == [2, 4, 6, 8])
    }

    @Test func completeNamesRejectHostTypesWithAnotherLowering() async throws {
        let answer = "ABIBridgeTests.swiftABIAnswer() -> Swift.Int32"
        func expectMismatch<Signature>(
            _ name: String,
            as signature: Signature.Type,
            at position: ABIResolutionError.SignatureMismatch.Position
        ) {
            do {
                _ = try ABIRuntime.shared.resolveAndWait(.swift(.function(name, as: signature)))
                Issue.record("\(signature) resolved \(name)")
            } catch let ABIResolutionError.signatureMismatch(mismatch) {
                #expect(mismatch.position == position)
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
        expectMismatch(answer, as: (() -> Double).self, at: .result)
        expectMismatch(answer, as: (() -> Float).self, at: .result)
        expectMismatch(answer, as: (() -> String).self, at: .result)
        expectMismatch(
            "ABIBridgeTests.swiftABINegative(Swift.Int8) -> Swift.Int8",
            as: ((Double) -> Int8).self,
            at: .argument(0)
        )
        // An adapter that the declaration lowers the same way still resolves.
        let unsigned = try ABIRuntime.shared.resolveAndWait(
            .swift(
                .function(
                    answer,
                    as: (() -> UInt32).self
                )
            )
        )
        #expect(try unsafe unsigned.unsafeInvoke() == 42)
    }

    @Test func completeNamesCompareTheSlotsOfTupleParameters() throws {
        // A tuple parameter expands into its elements, which a struct with the
        // same fields puts in the same registers.
        let sum = try ABIRuntime.shared.resolveAndWait(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIPointSum((Swift.Double, Swift.Double)) -> Swift.Double",
                    as: ((CGPoint) -> Double).self
                )
            )
        )
        #expect(try unsafe sum.unsafeInvoke(CGPoint(x: 1.5, y: 2.5)) == 4)
        // Each Int32 element takes its own register, which one Int64 does not.
        do {
            _ = try ABIRuntime.shared.resolveAndWait(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIPairSum((Swift.Int32, Swift.Int32)) -> Swift.Int32",
                        as: ((Int64) -> Int32).self
                    )
                )
            )
            Issue.record("An Int64 was accepted for two Int32 elements")
        } catch let ABIResolutionError.signatureMismatch(mismatch) {
            #expect(mismatch.position == .argument(0))
        }
    }

    @Test func completeNamesLowerCFunctionPointersInsideTuples() throws {
        typealias Body = @convention(c) (Int64) -> Int64
        // A C function pointer passes as one pointer wherever a tuple holds it.
        let apply = try ABIRuntime.shared.resolveAndWait(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIApplyForeignPair((@convention(c) (Swift.Int64) -> Swift.Int64, Swift.Int64)) -> Swift.Int64",
                    as: (((UnsafeRawPointer, Int64)) -> Int64).self
                )
            )
        )
        let body: Body = { $0 + 21 }
        let address = unsafeBitCast(body, to: UnsafeRawPointer.self)
        #expect(try unsafe apply.unsafeInvoke((address, 21)) == 42)
        let make = try ABIRuntime.shared.resolveAndWait(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIMakeForeignPair() -> ((@convention(c) (Swift.Int64) -> Swift.Int64)?, Swift.Int64)",
                    as: (() -> (UnsafeRawPointer?, Int64)).self
                )
            )
        )
        let (pointer, value) = try unsafe make.unsafeInvoke()
        let made = try #require(pointer)
        #expect(unsafeBitCast(made, to: Body.self)(value) == 42)
    }

    @Test func immutableInterfaceCanBeUsedConcurrently() async throws {
        let function = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIString(_:)",
                    as: ((String) -> String).self
                )
            )
        )
        let add = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIAllUnnamed(_:_:)",
                    as: ((Int64, Int64) -> Int64).self
                )
            )
        )
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<16 {
                group.addTask {
                    let value = try unsafe add.unsafeInvoke(Int64(index), 7)
                    #expect(value == Int64(index) + 7)
                    return try unsafe function.unsafeInvoke(String(index))
                }
            }
            var results: Set<String> = []
            for try await result in group { results.insert(result) }
            #expect(results == Set((0..<16).map { "\($0)!" }))
        }
    }

    @Test func scalarResultsAndArguments() async throws {
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let answer = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIAnswer() -> Swift.Int32",
                        as: (() -> Int32).self
                    )
                )
            )
            #expect(try unsafe answer.unsafeInvoke() == swiftABIAnswer())
            let negative = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABINegative(Swift.Int8) -> Swift.Int8",
                        as: ((Int8) -> Int8).self
                    )
                )
            )
            #expect(try unsafe negative.unsafeInvoke(-12) == swiftABINegative(-12))
            let negate = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABINegate(Swift.Bool) -> Swift.Bool",
                        as: ((Bool) -> Bool).self
                    )
                )
            )
            #expect(try unsafe negate.unsafeInvoke(false) == swiftABINegate(false))
            #expect(try unsafe negate.unsafeInvoke(true) == swiftABINegate(true))
        }
    }

    @Test func manyIntegerAndFloatingArgumentsSpillIndependently() async throws {
        let function = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ABIBridgeTests.swiftABIMany(Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int32, Swift.Int8, Swift.Int16, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Float, Swift.Double) -> Swift.Double",
                    as: ((
                        Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int8, Int16, Float,
                        Float,
                        Float, Float, Float, Float, Float, Float, Float, Double
                    ) -> Double).self
                )
            )
        )
        #expect(
            try unsafe function.unsafeInvoke(
                1,
                2,
                3,
                4,
                5,
                6,
                7,
                8,
                9,
                10,
                11,
                12,
                13,
                14,
                15,
                16,
                17,
                18,
                19,
                20
            ) == swiftABIMany(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)
        )
    }

    @Test func stringOwnershipAndFourFloatingResultRegisters() async throws {
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let append = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIString(Swift.String) -> Swift.String",
                        as: ((String) -> String).self
                    )
                )
            )
            for length in [0, 4, 80, 1024] {
                let value = String(repeating: "ab", count: length)
                #expect(try unsafe append.unsafeInvoke(value) == swiftABIString(value))
            }
            let rect = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIRect(__C.CGRect) -> __C.CGRect",
                        as: ((CGRect) -> CGRect).self
                    )
                )
            )
            let value = CGRect(x: 1, y: 2, width: 3, height: 4)
            #expect(try unsafe rect.unsafeInvoke(value) == swiftABIRect(value))
        }
    }

    @MainActor @Test func objectArgumentsAreBorrowedAndResultsAreOwned() async throws {
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let echo = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIObject(_:)",
                        as: ((SwiftABIObject?) -> SwiftABIObject?).self
                    )
                )
            )
            var object: SwiftABIObject? = .init(42)
            weak let observed = object
            var returned = try unsafe echo.unsafeInvoke(object)
            #expect(returned === swiftABIObject(object))
            object = nil
            #expect(observed != nil && returned?.value == 42)
            returned = nil
            #expect(observed == nil)
            #expect(try unsafe echo.unsafeInvoke(nil) == nil)
            let create = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABICreateObject(Swift.Int) -> ABIBridgeTests.SwiftABIObject",
                        as: ((Int) -> SwiftABIObject).self
                    )
                )
            )
            var created: SwiftABIObject? = try unsafe create.unsafeInvoke(7)
            weak let createdReference = created
            #expect(created?.value == swiftABICreateObject(7).value)
            created = nil
            #expect(createdReference == nil)
        }
    }

    @Test func directAndIndirectAggregateResultsAndIntegerCoalescing() async throws {
        let runtime = ABIRuntime()
        try await runtime.prepare { _ async throws in
            let four = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIFour(ABIBridgeTests.SwiftABIFour) -> ABIBridgeTests.SwiftABIFour",
                        as: ((SwiftABIFour) -> SwiftABIFour).self
                    )
                )
            )
            let a = try unsafe four.unsafeInvoke(.init(a: 1, b: 2, c: 3, d: 4))
            let expectedA = swiftABIFour(.init(a: 1, b: 2, c: 3, d: 4))
            #expect([a.a, a.b, a.c, a.d] == [expectedA.a, expectedA.b, expectedA.c, expectedA.d])
            let five = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIFive(ABIBridgeTests.SwiftABIFive) -> ABIBridgeTests.SwiftABIFive",
                        as: ((SwiftABIFive) -> SwiftABIFive).self
                    )
                )
            )
            let b = try unsafe five.unsafeInvoke(.init(a: 1, b: 2, c: 3, d: 4, e: 5))
            let expectedB = swiftABIFive(.init(a: 1, b: 2, c: 3, d: 4, e: 5))
            #expect(
                [b.a, b.b, b.c, b.d, b.e] == [
                    expectedB.a, expectedB.b, expectedB.c, expectedB.d, expectedB.e,
                ]
            )
            let small = try await runtime.resolve(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABISmall(ABIBridgeTests.SwiftABISmall) -> ABIBridgeTests.SwiftABISmall",
                        as: ((SwiftABISmall) -> SwiftABISmall).self
                    )
                )
            )
            let c = try unsafe small.unsafeInvoke(.init(a: -5, b: 20, c: 30, d: 1.5))
            let expectedC = swiftABISmall(.init(a: -5, b: 20, c: 30, d: 1.5))
            #expect(
                c.a == expectedC.a && c.b == expectedC.b && c.c == expectedC.c && c.d == expectedC.d
            )
        }
    }

    @Test func unsupportedRepresentationsAndMissingDeclarationsThrow() async throws {
        for name in [
            "Example.generic<A>(A) -> A",
            "Example.asyncFunction() async -> Swift.Int",
            "Example.throwing() throws -> Swift.Int",
        ] {
            #expect(throws: ABIResolutionError.self) {
                _ = try ABIRuntime.shared.resolveAndWait(
                    .swift(
                        .function(
                            name,
                            as: (() -> Int).self
                        )
                    )
                )
            }
        }
        #expect(throws: ABIResolutionError.self) {
            _ = try ABIRuntime.shared.resolveAndWait(
                .swift(
                    .function(
                        "Example.invalid(_:_:)",
                        as: ((Int) -> Int).self
                    )
                )
            )
        }
        #expect(throws: ABIResolutionError.self) {
            _ = try ABIRuntime.shared.resolveAndWait(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIAnswer() -> Swift.Int32",
                        as: (() -> Character).self
                    )
                )
            )
        }
        #expect(throws: ABIResolutionError.self) {
            _ = try ABIRuntime.shared.resolveAndWait(
                .swift(
                    .function(
                        "ABIBridgeTests.swiftABIAbsent() -> ()",
                        as: (() -> Void).self
                    )
                )
            )
        }
    }
}
