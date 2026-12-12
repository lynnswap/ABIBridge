import ABIBridgeRuntime

extension RuntimeImportedFunctionSelection {
    /// The references to any of `symbols`, which name the Swift
    /// `declaration` that a failure to find any reference names.
    convenience init(
        resolver: RuntimeSymbolResolver,
        declaration: NativeDeclaration,
        symbols: [NativeDeclaration],
        importer: ImageSelector,
        provider: ImageSelector?
    ) throws {
        do {
            try self.init(
                resolver: resolver,
                symbols: symbols,
                importer: importer,
                provider: provider,
                language: .swift
            )
        } catch ABIResolutionError.declarationNotFound {
            throw ABIResolutionError.declarationNotFound(declaration)
        }
    }
}
