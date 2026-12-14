#!/usr/bin/env python3
"""Fail when a posix_spawn inherits the host's descriptors.

79edc01 set POSIX_SPAWN_CLOEXEC_DEFAULT and opened stdin from /dev/null
on both the command spawn and the supervisor spawn. A spawn without
those flags inherits the host stdin, another command's pipes, and
app-owned descriptors such as the config watcher.
"""

from __future__ import annotations

import sys
from pathlib import Path

REQUIRED = (
    Path("Sources/PinchosCore/CommandExecution.swift"),
    Path("Sources/PinchosCore/ProcessSessionSpawner.swift"),
)
FIX = (
    "set POSIX_SPAWN_CLOEXEC_DEFAULT in posix_spawnattr_setflags and "
    'open stdin with posix_spawn_file_actions_addopen from "/dev/null", '
    "as CommandExecution and ProcessSessionSpawner do. Without that, the "
    "spawned process inherits the host's descriptors."
)


def check_tree(root: Path) -> list[str]:
    sources = root / "Sources"
    if not sources.is_dir():
        return ["Sources: missing."]
    spawn_files = [
        path
        for path in sorted(sources.rglob("*.swift"))
        if "posix_spawn(" in path.read_text()
    ]
    errors: list[str] = []
    present = {path.relative_to(root) for path in spawn_files}
    for required in REQUIRED:
        if required not in present and not (root / required).is_file():
            errors.append(f"{required}: missing. {FIX}")
        elif required not in present:
            errors.append(f"{required}: posix_spawn( is missing. {FIX}")
    for path in spawn_files:
        errors.extend(_check_file(path.relative_to(root), path.read_text()))
    return errors


def _check_file(relative: Path, text: str) -> list[str]:
    errors: list[str] = []
    if "POSIX_SPAWN_CLOEXEC_DEFAULT" not in text:
        errors.append(f"{relative}: missing POSIX_SPAWN_CLOEXEC_DEFAULT. {FIX}")
    if not _opens_stdin_from_dev_null(text):
        errors.append(f"{relative}: stdin is not opened from /dev/null. {FIX}")
    return errors


def _opens_stdin_from_dev_null(text: str) -> bool:
    for line in text.splitlines():
        if line.lstrip().startswith("//") or line.lstrip().startswith("///"):
            continue
        if (
            "posix_spawn_file_actions_addopen" in line
            and "STDIN_FILENO" in line
            and '"/dev/null"' in line
        ):
            return True
    return False


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = check_tree(root)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print("spawn isolation check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
