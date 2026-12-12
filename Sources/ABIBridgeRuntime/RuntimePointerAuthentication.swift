import ABIBridgeCore
import ABIBridgeCore.Backend

/// An explicit pointer-authentication schema supplied by a native adapter.
///
/// Authentication is applied on targets built with the authenticated-call ABI. On other targets the stored pointer is used unchanged. These operations do not discover a schema or turn authentication failure into a Swift error.
public enum NativePointerAuthentication: Sendable, Hashable {
    /// An unsigned pointer. Use this only when the storage actually is unsigned.
    case unsigned
    /// A signed pointer with its key, extra discriminator, and address diversity.
    case signed(key: Key, discriminator: UInt = 0, addressDiversity: Bool = false)

    /// Keys used by the pointer-authentication intrinsics.
    public enum Key: Int32, Sendable, Hashable {
        /// Instruction-address key A.
        case instructionA = 0
        /// Instruction-address key B.
        case instructionB = 1
        /// Data-address key A.
        case dataA = 2
        /// Data-address key B.
        case dataB = 3
    }

    /// Whether this build uses the pointer-authenticated call ABI.
    public static var isEnabled: Bool { ABIUsesPointerAuthentication() }

    /// Describes a Clang C++ object-vtable pointer with address/type diversity.
    ///
    /// Compiler versions, flags, and class attributes can change the schema. Use an explicit signed schema for legacy or customized representations.
    /// - Parameter discriminator: The target compiler's discriminator for the
    ///   primary base class's vtable identifier.
    /// - Returns: Data key A with storage-address diversity.
    public static func cxxVTablePointer(discriminator: UInt) -> Self {
        .signed(key: .dataA, discriminator: discriminator, addressDiversity: true)
    }

    /// Describes a Clang absolute virtual-function slot.
    ///
    /// - Parameter discriminator: The target compiler's discriminator for the
    ///   declaration that originally introduced the slot.
    /// - Returns: Instruction key A with storage-address diversity.
    public static func cxxVirtualFunction(discriminator: UInt) -> Self {
        .signed(key: .instructionA, discriminator: discriminator, addressDiversity: true)
    }

    /// The discriminator with which a Swift function value whose type has
    /// `description` is signed: Swift's hash of `description` where function
    /// pointers are authenticated, and zero elsewhere.
    package static func swiftClosureDiscriminator(_ description: String) -> UInt16 {
        isEnabled ? ABIBridgeRuntime.swiftClosureDiscriminator(description: description) : 0
    }

    package var keyCode: Int32 {
        switch self {
        case .unsigned: Int32(ABIAuthenticationUnsigned)
        case .signed(let key, _, _): key.rawValue
        }
    }
    package var discriminator: UInt {
        switch self {
        case .unsigned: 0
        case .signed(_, let value, _): value
        }
    }
    package var addressDiversity: Bool {
        switch self {
        case .unsigned: false
        case .signed(_, _, let value): value
        }
    }
}
