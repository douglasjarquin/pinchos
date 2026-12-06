#!/usr/bin/env python3
"""Fail when a raw pipe write can deliver SIGPIPE to this process.

The host died in CI with signal 13 because SupervisorProcessSession.send
wrote the control pipe after the supervisor was already dead. The fix is
F_SETNOSIGPIPE on that write end at creation. install.sh had the same
failure mode on a codesign | grep -q pipeline under pipefail.
"""

from __future__ import annotations

import sys
from pathlib import Path

SPAWNER = Path("Sources/PinchosCore/ProcessSessionSpawner.swift")
SESSION = Path("Sources/PinchosCore/ProcessSession.swift")
INSTALLER = Path("site/public/install.sh")
CALL = "setNoSignalOnBrokenPipe(control.write)"


def check_tree(root: Path) -> list[str]:
    errors: list[str] = []
    errors.extend(_control_pipe(root))
    errors.extend(_raw_writes(root))
    errors.extend(_installer_grep(root))
    return errors


def _control_pipe(root: Path) -> list[str]:
    path = root / SPAWNER
    if not path.is_file():
        return [f"{SPAWNER}: missing. The supervisor control pipe is created here."]
    text = path.read_text()
    errors: list[str] = []
    if CALL not in text:
        errors.append(
            f"{SPAWNER}: call {CALL} on the control pipe write end before "
            "SupervisorProcessSession.send can write it. Without "
            "F_SETNOSIGPIPE, a dead supervisor delivers SIGPIPE and kills "
            "the host process (signal 13)."
        )
    if "F_SETNOSIGPIPE" not in text:
        errors.append(
            f"{SPAWNER}: setNoSignalOnBrokenPipe must call "
            "fcntl(fileDescriptor, F_SETNOSIGPIPE, 1). A write on a pipe "
            "this process does not own needs that flag, or MSG_NOSIGNAL "
            "for a socket."
        )
    return errors


def _raw_writes(root: Path) -> list[str]:
    sources = root / "Sources"
    if not sources.is_dir():
        return ["Sources: missing. Darwin.write checks apply to this tree."]
    errors: list[str] = []
    session = root / SESSION
    if not session.is_file() or "Darwin.write(" not in session.read_text():
        errors.append(
            f"{SESSION}: SupervisorProcessSession.send must be the only "
            "Darwin.write, and it must write the descriptor "
            "setNoSignalOnBrokenPipe already marked."
        )
    for path in sorted(sources.rglob("*.swift")):
        if path == session:
            continue
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if "Darwin.write(" in line:
                rel = path.relative_to(root)
                errors.append(
                    f"{rel}:{number}: raw Darwin.write belongs in "
                    f"{SESSION} on a descriptor already passed to "
                    "setNoSignalOnBrokenPipe. A new write needs "
                    "F_SETNOSIGPIPE at creation, or MSG_NOSIGNAL for a "
                    "socket. Otherwise SIGPIPE kills the host process."
                )
    return errors


def _installer_grep(root: Path) -> list[str]:
    path = root / INSTALLER
    if not path.is_file():
        return [f"{INSTALLER}: missing."]
    errors: list[str] = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if "grep -q" in line:
            errors.append(
                f"{INSTALLER}:{number}: do not use grep -q. It exits on "
                "the first match, and under pipefail the writer's SIGPIPE "
                "fails the script. Use grep without -q so it reads all "
                "input."
            )
    return errors


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = check_tree(root)
    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 1
    print("sigpipe check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
