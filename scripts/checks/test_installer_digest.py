#!/usr/bin/env python3
"""The digest check fails on the installer that 79edc01 replaced."""

from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

from installer_digest import INSTALLER, RELEASE, check_tree

ROOT = Path(__file__).resolve().parents[2]

HISTORICAL = """\
info "Verifying SHA-256 checksum..."
( cd "$tmp_dir" && shasum -a 256 -c "$artifact.sha256" )
"""


class InstallerDigestTests(unittest.TestCase):
    def test_current_tree_passes(self) -> None:
        self.assertEqual(check_tree(ROOT), [])

    def test_reverting_to_shasum_c_fails(self) -> None:
        with self._copy() as root:
            path = root / INSTALLER
            text = path.read_text()
            start = text.index('info "Verifying SHA-256 checksum..."')
            end = text.index('info "$artifact: OK"')
            path.write_text(text[:start] + HISTORICAL + text[end:])
            errors = check_tree(root)
        self.assertTrue(any("shasum -c" in error and "cmp -s" in error for error in errors))
        self.assertTrue(any(str(INSTALLER) in error and "must cmp -s" in error for error in errors))

    def test_release_task_shasum_c_fails(self) -> None:
        with self._copy() as root:
            path = root / RELEASE
            path.write_text(path.read_text() + '\nshasum -a 256 -c "$artifact.sha256"\n')
            errors = check_tree(root)
        self.assertTrue(any(str(RELEASE) in error and "shasum -c" in error for error in errors))

    def _copy(self):
        return _TreeCopy()


class _TreeCopy:
    def __enter__(self) -> Path:
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        for relative in (INSTALLER, RELEASE):
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, destination)
        return root

    def __exit__(self, *_) -> None:
        self._tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
