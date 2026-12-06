#!/usr/bin/env python3
"""Fail when the installer verifies a sidecar with shasum -c.

Before 79edc01, site/public/install.sh ran `shasum -a 256 -c` on the
downloaded sidecar. That checks whichever path the sidecar names. The
fix compares the sidecar bytes to the one line `shasum -a 256 <zip>`
prints, with cmp.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

INSTALLER = Path("site/public/install.sh")
RELEASE = Path("mise-tasks/release")
SHASUM_C = re.compile(r"\bshasum\b(?:\s+\S+)*\s+-c\b")

FIX = (
    "do not run shasum -c. It verifies whichever file the sidecar names. "
    "cmp -s the sidecar against the one line `shasum -a 256 <zip>` prints, "
    "then compare that digest to `shasum -a 256` of the zip."
)


def check_tree(root: Path) -> list[str]:
    errors: list[str] = []
    errors.extend(_shasum_c(root, INSTALLER))
    errors.extend(_shasum_c(root, RELEASE))
    errors.extend(_cmp_required(root))
    return errors


def _shasum_c(root: Path, relative: Path) -> list[str]:
    path = root / relative
    if not path.is_file():
        return [f"{relative}: missing."]
    errors: list[str] = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if SHASUM_C.search(line):
            errors.append(f"{relative}:{number}: {FIX}")
    return errors


def _cmp_required(root: Path) -> list[str]:
    path = root / INSTALLER
    if not path.is_file():
        return []
    text = path.read_text()
    if "cmp -s " in text and 'shasum -a 256 ' in text:
        return []
    return [
        f"{INSTALLER}: must cmp -s the sidecar against the one line "
        "`shasum -a 256 <zip>` prints. " + FIX
    ]


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = check_tree(root)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print("installer digest check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
