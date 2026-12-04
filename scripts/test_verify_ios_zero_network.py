#!/usr/bin/env python3
"""Unit tests for `scripts/verify_ios_zero_network.py`."""

from pathlib import Path
import plistlib
import tempfile
import unittest

import verify_ios_zero_network as audit


class VerifyIosZeroNetworkTest(unittest.TestCase):
    def test_production_ios_tree_passes(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent
        src_count, plist_count, errors = audit.verify_tree(repo_root / "platforms" / "ios")
        self.assertEqual(errors, [])
        self.assertGreaterEqual(src_count, 10)
        self.assertGreaterEqual(plist_count, 6)

    def test_detects_urlsession_and_wkwebview(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad = root / "BadClient.swift"
            bad.write_text(
                "import Foundation\nimport WebKit\nlet s = URLSession.shared\nlet w = WKWebView()\n",
                encoding="utf-8",
            )
            _, _, errors = audit.verify_tree(root)
            self.assertEqual(len(errors), 3)

    def test_requires_on_device_speech_recognition(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            unsafe_speech = root / "UnsafeSpeech.swift"
            unsafe_speech.write_text(
                "import Speech\nlet req = SFSpeechAudioBufferRecognitionRequest()\n",
                encoding="utf-8",
            )
            _, _, errors = audit.verify_tree(root)
            self.assertEqual(len(errors), 1)
            self.assertIn("requiresOnDeviceRecognition", errors[0])

            safe_speech = root / "UnsafeSpeech.swift"
            safe_speech.write_text(
                "import Speech\nlet req = SFSpeechAudioBufferRecognitionRequest()\nreq.requiresOnDeviceRecognition = true\n",
                encoding="utf-8",
            )
            _, _, errors2 = audit.verify_tree(root)
            self.assertEqual(errors2, [])

    def test_detects_forbidden_plist_and_entitlements(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Ok.swift").write_text("import Foundation\nlet x = 1\n", encoding="utf-8")
            (root / "Info.plist").write_text(
                """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
    <key>UIBackgroundModes</key>
    <array><string>voip</string></array>
</dict>
</plist>""",
                encoding="utf-8",
            )
            (root / "App.entitlements").write_text(
                """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.network.client</key>
    <true/>
</dict>
</plist>""",
                encoding="utf-8",
            )
            _, _, errors = audit.verify_tree(root)
            self.assertEqual(len(errors), 3)

    def test_recording_permission_belongs_to_host_app_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            info = Path(tmp) / "Info.plist"
            app = {"NSMicrophoneUsageDescription": "Record when requested"}
            info.write_bytes(plistlib.dumps(app))
            self.assertEqual(audit.audit_plist_file(info), [])
            app["UIBackgroundModes"] = ["audio"]
            info.write_bytes(plistlib.dumps(app))
            self.assertEqual(len(audit.audit_plist_file(info)), 1)
            app["NSSpeechRecognitionUsageDescription"] = "Recognize on device"
            info.write_bytes(plistlib.dumps(app))
            self.assertEqual(audit.audit_plist_file(info), [])
            app["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.keyboard-service"}
            info.write_bytes(plistlib.dumps(app))
            errors = audit.audit_plist_file(info)
            self.assertEqual(len(errors), 3)
            self.assertTrue(any("recording permission" in error for error in errors))
            self.assertTrue(any("background audio" in error for error in errors))


if __name__ == "__main__":
    unittest.main()
