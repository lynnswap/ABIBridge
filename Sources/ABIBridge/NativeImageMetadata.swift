import ABIBridgeRuntime

extension ABIRuntime {
    /// Copies architecture, section, and function-start metadata from a retained loaded image.
    ///
    /// Inspection runs on the caller's thread and does not load dependencies or prepare symbol indexes. The result retains the source image. It does not establish current memory protections or a callable ABI.
    /// - Parameter image: The loaded image to inspect.
    /// - Returns: Copied metadata with section and function-start addresses relocated into the current process.
    /// - Throws: `ABIResolutionError.metadataUnavailable` when required metadata is unreadable, malformed, or cannot be represented as process addresses. A malformed function-start table fails the entire operation; an absent command remains nil in the result.
    public func resolveImageMetadataAndWait(
        in image: NativeImage
    ) throws -> NativeImageMetadata {
        try ImageMetadataReader.read(image: image)
    }

    /// Copies loaded-image metadata on a worker queue while the caller suspends.
    ///
    /// This has the same ownership and failure contract as `resolveImageMetadataAndWait(in:)`. Neither form requires earlier preparation.
    public func resolveImageMetadata(
        in image: NativeImage
    ) async throws -> NativeImageMetadata {
        try await NativePreparation.run { try self.resolveImageMetadataAndWait(in: image) }
    }
}
