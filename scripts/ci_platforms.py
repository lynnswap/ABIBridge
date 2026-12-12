"""Select the extra Apple SDK and Simulator jobs for a pull request."""
import re
import subprocess
import sys


# Limit the shortcut to files with macOS coverage. New production files,
# manifests, shared fixtures, codegen probes and CI configuration get all jobs.
MACOS_SOURCES = {
    'Sources/ABIBridge/ABIBridge.swift',
    'Sources/ABIBridge/ABIRuntime.swift',
    'Sources/ABIBridge/HookDiagnostics.swift',
    'Sources/ABIBridge/NativeObjCRequests.swift',
    'Sources/ABIBridge/NativePreparation.swift',
    'Sources/ABIBridge/NativeSwiftFunction.swift',
    'Sources/ABIBridge/NativeSwiftGenericArgument.swift',
    'Sources/ABIBridge/NativeSwiftKeyPath.swift',
    'Sources/ABIBridge/NativeSwiftMethod.swift',
    'Sources/ABIBridge/NativeSwiftRequests.swift',
    'Sources/ABIBridge/NativeSwiftType.swift',
    'Sources/ABIBridge/NativeSymbolRequest.swift',
    'Sources/ABIBridge/ObjectiveCDiagnostics.swift',
    'Sources/ABIBridge/SwiftCandidateSelection.swift',
    'Sources/ABIBridge/SwiftFormalTypeSyntax.swift',
    'Sources/ABIBridge/SwiftGenericDeclaration.swift',
    'Sources/ABIBridge/SwiftMemberQuery.swift',
    'Sources/ABIBridge/SwiftResolutionCache.swift',
    'Sources/ABIBridge/SwiftSyntax.swift',
    'Sources/ABIBridge/SwiftValueCodeLifetime.swift',
    'Sources/ABIBridge/SymbolResolver.swift',
    'Sources/ABIBridgeRuntime/RuntimeCatalogDependency.swift',
    'Sources/ABIBridgeRuntime/RuntimeDeclarations.swift',
    'Sources/ABIBridgeRuntime/RuntimeFailure.swift',
    'Sources/ABIBridgeRuntime/RuntimeSwiftModuleEvidence.swift',
    'Sources/ABIBridgeRuntime/RuntimeSymbolRequest.swift',
    'Sources/ABIBridgeRuntime/SharedCacheSymbolScan.swift',
    'Sources/ABIBridgeRuntime/SwiftFormalSyntax.swift',
    'Sources/ABIBridgeRuntime/SwiftGenericSyntax.swift',
    'Sources/ABIBridgeRuntime/SwiftMemberLookup.swift',
    'Sources/ABIBridgeRuntime/SymbolIndex.swift',
    'Sources/ABIBridgeRuntime/SymbolResolver.swift',
    'Sources/ABIBridgeRuntime/SymbolTableRetirement.swift',
}

PLATFORM_CODE = r'#(if|elseif).*\(|[@#](available|unavailable)|arm64|ptrauth'
ABI_CHANGE = (
    r'MemoryLayout|unsafeBitCast|@convention|@_cdecl|@_silgen_name|ABISwift|'
    r'\.(size|stride|alignment|offset|advanced|pointee|load|storeBytes|assumingMemoryBound)|'
    r'Unsafe[A-Za-z]*Pointer|OpaquePointer|'
    r'(^|[^[:alnum:]_])import([^[:alnum:]_]|$)'
)


def macos_test(revision, path):
    # Only exempt an entire suite behind one macOS guard. Some suites
    # import the shared test support target before that guard.
    file = subprocess.run(['git', 'show', f'{revision}:{path}'], stdout=subprocess.PIPE)
    if file.returncode:
        return False
    body = file.stdout.removeprefix(b'import ABIBridgeTestSupport\n').strip()
    first, _, rest = body.partition(b'\n')
    return (first in (b'#if os(macOS)', b'#if os(macOS) && DEBUG')
            and rest.endswith(b'\n#endif')
            and not re.search(rb'#(if|else|endif)', rest.removesuffix(b'\n#endif')))


def covered_by_macos(path, base, head):
    if path.startswith('Tests/ABIBridgeRuntimeTests/') and path.endswith('.swift'):
        return macos_test(base, path) and macos_test(head, path)
    if path in MACOS_SOURCES or path in {'.swift-format', '.gitignore', 'LICENSE'}:
        return True
    if path.endswith('.md') or path.startswith(('Docs/', 'Sources/ABIBridge/ABIBridge.docc/')):
        return True
    return path.endswith('.swift') and path.startswith((
        'Tests/ABIBridgeTests/', 'Tests/ABIBridgeLocalTests/', 'Tests/NativeConsumer/Sources/',
        'Tools/RuntimeBenchmarks/Sources/',
    ))


def macos_only(base, head):
    # The PR checkout is the merge commit and its parents. Include both sides
    # of a rename so moving a platform file out of a target still runs CI.
    diff = ['git', 'diff', '--no-renames', '--no-ext-diff']
    paths = subprocess.run([*diff, '--name-only', '-z', base, head, '--'], stdout=subprocess.PIPE)
    if paths.returncode:
        return False
    names = paths.stdout.decode('utf-8', 'surrogateescape').split('\0')[:-1]
    if not all(covered_by_macos(path, base, head) for path in names):
        return False
    sources = MACOS_SOURCES.intersection(names)
    if not sources:
        return True
    # Read both versions so edits inside a platform branch still count when
    # the condition itself is unchanged. Check layout operations in the diff.
    scan = subprocess.run(['git', 'grep', '-qE', PLATFORM_CODE, base, head, '--', *sources])
    if scan.returncode != 1:
        return False
    layout = subprocess.run([*diff, '--quiet', '-G', ABI_CHANGE, base, head, '--', *sources])
    return layout.returncode == 0


if __name__ == '__main__':
    print('macos_only=' + str(macos_only(*sys.argv[1:])).lower())
