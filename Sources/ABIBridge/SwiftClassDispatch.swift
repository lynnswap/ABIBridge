import ABIBridgeRuntime

extension RuntimeClassDispatch {
    /// The virtual-table entry that calls of `entry`'s declaration read in
    /// the metadata of `metadata`.
    ///
    /// - Parameter asynchronous: The requested effect, when known. An entry
    ///   with another effect does not apply.
    init(
        metadata: Any.Type,
        entry: SwiftEntry,
        resolver: SymbolResolver,
        asynchronous: Bool?
    ) throws {
        guard let record = entry.record else {
            throw ABIResolutionError.unsupportedDeclaration(
                "Virtual dispatch requires a Swift class member."
            )
        }
        try self.init(
            metadata: metadata,
            declaration: record,
            resolver: resolver.runtime,
            asynchronous: asynchronous
        )
    }
}
