"""Exercise coverage selection with real Git trees, including deleted paths."""
from pathlib import Path
import subprocess
import tempfile
import unittest

import ci_platforms


class PlatformCoverageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repo = Path(directory.name)
        self.git('init', '-q')

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, text=True).strip()

    def tree(self, files):
        self.git('read-tree', '--empty')
        for name, data in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(data)
            self.git('add', '--', name)
        return self.git('write-tree')

    def coverage(self, base, head):
        return subprocess.run(
            ['python3', str(Path(ci_platforms.__file__).resolve()), base, head],
            cwd=self.repo, capture_output=True, text=True, check=True,
        ).stdout.strip()

    def test_shared_lookup_and_public_tests_use_macos(self):
        files = {'Sources/ABIBridge/SwiftResolutionCache.swift': 'let name = "old"'}
        base = self.tree(files)
        files.update({'Sources/ABIBridge/SwiftResolutionCache.swift': 'let name = "new"',
                      'Tests/ABIBridgeTests/LookupTests.swift': 'test',
                      'README.md': 'guide'})
        self.assertEqual(self.coverage(base, self.tree(files)), 'macos_only=true')

    def test_platform_code_in_a_shared_file_needs_all_jobs(self):
        path = 'Sources/ABIBridge/ABIRuntime.swift'
        source = '#if os(iOS)\nlet x = {}\n#endif'
        base = self.tree({path: source.format(1)})
        self.assertEqual(self.coverage(base, self.tree({path: source.format(2)})), 'macos_only=false')

    def test_exported_import_needs_all_jobs(self):
        path = 'Sources/ABIBridge/ABIBridge.swift'
        base = self.tree({path: ''})
        head = self.tree({path: '@_exported import AppKit'})
        self.assertEqual(self.coverage(base, head), 'macos_only=false')

    def test_only_changes_to_the_layout_operation_need_all_jobs(self):
        path = 'Sources/ABIBridge/NativeSwiftType.swift'
        base = self.tree({path: 'let size = MemoryLayout<Int>.size\nlet name = 1'})
        ordinary = self.tree({path: 'let size = MemoryLayout<Int>.size\nlet name = 2'})
        layout = self.tree({path: 'let size = MemoryLayout<Int32>.size\nlet name = 1'})
        self.assertEqual(self.coverage(base, ordinary), 'macos_only=true')
        self.assertEqual(self.coverage(base, layout), 'macos_only=false')
        alignment = self.tree({path: 'let value = layout.alignment'})
        self.assertEqual(self.coverage(self.tree({path: 'let value = 1'}), alignment), 'macos_only=false')

    def test_expanding_a_mac_test_to_ios_needs_the_simulator(self):
        path = 'Tests/ABIBridgeRuntimeTests/SharedCacheScanTests.swift'
        base = self.tree({path: '#if os(macOS)\nold\n#endif'})
        edited = self.tree({path: '#if os(macOS)\nnew\n#endif'})
        expanded = self.tree({path: 'new'})
        self.assertEqual(self.coverage(base, edited), 'macos_only=true')
        self.assertEqual(self.coverage(base, expanded), 'macos_only=false')
        outside = self.tree({path: 'import AppKit\n#if os(macOS)\nold\n#endif'})
        self.assertEqual(self.coverage(base, outside), 'macos_only=false')

    def test_native_code_renamed_to_a_lightweight_path_needs_all_jobs(self):
        base = self.tree({'Sources/ABIBridgeCore/SwiftCall.S': 'content'})
        head = self.tree({'Docs/moved.md': 'content'})
        self.assertEqual(self.coverage(base, head), 'macos_only=false')

    def test_platform_change_alongside_documentation_needs_all_jobs(self):
        base = self.tree({})
        for path in ('Sources/ABIBridge/SwiftCall.swift', 'Sources/ABIBridgeRuntime/RuntimeImages.swift',
                     'Sources/ABIBridge/NewSource.swift', 'Package.resolved',
                     'Tests/ABIBridgeRuntimeTests/RuntimeCallTests.swift', '.github/workflows/ci.yml'):
            with self.subTest(path=path):
                head = self.tree({'README.md': 'guide', path: 'new'})
                self.assertEqual(self.coverage(base, head), 'macos_only=false')

    def test_missing_base_needs_all_jobs(self):
        self.assertEqual(self.coverage('missing', self.tree({})), 'macos_only=false')
