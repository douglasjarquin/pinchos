#!/usr/bin/env python3
"""Fail when the installer replaces Pinchos before the smoke check.

Before d5ab995, site/public/install.sh moved the existing app aside and
ran config-path on the replacement. A failed smoke left no working
Pinchos. The fix runs `$staging_cli config-path` before `mv "$target"`.
config-path reads HOME and XDG_CONFIG_HOME, so the staged path is enough.
"""

from __future__ import annotations

import sys
from pathlib import Path

INSTALLER = Path("site/public/install.sh")
FIX = (
    'run `"$staging_cli" config-path` before `mv "$target"`. '
    "config-path reads HOME and XDG_CONFIG_HOME, not the final install "
    "path. A smoke of the replaced app runs too late: failure has already "
    "removed the previous Pinchos. Do not `rm -rf` the existing app."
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
    errors: list[str] = []
    for number, line in code:
        if 'rm -rf "$target"' in line:
            errors.append(f"{INSTALLER}:{number}: {FIX}")
    replace_at = next((number for number, line in code if 'mv "$target"' in line), None)
    smoke_at = next(
        (number for number, line in code if "staging_cli" in line and "config-path" in line),
        None,
    )
    if smoke_at is None or replace_at is None or smoke_at > replace_at:
        where = f"{INSTALLER}:{smoke_at}" if smoke_at else str(INSTALLER)
        errors.append(f"{where}: {FIX}")
    return errors


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = check_tree(root)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print("installer smoke check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
