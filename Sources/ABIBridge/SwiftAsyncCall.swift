import ABIBridgeRuntime
import ABIBridgeCore
import ABIBridgeCore.Backend
import Synchronization

struct SwiftAsyncImplementation: Sendable {
    /// The images that keep the entry's descriptor and code loaded.
    let images: [NativeImage]
    let entry: RuntimeSwiftAsyncEntry
    /// Owns code selected outside the declaring image.
    private let code: RuntimeImplementation?

    init(entry declaration: SwiftEntry, resolver: SymbolResolver) throws {
        if let entry = declaration.asyncEntry {
            images = [declaration.provenance] + [declaration.implementation?.image].compactMap { $0 }
            self.entry = entry
            code = declaration.implementation
            return
        }
        // Swift mangles a declaration's async function pointer as the
        // declaration followed by `Tu`.
        let linkageName = declaration.linkageName
        let descriptor = try resolver.runtime.resolve(
            NativeDeclaration(
                machOName: (linkageName.hasPrefix("_") ? "" : "_") + linkageName + "Tu",
                language: .swift,
                kind: .data
            ),
            in: declaration.provenance,
            loading: .loadedOnly
        )
        images = [declaration.provenance, descriptor.image]
        entry = try RuntimeSwiftAsyncEntry(
            descriptor: UnsafeRawPointer(bitPattern: UInt(descriptor.address))!
        )
        code = nil
    }
}

final class SwiftAsyncCall: Sendable {
    let interface: RuntimeSwiftAsyncCallInterface
    let values: SwiftCallValues
    let errorPlan: SwiftErrorPlan?
    private let hasTrailingValue: Bool
    let generic: SwiftGenericCallPlan?
    let closure: SwiftGenericClosurePlan?
    let parameters: SwiftGenericParameters

    init(
        signature: Any.Type,
        trailingType: RuntimeValueType? = nil,
        consumesArguments: Bool = false,
        errorPlan: SwiftErrorPlan? = nil,
        inheritsCallerIsolation: Bool,
        opaqueResult: SwiftOpaqueResultPlan? = nil,
        generic: SwiftGenericCallPlan? = nil,
        closure: SwiftGenericClosurePlan? = nil
    ) throws {
        try generic?.validateMetadataArguments()
        let signature = try SwiftFunctionSignature(signature)
        var parameters =
            try generic?.parameters ?? closure?.parameters
            ?? SwiftGenericParameters(
                actual: signature.parameters,
                arguments: SwiftGenericParameters.concreteArguments(
                    signature: signature,
                    defaultConsuming: consumesArguments
                )
            )
        var values = try SwiftCallValues(
            signature: signature,
            consumesArguments: consumesArguments,
            opaqueResult: opaqueResult,
            arguments: parameters.arguments,
            result: generic?.result ?? closure?.result
        )
        if closure == nil {
            parameters = try parameters.passingByAddress(
                values.borrowedArgumentTypes(parameters: parameters, declaration: generic),
                binding: generic?.binding
            )
            if parameters.hasAddressedClosureFields {
                values = try SwiftCallValues(signature: signature, consumesArguments: consumesArguments,
                    opaqueResult: opaqueResult, arguments: parameters.arguments,
                    result: generic?.result ?? closure?.result)
            }
        }
        self.values = values
        self.parameters = parameters
        #if DEBUG
        generic?.checkClosedSchemas(signature, values: values)
        #endif
        let logical = values.arguments.map(\.type)
        var types = parameters.types(from: logical)
        if let trailingType { types.append(trailingType) }
        if let generic {
            types += Array(
                repeating: try RuntimeValueType(scalar: ABIValuePointer),
                count: generic.metadata.count
            )
        }
        self.generic = generic
        self.closure = closure
        if let closure {
            guard case .asynchronous(let original) = closure.transport else {
                preconditionFailure("An async closure has an async transport.")
            }
            interface = original
        } else {
            interface = try RuntimeSwiftAsyncCallInterface.cached(
                result: values.result.type,
                parameters: types,
                errorPlan: errorPlan?.convention,
                inheritsCallerIsolation: inheritsCallerIsolation,
                witnessMethod: generic?.isWitnessMethod == true
            )
        }
        self.errorPlan = errorPlan
        hasTrailingValue = trailingType != nil

    }

    @unsafe nonisolated(nonsending) func unsafeInvoke<Result, each Argument>(
        implementation: SwiftAsyncImplementation,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument
    ) async throws -> Result {
        try self.values.requireIndependentResult()
        return try unsafe await invoke(
            implementation: implementation,
            context: context,
            trailingValue: trailingValue,
            receiverStorage: receiverStorage,
            retaining: owner,
            retainingCode: codeOwner,
            didInvoke: didInvoke,
            repeat each values
        ) { output, owner, codeOwner in
            try self.values.decode(output, retaining: owner, retainingCode: codeOwner)
        }
    }

    @unsafe nonisolated(nonsending) func unsafeInvoke<Result: ~Copyable, each Argument>(
        implementation: SwiftAsyncImplementation,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Result
    ) async throws -> Result {
        let result = try self.values.scopedResult()
        return try unsafe await invoke(
            implementation: implementation,
            context: context,
            trailingValue: trailingValue,
            receiverStorage: receiverStorage,
            retaining: owner,
            retainingCode: codeOwner,
            didInvoke: didInvoke,
            repeat each values
        ) { output, _, _ in
            try await result.withBorrowedResult(output, body)
        }
    }

    @unsafe nonisolated(nonsending) func unsafeInvoke<Result, each Argument>(
        entry: RuntimeSwiftAsyncEntry,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        images: [NativeImage] = [],
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument
    ) async throws -> Result {
        try self.values.requireIndependentResult()
        return try unsafe await invoke(
            entry: entry,
            context: context,
            trailingValue: trailingValue,
            receiverStorage: receiverStorage,
            retaining: owner,
            retainingCode: codeOwner,
            images: images,
            didInvoke: didInvoke,
            repeat each values
        ) { output, owner, codeOwner in
            try self.values.decode(output, retaining: owner, retainingCode: codeOwner)
        }
    }

    @unsafe nonisolated(nonsending) func unsafeInvoke<Result: ~Copyable, each Argument>(
        entry: RuntimeSwiftAsyncEntry,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        images: [NativeImage] = [],
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument,
        withResult body: (NativeSwiftBorrowedValue) async throws -> Result
    ) async throws -> Result {
        let result = try self.values.scopedResult()
        return try unsafe await invoke(
            entry: entry,
            context: context,
            trailingValue: trailingValue,
            receiverStorage: receiverStorage,
            retaining: owner,
            retainingCode: codeOwner,
            images: images,
            didInvoke: didInvoke,
            repeat each values
        ) { output, _, _ in
            try await result.withBorrowedResult(output, body)
        }
    }

    @unsafe nonisolated(nonsending) func invoke<Result: ~Copyable, each Argument>(
        implementation: SwiftAsyncImplementation,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument,
        processingResult: (NativeValueStorage, Any?, Any?) async throws -> Result
    ) async throws -> Result {
        try unsafe await invoke(
            entry: implementation.entry,
            context: context,
            trailingValue: trailingValue,
            receiverStorage: receiverStorage,
            retaining: (implementation, owner),
            retainingCode: (implementation, codeOwner),
            images: implementation.images,
            didInvoke: didInvoke,
            repeat each values,
            processingResult: processingResult
        )
    }

    @unsafe nonisolated(nonsending) func invoke<Result: ~Copyable, each Argument>(
        entry: RuntimeSwiftAsyncEntry,
        context: UnsafeRawPointer? = nil,
        trailingValue: NativeValueStorage? = nil,
        receiverStorage: NativeValueStorage? = nil,
        retaining owner: Any? = nil,
        retainingCode codeOwner: Any? = nil,
        images: [NativeImage] = [],
        didInvoke: (() -> Void)? = nil,
        _ values: repeat each Argument,
        processingResult: (NativeValueStorage, Any?, Any?) async throws -> Result
    ) async throws -> Result {
        precondition(hasTrailingValue == (trailingValue != nil))
        let transfer = try self.values.encode(
            repeat each values,
            retainingCode: (codeOwner, generic, closure)
        )
        let encoded = parameters.encode(transfer.addresses, retaining: transfer.storage)
        var addresses = encoded.addresses
        if let trailingValue { addresses.append(trailingValue.address) }
        if let generic { addresses.append(contentsOf: generic.metadata.addresses) }
        let output = self.values.result.makeStorage()
        let lifetimes =
            transfer.codeLifetimes
            + [trailingValue, receiverStorage, output].compactMap { $0?.codeLifetime }
            + [SwiftValueCodeLifetime.current].compactMap { $0 }
        let lifetime = SwiftValueCodeLifetime.connect(
            lifetimes,
            retaining: images + (generic?.binding.images ?? [])
                + (generic?.binding.typeOwners.flatMap(\.codeImages) ?? [])
        )
        let codeOwners: Any = (codeOwner, generic, closure, lifetime)
        let nativeError = errorPlan?.makeStorage()
        var failure: OpaquePointer?
        let invocation = addresses.withUnsafeBufferPointer {
            ABICreateSwiftAsyncInvocation(
                interface.handle,
                entry.function,
                entry.contextSize,
                output.address,
                $0.baseAddress,
                context,
                nativeError?.address,
                &failure
            )
        }
        guard let invocation else {
            throw consumeRuntimeCallFailure(failure, domain: "ABIBridge.SwiftAsyncInvocation")
        }
        defer {
            withExtendedLifetime(
                (
                    self, entry, transfer, encoded, output, nativeError, trailingValue,
                    receiverStorage, owner, codeOwners
                )
            ) {
                ABIReleaseSwiftAsyncInvocation(invocation)
            }
        }
        await SwiftValueCodeLifetime.withCurrent(lifetime) { await invokeSwiftAsync(invocation) }
        encoded.finishInvocation()
        transfer.relinquishConsumed()
        didInvoke?()
        let outcome: Swift.Result<Result, any Error>
        do {
            if ABISwiftAsyncInvocationDidThrow(invocation), let errorPlan, let nativeError {
                throw NativeSwiftError(try errorPlan.decode(nativeError), retainingCode: codeOwners)
            }
            outcome = .success(try await processingResult(output, owner, codeOwners))
        } catch { outcome = .failure(error) }
        return try transfer.finish(outcome)
    }
}
