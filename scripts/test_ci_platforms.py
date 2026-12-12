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

    def test_docs_and_host_tests_only_use_macos(self):
        base = self.tree({'README.md': 'guide'})
        head = self.tree({'Tests/ABIBridgeTests/LookupTests.swift': 'test'})
        self.assertEqual(self.coverage(base, head), 'devices=false\nsimulator=false')

    def test_public_modules_need_device_builds_even_without_import_changes(self):
        for path in ('Sources/ABIBridge/ABIRuntime.swift', 'Sources/ABIBridgeSwiftUI/NativeSwiftView.swift'):
            with self.subTest(path=path):
                source = 'import Foundation\n'
                base = self.tree({path: source})
                head = self.tree({path: source + 'func example() { _ = Process() }\n'})
                self.assertEqual(self.coverage(base, head), 'devices=true\nsimulator=false')

    def test_runtime_tests_need_the_simulator_and_combine_with_public_module_changes(self):
        files = {'Tests/ABIBridgeRuntimeTests/RuntimeCallTests.swift': 'test'}
        base = self.tree({})
        self.assertEqual(self.coverage(base, self.tree(files)), 'devices=false\nsimulator=true')
        files['Sources/ABIBridge/NativeSwiftType.swift'] = 'changed'
        self.assertEqual(self.coverage(base, self.tree(files)), 'devices=true\nsimulator=true')

    def test_moving_assembly_to_docs_still_needs_all_jobs(self):
        base = self.tree({'Sources/ABIBridgeCore/SwiftCall.S': 'content'})
        head = self.tree({'Docs/moved.md': 'content'})
        self.assertEqual(self.coverage(base, head), 'devices=true\nsimulator=true')

    def test_shared_and_unknown_paths_alongside_docs_need_all_jobs(self):
        base = self.tree({})
        for path in ('Sources/ABIBridgeRuntime/RuntimeSwiftModuleEvidence.swift', 'Package.resolved',
                     'Tests/ManagedSwiftFixtures/Values.swift', '.github/workflows/ci.yml', 'NewSource.swift'):
            with self.subTest(path=path):
                head = self.tree({'README.md': 'guide', path: 'new'})
                self.assertEqual(self.coverage(base, head), 'devices=true\nsimulator=true')

    def test_missing_base_needs_all_jobs(self):
        self.assertEqual(self.coverage('missing', self.tree({})), 'devices=true\nsimulator=true')
