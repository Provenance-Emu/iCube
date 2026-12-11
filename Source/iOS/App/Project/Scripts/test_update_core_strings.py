#!/usr/bin/env python3
"""Unit tests for UpdateCoreStrings.py. Run: python3 -m unittest Project/Scripts/test_update_core_strings.py"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import UpdateCoreStrings as ucs  # noqa: E402


class PreservedLinesTests(unittest.TestCase):
    def test_keeps_blank_lines_and_comments_between_app_strings(self):
        existing = '"Po" = "Po";\n"A" = "A";\n\n// Group\n"B" = "B";\n'
        self.assertEqual(ucs.preserved_lines(existing, {"Po"}), ['"A" = "A";', '', '// Group', '"B" = "B";'])

    def test_layout_before_the_first_app_string_belongs_to_the_po_part(self):
        existing = '"Po" = "Po";\n\n"A" = "A";\n'
        self.assertEqual(ucs.preserved_lines(existing, {"Po"}), ['"A" = "A";'])

    def test_drops_trailing_blank_lines(self):
        self.assertEqual(ucs.preserved_lines('"A" = "A";\n\n\n', set()), ['"A" = "A";'])

    def test_a_key_the_po_provides_is_not_preserved(self):
        self.assertEqual(ucs.preserved_lines('"A" = "A";\n"Po" = "old";\n', {"Po"}), ['"A" = "A";'])


if __name__ == "__main__":
    unittest.main()
