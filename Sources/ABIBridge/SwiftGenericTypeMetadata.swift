import ABIBridgeRuntime

extension NativeSwiftGenericArgument {
    var runtimeValue: RuntimeGenericArgument {
        switch storage {
        case .type(let type, _): .type(type)
        case .pack(let elements): .pack(elements.map(\.runtimeValue))
        }
    }
    init(_ argument: RuntimeGenericArgument) {
        self =
            switch argument {
            case .type(let type): .type(type)
            case .pack(let elements): .pack(elements.map(Self.init))
            }
    }
}

struct SwiftGenericTypeMetadata: Sendable {
    let runtime: RuntimeGenericTypeMetadata
    let arguments: [NativeSwiftGenericArgument]
    var value: Any.Type { runtime.value }
    var images: [NativeImage] { runtime.images }

    init(descriptor: ResolvedSymbol, arguments: [NativeSwiftGenericArgument]) throws {
        try self.init(descriptor: RuntimeNominalDescriptor(descriptor), arguments: arguments)
    }
    init(descriptor: RuntimeNominalDescriptor, arguments: [NativeSwiftGenericArgument]) throws {
        self.arguments = arguments
        runtime = try withExtendedLifetime(arguments) {
            try RuntimeGenericTypeMetadata(
                descriptor: descriptor,
                arguments: arguments.map(\.runtimeValue)
            )
        }
    }
    init(metadata: Any.Type, retaining images: [NativeImage] = []) throws {
        runtime = try RuntimeGenericTypeMetadata(
            metadata: metadata,
            retaining: images
        )
        arguments = runtime.arguments.map(NativeSwiftGenericArgument.init)
    }
}
