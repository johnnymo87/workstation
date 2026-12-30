"""Tests for quota-watch. Run: python3 pkgs/llm-ledger/test_quota_watch.py"""

from __future__ import annotations

import contextlib
import datetime
import gzip
import io
import json
import os
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock
from zoneinfo import ZoneInfo

# Redirect HOME to a throwaway dir BEFORE importing oc_tags or llm_ledger.
_HOME_SANDBOX = tempfile.TemporaryDirectory(prefix="quota-watch-test-home-")
os.environ["HOME"] = _HOME_SANDBOX.name

# Add oc-tags and llm-ledger to sys.path
_PKG_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(_PKG_DIR))
sys.path.insert(0, str(_PKG_DIR.parent / "oc-tags"))

# The org config secret is read at run time; tests supply made-up values.
_ORG_CONFIG_DIR = tempfile.TemporaryDirectory(prefix="llm-ledger-test-org-")
_ORG_CONFIG_PATH = os.path.join(_ORG_CONFIG_DIR.name, "org_config")
with open(_ORG_CONFIG_PATH, "w", encoding="utf-8") as _f:
    json.dump({"mono_repo": "example-org/mono", "enterprise_seat_domains": ["@seat.example.com"]}, _f)
os.environ["WORKSTATION_ORG_CONFIG"] = _ORG_CONFIG_PATH

import llm_ledger
import org_config
import quota_watch
from quota_watch import (
    CAP,
    RESET_DROP,
    CARRY_MS,
    RESYNC_GAP_MS,
    STALE_HOLD_MS,
    DRY_H,
    DRY_CLEAR_H,
    SHORT_FIRE_H,
    SHORT_CLEAR_H,
    ACCT_HI,
    ACCT_REARM,
    ACCT_PAGE_MAX_H,
    FORECAST_ZERO_H,
    BLIND_MS,
    HORIZON_MS,
    STEP_MS,
    K_MIN_BURN,
    STALE_INPUT_MS,
    Accumulator,
    PoolTracker,
    compute_burn_events,
    pool_at,
    estimate_k,
    burn_rate,
    forecast,
    step_alerts,
    sum_buckets,
    parse_et_datetime,
    load_inputs,
    run_live,
    replay,
)

E = ZoneInfo("America/New_York")


def _python_stub(alert_log: str) -> str:
    """A stand-in for opencode-drift-alert: logs its argv as one JSON line
    (alert texts contain newlines, so shell quoting is not safe) and touches
    the state file, as the real helper does after a successful send."""
    return (
        f"#!{sys.executable}\n"
        "import json, pathlib, sys\n"
        f"with open({alert_log!r}, 'a') as f:\n"
        "    f.write(json.dumps({'argv': sys.argv[1:]}) + '\\n')\n"
        "pathlib.Path(sys.argv[1]).touch()\n"
    )


class TestQuotaWatchMathAndAccumulator(unittest.TestCase):
    def test_accumulator_jitter_counts_zero(self):
        """Jitter: a -> a - 0.01 -> a counts zero burn."""
        t0 = 1000000
        # Account starts at 0.50
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.50, t0 + 7 * 86400 * 1000)
        # Drops by 0.01 (jitter)
        acc.feed(t0 + 300000, "acct1", 0.49, t0 + 7 * 86400 * 1000)
        # Rises back to 0.50 (no rise above high-water mark)
        acc.feed(t0 + 600000, "acct1", 0.50, t0 + 7 * 86400 * 1000)

        self.assertEqual(acc.burn_events, [])
        self.assertEqual(acc.burn(t0 + 600000, 3600000), 0.0)

    def test_accumulator_rise_above_highwater(self):
        """Burn increases when u > hw."""
        t0 = 1000000
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.50, t0 + 7 * 86400 * 1000)
        acc.feed(t0 + 300000, "acct1", 0.55, t0 + 7 * 86400 * 1000)

        self.assertEqual(len(acc.burn_events), 1)
        self.assertEqual(acc.burn_events[0][0], t0 + 300000)
        self.assertAlmostEqual(acc.burn_events[0][1], 0.05)
        self.assertAlmostEqual(acc.burn(t0 + 300000, 3600000), 0.05)

    def test_accumulator_scheduled_reset(self):
        """Crossing r7d with drop u < hw counts post-reset value as burn."""
        t0 = 1000000
        r7d = t0 + 600000
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.85, r7d)
        # Crossed r7d at t0 + 600000, with drop to 0.10
        acc.feed(t0 + 600000, "acct1", 0.10, r7d + 7 * 86400 * 1000)

        self.assertEqual(len(acc.burn_events), 1)
        self.assertEqual(acc.burn_events[0], (t0 + 600000, 0.10))
        self.assertAlmostEqual(acc.burn(t0 + 600000, 3600000), 0.10)

    def test_accumulator_stale_tick_then_drop(self):
        """11-13 shape: Crossing r7d without drop holds for <=15 min, then drop counts once."""
        t0 = 1000000
        r7d = t0 + 300000
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.85, r7d)

        # At t0 + 300000 (ts == r7d): sample still reads 0.85 (stale tick)
        acc.feed(t0 + 300000, "acct1", 0.85, r7d)
        self.assertEqual(acc.burn_events, [], "Stale tick must not count burn")

        # At t0 + 600000 (5 min later, within 15 min): sample reads 0.05 (reset arrived)
        new_r7d = r7d + 7 * 86400 * 1000
        acc.feed(t0 + 600000, "acct1", 0.05, new_r7d)

        self.assertEqual(len(acc.burn_events), 1)
        self.assertEqual(acc.burn_events[0], (t0 + 600000, 0.05))

    def test_accumulator_off_schedule_reset(self):
        """Drop > 0.05 even when not crossing r7d counts as reset."""
        t0 = 1000000
        r7d = t0 + 7 * 86400 * 1000
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.80, r7d)

        # Drop by 0.15 without crossing r7d (e.g. pool-wide off-schedule reset)
        acc.feed(t0 + 300000, "acct1", 0.65, r7d)
        self.assertEqual(len(acc.burn_events), 1)
        self.assertEqual(acc.burn_events[0], (t0 + 300000, 0.65))

    def test_accumulator_gap_resync(self):
        """Gap > 1 hour resyncs high-water mark without counting burn."""
        t0 = 1000000
        acc = Accumulator()
        acc.feed(t0, "acct1", 0.80, t0 + 7 * 86400 * 1000)

        # Gap of 2 hours
        acc.feed(t0 + 7200000, "acct1", 0.20, t0 + 7 * 86400 * 1000)
        self.assertEqual(acc.burn_events, [], "Gap > 1h must resync without burn")

        # Further rise after resync counts burn from new mark 0.20
        acc.feed(t0 + 7500000, "acct1", 0.25, t0 + 7 * 86400 * 1000)
        self.assertEqual(len(acc.burn_events), 1)
        self.assertEqual(acc.burn_events[0][0], t0 + 7500000)
        self.assertAlmostEqual(acc.burn_events[0][1], 0.05)

    def test_excluded_account_not_in_accumulator(self):
        """Accounts in explicit excluded set must not be fed into Accumulator / count burn."""
        acc = Accumulator(excluded={"ignored_acct"})
        t0 = 1000000
        acc.feed(t0, "ignored_acct", 0.50, t0 + 50000)
        acc.feed(t0 + 300000, "ignored_acct", 0.90, t0 + 50000)
        self.assertEqual(acc.burn_events, [])


class TestPoolAt(unittest.TestCase):
    def test_pool_at_null_carry_and_drop(self):
        """Null u7d carried for <= 15 min, dropped after > 15 min."""
        t0 = 1000000
        # Tick t0: acct1 has 0.50
        # Tick t0 + 5m (300_000): acct1 has None (5 min <= 15 min -> carried)
        # Tick t0 + 20m (1_200_000): acct1 has None (20 min > 15 min -> dropped)
        samples = [
            (t0, "acct1", 0.50, t0 + 10000000),
            (t0 + 300000, "acct1", None, t0 + 10000000),
            (t0 + 1200000, "acct1", None, t0 + 10000000),
        ]

        pool_5m = pool_at(samples, t0 + 300000)
        self.assertIn("acct1", pool_5m)
        self.assertEqual(pool_5m["acct1"][0], 0.50)

        pool_20m = pool_at(samples, t0 + 1200000)
        self.assertNotIn("acct1", pool_20m, "Account with null > 15 min must be dropped from pool")

    def test_pool_at_absent_account_dropped(self):
        """An account absent from the latest tick is out of the pool."""
        t0 = 1000000
        samples = [
            (t0, "acct1", 0.50, t0 + 10000000),
            (t0, "acct2", 0.40, t0 + 10000000),
            (t0 + 300000, "acct1", 0.52, t0 + 10000000),
            # acct2 not present at t0 + 300000
        ]
        pool = pool_at(samples, t0 + 300000)
        self.assertIn("acct1", pool)
        self.assertNotIn("acct2", pool)

    def test_pool_at_spend_capped_all_null_excluded(self):
        """Accounts with no non-null u7d in loaded window are auto-excluded."""
        t0 = 1000000
        samples = [
            (t0, "acct1", 0.50, t0 + 10000000),
            (t0, "spend_capped", None, None),
            (t0 + 300000, "acct1", 0.52, t0 + 10000000),
            (t0 + 300000, "spend_capped", None, None),
        ]
        pool = pool_at(samples, t0 + 300000)
        self.assertIn("acct1", pool)
        self.assertNotIn("spend_capped", pool)

    def test_pool_at_explicit_exclude(self):
        """Explicit excluded account set removes account."""
        t0 = 1000000
        samples = [
            (t0, "acct1", 0.50, t0 + 10000000),
            (t0, "acct2", 0.60, t0 + 10000000),
        ]
        pool = pool_at(samples, t0, excluded={"acct2"})
        self.assertIn("acct1", pool)
        self.assertNotIn("acct2", pool)

    def test_pool_tracker_r7d_eff_independent_of_null_u7d(self):
        """r7d_eff must be latest non-null r7d at any tick <= T, independent of null u7d."""
        tracker = PoolTracker()
        t0 = 1000000
        # Tick t0: u7d = 0.50, r7d = 5000
        tracker.feed_tick(t0, [("acct1", 0.50, 5000)])
        # Tick t0 + 5m: u7d = None, r7d = 9000 (updated reset time on null-u tick)
        tracker.feed_tick(t0 + 300000, [("acct1", None, 9000)])
        # Tick t0 + 10m: u7d = None, r7d = None
        tracker.feed_tick(t0 + 600000, [("acct1", None, None)])

        pool = tracker.pool()
        self.assertIn("acct1", pool)
        u_eff, r_eff = pool["acct1"]
        self.assertEqual(u_eff, 0.50)
        self.assertEqual(r_eff, 9000, "r7d_eff must be 9000 from null-u tick, not 5000")

    def test_pool_tracker_shared_behavior(self):
        """PoolTracker produces identical result to pool_at."""
        t0 = 1000000
        samples = [
            (t0, "acct1", 0.50, 5000),
            (t0 + 300000, "acct1", 0.60, 5000),
            (t0 + 300000, "acct2", 0.40, 6000),
        ]
        p1 = pool_at(samples, t0 + 300000)
        tracker = PoolTracker()
        tracker.feed_tick(t0, [("acct1", 0.50, 5000)])
        tracker.feed_tick(t0 + 300000, [("acct1", 0.60, 5000), ("acct2", 0.40, 6000)])
        p2 = tracker.pool()
        self.assertEqual(p1, p2)


class TestMetricsAndForecast(unittest.TestCase):
    def test_estimate_k(self):
        self.assertIsNone(estimate_k(0.4, 100.0), "burn < K_MIN_BURN (0.5) must return None")
        k_val = estimate_k(1.0, 500.0)
        self.assertIsNotNone(k_val)
        assert k_val is not None
        self.assertAlmostEqual(k_val, 500.0)

    def test_burn_rate(self):
        # 6h burn = 0.6, 24h burn = 1.2, no spillover
        # rate(6) = 0.6/6 = 0.10, rate(24) = 1.2/24 = 0.05 -> max is 0.10
        B = burn_rate(0.6, 1.2, 0.0, 0.0, None)
        self.assertAlmostEqual(B, 0.10)

        # With spillover: spill_6h = $100, k = 1000 -> spill burn = 0.10
        # rate(6) = (0.6 + 0.1)/6 = 0.7/6 ≈ 0.1167
        B_spill = burn_rate(0.6, 1.2, 100.0, 0.0, 1000.0)
        self.assertAlmostEqual(B_spill, 0.7 / 6.0)

    def test_sum_buckets_exact_bounds(self):
        """15-min window = exactly 3 buckets; excludes bucket T starting at T (future leak)."""
        # Buckets at 0, 300_000, 600_000, 900_000, 1_200_000
        buckets = {
            0: 1.0,
            300_000: 2.0,
            600_000: 4.0,
            900_000: 8.0,  # bucket T (starts at 900_000)
            1_200_000: 16.0,
        }
        # Window (900_000 - 900_000, 900_000] -> [0, 900_000) -> buckets 0, 300_000, 600_000
        val = sum_buckets(buckets, T=900_000, W=900_000)
        self.assertEqual(val, 1.0 + 2.0 + 4.0)

    def test_forecast_path_length_and_monotone(self):
        """forecast appends 289 points starting at (T, H0), monotone non-increasing absent refills."""
        T = 1700000000000
        H0 = 2.5
        B = 0.1
        path: list[tuple[int, float]] = []
        zero_h, vertex_usd, next_refill = forecast(H0, B, refills=[], k=None, T=T, path=path)
        self.assertEqual(len(path), 289)
        self.assertEqual(path[0], (T, H0))
        # Monotone non-increasing absent refills
        for i in range(1, len(path)):
            self.assertLessEqual(path[i][1], path[i - 1][1])
            self.assertEqual(path[i][0], T + i * STEP_MS)
        self.assertEqual(path[-1][0], T + HORIZON_MS)

    def test_forecast_and_refills(self):
        """Forecast simulates 24h forward in 5-min steps and applies refills in order."""
        t0 = 100000000
        H0 = 0.10
        B = 0.05  # burns 0.05 / h -> reaches zero in 2h
        # Refill at t0 + 3h (+0.50)
        r_time = t0 + 3 * 3600 * 1000
        refills = [(r_time, 0.50)]
        k = 1000.0

        zero_h, vertex_usd, next_refill = forecast(H0, B, refills, k, t0)
        # h starts 0.10. At B=0.05/h, h drops below DRY_H (0.02) at (0.10 - 0.02)/0.05 = 1.6h.
        # From 1.6h to 3h (1.4h), h < 0.02 (dry).
        # At 3h, refill +0.50 arrives -> h rises to 0.50.
        # h drops below 0.02 at (0.50 - 0.02)/0.05 = 9.6h later (at t0 + 12.6h).
        # From 12.6h to 24h (11.4h), h < 0.02 (dry).
        # Total dry hours = 1.4h + 11.4h = 12.8h (in 5-min discrete steps, 12.75h).
        self.assertAlmostEqual(zero_h, 12.75, places=1)
        self.assertIsNotNone(vertex_usd)
        assert vertex_usd is not None
        self.assertAlmostEqual(vertex_usd, zero_h * B * k, places=1)
        self.assertEqual(next_refill, (r_time, 0.50))

    def test_next_refill_beyond_24h_horizon(self):
        """next_refill must be earliest refill of any pool account even if beyond 24h horizon."""
        t0 = 100000000
        H0 = 0.50
        B = 0.01
        r_time = t0 + 30 * 3600 * 1000  # 30 hours out (> 24h horizon)
        refills = [(r_time, 0.40)]
        zero_h, vertex_usd, next_refill = forecast(H0, B, refills, k=1000.0, T=t0)
        self.assertEqual(next_refill, (r_time, 0.40))
        # Since refill is at 30h, it does not refill within the 24h simulation
        # h(24h) = 0.50 - 24 * 0.01 = 0.26 > 0.02 -> zero_h is 0.0
        self.assertEqual(zero_h, 0.0)

    def test_forecast_unsorted_refills(self):
        """Refills passed unsorted are sorted so stepping order is correct."""
        t0 = 100000000
        H0 = 0.05
        B = 0.05
        # Refills passed in reverse order: 4h before 2h
        refills_unsorted = [
            (t0 + 4 * 3600 * 1000, 0.50),
            (t0 + 2 * 3600 * 1000, 0.50),
        ]
        zero_h, _, next_r = forecast(H0, B, refills_unsorted, k=1000.0, T=t0)
        self.assertEqual(next_r, (t0 + 2 * 3600 * 1000, 0.50))
        # Verify it matches sorted forecast
        refills_sorted = [
            (t0 + 2 * 3600 * 1000, 0.50),
            (t0 + 4 * 3600 * 1000, 0.50),
        ]
        zero_h_sorted, _, _ = forecast(H0, B, refills_sorted, k=1000.0, T=t0)
        self.assertEqual(zero_h, zero_h_sorted)


class TestAlertsHysteresisAndLatch(unittest.TestCase):
    def test_pool_dry_hysteresis(self):
        """pool-dry fires at H0 < 0.10 & spill15 > 0; clears at H0 >= 0.15 or spill30 == 0."""
        state = {}
        # H0 = 0.08 (< 0.10), spill15 = 10.0 -> fires
        metrics_fire = {
            "H0": 0.08,
            "zero_h": 3.0,
            "spill_15m": 10.0,
            "spill_30m": 10.0,
            "pool": {"acct1": (0.90, 2000000)},
            "B": 0.05,
            "k": 1000.0,
            "vertex_usd": 150.0,
            "next_refill": (2000000, 0.5),
            "T": 1000000,
        }
        st1, acts1 = step_alerts(state, metrics_fire)
        self.assertTrue(st1["pool_dry"])
        self.assertTrue(any(a["kind"] == "pool-dry" and a["type"] == "send" for a in acts1))

        # H0 rises to 0.12 (above 0.10, but below 0.15) with ongoing spillover -> still active
        metrics_mid = dict(metrics_fire, H0=0.12)
        st2, acts2 = step_alerts(st1, metrics_mid)
        self.assertTrue(st2["pool_dry"])
        # pool-dry is sent on every run while active
        self.assertTrue(any(a["kind"] == "pool-dry" and a["type"] == "send" for a in acts2))

        # H0 rises to 0.16 (>= 0.15) -> clears
        metrics_clear = dict(metrics_fire, H0=0.16)
        st3, acts3 = step_alerts(st2, metrics_clear)
        self.assertFalse(st3["pool_dry"])
        self.assertTrue(any(a["kind"] == "pool-dry" and a["type"] == "clear" for a in acts3))

    def test_shortfall_suppressed_by_pool_dry(self):
        """Shortfall active state evolves but send is suppressed while pool-dry is active."""
        state = {}
        metrics = {
            "H0": 0.01,  # triggers pool-dry
            "zero_h": 4.0,  # triggers shortfall
            "spill_15m": 10.0,
            "spill_30m": 10.0,
            "pool": {"acct1": (0.97, 2000000)},
            "B": 0.05,
            "k": 1000.0,
            "vertex_usd": 200.0,
            "next_refill": (2000000, 0.5),
            "T": 1000000,
        }
        new_st, acts = step_alerts(state, metrics)
        self.assertTrue(new_st["pool_dry"])
        self.assertTrue(new_st["shortfall"])
        # pool-dry send action must be present
        self.assertTrue(any(a["kind"] == "pool-dry" and a["type"] == "send" for a in acts))
        # shortfall send action must NOT be present
        self.assertFalse(any(a["kind"] == "shortfall" and a["type"] == "send" for a in acts))

    def test_shortfall_hysteresis(self):
        """Shortfall fires at zero_h >= 2.0; clears at zero_h < 0.5."""
        state = {}
        metrics_fire = {
            "H0": 0.20,
            "zero_h": 2.5,
            "spill_15m": 0.0,
            "spill_30m": 0.0,
            "pool": {"acct1": (0.78, 2000000)},
            "B": 0.05,
            "k": 1000.0,
            "vertex_usd": 125.0,
            "next_refill": (2000000, 0.5),
            "T": 1000000,
        }
        st1, acts1 = step_alerts(state, metrics_fire)
        self.assertTrue(st1["shortfall"])
        self.assertTrue(any(a["kind"] == "shortfall" and a["type"] == "send" for a in acts1))

        # Drops to 1.0 (between 0.5 and 2.0) -> stays active
        metrics_mid = dict(metrics_fire, zero_h=1.0)
        st2, acts2 = step_alerts(st1, metrics_mid)
        self.assertTrue(st2["shortfall"])

        # Drops to 0.4 (< 0.5) -> clears
        metrics_clear = dict(metrics_fire, zero_h=0.4)
        st3, acts3 = step_alerts(st2, metrics_clear)
        self.assertFalse(st3["shortfall"])
        self.assertTrue(any(a["kind"] == "shortfall" and a["type"] == "clear" for a in acts3))

    def test_account_high_latch_and_rearm(self):
        """Account-high latches at u7d >= 0.90 (sent once), re-arms below 0.85 (clear action)."""
        state = {}
        metrics_hi = {
            "H0": 0.50,
            "zero_h": 0.0,
            "spill_15m": 0.0,
            "spill_30m": 0.0,
            "pool": {"acct_special": (0.91, 2000000)},
            "B": 0.05,
            "k": None,
            "vertex_usd": None,
            "next_refill": None,
            "T": 1000000,
        }
        # First time >= 0.90 -> latches and sends
        st1, acts1 = step_alerts(state, metrics_hi)
        self.assertTrue(st1["acct_high"]["acct_special"])
        self.assertTrue(any(a["kind"] == "account-high" and a["type"] == "send" for a in acts1))

        # Next run still at 0.91 -> latched, so NOT sent again
        st2, acts2 = step_alerts(st1, metrics_hi)
        self.assertTrue(st2["acct_high"]["acct_special"])
        self.assertFalse(any(a["kind"] == "account-high" and a["type"] == "send" for a in acts2))

        # Drops to 0.88 (>= 0.85) -> stays latched, no action
        metrics_mid = dict(metrics_hi, pool={"acct_special": (0.88, 2000000)})
        st3, acts3 = step_alerts(st2, metrics_mid)
        self.assertTrue(st3["acct_high"]["acct_special"])
        self.assertEqual(len(acts3), 0)

        # Drops to 0.10 (< 0.85) -> re-arms, generates clear action to delete .alert file
        metrics_rearm = dict(metrics_hi, pool={"acct_special": (0.10, 2000000)})
        st4, acts4 = step_alerts(st3, metrics_rearm)
        self.assertFalse(st4["acct_high"]["acct_special"])
        self.assertTrue(any(a["kind"] == "account-high" and a["type"] == "clear" for a in acts4))

    def test_account_high_page_condition(self):
        """Account-high only sends alert at latch if H0 < ACCT_PAGE_MAX_H (1.0); still latches silently."""
        state = {}
        # Case 1: H0 = 1.20 (>= 1.0) -> latches silently, NO send action
        metrics_wide = {
            "H0": 1.20,
            "zero_h": 0.0,
            "spill_15m": 0.0,
            "spill_30m": 0.0,
            "pool": {"acct_wide": (0.91, 2000000)},
            "B": 0.05,
            "k": None,
            "vertex_usd": None,
            "next_refill": None,
            "T": 1000000,
        }
        st1, acts1 = step_alerts(state, metrics_wide)
        self.assertTrue(st1["acct_high"]["acct_wide"])
        self.assertEqual(len(acts1), 0, "Must not send account-high alert when H0 >= 1.0")

        # Case 2: H0 = 0.80 (< 1.0) -> latches and sends alert
        metrics_tight = dict(metrics_wide, H0=0.80, pool={"acct_tight": (0.92, 2000000)})
        st2, acts2 = step_alerts(state, metrics_tight)
        self.assertTrue(st2["acct_high"]["acct_tight"])
        self.assertTrue(any(a["kind"] == "account-high" and a["type"] == "send" for a in acts2))

    def test_hot_accounts_in_pool_dry_and_shortfall_texts(self):
        """pool-dry and shortfall texts list accounts currently >= 0.90 with u7d."""
        state = {}
        metrics = {
            "H0": 0.05,  # < DRY_H (0.10)
            "zero_h": 3.0,  # >= SHORT_FIRE_H (2.0)
            "spill_15m": 10.0,
            "spill_30m": 10.0,
            "pool": {
                "acct_hot1": (0.95, 2000000),
                "acct_hot2": (0.91, 2000000),
                "acct_ok": (0.50, 2000000),
            },
            "B": 0.05,
            "k": 1000.0,
            "vertex_usd": 150.0,
            "next_refill": (2000000, 0.5),
            "T": 1000000,
        }
        # Test pool-dry text
        _, acts_dry = step_alerts(state, metrics)
        dry_act = [a for a in acts_dry if a["kind"] == "pool-dry"][0]
        self.assertIn("Accounts at or above 0.90:", dry_act["text"])
        self.assertIn("acct_hot1 0.95", dry_act["text"])
        self.assertIn("acct_hot2 0.91", dry_act["text"])
        self.assertNotIn("acct_ok", dry_act["text"])

        # Test shortfall text (when pool-dry not active)
        metrics_short = dict(metrics, spill_15m=0.0, spill_30m=0.0, H0=0.20)
        _, acts_short = step_alerts(state, metrics_short)
        short_act = [a for a in acts_short if a["kind"] == "shortfall"][0]
        self.assertIn("Accounts at or above 0.90:", short_act["text"])
        self.assertIn("acct_hot1 0.95", short_act["text"])
        self.assertIn("acct_hot2 0.91", short_act["text"])


class TestLiveAndReplay(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory(prefix="qw-test-")
        self.db_path = os.path.join(self.tmp_dir.name, "test_ledger.db")
        self.state_dir = os.path.join(self.tmp_dir.name, "state")
        os.makedirs(self.state_dir, exist_ok=True)

    def tearDown(self):
        self.tmp_dir.cleanup()

    def test_run_live_stale_input_skip(self):
        """If now - T > 20 min, run_live prints skip message and returns 0 without alerting."""
        conn = sqlite3.connect(self.db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        # Insert sample at T = 1000000
        t0 = 1000000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 10000000),
        )
        conn.commit()
        conn.close()

        # now is 25 minutes later (> 20 min)
        now_ms = t0 + 25 * 60 * 1000
        rc = run_live(self.db_path, self.state_dir, alert_cmd=None, now=now_ms)
        self.assertEqual(rc, 0)
        # state.json should not even be created
        self.assertFalse(os.path.exists(os.path.join(self.state_dir, "state.json")))

    def test_run_live_alerts_argv_and_clear(self):
        """run_live calls alert_cmd with exact argv and deletes .alert file on clear."""
        # Create stub alert script
        alert_log = os.path.join(self.tmp_dir.name, "alert_invocations.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_alert.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, os.stat(stub_script).st_mode | stat.S_IEXEC)

        conn = sqlite3.connect(self.db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        # Seed 7 earlier days of quota samples
        for d in range(7):
            ts = t0 - (7 - d) * 86400 * 1000
            conn.execute(
                "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                (ts, "acct1", 0.50 + 0.05 * d, ts + 86400 * 1000),
            )
        # Make the latest tick have acct1 at 0.95 (triggers account-high)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.95, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        # Write existing state so acct1 was not latched (was_latched=False)
        with open(os.path.join(self.state_dir, "state.json"), "w") as f:
            json.dump({"pool_dry": False, "shortfall": False, "acct_high": {"acct1": False}}, f)

        # Run live
        rc = run_live(self.db_path, self.state_dir, alert_cmd=stub_script, now=t0)
        self.assertEqual(rc, 0)

        # Verify state.json written atomically
        self.assertTrue(os.path.exists(os.path.join(self.state_dir, "state.json")))

        # Check alert log
        self.assertTrue(os.path.exists(alert_log))
        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        self.assertTrue(len(lines) >= 1)
        # Check argv: [alert_file, signature, text, str(ttl), str(max)]
        acct_inv = [inv for inv in lines if inv["argv"][1] == "quota-acct:acct1"][0]
        alert_file = os.path.join(self.state_dir, "acct-acct1.alert")
        self.assertEqual(acct_inv["argv"][0], alert_file)
        self.assertEqual(acct_inv["argv"][1], "quota-acct:acct1")
        self.assertEqual(acct_inv["argv"][3], "0")  # ttl 0
        self.assertEqual(acct_inv["argv"][4], "14400")  # max 14400

        # Now simulate next run where acct1 reset to 0.10 (drops below 0.85 -> clear)
        t1 = t0 + 300000
        conn = sqlite3.connect(self.db_path)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t1, "acct1", 0.10, t1 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        # Verify .alert file exists before run
        self.assertTrue(os.path.exists(alert_file))
        rc2 = run_live(self.db_path, self.state_dir, alert_cmd=stub_script, now=t1)
        self.assertEqual(rc2, 0)
        # Verify .alert file deleted on clear
        self.assertFalse(os.path.exists(alert_file))

    def test_state_robustness_and_first_run_seeding(self):
        """State missing/corrupt starts fresh, warns on stderr, and seeds acct_high silently."""
        cases = [
            ("missing", None),
            ("empty", ""),
            ("array", "[]"),
            ("null", "null"),
            ("string", '"x"'),
            ("malformed_field", '{"acct_high": "foo"}'),
            ("invalid_json", "{bad json"),
        ]
        for name, content in cases:
            with self.subTest(case=name):
                state_dir = os.path.join(self.tmp_dir.name, f"state_{name}")
                os.makedirs(state_dir, exist_ok=True)
                state_file = os.path.join(state_dir, "state.json")
                if content is not None:
                    with open(state_file, "w") as f:
                        f.write(content)

                # DB with hot account (u7d = 0.95)
                db_path = os.path.join(self.tmp_dir.name, f"db_{name}.db")
                conn = sqlite3.connect(db_path)
                conn.executescript(llm_ledger.SCHEMA_SQL)
                t0 = 1700000000000
                conn.execute(
                    "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                    (t0, "acct1", 0.95, t0 + 86400 * 1000),
                )
                conn.commit()
                conn.close()

                alert_cmd = os.path.join(self.tmp_dir.name, f"stub_{name}.sh")
                with open(alert_cmd, "w") as f:
                    f.write("#!/bin/sh\nexit 0\n")
                os.chmod(alert_cmd, 0o755)

                import io
                from unittest.mock import patch
                stderr_buf = io.StringIO()
                with patch("sys.stderr", stderr_buf):
                    rc = run_live(db_path, state_dir, alert_cmd=alert_cmd, now=t0)
                self.assertEqual(rc, 0)
                self.assertIn("state missing or corrupt", stderr_buf.getvalue())

                # Assert state.json was written and acct1 was seeded
                with open(state_file) as f:
                    saved_state = json.load(f)
                self.assertTrue(saved_state["acct_high"]["acct1"])
                # Assert .alert file was NOT created (no alert sent on first-run seeding)
                self.assertFalse(os.path.exists(os.path.join(state_dir, "acct-acct1.alert")))

    def test_alert_command_timeout_and_error(self):
        """Alert command failure/timeout warns to stderr and continues without crashing; state saved."""
        state_dir = os.path.join(self.tmp_dir.name, "state_err")
        os.makedirs(state_dir, exist_ok=True)
        stub_err = os.path.join(self.tmp_dir.name, "stub_err.sh")
        with open(stub_err, "w") as f:
            f.write("#!/bin/sh\nexit 1\n")
        os.chmod(stub_err, 0o755)

        db_path = os.path.join(self.tmp_dir.name, "db_err.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.95, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        # Write pre-existing state with acct1=False so it transitions and triggers send
        with open(os.path.join(state_dir, "state.json"), "w") as f:
            json.dump({"pool_dry": False, "shortfall": False, "acct_high": {"acct1": False}}, f)

        import io
        from unittest.mock import patch
        stderr_buf = io.StringIO()
        with patch("sys.stderr", stderr_buf):
            rc = run_live(db_path, state_dir, alert_cmd=stub_err, now=t0)
        self.assertEqual(rc, 0, "run_live must continue with exit 0 despite alert cmd failure")
        self.assertIn("warning: alert command exited with code 1", stderr_buf.getvalue())
        # State must still be saved
        with open(os.path.join(state_dir, "state.json")) as f:
            saved_state = json.load(f)
        self.assertTrue(saved_state["acct_high"]["acct1"])

    def test_run_live_pool_dry_and_shortfall_argv(self):
        """run_live calls alert_cmd with exact argv for pool-dry and shortfall, and suppresses shortfall when dry."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_log_dry.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_dry.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_dry_test")
        os.makedirs(state_dir, exist_ok=True)
        # Pre-seed state so it's not treated as fresh
        with open(os.path.join(state_dir, "state.json"), "w") as f:
            json.dump({"pool_dry": False, "shortfall": False, "acct_high": {}}, f)

        db_path = os.path.join(self.tmp_dir.name, "db_dry.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        # acct1 has u7d=0.98 -> H0 = 0.00 (< 0.02)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.98, t0 + 86400 * 1000),
        )
        # Add spillover in the last 15 min: route.desired='max' AND requests.backend='vertex'
        conn.execute(
            "INSERT INTO route (request_id, ts, desired) VALUES ('r1', ?, 'max')",
            (t0 - 60000,),
        )
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('r1', ?, 'host', 'key', 'vertex', 5.0)",
            (t0 - 60000,),
        )
        conn.commit()
        conn.close()

        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="host")
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]

        # pool-dry should fire: argv [alert_file, "quota-pool-dry", text, "900", "14400"]
        dry_inv = [inv for inv in lines if inv["argv"][1] == "quota-pool-dry"]
        self.assertEqual(len(dry_inv), 1)
        self.assertEqual(dry_inv[0]["argv"][3], "900")
        self.assertEqual(dry_inv[0]["argv"][4], "14400")

        # shortfall should NOT be sent while pool-dry is active
        short_inv = [inv for inv in lines if inv["argv"][1] == "quota-shortfall"]
        self.assertEqual(len(short_inv), 0)

    def test_run_live_blind_spot_stale_samples(self):
        """If samples are > 60 min stale, blind alert is sent and run_live skips quota evaluation."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_blind_samples.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_blind_s.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_blind_s")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_blind_s.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        # Samples are 70 min old (> 60 min)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0 - 70 * 60 * 1000, "acct1", 0.50, t0 + 86400 * 1000),
        )
        # Fresh requests for host
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('r1', ?, 'myhost', 'k', 'max', 1.0)",
            (t0 - 5 * 60 * 1000,),
        )
        conn.commit()
        conn.close()

        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="myhost")
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        blind_inv = [inv for inv in lines if inv["argv"][1] == "quota-watch-blind"]
        self.assertEqual(len(blind_inv), 1)
        self.assertEqual(blind_inv[0]["argv"][0], os.path.join(state_dir, "blind.alert"))
        self.assertEqual(blind_inv[0]["argv"][3], "3600")
        self.assertEqual(blind_inv[0]["argv"][4], "14400")
        self.assertIn("quota_samples is", blind_inv[0]["argv"][2])

    def test_run_live_blind_spot_stale_requests_fresh_samples(self):
        """If requests are > 60 min stale with fresh samples, blind alert is sent and quota evaluation runs."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_blind_req.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_blind_r.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_blind_r")
        os.makedirs(state_dir, exist_ok=True)
        with open(os.path.join(state_dir, "state.json"), "w") as f:
            json.dump({"pool_dry": False, "shortfall": False, "acct_high": {}}, f)

        db_path = os.path.join(self.tmp_dir.name, "db_blind_r.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        # Fresh samples (5 min old)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0 - 5 * 60 * 1000, "acct1", 0.50, t0 + 86400 * 1000),
        )
        # Stale requests for host (70 min old)
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('r1', ?, 'myhost', 'k', 'max', 1.0)",
            (t0 - 70 * 60 * 1000,),
        )
        # A fresh aigateway Gemini row must not mask a stalled cfp ingest: the
        # check is about cfp's events, and the gateway is polled separately.
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('gw:1', ?, 'myhost', 'k', 'vertex-gemini', 1.0)",
            (t0 - 5 * 60 * 1000,),
        )
        conn.commit()
        conn.close()

        import io
        from unittest.mock import patch
        stdout_buf = io.StringIO()
        with patch("sys.stdout", stdout_buf):
            rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="myhost")
        self.assertEqual(rc, 0)

        # Blind alert must be sent
        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        blind_inv = [inv for inv in lines if inv["argv"][1] == "quota-watch-blind"]
        self.assertEqual(len(blind_inv), 1)
        self.assertIn("requests for host 'myhost'", blind_inv[0]["argv"][2])

        # Quota evaluation must still have run (summary line printed)
        self.assertIn("quota-watch T=", stdout_buf.getvalue())

    def test_run_live_blind_spot_fresh_clears_alert(self):
        """When inputs are fresh again, blind.alert is deleted."""
        state_dir = os.path.join(self.tmp_dir.name, "state_blind_fresh")
        os.makedirs(state_dir, exist_ok=True)
        blind_alert_file = os.path.join(state_dir, "blind.alert")
        with open(blind_alert_file, "w") as f:
            f.write("old alert")

        db_path = os.path.join(self.tmp_dir.name, "db_blind_fresh.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        # Fresh samples (5 min old)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0 - 5 * 60 * 1000, "acct1", 0.50, t0 + 86400 * 1000),
        )
        # Fresh requests (5 min old)
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('r1', ?, 'myhost', 'k', 'max', 1.0)",
            (t0 - 5 * 60 * 1000,),
        )
        conn.commit()
        conn.close()

        rc = run_live(db_path, state_dir, alert_cmd=None, now=t0, host="myhost")
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(blind_alert_file), "blind.alert must be removed when inputs are fresh")

    def test_run_live_fleet_stale_fire_and_clear(self):
        """When a host's export watermark in remote_hosts is > 3h old, fleet-stale alert fires. When updated, it clears."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_fleet_stale.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_fleet_stale.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_fleet_stale")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_fleet_stale.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        # devbox exported_through is 4h old (t0 - 4*3600*1000)
        conn.execute(
            "INSERT INTO remote_hosts (host, first_hour, exported_through, imported_at) VALUES ('devbox', 100, ?, ?)",
            (t0 - 4 * 3600 * 1000, t0 - 4 * 3600 * 1000),
        )
        conn.commit()
        conn.close()

        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", alert_stale_hosts="devbox")
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        fleet_inv = [inv for inv in lines if inv["argv"][1] == "fleet-stale"]
        self.assertEqual(len(fleet_inv), 1)
        self.assertEqual(fleet_inv[0]["argv"][0], os.path.join(state_dir, "fleet-stale.alert"))
        self.assertEqual(fleet_inv[0]["argv"][3], "3600")
        self.assertEqual(fleet_inv[0]["argv"][4], "14400")
        self.assertIn("devbox", fleet_inv[0]["argv"][2])
        self.assertIn("4.0h old", fleet_inv[0]["argv"][2])
        self.assertIn("That host's quota-telemetry export or its GitHub key may be broken", fleet_inv[0]["argv"][2])
        self.assertIn("devbox's quota verdict sync uses the same key, so devbox may also read quota unknown", fleet_inv[0]["argv"][2])

        alert_file = os.path.join(state_dir, "fleet-stale.alert")
        self.assertTrue(os.path.exists(alert_file))

        # Now update devbox to be fresh (10 min old)
        conn = sqlite3.connect(db_path)
        conn.execute(
            "UPDATE remote_hosts SET exported_through = ? WHERE host = 'devbox'",
            (t0 - 10 * 60 * 1000,),
        )
        conn.commit()
        conn.close()

        # Run again, alert must be cleared
        rc = run_live(db_path, state_dir, alert_cmd=None, now=t0, host="cloudbox", alert_stale_hosts="devbox")
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(alert_file))

    def test_run_live_fleet_stale_missing_table(self):
        """When remote_hosts table is missing, treat as no rows and fire fleet-stale alert."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_missing_table.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_missing_table.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_missing_table")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_missing_table.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.execute("DROP TABLE IF EXISTS remote_hosts")
        conn.commit()
        conn.close()

        t0 = 1700000000000
        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", alert_stale_hosts="devbox")
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        fleet_inv = [inv for inv in lines if inv["argv"][1] == "fleet-stale"]
        self.assertEqual(len(fleet_inv), 1)
        self.assertIn("devbox", fleet_inv[0]["argv"][2])

    def test_run_live_fleet_stale_exported_through_null(self):
        """When remote_hosts has a row with exported_through=NULL, fleet-stale alert fires."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_null_exp.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_null_exp.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_null_exp")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_null_exp.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.execute(
            "INSERT INTO remote_hosts (host, first_hour, exported_through, imported_at) VALUES ('devbox', 100, NULL, 500)"
        )
        conn.commit()
        conn.close()

        t0 = 1700000000000
        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", alert_stale_hosts="devbox")
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        fleet_inv = [inv for inv in lines if inv["argv"][1] == "fleet-stale"]
        self.assertEqual(len(fleet_inv), 1)
        self.assertIn("host 'devbox' has no export watermark", fleet_inv[0]["argv"][2])
        self.assertIn("That host's quota-telemetry export or its GitHub key may be broken", fleet_inv[0]["argv"][2])
        self.assertIn("devbox's quota verdict sync uses the same key, so devbox may also read quota unknown", fleet_inv[0]["argv"][2])

    def test_run_live_fleet_stale_empty_list_disables(self):
        """--alert-stale-hosts '' disables fleet-stale check."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_disables.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_disables.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_disables")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_disables.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.close()

        t0 = 1700000000000
        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", alert_stale_hosts="")
        self.assertEqual(rc, 0)

        if os.path.exists(alert_log):
            with open(alert_log) as f:
                lines = [json.loads(line) for line in f]
            fleet_inv = [inv for inv in lines if inv["argv"][1] == "fleet-stale"]
            self.assertEqual(len(fleet_inv), 0)

    def test_run_live_outlook_stale_fire_and_clear(self):
        """When outlook_pushed_file is missing or older than 15 min, alert fires. When fresh, clears."""
        alert_log = os.path.join(self.tmp_dir.name, "alert_outlook_stale.jsonl")
        stub_script = os.path.join(self.tmp_dir.name, "stub_outlook_stale.sh")
        with open(stub_script, "w") as f:
            f.write(_python_stub(alert_log))
        os.chmod(stub_script, 0o755)

        state_dir = os.path.join(self.tmp_dir.name, "state_outlook_stale")
        os.makedirs(state_dir, exist_ok=True)

        db_path = os.path.join(self.tmp_dir.name, "db_outlook_stale.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.close()

        t0 = 1700000000000
        pushed_file = os.path.join(self.tmp_dir.name, "outlook-pushed")

        # 1. Missing file -> fires alert
        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", outlook_pushed_file=pushed_file)
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        inv1 = [inv for inv in lines if inv["argv"][1] == "outlook-stale"]
        self.assertEqual(len(inv1), 1)
        self.assertEqual(inv1[0]["argv"][0], os.path.join(state_dir, "outlook-stale.alert"))
        self.assertIn("cloudbox hasn't published its quota outlook", inv1[0]["argv"][2])
        self.assertIn("devbox reads quota unknown after 20 min", inv1[0]["argv"][2])
        self.assertTrue(os.path.exists(os.path.join(state_dir, "outlook-stale.alert")))

        # 2. File exists but older than 15 min (e.g. 25 min old)
        t0_s = t0 / 1000.0
        with open(pushed_file, "w") as f:
            f.write("pushed")
        os.utime(pushed_file, (t0_s - 25 * 60, t0_s - 25 * 60))

        rc = run_live(db_path, state_dir, alert_cmd=stub_script, now=t0, host="cloudbox", outlook_pushed_file=pushed_file)
        self.assertEqual(rc, 0)

        with open(alert_log) as f:
            lines = [json.loads(line) for line in f]
        inv2 = [inv for inv in lines if inv["argv"][1] == "outlook-stale"]
        self.assertEqual(len(inv2), 2)
        self.assertIn("25 min", inv2[1]["argv"][2])
        self.assertIn("devbox reads quota unknown after 20 min", inv2[1]["argv"][2])

        # 3. File exists and is fresh (5 min old) -> clears alert
        os.utime(pushed_file, (t0_s - 5 * 60, t0_s - 5 * 60))
        rc = run_live(db_path, state_dir, alert_cmd=None, now=t0, host="cloudbox", outlook_pushed_file=pushed_file)
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(os.path.join(state_dir, "outlook-stale.alert")))

    def test_run_live_outlook_stale_absent_flag(self):
        """When outlook_pushed_file is not given, no check is performed."""
        state_dir = os.path.join(self.tmp_dir.name, "state_outlook_absent")
        os.makedirs(state_dir, exist_ok=True)
        db_path = os.path.join(self.tmp_dir.name, "db_outlook_absent.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.close()

        rc = run_live(db_path, state_dir, alert_cmd=None, now=1700000000000, host="cloudbox")
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(os.path.join(state_dir, "outlook-stale.alert")))

    def test_run_live_fleet_stale_exception_isolated(self):
        """Exceptions in fleet-stale check write to stderr and do not abort verdict/recording."""
        state_dir = os.path.join(self.tmp_dir.name, "state_fleet_exc")
        os.makedirs(state_dir, exist_ok=True)
        db_path = os.path.join(self.tmp_dir.name, "db_fleet_exc.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        def boom_fleet(*args, **kwargs):
            if len(args) >= 3 and args[2] == "fleet-stale":
                raise RuntimeError("simulated fleet-stale error")
            return None

        stderr_buf = io.StringIO()
        with mock.patch("quota_watch._handle_alert", side_effect=boom_fleet), mock.patch("sys.stderr", stderr_buf):
            rc = run_live(db_path, state_dir, alert_cmd=None, now=t0, host="cloudbox", alert_stale_hosts="devbox")

        self.assertEqual(rc, 0)
        self.assertIn("quota-watch: fleet check failed: simulated fleet-stale error", stderr_buf.getvalue())
        # Confirm run was recorded
        conn = sqlite3.connect(db_path)
        try:
            runs = conn.execute("SELECT count(*) FROM quota_watch_runs").fetchone()[0]
            self.assertEqual(runs, 1)
        finally:
            conn.close()

    def test_run_live_outlook_stale_exception_isolated(self):
        """Exceptions in outlook-stale check write to stderr and do not abort verdict/recording."""
        state_dir = os.path.join(self.tmp_dir.name, "state_outlook_exc")
        os.makedirs(state_dir, exist_ok=True)
        db_path = os.path.join(self.tmp_dir.name, "db_outlook_exc.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        def boom_outlook(*args, **kwargs):
            if len(args) >= 3 and args[2] == "outlook-stale":
                raise RuntimeError("simulated outlook-stale error")
            return None

        stderr_buf = io.StringIO()
        pushed_file = os.path.join(self.tmp_dir.name, "dummy_pushed.json")
        with open(pushed_file, "w") as f:
            f.write("{}")

        with mock.patch("quota_watch._handle_alert", side_effect=boom_outlook), mock.patch("sys.stderr", stderr_buf):
            rc = run_live(db_path, state_dir, alert_cmd=None, now=t0, host="cloudbox", outlook_pushed_file=pushed_file)

        self.assertEqual(rc, 0)
        self.assertIn("quota-watch: fleet check failed: simulated outlook-stale error", stderr_buf.getvalue())
        # Confirm run was recorded
        conn = sqlite3.connect(db_path)
        try:
            runs = conn.execute("SELECT count(*) FROM quota_watch_runs").fetchone()[0]
            self.assertEqual(runs, 1)
        finally:
            conn.close()

    def test_load_inputs_and_run_live_host_filter(self):
        """load_inputs and newest-request query filter requests by host."""
        db_path = os.path.join(self.tmp_dir.name, "db_host.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        # host A (cloudbox) has backend=max cost=10.0
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('rA', ?, 'cloudbox', 'k', 'max', 10.0)",
            (t0 - 60000,),
        )
        # host B (devbox) has backend=max cost=50.0
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) VALUES ('rB', ?, 'devbox', 'k', 'max', 50.0)",
            (t0 - 60000,),
        )
        conn.commit()

        # Query with host='cloudbox'
        _, _, max_b_cb = load_inputs(conn, t0 - 3600000, host="cloudbox")
        b_key = ((t0 - 60000) // 300000) * 300000
        self.assertEqual(max_b_cb.get(b_key), 10.0)

        # Query with host='devbox'
        _, _, max_b_db = load_inputs(conn, t0 - 3600000, host="devbox")
        self.assertEqual(max_b_db.get(b_key), 50.0)
        conn.close()

    def test_replay_account_high_page_flag(self):
        """Replay account-high events carry page=yes/no depending on H0 < 1.0."""
        db_path = os.path.join(self.tmp_dir.name, "db_acct_page.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        # Tick t0: acct1 is 0.95, H0 = max(0, 0.98 - 0.95) = 0.03 (< 1.0) -> page=yes
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.95, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        events = replay(db_path, since_ms=t0, until_ms=t0)
        acct_events = [e for e in events if e.kind == "account-high"]
        self.assertEqual(len(acct_events), 1)
        self.assertTrue(acct_events[0].metrics["page"])
        self.assertIn("page=yes", str(acct_events[0]))

    def test_fixture_replay_dry_spell_2026_11_22(self):
        """Fixture replay: shortfall fires before 12:00 ET, pool-dry 12:00-12:30, clears 18:00-18:30."""
        fixture_path = _PKG_DIR / "testdata" / "dry-spell-2026-11-22.json.gz"
        self.assertTrue(fixture_path.exists(), f"Fixture not found: {fixture_path}")

        with gzip.open(fixture_path, "rt") as f:
            fixture = json.load(f)

        conn = sqlite3.connect(self.db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)

        # Insert samples
        sample_rows = [
            (ts, acc, None, None, u, None, None, r, None)
            for ts, acc, u, r in fixture["samples"]
        ]
        conn.executemany(
            "INSERT INTO quota_samples (ts, account, s, u5h, u7d, u7d_fable, fw, r7d, r5h) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            sample_rows,
        )

        # Synthesize requests and routes from spill_buckets and max_buckets
        req_rows = []
        route_rows = []
        host_name = "cloudbox"
        # spill_buckets: route.desired='max' AND requests.backend='vertex'
        for i, (b_ms, cost) in enumerate(fixture["spill_buckets"]):
            rid = f"spill_{i}"
            route_rows.append((rid, b_ms, None, None, "max", "vertex"))
            req_rows.append((rid, b_ms, host_name, None, "tag", "vertex", "model", 0, 0, 0, 0, cost, 200, 100))

        # max_buckets: requests.backend='max'
        for i, (b_ms, cost) in enumerate(fixture["max_buckets"]):
            rid = f"max_{i}"
            route_rows.append((rid, b_ms, None, None, "max", "max"))
            req_rows.append((rid, b_ms, host_name, None, "tag", "max", "model", 0, 0, 0, 0, cost, 200, 100))

        conn.executemany(
            "INSERT INTO route (request_id, ts, session_id, model, desired, chosen) VALUES (?, ?, ?, ?, ?, ?)",
            route_rows,
        )
        conn.executemany(
            "INSERT INTO requests (request_id, ts, host, session_id, attr_key, backend, model, input, output, cache_read, cache_write, cost_usd, status, duration_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            req_rows,
        )
        conn.commit()
        conn.close()

        # Replay window: 2026-11-20 19:00 ET to 2026-11-22 19:00 ET
        since_dt = datetime.datetime(2026, 11, 20, 19, 0, tzinfo=E)
        until_dt = datetime.datetime(2026, 11, 22, 19, 0, tzinfo=E)
        since_ms = int(since_dt.timestamp() * 1000)
        until_ms = int(until_dt.timestamp() * 1000)

        events = replay(self.db_path, since_ms=since_ms, until_ms=until_ms, host=host_name)

        # Assert: shortfall fires before 2026-11-22 12:00 ET
        short_fires = [
            e for e in events
            if e.kind == "shortfall" and e.action == "fire"
        ]
        self.assertTrue(len(short_fires) > 0, "Shortfall must fire during replay")
        nov22_1200_ms = int(datetime.datetime(2026, 11, 22, 12, 0, tzinfo=E).timestamp() * 1000)
        self.assertTrue(
            any(e.ts < nov22_1200_ms for e in short_fires),
            f"Shortfall must fire before 2026-11-22 12:00 ET, got: {[datetime.datetime.fromtimestamp(e.ts/1000, E).strftime('%Y-%m-%d %H:%M') for e in short_fires]}",
        )

        # Assert: pool-dry fires between 12:00 and 12:30 ET
        dry_fires = [
            e for e in events
            if e.kind == "pool-dry" and e.action == "fire"
        ]
        self.assertTrue(len(dry_fires) > 0, "Pool-dry must fire during replay")
        nov22_1230_ms = int(datetime.datetime(2026, 11, 22, 12, 30, tzinfo=E).timestamp() * 1000)
        self.assertTrue(
            any(nov22_1200_ms <= e.ts <= nov22_1230_ms for e in dry_fires),
            f"Pool-dry must fire between 12:00 and 12:30 ET, got: {[datetime.datetime.fromtimestamp(e.ts/1000, E).strftime('%Y-%m-%d %H:%M') for e in dry_fires]}",
        )

        # Assert: pool-dry clears between 18:00 and 18:30 ET
        dry_clears = [
            e for e in events
            if e.kind == "pool-dry" and e.action == "clear"
        ]
        self.assertTrue(len(dry_clears) > 0, "Pool-dry must clear during replay")
        nov22_1800_ms = int(datetime.datetime(2026, 11, 22, 18, 0, tzinfo=E).timestamp() * 1000)
        nov22_1830_ms = int(datetime.datetime(2026, 11, 22, 18, 30, tzinfo=E).timestamp() * 1000)
        self.assertTrue(
            any(nov22_1800_ms <= e.ts <= nov22_1830_ms for e in dry_clears),
            f"Pool-dry must clear between 18:00 and 18:30 ET, got: {[datetime.datetime.fromtimestamp(e.ts/1000, E).strftime('%Y-%m-%d %H:%M') for e in dry_clears]}",
        )

    def test_record_run_creates_tables_and_replaces_path(self):
        """record_run creates tables, inserts run row, and replaces forecast path."""
        db_path = os.path.join(self.tmp_dir.name, "record_run_test.db")
        T1 = 1700000000000
        path1: list[tuple[int, float]] = []
        forecast(2.0, 0.1, [], None, T1, path=path1)
        row1 = {
            "ts": T1,
            "h0": 2.0,
            "burn_h": 0.1,
            "burn_6h": 0.05,
            "burn_24h": 0.2,
            "spill_6h": 0.0,
            "spill_24h": 0.0,
            "k": 100.0,
            "zero_h": 0.0,
            "vertex_usd": 0.0,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "pool_n": 5,
            "source": "live",
        }
        quota_watch.record_run(db_path, row1, path1)

        conn = sqlite3.connect(db_path)
        runs = conn.execute("SELECT * FROM quota_watch_runs").fetchall()
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0][0], T1)
        self.assertEqual(runs[0][1], 2.0)
        self.assertEqual(runs[0][13], "live")
        self.assertIsNone(runs[0][14])

        fc = conn.execute("SELECT ts, headroom, run_ts FROM quota_forecast").fetchall()
        self.assertEqual(len(fc), 289)
        self.assertTrue(all(r[2] == T1 for r in fc))
        conn.close()

        # Second call with T2 replaces the path
        T2 = T1 + 300000
        path2: list[tuple[int, float]] = []
        forecast(1.9, 0.1, [], None, T2, path=path2)
        row2 = dict(row1, ts=T2, h0=1.9)
        quota_watch.record_run(db_path, row2, path2)

        conn = sqlite3.connect(db_path)
        runs = conn.execute("SELECT * FROM quota_watch_runs ORDER BY ts").fetchall()
        self.assertEqual(len(runs), 2)

        fc = conn.execute("SELECT ts, headroom, run_ts FROM quota_forecast").fetchall()
        self.assertEqual(len(fc), 289)
        self.assertTrue(all(r[2] == T2 for r in fc))
        conn.close()

    def test_record_run_readonly_db_warns_and_does_not_raise(self):
        """record_run on an unwritable DB path (directory) warns on stderr and does not raise."""
        bad_db = self.tmp_dir.name

        row = {
            "ts": 1700000000000,
            "h0": 1.0,
            "burn_h": 0.1,
            "burn_6h": 0.0,
            "burn_24h": 0.0,
            "spill_6h": 0.0,
            "spill_24h": 0.0,
            "k": None,
            "zero_h": 0.0,
            "vertex_usd": None,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "pool_n": 3,
            "source": "live",
        }
        import io
        stderr_cap = io.StringIO()
        orig_stderr = sys.stderr
        try:
            sys.stderr = stderr_cap
            quota_watch.record_run(bad_db, row, [(1700000000000, 1.0)])
        finally:
            sys.stderr = orig_stderr

        err = stderr_cap.getvalue()
        self.assertIn("quota-watch: could not record run:", err)

    def test_record_run_path_none_leaves_existing_forecast_intact(self):
        """record_run with path=None or empty path leaves existing forecast intact."""
        db_path = os.path.join(self.tmp_dir.name, "forecast_intact.db")
        T1 = 1700000000000
        path1 = [(T1, 2.0), (T1 + 300000, 1.9)]
        row1 = {
            "ts": T1,
            "h0": 2.0,
            "burn_h": 0.1,
            "burn_6h": 0.0,
            "burn_24h": 0.0,
            "spill_6h": 0.0,
            "spill_24h": 0.0,
            "k": None,
            "zero_h": 0.0,
            "vertex_usd": None,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "pool_n": 1,
            "source": "live",
        }
        quota_watch.record_run(db_path, row1, path=path1)

        conn = sqlite3.connect(db_path)
        fc_before = conn.execute("SELECT ts, headroom, run_ts FROM quota_forecast").fetchall()
        self.assertEqual(len(fc_before), 2)
        conn.close()

        # Second run with path=None leaves quota_forecast intact
        T2 = T1 + 300000
        row2 = dict(row1, ts=T2, h0=1.9)
        quota_watch.record_run(db_path, row2, path=None)

        conn = sqlite3.connect(db_path)
        fc_after = conn.execute("SELECT ts, headroom, run_ts FROM quota_forecast").fetchall()
        conn.close()
        self.assertEqual(fc_after, fc_before)

        # Third run with path=[] leaves quota_forecast intact
        T3 = T2 + 300000
        row3 = dict(row1, ts=T3, h0=1.8)
        quota_watch.record_run(db_path, row3, path=[])

        conn = sqlite3.connect(db_path)
        fc_after_empty = conn.execute("SELECT ts, headroom, run_ts FROM quota_forecast").fetchall()
        conn.close()
        self.assertEqual(fc_after_empty, fc_before)

    def test_run_live_recording_failure_still_succeeds(self):
        """run_live against a DB where record_run fails still returns 0 and prints summary."""
        conn = sqlite3.connect(self.db_path)
        conn.execute("PRAGMA journal_mode=DELETE")
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000100000
        for d in range(7):
            ts = t0 - (7 - d) * 86400 * 1000
            conn.execute(
                "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                (ts, "acct1", 0.50, ts + 86400 * 1000),
            )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        # Hold a RESERVED lock via BEGIN IMMEDIATE: readers proceed, writers fail with busy.
        lock_conn = sqlite3.connect(self.db_path)
        lock_conn.execute("BEGIN IMMEDIATE")

        import io
        stdout_cap = io.StringIO()
        stderr_cap = io.StringIO()
        orig_stdout = sys.stdout
        orig_stderr = sys.stderr
        try:
            sys.stdout = stdout_cap
            sys.stderr = stderr_cap
            with mock.patch.object(quota_watch, "RECORD_TIMEOUT_S", 0.05):
                rc = quota_watch.run_live(self.db_path, self.state_dir, now=t0 + 60000)
        finally:
            sys.stdout = orig_stdout
            sys.stderr = orig_stderr
            lock_conn.close()

        self.assertEqual(rc, 0)
        self.assertIn("quota-watch: could not record run:", stderr_cap.getvalue())
        self.assertIn("quota-watch T=", stdout_cap.getvalue())


class TestCliSubcommands(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory(prefix="qw-cli-")
        self.db_path = os.path.join(self.tmp_dir.name, "test.db")
        self.state_dir = os.path.join(self.tmp_dir.name, "state")
        os.makedirs(self.state_dir, exist_ok=True)
        conn = sqlite3.connect(self.db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        conn.close()

    def tearDown(self):
        self.tmp_dir.cleanup()

    def test_cli_quota_watch_subcommand(self):
        """llm-ledger quota-watch executes without taking writer lock."""
        # Lock file should NOT be acquired
        ret = llm_ledger.main(["quota-watch", "--db", self.db_path, "--state-dir", self.state_dir])
        self.assertEqual(ret, 0)
        # Verify no .lock file created
        lock_file = os.path.join(os.path.dirname(os.path.abspath(self.db_path)), ".lock")
        self.assertFalse(os.path.exists(lock_file))

    def test_cli_quota_replay_subcommand(self):
        """llm-ledger quota-replay executes with --since and --until."""
        ret = llm_ledger.main([
            "quota-replay",
            "--db", self.db_path,
            "--since", "2026-11-20",
            "--until", "2026-11-22",
        ])
        self.assertEqual(ret, 0)

    def test_cli_subcommands_host_arg(self):
        """llm-ledger quota-watch and quota-replay accept --host."""
        ret_qw = llm_ledger.main([
            "quota-watch",
            "--db", self.db_path,
            "--state-dir", self.state_dir,
            "--host", "customhost",
        ])
        self.assertEqual(ret_qw, 0)

        ret_qr = llm_ledger.main([
            "quota-replay",
            "--db", self.db_path,
            "--since", "2026-11-20",
            "--host", "customhost",
        ])
        self.assertEqual(ret_qr, 0)

    def test_cli_quota_watch_fleet_alerts_args(self):
        """quota-watch CLI accepts --alert-stale-hosts and --outlook-pushed-file."""
        ret = llm_ledger.main([
            "quota-watch",
            "--db", self.db_path,
            "--state-dir", self.state_dir,
            "--alert-stale-hosts", "devbox,macbox",
            "--outlook-pushed-file", os.path.join(self.state_dir, "pushed"),
        ])
        self.assertEqual(ret, 0)

    def test_replay_record_does_not_overwrite_live(self):
        """quota-replay --record does not overwrite an existing 'live' row for the same ts."""
        conn = sqlite3.connect(self.db_path)
        t0 = 1700000100000
        for d in range(7):
            ts = t0 - (7 - d) * 86400 * 1000
            conn.execute(
                "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                (ts, "acct1", 0.50, ts + 86400 * 1000),
            )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        # Pre-populate a 'live' row for t0
        conn.execute(
            """INSERT INTO quota_watch_runs (
                ts, h0, burn_h, burn_6h, burn_24h, spill_6h, spill_24h,
                k, zero_h, vertex_usd, next_refill_ts, next_refill_amt,
                pool_n, source)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (t0, 99.0, 0.0, 0.0, 0.0, 0.0, 0.0, None, 0.0, None, None, None, 1, "live"),
        )
        conn.commit()
        conn.close()

        since_str = datetime.datetime.fromtimestamp((t0 - 3600000) / 1000, tz=E).strftime("%Y-%m-%d %H:%M")
        until_str = datetime.datetime.fromtimestamp((t0 + 3600000) / 1000, tz=E).strftime("%Y-%m-%d %H:%M")
        import io
        stdout_cap = io.StringIO()
        orig_stdout = sys.stdout
        try:
            sys.stdout = stdout_cap
            ret = llm_ledger.main([
                "quota-replay",
                "--db", self.db_path,
                "--since", since_str,
                "--until", until_str,
                "--record",
            ])
        finally:
            sys.stdout = orig_stdout

        self.assertEqual(ret, 0)
        self.assertIn("recorded", stdout_cap.getvalue())

        conn = sqlite3.connect(self.db_path)
        row = conn.execute("SELECT ts, h0, source FROM quota_watch_runs WHERE ts = ?", (t0,)).fetchone()
        conn.close()
        self.assertIsNotNone(row)
        self.assertEqual(row[1], 99.0)
        self.assertEqual(row[2], "live")

    def test_replay_record_unwritable_db_returns_nonzero(self):
        """quota-replay --record returns 1 and warns on stderr when DB cannot be written."""
        conn = sqlite3.connect(self.db_path)
        conn.execute("PRAGMA journal_mode=DELETE")
        t0 = 1700000100000
        for d in range(7):
            ts = t0 - (7 - d) * 86400 * 1000
            conn.execute(
                "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                (ts, "acct1", 0.50, ts + 86400 * 1000),
            )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.50, t0 + 86400 * 1000),
        )
        conn.commit()
        conn.close()

        # Hold BEGIN IMMEDIATE to block record_replay_runs
        lock_conn = sqlite3.connect(self.db_path)
        lock_conn.execute("BEGIN IMMEDIATE")

        since_str = datetime.datetime.fromtimestamp((t0 - 3600000) / 1000, tz=E).strftime("%Y-%m-%d %H:%M")
        until_str = datetime.datetime.fromtimestamp((t0 + 3600000) / 1000, tz=E).strftime("%Y-%m-%d %H:%M")
        import io
        stderr_cap = io.StringIO()
        orig_stderr = sys.stderr
        try:
            sys.stderr = stderr_cap
            with mock.patch.object(quota_watch, "RECORD_TIMEOUT_S", 0.05):
                ret = llm_ledger.main([
                    "quota-replay",
                    "--db", self.db_path,
                    "--since", since_str,
                    "--until", until_str,
                    "--record",
                ])
        finally:
            sys.stderr = orig_stderr
            lock_conn.close()

        self.assertEqual(ret, 1)
        self.assertIn("quota-replay: could not record:", stderr_cap.getvalue())

    def test_parse_et_datetime(self):
        """parse_et_datetime handles naive dates, end_of_day, naive datetimes, DST, and offsets."""
        # Naive date (start of day)
        ts_start = parse_et_datetime("2026-11-20")
        dt_start = datetime.datetime.fromtimestamp(ts_start / 1000, tz=E)
        self.assertEqual(dt_start.strftime("%Y-%m-%d %H:%M:%S"), "2026-11-20 00:00:00")

        # Naive date with end_of_day_for_date=True (exclusive next midnight)
        ts_end = parse_et_datetime("2026-11-20", end_of_day_for_date=True)
        dt_end = datetime.datetime.fromtimestamp(ts_end / 1000, tz=E)
        self.assertEqual(dt_end.strftime("%Y-%m-%d %H:%M:%S"), "2026-11-21 00:00:00")

        # Naive datetime
        ts_dt = parse_et_datetime("2026-11-20 14:30")
        dt_val = datetime.datetime.fromtimestamp(ts_dt / 1000, tz=E)
        self.assertEqual(dt_val.strftime("%Y-%m-%d %H:%M"), "2026-11-20 14:30")

        # DST-period date (July is EDT -04:00)
        ts_dst = parse_et_datetime("2026-07-04")
        dt_dst = datetime.datetime.fromtimestamp(ts_dst / 1000, tz=E)
        self.assertEqual(dt_dst.strftime("%z"), "-0400")

        # Non-DST date (December is EST -05:00)
        ts_nodst = parse_et_datetime("2026-12-25")
        dt_nodst = datetime.datetime.fromtimestamp(ts_nodst / 1000, tz=E)
        self.assertEqual(dt_nodst.strftime("%z"), "-0500")

        # Explicit offset honoured
        ts_utc = parse_et_datetime("2026-11-20T19:00:00Z")
        dt_utc = datetime.datetime.fromtimestamp(ts_utc / 1000, tz=E)
        self.assertEqual(dt_utc.strftime("%Y-%m-%d %H:%M"), "2026-11-20 14:00")


class TestVerdictAndEpisodes(unittest.TestCase):
    """Tests for verdict determination, schema migration, backfill, and episode reporting."""

    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory(prefix="verdict-test-")

    def tearDown(self):
        self.tmp_dir.cleanup()

    def test_verdict_from_state(self):
        """verdict_from_state returns dry/tight/ample based on state flags; both set -> dry."""
        self.assertEqual(quota_watch.verdict_from_state({"pool_dry": True, "shortfall": True}), "dry")
        self.assertEqual(quota_watch.verdict_from_state({"pool_dry": True, "shortfall": False}), "dry")
        self.assertEqual(quota_watch.verdict_from_state({"pool_dry": False, "shortfall": True}), "tight")
        self.assertEqual(quota_watch.verdict_from_state({"pool_dry": False, "shortfall": False}), "ample")
        self.assertEqual(quota_watch.verdict_from_state({}), "ample")

    def test_ensure_verdict_column(self):
        """ensure_verdict_column adds verdict to an old-schema table and is idempotent."""
        db_path = os.path.join(self.tmp_dir.name, "db_ensure_verdict.db")
        conn = sqlite3.connect(db_path)
        conn.execute("""
            CREATE TABLE quota_watch_runs (
              ts INTEGER PRIMARY KEY,
              h0 REAL NOT NULL, burn_h REAL NOT NULL,
              burn_6h REAL, burn_24h REAL, spill_6h REAL, spill_24h REAL,
              k REAL, zero_h REAL NOT NULL, vertex_usd REAL,
              next_refill_ts INTEGER, next_refill_amt REAL,
              pool_n INTEGER NOT NULL, source TEXT NOT NULL
            )
        """)
        cols_before = [r[1] for r in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
        self.assertNotIn("verdict", cols_before)

        quota_watch.ensure_verdict_column(conn)
        cols_after = [r[1] for r in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
        self.assertIn("verdict", cols_after)

        # Idempotent: second call does not raise error and preserves schema
        quota_watch.ensure_verdict_column(conn)
        cols_idempotent = [r[1] for r in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
        self.assertIn("verdict", cols_idempotent)
        conn.close()

    def test_record_run_verdict_and_migration(self):
        """record_run writes verdict and handles migration on old-schema DB."""
        # 1. Normal record_run writes verdict
        db_path = os.path.join(self.tmp_dir.name, "db_rec_verdict.db")
        t0 = 1700000000000
        run_row = {
            "ts": t0,
            "h0": 2.5,
            "burn_h": 0.1,
            "zero_h": 0.0,
            "pool_n": 1,
            "source": "live",
            "verdict": "tight",
        }
        quota_watch.record_run(db_path, run_row)
        conn = sqlite3.connect(db_path)
        row = conn.execute("SELECT ts, verdict, source FROM quota_watch_runs WHERE ts = ?", (t0,)).fetchone()
        conn.close()
        self.assertIsNotNone(row)
        self.assertEqual(row[1], "tight")
        self.assertEqual(row[2], "live")

        # 2. Old-schema DB migration
        old_db_path = os.path.join(self.tmp_dir.name, "db_old_rec.db")
        conn = sqlite3.connect(old_db_path)
        conn.execute("""
            CREATE TABLE quota_watch_runs (
              ts INTEGER PRIMARY KEY,
              h0 REAL NOT NULL, burn_h REAL NOT NULL,
              burn_6h REAL, burn_24h REAL, spill_6h REAL, spill_24h REAL,
              k REAL, zero_h REAL NOT NULL, vertex_usd REAL,
              next_refill_ts INTEGER, next_refill_amt REAL,
              pool_n INTEGER NOT NULL, source TEXT NOT NULL
            )
        """)
        conn.execute(
            "INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, pool_n, source) VALUES (?, ?, ?, ?, ?, ?)",
            (t0 - 1000, 1.0, 0.0, 0.0, 1, "live"),
        )
        conn.commit()
        conn.close()

        run_row_migrated = {
            "ts": t0,
            "h0": 0.5,
            "burn_h": 0.2,
            "zero_h": 12.0,
            "pool_n": 1,
            "source": "live",
            "verdict": "dry",
        }
        quota_watch.record_run(old_db_path, run_row_migrated)
        conn = sqlite3.connect(old_db_path)
        row2 = conn.execute("SELECT ts, verdict FROM quota_watch_runs WHERE ts = ?", (t0,)).fetchone()
        conn.close()
        self.assertIsNotNone(row2)
        self.assertEqual(row2[1], "dry")

    def test_record_replay_runs_backfill(self):
        """record_replay_runs inserts new rows, fills NULL verdicts on existing rows, preserves existing verdicts."""
        db_path = os.path.join(self.tmp_dir.name, "db_replay_backfill.db")
        conn = sqlite3.connect(db_path)
        conn.execute("""
            CREATE TABLE quota_watch_runs (
              ts INTEGER PRIMARY KEY,
              h0 REAL NOT NULL, burn_h REAL NOT NULL,
              burn_6h REAL, burn_24h REAL, spill_6h REAL, spill_24h REAL,
              k REAL, zero_h REAL NOT NULL, vertex_usd REAL,
              next_refill_ts INTEGER, next_refill_amt REAL,
              pool_n INTEGER NOT NULL, source TEXT NOT NULL,
              verdict TEXT
            )
        """)
        ts_x = 1700000100000
        ts_y = 1700000200000
        ts_z = 1700000300000
        # X: live row with NULL verdict
        conn.execute(
            "INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, pool_n, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?)",
            (ts_x, 5.0, 0.1, 0.0, 1, "live", None),
        )
        # Y: live row with 'ample' verdict
        conn.execute(
            "INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, pool_n, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?)",
            (ts_y, 8.0, 0.0, 0.0, 1, "live", "ample"),
        )
        conn.commit()
        conn.close()

        row_x = (ts_x, 9.9, 0.0, None, None, None, None, None, 0.0, None, None, None, 1, "replay", "tight")
        row_y = (ts_y, 9.9, 0.0, None, None, None, None, None, 0.0, None, None, None, 1, "replay", "dry")
        row_z = (ts_z, 7.0, 0.0, None, None, None, None, None, 0.0, None, None, None, 1, "replay", "ample")

        import io
        stdout_cap = io.StringIO()
        orig_stdout = sys.stdout
        try:
            sys.stdout = stdout_cap
            res = quota_watch.record_replay_runs(db_path, [row_x, row_y, row_z])
        finally:
            sys.stdout = orig_stdout

        self.assertEqual(res, (1, 1))
        self.assertIn("quota-replay: recorded 1 rows, filled 1 verdicts", stdout_cap.getvalue())

        conn = sqlite3.connect(db_path)
        cur = conn.execute("SELECT ts, h0, source, verdict FROM quota_watch_runs ORDER BY ts")
        rows = {r[0]: r for r in cur.fetchall()}
        conn.close()

        # X: live row other columns unchanged, verdict filled with 'tight'
        self.assertEqual(rows[ts_x][1], 5.0)
        self.assertEqual(rows[ts_x][2], "live")
        self.assertEqual(rows[ts_x][3], "tight")

        # Y: live row other columns unchanged, verdict kept 'ample' (not overwritten)
        self.assertEqual(rows[ts_y][1], 8.0)
        self.assertEqual(rows[ts_y][2], "live")
        self.assertEqual(rows[ts_y][3], "ample")

        # Z: inserted replay row
        self.assertEqual(rows[ts_z][1], 7.0)
        self.assertEqual(rows[ts_z][2], "replay")
        self.assertEqual(rows[ts_z][3], "ample")

    def test_replay_records_verdicts_for_shortfall_span(self):
        """replay with record=True records 'tight' exactly for the shortfall span."""
        db_path = os.path.join(self.tmp_dir.name, "db_replay_shortfall.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        # Warmup samples: acct1 has usage 0.50 for 7 days
        for d in range(7):
            ts = t0 - (7 - d) * 86400 * 1000
            conn.execute(
                "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
                (ts, "acct1", 0.50, ts + 10 * 86400 * 1000),
            )
        # T1 (t0): acct1 hits 0.98 (CAP -> H0=0), burn exists -> shortfall fires -> tight
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0, "acct1", 0.98, t0 + 10 * 86400 * 1000),
        )
        # T2 (t0 + 5m): acct1 still at 0.98 -> shortfall remains -> tight
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0 + 300000, "acct1", 0.98, t0 + 10 * 86400 * 1000),
        )
        # T3 (t0 + 10m): acct1 usage drops to 0.10 -> H0=0.88, zero_h=0 -> shortfall clears -> ample
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, ?, ?, ?)",
            (t0 + 600000, "acct1", 0.10, t0 + 10 * 86400 * 1000),
        )
        conn.commit()
        conn.close()

        events = quota_watch.replay(db_path, since_ms=t0, until_ms=t0 + 600000, record=True)
        short_fires = [e for e in events if e.kind == "shortfall" and e.action == "fire"]
        short_clears = [e for e in events if e.kind == "shortfall" and e.action == "clear"]
        self.assertEqual(len(short_fires), 1)
        self.assertEqual(short_fires[0].ts, t0)
        self.assertEqual(len(short_clears), 1)
        self.assertEqual(short_clears[0].ts, t0 + 600000)

        conn = sqlite3.connect(db_path)
        rows = conn.execute("SELECT ts, verdict FROM quota_watch_runs ORDER BY ts").fetchall()
        conn.close()
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0], (t0, "tight"))
        self.assertEqual(rows[1], (t0 + 300000, "tight"))
        self.assertEqual(rows[2], (t0 + 600000, "ample"))

    def test_verdict_episodes_and_report(self):
        """verdict_episodes groups tight and dry episodes, sums actual spillover over [start, end+24h], marks open."""
        t0 = 1700000000000
        tight_start = t0 + 300000
        tight_end = t0 + 600000
        dry_start = tight_end + 48 * 3600 * 1000
        dry_end = dry_start

        r0 = (t0, 1.0, 0.0, None, None, None, None, None, 0.0, None, None, None, 1, "replay", "ample")
        r1 = (tight_start, 0.0, 0.5, None, None, None, None, None, 10.0, 50.0, None, None, 1, "replay", "tight")
        r2 = (tight_end, 0.0, 0.5, None, None, None, None, None, 10.0, 120.0, None, None, 1, "replay", "tight")
        r3 = (tight_end + 300000, 1.0, 0.0, None, None, None, None, None, 0.0, None, None, None, 1, "replay", "ample")
        r4 = (dry_start, 0.0, 0.5, None, None, None, None, None, 20.0, 200.0, None, None, 1, "replay", "dry")

        tight_24h_end = tight_end + 24 * 3600 * 1000
        spill_buckets = {
            tight_start - 300000: 999.0,   # before start: excluded
            tight_start: 10.0,              # at start: included
            tight_end: 25.0,                # at end: included
            tight_end + 12 * 3600 * 1000: 30.0,  # +12h: included
            tight_24h_end: 15.0,            # at +24h boundary: included
            tight_24h_end + 300000: 888.0, # after +24h: excluded
            dry_start: 42.0,                # during dry: included in dry episode
        }

        episodes = quota_watch.verdict_episodes([r0, r1, r2, r3, r4], spill_buckets)
        self.assertEqual(len(episodes), 2)

        # Episode 1: tight
        ep1 = episodes[0]
        self.assertEqual(ep1.verdict, "tight")
        self.assertEqual(ep1.start_ts, tight_start)
        self.assertEqual(ep1.end_ts, tight_end)
        self.assertAlmostEqual(ep1.duration_h, (tight_end - tight_start) / 3600000.0, places=4)
        self.assertEqual(ep1.peak_forecast_usd, 120.0)
        self.assertAlmostEqual(ep1.actual_spillover_usd, 10.0 + 25.0 + 30.0 + 15.0, places=2)
        self.assertFalse(ep1.is_open)

        # Episode 2: dry (open-ended)
        ep2 = episodes[1]
        self.assertEqual(ep2.verdict, "dry")
        self.assertEqual(ep2.start_ts, dry_start)
        self.assertEqual(ep2.end_ts, dry_end)
        self.assertAlmostEqual(ep2.duration_h, 0.0, places=4)
        self.assertEqual(ep2.peak_forecast_usd, 200.0)
        self.assertAlmostEqual(ep2.actual_spillover_usd, 42.0, places=2)
        self.assertTrue(ep2.is_open)

        # Formatting tests
        line1 = quota_watch.format_verdict_episode(ep1)
        self.assertIn("episode tight:", line1)
        self.assertIn("peak forecast $120", line1)
        self.assertIn("actual spillover (+24h) $80.00", line1)
        self.assertNotIn("open", line1)

        line2 = quota_watch.format_verdict_episode(ep2)
        self.assertIn("episode dry:", line2)
        self.assertIn("peak forecast $200", line2)
        self.assertIn("actual spillover (+24h) $42.00", line2)
        self.assertIn("open", line2)

    def test_ensure_verdict_column_duplicate_race(self):
        """ensure_verdict_column ignores 'duplicate column name' OperationalError from race."""
        db_path = os.path.join(self.tmp_dir.name, "db_race.db")
        real_conn = sqlite3.connect(db_path)
        real_conn.execute("CREATE TABLE quota_watch_runs (ts INT PRIMARY KEY, verdict TEXT)")

        class RaceConn:
            def execute(self, sql, *args, **kwargs):
                if "table_info" in sql:
                    # Simulate pragma returning without 'verdict'
                    cur = mock.MagicMock()
                    cur.fetchall.return_value = [(0, "ts", "INT", 0, None, 1)]
                    return cur
                return real_conn.execute(sql, *args, **kwargs)

        race_conn = RaceConn()
        # Should attempt ALTER TABLE, hit "duplicate column name: verdict", and suppress it.
        quota_watch.ensure_verdict_column(race_conn)

        class ErrorConn:
            def execute(self, sql, *args, **kwargs):
                if "table_info" in sql:
                    cur = mock.MagicMock()
                    cur.fetchall.return_value = []
                    return cur
                if "ALTER TABLE" in sql:
                    raise sqlite3.OperationalError("database is locked")
                return real_conn.execute(sql, *args, **kwargs)

        error_conn = ErrorConn()
        with self.assertRaises(sqlite3.OperationalError) as ctx:
            quota_watch.ensure_verdict_column(error_conn)
        self.assertIn("database is locked", str(ctx.exception))
        real_conn.close()

    def test_verdict_episodes_bucket_edge_flooring(self):
        """verdict_episodes floors start_ts to STEP_MS boundary so non-zero second timestamps include the first bucket."""
        base_tick = (1700000100000 // STEP_MS) * STEP_MS
        start_ts = base_tick + 123456
        r0 = (start_ts, 0.0, 0.5, None, None, None, None, None, 10.0, 50.0, None, None, 1, "replay", "tight")

        spill_buckets = {
            base_tick: 75.0,
        }
        episodes = quota_watch.verdict_episodes([r0], spill_buckets)
        self.assertEqual(len(episodes), 1)
        self.assertEqual(episodes[0].actual_spillover_usd, 75.0)

    def test_verdict_episodes_gap_splitting(self):
        """verdict_episodes splits an episode if consecutive rows of the same verdict are > STALE_INPUT_MS apart."""
        t0 = 1700000000000
        r1 = (t0, 0.0, 0.5, None, None, None, None, None, 10.0, 50.0, None, None, 1, "replay", "tight")
        r2 = (t0 + 300000, 0.0, 0.5, None, None, None, None, None, 10.0, 60.0, None, None, 1, "replay", "tight")
        gap_ts = t0 + 300000 + quota_watch.STALE_INPUT_MS + 60000
        r3 = (gap_ts, 0.0, 0.5, None, None, None, None, None, 10.0, 70.0, None, None, 1, "replay", "tight")

        episodes = quota_watch.verdict_episodes([r1, r2, r3])
        self.assertEqual(len(episodes), 2)
        self.assertEqual(episodes[0].start_ts, t0)
        self.assertEqual(episodes[0].end_ts, t0 + 300000)
        self.assertFalse(episodes[0].is_open)
        self.assertEqual(episodes[1].start_ts, gap_ts)
        self.assertEqual(episodes[1].end_ts, gap_ts)
        self.assertTrue(episodes[1].is_open)

    def test_format_verdict_episodes_header_non_additive(self):
        """format_verdict_episodes includes a header explaining per-episode [start, end+24h] evaluation and non-additivity."""
        t0 = 1700000000000
        r1 = (t0, 0.0, 0.5, None, None, None, None, None, 10.0, 50.0, None, None, 1, "replay", "tight")
        episodes = quota_watch.verdict_episodes([r1])
        lines = quota_watch.format_verdict_episodes(episodes)
        self.assertGreaterEqual(len(lines), 2)
        header = lines[0]
        self.assertIn("[start, end+24h]", header)
        self.assertIn("non-additive", header.lower())


class TestQuotaOutlook(unittest.TestCase):
    def test_format_line_templates(self):
        """format_line formats templates for ample, tight, dry, unknown with correct omissions."""
        # 1795455600000 -> 2026-11-23 12:40 ET
        # 1795608000372 -> 2026-11-25 07:00 ET (Wed)
        ts = 1795455600000
        refill_ts = 1795608000372

        # Ample full
        d = {
            "verdict": "ample",
            "ts": ts,
            "h0": 1.47,
            "next_refill_ts": refill_ts,
            "next_refill_amt": 0.9,
        }
        self.assertEqual(
            quota_watch.format_line(d),
            "quota@12:40: AMPLE · headroom 1.47 acct-wk · next refill Wed 07:00 ET (+0.90)",
        )

        # Ample without refill_ts
        d_no_refill = {"verdict": "ample", "ts": ts, "h0": 1.47, "next_refill_ts": None}
        self.assertEqual(
            quota_watch.format_line(d_no_refill),
            "quota@12:40: AMPLE · headroom 1.47 acct-wk",
        )

        # Ample without refill_amt
        d_no_amt = {"verdict": "ample", "ts": ts, "h0": 1.47, "next_refill_ts": refill_ts, "next_refill_amt": None}
        self.assertEqual(
            quota_watch.format_line(d_no_amt),
            "quota@12:40: AMPLE · headroom 1.47 acct-wk · next refill Wed 07:00 ET",
        )

        # Ample without h0
        d_no_h0 = {"verdict": "ample", "ts": ts, "h0": None, "next_refill_ts": refill_ts, "next_refill_amt": 0.9}
        self.assertEqual(
            quota_watch.format_line(d_no_h0),
            "quota@12:40: AMPLE · next refill Wed 07:00 ET (+0.90)",
        )

        # Tight full
        d_tight = {
            "verdict": "tight",
            "ts": ts,
            "h0": 1.47,
            "zero_h": 2.5,
            "next_refill_ts": refill_ts,
            "next_refill_amt": 0.9,
        }
        self.assertEqual(
            quota_watch.format_line(d_tight),
            "quota@12:40: TIGHT — Max forecast dry ~2.5h in next 24h (forecast over-predicts) · headroom 1.47 acct-wk · next refill Wed 07:00 ET (+0.90)",
        )

        # Tight without zero_h
        d_tight_no_zero = {
            "verdict": "tight",
            "ts": ts,
            "h0": 1.47,
            "zero_h": None,
            "next_refill_ts": refill_ts,
            "next_refill_amt": 0.9,
        }
        self.assertEqual(
            quota_watch.format_line(d_tight_no_zero),
            "quota@12:40: TIGHT · headroom 1.47 acct-wk · next refill Wed 07:00 ET (+0.90)",
        )

        # Dry full
        d_dry = {
            "verdict": "dry",
            "ts": ts,
            "h0": 0.05,
            "zero_h": 12.0,
            "next_refill_ts": refill_ts,
            "next_refill_amt": 0.9,
        }
        self.assertEqual(
            quota_watch.format_line(d_dry),
            "quota@12:40: DRY — Max forecast dry ~12.0h in next 24h (forecast over-predicts) · headroom 0.05 acct-wk · next refill Wed 07:00 ET (+0.90)",
        )

        # Unknown with ts
        d_unknown = {"verdict": "unknown", "ts": ts}
        self.assertEqual(
            quota_watch.format_line(d_unknown),
            "quota@12:40: unknown (outlook unavailable)",
        )

        # Unknown without ts (using now_ms)
        d_unknown_now = {"verdict": "unknown", "now_ms": ts}
        self.assertEqual(
            quota_watch.format_line(d_unknown_now),
            "quota@12:40: unknown (outlook unavailable)",
        )

    def test_format_line_length_and_no_dollars(self):
        """format_line line <= 200 bytes under extreme values and contains no dollars."""
        ts = 1795455600000
        refill_ts = 1795608000372
        for verdict in ("ample", "tight", "dry", "unknown"):
            d = {
                "verdict": verdict,
                "ts": ts,
                "h0": 1e100,
                "zero_h": 1e100,
                "next_refill_ts": refill_ts,
                "next_refill_amt": 1e100,
            }
            line = quota_watch.format_line(d)
            self.assertLessEqual(len(line.encode("utf-8")), 200)
            self.assertNotIn("$", line)

    def test_format_line_out_of_range_refill_ts_omits_refill_clause(self):
        """Out-of-range next_refill_ts omits refill clause instead of degrading line."""
        for bad_ts in (10**18, 10**25, -10**18):
            d = {
                "verdict": "ample",
                "ts": 1795455600000,
                "h0": 1.47,
                "next_refill_ts": bad_ts,
                "next_refill_amt": 0.9,
            }
            line = quota_watch.format_line(d)
            self.assertEqual(line, "quota@12:40: AMPLE · headroom 1.47 acct-wk")

    def test_safe_helpers_reject_bool(self):
        """_safe_int and _safe_float reject bool and return None."""
        self.assertIsNone(quota_watch._safe_int(True))
        self.assertIsNone(quota_watch._safe_int(False))
        self.assertIsNone(quota_watch._safe_float(True))
        self.assertIsNone(quota_watch._safe_float(False))
        self.assertEqual(quota_watch._safe_int(42), 42)
        self.assertEqual(quota_watch._safe_int("42"), 42)
        self.assertEqual(quota_watch._safe_float(3.14), 3.14)
        self.assertEqual(quota_watch._safe_float("3.14"), 3.14)

    def test_outlook_from_row_ts_null(self):
        """_outlook_from_row with ts=None returns unknown with error 'ts is NULL'."""
        row = (None, 1.47, 0.03, 0.0, None, None, "ample")
        res = quota_watch._outlook_from_row(row, now_ms=1795455600000)
        self.assertEqual(res["verdict"], "unknown")
        self.assertEqual(res["error"], "ts is NULL")

    def test_outlook_known_verdicts(self):
        """outlook returns exact contract keys, no error key, no vertex_usd, no $ for known verdicts."""
        import tempfile
        contract_keys = {
            "verdict", "ts", "age_s", "h0", "burn_h", "zero_h",
            "next_refill_ts", "next_refill_amt", "line"
        }
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                burn_6h REAL,
                burn_24h REAL,
                spill_6h REAL,
                spill_24h REAL,
                k REAL,
                zero_h REAL,
                vertex_usd REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                pool_n INTEGER,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            # ts = 1795455600000 (12:40 ET)
            ts = 1795455600000
            now_ms = ts + 140000  # age_s = 140
            refill_ts = 1795608000372

            for verdict in ("ample", "tight", "dry"):
                conn.execute("DELETE FROM quota_watch_runs")
                conn.execute("""INSERT INTO quota_watch_runs (
                    ts, h0, burn_h, zero_h, vertex_usd, next_refill_ts, next_refill_amt, pool_n, source, verdict
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", (
                    ts, 1.47, 0.036, 0.0 if verdict == "ample" else 2.5, 99.99, refill_ts, 0.9, 1, "live", verdict
                ))
                conn.commit()

                res = quota_watch.outlook(db=db_path, now_ms=now_ms)
                self.assertEqual(set(res.keys()), contract_keys)
                self.assertEqual(res["verdict"], verdict)
                self.assertEqual(res["ts"], ts)
                self.assertEqual(res["age_s"], 140)
                self.assertEqual(res["h0"], 1.47)
                self.assertEqual(res["burn_h"], 0.036)
                self.assertEqual(res["next_refill_ts"], refill_ts)
                self.assertEqual(res["next_refill_amt"], 0.9)
                self.assertNotIn("error", res)
                self.assertNotIn("vertex_usd", res)
                for k, v in res.items():
                    self.assertNotIn("$", str(v))
            conn.close()

    def test_outlook_stale(self):
        """outlook returns unknown with stale error when age_s > 1200."""
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                burn_6h REAL,
                burn_24h REAL,
                spill_6h REAL,
                spill_24h REAL,
                k REAL,
                zero_h REAL,
                vertex_usd REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                pool_n INTEGER,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            now_ms = ts + 1201 * 1000  # age_s = 1201 (> 1200)
            conn.execute("""INSERT INTO quota_watch_runs (
                ts, h0, burn_h, zero_h, vertex_usd, next_refill_ts, next_refill_amt, pool_n, source, verdict
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", (
                ts, 1.47, 0.036, 0.0, 99.99, None, None, 1, "live", "ample"
            ))
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=now_ms)
            self.assertEqual(res["verdict"], "unknown")
            self.assertEqual(res["age_s"], 1201)
            self.assertIn("error", res)
            self.assertIn("stale", res["error"])
            self.assertIn("age_s=1201", res["error"])
            self.assertEqual(res["line"], "quota@12:40: unknown (outlook unavailable)")

    def test_outlook_null_or_invalid_verdict(self):
        """outlook returns unknown when verdict is NULL or not in {ample, tight, dry}."""
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                burn_6h REAL,
                burn_24h REAL,
                spill_6h REAL,
                spill_24h REAL,
                k REAL,
                zero_h REAL,
                vertex_usd REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                pool_n INTEGER,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            now_ms = ts + 100000  # age_s = 100

            # NULL verdict
            conn.execute("""INSERT INTO quota_watch_runs (
                ts, h0, burn_h, zero_h, vertex_usd, next_refill_ts, next_refill_amt, pool_n, source, verdict
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", (
                ts, 1.47, 0.036, 0.0, 99.99, None, None, 1, "live", None
            ))
            conn.commit()

            res = quota_watch.outlook(db=db_path, now_ms=now_ms)
            self.assertEqual(res["verdict"], "unknown")
            self.assertEqual(res["age_s"], 100)
            self.assertIn("error", res)
            self.assertIn("verdict is NULL", res["error"])

            # Invalid verdict
            conn.execute("UPDATE quota_watch_runs SET verdict = 'bogus' WHERE ts = ?", (ts,))
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=now_ms)
            self.assertEqual(res["verdict"], "unknown")
            self.assertEqual(res["age_s"], 100)
            self.assertIn("error", res)
            self.assertIn("invalid verdict", res["error"])

    def test_outlook_no_rows_and_replay_only(self):
        """outlook returns unknown with 'no live rows' when empty or only replay rows exist."""
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                burn_6h REAL,
                burn_24h REAL,
                spill_6h REAL,
                spill_24h REAL,
                k REAL,
                zero_h REAL,
                vertex_usd REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                pool_n INTEGER,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            # Empty table
            res = quota_watch.outlook(db=db_path, now_ms=1795455600000)
            self.assertEqual(res["verdict"], "unknown")
            self.assertIsNone(res["ts"])
            self.assertIsNone(res["age_s"])
            self.assertIsNone(res["h0"])
            self.assertEqual(res["error"], "no live rows")

            # Only replay rows
            conn.execute("""INSERT INTO quota_watch_runs (
                ts, h0, burn_h, zero_h, vertex_usd, next_refill_ts, next_refill_amt, pool_n, source, verdict
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", (
                1795455600000, 1.47, 0.036, 0.0, 99.99, None, None, 1, "replay", "ample"
            ))
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=1795455600000)
            self.assertEqual(res["verdict"], "unknown")
            self.assertIsNone(res["ts"])
            self.assertEqual(res["error"], "no live rows")

    def test_outlook_missing_column_and_missing_table(self):
        """outlook catches missing verdict column or table and returns unknown + error."""
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            # Create table without verdict column (old schema)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                zero_h REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                source TEXT DEFAULT 'live'
            )""")
            conn.execute("INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         (1795455600000, 1.0, 0.1, 0.0, None, None, "live"))
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=1795455600000)
            self.assertEqual(res["verdict"], "unknown")
            self.assertIn("error", res)
            self.assertIn("verdict", res["error"])

        # DB without table at all
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("CREATE TABLE other_table (id INT)")
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=1795455600000)
            self.assertEqual(res["verdict"], "unknown")
            self.assertIn("error", res)
            self.assertIn("quota_watch_runs", res["error"])

    def test_outlook_nonexistent_db(self):
        """outlook returns unknown with error and does not create the DB file when it does not exist."""
        import tempfile
        import os
        nonexistent_dir = tempfile.mkdtemp()
        db_path = os.path.join(nonexistent_dir, "does_not_exist.db")
        try:
            res = quota_watch.outlook(db=db_path, now_ms=1795455600000)
            self.assertEqual(res["verdict"], "unknown")
            self.assertIn("error", res)
            self.assertFalse(os.path.exists(db_path))
        finally:
            if os.path.exists(db_path):
                os.remove(db_path)
            os.rmdir(nonexistent_dir)

    def test_outlook_readonly_rollback_retry(self):
        """outlook retries once on readonly/rollback OperationalError after sleeping 1s."""
        import tempfile
        from unittest import mock
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                zero_h REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            conn.execute("INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                         (ts, 1.47, 0.036, 0.0, None, None, "live", "ample"))
            conn.commit()
            conn.close()

            real_connect = sqlite3.connect
            attempts = 0

            def connect_with_transient_error(*args, **kwargs):
                nonlocal attempts
                attempts += 1
                if attempts == 1:
                    raise sqlite3.OperationalError("attempt to write a readonly database")
                return real_connect(*args, **kwargs)

            with mock.patch("sqlite3.connect", side_effect=connect_with_transient_error):
                with mock.patch("time.sleep") as mock_sleep:
                    res = quota_watch.outlook(db=db_path, now_ms=ts + 1000)
                    self.assertEqual(res["verdict"], "ample")
                    self.assertEqual(attempts, 2)
                    mock_sleep.assert_called_once_with(0.2)

            # Failure on both attempts gives up -> unknown with error
            attempts = 0

            def connect_always_fails(*args, **kwargs):
                nonlocal attempts
                attempts += 1
                raise sqlite3.OperationalError("cannot rollback - no transaction is active")

            with mock.patch("sqlite3.connect", side_effect=connect_always_fails):
                with mock.patch("time.sleep") as mock_sleep:
                    res = quota_watch.outlook(db=db_path, now_ms=ts + 1000)
                    self.assertEqual(res["verdict"], "unknown")
                    self.assertIn("error", res)
                    self.assertIn("rollback", res["error"].lower())
                    self.assertEqual(attempts, 2)
                    mock_sleep.assert_called_once_with(0.2)

    def test_outlook_nan_inf_stored_in_db(self):
        """outlook sanitizes NaN/inf/unparseable values to None, producing strict JSON without 'nan'/'inf'."""
        import tempfile
        import json
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                zero_h REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            # Insert NaN / Inf into floats and text into integers
            conn.execute(
                "INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source, verdict) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                (ts, float("nan"), float("inf"), float("-inf"), 1795608000372, float("nan"), "live", "tight")
            )
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=ts + 60000)
            self.assertEqual(res["verdict"], "tight")
            self.assertIsNone(res["h0"])
            self.assertIsNone(res["burn_h"])
            self.assertIsNone(res["zero_h"])
            self.assertIsNone(res["next_refill_amt"])
            self.assertEqual(res["ts"], ts)

            # Strict JSON check: parse_constant must not be called
            def _fail_const(c):
                raise ValueError(f"Unexpected constant in JSON: {c}")

            dumped = json.dumps(res, allow_nan=False)
            parsed = json.loads(dumped, parse_constant=_fail_const)
            self.assertIsNone(parsed["h0"])
            self.assertNotIn("nan", res["line"].lower())
            self.assertNotIn("inf", res["line"].lower())

    def test_outlook_clock_skew(self):
        """outlook treats age_s < -60 as unknown with error 'clock skew: age_s=N'."""
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                zero_h REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            now_ms = ts - 61000  # age_s = -61 (< -60)
            conn.execute("INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                         (ts, 1.47, 0.036, 0.0, None, None, "live", "ample"))
            conn.commit()
            conn.close()

            res = quota_watch.outlook(db=db_path, now_ms=now_ms)
            self.assertEqual(res["verdict"], "unknown")
            self.assertEqual(res["age_s"], -61)
            self.assertIn("error", res)
            self.assertIn("clock skew", res["error"])
            self.assertIn("age_s=-61", res["error"])

    def test_outlook_never_raises_on_corrupt_row_or_format_error(self):
        """outlook wraps row parsing and format_line so it never raises even on unexpected errors."""
        import tempfile
        from unittest import mock
        with tempfile.NamedTemporaryFile(suffix=".db") as tmp:
            db_path = tmp.name
            conn = sqlite3.connect(db_path)
            conn.execute("""CREATE TABLE quota_watch_runs (
                ts INTEGER PRIMARY KEY,
                h0 REAL,
                burn_h REAL,
                zero_h REAL,
                next_refill_ts INTEGER,
                next_refill_amt REAL,
                source TEXT DEFAULT 'live',
                verdict TEXT
            )""")
            ts = 1795455600000
            conn.execute("INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                         (ts, 1.47, 0.036, 0.0, None, None, "live", "ample"))
            conn.commit()
            conn.close()

            # Mock format_line to raise
            with mock.patch("quota_watch.format_line", side_effect=RuntimeError("format crashed")):
                res = quota_watch.outlook(db=db_path, now_ms=ts + 1000)
                self.assertIsInstance(res, dict)
                self.assertEqual(res["verdict"], "ample")
                self.assertIn("quota@", res["line"])



class TestOutlookFromJson(unittest.TestCase):
    """outlook_from_json: a host without a ledger (devbox) reads a copy of another
    host's quota-outlook JSON and re-derives age and staleness at read time."""

    CONTRACT = {
        "verdict", "ts", "age_s", "h0", "burn_h", "zero_h",
        "next_refill_ts", "next_refill_amt", "line",
    }
    TS = 1795455600000  # 12:40 ET

    def setUp(self):
        import tempfile
        self.tmpdir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.tmpdir.name, "cloudbox.json")

    def tearDown(self):
        self.tmpdir.cleanup()

    def _write(self, obj):
        with open(self.path, "w") as f:
            if isinstance(obj, str):
                f.write(obj)
            else:
                json.dump(obj, f)

    def _remote(self, verdict="tight", **over):
        d = {
            "verdict": verdict, "ts": self.TS, "age_s": 30, "h0": 1.47, "burn_h": 0.036,
            "zero_h": 2.5, "next_refill_ts": 1795608000372, "next_refill_amt": 0.9,
            "line": "remote line, not trusted",
        }
        d.update(over)
        return d

    def test_known_verdicts_recompute_age_and_line(self):
        for verdict in ("ample", "tight", "dry"):
            self._write(self._remote(verdict))
            res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 400_000)
            self.assertEqual(set(res.keys()), self.CONTRACT)
            self.assertEqual(res["verdict"], verdict)
            self.assertEqual(res["age_s"], 400)  # from ts at read time, not the remote age_s
            self.assertEqual(res["h0"], 1.47)
            self.assertEqual(res["line"], quota_watch.format_line(res))
            self.assertTrue(res["line"].startswith("quota@12:40: "))

    def test_fresh_copy_same_verdict_and_line_as_source(self):
        db_path = os.path.join(self.tmpdir.name, "source.db")
        conn = sqlite3.connect(db_path)
        conn.execute("""CREATE TABLE quota_watch_runs (
            ts INTEGER PRIMARY KEY,
            h0 REAL,
            burn_h REAL,
            zero_h REAL,
            next_refill_ts INTEGER,
            next_refill_amt REAL,
            source TEXT DEFAULT 'live',
            verdict TEXT
        )""")
        conn.execute("INSERT INTO quota_watch_runs (ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, source, verdict) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                     (self.TS, 1.47, 0.036, 2.5, 1795608000372, 0.9, "live", "tight"))
        conn.commit()
        conn.close()

        source = quota_watch.outlook(db=db_path, now_ms=self.TS + 60_000)
        self._write(source)
        copy_res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 60_000)

        self.assertEqual(copy_res["verdict"], source["verdict"])
        self.assertEqual(copy_res["line"], source["line"])
        self.assertEqual(copy_res["age_s"], source["age_s"])
        self.assertEqual(copy_res["h0"], source["h0"])

    def test_stale_reading_is_unknown(self):
        self._write(self._remote("ample"))
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 1201_000)
        self.assertEqual(res["verdict"], "unknown")
        self.assertIn("stale", res["error"])
        self.assertEqual(res["line"], "quota@12:40: unknown (outlook unavailable)")

    def test_future_reading_is_unknown(self):
        self._write(self._remote("ample"))
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS - 120_000)
        self.assertEqual(res["verdict"], "unknown")
        self.assertIn("clock skew", res["error"])

    def test_remote_unknown_stays_unknown(self):
        self._write(self._remote("unknown", error="no live rows"))
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 1000)
        self.assertEqual(res["verdict"], "unknown")
        self.assertIn("remote", res["error"])
        self.assertIn("no live rows", res["error"])

    def test_missing_file_is_unknown(self):
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS)
        self.assertEqual(res["verdict"], "unknown")
        self.assertEqual(res["error"], f"no published outlook at {self.path}")
        self.assertIn("quota@", res["line"])
        self.assertFalse(os.path.exists(self.path))

    def test_garbage_is_unknown(self):
        for bad in ("not json", "[1, 2]", json.dumps(self._remote("plenty")),
                    json.dumps(self._remote("ample", ts="soon")), json.dumps(self._remote("ample", ts=None))):
            self._write(bad)
            res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 1000)
            self.assertEqual(res["verdict"], "unknown", bad)
            self.assertIn("error", res)
            json.dumps(res, allow_nan=False)

    def test_non_finite_numbers_sanitized(self):
        self._write('{"verdict": "ample", "ts": %d, "h0": NaN, "burn_h": Infinity}' % self.TS)
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 1000)
        self.assertEqual(res["verdict"], "ample")
        self.assertIsNone(res["h0"])
        self.assertIsNone(res["burn_h"])
        json.dumps(res, allow_nan=False)

    def test_oversized_file_is_unknown(self):
        self._write(" " * (70 * 1024) + json.dumps(self._remote("ample")))
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 1000)
        self.assertEqual(res["verdict"], "unknown")
        self.assertIn("too large", res["error"])

    def test_extra_keys_ignored(self):
        """Extra keys (published_at, host_share_24h, fleet, source_host) are ignored."""
        extra = {
            "published_at": self.TS + 30000,
            "host_share_24h": {"cloudbox": 0.75, "devbox": 0.25},
            "fleet": {"devbox": {"share_24h": 0.25}},
            "source_host": "cloudbox",
            "custom_metadata": "foo",
        }
        self._write(self._remote("ample", **extra))
        res = quota_watch.outlook_from_json(self.path, now_ms=self.TS + 400_000)
        self.assertEqual(res["verdict"], "ample")
        self.assertEqual(set(res.keys()), self.CONTRACT)
        for k in extra:
            self.assertNotIn(k, res)

    def test_outlook_from_json_expands_tilde(self):
        """outlook_from_json expands user home directory (tilde) in path."""
        rel_name = "test_expand_outlook.json"
        home_path = os.path.expanduser(f"~/{rel_name}")
        self._write(self._remote("ample"))
        import shutil
        shutil.copyfile(self.path, home_path)
        try:
            res = quota_watch.outlook_from_json(f"~/{rel_name}", now_ms=self.TS + 1000)
            self.assertEqual(res["verdict"], "ample")
        finally:
            if os.path.exists(home_path):
                os.remove(home_path)

        res_missing = quota_watch.outlook_from_json(f"~/nonexistent_rel_{self.TS}.json", now_ms=self.TS)
        self.assertEqual(res_missing["verdict"], "unknown")
        self.assertFalse(res_missing["error"].startswith("no published outlook at ~"))
        self.assertTrue(res_missing["error"].startswith("no published outlook at /"))


class TestUsageSeatExclusionInK(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db_path = os.path.join(self.tmpdir.name, "ledger.db")
        self.state_dir = os.path.join(self.tmpdir.name, "state")
        os.makedirs(self.state_dir, exist_ok=True)
        # Align base timestamp to 5-min boundary
        self.T0 = 1795400100000  # divisible by 300000

    def tearDown(self):
        self.tmpdir.cleanup()

    def _seed_db(self, seat_tc_rows=(), pool_tc_rows=(), include_tc_table=True):
        conn = sqlite3.connect(self.db_path)
        if include_tc_table:
            import llm_ledger
            conn.executescript(llm_ledger.SCHEMA_SQL)
        else:
            # Minimal older schema without teamclaude_usage
            conn.executescript("""
                CREATE TABLE route (request_id TEXT PRIMARY KEY, ts INTEGER NOT NULL, session_id TEXT, model TEXT, desired TEXT, chosen TEXT);
                CREATE TABLE requests (request_id TEXT PRIMARY KEY, ts INTEGER NOT NULL, host TEXT NOT NULL, session_id TEXT, attr_key TEXT NOT NULL, backend TEXT, model TEXT, input INTEGER, output INTEGER, cache_read INTEGER, cache_write INTEGER, cost_usd REAL, status INTEGER, duration_ms INTEGER);
                CREATE TABLE quota_samples (ts INTEGER NOT NULL, account TEXT NOT NULL, s TEXT, u5h REAL, u7d REAL, u7d_fable REAL, fw INTEGER, r7d INTEGER, r5h INTEGER, PRIMARY KEY (ts, account));
                CREATE TABLE remote_hosts (host TEXT PRIMARY KEY, first_hour INTEGER, exported_through INTEGER, imported_at INTEGER NOT NULL);
            """)
        # Seed quota_samples: acct-a burns 0.60 over 1 hour (above K_MIN_BURN=0.5),
        # while usage-seat has u7d=NULL on every tick (auto-excluded).
        t1 = self.T0
        t2 = self.T0 + 30 * 60 * 1000
        t3 = self.T0 + 60 * 60 * 1000
        r7d = t3 + 3 * 24 * 3600 * 1000
        conn.executemany(
            "INSERT INTO quota_samples (ts, account, s, u5h, u7d, u7d_fable, fw, r7d, r5h) VALUES (?, ?, 'active', 0.1, ?, NULL, 0, ?, NULL)",
            [
                (t1, "acct-a", 0.10, r7d),
                (t1, "usage-seat", None, None),
                (t2, "acct-a", 0.40, r7d),
                (t2, "usage-seat", None, None),
                (t3, "acct-a", 0.70, r7d),
                (t3, "usage-seat", None, None),
            ],
        )
        # Seed requests (cloudbox Max $ total = $900 across the hour: $600 pool + $300 seat)
        conn.executemany(
            "INSERT INTO requests (request_id, ts, host, session_id, attr_key, backend, model, input, output, cache_read, cache_write, cost_usd, status, duration_ms) "
            "VALUES (?, ?, 'cloudbox', 'ses_1', 'ses_1', 'max', 'claude-opus-5-5', 100, 100, 0, 0, ?, 200, 100)",
            [
                ("r1", t1 + 60_000, 600.0),
                ("r2", t2 + 60_000, 300.0),
            ],
        )
        if include_tc_table:
            for idx, (ts, acct, cost) in enumerate(list(seat_tc_rows) + list(pool_tc_rows)):
                conn.execute(
                    "INSERT INTO teamclaude_usage (line_hash, ts, host, account, model, session_id, input, output, cache_read, cache_write_5m, cache_write_1h, cost_usd) "
                    "VALUES (?, ?, 'cloudbox', ?, 'claude-opus-5-5', 'ses_1', 100, 100, 0, 0, 0, ?)",
                    (f"h{idx}", ts, acct, cost),
                )
        conn.commit()
        conn.close()
        return t3

    def test_run_live_subtracts_auto_excluded_usage_seat_from_k(self):
        t2 = self.T0 + 30 * 60 * 1000
        T = self._seed_db(
            seat_tc_rows=[(t2 + 60_000, "usage-seat@example.com", 300.0)],
            pool_tc_rows=[(self.T0 + 60_000, "acct-a@example.com", 600.0)],
        )
        rc = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, alert_cmd=None,
            now=T + 60_000, host="cloudbox", alert_stale_hosts="",
        )
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.db_path)
        k = conn.execute("SELECT k FROM quota_watch_runs WHERE ts = ?", (T,)).fetchone()[0]
        conn.close()
        # Total Max $ = 900, usage-seat $ = 300 -> pool Max $ = 600; burn_7d = 0.60 -> k = 1000.0
        self.assertAlmostEqual(k, 1000.0, places=3)

    def test_run_live_partial_day1_coverage_smooth_transition(self):
        # Day 1: requests has $900 over 7d, teamclaude_usage only saw $100 of usage-seat so far.
        # k should smoothly drop from 900/0.6=1500 to 800/0.6=1333.33, NOT collapse to 0.
        t2 = self.T0 + 30 * 60 * 1000
        T = self._seed_db(
            seat_tc_rows=[(t2 + 60_000, "usage-seat@example.com", 100.0)],
            pool_tc_rows=[],
        )
        rc = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, alert_cmd=None,
            now=T + 60_000, host="cloudbox", alert_stale_hosts="",
        )
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.db_path)
        k = conn.execute("SELECT k FROM quota_watch_runs WHERE ts = ?", (T,)).fetchone()[0]
        conn.close()
        self.assertAlmostEqual(k, 800.0 / 0.6, places=3)

    def test_run_live_without_teamclaude_table_is_backwards_compatible(self):
        T = self._seed_db(include_tc_table=False)
        rc = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, alert_cmd=None,
            now=T + 60_000, host="cloudbox", alert_stale_hosts="",
        )
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.db_path)
        k = conn.execute("SELECT k FROM quota_watch_runs WHERE ts = ?", (T,)).fetchone()[0]
        conn.close()
        self.assertAlmostEqual(k, 900.0 / 0.6, places=3)

    def test_replay_subtracts_usage_seat_and_clamps_at_zero(self):
        t2 = self.T0 + 30 * 60 * 1000
        # Usage seat exceeds requests (e.g. slight pricing diff) -> clamped at 0.0
        T = self._seed_db(
            seat_tc_rows=[(t2 + 60_000, "usage-seat@example.com", 1200.0)],
        )
        quota_watch.replay(
            db=self.db_path, since_ms=T, until_ms=T,
            host="cloudbox", record=True,
        )
        conn = sqlite3.connect(self.db_path)
        k = conn.execute("SELECT k FROM quota_watch_runs WHERE ts = ?", (T,)).fetchone()[0]
        conn.close()
        self.assertEqual(k, 0.0)


class TestFleetK(unittest.TestCase):
    """Tests for Phase 2 fleet k (k_local / s) behind --fleet-k."""

    def setUp(self):
        self.tmp_dir = tempfile.TemporaryDirectory()
        self.db_path = os.path.join(self.tmp_dir.name, "ledger.db")
        self.state_dir = os.path.join(self.tmp_dir.name, "state")
        self.map_path = os.path.join(self.tmp_dir.name, "account-map.json")
        # Hour-aligned base timestamp
        self.H0 = 1796000400000 - (1796000400000 % quota_watch.HOUR_MS)

    def tearDown(self):
        self.tmp_dir.cleanup()

    def _write_map(self, data: dict) -> str:
        with open(self.map_path, "w", encoding="utf-8") as f:
            json.dump(data, f)
        return self.map_path

    def _seed_fleet_db(
        self,
        local_tokens: int = 1_000_000,
        remote_rows: list[tuple[str, int, str, int]] | None = None,
        tc_hourly_rows: list[tuple[int, str, int]] | None = None,
        wm_lag_ms: int = quota_watch.HOUR_MS,
        spill_usd: float = 600.0,
    ) -> int:
        """Seed a minimal DB with 0.6 acct-wk burn, $600 local Max, optional spill, and fleet tables."""
        T = self.H0 + 2 * quota_watch.HOUR_MS
        t_prev = T - 30 * 60 * 1000
        h_data = self.H0  # inside [W_end - 7d, W_end)
        wm = T - wm_lag_ms

        conn = sqlite3.connect(self.db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        # Active pool member 'alice' burns 0.6 acct-wk; 'seat' has all-null u7d (auto-excluded)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'alice', 0.10, ?)",
            (t_prev, T + 48 * quota_watch.HOUR_MS),
        )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'alice', 0.70, ?)",
            (T, T + 48 * quota_watch.HOUR_MS),
        )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'seat', NULL, NULL)",
            (t_prev,),
        )
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'seat', NULL, NULL)",
            (T,),
        )
        # Local Max $ = 600 -> k_local = 600 / 0.6 = 1000.0
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, model, cost_usd) "
            "VALUES ('req-max', ?, 'cloudbox', 's1', 'max', 'claude-opus-5-5', 600.0)",
            (t_prev + 60_000,),
        )
        if spill_usd > 0:
            conn.execute(
                "INSERT INTO route (request_id, ts, desired, chosen) VALUES ('req-spill', ?, 'max', 'vertex')",
                (t_prev + 60_000,),
            )
            conn.execute(
                "INSERT INTO requests (request_id, ts, host, attr_key, backend, model, cost_usd) "
                "VALUES ('req-spill', ?, 'cloudbox', 's1', 'vertex', 'claude-opus-5-5', ?)",
                (t_prev + 60_000, spill_usd),
            )
        # Local hourly Max tokens (input only for clean exact opus_list_cost math)
        conn.execute(
            "INSERT INTO hourly (hour, attr_key, backend, model, n, input, output, cache_read, cache_write, cost_usd) "
            "VALUES (?, 's1', 'max', 'claude-opus-5-5', 10, ?, 0, 0, 0, 600.0)",
            (h_data, local_tokens),
        )
        for h_ts, acct, inp in (tc_hourly_rows or []):
            conn.execute(
                "INSERT INTO teamclaude_hourly (hour, host, account, model, n, input, output, cache_read, cache_write_5m, cache_write_1h, cost_usd) "
                "VALUES (?, 'cloudbox', ?, 'claude-opus-5-5', 1, ?, 0, 0, 0, 0, 0.0)",
                (h_ts, acct, inp),
            )
        conn.execute(
            "INSERT INTO remote_hosts (host, first_hour, exported_through, imported_at) VALUES ('devbox', ?, ?, ?)",
            (h_data - 7 * 24 * quota_watch.HOUR_MS, wm, T),
        )
        for r_host, h_ts, r_acct, inp in (remote_rows or []):
            conn.execute(
                "INSERT INTO remote_hourly (host, hour, account, backend, model, requests, input, output, cache_read, cache_write_5m, cache_write_1h, cost_usd) "
                "VALUES (?, ?, ?, 'max', 'claude-opus-5-5', 10, ?, 0, 0, 0, 0, 0.0)",
                (r_host, h_ts, r_acct, inp),
            )
        conn.commit()
        conn.close()
        return T

    def test_fleet_k_calculation_and_vertex_usd_uses_local_k(self):
        """With s=0.25, k_fleet = 4*k_local; burn_rate uses k_fleet, vertex_usd keeps k_local."""
        # local=1M, remote=3M -> s = 0.25 -> k_fleet = 1000 / 0.25 = 4000
        T = self._seed_fleet_db(
            local_tokens=1_000_000,
            remote_rows=[("devbox", self.H0, "alice@example.com", 3_000_000)],
            spill_usd=600.0,
        )
        self._write_map({"alice@example.com": "alice", "seat@example.com": None})

        # 1. --fleet-k OFF: k_scope='local', k_fleet still recorded, burn_h uses k_local=1000
        # burn_6h=0.6, spill_6h=600 -> B_local = (0.6 + 600/1000) / 6 = 0.20/h
        rc = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, now=T + 60_000,
            host="cloudbox", alert_stale_hosts="", fleet_k=False, account_map=self.map_path,
        )
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.db_path)
        row_off = conn.execute(
            "SELECT burn_h, k, zero_h, vertex_usd, k_fleet, k_scope FROM quota_watch_runs WHERE ts = ?",
            (T,),
        ).fetchone()
        conn.close()
        self.assertAlmostEqual(row_off[0], 0.20, places=5)
        self.assertAlmostEqual(row_off[1], 1000.0, places=3)
        self.assertAlmostEqual(row_off[4], 4000.0, places=3)
        self.assertEqual(row_off[5], "local(fleet)")

        # 2. --fleet-k ON: k_scope='fleet', burn_h uses k_fleet=4000 -> B_fleet = (0.6 + 600/4000)/6 = 0.125/h
        # vertex_usd MUST still use k_local=1000 (zero_h * B_fleet * 1000)
        rc = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, now=T + 60_000,
            host="cloudbox", alert_stale_hosts="", fleet_k=True, account_map=self.map_path,
        )
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.db_path)
        row_on = conn.execute(
            "SELECT burn_h, k, zero_h, vertex_usd, k_fleet, k_scope FROM quota_watch_runs WHERE ts = ?",
            (T,),
        ).fetchone()
        conn.close()
        self.assertAlmostEqual(row_on[0], 0.125, places=5)
        self.assertAlmostEqual(row_on[1], 1000.0, places=3)
        self.assertAlmostEqual(row_on[3], row_on[2] * row_on[0] * 1000.0, places=3)
        self.assertAlmostEqual(row_on[4], 4000.0, places=3)
        self.assertEqual(row_on[5], "fleet")

    def test_fleet_k_account_map_ignore_unmapped_and_non_pool(self):
        """Explicit null ignores silently; unmapped warns once & excluded; non-pool excluded; local seat subtracted."""
        T = self._seed_fleet_db(
            local_tokens=1_200_000,
            tc_hourly_rows=[(self.H0, "seat@example.com", 200_000)],  # subtracted -> local_u = 1M
            remote_rows=[
                ("devbox", self.H0, "alice@example.com", 1_000_000),   # mapped & in pool -> counted
                ("devbox", self.H0, "seat@example.com", 5_000_000),    # mapped to None -> ignored silently
                ("devbox", self.H0, "mystery@example.com", 9_000_000), # unmapped -> warn & excluded
                ("devbox", self.H0, "ghost@example.com", 4_000_000),   # mapped, not in pool -> excluded
            ],
            spill_usd=0.0,
        )
        self._write_map({
            "alice@example.com": "alice",
            "seat@example.com": None,
            "ghost@example.com": "ghost",
        })
        stderr_buf = io.StringIO()
        with unittest.mock.patch("sys.stderr", stderr_buf):
            rc = quota_watch.run_live(
                db=self.db_path, state_dir=self.state_dir, now=T + 60_000,
                host="cloudbox", alert_stale_hosts="", fleet_k=True, account_map=self.map_path,
            )
        self.assertEqual(rc, 0)
        err = stderr_buf.getvalue()
        self.assertIn("mystery@example.com", err)
        self.assertNotIn("seat@example.com", err)
        self.assertNotIn("ghost@example.com", err)

        # local_u = 1M (1.2M - 0.2M), remote_u = 1M (only alice) -> s = 0.5 -> k_fleet = 2000
        conn = sqlite3.connect(self.db_path)
        row = conn.execute(
            "SELECT k, k_fleet, k_scope FROM quota_watch_runs WHERE ts = ?", (T,)
        ).fetchone()
        conn.close()
        self.assertAlmostEqual(row[0], 1000.0, places=3)
        self.assertAlmostEqual(row[1], 2000.0, places=3)
        self.assertEqual(row[2], "fleet")

    def test_fleet_k_hold_48h_on_watermark_lag_then_fallback(self):
        """Holds last good k_fleet for 48h when watermark lags >3h without refreshing ts, then falls back."""
        acct_map = {"alice@example.com": "alice"}
        local_u = {self.H0: 100.0}
        remote_u = {"alice@example.com": {self.H0: 300.0}}
        T0 = self.H0 + 2 * quota_watch.HOUR_MS

        # Fresh watermark (1h lag <= 3h): s=0.25 -> k_fleet=4000
        k_burn, k_fleet, scope, hold = quota_watch.resolve_fleet_k(
            k_local=1000.0,
            T=T0,
            remote_watermarks={"devbox": T0 - quota_watch.HOUR_MS},
            local_max_units=local_u,
            local_tc_acct_units={},
            remote_max_acct_units=remote_u,
            account_map=acct_map,
            active_pool_accounts={"alice"},
            excluded_accounts=set(),
            hold_state=None,
            fleet_k_enabled=True,
        )
        self.assertEqual(scope, "fleet")
        self.assertAlmostEqual(k_burn, 4000.0)
        self.assertAlmostEqual(k_fleet, 4000.0)
        self.assertEqual(hold, {"k_fleet": 4000.0, "ts": T0})

        # Watermark lags 10h (>3h), hold is 10h old (<=48h): hold k_fleet, ts NOT refreshed
        T1 = T0 + 10 * quota_watch.HOUR_MS
        k_burn1, k_fleet1, scope1, hold1 = quota_watch.resolve_fleet_k(
            k_local=1000.0,
            T=T1,
            remote_watermarks={"devbox": T0 - quota_watch.HOUR_MS},
            local_max_units=local_u,
            local_tc_acct_units={},
            remote_max_acct_units=remote_u,
            account_map=acct_map,
            active_pool_accounts={"alice"},
            excluded_accounts=set(),
            hold_state=hold,
            fleet_k_enabled=True,
        )
        self.assertEqual(scope1, "fleet-held")
        self.assertAlmostEqual(k_burn1, 4000.0)
        self.assertAlmostEqual(k_fleet1, 4000.0)
        self.assertEqual(hold1["ts"], T0)

        # Watermark still lags at 49h (>48h): hold expires, fall back to k_local
        T2 = T0 + 49 * quota_watch.HOUR_MS
        k_burn2, k_fleet2, scope2, hold2 = quota_watch.resolve_fleet_k(
            k_local=1000.0,
            T=T2,
            remote_watermarks={"devbox": T0 - quota_watch.HOUR_MS},
            local_max_units=local_u,
            local_tc_acct_units={},
            remote_max_acct_units=remote_u,
            account_map=acct_map,
            active_pool_accounts={"alice"},
            excluded_accounts=set(),
            hold_state=hold1,
            fleet_k_enabled=True,
        )
        self.assertEqual(scope2, "local")
        self.assertAlmostEqual(k_burn2, 1000.0)
        self.assertIsNone(k_fleet2)
        self.assertIsNone(hold2)

    def test_quota_watch_runs_k_fleet_k_scope_last_columns_and_migration(self):
        """k_fleet and k_scope are columns 15 and 16 (after verdict at 14); migration is idempotent."""
        old_db = os.path.join(self.tmp_dir.name, "old.db")
        conn = sqlite3.connect(old_db)
        conn.execute("""
            CREATE TABLE quota_watch_runs (
              ts INTEGER PRIMARY KEY,
              h0 REAL NOT NULL, burn_h REAL NOT NULL,
              burn_6h REAL, burn_24h REAL, spill_6h REAL, spill_24h REAL,
              k REAL, zero_h REAL NOT NULL, vertex_usd REAL,
              next_refill_ts INTEGER, next_refill_amt REAL,
              pool_n INTEGER NOT NULL, source TEXT NOT NULL, verdict TEXT
            )
        """)
        quota_watch.ensure_quota_watch_columns(conn)
        cols = [r[1] for r in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
        self.assertEqual(cols[14], "verdict")
        self.assertEqual(cols[15], "k_fleet")
        self.assertEqual(cols[16], "k_scope")
        self.assertEqual(len(cols), 17)
        # Idempotent
        quota_watch.ensure_quota_watch_columns(conn)
        cols2 = [r[1] for r in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
        self.assertEqual(cols, cols2)
        conn.close()

    def test_replay_fleet_k_flag_changes_burn_and_records_columns(self):
        """replay --fleet-k reduces burn_h during spill and persists k_fleet/k_scope on record=True."""
        T = self._seed_fleet_db(
            local_tokens=1_000_000,
            remote_rows=[("devbox", self.H0, "alice@example.com", 3_000_000)],
            spill_usd=600.0,
        )
        self._write_map({"alice@example.com": "alice"})
        quota_watch.replay(
            db=self.db_path, since_ms=T, until_ms=T, host="cloudbox",
            record=True, fleet_k=True, account_map=self.map_path,
        )
        conn = sqlite3.connect(self.db_path)
        row = conn.execute(
            "SELECT burn_h, k, k_fleet, k_scope FROM quota_watch_runs WHERE ts = ?", (T,)
        ).fetchone()
        conn.close()
        self.assertAlmostEqual(row[0], 0.125, places=5)
        self.assertAlmostEqual(row[1], 1000.0, places=3)
        self.assertAlmostEqual(row[2], 4000.0, places=3)
        self.assertEqual(row[3], "fleet")

    def test_fleet_k_clips_window_to_remote_coverage_and_ignores_sleeping_mac(self):
        """Window start clips to remote first_hour; sleeping non-required host (mac) does not trigger hold."""
        acct_map = {"alice@example.com": "alice"}
        T = self.H0 + 48 * quota_watch.HOUR_MS
        # Local has 900 units BEFORE remote coverage started, and 100 units AFTER.
        # Remote (devbox) starts at H0 and has 300 units in [H0, T).
        # With clipping to first_hour=H0, s = 100 / (100 + 300) = 0.25 -> k_fleet = 4000.
        # Without clipping, s would be 1000 / 1300 = 0.77.
        local_u = {
            self.H0 - 24 * quota_watch.HOUR_MS: 900.0,
            self.H0 + quota_watch.HOUR_MS: 100.0,
        }
        remote_u = {"alice@example.com": {self.H0 + quota_watch.HOUR_MS: 300.0}}
        k_burn, k_fleet, scope, _ = quota_watch.resolve_fleet_k(
            k_local=1000.0,
            T=T,
            remote_watermarks={
                "devbox": (self.H0, T - quota_watch.HOUR_MS),
                "mac": (self.H0, T - 20 * quota_watch.HOUR_MS),  # asleep 20h
            },
            local_max_units=local_u,
            local_tc_acct_units={},
            remote_max_acct_units=remote_u,
            account_map=acct_map,
            active_pool_accounts={"alice"},
            excluded_accounts=set(),
            hold_state=None,
            fleet_k_enabled=True,
            required_hosts=["devbox"],
        )
        self.assertEqual(scope, "fleet")
        self.assertAlmostEqual(k_burn, 4000.0, places=3)
        self.assertAlmostEqual(k_fleet, 4000.0, places=3)

    def test_fleet_k_keeps_hold_on_empty_pool_unmatched_remote_or_tiny_share(self):
        """Empty pool, unmatched remote rows, or s < 1% must not overwrite a valid hold."""
        acct_map = {"alice@example.com": "alice"}
        T = self.H0 + 48 * quota_watch.HOUR_MS
        existing_hold = {"k_fleet": 2500.0, "ts": T - quota_watch.HOUR_MS}
        wms = {"devbox": (self.H0, T - quota_watch.HOUR_MS)}

        # 1. Empty pool -> keep hold
        kb, kf, sc, h = quota_watch.resolve_fleet_k(
            k_local=1000.0, T=T, remote_watermarks=wms,
            local_max_units={self.H0: 100.0}, local_tc_acct_units={},
            remote_max_acct_units={"alice@example.com": {self.H0: 300.0}},
            account_map=acct_map, active_pool_accounts=set(), excluded_accounts=set(),
            hold_state=existing_hold, fleet_k_enabled=True, required_hosts=["devbox"],
        )
        self.assertEqual(sc, "fleet-held")
        self.assertAlmostEqual(kb, 2500.0)
        self.assertEqual(h["ts"], existing_hold["ts"])

        # 2. Remote has non-ignored rows but none match active pool -> keep hold
        kb2, kf2, sc2, h2 = quota_watch.resolve_fleet_k(
            k_local=1000.0, T=T, remote_watermarks=wms,
            local_max_units={self.H0: 100.0}, local_tc_acct_units={},
            remote_max_acct_units={"alice@example.com": {self.H0: 300.0}},
            account_map=acct_map, active_pool_accounts={"bob"}, excluded_accounts=set(),
            hold_state=existing_hold, fleet_k_enabled=True, required_hosts=["devbox"],
        )
        self.assertEqual(sc2, "fleet-held")
        self.assertAlmostEqual(kb2, 2500.0)
        self.assertEqual(h2["ts"], existing_hold["ts"])

        # 3. Tiny share s = 0.005 (< 0.01 floor) -> keep hold
        kb3, kf3, sc3, h3 = quota_watch.resolve_fleet_k(
            k_local=1000.0, T=T, remote_watermarks=wms,
            local_max_units={self.H0: 1.0}, local_tc_acct_units={},
            remote_max_acct_units={"alice@example.com": {self.H0: 199.0}},
            account_map=acct_map, active_pool_accounts={"alice"}, excluded_accounts=set(),
            hold_state=existing_hold, fleet_k_enabled=True, required_hosts=["devbox"],
        )
        self.assertEqual(sc3, "fleet-held")
        self.assertAlmostEqual(kb3, 2500.0)
        self.assertEqual(h3["ts"], existing_hold["ts"])

    def test_run_live_persists_fleet_k_hold_across_ticks_in_state_json(self):
        """Two consecutive run_live calls carry fleet_k_hold through state.json when devbox lags."""
        T1 = self._seed_fleet_db(
            local_tokens=1_000_000,
            remote_rows=[("devbox", self.H0, "alice@example.com", 3_000_000)],
            spill_usd=600.0,
        )
        self._write_map({"alice@example.com": "alice"})

        rc1 = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, now=T1 + 60_000,
            host="cloudbox", alert_stale_hosts="devbox", fleet_k=True, account_map=self.map_path,
        )
        self.assertEqual(rc1, 0)
        with open(os.path.join(self.state_dir, "state.json"), "r", encoding="utf-8") as f:
            st1 = json.load(f)
        self.assertAlmostEqual(st1["fleet_k_hold"]["k_fleet"], 4000.0, places=3)
        self.assertEqual(st1["fleet_k_hold"]["ts"], T1)

        # Advance 5h without advancing devbox's exported_through (>3h lag, <=48h hold)
        T2 = T1 + 5 * quota_watch.HOUR_MS
        conn = sqlite3.connect(self.db_path)
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'alice', 0.72, ?)",
            (T2, T2 + 48 * quota_watch.HOUR_MS),
        )
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, model, cost_usd) "
            "VALUES ('req-max-2', ?, 'cloudbox', 's1', 'max', 'claude-opus-5-5', 20.0)",
            (T2 - 60_000,),
        )
        conn.commit()
        conn.close()

        rc2 = quota_watch.run_live(
            db=self.db_path, state_dir=self.state_dir, now=T2 + 60_000,
            host="cloudbox", alert_stale_hosts="devbox", fleet_k=True, account_map=self.map_path,
        )
        self.assertEqual(rc2, 0)
        conn = sqlite3.connect(self.db_path)
        row2 = conn.execute(
            "SELECT k_fleet, k_scope FROM quota_watch_runs WHERE ts = ?", (T2,)
        ).fetchone()
        conn.close()
        self.assertAlmostEqual(row2[0], 4000.0, places=3)
        self.assertEqual(row2[1], "fleet-held")
        with open(os.path.join(self.state_dir, "state.json"), "r", encoding="utf-8") as f:
            st2 = json.load(f)
        self.assertEqual(st2["fleet_k_hold"]["ts"], T1)  # not refreshed


class TestEnterpriseSeatNoDoubleSubtract(unittest.TestCase):
    def test_skips_reclassified_enterprise_seat_in_tc_buckets_and_fleet_inputs(self):
        with tempfile.TemporaryDirectory() as td:
            db_path = os.path.join(td, "ledger.db")
            conn = llm_ledger.open_ledger_db(db_path)
            try:
                t0 = 1_796_083_200_000  # hour-aligned
                conn.executemany(
                    "INSERT INTO teamclaude_usage (line_hash, ts, host, account, model, session_id, input, output, cache_read, cache_write_5m, cache_write_1h, cost_usd) "
                    "VALUES (?, ?, 'cloudbox', ?, 'claude-opus-5-5', 's1', 100, 200, 0, 0, 0, ?)",
                    [
                        ("h1", t0 + 1000, "alice@seat.example.com", 50.0),
                        ("h2", t0 + 2000, "bob@example.com", 30.0),
                    ],
                )
                conn.executemany(
                    "INSERT INTO teamclaude_hourly (hour, host, account, model, n, input, output, cache_read, cache_write_5m, cache_write_1h, cost_usd) "
                    "VALUES (?, 'cloudbox', ?, 'claude-opus-5-5', 1, 100, 200, 0, 0, 0, ?)",
                    [
                        (t0, "alice@seat.example.com", 50.0),
                        (t0, "bob@example.com", 30.0),
                    ],
                )
                conn.commit()

                # Before reclassification: alice is included in buckets so it gets subtracted
                b_before = quota_watch.load_teamclaude_account_buckets(conn, t0 - 1000, host="cloudbox")
                self.assertIn("alice", b_before)
                _, _, tc_before, _ = quota_watch.load_fleet_max_units(conn, t0 - 1000, host="cloudbox")
                self.assertIn("alice", tc_before)

                # After reclassification: ingest_state has enterprise_seat_reclassified_ts -> skip alice
                conn.execute(
                    "INSERT OR REPLACE INTO ingest_state (key, value) VALUES ('enterprise_seat_reclassified_ts', ?)",
                    (str(t0 + 1000),),
                )
                conn.commit()

                b_after = quota_watch.load_teamclaude_account_buckets(conn, t0 - 1000, host="cloudbox")
                self.assertNotIn("alice", b_after)
                self.assertIn("bob", b_after)
                _, _, tc_after, _ = quota_watch.load_fleet_max_units(conn, t0 - 1000, host="cloudbox")
                self.assertNotIn("alice", tc_after)
                self.assertIn("bob", tc_after)
            finally:
                conn.close()


class TestEnterpriseSeatOrgConfig(unittest.TestCase):
    """quota-watch reads the seat domains from the org config only where seat rows were reclassified."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cfg = os.path.join(self.tmp.name, "org_config")
        patcher = mock.patch.dict(os.environ, {"WORKSTATION_ORG_CONFIG": self.cfg})
        patcher.start()
        self.addCleanup(patcher.stop)
        org_config.reset_cache()
        self.addCleanup(org_config.reset_cache)
        self.state_dir = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state_dir)
        self.alert_log = os.path.join(self.tmp.name, "alerts.jsonl")
        self.stub = os.path.join(self.tmp.name, "stub.py")
        with open(self.stub, "w") as f:
            f.write(_python_stub(self.alert_log))
        os.chmod(self.stub, 0o755)

    def _write(self, obj):
        with open(self.cfg, "w", encoding="utf-8") as f:
            json.dump(obj, f)
        org_config.reset_cache()

    def _blind_db(self, reclassified):
        """A ledger whose samples are 70 min old: a live run would send the blind alert and return 0."""
        db_path = os.path.join(self.tmp.name, "ledger.db")
        conn = sqlite3.connect(db_path)
        conn.executescript(llm_ledger.SCHEMA_SQL)
        t0 = 1700000000000
        conn.execute(
            "INSERT INTO quota_samples (ts, account, u7d, r7d) VALUES (?, 'acct1', 0.5, ?)",
            (t0 - 70 * 60 * 1000, t0 + 86400 * 1000),
        )
        conn.execute(
            "INSERT INTO requests (request_id, ts, host, attr_key, backend, cost_usd) "
            "VALUES ('r1', ?, 'myhost', 'k', 'max', 1.0)",
            (t0 - 5 * 60 * 1000,),
        )
        if reclassified:
            conn.execute(
                "INSERT INTO ingest_state (key, value) VALUES ('enterprise_seat_reclassified_ts', '1')"
            )
        conn.commit()
        conn.close()
        return db_path, t0

    def test_is_seat_account_uses_config_case_insensitively(self):
        self._write({"enterprise_seat_domains": ["@Seat.Example.com"]})
        self.assertTrue(quota_watch._is_enterprise_seat_account("Alice@SEAT.example.com "))
        self.assertFalse(quota_watch._is_enterprise_seat_account("alice@example.com"))
        self.assertFalse(quota_watch._is_enterprise_seat_account(None))

    def test_empty_list_means_no_seat(self):
        self._write({"enterprise_seat_domains": []})
        self.assertFalse(quota_watch._is_enterprise_seat_account("alice@seat.example.com"))

    def test_run_live_fails_before_alerts_or_run_record_when_secret_missing(self):
        db_path, t0 = self._blind_db(reclassified=True)
        with self.assertRaises(org_config.OrgConfigError) as cm:
            run_live(db_path, self.state_dir, alert_cmd=self.stub, now=t0, host="myhost")
        self.assertIn("enterprise_seat_domains", str(cm.exception))
        self.assertIn(self.cfg, str(cm.exception))
        self.assertFalse(os.path.exists(self.alert_log), "an alert was sent before the failure")
        self.assertEqual(os.listdir(self.state_dir), [])
        conn = sqlite3.connect(db_path)
        try:
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM quota_watch_runs").fetchone()[0], 0)
        finally:
            conn.close()

    def test_run_live_without_reclassified_rows_does_not_need_the_secret(self):
        """devbox/Mac ledgers never reclassified seat rows: no secret, no failure."""
        db_path, t0 = self._blind_db(reclassified=False)
        rc = run_live(db_path, self.state_dir, alert_cmd=self.stub, now=t0, host="myhost")
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(self.alert_log))  # the blind alert still goes out

    def test_run_live_with_secret_and_reclassified_rows_runs(self):
        self._write({"enterprise_seat_domains": ["@seat.example.com"]})
        db_path, t0 = self._blind_db(reclassified=True)
        rc = run_live(db_path, self.state_dir, alert_cmd=self.stub, now=t0, host="myhost")
        self.assertEqual(rc, 0)

    def test_quota_watch_cli_exits_nonzero_when_secret_missing(self):
        db_path, t0 = self._blind_db(reclassified=True)
        err = io.StringIO()
        with contextlib.redirect_stderr(err), mock.patch("time.time", return_value=t0 / 1000.0):
            rc = llm_ledger.main(["quota-watch", "--db", db_path, "--state-dir", self.state_dir,
                                  "--alert-cmd", self.stub, "--host", "myhost"])
        self.assertNotEqual(rc, 0)
        self.assertTrue(err.getvalue().startswith("llm-ledger: "), err.getvalue())
        self.assertIn("enterprise_seat_domains", err.getvalue())
        self.assertIn(self.cfg, err.getvalue())
        self.assertFalse(os.path.exists(self.alert_log))

    def test_outlook_keeps_unknown_fallback_without_the_secret(self):
        res = quota_watch.outlook(os.path.join(self.tmp.name, "missing.db"))
        self.assertEqual(res["verdict"], "unknown")


if __name__ == "__main__":
    unittest.main()
