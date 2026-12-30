"""Offline unit tests for the pure helpers of runtime_eval.soak.

No daemon is started and no model is loaded: percentile math, RSS and
`phys_footprint` parsing, WAV slicing/wrapping, and the assertion collector
are checked against tiny fixed inputs. Network-bearing scenarios are out of
scope here.

Run from experiments/:
    python3 -m unittest runtime_eval.tests.test_soak
"""

from __future__ import annotations

import os
import sys
import threading
import unittest
from unittest.mock import Mock, patch

HERE = os.path.dirname(os.path.abspath(__file__))
RUNTIME_EVAL_DIR = os.path.dirname(HERE)
EXPERIMENTS_DIR = os.path.dirname(RUNTIME_EVAL_DIR)
for path in (EXPERIMENTS_DIR, RUNTIME_EVAL_DIR):
    if path not in sys.path:
        sys.path.insert(0, path)

from runtime_eval import soak  # noqa: E402


class PercentileTests(unittest.TestCase):
    def test_empty_and_single(self):
        self.assertIsNone(soak.percentile([], 50))
        self.assertEqual(soak.percentile([7], 50), 7)
        self.assertEqual(soak.percentile([7], 0), 7)
        self.assertEqual(soak.percentile([7], 100), 7)

    def test_nearest_rank(self):
        values = list(range(1, 101))  # 1..100
        self.assertEqual(soak.percentile(values, 50), 50)
        self.assertEqual(soak.percentile(values, 95), 95)
        self.assertEqual(soak.percentile(values, 100), 100)
        self.assertEqual(soak.percentile(values, 0), 1)

    def test_small_samples(self):
        self.assertEqual(soak.percentile([10, 20, 30, 40], 50), 20)
        self.assertEqual(soak.percentile([10, 20, 30, 40], 95), 40)
        self.assertEqual(soak.percentile([5, 1, 3], 50), 3)

    def test_rejects_out_of_range(self):
        with self.assertRaises(ValueError):
            soak.percentile([1, 2, 3], -1)
        with self.assertRaises(ValueError):
            soak.percentile([1, 2, 3], 101)

    def test_stats_shape(self):
        stats = soak.percentile_stats([100, 200, 300, 400])
        self.assertEqual(stats["n"], 4)
        self.assertEqual(stats["mean"], 250.0)
        self.assertEqual(stats["p50"], 200)
        self.assertEqual(stats["p95"], 400)
        empty = soak.percentile_stats([])
        self.assertEqual(empty, {"n": 0, "mean": None, "p50": None, "p95": None})


class RssParsingTests(unittest.TestCase):
    def test_ps_output(self):
        self.assertEqual(soak.parse_rss_kib("  46512 \n"), 46512)
        self.assertEqual(soak.parse_rss_kib("46512"), 46512)

    def test_gone_process(self):
        self.assertIsNone(soak.parse_rss_kib(""))
        self.assertIsNone(soak.parse_rss_kib("\n\n"))

    def test_rejects_garbage(self):
        with self.assertRaises(ValueError):
            soak.parse_rss_kib("not-a-number")

    def test_footprint_plain_form(self):
        out = "phys_footprint:  22020096\nsomething: 1\n"
        self.assertEqual(soak.parse_footprint_bytes(out), 22020096)

    def test_footprint_json_form(self):
        out = '{\n  "phys_footprint": 3145728,\n  "rss": 1\n}'
        self.assertEqual(soak.parse_footprint_bytes(out), 3145728)

    def test_footprint_missing_key(self):
        self.assertIsNone(soak.parse_footprint_bytes("rss: 123\n"))
        self.assertIsNone(soak.parse_footprint_bytes(""))
        self.assertIsNone(soak.parse_footprint_bytes("phys_footprint: n/a"))


class SliceTests(unittest.TestCase):
    def test_slice_within_bounds(self):
        samples = list(range(16000))  # 1 s
        # 250 ms window from 100 ms -> sample offsets [1600, 4000)
        self.assertEqual(soak.slice_samples(samples, 16000, 100, 250), samples[1600:4000])
        self.assertEqual(soak.slice_samples(samples, 16000, 0, 50), samples[:800])
        self.assertEqual(soak.slice_samples(samples, 16000, 950, 1050), samples[15200:])

    def test_slice_clamps(self):
        samples = [1.0, 2.0, 3.0]
        self.assertEqual(soak.slice_samples(samples, 16000, -100, 10_000), samples)
        self.assertEqual(soak.slice_samples(samples, 16000, 10_000, 20_000), [])

    def test_chunking(self):
        samples = list(range(3200))  # 200 ms at 16 kHz
        chunks = list(soak.chunk_samples(samples, 16000, 50))
        self.assertEqual(len(chunks), 4)
        self.assertEqual(chunks[0][0], 0)
        self.assertEqual(chunks[1][0], 50)
        self.assertEqual(len(chunks[0][1]), 800)
        self.assertEqual(chunks[-1][1], samples[2400:])

    def test_chunk_rejects_bad_step(self):
        with self.assertRaises(ValueError):
            list(soak.chunk_samples([1, 2, 3], 16000, 0))

    def test_wrap_slice_same_pass(self):
        samples = [1, 2, 3, 4]
        self.assertEqual(soak.wrap_slice(samples, 0, 3), [1, 2, 3])
        self.assertEqual(soak.wrap_slice(samples, 1, 4), [2, 3, 4])

    def test_wrap_slice_crosses_boundary(self):
        samples = [1, 2, 3, 4]
        self.assertEqual(soak.wrap_slice(samples, 2, 7), [3, 4, 1, 2, 3])
        self.assertEqual(soak.wrap_slice(samples, 4, 8), [1, 2, 3, 4])
        self.assertEqual(soak.wrap_slice(samples, 3, 9), [4, 1, 2, 3, 4, 1])

    def test_wrap_slice_edges(self):
        self.assertEqual(soak.wrap_slice([], 0, 10), [])
        self.assertEqual(soak.wrap_slice([1], 2, 5), [1, 1, 1])
        self.assertEqual(soak.wrap_slice([1, 2], 5, 5), [])
        self.assertEqual(soak.wrap_slice([1, 2], -1, 3), [])


class AssertionLogicTests(unittest.TestCase):
    def test_collects_pass_and_fail(self):
        check = soak.Assertions()
        self.assertTrue(check.check("ok_thing", 1 == 1, "yes"))
        self.assertFalse(check.check("bad_thing", False, "no"))
        self.assertTrue(check.check("truthy_string", "detail"))
        self.assertEqual(len(check.results), 3)
        by_name = {r["name"]: r for r in check.results}
        self.assertTrue(by_name["ok_thing"]["pass"])
        self.assertFalse(by_name["bad_thing"]["pass"])
        self.assertEqual(by_name["bad_thing"]["detail"], "no")
        self.assertFalse(check.all_passed)

    def test_all_passed(self):
        check = soak.Assertions()
        check.check("a", True, "1")
        check.check("b", [1], "non-empty")
        self.assertTrue(check.all_passed)

    def test_empty_never_passes(self):
        self.assertFalse(soak.Assertions().all_passed)

    def test_results_are_json_serialisable(self):
        import json

        check = soak.Assertions()
        check.check("a", True, "detail")
        check.check("b", False, None)
        json.dumps(check.results)


class GrowthAndStarvationTests(unittest.TestCase):
    def test_growth_ok_within_limit(self):
        samples = [
            {"worker": {"rss_kib": 100 * 1024}},
            {"worker": {"rss_kib": 150 * 1024}},
        ]
        self.assertTrue(soak._growth_ok(samples, "worker", "rss_kib", 100))
        self.assertFalse(soak._growth_ok(samples, "worker", "rss_kib", 10))

    def test_growth_unmeasurable_fails(self):
        self.assertFalse(soak._growth_ok([], "worker", "rss_kib", 1))
        self.assertFalse(
            soak._growth_ok([{"worker": {"rss_kib": None}}], "worker", "rss_kib", 1)
        )

    def test_no_starvation_wraps_verdict(self):
        stages = {"queue_ms": {"p95": 300, "n": 10}, "e2e_ms": {"p95": 700, "n": 10}}
        self.assertTrue(soak._no_starvation(stages, stages))
        bad = {"queue_ms": {"p95": 60_000, "n": 10}, "e2e_ms": {"p95": 61_000, "n": 10}}
        self.assertFalse(soak._no_starvation(bad, stages))
        # Missing data is never a PASS.
        self.assertIsNone(soak._no_starvation(stages, {"queue_ms": {"p95": None, "n": 0}, "e2e_ms": {"p95": None, "n": 0}}))


def _stage(p95, n=10, p50=None):
    return {"n": n, "mean": p95, "p50": p50 if p50 is not None else p95, "p95": p95}


class StarvationCriterionTests(unittest.TestCase):
    """queue/e2e-based starvation criterion (RESEARCH counterexample included)."""

    def test_research_counterexample_60s_queue_with_fast_asr_fails(self):
        # 60 s interactive queue/e2e p95 with fast ASR against a fast baseline:
        # the old asr_ms-only criterion could PASS this; it must FAIL now.
        baseline = {
            "asr_ms": _stage(150),
            "queue_ms": _stage(40),
            "e2e_ms": _stage(600),
        }
        interactive = {
            "asr_ms": _stage(200),       # fast ASR: old criterion passed
            "queue_ms": _stage(60_000),  # 60 s waiting in the queue
            "e2e_ms": _stage(60_500),    # 60 s end-to-end
        }
        verdict, detail = soak._starvation_verdict(interactive, baseline)
        self.assertEqual(verdict, "FAIL")
        self.assertIn("queue_ms", detail)
        self.assertIn("e2e_ms", detail)
        self.assertIs(soak._no_starvation(interactive, baseline), False)

    def test_identical_to_baseline_passes(self):
        stages = {"asr_ms": _stage(150), "queue_ms": _stage(40), "e2e_ms": _stage(600)}
        verdict, _ = soak._starvation_verdict(stages, stages)
        self.assertEqual(verdict, "PASS")

    def test_no_baseline_or_empty_stages_never_passes(self):
        stages = {"asr_ms": _stage(150), "queue_ms": _stage(40), "e2e_ms": _stage(600)}
        empty = {"queue_ms": {"n": 0, "mean": None, "p50": None, "p95": None},
                 "e2e_ms": {"n": 0, "mean": None, "p50": None, "p95": None}}
        for baseline in ({}, empty, {"queue_ms": {"n": 0, "mean": None, "p50": None, "p95": None},
                                      "e2e_ms": _stage(600)}):
            verdict, _ = soak._starvation_verdict(stages, baseline)
            self.assertIn(verdict, ("UNMEASURED", "FAIL"), msg=f"baseline={baseline}")
            self.assertNotEqual(verdict, "PASS")
            self.assertIsNone(soak._no_starvation(stages, baseline))
        # Missing interactive measurement also never passes.
        verdict, _ = soak._starvation_verdict(empty, stages)
        self.assertEqual(verdict, "UNMEASURED")
        self.assertIsNone(soak._no_starvation(empty, stages))

    def test_too_few_samples_never_passes(self):
        one_sample = {"queue_ms": _stage(40, n=1), "e2e_ms": _stage(600, n=1)}
        plenty = {"queue_ms": _stage(40), "e2e_ms": _stage(600)}
        for meas, base in ((one_sample, plenty), (plenty, one_sample)):
            verdict, _ = soak._starvation_verdict(meas, base)
            self.assertEqual(verdict, "UNMEASURED")
            self.assertIsNone(soak._no_starvation(meas, base))

    def test_one_stage_fails_overall_fails(self):
        baseline = {"queue_ms": _stage(40), "e2e_ms": _stage(600)}
        interactive = {"queue_ms": _stage(45), "e2e_ms": _stage(30_000)}
        verdict, detail = soak._starvation_verdict(interactive, baseline)
        self.assertEqual(verdict, "FAIL")
        self.assertIn("e2e_ms", detail)

    def test_unchanged_stage_passes_when_other_passes(self):
        baseline = {"queue_ms": _stage(40), "e2e_ms": _stage(600)}
        interactive = {"queue_ms": _stage(45), "e2e_ms": _stage(650)}
        verdict, _ = soak._starvation_verdict(interactive, baseline)
        self.assertEqual(verdict, "PASS")


class FinalsCompletenessTests(unittest.TestCase):
    @staticmethod
    def _feed(finals=1, ended=True, error=None):
        return {"ended": ended, "error": error, "finals": [{"utterance": i} for i in range(finals)]}

    def test_complete_matches_baseline_passes(self):
        results = {0: self._feed(3), 1: self._feed(2)}
        baseline = {0: 3, 1: 2}
        ok, detail = soak._finals_complete(results, baseline, 2)
        self.assertTrue(ok)
        self.assertIn("5", detail)

    def test_more_finals_than_baseline_passes(self):
        results = {0: self._feed(4), 1: self._feed(2)}
        self.assertTrue(soak._finals_complete(results, {0: 3, 1: 2}, 2)[0])

    def test_partial_finals_fails_with_counts(self):
        results = {0: self._feed(3), 1: self._feed(1)}
        ok, detail = soak._finals_complete(results, {0: 3, 1: 2}, 2)
        self.assertFalse(ok)
        self.assertIn("client 1", detail)
        self.assertIn("1 < baseline 2", detail)

    def test_stream_error_fails(self):
        results = {0: self._feed(3), 1: self._feed(2, ended=False, error="boom")}
        ok, detail = soak._finals_complete(results, {0: 3, 1: 2}, 2)
        self.assertFalse(ok)
        self.assertIn("error=boom", detail)

    def test_missing_client_fails(self):
        results = {0: self._feed(3)}
        ok, detail = soak._finals_complete(results, {0: 3, 1: 2}, 2)
        self.assertFalse(ok)
        self.assertIn("client 1: no result", detail)

    def test_no_baseline_still_requires_clean_streams(self):
        ok, _ = soak._finals_complete({0: self._feed(1)}, None, 1)
        self.assertTrue(ok)
        ok, detail = soak._finals_complete({0: self._feed(1, ended=False)}, None, 1)
        self.assertFalse(ok)


class EndReasonCountsTests(unittest.TestCase):
    def test_counts_all_known_reasons(self):
        finals = [
            {"end_reason": "silence"},
            {"end_reason": "silence"},
            {"end_reason": "max_utterance"},
            {"end_reason": "client_end"},
        ]
        self.assertEqual(
            soak._end_reason_counts(finals),
            {"silence": 2, "max_utterance": 1, "client_end": 1, "unknown": 0},
        )

    def test_missing_or_unrecognised_counts_as_unknown(self):
        finals = [{"text": "old run"}, {"end_reason": "silence"}, {"end_reason": "weird"}]
        counts = soak._end_reason_counts(finals)
        self.assertEqual(counts["unknown"], 2)
        self.assertEqual(counts["silence"], 1)

    def test_empty_finals(self):
        counts = soak._end_reason_counts([])
        self.assertEqual(counts, {"silence": 0, "max_utterance": 0, "client_end": 0, "unknown": 0})


class AssertionStatusTests(unittest.TestCase):
    def test_bool_callers_unchanged(self):
        check = soak.Assertions()
        self.assertTrue(check.check("ok", True, "yes"))
        self.assertFalse(check.check("bad", False, "no"))
        self.assertEqual(
            [r["status"] for r in check.results], ["PASS", "FAIL"]
        )
        self.assertEqual([r["pass"] for r in check.results], [True, False])

    def test_none_is_unmeasured_never_pass(self):
        check = soak.Assertions()
        check.check("missing", None, "no data")
        self.assertEqual(check.results[0]["status"], "UNMEASURED")
        self.assertFalse(check.results[0]["pass"])
        self.assertFalse(check.all_passed)

    def test_unmeasured_helper(self):
        check = soak.Assertions()
        check.unmeasured("no_starvation", "no baseline")
        self.assertEqual(check.results[0]["status"], "UNMEASURED")
        self.assertFalse(check.all_passed)

    def test_blocked_helper(self):
        check = soak.Assertions()
        check.blocked("model_load", "worker down")
        self.assertEqual(check.results[0]["status"], "BLOCKED")
        self.assertFalse(check.all_passed)

    def test_all_passed_requires_all_pass(self):
        check = soak.Assertions()
        check.check("a", True, "1")
        check.unmeasured("b", "no data")
        self.assertFalse(check.all_passed)

    def test_status_of_reads_old_artifacts(self):
        self.assertEqual(soak.status_of({"name": "x", "pass": True}), "PASS")
        self.assertEqual(soak.status_of({"name": "x", "pass": False}), "FAIL")
        self.assertEqual(soak.status_of({"name": "x", "pass": False, "status": "UNMEASURED"}), "UNMEASURED")
        self.assertEqual(soak.status_of({"name": "x", "pass": False, "status": "BLOCKED"}), "BLOCKED")

    def test_results_are_json_serialisable(self):
        import json

        check = soak.Assertions()
        check.check("a", True, "detail")
        check.unmeasured("b", None)
        check.blocked("c", None)
        json.dumps(check.results)


class StageStatsTests(unittest.TestCase):
    def test_stage_stats_over_finals(self):
        finals = [
            {"queue_ms": 10, "e2e_ms": 100, "asr_ms": 50},
            {"queue_ms": 30, "e2e_ms": 300, "asr_ms": 150},
        ]
        stats = soak._stage_stats(finals)
        self.assertEqual(stats["queue_ms"]["n"], 2)
        self.assertEqual(stats["e2e_ms"]["p95"], 300.0)
        self.assertEqual(stats["asr_ms"]["p50"], 50)

    def test_stage_stats_missing_fields(self):
        stats = soak._stage_stats([{"text": "no stages"}])
        self.assertEqual(stats["queue_ms"]["n"], 0)
        self.assertIsNone(stats["queue_ms"]["p95"])


class MulticlientTests(unittest.TestCase):
    def setUp(self):
        self.client = Mock()
        self.client.health.return_value = {"streams": 0}
        self.loaded = {"model": "demo", "loaded": True, "loading": False}
        self.unloaded = dict(self.loaded, loaded=False)
        self.client.models.side_effect = [
            {"models": [self.unloaded]}, {"models": [self.loaded]},
        ]
        self.client.load.return_value = {"result": {"loaded": "demo", "load_ms": 71}}
        self.check = soak.Assertions()

    def test_disconnect_is_reported_instead_of_losing_feeder_thread(self):
        client = soak.rc.RuntimeClient(token="test")
        with patch("urllib.request.urlopen", side_effect=ConnectionResetError()):
            with self.assertRaisesRegex(soak.rc.RuntimeError, "transport failure on /v1/streams/end"):
                client.end_stream("session")

    def test_failed_baseline_cannot_pass_as_a_zero_latency_comparison(self):
        args = soak.build_parser().parse_args([
            "multiclient", "--model", "demo", "--wav", "fake", "--clients", "2", "--batch",
        ])
        with patch.object(soak, "memory_sample", return_value={}), patch.object(
            soak, "run_feeder", side_effect=soak.rc.RuntimeError("disconnect")
        ):
            result = soak.scenario_multiclient(args, self.client, [0] * 16, 16000, self.check)
        self.assertFalse(self.check.all_passed)
        self.assertEqual(len(result["errors"]), 2)
        self.client.transcribe_wav.assert_not_called()

    def test_batch_and_two_feeders_must_overlap(self):
        # A serial implementation cannot pass either rendezvous.
        baseline = threading.Barrier(2, timeout=3)
        concurrent = threading.Barrier(3, timeout=3)
        sampler_ready = threading.Event()
        measurement_stop = None
        lock = threading.Lock()
        sessions = []
        priorities = []

        def sampler(client, memory, stop):
            nonlocal measurement_stop
            measurement_stop = stop
            sampler_ready.set()

        def open_stream(model, config):
            with lock:
                session = len(sessions)
                sessions.append(model)
            return str(session)

        def send_audio(stream, samples):
            (baseline if int(stream) < 2 else concurrent).wait()

        def events(stream, cursor, wait):
            if not wait:
                return {"events": []}
            return {"events": [
                {"event": "final", "data": {"queue_ms": 3, "asr_ms": 9, "last_voice_ms": 1}},
                {"event": "ended"},
            ]}

        def batch(audio, model, priority):
            concurrent.wait()
            # Keep one request in flight until both feeders drain, without sleeps.
            if not sampler_ready.wait(3) or not measurement_stop.wait(3):
                raise soak.rc.RuntimeError("measurement did not finish")
            priorities.append(priority)
            return {"asr_ms": 11}

        self.client.open_stream.side_effect = open_stream
        self.client.send_audio.side_effect = send_audio
        self.client.events.side_effect = events
        self.client.transcribe_wav.side_effect = batch
        args = soak.build_parser().parse_args([
            "multiclient", "--model", "demo", "--wav", "fake", "--clients", "2",
            "--batch", "--cold-start",
        ])
        with (
            patch.object(soak, "_wav_bytes", return_value=b"wav"),
            patch.object(soak, "_periodic_memory_sampler", side_effect=sampler),
            patch.object(soak, "memory_sample", side_effect=lambda _, label: {"label": label}),
        ):
            result = soak.scenario_multiclient(args, self.client, [0] * 16, 16000, self.check)
        self.assertTrue(self.check.all_passed, self.check.results)
        self.assertEqual(sessions, ["demo"] * 4)
        self.assertEqual(priorities, ["batch"])
        self.assertEqual(result["batch"]["count"], 1)
        self.assertEqual(result["interactive"]["queue_ms"]["p95"], 3)
        self.assertEqual(result["baseline"]["interactive"]["asr_ms"]["p50"], 9)
        self.assertEqual(result["batch"]["asr_ms"]["p95"], 11)
        self.assertEqual(result["load"]["worker_ms"], 71)
        self.assertGreaterEqual(result["load"]["wall_ms"], 0)
        self.assertEqual([s["label"] for s in result["memory"]],
                         ["before_load", "ready", "after_baseline", "end"])
        self.assertEqual(self.client.cancel_stream.call_count, 4)

    def test_resident_does_not_invent_load_time_or_force_unload(self):
        self.client.models.side_effect = None
        self.client.models.return_value = {"models": [self.loaded]}
        result = soak._measure_model_load(self.client, "demo", False, self.check)
        self.assertTrue(self.check.all_passed)
        self.assertIsNone(result["wall_ms"])
        self.assertIsNone(result["worker_ms"])
        soak._measure_model_load(self.client, "demo", True, self.check)
        self.assertEqual(self.check.results[-1]["status"], "BLOCKED")
        self.client.load.assert_not_called()
        self.client.unload.assert_not_called()

    def test_racing_cached_reply_does_not_confirm_cold_start(self):
        self.client.load.return_value = {"result": {"model": "demo", "cached": True}}
        result = soak._measure_model_load(self.client, "demo", True, self.check)
        self.assertFalse(self.check.all_passed)
        self.assertIsNone(result["worker_ms"])
        self.assertEqual(self.check.results[-1]["status"], "UNMEASURED")


class ArtifactTests(unittest.TestCase):
    def test_header_and_write(self):
        import json
        import tempfile

        header = soak.artifact_header(["soak", "cancel", "--wav", "x.wav"], "cancel")
        self.assertEqual(header["schema"], "runtime-soak-v1")
        self.assertEqual(header["command"], "cancel")
        self.assertEqual(header["argv"], ["soak", "cancel", "--wav", "x.wav"])
        self.assertIsNone(header["finished_utc"])
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "artifact.json")
            soak.write_artifact(path, header)
            with open(path, encoding="utf-8") as fh:
                loaded = json.load(fh)
        self.assertIsNotNone(loaded["finished_utc"])


class ParserTests(unittest.TestCase):
    def test_every_scenario_has_flags(self):
        parser = soak.build_parser()
        for scenario in soak.SCENARIOS:
            args = parser.parse_args([scenario, "--wav", "x.wav"])
            self.assertEqual(args.scenario, scenario)
            self.assertTrue(args.wav)
            self.assertTrue(args.url)
            self.assertTrue(args.token_file)

    def test_two_models_has_no_model_flag(self):
        args = soak.build_parser().parse_args(["two-models", "--wav", "x.wav"])
        self.assertFalse(hasattr(args, "model"))

    def test_defaults(self):
        args = soak.build_parser().parse_args(["multiclient", "--wav", "x.wav"])
        self.assertEqual(args.clients, 4)
        self.assertEqual(args.speed, 1.0)
        self.assertFalse(args.batch)
        args = soak.build_parser().parse_args(["memory", "--wav", "x.wav"])
        self.assertEqual(args.clients, 2)
        args = soak.build_parser().parse_args(["long-session", "--wav", "x.wav"])
        self.assertEqual(args.minutes, 10.0)
        self.assertEqual(args.model, "gigaam")


if __name__ == "__main__":
    unittest.main()
