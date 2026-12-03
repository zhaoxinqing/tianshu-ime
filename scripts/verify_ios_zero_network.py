#!/usr/bin/env python3
"""Static & binary zero-network compliance verifier for the iOS client (`platforms/ios`).

Enforces Tianshu IME's strict privacy guarantee on iOS:
1. Scans all Swift / Objective-C / C / C++ sources under `platforms/ios` (excluding vendored C headers
   and unit tests) for forbidden networking frameworks, classes, or embedded WebViews (`URLSession`,
   `NSURLConnection`, `NWConnection`, `Network`, `CFNetwork`, `CFSocket`, `WKWebView`, `WebKit`).
2. Verifies that any usage of `SFSpeechAudioBufferRecognitionRequest` enforces
   `requiresOnDeviceRecognition = true` in the same translation unit.
3. Audits all `Info.plist` and `.entitlements` files for `NSAppTransportSecurity` (`NSAllowsArbitraryLoads`)
   or network client/server entitlements.
4. Optionally audits compiled Mach-O binaries via `nm -u` to ensure zero unresolved networking symbols.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import plistlib
import re
import subprocess
import sys

FORBIDDEN_SOURCE_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"\bimport\s+Network\b"), "import Network"),
    (re.compile(r"\bimport\s+CFNetwork\b"), "import CFNetwork"),
    (re.compile(r"\bimport\s+WebKit\b"), "import WebKit"),
    (re.compile(r"\bimport\s+SafariServices\b"), "import SafariServices"),
    (re.compile(r"\bN?S?URLSession\b"), "URLSession / NSURLSession"),
    (re.compile(r"\bNSURLConnection\b"), "NSURLConnection"),
    (re.compile(r"\bNWConnection\b"), "NWConnection"),
    (re.compile(r"\bNWPathMonitor\b"), "NWPathMonitor"),
    (re.compile(r"\bNWListener\b"), "NWListener"),
    (re.compile(r"\bCFSocketCreate\b"), "CFSocketCreate"),
    (re.compile(r"\bCFStreamCreatePairWithSocket\b"), "CFStreamCreatePairWithSocket"),
    (re.compile(r"\bWKWebView\b"), "WKWebView"),
    (re.compile(r"\bUIWebView\b"), "UIWebView"),
    (re.compile(r"\bSFSafariViewController\b"), "SFSafariViewController"),
    (re.compile(r"\bsocket\s*\(\s*AF_INET"), "POSIX AF_INET socket"),
]

FORBIDDEN_PLIST_KEYS = {
    "NSAppTransportSecurity",
    "NSAllowsArbitraryLoads",
    "NSBonjourServices",
    "NSLocalNetworkUsageDescription",
}

FORBIDDEN_ENTITLEMENT_KEYS = {
    "com.apple.security.network.client",
    "com.apple.security.network.server",
    "com.apple.developer.networking.wifi-info",
    "com.apple.developer.networking.multicast",
    "aps-environment",
}

FORBIDDEN_MACHO_SYMBOLS = (
    "NSURLSession",
    "NSURLConnection",
    "nw_connection_",
    "CFSocketCreate",
    "CFHTTPMessage",
)

SCOPED_AUDIO_WEBVIEW_REL = Path("Sources/MigalaUI/KeyboardWebAudioCapture.swift")


def strip_comments(source: str) -> str:
    # Remove block comments and single-line comments so explanatory privacy doc comments don't false-trigger.
    without_block = re.sub(r"/\*.*?\*/", "", source, flags=re.DOTALL)
    lines = []
    for line in without_block.splitlines():
        stripped = re.sub(r"//.*$", "", line)
        lines.append(stripped)
    return "\n".join(lines)


def audit_source_file(path: Path, is_scoped_audio_webview: bool = False) -> list[str]:
    errors: list[str] = []
    raw = path.read_text(encoding="utf-8")
    code = strip_comments(raw)
    for pattern, description in FORBIDDEN_SOURCE_PATTERNS:
        if is_scoped_audio_webview and description in {"import WebKit", "WKWebView"}:
            continue
        if pattern.search(code):
            errors.append(f"{path}: forbidden network/web API `{description}`")

    if is_scoped_audio_webview:
        if ".nonPersistent()" not in code:
            errors.append(f"{path}: KeyboardWebAudioCapture must enforce `.nonPersistent()` data store")
        if '"url-filter":".*"' not in code.replace(" ", "") or '"type":"block"' not in code.replace(" ", ""):
            errors.append(f"{path}: KeyboardWebAudioCapture must enforce WKContentRuleList block-all rule")
        if "decisionHandler(.cancel)" not in code:
            errors.append(f"{path}: KeyboardWebAudioCapture must enforce `decisionHandler(.cancel)` navigation guard")

    if "SFSpeechAudioBufferRecognitionRequest" in code:
        if not re.search(r"\.requiresOnDeviceRecognition\s*=\s*true\b", code):
            errors.append(
                f"{path}: SFSpeechAudioBufferRecognitionRequest must set `.requiresOnDeviceRecognition = true`"
            )
    return errors


def audit_plist_file(path: Path) -> list[str]:
    errors: list[str] = []
    with path.open("rb") as fp:
        data = plistlib.load(fp)
    if not isinstance(data, dict):
        return errors

    is_entitlements = path.suffix == ".entitlements"
    for key in data.keys():
        if key in FORBIDDEN_PLIST_KEYS:
            errors.append(f"{path}: forbidden plist network key `{key}`")
        if is_entitlements and key in FORBIDDEN_ENTITLEMENT_KEYS and data[key]:
            errors.append(f"{path}: forbidden network/push entitlement `{key}`")

    if key_bg := data.get("UIBackgroundModes"):
        if isinstance(key_bg, list):
            for mode in key_bg:
                if mode in {"fetch", "remote-notification", "voip"}:
                    errors.append(f"{path}: forbidden network background mode `{mode}`")
    return errors


def audit_macho_binary(path: Path) -> list[str]:
    proc = subprocess.run(
        ["nm", "-u", str(path)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return [f"{path}: nm failed: {proc.stderr.strip()}"]
    errors: list[str] = []
    is_widget = "VoiceWidgetExtension" in path.name
    for line in proc.stdout.splitlines():
        for token in FORBIDDEN_MACHO_SYMBOLS:
            if token in line:
                errors.append(f"{path}: binary imports forbidden symbol `{line.strip()}`")
        if is_widget and "WKWebView" in line:
            errors.append(f"{path}: widget binary must not import WKWebView (`{line.strip()}`)")
    return errors


def verify_tree(root: Path, binaries: list[Path] | None = None) -> tuple[int, int, list[str]]:
    errors: list[str] = []
    source_files: list[Path] = []
    plist_files: list[Path] = []

    if root.is_file():
        if root.suffix in {".swift", ".m", ".mm", ".c", ".cpp"}:
            source_files.append(root)
        elif root.suffix in {".plist", ".entitlements", ".xcprivacy"}:
            plist_files.append(root)
    else:
        for p in sorted(root.rglob("*")):
            if not p.is_file():
                continue
            rel_parts = p.relative_to(root).parts
            if any(part.startswith(".") or part in {"third-party", "Tests", "CSherpaOnnx"} for part in rel_parts):
                continue
            if p.suffix in {".swift", ".m", ".mm", ".c", ".cpp"}:
                source_files.append(p)
            elif p.suffix in {".plist", ".entitlements", ".xcprivacy"} and "xcodeproj" not in rel_parts:
                plist_files.append(p)

    for src in source_files:
        is_scoped = src.as_posix().endswith(SCOPED_AUDIO_WEBVIEW_REL.as_posix())
        errors.extend(audit_source_file(src, is_scoped_audio_webview=is_scoped))
    for pl in plist_files:
        errors.extend(audit_plist_file(pl))
    for binary in binaries or []:
        errors.extend(audit_macho_binary(binary))

    return len(source_files), len(plist_files), errors


def main() -> None:
    parser = argparse.ArgumentParser(description="Verify zero networking APIs in platforms/ios")
    parser.add_argument("root", nargs="?", type=Path, default=Path("platforms/ios"))
    parser.add_argument("--binary", action="append", type=Path, default=[], help="Optional Mach-O binary to audit with nm -u")
    args = parser.parse_args()

    if not args.root.exists():
        parser.error(f"{args.root} does not exist")

    src_count, plist_count, errors = verify_tree(args.root, args.binary)
    if errors:
        sys.exit("\n".join(errors))
    if src_count == 0:
        sys.exit(f"No source files found under {args.root}")

    print(
        f"Zero network APIs verified across {src_count} iOS source files, "
        f"{plist_count} plists/entitlements, and {len(args.binary)} binaries"
    )


if __name__ == "__main__":
    main()
