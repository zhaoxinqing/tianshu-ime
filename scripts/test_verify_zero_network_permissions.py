"""Regression tests for the standalone Android manifest guard."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = next(Path(__file__).parent.glob('verify_zero_network_*.py'))
MANIFEST = ('<manifest xmlns:a="http://schemas.android.com/apk/res/android" '
            'xmlns:t="http://schemas.android.com/tools">{}</manifest>')
REMOVE = '<uses-permission a:name="android.permission.INTERNET" t:node="remove" />'
DECLARE = '<uses-permission a:name="android.permission.INTERNET" />'
SDK23 = '<uses-permission-sdk-23 a:name="android.permission.ACCESS_NETWORK_STATE" />'


class ManifestGuard(unittest.TestCase):
    def run_guard(self, content, *flags):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            if content is not None:
                (root / 'AndroidManifest.xml').write_text(MANIFEST.format(content), encoding='utf-8')
            return subprocess.run([sys.executable, SCRIPT, root, *flags], capture_output=True, text=True)

    def test_allows_removal(self):
        self.assertEqual(self.run_guard(REMOVE).returncode, 0)
        self.assertEqual(self.run_guard(SDK23.replace('/>', 't:node="remove" />')).returncode, 0)

    def test_rejects_sdk23_leak_and_mixed_declaration(self):
        for content in (SDK23, REMOVE + DECLARE, REMOVE + SDK23):
            with self.subTest(content=content):
                self.assertNotEqual(self.run_guard(content).returncode, 0)

    def test_merged_rejects_even_removal(self):
        self.assertNotEqual(self.run_guard(REMOVE, '--merged').returncode, 0)
        self.assertEqual(self.run_guard('', '--merged').returncode, 0)

    def test_no_manifests_fails(self):
        self.assertNotEqual(self.run_guard(None).returncode, 0)


if __name__ == '__main__':
    unittest.main()
