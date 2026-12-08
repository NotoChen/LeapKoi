"""Read the application version from the same plist used by the macOS bundle."""
from __future__ import annotations

from pathlib import Path
import plistlib


def application_version() -> str:
    source = Path(__file__).resolve()
    candidates: list[Path] = []
    if len(source.parents) > 2:
        candidates.append(source.parents[2] / "Info.plist")
    if len(source.parents) > 1:
        candidates.append(source.parents[1] / "Resources/Info.plist")
    for path in candidates:
        if path.is_file():
            try:
                with path.open("rb") as handle:
                    payload = plistlib.load(handle)
                if isinstance(payload, dict):
                    version = payload.get("CFBundleShortVersionString")
                    if isinstance(version, str) and version.strip():
                        return version.strip()
            except (OSError, plistlib.InvalidFileException, ValueError):
                continue
    return "development"
