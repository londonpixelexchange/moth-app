#!/usr/bin/env python3
"""Check terminal clients' privacy prompts without requesting device access."""
import plistlib
import sys
from pathlib import Path


# Keep the macOS 13 EventKit keys alongside the newer access levels.
RESOURCES = (
    "AppleEvents", "AppleMusic", "AudioCapture", "BluetoothAlways",
    "Calendars", "CalendarsFullAccess", "CalendarsWriteOnlyAccess",
    "Camera", "Contacts", "LocalNetwork", "Location", "Microphone", "Motion",
    "PhotoLibrary", "PhotoLibraryAdd", "Reminders", "RemindersFullAccess",
    "SpeechRecognition", "SystemAdministration",
)


def check(path):
    info = plistlib.loads(path.read_bytes())
    for resource in RESOURCES:
        key = f"NS{resource}UsageDescription"
        value = info.get(key)
        if not isinstance(value, str) or not value.strip():
            raise SystemExit(f"{path} is missing a nonempty string for {key}")


if __name__ == "__main__":
    check(Path(__file__).resolve().parents[1] / "Moth/Info.plist")
    check(Path(sys.argv[1]) / "Contents/Info.plist")
