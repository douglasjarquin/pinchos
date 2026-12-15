#!/usr/bin/env python3
"""Fail when the installer trusts codesign --verify by itself.

Before 91c54f2, site/public/install.sh verified the zip with
`codesign --verify` and then installed it. That accepts an ad hoc
signature. curl does not set com.apple.quarantine, so Gatekeeper does
not assess the app at first launch. The fix requires
Authority=Developer ID Application: and runs spctl --assess on the
extracted app before anything is staged.
"""

from __future__ import annotations

import sys
from pathlib import Path

INSTALLER = Path("site/public/install.sh")
AUTHORITY = "Authority=Developer ID Application:"
SPCTL = "spctl --assess"
FIX = (
    "codesign --verify alone accepts an ad hoc signature, and curl does "
    "not set com.apple.quarantine, so Gatekeeper will not assess the app "
    "at first launch. On the extracted app, before it is staged, grep "
    f"codesign -dvv for {AUTHORITY} and run `{SPCTL} --type execute`."
)


def check_tree(root: Path) -> list[str]:
    path = root / INSTALLER
    if not path.is_file():
        return [f"{INSTALLER}: missing."]
    code = [
        (number, line)
        for number, line in enumerate(path.read_text().splitlines(), 1)
        if line.strip() and not line.lstrip().startswith("#")
    ]
    stage = next((number for number, line in code if 'ditto "$app_src"' in line), None)
    errors: list[str] = []
    for label, needle in (("Developer ID authority", AUTHORITY), ("Gatekeeper assessment", SPCTL)):
        hits = [number for number, line in code if needle in line]
        if not hits:
            errors.append(f"{INSTALLER}: missing {label}. {FIX}")
            continue
        if stage is not None and hits[0] > stage:
            errors.append(
                f"{INSTALLER}:{hits[0]}: {label} runs after the app is staged. {FIX}"
            )
    return errors


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = check_tree(root)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print("installer gatekeeper check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
