#if DEBUG
@testable import ABIBridge
#else
import ABIBridge
#endif
import Foundation
import ManagedSwiftFixtures
import Synchronization
import Testing

extension ScalarFailure: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType { .int64 }
}
extension FloatingFailure: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType { .double }
}
extension ManagedFailure: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType {
        try! .structure(named: "ManagedFailure", fields: [.pointer, .int64])
    }
}
extension LargeFailure: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType {
        try! .structure(named: "LargeFailure", fields: [.pointer, .int64, .int64, .int64, .int64])
    }
}
extension ResilientFailure: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType { try! .opaque(named: "ResilientFailure") }
}
extension ErrorSuccessPayload: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType { LargeFailure.swiftABIType }
}

private final class NativeErrorCounter: Sendable {
    let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

private func nativeFailure<Value>(_ body: () throws -> Value) throws -> NativeSwiftError {
    do {
        _ = try body()
        throw ABIResolutionError.unsupportedDeclaration("Expected the native implementation to throw")
    } catch let error as NativeSwiftError {
        return error
    }
}

extension ThrowingCounter: ABIBridgeSwiftValue {
    public static var swiftABIType: NativeType { .int64 }
}

@Suite(.serialized)
struct SwiftThrowingWitnessTests {
    private func resolveAsyncWitness() async throws -> NativeSwiftMethod<
        @concurrent (ErrorLifetimeToken, Bool) async throws(LargeFailure) -> Int64
    > {
        let type = try await ABIRuntime.shared.resolve(
            .swift(.type("ManagedSwiftFixtures.ThrowingCounter", as: ThrowingCounter.self))
        )
        return try await type.resolve(
            .swift(
                .method(
                    "ManagedSwiftFixtures.ThrowingCounterWitness.asyncLargeResult(_:_:)",
                    as: (@concurrent (ErrorLifetimeToken, Bool) async throws(LargeFailure) -> Int64)
                        .self
                )
            )
        )
    }

    private func resolveSyncGenericWitness() async throws -> NativeSwiftMethod<
        (LargeFailure, Bool) throws(LargeFailure) -> Int64
    > {
        let type = try await ABIRuntime.shared.resolve(
            .swift(.type("ManagedSwiftFixtures.ThrowingCounter", as: ThrowingCounter.self))
        )
        return try await type.resolve(
            .swift(
                .method(
                    "ManagedSwiftFixtures.ThrowingCounterWitness.syncResult(_:_:)",
                    as: ((LargeFailure, Bool) throws(LargeFailure) -> Int64).self,
                    genericArguments: [.type(LargeFailure.self)]
                )
            )
        )
    }

    private func expectLargeFailure(_ error: any Error, token: ErrorLifetimeToken) throws {
        let failure = try #require(error as? LargeFailure)
        #expect(failure.token === token)
        #expect([failure.a, failure.b, failure.c, failure.d] == [1, 2, 3, 4])
    }

    @Test func asyncWitnessReturnsIndirectTypedError() async throws {
        let method = try await resolveAsyncWitness()
        let receiver = ThrowingCounter(42)
        let token = ErrorLifetimeToken()
        do {
            _ = try unsafe await method.unsafeInvoke(on: receiver, token, true)
            Issue.record("Expected the native witness to throw")
        } catch let error as NativeSwiftError {
            try error.withUnderlyingError { try expectLargeFailure($0, token: token) }
        }
        #expect(try unsafe await method.unsafeInvoke(on: receiver, token, false) == 42)
    }

    @Test func syncGenericWitnessReturnsIndirectTypedError() async throws {
        let method = try await resolveSyncGenericWitness()
        let receiver = ThrowingCounter(42)
        let token = ErrorLifetimeToken()
        let failure = LargeFailure(token)
        let error = try nativeFailure {
            try unsafe method.unsafeInvoke(on: receiver, failure, true)
        }
        try error.withUnderlyingError { try expectLargeFailure($0, token: token) }
        #expect(try unsafe method.unsafeInvoke(on: receiver, failure, false) == 42)
    }

    @Test func asyncWitnessHookReturnsIndirectTypedError() async throws {
        let method = try await resolveAsyncWitness()
        let token = ErrorLifetimeToken()
        let hook = try unsafe await method.hookVirtualCalls(onFailure: { Issue.record($0) }) {
            call,
            _,
            fail in
            if fail { throw LargeFailure(token) }
            return try await call.proceed(token, false) + 1
        }
        defer { hook.invalidate() }
        let receiver = ThrowingCounter(42)
        do {
            _ = try await invokeAsyncThrowingWitness(receiver, ErrorLifetimeToken(), true)
            Issue.record("Expected the async witness hook to throw")
        } catch {
            try expectLargeFailure(error, token: token)
        }
        #expect(try await invokeAsyncThrowingWitness(receiver, token, false) == 43)
    }

    @Test func syncWitnessHookReturnsIndirectTypedError() async throws {
        let method = try await resolveSyncGenericWitness()
        let token = ErrorLifetimeToken()
        let failure = LargeFailure(token)
        let hook = try unsafe await method.hookVirtualCalls(onFailure: { Issue.record($0) }) {
            call,
            failure,
            fail in
            if fail { throw LargeFailure(token) }
            return try call.proceed(failure, false) + 1
        }
        defer { hook.invalidate() }
        let receiver = ThrowingCounter(42)
        do {
            // The native witness would throw the input, which carries a different token.
            _ = try invokeSyncThrowingWitness(receiver, LargeFailure(ErrorLifetimeToken()), true)
            Issue.record("Expected the synchronous witness hook to throw")
        } catch {
            try expectLargeFailure(error, token: token)
        }
        #expect(try invokeSyncThrowingWitness(receiver, failure, false) == 43)
    }
}

struct SwiftThrowingInvocationTests {
    @Test func mutationWritesBackEvenWhenNativeCodeThrows() async throws {
        let type = try await ABIRuntime.shared.resolve(
            .swift(.type("ManagedSwiftFixtures.ThrowingCounter", as: ThrowingCounter.self))
        )
        let advance = try await type.resolve(
            .swift(
                .method(
                    "advance(_:)",
                    as: ((Bool) throws(ScalarFailure) -> Int64).self,
                    receiver: .mutating
                )
            )
        )
        var value = ThrowingCounter(40)
        #expect(try unsafe advance.unsafeInvoke(on: &value, false) == 41)
        let error = try nativeFailure { try unsafe advance.unsafeInvoke(on: &value, true) }
        #expect(value.count == 42)
        error.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 42) }
        let getter = try await type.resolve(
            .swift(
                .getter(
                    "rejected",
                    as: (() throws(ScalarFailure) -> Int64).self
                )
            )
        )
        let getterError = try nativeFailure { try unsafe getter.unsafeInvoke(on: value) }
        getterError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 42) }
        let staticGetter = try await type.resolve(
            .swift(
                .staticGetter(
                    "rejected",
                    as: (() throws(ScalarFailure) -> Int64).self
                )
            )
        )
        let staticError = try nativeFailure { try unsafe staticGetter.unsafeInvoke() }
        staticError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 99) }
        let staticMethod = try await type.resolve(
            .swift(
                .staticMethod(
                    "result(_:)",
                    as: ((Bool) throws(ScalarFailure) -> Int8).self
                )
            )
        )
        #expect(try unsafe staticMethod.unsafeInvoke(false) == 7)
        let methodError = try nativeFailure { try unsafe staticMethod.unsafeInvoke(true) }
        methodError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 42) }
    }

    @Test func hiddenErrorOutputSpillsAfterOrdinaryStackArguments() async throws {
        let call = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.stackedErrorResult(_:_:_:_:_:_:_:_:_:_:)",
                    as: ((
                        Int64, Int64, Int64, Int64, Int64, Int64, Int64, Int64, ErrorLifetimeToken,
                        Bool
                    )
                        throws(LargeFailure) -> Int64).self
                )
            )
        )
        let token = ErrorLifetimeToken()
        #expect(try unsafe call.unsafeInvoke(1, 2, 3, 4, 5, 6, 7, 8, token, false) == 36)
        let error = try nativeFailure { try unsafe call.unsafeInvoke(1, 2, 3, 4, 5, 6, 7, 8, token, true) }
        error.withUnderlyingError { #expect(($0 as? LargeFailure)?.token === token) }
    }

    @Test func boundMembersUseTheSameThrowingContract() async throws {
        let owner = try ThrowingOwner(ErrorLifetimeToken(), false)
        let call = try await ABIRuntime.shared.object(owner).resolve(
            .swift(
                .method(
                    "value(_:)",
                    as: ((Bool) throws(ManagedFailure) -> String).self
                )
            )
        )
        #expect(try unsafe call.unsafeInvoke(false) == String(repeating: "member", count: 100))
        let error = try nativeFailure { try unsafe call.unsafeInvoke(true) }
        error.withUnderlyingError { #expect(($0 as? ManagedFailure)?.token === owner.token) }
    }

    @Test func effectMismatchIsRejectedBeforeReplacementPreparation() async throws {
        let runtime = ABIRuntime.shared
        let untyped = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.untypedResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws -> String).self
                )
            )
        )
        let typed = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.managedErrorResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(ManagedFailure) -> String).self
                )
            )
        )
        do {
            _ = try unsafe await untyped.prepareImportedReplacement(with: typed, in: .automatic)
            Issue.record("An incompatible typed error must not replace an untyped error")
        } catch ABIResolutionError.signatureMismatch {}
    }

    @Test func untypedErrorsPreserveValuesAndOwnership() async throws {
        let call = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.untypedResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws -> String).self
                )
            )
        )
        let destroyed = NativeErrorCounter()
        weak var observed: ErrorLifetimeToken?
        var saved: NativeSwiftError?
        do {
            let token = ErrorLifetimeToken { destroyed.increment() }
            observed = token
            #expect(try unsafe call.unsafeInvoke(token, false) == String(repeating: "success", count: 100))
            saved = try nativeFailure { try unsafe call.unsafeInvoke(token, true) }
            try saved?.withUnderlyingError {
                let actual = try #require($0 as? ManagedFailure)
                #expect(actual.token === token && actual.code == 42)
            }
        }
        withExtendedLifetime(saved) { #expect(observed != nil && destroyed.count == 0) }
        saved = nil
        #expect(observed == nil && destroyed.count == 1)
    }

    @Test func cocoaErrorRetainsItsUserInfo() async throws {
        let call = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.cocoaErrorResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws -> String).self
                )
            )
        )
        let token = ErrorLifetimeToken()
        let error = try nativeFailure { try unsafe call.unsafeInvoke(token, true) }
        error.withUnderlyingError {
            let actual = $0 as NSError
            #expect(actual.domain == "ABIFixture" && actual.code == 42)
            #expect(actual.userInfo["token"] as? ErrorLifetimeToken === token)
        }
        #expect(error.errorDescription != nil)
    }

    @Test func typedErrorsUseDirectIndirectAndReferenceOwnership() async throws {
        func check<Failure: Error>(
            _ failure: Failure.Type, name: String, inspect: (Failure, ErrorLifetimeToken) -> Bool
        ) async throws {
            let call = try await ABIRuntime.shared.resolve(
                .swift(
                    .function(
                        "ManagedSwiftFixtures." + name + "(_:_:)",
                        as: ((ErrorLifetimeToken, Bool) throws(Failure) -> String).self
                    )
                )
            )
            let destroyed = NativeErrorCounter()
            weak var observed: ErrorLifetimeToken?
            var saved: NativeSwiftError?
            do {
                let token = ErrorLifetimeToken { destroyed.increment() }
                observed = token
                #expect(try unsafe call.unsafeInvoke(token, false) == String(repeating: "success", count: 100))
                saved = try nativeFailure { try unsafe call.unsafeInvoke(token, true) }
                try saved?.withUnderlyingError {
                    let actual = try #require($0 as? Failure)
                    #expect(inspect(actual, token))
                }
            }
            withExtendedLifetime(saved) { #expect(observed != nil && destroyed.count == 0) }
            saved = nil
            #expect(observed == nil && destroyed.count == 1)
        }
        try await check(ManagedFailure.self, name: "managedErrorResult") { $0.token === $1 && $0.code == 42 }
        try await check(LargeFailure.self, name: "largeErrorResult") { $0.token === $1 && $0.a == 1 && $0.d == 4 }
        try await check(ResilientFailure.self, name: "resilientErrorResult") { $0.token === $1 && $0.code == 42 }
        try await check(ReferenceFailure.self, name: "referenceErrorResult") { $0.token === $1 && $0.code == 42 }
        // A typed error is a whole result, which passes by address once its
        // frozen layout would, whether or not the type is resilient.
        try await check(UndecidedFailure.self, name: "undecidedErrorResult") {
            $0.token === $1 && $0.detail == String(repeating: "detail", count: 10)
        }
    }

    @Test func zeroPayloadAndMixedResultBanksDoNotHideFailure() async throws {
        let runtime = ABIRuntime.shared
        let zero = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.scalarErrorResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(ScalarFailure) -> String).self
                )
            )
        )
        let floating = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.scalarErrorFloatingResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(ScalarFailure) -> Double).self
                )
            )
        )
        let empty = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.scalarErrorVoidResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(ScalarFailure) -> Void).self
                )
            )
        )
        let floatingError = try await runtime.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.floatingErrorResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(FloatingFailure) -> String).self
                )
            )
        )
        let token = ErrorLifetimeToken()
        #expect(try unsafe zero.unsafeInvoke(token, false) == String(repeating: "success", count: 100))
        #expect(try unsafe floating.unsafeInvoke(token, false) == 1.5)
        try unsafe empty.unsafeInvoke(token, false)
        let zeroError = try nativeFailure { try unsafe zero.unsafeInvoke(token, true) }
        zeroError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 0) }
        let floatingResultError = try nativeFailure { try unsafe floating.unsafeInvoke(token, true) }
        floatingResultError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 42) }
        let voidError = try nativeFailure { try unsafe empty.unsafeInvoke(token, true) }
        voidError.withUnderlyingError { #expect(($0 as? ScalarFailure)?.code == 42) }
        let indirect = try nativeFailure { try unsafe floatingError.unsafeInvoke(token, true) }
        indirect.withUnderlyingError { #expect(($0 as? FloatingFailure)?.value == 1.5) }
    }

    @Test func indirectResultAndErrorInitializeOnlyTheirSelectedStorage() async throws {
        let call = try await ABIRuntime.shared.resolve(
            .swift(
                .function(
                    "ManagedSwiftFixtures.bothIndirectResult(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(LargeFailure) -> ErrorSuccessPayload)
                        .self
                )
            )
        )
        let token = ErrorLifetimeToken()
        let result = try unsafe call.unsafeInvoke(token, false)
        #expect(result.token === token && result.a == 10 && result.d == 40)
        let error = try nativeFailure { try unsafe call.unsafeInvoke(token, true) }
        try error.withUnderlyingError {
            let actual = try #require($0 as? LargeFailure)
            #expect(actual.token === token && actual.a == 1 && actual.d == 4)
        }
    }

    @Test func throwingInitializerAndMemberPreserveErrorAndArgumentOwnership() async throws {
        let type = try await ABIRuntime.shared.resolve(
            .swift(.type("ManagedSwiftFixtures.ThrowingOwner"))
        )
        let initialize = try await type.resolve(
            .swift(
                .initializer(
                    "init(_:_:)",
                    as: ((ErrorLifetimeToken, Bool) throws(ManagedFailure) -> ThrowingOwner).self
                )
            )
        )
        let value = try await type.resolve(
            .swift(
                .method(
                    "value(_:)",
                    as: ((Bool) throws(ManagedFailure) -> String).self
                )
            )
        )
        let destroyed = NativeErrorCounter()
        weak var observed: ErrorLifetimeToken?
        var saved: NativeSwiftError?
        do {
            let token = ErrorLifetimeToken { destroyed.increment() }
            observed = token
            let error = try nativeFailure { try unsafe initialize.unsafeInvoke(token, true) }
            error.withUnderlyingError { #expect(($0 as? ManagedFailure)?.code == 43) }
            let owner = try unsafe initialize.unsafeInvoke(token, false)
            #expect(owner.token === token)
            #expect(try unsafe value.unsafeInvoke(on: owner, false) == String(repeating: "member", count: 100))
            saved = try nativeFailure { try unsafe value.unsafeInvoke(on: owner, true) }
            saved?.withUnderlyingError { #expect(($0 as? ManagedFailure)?.code == 44) }
        }
        withExtendedLifetime(saved) { #expect(observed != nil && destroyed.count == 0) }
        saved = nil
        #expect(observed == nil && destroyed.count == 1)
    }
}
