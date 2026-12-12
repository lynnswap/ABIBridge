import ABIBridgeRuntime

// The public Swift API and C entry points share the runtime's single index owner.
final class SymbolResolver: Sendable {
    static let shared = SymbolResolver(RuntimeSymbolResolver.shared, resolutionCache: .shared)
    let runtime: RuntimeSymbolResolver
    weak let resolutionCache: SwiftResolutionCache?
    init(
        _ runtime: RuntimeSymbolResolver = RuntimeSymbolResolver(),
        resolutionCache: SwiftResolutionCache? = nil
    ) {
        self.runtime = runtime
        self.resolutionCache = resolutionCache
    }

    func swiftTypeIdentity(
        of metadata: Any.Type,
        in image: NativeImage
    ) throws -> RuntimeSwiftTypeIdentity {
        try RuntimeSwiftTypeIdentity(
            metadata: metadata,
            in: image,
            resolver: runtime
        )
    }

    func swiftWitnesses(
        ofConformanceAt descriptor: UnsafeRawPointer,
        in image: NativeImage
    ) -> [RuntimeSwiftCandidate] {
        runtime.swiftWitnesses(
            ofConformanceAt: UInt64(UInt(bitPattern: descriptor)),
            in: image
        )
    }
    func swiftConformanceDescriptor(
        named name: String,
        in image: NativeImage
    ) -> UnsafeRawPointer? {
        runtime.swiftConformanceDescriptor(named: name, in: image).flatMap {
            UnsafeRawPointer(bitPattern: UInt($0))
        }
    }
    func swiftMethodDescriptorRequirements(
        at address: UnsafeRawPointer,
        in image: NativeImage
    ) -> Set<String> {
        runtime.swiftMethodDescriptorRequirements(
            at: UInt64(UInt(bitPattern: address)),
            in: image
        )
    }

    func withCachedLookups<Value>(_ operation: () throws -> Value) rethrows -> Value {
        try runtime.withCachedLookups {
            try RuntimeSymbolResolver.shared.withCachedLookups(operation)
        }
    }

    func withCachedLookups<Value>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> Value
    ) async rethrows -> Value {
        try await runtime.withCachedLookups(isolation: isolation) {
            try await RuntimeSymbolResolver.shared.withCachedLookups(
                isolation: isolation,
                operation
            )
        }
    }
}
