import base64
import copy
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

from dual_capture import TICK, bookmark, catalog, clock_edges, coverage
from dual_source import (
    METRICS,
    NS,
    POWER_SOURCE,
    UI_SOURCE,
    compare,
    foreground,
    resources,
)

BOOT = "00000000-aaaa-bbbb-cccc-000000000001"


def mapping(*packets):
    def varint(value):
        data = []
        while value >= 128:
            data.append((value & 127) | 128)
            value >>= 7
        return bytes(data + [value])

    data = b"".join(varint(value) for packet in packets for value in packet)
    return {"boot": BOOT.upper(), "data": base64.b64encode(data).decode()}


def run(pair=1, arm="baseline"):
    start = NS + (pair * 2 + (arm == "candidate")) * 3601 * NS
    return {
        "schema": 1,
        "pair": pair,
        "arm": arm,
        "host": "0" * 64,
        "os_build": "authored",
        "chip": "Apple M1 Max",
        "boot": BOOT,
        "workload": "f" * 64,
        "configuration": "a" * 64,
        "build": ("2" if arm == "candidate" else "1") * 64,
        "build_after": ("2" if arm == "candidate" else "1") * 64,
        "start_ns": start,
        "end_ns": start + 3600 * NS,
        "requested_seconds": 3600,
        "resources": {
            "elapsed_seconds": 3600,
            "power_source": POWER_SOURCE,
            "issues": [],
            **{k: 100 for k in METRICS if k != "foreground_p95_ms"},
        },
        "coverage": {
            source: {
                "unique_frames": 57_600_000,
                "files": 360,
                "continuous": True,
                "issues": [],
            }
            for source in ("microphone", "system")
        },
        "foreground": {
            "source": UI_SOURCE,
            "observed_opens": 20,
            "p95_ms": 20,
            "complete": True,
        },
    }


class HourlyGateTests(unittest.TestCase):
    def test_compares_three_separate_pairs_no_pooling_away_one_regression(self):
        runs = [run(i, arm) for i in range(1, 4) for arm in ("baseline", "candidate")]
        runs[3]["resources"]["average_system_load_watts"] = 110
        self.assertEqual(compare(runs)["status"], "within_target")
        runs[3]["resources"]["average_system_load_watts"] = 111
        self.assertEqual(compare(runs)["status"], "regressed")
        self.assertAlmostEqual(
            compare(runs)["paired_fractional_changes"][1]["average_system_load_watts"],
            0.11,
        )
        for item in runs:
            if item["arm"] == "candidate":
                item["build"] = item["build_after"] = "1" * 64
                item["configuration"] = "b" * 64
        self.assertEqual(
            compare(runs)["status"], "regressed"
        )  # Same binary with different predeclared switches.

    def test_missing_metric_no_capture_unmatched_or_reused_interval_cannot_pass(self):
        initial = [
            run(i, arm) for i in range(1, 4) for arm in ("baseline", "candidate")
        ]
        for change in (
            lambda v: v["coverage"].pop("system"),
            lambda v: v["foreground"].update(complete=False),
            lambda v: v["resources"].update(issues=["host_power_unavailable"]),
            lambda v: v["resources"].update(peak_observed_footprint_bytes=None),
            lambda v: v.update(end_ns=v["end_ns"] - NS),
            lambda v: v.update(build_after="e" * 64),
            lambda v: v.update(workload="e" * 64),
            lambda v: v.update(
                start_ns=initial[0]["start_ns"], end_ns=initial[0]["end_ns"]
            ),
        ):
            with self.subTest(change=change):
                items = copy.deepcopy(initial)
                change(items[-1])
                self.assertEqual(compare(items)["status"], "inconclusive")
        with self.assertRaises(ValueError):
            compare([initial[0]] * 6)

    def test_foreground_uses_in_run_observations_and_does_not_average_percentiles(self):
        summaries = [(n, n, 40.0) for n in range(5, 21, 5)]
        self.assertEqual(foreground(20, summaries, False)["p95_ms"], 40.0)
        for n, rows, invalid in [
            (19, summaries, False),
            (20, summaries[:-1], False),
            (20, [(20, 45, 42.0)], False),
            (21, summaries, False),
            (20, summaries, True),
            (205, summaries, False),
        ]:
            self.assertFalse(foreground(n, rows, invalid)["complete"])

    def test_memory_is_simultaneous_peak_and_energy_repeated_values_add_no_evidence(
        self,
    ):
        app = (10, 33, "x", "retrace")
        helper = (11, 35, "y", "shared_audio")
        samples = []
        for i in range(161):
            counter = i // 4
            samples.append(
                {
                    "at": (1 + 5 * i) * NS,
                    "records": {
                        app: (i * NS, 900 if i == 0 else 40),
                        helper: (i * 2 * NS, 200 if i > 0 else 10),
                    },
                    "power": (10_000 + 21_000 * counter, 100 + counter, 0),
                    "issues": [],
                }
            )
        observed = resources(samples)
        self.assertEqual(observed["issues"], [])
        self.assertEqual(observed["app_and_workers_cpu_percent"], 20.0)
        self.assertEqual(observed["including_shared_services_cpu_percent"], 60.0)
        self.assertEqual(observed["peak_observed_footprint_bytes"], 910)
        self.assertEqual(observed["average_system_load_watts"], 21.0)
        self.assertEqual(observed["power_updates"], 39)
        for row in samples:
            row["power"] = samples[0]["power"]
            row["records"][helper] = (0, None)
        incomplete = resources(samples)
        self.assertIsNone(incomplete["peak_observed_footprint_bytes"])
        self.assertIsNone(incomplete["average_system_load_watts"])
        self.assertIn("energy_window_incomplete", incomplete["issues"])
        self.assertEqual(
            incomplete["observed_peak_footprint_by_group_bytes"]["retrace"], 900
        )

    def test_power_counter_errors_and_process_churn_cannot_qualify(self):
        row = {
            "at": NS,
            "records": {(1, 2, 3, "retrace"): (100, 100)},
            "power": [10_000, 2, 0],
            "issues": [],
        }
        other = {
            "at": NS * 6,
            "records": {(1, 3, 3, "retrace"): (200, 102)},
            "power": [4, 1, 1],
            "issues": [],
        }
        issues = resources([row, other])["issues"]
        self.assertIn("power_counter_reset_or_stale", issues)
        self.assertIn("process_inventory_changed", issues)

    def test_committed_manifest_overlap_is_counted_once_and_sources_are_independent(
        self,
    ):
        with tempfile.TemporaryDirectory() as directory:
            db = Path(directory) / "context.db"
            with sqlite3.connect(db) as cx:
                cx.execute("CREATE TABLE audio_media_manifests(payload BLOB)")
                cx.execute("INSERT INTO audio_media_manifests VALUES ('{}')")
            after = bookmark(db)
            with sqlite3.connect(db) as cx:
                for track, starts in (
                    ("microphone", [0, 160000]),
                    ("system", [0, 250000]),
                ):
                    for offset in starts:
                        payload = {
                            "source": track,
                            "frameCount": 240000,
                            "sampleRate": 16000,
                            "sourceRanges": [
                                {
                                    "batchStartSample": 0,
                                    "source": {
                                        "recordingGeneration": "g",
                                        "continuityID": "c",
                                        "startSample": offset,
                                        "sampleCount": 240000,
                                        "sampleRate": 16000,
                                    },
                                }
                            ],
                            "privacySampleMap": mapping(
                                (0, 240000, NS + offset * TICK, 1)
                            ),
                        }
                        cx.execute(
                            "INSERT INTO audio_media_manifests VALUES (?)",
                            (json.dumps(payload).encode(),),
                        )
            report = catalog(db, after, BOOT, 2 * NS, 23 * NS)
            self.assertEqual(report["microphone"]["unique_frames"], 400000)
            self.assertTrue(report["microphone"]["continuous"])
            self.assertIn("missing_source_samples", report["system"]["issues"])
            self.assertFalse(
                catalog(db, after, BOOT, 2 * NS, 43 * NS)["microphone"]["continuous"]
            )
            with sqlite3.connect(db) as cx:
                self.assertEqual(
                    cx.execute("SELECT count(*) FROM audio_media_manifests").fetchone()[
                        0
                    ],
                    5,
                )

    def test_unknown_or_damaged_native_clocks_and_continuity_changes_do_not_prove_gapless_audio(
        self,
    ):
        discontinuous = coverage(
            [(("g", "a"), 0, 16, 1, 6), (("g", "a"), 16, 32, 8, 16)], 2, 14
        )
        self.assertIn("unobserved_host_interval", discontinuous["issues"])
        edges = clock_edges(mapping((0, 16, NS, 1), (16, 16, 16 * TICK, 1)), BOOT, 32)
        self.assertEqual(edges, (NS + 1, NS + 32 * TICK - 1))
        for bad in (
            mapping((0, 16, NS, 1)),
            mapping((0, 16, NS, 1), (17, 16, 16 * TICK, 1)),
            mapping((0, 16, NS, 1), (16, 16, 32 * TICK, 1)),
            {"boot": "wrong", "data": ""},
        ):
            with self.assertRaises(ValueError):
                clock_edges(bad, BOOT, 32)
        self.assertIn(
            "continuity_changed",
            coverage([(("g", "a"), 0, 16, 1, 8), (("g", "b"), 16, 32, 8, 16)], 2, 12)[
                "issues"
            ],
        )


if __name__ == "__main__":
    unittest.main()
