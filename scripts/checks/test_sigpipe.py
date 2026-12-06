#!/usr/bin/env python3
"""The SIGPIPE check fails when the committed fix is taken back."""

from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

from sigpipe import CALL, INSTALLER, SESSION, SPAWNER, check_tree

ROOT = Path(__file__).resolve().parents[2]


class SigpipeCheckTests(unittest.TestCase):
    def test_current_tree_passes(self) -> None:
        self.assertEqual(check_tree(ROOT), [])

    def test_reverting_the_control_pipe_flag_fails(self) -> None:
        # c7b77ff added setNoSignalOnBrokenPipe(control.write) after signal 13
        # killed swift test inside CommandExecutionTests.
        with self._copy() as root:
            path = root / SPAWNER
            text = path.read_text().replace(f"            try {CALL}\n", "")
            self.assertNotIn(CALL, text)
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any(CALL in error and "F_SETNOSIGPIPE" in error for error in errors))

    def test_empty_nosigpipe_function_fails(self) -> None:
        with self._copy() as root:
            path = root / SPAWNER
            text = path.read_text().replace("F_SETNOSIGPIPE", "F_GETFD")
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any("fcntl(fileDescriptor, F_SETNOSIGPIPE, 1)" in error for error in errors))

    def test_new_darwin_write_fails(self) -> None:
        with self._copy() as root:
            extra = root / "Sources" / "PinchosCore" / "ExtraWrite.swift"
            extra.write_text("let n = Darwin.write(fd, base, count)\n")
            errors = check_tree(root)
        self.assertTrue(any("ExtraWrite.swift:1" in error and "F_SETNOSIGPIPE" in error for error in errors))

    def test_installer_grep_q_fails(self) -> None:
        # 91c54f2 left the codesign pipeline on plain grep because grep -q
        # turns the writer's SIGPIPE into a pipefail failure.
        with self._copy() as root:
            path = root / INSTALLER
            text = path.read_text().replace(
                '| grep "Authority=Developer ID Application:"',
                '| grep -q "Authority=Developer ID Application:"',
            )
            self.assertIn("grep -q", text)
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any("grep -q" in error and "pipefail" in error for error in errors))

    def _copy(self):
        return _TreeCopy()


class _TreeCopy:
    def __enter__(self) -> Path:
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        for relative in (SPAWNER, SESSION, INSTALLER):
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, destination)
        return root

    def __exit__(self, *_) -> None:
        self._tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
