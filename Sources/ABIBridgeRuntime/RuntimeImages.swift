import ABIBridgeCore
import ABIBridgeCore.Backend
import Foundation
import Synchronization

/// Selects images for declaration lookup or loaded-image inspection.
///
/// Resolution may acquire an explicitly selected image according to its loading policy. Catalog enumeration always remains loaded-only.
public enum ImageSelector: Hashable, Sendable {
    /// Search loaded images whose lifetime can currently be retained. Competing available definitions are reported as ambiguous.
    case automatic
    /// Match a framework by its name without the framework suffix.
    case framework(named: String)
    /// Match an executable image path, resolving filesystem symlinks when available.
    case path(URL)
    /// A dyld path spelling, including @rpath, @loader_path, or @executable_path. Relative loader paths use the image containing ABIBridge's native loader call, not the source location of an async Swift caller.
    case installName(String)
    /// An image the caller already retains. Only this load of the image is searched; the loading policy decides whether dyld is asked to acquire and initialize it again. A hook's `from:` filter rejects it, because an importer records its dependency by name.
    case image(NativeImage)

    package func validateTarget() throws {
        switch self {
        case .automatic, .image: return
        case .framework(let name):
            guard !name.isEmpty, !name.utf8.contains(0), !name.contains("/"), name != ".",
                name != ".."
            else {
                throw ABIResolutionError.invalidImageTarget(name)
            }
        case .path(let url):
            guard url.isFileURL, !url.path.utf8.contains(0) else {
                throw ABIResolutionError.invalidImageTarget(url.absoluteString)
            }
        case .installName(let name):
            guard !name.isEmpty, !name.utf8.contains(0) else {
                throw ABIResolutionError.invalidImageTarget(name)
            }
        }
    }
}

/// Controls whether resolution can acquire an explicitly selected image.
public enum ImageLoadingPolicy: Int32, Hashable, Sendable {
    /// Use dyld to acquire and initialize an explicit target. Automatic search still considers only images already present in the catalog.
    case ifNeeded = 0
    /// Search existing images without requesting loading or initialization.
    case loadedOnly = 1
}

enum RuntimeImagePathIdentity: Equatable, Sendable {
    case file(device: dev_t, inode: ino_t)
    case sharedCache

    init?(path: String) {
        var information = stat()
        if path.withCString({ stat($0, &information) }) == 0 {
            self = .file(device: information.st_dev, inode: information.st_ino)
        } else if path.withCString(ABIImageIsInSharedCache) {
            self = .sharedCache
        } else {
            return nil
        }
    }
}

/// A loaded image retained for the lifetime of this handle and its symbols.
public struct NativeImage: Hashable, Sendable {
    /// The identity of this particular load.
    public let identity: NativeImageIdentity
    /// The executable path reported by dyld.
    public let path: String
    package let lease: RuntimeImageLease

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    public func hash(into hasher: inout Hasher) { hasher.combine(identity) }

    package init(identity: NativeImageIdentity, path: String, lease: RuntimeImageLease) {
        self.identity = identity; self.path = path; self.lease = lease
    }

    package static func opening(
        path: String,
        loading: ImageLoadingPolicy = .ifNeeded
    ) throws -> Self {
        var failure: OpaquePointer?
        let handle = path.withCString { ABIOpenImage($0, loading == .ifNeeded, &failure) }
        return try acquired(handle, failure: failure, target: path)
    }

    package func opened() throws -> Self {
        var failure: OpaquePointer?
        let handle = ABIOpenLoadedImage(identity.loadGeneration, &failure)
        return try Self.acquired(handle, failure: failure, target: path)
    }

    package static func retaining(generation: UInt64) throws -> Self? {
        guard generation != 0 else { return nil }
        guard let handle = ABIAcquireImageLease(generation) else {
            throw ABIResolutionError.imageUnavailable
        }
        let snapshot = RuntimeImageSnapshot(ABIImageLeaseGetInfo(handle))
        return Self(
            identity: snapshot.identity,
            path: snapshot.path,
            lease: RuntimeImageLease(handle)
        )
    }

    private static func acquired(
        _ handle: OpaquePointer?,
        failure: OpaquePointer?,
        target: String
    ) throws -> Self {
        guard let handle else {
            guard let failure else { throw ABIResolutionError.imageUnavailable }
            defer { ABIReleaseResolutionFailure(failure) }
            let message = String(cString: ABIResolutionFailureGetMessage(failure))
            switch ABIResolutionFailureGetCode(failure) {
            case Int32(ABIFailureImageNotLoaded): throw ABIResolutionError.imageNotLoaded
            case Int32(ABIFailureImageLoadFailed):
                throw ABIResolutionError.imageLoadFailed(target: target, message: message)
            case Int32(ABIFailureImageChanged): throw ABIResolutionError.imageChanged
            case Int32(ABIFailureImageUnavailable): throw ABIResolutionError.imageUnavailable
            default: throw ABIResolutionError.metadataUnavailable(message)
            }
        }
        let snapshot = RuntimeImageSnapshot(ABIImageLeaseGetInfo(handle))
        return Self(
            identity: snapshot.identity,
            path: snapshot.path,
            lease: RuntimeImageLease(handle)
        )
    }
}

// Immutable native lease; dyld's reference counting is thread-safe. Releasing
// this reference never invalidates another NativeImage that shares the lease.
package final class RuntimeImageLease: @unchecked Sendable {
    package let handle: OpaquePointer
    package init(_ handle: OpaquePointer) { self.handle = handle }
    deinit { ABIReleaseImageLease(handle) }
}

package struct RuntimeImageCatalogSnapshot: Sendable {
    package let revision: UInt64
    package let images: [RuntimeImageSnapshot]
    package let imageIdentities: Set<NativeImageIdentity>

    package init(revision: UInt64, images: [RuntimeImageSnapshot]) {
        self.revision = revision
        self.images = images
        imageIdentities = Set(images.map(\.identity))
    }
}

package struct RuntimeImageSnapshot: Sendable {
    private static let cachedCatalog = Mutex<RuntimeImageCatalogSnapshot?>(nil)
    package let identity: NativeImageIdentity
    package let path: String

    package init(_ info: ABIImageInfo) {
        let uuid = UUID(uuid: info.uuid)
        identity = NativeImageIdentity(
            headerAddress: UInt64(info.header),
            slide: Int64(info.slide),
            loadGeneration: info.generation,
            uuid: uuid == UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) ? nil : uuid
        )
        path = String(cString: info.path)
    }

    package static func matching(
        _ selector: ImageSelector,
        in snapshots: [Self]
    ) throws -> [Self] {
        switch selector {
        case .automatic: return snapshots
        case .image(let image): return snapshots.filter { $0.identity == image.identity }
        case .installName(let name):
            guard !name.isEmpty, !name.utf8.contains(0) else {
                throw ABIResolutionError.invalidImageTarget(name)
            }
            do {
                let image = try NativeImage.opening(path: name, loading: .loadedOnly)
                return snapshots.filter { $0.identity == image.identity }
            } catch ABIResolutionError.imageNotLoaded { return [] }
        case .path(let url):
            let resolved = url.resolvingSymlinksInPath()
            let name = Array(resolved.lastPathComponent.utf8)
            return snapshots.filter {
                // Resolving every loaded image's path reads the file system
                // once per path component, so only the paths that can
                // resolve to the selector's name are resolved.
                guard Self.canResolve($0.path, toName: name) else { return false }
                return URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == resolved
            }
        case .framework(let name):
            return snapshots.filter {
                // Building a URL for every loaded image costs far more than
                // this test, which only the paths that can match pass: a
                // path that names a file ends with its last component.
                guard $0.path.hasSuffix(name) || $0.path.hasSuffix("/") else { return false }
                let url = URL(fileURLWithPath: $0.path)
                return url.lastPathComponent == name
                    && url.pathComponents.contains("\(name).framework")
            }
        }
    }

    /// Whether resolving the symlinks of `path` can give a path whose last
    /// component is `name`.
    ///
    /// Resolution keeps a path's last component unless that component is a
    /// symlink. A file system that ignores case or normalization can also
    /// respell it, so names compare without ASCII case, and a name outside
    /// ASCII always can.
    private static func canResolve(_ path: String, toName name: [UInt8]) -> Bool {
        let bytes = path.utf8
        let separator = UInt8(ascii: "/")
        guard let last = bytes.last, last != separator else { return true }
        let start = bytes.lastIndex(of: separator).map(bytes.index(after:)) ?? bytes.startIndex
        let component = bytes[start...]
        func folded(_ byte: UInt8) -> UInt8 {
            byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte | 0x20 : byte
        }
        guard component.allSatisfy({ $0 < 0x80 }), name.allSatisfy({ $0 < 0x80 }) else {
            return true
        }
        if component.elementsEqual(name, by: { folded($0) == folded($1) }) { return true }
        var information = stat()
        return path.withCString { lstat($0, &information) } == 0
            && information.st_mode & S_IFMT == S_IFLNK
    }

    package func retain() throws -> NativeImage {
        guard let handle = ABIAcquireImageLease(identity.loadGeneration) else {
            // Add-image notification precedes initializers. RTLD_NOLOAD on a
            // different thread may refuse that still-registered generation.
            if try Self.current().contains(where: { $0.identity == identity }) {
                throw ABIResolutionError.imageUnavailable
            }
            throw ABIResolutionError.imageChanged
        }
        return NativeImage(identity: identity, path: path, lease: RuntimeImageLease(handle))
    }

    package static func current() throws -> [Self] { try catalog().images }

    package static func catalog() throws -> RuntimeImageCatalogSnapshot {
        guard let list = ABICopyLoadedImages() else {
            throw ABIResolutionError.imageUnavailable
        }
        defer { ABIReleaseImageList(list) }
        let revision = ABIImageListGetRevision(list)
        return cachedCatalog.withLock { cached in
            if let cached, cached.revision == revision { return cached }
            let snapshot = RuntimeImageCatalogSnapshot(
                revision: revision,
                images: (0..<ABIImageListGetCount(list)).map {
                    Self(ABIImageListGetImage(list, $0))
                }
            )
            // Another caller can have captured a newer native list before this
            // caller acquires the Swift lock. Its snapshot stays authoritative.
            if cached == nil || cached!.revision < revision { cached = snapshot }
            return snapshot
        }
    }

}

package enum FrameworkImages {
    package static var bundleDirectories: [URL] {
        [Bundle.main.privateFrameworksURL, Bundle.main.sharedFrameworksURL].compactMap { $0 }
    }

    package static func candidates(
        named name: String,
        bundleDirectories: [URL] = FrameworkImages.bundleDirectories
    ) -> [URL] {
        var paths = bundleDirectories.map { $0.appendingPathComponent("\(name).framework/\(name)") }
        var systemPaths = ["/System/Library/Frameworks", "/System/Library/PrivateFrameworks"]
        #if targetEnvironment(macCatalyst)
        systemPaths += [
            "/System/iOSSupport/System/Library/Frameworks",
            "/System/iOSSupport/System/Library/PrivateFrameworks",
        ]
        #endif
        paths += systemPaths.map { URL(fileURLWithPath: "\($0)/\(name).framework/\(name)") }
        return Array(
            Set(
                paths.filter { url in
                    if url.path.withCString({ ABIImageIsInSharedCache($0) }) { return true }
                    if FileManager.default.fileExists(atPath: url.path) { return true }
                    #if targetEnvironment(simulator)
                    if let root = ProcessInfo.processInfo.environment["SIMULATOR_ROOT"],
                        url.path.hasPrefix("/System/")
                    {
                        return FileManager.default.fileExists(atPath: root + url.path)
                    }
                    #endif
                    return false
                }.map { $0.resolvingSymlinksInPath() }
            )
        ).sorted { $0.path < $1.path }
    }
}

/// A native symbol together with the image that keeps its address valid.
///
/// Resolution establishes the containing storage and image identity. It does not establish a function signature, object layout, or ownership convention. See <doc:SymbolLookup> for lookup precedence and lifetime rules.
public struct ResolvedSymbol: Sendable {
    /// The symbol metadata source used for this result.
    public enum Source: String, Sendable {
        /// The loaded image's symbol table or exports.
        case image
        /// Local symbol metadata from the matching dyld shared cache.
        case sharedCache
    }

    /// The declaration whose name and storage requirements matched.
    public let declaration: NativeDeclaration
    /// The retained image containing the symbol.
    public let image: NativeImage
    /// The containing section; this is not the size of the function or value.
    public let sectionRange: Range<UInt64>
    /// Where the resolver found the symbol metadata.
    public let source: Source
    package let address: UInt64
    package let linkageName: String

    package init(
        declaration: NativeDeclaration,
        image: NativeImage,
        sectionRange: Range<UInt64>,
        source: Source,
        address: UInt64,
        linkageName: String
    ) {
        self.declaration = declaration; self.image = image; self.sectionRange = sectionRange
        self.source = source; self.address = address; self.linkageName = linkageName
    }

    /// Borrows the symbol address while retaining its image.
    ///
    /// The address must not escape the closure. Calling it requires a compatible ABI, argument lifetimes, and function-pointer authentication where required. This method supplies a raw address and does not perform authentication. Reading data requires knowledge of the actual value's layout and size.
    ///
    /// - Parameter body: A synchronous operation using the borrowed address.
    /// - Returns: The result produced by the closure.
    /// - Throws: Any error thrown by the closure.
    @unsafe public func withUnsafeAddress<Result: ~Copyable>(
        _ body: (UnsafeRawPointer) throws -> Result
    ) rethrows -> Result {
        try withExtendedLifetime(image) {
            try body(UnsafeRawPointer(bitPattern: UInt(address))!)
        }
    }
}
