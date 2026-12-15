#!/usr/bin/env python3
"""The smoke check fails on the installer from before d5ab995."""

from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

from installer_smoke import INSTALLER, check_tree

ROOT = Path(__file__).resolve().parents[2]

STAGED_SMOKE = 'config_path="$("$staging_cli" config-path)" || fail "downloaded app failed its CLI smoke check."\n'
LATE_SMOKE = 'config_path="$("$cli" config-path)" || fail "installed app failed its CLI smoke check."\n'


class InstallerSmokeTests(unittest.TestCase):
    def test_current_tree_passes(self) -> None:
        self.assertEqual(check_tree(ROOT), [])

    def test_smoking_the_replaced_app_fails(self) -> None:
        with self._copy() as root:
            path = root / INSTALLER
            text = path.read_text().replace(STAGED_SMOKE, "")
            anchor = 'cli="$target/Contents/MacOS/pinchos"\n'
            self.assertIn(anchor, text)
            text = text.replace(anchor, anchor + LATE_SMOKE, 1)
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(errors)
        self.assertTrue(all("staging_cli" in error and 'mv "$target"' in error for error in errors))

    def test_deleting_the_existing_app_fails(self) -> None:
        with self._copy() as root:
            path = root / INSTALLER
            text = path.read_text().replace(
                'mv "$target" "$old" || fail "could not move existing $target aside."\n',
                'rm -rf "$target" || fail "could not replace existing $target."\n',
            )
            path.write_text(text)
            errors = check_tree(root)
        self.assertTrue(any('rm -rf' in error for error in errors))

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
