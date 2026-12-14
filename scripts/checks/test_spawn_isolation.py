#!/usr/bin/env python3
"""The spawn check fails when 79edc01's descriptor isolation is removed."""

from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

from spawn_isolation import REQUIRED, check_tree

ROOT = Path(__file__).resolve().parents[2]


class SpawnIsolationTests(unittest.TestCase):
    def test_current_tree_passes(self) -> None:
        self.assertEqual(check_tree(ROOT), [])

    def test_dropping_cloexec_fails(self) -> None:
        with self._copy() as root:
            path = root / REQUIRED[0]
            text = path.read_text().replace("POSIX_SPAWN_CLOEXEC_DEFAULT", "0")
            self.assertNotIn("POSIX_SPAWN_CLOEXEC_DEFAULT", text)
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any("CommandExecution.swift" in error and "POSIX_SPAWN_CLOEXEC_DEFAULT" in error for error in errors))

    def test_dropping_dev_null_stdin_fails(self) -> None:
        with self._copy() as root:
            path = root / REQUIRED[1]
            text = path.read_text().replace('"/dev/null"', '"/dev/zero"')
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any("ProcessSessionSpawner.swift" in error and "/dev/null" in error for error in errors))

    def test_new_spawn_without_isolation_fails(self) -> None:
        with self._copy() as root:
            extra = root / "Sources" / "PinchosCore" / "ExtraSpawn.swift"
            extra.write_text("let pid = posix_spawn(&pid, path, nil, nil, argv, envp)\n")
            errors = check_tree(root)
        self.assertTrue(any("ExtraSpawn.swift" in error and "POSIX_SPAWN_CLOEXEC_DEFAULT" in error for error in errors))
        self.assertTrue(any("ExtraSpawn.swift" in error and "/dev/null" in error for error in errors))

    def _copy(self):
        return _TreeCopy()


class _TreeCopy:
    def __enter__(self) -> Path:
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        for relative in REQUIRED:
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, destination)
        return root

    def __exit__(self, *_) -> None:
        self._tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
