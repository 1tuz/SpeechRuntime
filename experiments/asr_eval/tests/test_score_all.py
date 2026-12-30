import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
DATASET = ROOT / "asr_eval/fixtures/smoke"


class ScoreAllTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.runs = Path(tmp.name)

    def score(self, *args):
        return subprocess.run(
            [sys.executable, ROOT / "runners/score_all.py", "--dataset", DATASET,
             "--run-dir", self.runs, *args],
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}, capture_output=True, text=True,
        )

    def test_empty_and_all_failed_runs_are_errors(self):
        for args in [(), ("--allow-partial",)]:
            self.assertNotEqual(self.score(*args).returncode, 0)
        (self.runs / "bad.tsv").write_text("missing\tbad\n", encoding="utf-8")
        for args in [(), ("--allow-partial",)]:
            result = self.score(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)

    def test_partial_summary_requires_opt_in(self):
        (self.runs / "ok.tsv").write_text("u03\ta\nu04\tb\nu05\tc\n", encoding="utf-8")
        complete = self.score()
        self.assertEqual(complete.returncode, 0, complete.stderr)
        (self.runs / "bad.tsv").write_text("missing\tbad\n", encoding="utf-8")
        strict = self.score()
        self.assertNotEqual(strict.returncode, 0)
        self.assertFalse(strict.stdout)
        partial = self.score("--allow-partial")
        self.assertEqual(partial.returncode, 0, partial.stderr)
        self.assertIn("bad", partial.stderr)
        self.assertEqual(list(json.loads(partial.stdout)), ["ok"])
