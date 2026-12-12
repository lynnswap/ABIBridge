import ABIBridgeRuntime
import ABIBridgeObjCXX
import ABIBridgeObjCXX.Backend
import ABIBridgeCore
import Foundation
import ObjCTypeDecodeKit

struct ObjCValueCodec<Value>: Sendable {
    enum Kind: Sendable { case void, boolean, bytes, object, classObject, pointer, block }
    let kind: Kind
    let size: Int
    let alignment: Int
    private let pointerType: (any NativePointerValue.Type)?
    private let signedBoolean: Bool
    private let aggregateType: RuntimeValueType?

    init(anonymousParameter type: Value.Type) throws {
        let base = (Value.self as? any NativeOptionalValue.Type)?.wrappedType ?? Value.self
        let encoding: String
        let size: Int
        if Self.isBlockType(base) {
            encoding = "@?"; size = MemoryLayout<UnsafeRawPointer>.size
        } else if base == AnyClass.self {
            encoding = "#"; size = MemoryLayout<UnsafeRawPointer>.size
        } else if base is AnyClass || base == AnyObject.self || base == String.self {
            encoding = "@"; size = MemoryLayout<UnsafeRawPointer>.size
        } else if base == Selector.self {
            encoding = ":"; size = MemoryLayout<UnsafeRawPointer>.size
        } else if base is any NativePointerValue.Type {
            encoding = "^v"; size = MemoryLayout<UnsafeRawPointer>.size
        } else {
            size = MemoryLayout<Value>.size
            switch Value.self {
            case is Bool.Type: encoding = "B"
            case is Int8.Type: encoding = "c"
            case is UInt8.Type: encoding = "C"
            case is Int16.Type: encoding = "s"
            case is UInt16.Type: encoding = "S"
            case is Int32.Type: encoding = "i"
            case is UInt32.Type: encoding = "I"
            case is Int64.Type: encoding = "q"
            case is UInt64.Type: encoding = "Q"
            case is Int.Type: encoding = size == 8 ? "q" : "i"
            case is UInt.Type: encoding = size == 8 ? "Q" : "I"
            case is Float.Type: encoding = "f"
            case is Double.Type: encoding = "d"
            case is CGFloat.Type: encoding = size == 8 ? "d" : "f"
            case is CGPoint.Type: encoding = String(cString: ABIObjCEncodingPoint())
            case is CGSize.Type: encoding = String(cString: ABIObjCEncodingSize())
            case is CGRect.Type: encoding = String(cString: ABIObjCEncodingRect())
            case is NSRange.Type: encoding = String(cString: ABIObjCEncodingRange())
            default:
                throw ABIResolutionError.unsupportedDeclaration(
                    "Anonymous Objective-C arguments require a concrete C scalar, pointer, object, block, or standard imported structure."
                )
            }
        }
        try self.init(encoding: encoding, size: size)
    }

    init(encoding: String, size: Int) throws {
        guard let decoded = ObjCTypeDecoder.decode(encoding) else {
            throw ABIResolutionError.metadataUnavailable(
                "Invalid Objective-C type encoding: \(encoding)"
            )
        }
        var type = decoded
        while case .modified(_, let base) = type { type = base }
        signedBoolean = type == .char
        self.size = size
        alignment = max(MemoryLayout<Value>.alignment, MemoryLayout<UnsafeRawPointer>.alignment)
        let baseType = (Value.self as? any NativeOptionalValue.Type)?.wrappedType ?? Value.self
        pointerType = baseType as? any NativePointerValue.Type
        if case .struct = type {
            aggregateType = try RuntimeValueType(adopting: objcValueType(type))
        } else {
            aggregateType = nil
        }

        if type == .void && Value.self == Void.self {
            kind = .void
        } else if (type == .bool || type == .char) && Value.self == Bool.self && size == 1 {
            kind = .boolean
        } else if case .block = type {
            guard Self.isBlockType(baseType), size == MemoryLayout<UnsafeRawPointer>.size,
                MemoryLayout<Value>.size == size
            else { throw Self.mismatch(encoding) }
            kind = .block
        } else if case .object = type {
            if Self.isBlockType(baseType) {
                guard size == MemoryLayout<UnsafeRawPointer>.size, MemoryLayout<Value>.size == size
                else {
                    throw Self.mismatch(encoding)
                }
                kind = .block
            } else {
                kind = .object
            }
        } else if type == .class {
            kind = .classObject
        } else if Self.matchesInteger(type), size == MemoryLayout<Value>.size {
            kind = .bytes
        } else if (type == .float && (Value.self == Float.self || Value.self == CGFloat.self))
            || (type == .double && (Value.self == Double.self || Value.self == CGFloat.self))
        {
            guard size == MemoryLayout<Value>.size else { throw Self.mismatch(encoding) }
            kind = .bytes
        } else if let aggregateType, aggregateType.size == size,
            (MemoryLayout<Value>.size...MemoryLayout<Value>.stride).contains(size)
        {
            kind = .bytes
        } else if pointerType != nil, Self.isPointer(type),
            size == MemoryLayout<UnsafeRawPointer>.size
        {
            kind = .pointer
        } else {
            throw Self.mismatch(encoding)
        }
    }

    func cType() throws -> RuntimeValueType {
        if let aggregateType { return aggregateType }
        return switch kind {
        case .object, .classObject, .pointer, .block:
            try RuntimeValueType(scalar: ABIValuePointer)
        case .boolean:
            try RuntimeValueType(scalar: signedBoolean ? ABIValueInt8 : ABIValueUInt8)
        case .void, .bytes:
            try CValueCodec<Value>().type
        }
    }

    func encode(_ value: Value) throws -> NativeValueStorage {
        let storage = NativeValueStorage(size: size, alignment: alignment)
        storage.retainOwner(try encode(value, into: storage.address))
        return storage
    }

    func encode(_ value: Value, into address: UnsafeMutableRawPointer) throws -> AnyObject? {
        func store<Representation>(_ representation: Representation) {
            withUnsafeBytes(of: representation) { bytes in
                if let base = bytes.baseAddress, !bytes.isEmpty {
                    address.copyMemory(from: base, byteCount: bytes.count)
                }
            }
        }
        switch kind {
        case .void: throw Self.mismatch("void parameter")
        case .boolean:
            store((value as! Bool) ? UInt8(1) : UInt8(0))
        case .bytes:
            store(value)
        case .block:
            // Block and optional-block values both use one nullable object word.
            let object = unsafeBitCast(value, to: AnyObject?.self)
            let copy = try object.map(Self.copyBlock)
            store(copy.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) })
            return copy
        case .object, .classObject:
            let unwrapped: Any?
            if let optional = value as? any NativeOptionalValue {
                unwrapped = optional.wrappedValue
            } else {
                unwrapped = value
            }
            // Class metadata and object instances both occupy one pointer, but
            // sending an instance where Objective-C expects Class is invalid.
            // Validate before bridging, which erases this distinction.
            if kind == .classObject, let unwrapped, !(unwrapped is AnyClass) {
                throw ABIInvocationError.incompatibleValue(
                    expected: String(reflecting: AnyClass.self),
                    actual: String(reflecting: type(of: unwrapped))
                )
            }
            let object = unwrapped.map { $0 as AnyObject }
            store(object.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) })
            return object
        case .pointer:
            let unwrapped: Any?
            if let optional = value as? any NativeOptionalValue {
                unwrapped = optional.wrappedValue
            } else {
                unwrapped = value
            }
            let pointer = (unwrapped as? any NativePointerValue)?.rawPointer
            store(pointer)
        }
        return nil
    }

    func decode(_ storage: NativeValueStorage) throws -> Value {
        try decode(storage.address)
    }

    func decode(_ address: UnsafeRawPointer) throws -> Value {
        try decode(address, takingObjectReference: true)
    }

    // Callback arguments remain borrowed for the invocation. Decode directly
    // without allocating a temporary value buffer for every argument.
    func decodeBorrowed(_ address: UnsafeRawPointer) throws -> Value {
        try decode(address, takingObjectReference: false)
    }

    private func decode(_ address: UnsafeRawPointer, takingObjectReference: Bool) throws -> Value {
        switch kind {
        case .void: return () as! Value
        case .boolean: return (address.load(as: UInt8.self) != 0) as! Value
        case .bytes: return address.load(as: Value.self)
        case .block:
            guard let pointer = address.load(as: UnsafeRawPointer?.self) else {
                return try nilResult()
            }
            let reference = Unmanaged<AnyObject>.fromOpaque(pointer)
            let object =
                takingObjectReference
                ? reference.takeRetainedValue() : reference.takeUnretainedValue()
            let copy: AnyObject? = try Self.copyBlock(object)
            return unsafeBitCast(copy, to: Value.self)
        case .object, .classObject:
            guard let pointer = address.load(as: UnsafeRawPointer?.self) else {
                return try nilResult()
            }
            let reference = Unmanaged<AnyObject>.fromOpaque(pointer)
            let object =
                takingObjectReference
                ? reference.takeRetainedValue() : reference.takeUnretainedValue()
            if kind == .classObject {
                guard let type = object as? AnyClass else {
                    throw ABIInvocationError.incompatibleValue(
                        expected: String(reflecting: AnyClass.self),
                        actual: String(reflecting: Swift.type(of: object))
                    )
                }
                // Converting the metatype as Any preserves its identity; casting
                // the bridged class object could accept an NSObject instance type.
                return try convert(type)
            }
            return try convert(object)
        case .pointer:
            guard let pointer = address.load(as: UnsafeRawPointer?.self) else {
                return try nilResult()
            }
            return try convert(pointerType!.fromRawPointer(pointer))
        }
    }

    func encodeResult(_ value: Value) throws -> NativeValueStorage {
        if kind == .void { return NativeValueStorage(size: 0, alignment: alignment) }
        return try encode(value)
    }

    private func convert(_ value: Any) throws -> Value {
        if let optional = Value.self as? any NativeOptionalValue.Type {
            return try optional.wrapping(value) as! Value
        }
        guard let result = value as? Value else {
            throw ABIInvocationError.incompatibleValue(
                expected: String(reflecting: Value.self),
                actual: String(reflecting: type(of: value))
            )
        }
        return result
    }

    private func nilResult() throws -> Value {
        guard let optional = Value.self as? any NativeOptionalValue.Type else {
            throw ABIInvocationError.unexpectedNilResult(expected: String(reflecting: Value.self))
        }
        return optional.nilValue as! Value
    }

    private static func mismatch(_ encoding: String) -> ABIResolutionError {
        .signatureMismatch(.init(expected: String(reflecting: Value.self), found: [encoding]))
    }

    private static func copyBlock(_ object: AnyObject) throws -> AnyObject {
        guard let copy = ABICopyObjCBlock(Unmanaged.passUnretained(object).toOpaque()) else {
            throw ABIInvocationError.incompatibleValue(
                expected: String(reflecting: Value.self),
                actual: String(reflecting: Swift.type(of: object))
            )
        }
        return Unmanaged<AnyObject>.fromOpaque(copy).takeRetainedValue()
    }

    private static func isBlockType(_ type: Any.Type) -> Bool {
        // Swift ABI FunctionTypeMetadata: kind word, then FunctionTypeFlags.
        // Block convention is 1 in bits 16...23; ordinary Swift/C functions differ.
        // https://github.com/swiftlang/swift/blob/main/include/swift/ABI/MetadataValues.h
        let metadata = unsafeBitCast(type, to: UnsafePointer<UInt>.self)
        return metadata[0] == 0x302 && metadata[1] & 0x00FF0000 == 0x00010000
    }

    private static func isPointer(_ type: ObjCType) -> Bool {
        switch type {
        case .pointer, .charPtr, .functionPointer, .selector: true
        default: false
        }
    }

    private static func matchesInteger(_ type: ObjCType) -> Bool {
        let signed =
            Value.self == Int.self || Value.self == Int8.self || Value.self == Int16.self
            || Value.self == Int32.self || Value.self == Int64.self
        let unsigned =
            Value.self == UInt.self || Value.self == UInt8.self || Value.self == UInt16.self
            || Value.self == UInt32.self || Value.self == UInt64.self
        switch type {
        case .char, .short, .int, .long, .longLong: return signed
        case .uchar, .ushort, .uint, .ulong, .ulongLong: return unsigned
        default: return false
        }
    }

}
