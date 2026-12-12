"""Select device builds and Simulator tests from the targets they cover."""
import subprocess
import sys


def platform_jobs(base, head):
    # The PR checkout is the merge commit and its parents. Include both sides
    # of a rename so moving a file out of a target still tests that target.
    paths = subprocess.run(
        ['git', 'diff', '--no-renames', '--no-ext-diff', '--name-only', '-z', base, head, '--'],
        stdout=subprocess.PIPE,
    )
    if paths.returncode:
        return True, True

    devices = simulator = False
    for path in paths.stdout.decode('utf-8', 'surrogateescape').split('\0')[:-1]:
        if path in {'.swift-format', '.gitignore', 'LICENSE'} or path.endswith('.md'):
            continue
        if path.startswith(('Docs/', 'Sources/ABIBridge/ABIBridge.docc/',
                            'Sources/ABIBridgeSwiftUI/ABIBridgeSwiftUI.docc/')):
            continue
        if path.endswith('.swift') and path.startswith((
            'Tests/ABIBridgeTests/', 'Tests/ABIBridgeLocalTests/', 'Tests/NativeConsumer/Sources/',
            'Tools/RuntimeBenchmarks/Sources/',
        )):
            continue
        # The Simulator runs the ABIBridgeRuntime scheme. Neither test target
        # in that scheme links the public ABIBridge or ABIBridgeSwiftUI module.
        if path.endswith('.swift') and path.startswith(('Sources/ABIBridge/', 'Sources/ABIBridgeSwiftUI/')):
            devices = True
        elif path.endswith('.swift') and path.startswith(('Tests/ABIBridgeCoreTests/', 'Tests/ABIBridgeRuntimeTests/')):
            simulator = True
        else:
            # Core, Runtime, shared fixtures, package and CI changes, unknown paths.
            return True, True
    return devices, simulator


if __name__ == '__main__':
    devices, simulator = platform_jobs(*sys.argv[1:])
    print('devices=' + str(devices).lower())
    print('simulator=' + str(simulator).lower())
