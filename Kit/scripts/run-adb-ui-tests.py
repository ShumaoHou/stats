#!/usr/bin/env python3
"""Run real ADB panel AppKit tests with macOS Command Line Tools (no Xcode/device required).

The production ADBStatusItem.swift is compiled unchanged except for its `import Kit`;
a tiny shim supplies the two Kit symbols it uses. Copy actions target a named test
pasteboard, never the user's clipboard.
"""
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="stats-adb-panel-tests-") as directory:
        build = Path(directory)
        contents = build / "ADBPanelTests.app/Contents"
        binary = contents / "MacOS/ADBPanelTests"
        binary.parent.mkdir(parents=True)

        source = (ROOT / "Stats/Views/ADBStatusItem.swift").read_text()
        if source.count("import Kit\n") != 1:
            raise RuntimeError("Expected exactly one Kit import in ADBStatusItem.swift")
        (build / "ADBStatusItemUnderTest.swift").write_text(source.replace("import Kit\n", ""))
        (build / "KitShim.swift").write_text("""
import Cocoa

func localizedString(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

extension Notification.Name {
    static let toggleSettings = Notification.Name("toggleSettings")
}
""")
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "dev.stats.adb-panel-tests",
            "CFBundleExecutable": binary.name,
            "CFBundlePackageType": "APPL",
            "CFBundleDevelopmentRegion": "en",
            "CFBundleLocalizations": ["en", "zh-Hans", "zh-Hant"],
            "LSUIElement": True,
        }))
        for language in ("en", "zh-Hans", "zh-Hant"):
            resource = Path(f"{language}.lproj/ADB.strings")
            destination = contents / "Resources" / resource
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / "Stats/Supporting Files" / resource, destination)

        subprocess.run([
            "xcrun", "swiftc", "-swift-version", "5",
            "-module-cache-path", str(build / "cache"),
            str(ROOT / "Stats/ADBClient.swift"),
            str(ROOT / "Stats/ADBDeviceHistory.swift"),
            str(ROOT / "Stats/ADBMonitor.swift"),
            str(build / "ADBStatusItemUnderTest.swift"),
            str(ROOT / "Stats/Views/ADBHistoryPanel.swift"),
            str(build / "KitShim.swift"),
            str(ROOT / "Tests/ADBPanelTests.swift"),
            "-o", str(binary),
        ], check=True, timeout=120)
        for language in ("en", "zh-Hans", "zh-Hant"):
            subprocess.run([str(binary), "-AppleLanguages", f"({language})"],
                           check=True, env=dict(os.environ), timeout=30)


if __name__ == "__main__":
    run()
