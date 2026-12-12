import Foundation
import MachO
import MachOKit
import Darwin

package struct OriginalImageMetadata {
    package let image: RuntimeImage
    package let file: MachOFile
    let preferredLoadAddress: UInt64

    package init(image: RuntimeImage) throws {
        self.image = image
        let macho = MachOImage(
            ptr: UnsafePointer<mach_header>(bitPattern: UInt(image.identity.headerAddress))!
        )
        let files: [MachOFile]
        do {
            switch try MachOKit.loadFromFile(url: URL(fileURLWithPath: image.path)) {
            case .machO(let file): files = [file]
            case .fat(let file): files = try file.machOFiles()
            }
        } catch {
            throw RuntimeResolutionError.metadataUnavailable(
                "Original file for \(image.path) is unavailable: \(error)"
            )
        }
        guard let uuid = image.identity.uuid,
            let file = files.first(where: { file in
                file.header.layout.cputype == macho.header.layout.cputype
                    && file.header.layout.cpusubtype == macho.header.layout.cpusubtype
                    && file.loadCommands.info(of: LoadCommand.uuid)?.uuid == uuid
            })
        else {
            throw RuntimeResolutionError.metadataUnavailable(
                "Original file does not match the loaded image: \(image.path)"
            )
        }
        guard let preferred = file.preferredLoadAddress else {
            throw RuntimeResolutionError.metadataUnavailable(
                "No preferred load address for \(image.path)"
            )
        }
        self.file = file
        preferredLoadAddress = preferred
    }

    package struct Pointer {
        package let info: DyldChainedFixupPointerInfo
        package let address: UInt64
        package let width: Int
    }

    package func openReadHandle() throws -> FileHandle {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: image.path))
        let header = try Self.read(mach_header.self, from: handle, at: file.headerStartOffset)
        guard header.cputype == file.header.layout.cputype,
            header.cpusubtype == file.header.layout.cpusubtype,
            let uuid = file.loadCommands.info(of: LoadCommand.uuid)
        else { throw unavailable("original pointer bytes have no matching architecture or UUID") }
        let command = try Self.read(
            uuid_command.self,
            from: handle,
            at: file.cmdsStartOffset + uuid.offset
        )
        guard command.cmd == LC_UUID, UUID(uuid: command.uuid) == image.identity.uuid else {
            throw unavailable("original pointer bytes do not match the loaded image")
        }
        return handle
    }

    package static func read<Value: BitwiseCopyable>(
        _ type: Value.Type,
        from handle: FileHandle,
        at offset: Int
    ) throws -> Value {
        let data = try readBytes(from: handle, at: off_t(offset), count: MemoryLayout<Value>.size)
        return data.withUnsafeBytes { $0.loadUnaligned(as: Value.self) }
    }

    private static func readBytes(
        from handle: FileHandle,
        at offset: off_t,
        count: Int
    ) throws -> Data {
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes {
            pread(handle.fileDescriptor, $0.baseAddress, $0.count, offset)
        }
        guard read == count else {
            let reason =
                read < 0
                ? NSError(domain: NSPOSIXErrorDomain, code: Int(errno)).localizedDescription
                : "truncated original pointer bytes"
            throw RuntimeResolutionError.metadataUnavailable(reason)
        }
        return data
    }

    package func chainedPointers() throws -> [Pointer] {
        guard let fixups = file.dyldChainedFixups, let starts = fixups.startsInImage else {
            throw RuntimeResolutionError.metadataUnavailable(
                "Original chained fixups are unavailable: \(image.path)"
            )
        }
        let segments = Array(file.segments)
        var result: [Pointer] = []
        let chains = fixups.startsInSegments(of: starts)
        guard chains.count == starts.seg_count else { throw unavailable("missing chain segments") }
        for segment in chains where segment.offset != starts.offset {
            guard let format = segment.pointerFormat else {
                throw unavailable("unknown chained pointer format")
            }
            let width: Int
            switch format {
            case ._32: width = 4
            case ._64, ._64_offset, .arm64e, .arm64e_kernel, .arm64e_firmware, .arm64e_userland,
                .arm64e_userland24:
                width = 8
            default: throw unavailable("unsupported chained pointer format \(format)")
            }
            guard segments.indices.contains(segment.segmentIndex),
                let range = segments[segment.segmentIndex].virtualMemoryRange,
                range.lowerBound >= preferredLoadAddress,
                range.lowerBound - preferredLoadAddress == segment.segment_offset
            else { throw unavailable("invalid chain segment offset") }

            // MachOKit can omit unreadable starts or end a walk at a truncated
            // pointer. Publishing the remaining imports would select only some slots.
            let pages = fixups.pages(of: segment)
            guard pages.count == segment.page_count else {
                throw unavailable("missing chain pages")
            }
            // The bulk walker expands overlapping chains before we can reject
            // them. Read such segments page by page and decode each slot once.
            let handle = pages.contains { !$0.isNone && $0.isMulti } ? try openReadHandle() : nil
            defer { try? handle?.close() }
            var pointers =
                handle == nil ? fixups.pointers(of: segment, in: file).makeIterator() : nil
            for page in pages where !page.isNone {
                let pageStart = UInt64(page.index) * UInt64(segment.page_size)
                let bytes = try handle.map {
                    try readPage(
                        from: $0,
                        range: segments[segment.segmentIndex].fileRange,
                        offset: pageStart,
                        size: Int(segment.page_size)
                    )
                }
                var occupied = IndexSet()
                let starts = try chainStarts(for: page, in: segment, width: width)
                for start in starts {
                    var offset = Int(start)
                    while true {
                        let slot = offset..<(offset + width)
                        guard slot.upperBound <= segment.page_size else {
                            throw unavailable("fixup exceeds its page")
                        }
                        if page.isMulti {
                            guard !occupied.intersects(integersIn: slot) else {
                                throw unavailable("overlapping fixup chains")
                            }
                            occupied.insert(integersIn: slot)
                        }
                        let (unslid, overflow) = range.lowerBound.addingReportingOverflow(
                            pageStart + UInt64(offset)
                        )
                        guard !overflow, range.contains(unslid),
                            UInt64(width) <= range.upperBound - unslid
                        else { throw unavailable("fixup exceeds its segment") }
                        let info: DyldChainedFixupPointerInfo
                        if let bytes {
                            info = try decode(bytes, at: slot, format: format)
                        } else {
                            guard let pointer = pointers?.next(),
                                pointer.offset == unslid - preferredLoadAddress
                            else { throw unavailable("missing chained pointer") }
                            info = pointer.fixupInfo
                        }
                        guard let address = SymbolIndex.slid(unslid, by: image.identity.slide)
                        else { throw unavailable("fixup slide overflow") }
                        result.append(Pointer(info: info, address: address, width: width))
                        let advance = info.nextOffset
                        if advance == 0 { break }
                        guard advance >= width else { throw unavailable("overlapping fixup slots") }
                        offset += advance
                    }
                }
            }
        }
        return result
    }

    private func readPage(
        from handle: FileHandle,
        range: Range<UInt64>?,
        offset: UInt64,
        size: Int
    ) throws -> Data {
        guard let range, offset < range.upperBound - range.lowerBound,
            let start = Int64(exactly: range.lowerBound + offset),
            start <= Int64.max - Int64(file.headerStartOffset)
        else { throw unavailable("chain page is not file-backed") }
        let count = Int(min(UInt64(size), range.upperBound - range.lowerBound - offset))
        return try Self.readBytes(
            from: handle,
            at: Int64(file.headerStartOffset) + start,
            count: count
        )
    }

    private func decode(
        _ bytes: Data,
        at slot: Range<Int>,
        format: DyldChainedFixupPointerFormat
    ) throws -> DyldChainedFixupPointerInfo {
        guard slot.upperBound <= bytes.count else { throw unavailable("truncated chained pointer") }
        let info = bytes.withUnsafeBytes { buffer in
            let field = UnsafeRawBufferPointer(rebasing: buffer[slot])
            return slot.count == 8
                ? DyldChainedFixupPointerInfo(
                    rawValue: field.loadUnaligned(as: UInt64.self),
                    pointerFormat: format
                )
                : DyldChainedFixupPointerInfo(
                    rawValue: field.loadUnaligned(as: UInt32.self),
                    pointerFormat: format
                )
        }
        guard let info else { throw unavailable("invalid chained pointer format") }
        return info
    }

    private func chainStarts(
        for page: DyldChainedPage,
        in segment: DyldChainedStartsInSegment,
        width: Int
    ) throws -> [UInt16] {
        guard page.isMulti else { return [page.offset] }
        // The overflow index counts from the first page_start entry. A page
        // cannot contain more independent starts than nonoverlapping slots.
        let flag = UInt16(0x8000)
        let index = Int(page.offset & ~flag)
        let start = segment.layoutOffset(of: \.page_start) + index * 2
        guard index >= segment.page_count, let size = Int(exactly: segment.size), start < size,
            let command = file.loadCommands.info(of: LoadCommand.dyldChainedFixups),
            let base = Int(exactly: command.dataoff), base <= Int.max - start,
            segment.offset <= Int.max - base - start,
            let entries = file._readLinkEditData(
                offset: base + segment.offset + start,
                length: min(size - start, Int(segment.page_size) / width * 2)
            )
        else { throw unavailable("invalid chain overflow index") }
        var starts: [UInt16] = []
        for position in stride(from: 0, to: entries.count - 1, by: 2) {
            let entry = entries.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: position, as: UInt16.self)
            }
            starts.append(entry & ~flag)
            if entry & flag != 0 { return starts }
        }
        throw unavailable("incomplete chain starts")
    }

    func unslidTarget(
        of rebase: any DyldChainedPointerContentRebase,
        format: DyldChainedFixupPointerFormat
    ) throws -> UInt64 {
        if !rebase.isAuth,
            format == ._32 || format == ._64 || format == .arm64e || format == .arm64e_firmware
        {
            return rebase.unpackedTarget
        }
        let (target, overflow) = preferredLoadAddress.addingReportingOverflow(rebase.unpackedTarget)
        guard !overflow else { throw unavailable("original target overflow") }
        return target
    }

    /// An original local pointer target, independent of mutable loaded slots.
    package func pointerTargets() throws -> [UInt64: UInt64] {
        var targets: [UInt64: UInt64] = [:]
        for entry in try chainedPointers() {
            let info = entry.info
            guard let rebase = info.rebase else { continue }
            let target = try unslidTarget(of: rebase, format: info.pointerFormat)
            guard let address = SymbolIndex.slid(target, by: image.identity.slide) else {
                throw unavailable("original target slide overflow")
            }
            targets[entry.address] = address
        }
        return targets
    }

    /// Resolves an original relative field, including async function pointers.
    package func relativeTarget(at address: UInt64) throws -> UInt64 {
        let unslid = Int64(bitPattern: address).subtractingReportingOverflow(image.identity.slide)
        guard !unslid.overflow else { throw unavailable("original relative address overflow") }
        let location = UInt64(bitPattern: unslid.partialValue)
        guard
            let segment = file.segments.first(where: {
                location >= UInt64($0.virtualMemoryAddress)
                    && location - UInt64($0.virtualMemoryAddress) < UInt64($0.fileSize)
            })
        else { throw unavailable("relative field is not file-backed") }
        let offset = location - UInt64(segment.virtualMemoryAddress)
        guard UInt64(segment.fileSize) - offset >= 4 else {
            throw unavailable("relative field exceeds its file-backed range")
        }
        let position = UInt64(segment.fileOffset).addingReportingOverflow(offset)
        guard !position.overflow, let position = Int(exactly: position.partialValue) else {
            throw unavailable("relative field file offset overflow")
        }
        let final = file.headerStartOffset.addingReportingOverflow(position)
        guard !final.overflow else { throw unavailable("relative field header offset overflow") }
        let handle = try openReadHandle()
        defer { try? handle.close() }
        let value = try Self.read(Int32.self, from: handle, at: final.partialValue)
        let target = Int64(bitPattern: address).addingReportingOverflow(Int64(value))
        guard value != 0, !target.overflow else { throw unavailable("invalid relative target") }
        return UInt64(bitPattern: target.partialValue)
    }

    package static func authentication(
        _ bind: any DyldChainedPointerContentBind
    ) throws -> RuntimePointerAuthentication {
        if let auth = bind as? DyldChainedPtrArm64eAuthBind {
            return try schema(
                key: Int32(auth.layout.key),
                discriminator: UInt(auth.layout.diversity),
                addressDiversity: auth.layout.addrDiv != 0
            )
        }
        if let auth = bind as? DyldChainedPtrArm64eAuthBind24 {
            return try schema(
                key: Int32(auth.layout.key),
                discriminator: UInt(auth.layout.diversity),
                addressDiversity: auth.layout.addrDiv != 0
            )
        }
        guard !bind.isAuth else {
            throw RuntimeResolutionError.metadataUnavailable("Unknown authenticated bind")
        }
        return .unsigned
    }

    package static func authentication(
        _ rebase: any DyldChainedPointerContentRebase
    ) throws -> RuntimePointerAuthentication {
        if let auth = rebase as? DyldChainedPtrArm64eAuthRebase {
            return try schema(
                key: Int32(auth.layout.key),
                discriminator: UInt(auth.layout.diversity),
                addressDiversity: auth.layout.addrDiv != 0
            )
        }
        guard !rebase.isAuth else {
            throw RuntimeResolutionError.metadataUnavailable("Unknown authenticated rebase")
        }
        return .unsigned
    }

    private static func schema(
        key: Int32,
        discriminator: UInt,
        addressDiversity: Bool
    ) throws -> RuntimePointerAuthentication {
        guard let key = RuntimePointerAuthentication.Key(rawValue: key) else {
            throw RuntimeResolutionError.metadataUnavailable("Unknown authentication key")
        }
        return .signed(key: key, discriminator: discriminator, addressDiversity: addressDiversity)
    }

    private func unavailable(_ message: String) -> RuntimeResolutionError {
        .metadataUnavailable("Original fixups in \(image.path): \(message)")
    }
}
