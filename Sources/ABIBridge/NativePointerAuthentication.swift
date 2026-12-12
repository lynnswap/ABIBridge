import ABIBridgeCore
import ABIBridgeCore.Backend
import ABIBridgeRuntime

extension NativePointerAuthentication {
    /// Reads a data pointer from a bounded native value and applies this schema.
    ///
    /// The bytes must contain a pointer signed according to the supplied schema. Authentication failure can fault when the returned pointer is dereferenced.
    /// - Parameters:
    ///   - storage: Storage containing the pointer field.
    ///   - offset: The field's byte offset, defaulting to zero.
    /// - Returns: The authenticated pointer, or nil for a stored null.
    /// - Throws: An out-of-bounds error for an unavailable field extent.
    @unsafe public func readPointer(
        from storage: NativeValue,
        at offset: Int = 0
    ) throws -> UnsafeRawPointer? {
        let field = try storage.view(at: offset, as: .pointer)
        return unsafe field.withUnsafeBytes {
            ABIUnsafeReadAuthenticatedPointer(
                $0.baseAddress,
                keyCode,
                discriminator,
                addressDiversity
            )
        }
    }
}

/// A failure interpreting a bounded virtual table.
public enum NativeDispatchError: Error, Sendable, Equatable {
    /// The entry count is negative or cannot fit in an addressable byte extent.
    case invalidEntryCount(Int)
    /// The requested slot lies outside the declared table.
    case entryOutOfBounds(index: Int, count: Int)
    /// A receiver has a null virtual-table pointer.
    case missingVTable
}

/// A borrowed table of absolute function pointers with an explicit entry count.
///
/// The address points to the first function slot, excluding ABI headers such as RTTI and offset-to-top fields. Relative table formats require a native adapter. A method lookup captures its selected entry and code owner; later table changes do not alter it. A receiver-backed table retains its receiver while the table or a request retaining it remains alive. Captured targets retain their code owner and implementation image independently of the table. See <doc:CXXObjectInvocation>.
public final class NativeVTable {
    /// The number of function-pointer slots accessible from the address point.
    public let entryCount: Int
    let storage: NativeValue
    private let codeOwner: Any?

    /// Borrows a readable absolute function-pointer table.
    ///
    /// - Parameters:
    ///   - address: The address point of the first function slot.
    ///   - entryCount: The accessible number of pointer-sized entries.
    ///   - owner: An owner keeping table storage and captured code dependencies alive.
    /// - Throws: An invalid-entry-count error.
    ///
    /// The caller must establish readability and the actual table format.
    @unsafe public convenience init(
        borrowing address: UnsafeRawPointer,
        entryCount: Int,
        retaining owner: Any? = nil
    ) throws {
        try unsafe self.init(
            borrowing: address,
            entryCount: entryCount,
            retaining: owner,
            retainingCode: owner
        )
    }

    @unsafe private init(
        borrowing address: UnsafeRawPointer,
        entryCount: Int,
        retaining owner: Any?,
        retainingCode codeOwner: Any?
    ) throws {
        let (size, overflow) = entryCount.multipliedReportingOverflow(
            by: MemoryLayout<UnsafeRawPointer>.size
        )
        guard entryCount >= 0, !overflow else {
            throw NativeDispatchError.invalidEntryCount(entryCount)
        }
        self.entryCount = entryCount
        self.codeOwner = codeOwner
        storage = unsafe NativeValue(
            borrowing: UnsafeMutableRawPointer(mutating: address),
            as: try .opaque(
                named: "vtable",
                size: size,
                alignment: MemoryLayout<UnsafeRawPointer>.alignment
            ),
            retaining: owner
        )
    }

    /// Reads a receiver's vtable pointer using an explicit storage offset and schema.
    ///
    /// - Parameters:
    ///   - receiver: A bounded view containing the vtable-pointer field.
    ///   - offset: The caller-specified byte offset of that field.
    ///   - entryCount: The accessible number of absolute function-pointer entries.
    ///   - authentication: The schema for the vtable pointer, not its function entries.
    ///   - codeOwner: An optional owner for generated code retained by captured targets and shared hooks.
    /// - Throws: A bounds, null-vtable, or invalid-entry-count error.
    @unsafe public convenience init(
        readingFrom receiver: NativeValue,
        at offset: Int = 0,
        entryCount: Int,
        authentication: NativePointerAuthentication,
        retainingCode codeOwner: Any? = nil
    ) throws {
        guard let address = try unsafe authentication.readPointer(from: receiver, at: offset) else {
            throw NativeDispatchError.missingVTable
        }
        try unsafe self.init(
            borrowing: address,
            entryCount: entryCount,
            retaining: receiver,
            retainingCode: codeOwner
        )
    }

    func slot(at index: Int) throws -> (bits: UInt, address: UInt) {
        guard index >= 0, index < entryCount else {
            throw NativeDispatchError.entryOutOfBounds(index: index, count: entryCount)
        }
        return unsafe storage.withUnsafeBytes {
            let slot = $0.baseAddress!.advanced(by: index * MemoryLayout<UnsafeRawPointer>.size)
            return (slot.loadUnaligned(as: UInt.self), UInt(bitPattern: slot))
        }
    }

    static func prepareTarget(
        _ slot: (bits: UInt, address: UInt),
        authentication: NativePointerAuthentication
    ) throws -> RuntimeImplementation {
        guard
            let implementation = try RuntimeImplementation(
                bits: slot.bits,
                storage: UnsafeRawPointer(bitPattern: slot.address)!,
                authentication: authentication,
                retaining: nil
            )
        else { throw ABIResolutionError.invalidAddress }
        return implementation
    }

    func target(
        at index: Int,
        authentication: NativePointerAuthentication,
        retaining image: NativeImage? = nil
    ) throws -> VirtualCallTarget {
        let implementation = try Self.prepareTarget(slot(at: index), authentication: authentication)
        return target(capturing: implementation, retaining: image)
    }

    func target(
        capturing implementation: RuntimeImplementation,
        retaining image: NativeImage?
    ) -> VirtualCallTarget {
        VirtualCallTarget(implementation: implementation, retaining: codeOwner, image: image)
    }
}

// An explicit code owner may execute native destruction on final release.
// Keep the implementation images leased until that release finishes.
final class VirtualCallTarget {
    private let implementation: RuntimeImplementation
    private var owner: Any?
    private let image: NativeImage?

    init(implementation: RuntimeImplementation, retaining owner: Any?, image: NativeImage?) {
        self.implementation = implementation
        self.owner = owner
        self.image = image
    }

    deinit {
        withExtendedLifetime((image, implementation)) { owner = nil }
    }

    var function: ABIUnmanagedFunction? { implementation.function }
}
