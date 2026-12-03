#!/usr/bin/env python3
# Copyright (C) 2026 Qore Technologies, s.r.o.
# SPDX-License-Identifier: MIT
"""Check that native XML option helpers point to their original C++ source."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import unittest

DEBUG_OBJECT = None


class NativeSourceDebugTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        result = subprocess.run(
            ['readelf', '--debug-dump=decodedline', str(DEBUG_OBJECT)],
            text=True, capture_output=True, check=True,
            env={**os.environ, 'LC_ALL': 'C'})
        if result.stderr:
            raise AssertionError(result.stderr)
        if not re.search(r'MakeXmlOpts\.cpp', result.stdout):
            # the check needs DWARF line records, which only a build with -g (as the RPM build's %optflags) has
            raise AssertionError('%s has no debugging line information; build it with -g' % DEBUG_OBJECT)
        cls.lines = result.stdout

    def test_option_helpers_use_original_source_locations(self):
        locations = set(re.findall(r'^(/[^\n]*?/MakeXmlOpts\.cpp):$', self.lines, re.M))
        self.assertEqual(len(locations), 1, locations)
        self.assertTrue(next(iter(locations)).endswith('/src/MakeXmlOpts.cpp'), locations)
        self.assertNotIn('/build/MakeXmlOpts.cpp', self.lines)
        self.assertNotIn('MakeXmlOpts.qpp', self.lines)

    def test_line_records_cover_existing_source_lines(self):
        source = Path(__file__).resolve().parents[2] / 'src/MakeXmlOpts.cpp'
        count = len(source.read_text().splitlines())
        lines = [int(number) for number in re.findall(r'^MakeXmlOpts\.cpp\s+([0-9]+)\s+0x',
                                                     self.lines, re.M)]
        self.assertGreater(len(set(lines)), 3, lines)
        self.assertTrue(all(0 < number <= count for number in lines), lines)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--object-file', required=True, type=Path,
                        help='The MakeXmlOpts translation unit before RPM debug splitting')
    args, rest = parser.parse_known_args()
    DEBUG_OBJECT = args.object_file.resolve(strict=True)
    unittest.main(argv=[__file__, *rest])
