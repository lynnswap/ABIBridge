import ABIBridge
import Darwin
import Foundation

private struct PaddedValue: BitwiseCopyable, ABIBridgeValue {
    var value: Double
    var tag: Int8
    static let abiType = try! NativeType.structure(named: "Padded", fields: [.double, .int8])
}

private struct LargeValue: ABIBridgeValue {
    static let abiType = try! NativeType.structure(
        named: "ABIBridgeFixture::LargeResult",
        fields: Array(repeating: .int, count: 8)
    )
    let storage: NativeValue
    init(nativeValue: NativeValue) { storage = nativeValue }
    static func nativeValue(from value: Self) -> NativeValue { value.storage }
}

private typealias ConsumerBlock = @convention(block) (Int32) -> Int32
private final class BlockReceiver: NSObject {
    @objc var handler: ConsumerBlock?
}

@main
struct SwiftConsumer {
    enum Failure: Error { case missingPath, loadFailed, missingImage }

    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw Failure.missingPath }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        var loader = dlopen(url.path, RTLD_NOW | RTLD_LOCAL)
        guard loader != nil else { throw Failure.loadFailed }
        defer { if let loader { dlclose(loader) } }

        try await MainActor.run {
            let factory = try ABIRuntime.shared.object(NSData.self as AnyObject)
                .resolveAndWait(
                    .objc(
                        .method(
                            "data",
                            as: (() -> NSData).self
                        )
                    )
                )
            let data = try unsafe factory.unsafeInvoke()
            precondition(data.length == 0)
            let receiver = BlockReceiver()
            let object = ABIRuntime.shared.object(receiver)
            do {
                _ = try object.resolveAndWait(
                    .objc(
                        .method(
                            "missingHandler",
                            as: (() -> Void).self
                        )
                    )
                )
                preconditionFailure("Missing selectors must fail lookup")
            } catch let ABIResolutionError.declarationNotFound(request) {
                precondition(
                    request.language == .objc && request.name.contains("missingHandler")
                )
            }
            do {
                _ = try object.resolveAndWait(
                    .objc(
                        .method(
                            "setHandler:",
                            as: ((Int32) -> Void).self
                        )
                    )
                )
                preconditionFailure("An integer cannot describe a block parameter")
            } catch let ABIResolutionError.signatureMismatch(details) {
                precondition(details.position == .argument(0))
                precondition(details.declaration?.name.contains("setHandler:") == true)
                precondition(details.expected == "Swift.Int32" && details.found == ["@?"])
            }
            let setter = try object.resolveAndWait(
                .objc(
                    .method(
                        "setHandler:",
                        as: ((ConsumerBlock?) -> Void).self
                    )
                )
            )
            let getter = try object.resolveAndWait(
                .objc(
                    .method(
                        "handler",
                        as: (() -> ConsumerBlock?).self
                    )
                )
            )
            let unboundSetter = try ABIRuntime.shared.resolveAndWait(
                .objc(
                    .method(
                        #selector(setter: BlockReceiver.handler),
                        as: ((ConsumerBlock?) -> Void).self
                    )
                ),
                on: BlockReceiver.self
            )
            let boundSetter: NativeBoundObjCMethod<Void, ConsumerBlock?> = try unboundSetter.bind(
                to: receiver
            )
            let captured = NSNumber(value: 31)
            let block: ConsumerBlock = { captured.int32Value + $0 }
            try unsafe unboundSetter.unsafeInvoke(on: receiver, block)
            let returned = try unsafe getter.unsafeInvoke()
            weak var observedOriginal: BlockReceiver?
            let extracted: NativeObjCMethod<ConsumerBlock?> = try autoreleasepool {
                let temporary = BlockReceiver()
                observedOriginal = temporary
                return try ABIRuntime.shared.object(temporary).resolveAndWait(
                    .objc(
                        .method(
                            #selector(getter: BlockReceiver.handler),
                            as: (() -> ConsumerBlock?).self
                        )
                    )
                ).method
            }
            precondition(observedOriginal == nil)
            let extractedResult = try unsafe extracted.unsafeInvoke(on: receiver)
            let extractedBinding = try extracted.bind(to: receiver)
            let reboundResult = try unsafe extractedBinding.unsafeInvoke()
            precondition(extractedResult?(11) == 42 && reboundResult?(11) == 42)
            try unsafe boundSetter.unsafeInvoke(nil)
            precondition(returned?(11) == 42)
            let cleared = try unsafe getter.unsafeInvoke()
            precondition(cleared == nil)
            let capturedGetter = try ABIRuntime.shared.resolveAndWait(
                .objc(
                    .imp(
                        #selector(getter: BlockReceiver.handler),
                        as: (() -> ConsumerBlock?).self
                    )
                ),
                on: BlockReceiver.self
            )
            try unsafe setter.unsafeInvoke(block)
            let capturedBlock = try unsafe capturedGetter.unsafeInvoke(on: receiver)
            let boundCapturedGetter: NativeBoundObjCImplementation<ConsumerBlock?> =
                try capturedGetter.bind(to: receiver)
            let capturedAgain = try object.resolveAndWait(
                .objc(
                    .imp(#selector(getter: BlockReceiver.handler), as: (() -> ConsumerBlock?).self)
                )
            )
            let boundCapturedBlock = try unsafe boundCapturedGetter.unsafeInvoke()
            let capturedAgainBlock = try unsafe capturedAgain.unsafeInvoke()
            precondition(boundCapturedBlock?(11) == 42 && capturedAgainBlock?(11) == 42)
            precondition(capturedBlock?(11) == 42)
            let storedBlock = try unsafe object.value(
                forObjCIvar: "handler",
                as: ConsumerBlock.self
            )
            try unsafe setter.unsafeInvoke(nil)
            precondition(storedBlock(11) == 42)
            let nilIvar = try unsafe object.value(forObjCIvar: "handler", as: ConsumerBlock?.self)
            precondition(nilIvar == nil)
            let capturedFactory = try ABIRuntime.shared.resolveAndWait(
                .objc(
                    .imp(
                        "data",
                        as: (() -> NSData).self
                    )
                ),
                on: NSData.self,
                classMethod: true
            )
            let capturedData = try unsafe capturedFactory.unsafeInvoke(on: NSData.self as AnyObject)
            precondition(capturedData.length == 0)
        }
        let runtime = ABIRuntime()
        let processID = try runtime.resolveAndWait(.c(.function("getpid", as: (() -> Int32).self)))
        let pid = try unsafe processID.unsafeInvoke()
        precondition(pid == getpid())

        let images: [ABIBridge.NativeImage] = try runtime.resolveImagesAndWait(matching: .path(url))
        guard let image = images.first else { throw Failure.missingImage }
        let add = try runtime.resolveAndWait(
            .cxx(.function("ABIBridgeFixture::add(int, int)", as: ((Int32, Int32) -> Int32).self)),
            in: .image(image)
        )
        let cAdd = try runtime.resolveAndWait(
            .c(.function("ABIBridgeFixtureCAdd", as: ((Int32, Int32) -> Int32).self)),
            in: .path(url)
        )
        let metadata = try await runtime.resolveImageMetadata(in: image)
        precondition(metadata.image == image && metadata.is64Bit)
        precondition(metadata.architecture.cpuType == CPU_TYPE_ARM64)
        unsafe cAdd.symbol.withUnsafeAddress {
            let functionAddress = UInt64(UInt(bitPattern: $0))
            precondition(metadata.functionStartAddresses?.contains(functionAddress) == true)
            precondition(metadata.sections.contains { $0.addressRange.contains(functionAddress) })
        }
        let large = try runtime.resolveAndWait(
            .cxx(.function("ABIBridgeFixture::large(long)", as: ((Int) -> LargeValue).self)),
            in: .image(image)
        )
        let dynamic = try runtime.resolveAndWait(
            .cxx(
                .function(
                    "ABIBridgeFixture::large(long)",
                    signature: .init(parameters: [.int], returns: LargeValue.abiType)
                )
            ),
            in: .image(image)
        )
        let padded = try runtime.resolveAndWait(
            .cxx(
                .function(
                    "ABIBridgeFixture::shift(ABIBridgeFixture::Padded)",
                    as: ((PaddedValue) -> PaddedValue).self
                )
            ),
            in: .image(image)
        )
        let paddedC = try runtime.resolveAndWait(
            .c(
                .function(
                    "ABIBridgeFixtureShiftPadded",
                    signature: .init(
                        parameters: [PaddedValue.abiType],
                        returns: PaddedValue.abiType
                    )
                )
            ),
            in: .image(image)
        )
        let paddedResult = try unsafe padded.unsafeInvoke(PaddedValue(value: 2, tag: 3))
        let rawResult = try unsafe paddedC.unsafeInvoke(with: [
            NativeValue(copying: PaddedValue(value: 2, tag: 3), as: PaddedValue.abiType)
        ])
        let readResult = try unsafe rawResult.read(as: PaddedValue.self)
        precondition(paddedResult.value == 3.5 && paddedResult.tag == 5)
        precondition(readResult.value == 3.5 && readResult.tag == 5)
        dlclose(loader!)
        loader = nil
        runtime.removeCachedResults()

        let literal = Data("Hello, \0".utf8)
        var foundLiteral = false
        for section in metadata.sections where section.name == "__cstring" {
            let bytes = try NativeMemoryRegion(
                address: UInt(section.addressRange.lowerBound),
                byteCount: Int(section.addressRange.upperBound - section.addressRange.lowerBound),
                retaining: metadata.image
            ).read()
            precondition(bytes.isComplete)
            foundLiteral = foundLiteral || Data(bytes.bytes).range(of: literal) != nil
        }
        precondition(foundLiteral)
        print(
            "Public image metadata passed: CPU type \(metadata.architecture.cpuType), subtype \(String(UInt32(bitPattern: metadata.architecture.cpuSubtype), radix: 16)), compiled function entry, and retained C string storage."
        )
        let sum = try unsafe add.unsafeInvoke(20, 22)
        let cSum = try unsafe cAdd.unsafeInvoke(12, 30)
        precondition(sum == 42 && cSum == 42)
        let typedResult = try unsafe large.unsafeInvoke(10)
        let typedLast = try unsafe typedResult.storage.field(at: 7).read(as: Int.self)
        let dynamicResult = try unsafe dynamic.unsafeInvoke(with: [
            NativeValue(copying: Int(20), as: .int)
        ])
        let wrapped = try dynamicResult.cast(to: LargeValue.self)
        let dynamicLast = try unsafe wrapped.storage.field(at: 7).read(as: Int.self)
        precondition(typedLast == 17 && dynamicLast == 27)
        print(
            "Swift consumer passed: typed C/C++ functions, native wrappers, runtime signatures, and image lifetime."
        )
    }
}
