import ABIBridgeRuntime
import ObjCTypeDecodeKit

func objcValueType(_ type: ObjCType) throws -> OpaquePointer {
    try ABIBridgeRuntime.objcValueType(type)
}
