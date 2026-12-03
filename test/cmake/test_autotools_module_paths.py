#!/usr/bin/env python3
# Copyright (C) 2026 Qore Technologies, s.r.o.
# SPDX-License-Identifier: MIT
"""Exercise the actual configure module-directory comparison expressions."""
from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest


class ModuleDirectoryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        source = (Path(__file__).resolve().parents[2] / 'configure.ac').read_text()
        cls.conditions = {}
        for variable in ('libdir', 'userlibdir'):
            match = re.search(r'^\s*if (test [^\n]*' + variable +
                              r'[^\n]*qlibdir[^\n]*); then\n\s*AC_MSG_WARN', source, re.M)
            if not match:
                raise AssertionError('Missing directory comparison: ' + variable)
            cls.conditions[variable] = match[1]

    def compare(self, proposed, installed, different):
        for variable, condition in self.conditions.items():
            with self.subTest(variable=variable, proposed=proposed, installed=installed):
                result = subprocess.run(
                    ['sh', '-eu', '-c', 'if ' + condition +
                     '; then printf different; else printf same; fi'],
                    env={**os.environ, variable: proposed, 'qlibdir': installed},
                    text=True, capture_output=True, check=True)
                self.assertEqual(result.stderr, '')
                self.assertEqual(result.stdout, 'different' if different else 'same')

    def test_actual_directory_with_optional_trailing_separator(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary) / 'qore modules'
            directory.mkdir()
            for left in ('', '/'):
                for right in ('', '/'):
                    a, b = str(directory) + left, str(directory) + right
                    self.assertTrue(os.path.samefile(a, b))
                    self.compare(a, b, False)

    def test_different_existing_directories_still_warn(self):
        with tempfile.TemporaryDirectory() as temporary:
            first, second = Path(temporary) / 'first', Path(temporary) / 'second'
            first.mkdir()
            second.mkdir()
            self.assertFalse(first.samefile(second))
            for left in ('', '/'):
                for right in ('', '/'):
                    self.compare(str(first) + left, str(second) + right, True)

    def test_root_directory_remains_equal(self):
        self.compare('/', '/', False)
        self.compare('/', '/usr/', True)

    def test_shell_metacharacters_remain_literal(self):
        with tempfile.TemporaryDirectory() as temporary:
            marker = Path(temporary) / 'UNEXPECTED'
            directory = str(Path(temporary) / 'modules; $(touch ') + str(marker) + ')'
            self.compare(directory, directory + '/', False)
            self.assertFalse(marker.exists())


if __name__ == '__main__':
    unittest.main()
