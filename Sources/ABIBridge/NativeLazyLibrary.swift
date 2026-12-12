import ABIBridgeRuntime
import Foundation

extension ABIRuntime {
    /// Copies lazy-load dependency diagnostics from a retained image.
    ///
    /// Reading does not load a dependency or walk its mutable binding chain. The initialized flag is an observation, not synchronization with dyld. Malformed command payloads remain represented with unavailable fields.
    /// - Parameter image: The loaded image declaring the dependencies.
    /// - Returns: Commands in load-command order, or an empty array if none exist.
    /// - Throws: `ABIResolutionError.metadataUnavailable` if the header or command table cannot be read.
    public func resolveLazyLibrariesAndWait(
        in image: NativeImage
    ) throws -> [NativeLazyLibrary] {
        try LazyLibraryReader.read(image: image)
    }
}

extension ABIRuntime {
    /// Copies lazy-load metadata from a thin Mach-O file without loading it.
    ///
    /// Results do not claim that any recorded library is initialized in the current process. Universal/fat files are not accepted by this operation.
    /// - Parameter url: A thin Mach-O file, which is read into owned storage.
    /// - Returns: One diagnostic value per lazy-load command, including malformed payloads.
    /// - Throws: The file-reading error, or `ABIResolutionError.metadataUnavailable` for an invalid container.
    public func resolveLazyLibrariesAndWait(
        inFileAt url: URL
    ) throws -> [NativeLazyLibrary] {
        try LazyLibraryReader.read(file: url)
    }
}

extension ABIRuntime {
    /// Copies lazy-load dependency diagnostics on a worker queue.
    ///
    /// This has the same observation and ownership contract as `resolveLazyLibrariesAndWait(in:)`. No dependency is loaded by this inspection.
    public func resolveLazyLibraries(
        in image: NativeImage
    ) async throws -> [NativeLazyLibrary] {
        try await NativePreparation.run { try self.resolveLazyLibrariesAndWait(in: image) }
    }

    /// Reads lazy-load metadata from a thin Mach-O file on a worker queue.
    public func resolveLazyLibraries(
        inFileAt url: URL
    ) async throws -> [NativeLazyLibrary] {
        try await NativePreparation.run { try self.resolveLazyLibrariesAndWait(inFileAt: url) }
    }
}
