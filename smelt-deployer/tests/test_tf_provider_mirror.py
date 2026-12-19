"""Tests for tf_provider_mirror.py's guard_no_pin_shrink (SME-469): a non-empty
config whose filesystem_mirror include list cannot be parsed is refused, not
read as "nothing pinned"; the script's own shapes keep passing.

    python3 -I -m unittest discover -s smelt-deployer/tests -v
"""

import contextlib
import io
import os
import shutil
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import tf_provider_mirror  # noqa: E402

# Three github-hosted sources shaped like the real ones the script pins.
PINS = [
    "registry.terraform.io/cloudflare/cloudflare",
    "registry.terraform.io/gavinbunney/kubectl",
    "registry.terraform.io/ryanwholey/pihole",
]
HEADER = ("# written by smelt-deployer/tf_provider_mirror.py (SME-465); re-run "
          "the script, do not edit\n")


class GuardNoPinShrinkTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.config = os.path.join(self.tmp, "deploy.tfrc")
        self.mirror = os.path.join(self.tmp, "tf-mirror")

    # -- helpers --------------------------------------------------------

    def write(self, sources):
        """Build a config with the real writer; return its text."""
        tf_provider_mirror.write_tfrc(self.config, self.mirror, sources)
        return self.read()

    def put(self, text):
        with open(self.config, "w", encoding="utf-8") as f:
            f.write(text)

    def put_bytes(self, raw):
        with open(self.config, "wb") as f:
            f.write(raw)

    def read(self):
        with open(self.config, encoding="utf-8") as f:
            return f.read()

    def run_guard(self, keep, early):
        """The guard must exit 1; return its stderr text."""
        err = io.StringIO()
        with self.assertRaises(SystemExit) as cm, contextlib.redirect_stderr(err):
            tf_provider_mirror.guard_no_pin_shrink(self.config, keep, early=early)
        self.assertEqual(cm.exception.code, 1)
        return err.getvalue()

    def assert_passes(self, keep, early):
        """The guard must return quietly, writing nothing to stderr."""
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            tf_provider_mirror.guard_no_pin_shrink(self.config, keep, early=early)
        self.assertEqual(err.getvalue(), "")

    def assert_refused_unparseable(self, text):
        """Both guard calls refuse `text` with `cannot be parsed`, and the
        refused config is left byte-identical (the script never deletes)."""
        self.put(text)
        before = self.read()
        for early in (True, False):
            err = self.run_guard(PINS if early else [], early=early)
            self.assertIn("cannot be parsed", err, "early=%s: %s" % (early, err))
            self.assertIn("never deletes", err, "early=%s: %s" % (early, err))
        self.assertEqual(self.read(), before)

    # -- shapes that must pass (and did before the fix) -----------------

    def test_absent_config_passes_both_guard_calls(self):
        self.assert_passes(PINS, early=True)
        self.assert_passes([], early=False)

    def test_warm_rerun_with_a_keep_superset_of_pins_is_silent(self):
        self.write(PINS)
        self.assert_passes(PINS + ["registry.terraform.io/hashicorp/null"],
                           early=True)
        self.assert_passes(PINS, early=False)

    def test_a_dropped_pin_still_refuses_to_shrink(self):
        # The SME-465 refusal, message unchanged, at BOTH call sites
        # (round-1 nit: the late call's wording was pinned by no test).
        self.write(PINS)
        err = self.run_guard(PINS[:-1], early=True)
        self.assertIn("refusing to shrink", err)
        self.assertIn(PINS[-1], err)
        self.assertIn("no provider block", err)
        late = self.run_guard(PINS[:-1], early=False)
        self.assertIn("refusing to shrink", late)
        self.assertIn(PINS[-1], late)
        self.assertIn("not github-hosted", late)

    def test_the_scripts_own_direct_only_output_passes_both_calls(self):
        # write_tfrc's zero-pin output, re-read warm (early) and late with
        # keep=[]: the one legitimate non-empty config with no include list.
        self.write([])
        self.assert_passes(PINS, early=True)
        self.assert_passes([], early=False)

    def test_empty_and_whitespace_only_configs_pass(self):
        # The ticket scopes the guard to a non-empty config (PM decision).
        for text in ("", "   \n\t\n"):
            self.put(text)
            self.assert_passes(PINS, early=True)
            self.assert_passes([], early=False)

    def test_direct_only_shape_with_blank_and_comment_lines_passes(self):
        # The shape check normalizes whitespace and strips # comments.
        self.put(HEADER + "\n# a comment\nprovider_installation {\n\n"
                          "  direct {}\n\n}\n")
        self.assert_passes(PINS, early=True)
        self.assert_passes([], early=False)

    # -- tampered shapes that must refuse (the SME-469 red set) ---------

    def test_truncated_at_include_fails_cannot_be_parsed(self):
        text = self.write(PINS)
        cut = text.index("include = [") + len("include = [")
        self.assert_refused_unparseable(text[:cut])

    def test_eaten_include_keyword_with_pins_listed_fails_cannot_be_parsed(self):
        # The reviewer's shape: pins still listed, keyword unparseable.
        tampered = self.write(PINS).replace("include = [", "includeX = [", 1)
        self.assertIn("includeX = [", tampered)
        self.assert_refused_unparseable(tampered)

    def test_comment_only_residue_fails_cannot_be_parsed(self):
        self.assert_refused_unparseable(HEADER)

    def test_garbage_text_fails_cannot_be_parsed(self):
        self.assert_refused_unparseable("hello\n")

    def test_single_quoted_include_list_fails_cannot_be_parsed(self):
        # Round-1 Low 1: single-quoted strings are valid HCL native syntax;
        # a non-empty list that yields no double-quoted pin is as unreadable
        # as a missing one, and zero extracted pins must never read as zero
        # pinned. Red until matched-but-empty also refuses.
        self.assert_refused_unparseable(self.write(PINS).replace('"', "'"))

    def test_mixed_quote_list_guards_the_readable_half_and_records_the_gap(self):
        # Round-1 Low 1, residual scope per the reviewer's measured one-liner
        # (the stricter variant was rejected: it re-words the documented
        # `]`-eaten shrink measurement). Single-quoted entries stay invisible
        # to the extractor — but the double-quoted half still guards a shrink:
        text = self.write(PINS)
        for pin in PINS[1:]:
            text = text.replace('"%s"' % pin, "'%s'" % pin)
        self.put(text)
        err = self.run_guard([], early=False)
        self.assertIn("refusing to shrink", err)
        self.assertIn(PINS[0], err)
        # ...and a keep covering only the visible half passes, silently
        # dropping the single-quoted pins: the recorded residual (self-heals
        # on the next clean rewrite; deploy-setup.sh's count check is the
        # rc-0 backstop). A stricter extractor reddens this line on purpose.
        self.assert_passes([PINS[0]], early=True)

    def test_non_utf8_config_fails_clean_with_the_house_error(self):
        # Round-1 Low 2 (pre-existing on master): UnicodeDecodeError is a
        # ValueError, so it escaped the guard's except OSError as a raw
        # traceback — rc 1 and file intact either way (fails safe), but
        # every other read in this script reports through the house ERROR.
        junk = b"\xff\xfe# written by \x80 not utf-8\n"
        self.put_bytes(junk)
        err = self.run_guard(PINS, early=True)
        self.assertIn("cannot read", err)
        self.assertIn("codec can't decode", err)
        with open(self.config, "rb") as f:
            self.assertEqual(f.read(), junk)   # refused, never touched


if __name__ == "__main__":
    unittest.main()
