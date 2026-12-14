#!/usr/bin/env python3
"""The Gatekeeper check fails on the installer from before 91c54f2."""

from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

from installer_gatekeeper import INSTALLER, check_tree

ROOT = Path(__file__).resolve().parents[2]


class InstallerGatekeeperTests(unittest.TestCase):
    def test_current_tree_passes(self) -> None:
        self.assertEqual(check_tree(ROOT), [])

    def test_reverting_to_codesign_verify_alone_fails(self) -> None:
        with self._copy() as root:
            path = root / INSTALLER
            kept = []
            for line in path.read_text().splitlines(keepends=True):
                if "Authority=Developer ID Application:" in line or "spctl --assess" in line:
                    continue
                kept.append(line)
            path.write_text("".join(kept))
            errors = check_tree(root)
        self.assertTrue(any("Developer ID authority" in error and "spctl --assess" in error for error in errors))
        self.assertTrue(any("Gatekeeper assessment" in error for error in errors))

    def _copy(self):
        return _TreeCopy()


class _TreeCopy:
    def __enter__(self) -> Path:
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        destination = root / INSTALLER
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / INSTALLER, destination)
        return root

    def __exit__(self, *_) -> None:
        self._tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
