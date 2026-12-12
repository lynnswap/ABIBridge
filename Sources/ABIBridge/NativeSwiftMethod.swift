/// A Swift invocation and its subsequent writeback both failed.
///
/// The native call or callback body ran and either threw or failed its result conversion. Argument or receiver writeback then failed too; both errors remain available.
public struct NativeSwiftWritebackError: Error {
    /// The invocation or result-conversion failure.
    public let invocationError: any Error
    /// The subsequent argument- or receiver-writeback failure.
    public let writebackError: any Error
}

/// A captured Swift member implementation with an explicit receiver.
///
/// Invocation calls the implementation selected during lookup. It does not perform virtual redispatch. Handles retain their type and implementation images, while callers satisfy receiver lifetime and isolation requirements.
public struct NativeSwiftMethod<Signature>: Sendable {
    /// The exported symbol that names this member's declaration.
    public var symbol: ResolvedSymbol { entry.symbol }
    /// The selected declaration, as written in source.
    public var declaration: NativeDeclaration { entry.declaration }

    private(set) var entry: SwiftEntry
    let type: NativeSwiftType
    let receiver: SwiftReceiverPlan
    let consumesArguments: Bool
    var errorPlan: SwiftErrorPlan? { call.errorPlan }
    let call: SwiftCallablePlan

    /// - Parameter generic: The selected declaration's call plan.
    init(
        entry: SwiftEntry,
        signature: SwiftFunctionSignature,
        type: NativeSwiftType,
        receiver: SwiftReceiverPlan,
        consumesArguments: Bool = false,
        generic: SwiftGenericCallPlan
    ) throws {
        self.entry = entry
        self.type = type
        self.receiver = receiver
        self.consumesArguments = consumesArguments
        call = try SwiftCallablePlan(
            signature: signature,
            entry: entry,
            resolver: type.resolver,
            trailingType: receiver.trailingType,
            consumesArguments: consumesArguments,
            generic: generic
        )
        if try call.values.resultCanBorrowInputs(declaration: generic) {
            try receiver.requireBorrowable(
                borrowed: generic.binding.declaration.borrowedInputs.map { $0.contains(.receiver) }
            )
        }
    }

    func capturing(_ implementation: RuntimeImplementation) -> Self {
        var result = self
        result.entry.implementation = implementation
        return result
    }

    /// Requires a member that hooks and replacements can intercept: a method,
    /// or a property's or subscript's getter or setter, as the declaration's
    /// record says, not an initializer, a deinitializer, or a coroutine.
    func requireOrdinaryCalls() throws {
        guard let record = entry.record, record.kind == .function || record.accessor != nil
        else {
            throw ABIResolutionError.unsupportedDeclaration(
                "Swift member hooks and replacements require ordinary instance methods or getters/setters, not lifecycle or coroutine entries."
            )
        }
    }

    /// Requires that `replacement`'s declaration receives the calls of this
    /// member's declaration: its receiver and its call plan.
    func requireReplacement<ReplacementSignature>(
        _ replacement: NativeSwiftMethod<ReplacementSignature>
    ) throws {
        try receiver.requireReplacement(
            replacement.receiver,
            declaration: replacement.declaration
        )
        try call.requireReplacement(replacement.call, declaration: replacement.declaration)
    }

    /// The lookup type's virtual-table entry of this member, which virtual
    /// hooks and replacements change: the entry whose code lookup selected,
    /// or else the entry that the declaration's method descriptors name.
    func virtualDispatch() throws -> SwiftVirtualDispatch {
        try type.resolver.withCachedLookups {
            try SwiftVirtualDispatch(type: type, entry: entry, asynchronous: call.isAsync)
        }
    }

    /// Retains an object for repeated calls to this captured implementation.
    ///
    /// Binding reuses the prepared call without calling the member. Invocation validates the object representation and receiver type using the original plan, and honors its ownership and isolation contract. Value receivers use explicit invocation.
    public func bind(to receiver: AnyObject) throws -> NativeBoundSwiftMethod<Signature> {
        guard
            self.receiver.mode == .object
                || (self.receiver.metadata is AnyClass && !self.receiver.isMutating)
        else {
            throw ABIResolutionError.unsupportedDeclaration("Only Swift class members can bind a retained object.")
        }
        return NativeBoundSwiftMethod(method: self, receiver: receiver)
    }

    /// Calls the prepared instance member with an explicit receiver.
    ///
    /// Typed receivers transfer an independent copy to consuming members. NativeSwiftValue accesses its owned storage directly: mutating members update that value and consuming members leave its handle consumed. NativeSwiftBorrowedValue permits mutation when supplied by a native inout callback; other borrows are read-only. Borrowed storage cannot be consumed. The lookup's ownership options must match the actual native declaration.
    ///
    /// - Parameters:
    ///   - receiver: An instance or adapter matching the declaring native type.
    ///   - values: Explicit method arguments.
    /// - Returns: The converted result.
    /// - Throws: A NativeSwiftError or a receiver conversion/invocation error. Use the inout
    ///   overload for a mutating typed value; owned runtime values update in place.
    @unsafe public func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) throws -> Result where Signature == (repeat each Argument) throws(Failure) -> Result {
        try unsafe invoke(on: receiver, repeat each values)
    }

    @unsafe public func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) throws -> Result where Signature == @Sendable (repeat each Argument) throws(Failure) -> Result {
        try unsafe invoke(on: receiver, repeat each values)
    }

    /// Calls a member and writes the receiver value back to the caller.
    ///
    /// The receiver's adapter must describe the actual native value layout. Native side effects occur before a possible writeback conversion failure.
    /// - Parameters:
    ///   - receiver: A caller-owned value updated by a mutating member.
    ///   - values: Explicit method arguments.
    /// - Returns: The converted method result.
    /// - Throws: A NativeSwiftError or a receiver, result, or writeback conversion error.
    @unsafe public func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) throws -> Result where Signature == (repeat each Argument) throws(Failure) -> Result {
        try unsafe invoke(on: &receiver, repeat each values)
    }

    @unsafe public func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) throws -> Result where Signature == @Sendable (repeat each Argument) throws(Failure) -> Result {
        try unsafe invoke(on: &receiver, repeat each values)
    }

    @unsafe private func invoke<Result, each Argument>(
        _ storage: NativeValueStorage, didInvoke: (() -> Void)? = nil, _ values: repeat each Argument
    ) throws -> Result {
        guard case .synchronous(let call) = call else { preconditionFailure("A synchronous signature has a synchronous call plan.") }
        try call.values.requireIndependentResult()
        return try unsafe invoke(storage, didInvoke: didInvoke, repeat each values) {
            try call.values.decode($0, retaining: $1, retainingCode: $2)
        }
    }

    @unsafe private func invoke<Output: ~Copyable, each Argument>(
        _ storage: NativeValueStorage, didInvoke: (() -> Void)? = nil, _ values: repeat each Argument,
        processingResult: (NativeValueStorage, Any?, Any?) throws -> Output
    ) throws -> Output {
        guard case .synchronous(let call) = call else { preconditionFailure("A synchronous signature has a synchronous call plan.") }
        defer { withExtendedLifetime(storage) {} }
        let context = try unsafe receiver.context(for: storage)
        // Typed and raw-pointer receivers need a separate +1. An owned runtime
        // receiver already transfers its reference through its access lease.
        let consumedObject = receiver.isConsuming && receiver.mode == .object && !storage.transfersOwnership
            ? Unmanaged<AnyObject>.fromOpaque(context!).retain() : nil
        var invoked = false
        defer { if !invoked { consumedObject?.release() } }
        return try unsafe call.invoke(
            entry: entry, context: context,
            trailingValue: receiver.mode == .value ? storage : nil, receiverStorage: storage,
            retaining: (entry.symbol, type, storage.ownerForResult), retainingCode: type.image, didInvoke: {
                invoked = true
                if receiver.isConsuming && (receiver.mode != .object || storage.transfersOwnership) { storage.relinquishValue() }
                didInvoke?()
            }, repeat each values, processingResult: processingResult
        )
    }
}

// Releasing a receiver may execute native destruction code. Keep the captured
// method (and its images) alive until that release finishes.
final class SwiftObjectMethodBinding {
    var receiver: AnyObject?
    let owner: Any
    init(receiver: AnyObject, owner: Any) {
        self.receiver = receiver
        self.owner = owner
    }
    deinit { withExtendedLifetime(owner) { receiver = nil } }
}

/// A captured Swift implementation bound to a retained object.
///
/// The handle remains in the caller's isolation domain and retains the receiver and implementation images until its last copy is released.
public struct NativeBoundSwiftMethod<Signature> {
    /// The prepared implementation, independent of this retained receiver.
    ///
    /// Copies retain the type and implementation images, but not this binding. Calls on another compatible receiver preserve the captured implementation.
    public let method: NativeSwiftMethod<Signature>
    private let binding: SwiftObjectMethodBinding

    init(method: NativeSwiftMethod<Signature>, receiver: AnyObject) {
        self.method = method
        binding = SwiftObjectMethodBinding(receiver: receiver, owner: method)
    }

    /// Calls the implementation with the retained receiver.
    ///
    /// - Parameter values: Explicit arguments in declaration order.
    /// - Returns: The converted result.
    /// - Throws: A conversion or invocation error.
    @unsafe public func unsafeInvoke<Result, Failure: Error, each Argument>(_ values: repeat each Argument) throws -> Result where Signature == (repeat each Argument) throws(Failure) -> Result {
        try unsafe method.unsafeInvoke(on: binding.receiver!, repeat each values)
    }

    @unsafe public func unsafeInvoke<Result, Failure: Error, each Argument>(_ values: repeat each Argument) throws -> Result where Signature == @Sendable (repeat each Argument) throws(Failure) -> Result {
        try unsafe method.unsafeInvoke(on: binding.receiver!, repeat each values)
    }
}

extension NativeSwiftMethod {
    // Swift 6.4.4 mismanages async task allocations when a same-type requirement
    // decomposes Signature into a parameter pack. Transparent entry thunks keep
    // that requirement out of the implementation frame, including in Debug builds.

    /// Awaits the prepared instance member with an explicit receiver.
    ///
    /// The supplied receiver and native signature must match. The caller satisfies the target's actor/thread contract. NativeSwiftValue retains access across suspension and transfers its owned value to consuming members. Typed receivers transfer a copy. Cancellation remains cooperative.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: receiver, repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: receiver, repeat each values)
    }

    /// Awaits a member and writes its modified receiver back, including on native failure.
    ///
    /// Native effects precede writeback. If writeback also fails, a NativeSwiftWritebackError preserves the invocation and conversion errors.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: &receiver, repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: &receiver, repeat each values)
    }

    /// Awaits the prepared instance member with an explicit receiver.
    ///
    /// The supplied receiver and native signature must match. The caller satisfies the target's actor/thread contract. NativeSwiftValue retains access across suspension and transfers its owned value to consuming members. Typed receivers transfer a copy. Cancellation remains cooperative.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: receiver, repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: receiver, repeat each values)
    }

    /// Awaits a member and writes its modified receiver back, including on native failure.
    ///
    /// Native effects precede writeback. If writeback also fails, a NativeSwiftWritebackError preserves the invocation and conversion errors.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: &receiver, repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Result, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(on: &receiver, repeat each values)
    }

    @unsafe private nonisolated(nonsending) func invokeAsync<Result, each Argument>(
        _ storage: NativeValueStorage, didInvoke: (() -> Void)? = nil, _ values: repeat each Argument
    ) async throws -> Result {
        guard case .asynchronous(let call, _) = call else { preconditionFailure("An async signature has an async call plan.") }
        try call.values.requireIndependentResult()
        return try unsafe await invokeAsync(storage, didInvoke: didInvoke, repeat each values) {
            try call.values.decode($0, retaining: $1, retainingCode: $2)
        }
    }

    @unsafe private nonisolated(nonsending) func invokeAsync<Output: ~Copyable, each Argument>(
        _ storage: NativeValueStorage, didInvoke: (() -> Void)? = nil, _ values: repeat each Argument,
        processingResult: (NativeValueStorage, Any?, Any?) async throws -> Output
    ) async throws -> Output {
        guard case .asynchronous(let call, let implementation) = call else { preconditionFailure("An async signature has an async call plan.") }
        defer { withExtendedLifetime(storage) {} }
        let context = try unsafe receiver.context(for: storage)
        let consumedObject = receiver.isConsuming && receiver.mode == .object && !storage.transfersOwnership
            ? Unmanaged<AnyObject>.fromOpaque(context!).retain() : nil
        var invoked = false
        defer { if !invoked { consumedObject?.release() } }
        return try unsafe await call.invoke(implementation: implementation, context: context,
            trailingValue: receiver.mode == .value ? storage : nil, receiverStorage: storage, retaining: (implementation, type, storage.ownerForResult),
            retainingCode: type.image, didInvoke: {
                invoked = true
                if receiver.isConsuming && (receiver.mode != .object || storage.transfersOwnership) { storage.relinquishValue() }
                didInvoke?()
            }, repeat each values, processingResult: processingResult)
    }
}

extension NativeBoundSwiftMethod {
    /// Awaits the captured implementation on the caller's task, retaining the receiver across suspension.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Result, Failure: Error, each Argument>(
        _ values: repeat each Argument
    ) async throws -> Result where Signature == (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Result, Failure: Error, each Argument>(
        _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(repeat each values)
    }

    /// Awaits a bound implementation using the concurrent calling convention.
    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Result, Failure: Error, each Argument>(
        _ values: repeat each Argument
    ) async throws -> Result where Signature == @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(repeat each values)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Result, Failure: Error, each Argument>(
        _ values: repeat each Argument
    ) async throws -> Result where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> Result {
        try unsafe await invokeAsync(repeat each values)
    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeAsync<Result, each Argument>(
        _ values: repeat each Argument
    ) async throws -> Result {
        try unsafe await method.invokeAsync(on: binding.receiver!, repeat each values)
    }

}

extension NativeSwiftMethod {
    @unsafe private func invoke<Receiver, Result, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) throws -> Result {
        guard !self.receiver.isMutating || self.receiver.mode == .object || receiver is NativeSwiftValue || receiver is NativeSwiftBorrowedValue else {
            throw ABIResolutionError.unsupportedDeclaration("A mutating Swift value member requires an inout receiver.")
        }
        let storage = try self.receiver.encode(receiver)
        return try unsafe invoke(storage, repeat each values)
    }

    @unsafe private func invoke<Receiver, Result, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) throws -> Result {
        let storage = try self.receiver.encode(receiver)
        var invoked = false
        let outcome = Swift.Result<Result, any Error> {
            try unsafe invoke(storage, didInvoke: { invoked = true }, repeat each values)
        }
        return try self.receiver.finishInvocation(outcome, storage: storage, invoked: invoked, receiver: &receiver,
            retaining: (storage.writebackOwner(retaining: entry.codeImages + [type.image]), entry.implementation))
    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeAsync<Receiver, Result, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument
    ) async throws -> Result {
        guard !self.receiver.isMutating || self.receiver.mode == .object || receiver is NativeSwiftValue || receiver is NativeSwiftBorrowedValue else {
            throw ABIResolutionError.unsupportedDeclaration("A mutating Swift value member requires an inout receiver.")
        }
        let storage = try self.receiver.encode(receiver, asynchronous: true)
        return try unsafe await invokeAsync(storage, repeat each values)
    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeAsync<Receiver, Result, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument
    ) async throws -> Result {
        let storage = try self.receiver.encode(receiver, asynchronous: true)
        var invoked = false
        let outcome: Swift.Result<Result, any Error>
        do { outcome = .success(try unsafe await invokeAsync(storage, didInvoke: { invoked = true }, repeat each values)) }
        catch { outcome = .failure(error) }
        return try self.receiver.finishInvocation(outcome, storage: storage, invoked: invoked, receiver: &receiver,
            retaining: storage.writebackOwner(retaining: entry.codeImages + [type.image]))
    }

}

extension NativeSwiftMethod {

    @unsafe public func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe invokeScoped(on: receiver, repeat each values, withResult: body)
    }


    @unsafe public func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == @Sendable (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe invokeScoped(on: receiver, repeat each values, withResult: body)
    }


    @unsafe public func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe invokeScoped(on: &receiver, repeat each values, withResult: body)
    }


    @unsafe public func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == @Sendable (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe invokeScoped(on: &receiver, repeat each values, withResult: body)
    }

    @unsafe private func invokeScoped<Receiver, Output: ~Copyable, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output {
        guard case .synchronous(let call) = call else { preconditionFailure("The signature has a matching call plan.") }
        let plan = try call.values.scopedResult()

        guard !self.receiver.isMutating || self.receiver.mode == .object || receiver is NativeSwiftValue || receiver is NativeSwiftBorrowedValue else {
            throw ABIResolutionError.unsupportedDeclaration("A mutating Swift value member requires an inout receiver.")
        }

        let storage = try self.receiver.encode(receiver)

        return try unsafe invoke(storage, repeat each values) { output, _, _ in
            try plan.withBorrowedResult(output, body)
        }

    }

    @unsafe private func invokeScoped<Receiver, Output: ~Copyable, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output {
        guard case .synchronous(let call) = call else { preconditionFailure("The signature has a matching call plan.") }
        let plan = try call.values.scopedResult()

        let storage = try self.receiver.encode(receiver)

        var invoked = false
        let outcome: Swift.Result<Output, any Error>
        do {
            outcome = .success(try unsafe invoke(storage, didInvoke: { invoked = true }, repeat each values) { output, _, _ in
                try plan.withBorrowedResult(output, body)
            })
        } catch { outcome = .failure(error) }
        return try self.receiver.finishInvocation(outcome, storage: storage, invoked: invoked, receiver: &receiver,
            retaining: (storage.writebackOwner(retaining: entry.codeImages + [type.image]), entry.implementation))

    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: &receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: &receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: &receiver, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Receiver, Output: ~Copyable, Failure: Error, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(on: &receiver, repeat each values, withResult: body)
    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeScopedAsync<Receiver, Output: ~Copyable, each Argument>(
        on receiver: Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output {
        guard case .asynchronous(let call, _) = call else { preconditionFailure("The signature has a matching call plan.") }
        let plan = try call.values.scopedResult()

        guard !self.receiver.isMutating || self.receiver.mode == .object || receiver is NativeSwiftValue || receiver is NativeSwiftBorrowedValue else {
            throw ABIResolutionError.unsupportedDeclaration("A mutating Swift value member requires an inout receiver.")
        }

        let storage = try self.receiver.encode(receiver, asynchronous: true)

        return try unsafe await invokeAsync(storage, repeat each values) { output, _, _ in
            try await plan.withBorrowedResult(output, body)
        }

    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeScopedAsync<Receiver, Output: ~Copyable, each Argument>(
        on receiver: inout Receiver, _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output {
        guard case .asynchronous(let call, _) = call else { preconditionFailure("The signature has a matching call plan.") }
        let plan = try call.values.scopedResult()

        let storage = try self.receiver.encode(receiver, asynchronous: true)

        var invoked = false
        let outcome: Swift.Result<Output, any Error>
        do {
            outcome = .success(try unsafe await invokeAsync(storage, didInvoke: { invoked = true }, repeat each values) { output, _, _ in
                try await plan.withBorrowedResult(output, body)
            })
        } catch { outcome = .failure(error) }
        return try self.receiver.finishInvocation(outcome, storage: storage, invoked: invoked, receiver: &receiver,
            retaining: (storage.writebackOwner(retaining: entry.codeImages + [type.image]), entry.implementation))

    }

}

extension NativeBoundSwiftMethod {

    @unsafe public func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe method.unsafeInvoke(on: binding.receiver!, repeat each values, withResult: body)
    }


    @unsafe public func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) throws -> Output
    ) throws -> Output where Signature == @Sendable (repeat each Argument) throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe method.unsafeInvoke(on: binding.receiver!, repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(repeat each values, withResult: body)
    }

    @_transparent
    @unsafe public nonisolated(nonsending) func unsafeInvoke<Output: ~Copyable, Failure: Error, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output where Signature == @Sendable @concurrent (repeat each Argument) async throws(Failure) -> NativeSwiftBorrowedValue {
        try unsafe await invokeScopedAsync(repeat each values, withResult: body)
    }

    @unsafe @usableFromInline nonisolated(nonsending) func invokeScopedAsync<Output: ~Copyable, each Argument>(
        _ values: repeat each Argument, withResult body: (NativeSwiftBorrowedValue) async throws -> Output
    ) async throws -> Output {
        try unsafe await method.invokeScopedAsync(on: binding.receiver!, repeat each values, withResult: body)
    }
}
