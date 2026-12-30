#!/usr/bin/env python3
"""Comprehensive resilience tests (A~K) for geminidock sleep/lock/AX concurrency overhaul."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "gemini-app-run"
STEP1_HELPER_BIN = Path("/tmp/gemini-ax-helper-step1-test")


def _load_gar(module_name: str, state_dir: Path, helper_bin: Path | None = None):
    """Load gemini-app-run as an isolated module pointing at a temporary state directory."""
    env_patch = {
        "GEMINI_APP_RUN_STATE_DIR": str(state_dir),
        "GEMINI_APP_RUN_DISABLE_AUTO_RESTART": "1",
        "GEMINI_APP_RUN_REFILL_LOW_WATERMARK": "0",
    }
    if helper_bin is not None:
        env_patch["GEMINI_APP_RUN_HELPER_BIN"] = str(helper_bin)
    old_env = {k: os.environ.get(k) for k in env_patch}
    os.environ.update(env_patch)
    try:
        loader = importlib.machinery.SourceFileLoader(module_name, str(CLI_BIN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        mod.STATE_DIR = state_dir
        mod.TASKS_DIR = state_dir / "tasks"
        mod.LOCK_FILE = state_dir / "dispatch.lock"
        mod.LOCK_QUEUE_DIR = state_dir / "lock_queue"
        mod.LOCK_HOLD_LOG_FILE = state_dir / "lock_hold.jsonl"
        mod.HELPER_METRICS_FILE = state_dir / "helper_metrics.jsonl"
        mod.APP_HEALTH_STATE_FILE = state_dir / "app_health.json"
        mod.POOL_FILE = state_dir / "conv_pool.json"
        mod.POOL_LOCK_FILE = state_dir / "pool.lock"
        if helper_bin is not None:
            mod.HELPER_BIN = helper_bin
            mod.ensure_helper_binary = lambda _hb=helper_bin: _hb
        mod.ensure_state_dirs()
        return mod
    finally:
        for k, v in old_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def _write_exec(path: Path, body: str) -> Path:
    path.write_text("#!/usr/bin/env python3\n" + textwrap.dedent(body), encoding="utf-8")
    os.chmod(path, 0o755)
    return path


class SleepLockResilienceTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="gd-resilience-"))
        self.state_dir = self.tmp / "state"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.proj_dir = self.tmp / "proj"
        self.proj_dir.mkdir(parents=True, exist_ok=True)

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    # ------------------------------------------------------------------
    # A: check_conv_health_locked across 4 screen states + app_not_running + timeout vs true 18
    # ------------------------------------------------------------------
    def test_a_check_conv_health_locked_matrix(self) -> None:
        mod = _load_gar("gar_test_a", self.state_dir)
        cases = [
            (
                "unlocked_healthy",
                (0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": False, "needs_attention": False}),
                True,
                0,
                "",
            ),
            (
                "screensaver_grace_no_wake",
                (11, {"ok": False, "code": 11, "conv_found": False, "conv_scan_skipped": True, "screen_locked": True, "password_required": False, "window_unavailable_reason": "screen_locked_no_wake"}),
                False,
                11,
                "勿误弃",
            ),
            (
                "display_asleep_no_wake",
                (11, {"ok": False, "code": 11, "conv_found": False, "conv_scan_skipped": True, "display_asleep": True, "password_required": False, "window_unavailable_reason": "display_asleep_no_wake"}),
                False,
                11,
                "勿误弃",
            ),
            (
                "password_locked",
                (11, {"ok": False, "code": 11, "conv_found": False, "conv_scan_skipped": True, "screen_locked": True, "password_required": True, "keybag_lock_state": 1, "window_unavailable_reason": "password_locked"}),
                False,
                11,
                "解锁",
            ),
            (
                "lock_signal_indeterminate",
                (11, {"ok": False, "code": 11, "conv_found": False, "conv_scan_skipped": True, "password_required": True, "lock_signal_indeterminate": True, "window_unavailable_reason": "lock_signal_indeterminate"}),
                False,
                11,
                "解锁",
            ),
            (
                "app_not_running_must_return_11_not_18",
                (11, {"ok": False, "code": 11, "gemini_running": False, "conv_found": False, "conv_scan_skipped": True, "password_required": False, "window_unavailable_reason": "app_not_running"}),
                False,
                11,
                "勿误弃",
            ),
            (
                "timeout_returns_13",
                (13, {"ok": False, "code": 13, "timeout": True, "error": "timeout"}),
                False,
                13,
                "超时",
            ),
            (
                "permission_denied_10",
                (10, {"ok": False, "code": 10, "error": "no accessibility"}),
                False,
                10,
                "权限",
            ),
            (
                "true_not_found_returns_18",
                (0, {"ok": True, "conv_found": False, "conv_scan_skipped": False}),
                False,
                18,
                "未找到",
            ),
        ]
        for name, fake_ret, exp_ok, exp_code, exp_sub in cases:
            with self.subTest(case=name):
                with mock.patch.object(mod, "run_helper_json", return_value=fake_ret):
                    ok, code, msg, _ = mod.check_conv_health_locked("c_demo", {"conversations": {}})
                self.assertEqual(ok, exp_ok, f"{name}: {msg}")
                self.assertEqual(code, exp_code, f"{name}: {msg}")
                if exp_sub:
                    self.assertIn(exp_sub, msg, f"{name}: {msg}")

    # ------------------------------------------------------------------
    # B: Real multi-process fair_lock preemption of dismiss-backup (BACKGROUND=2) + independent pool.lock
    # ------------------------------------------------------------------
    def test_b_dismiss_backup_preempted_by_high_priority_and_pool_lock_independent(self) -> None:
        started_flag = self.tmp / "dismiss_started"
        helper_pid_file = self.tmp / "dismiss_pid"
        result_file = self.tmp / "dismiss_result.json"
        fake_helper = _write_exec(
            self.tmp / "fake_helper_b.py",
            f"""
            import json, os, signal, sys, time
            from pathlib import Path
            Path({str(helper_pid_file)!r}).write_text(str(os.getpid()))
            Path({str(started_flag)!r}).write_text("1")
            def _term(signum, frame):
                sys.exit(143)
            signal.signal(signal.SIGTERM, _term)
            time.sleep(5.0)
            print(json.dumps({{"ok": True, "backup_skipped": False}}))
            """,
        )

        # Spawn background dismiss-backup worker
        worker_code = textwrap.dedent(
            f"""
            import importlib.machinery, importlib.util, json, os
            from pathlib import Path
            os.environ["GEMINI_APP_RUN_STATE_DIR"] = {str(self.state_dir)!r}
            os.environ["GEMINI_APP_RUN_HELPER_BIN"] = {str(fake_helper)!r}
            loader = importlib.machinery.SourceFileLoader("gar_b_w", {str(CLI_BIN)!r})
            spec = importlib.util.spec_from_loader(loader.name, loader)
            mod = importlib.util.module_from_spec(spec)
            loader.exec_module(mod)
            skipped, data = mod.try_dismiss_backup_prompt_nonblocking()
            Path({str(result_file)!r}).write_text(json.dumps({{"skipped": skipped, "data": data}}))
            """
        )
        bg_proc = subprocess.Popen([sys.executable, "-c", worker_code])
        deadline = time.monotonic() + 3.0
        while not started_flag.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(started_flag.exists(), "dismiss-backup helper did not start in time")

        # While dispatch.lock is held by dismiss-backup, release_pool_lease must succeed immediately (<0.15s) via pool.lock
        mod = _load_gar("gar_b_main", self.state_dir, fake_helper)
        mod.mutate_pool_locked(
            lambda p: p.setdefault("conversations", {}).__setitem__(
                "c_pool_b", {"mount_dir": str(self.proj_dir), "status": "busy", "busy_pid": os.getpid()}
            )
        )
        t_rel = time.monotonic()
        mod.release_pool_lease("c_pool_b", os.getpid(), last_done=True, last_outcome="done")
        rel_elapsed = time.monotonic() - t_rel
        self.assertLess(rel_elapsed, 0.15, f"release_pool_lease blocked by dispatch.lock: {rel_elapsed:.3f}s")
        self.assertEqual(mod.load_pool()["conversations"]["c_pool_b"]["status"], "idle")

        # Now enqueue HIGH priority lock request and measure wait time (must preempt dismiss-backup fast)
        t_hi = time.monotonic()
        with mod.fair_lock("stop-conv", mod.LOCK_PRIORITY_HIGH, wait_sec=2.0) as acquired:
            hi_wait = time.monotonic() - t_hi
            self.assertTrue(acquired, "high priority lock should preempt dismiss-backup")
        self.assertLess(hi_wait, 0.5, f"high priority waited too long: {hi_wait:.3f}s")

        bg_proc.wait(timeout=3.0)
        self.assertTrue(result_file.exists())
        res = json.loads(result_file.read_text(encoding="utf-8"))
        self.assertTrue(res["data"].get("preempted"), f"expected preempted=True, got {res}")

        # Ensure fake helper process is gone
        hpid = int(helper_pid_file.read_text().strip())
        self.assertFalse(mod.pid_alive(hpid), f"preempted helper pid {hpid} still alive")

    # ------------------------------------------------------------------
    # C: filter_preferred_convs_live & precheck-conv-status cold start controls + wait_prepared_slot_idle
    # ------------------------------------------------------------------
    def test_c_cold_start_controls_and_wait_prepared_slot_idle(self) -> None:
        mod = _load_gar("gar_test_c", self.state_dir)

        # 1) filter_preferred_convs_live: unlocked app_not_running -> 1 probe, short-circuit, no abort
        calls = []

        def fake_cold_start(args, timeout_sec=None):
            calls.append(args)
            return 11, {
                "ok": False,
                "code": 11,
                "gemini_running": False,
                "conv_found": False,
                "conv_scan_skipped": True,
                "password_required": False,
                "window_unavailable_reason": "app_not_running",
            }

        with mock.patch.object(mod, "run_helper_json", side_effect=fake_cold_start):
            filtered, excluded, dirty, abort = mod.filter_preferred_convs_live(
                ["c1", "c2"], [], {"conversations": {}}
            )
        self.assertEqual(len(calls), 1, f"expected 1 probe short-circuit, got {calls}")
        self.assertIsNone(abort)
        self.assertEqual(excluded, [])
        self.assertEqual(dirty, [])
        self.assertEqual(filtered, ["c1", "c2"])

        # 2) filter_preferred_convs_live: password_locked even with gemini_running=False -> abort 11
        with mock.patch.object(
            mod,
            "run_helper_json",
            return_value=(
                11,
                {
                    "ok": False,
                    "code": 11,
                    "gemini_running": False,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "password_required": True,
                    "window_unavailable_reason": "password_locked",
                },
            ),
        ):
            filtered2, _, _, abort2 = mod.filter_preferred_convs_live(["c1", "c2"], [], {"conversations": {}})
        self.assertEqual(filtered2, [])
        self.assertIsNotNone(abort2)
        self.assertEqual(abort2[0], 11)

        # 3) Non-zero unexpected error must land in excluded, never fall through to filtered
        with mock.patch.object(
            mod,
            "run_helper_json",
            return_value=(14, {"ok": False, "code": 14, "error": "boom"}),
        ):
            f3, ex3, _, abort3 = mod.filter_preferred_convs_live(["c1"], [], {"conversations": {}})
        self.assertIsNone(abort3)
        self.assertEqual(f3, [])
        self.assertIn("c1", ex3)

        # 4) wait_prepared_slot_idle uses get_helper_conv_status_timeout_sec and returns False on 11/13/not_found
        seen_timeouts = []
        for fake_resp in [
            (11, {"ok": False, "code": 11, "conv_scan_skipped": True, "window_unavailable_reason": "password_locked"}),
            (13, {"ok": False, "code": 13, "timeout": True}),
            (0, {"ok": True, "conv_found": False, "conv_scan_skipped": False}),
            (11, {"ok": False, "code": 11, "gemini_running": False, "window_unavailable_reason": "app_not_running"}),
        ]:
            def _stub(args, timeout_sec=None, _r=fake_resp):
                seen_timeouts.append(timeout_sec)
                return _r

            with mock.patch.object(mod, "run_helper_json", side_effect=_stub):
                self.assertFalse(mod.wait_prepared_slot_idle("c_slot", max_wait_sec=2.0))
        self.assertTrue(all(t == mod.HELPER_CONV_STATUS_TIMEOUT_SEC for t in seen_timeouts), seen_timeouts)

        # 5) End-to-end cmd_run precheck-conv-status cold start controls
        brief = self.tmp / "brief.md"
        brief.write_text("hello", encoding="utf-8")
        result_file = None

        def run_precheck_case(state_subdir: str, status_resp: tuple[int, dict]):
            sd = self.tmp / state_subdir
            sd.mkdir(parents=True, exist_ok=True)
            log_path = sd / "calls.jsonl"
            fake_h = _write_exec(
                sd / "helper.py",
                f"""
                import json, sys
                from pathlib import Path
                args = sys.argv[1:]
                cmd = args[0]
                with open({str(log_path)!r}, "a", encoding="utf-8") as f:
                    f.write(json.dumps({{"cmd": cmd, "args": args}}) + "\\n")
                if cmd == "resolve-mount":
                    print(json.dumps({{"ok": True, "folder_mode": "exact", "mount_dir": {str(self.proj_dir)!r}}}))
                    sys.exit(0)
                if cmd == "conv-status":
                    code, payload = {status_resp!r}
                    print(json.dumps(payload))
                    sys.exit(code)
                if cmd == "dispatch":
                    # Immediately create DONE result so cmd_run finishes cleanly
                    pdir = Path({str(self.proj_dir)!r})
                    tdirs = sorted((pdir / ".gemini-task").glob("*"))
                    if tdirs:
                        (tdirs[-1] / "result.md").write_text("ok\\nDONE\\n", encoding="utf-8")
                    print(json.dumps({{"ok": True, "conv_id": "c_new_cold", "mount_dir": {str(self.proj_dir)!r}, "dispatch_mode": "new_menu"}}))
                    sys.exit(0)
                print(json.dumps({{"ok": True}}))
                """,
            )
            m = _load_gar(f"gar_precheck_{state_subdir}", sd, fake_h)
            m.mutate_pool_locked(
                lambda p: p.__setitem__(
                    "conversations",
                    {
                        "c_hist_1": {"mount_dir": str(self.proj_dir), "status": "idle", "busy_pid": 0, "turns": 0, "last_done": True, "last_outcome": "done"},
                        "c_hist_2": {"mount_dir": str(self.proj_dir), "status": "idle", "busy_pid": 0, "turns": 0, "last_done": True, "last_outcome": "done"},
                    },
                )
            )
            ns = m.argparse.Namespace(
                dir=str(self.proj_dir),
                brief=str(brief),
                timeout=1.0,
                poll=0.5,
                allow_folder_menu=False,
                allow_open_panel=False,
                conv_id=None,
                model=None,
                line=None,
                app_tag=None,
                conv_title=None,
                steer_file=None,
                quality_gate=False,
            )
            rc = m.cmd_run(ns)
            logged = [json.loads(ln)["cmd"] for ln in log_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
            return rc, logged

        # Unlocked app_not_running -> 1 conv-status probe, then dispatch succeeds (0)
        rc_cold, calls_cold = run_precheck_case(
            "pre_cold",
            (11, {"ok": False, "code": 11, "gemini_running": False, "conv_found": False, "conv_scan_skipped": True, "password_required": False, "window_unavailable_reason": "app_not_running"}),
        )
        self.assertEqual(rc_cold, 0, calls_cold)
        self.assertEqual(calls_cold.count("conv-status"), 1, calls_cold)
        self.assertEqual(calls_cold.count("dispatch"), 1, calls_cold)

        # Locked with gemini_running=False -> abort 11 on first probe, 0 dispatch
        rc_lock, calls_lock = run_precheck_case(
            "pre_lock",
            (11, {"ok": False, "code": 11, "gemini_running": False, "conv_found": False, "conv_scan_skipped": True, "password_required": True, "window_unavailable_reason": "password_locked"}),
        )
        self.assertEqual(rc_lock, 11, calls_lock)
        self.assertEqual(calls_lock.count("conv-status"), 1, calls_lock)
        self.assertEqual(calls_lock.count("dispatch"), 0, calls_lock)

    # ------------------------------------------------------------------
    # D: Popen two-stage kill (SIGTERM grace + SIGKILL fallback), phase_file merge, double delete, _is_true_app_ax_timeout
    # ------------------------------------------------------------------
    def test_d_popen_two_stage_kill_phase_merge_and_timeout_filter(self) -> None:
        term_seen = self.tmp / "term_seen"
        fake_grace = _write_exec(
            self.tmp / "fake_grace.py",
            f"""
            import json, signal, sys, time
            from pathlib import Path
            args = sys.argv[1:]
            pf = args[args.index("--phase-file") + 1]
            payload = {{
                "phase": "wake_poll",
                "timeout_count": 2,
                "gate_ms": 12.5,
                "wake_ms": 400.0,
                "ax_scan_ms": 0.0,
                "screen_locked": True,
                "password_required": True,
                "window_unavailable_reason": "wake_timeout_screen_locked",
            }}
            Path(pf + ".tmp").write_text("stale-tmp")
            Path(pf).write_text(json.dumps(payload))
            def _on_term(signum, frame):
                Path({str(term_seen)!r}).write_text("term")
                time.sleep(0.05)
                sys.exit(0)
            signal.signal(signal.SIGTERM, _on_term)
            time.sleep(30.0)
            """,
        )
        mod = _load_gar("gar_test_d", self.state_dir, fake_grace)
        code, data = mod.run_helper_json(["dispatch"], timeout_sec=0.6)
        self.assertEqual(code, 13)
        self.assertTrue(data.get("timeout"))
        self.assertTrue(term_seen.exists(), "expected SIGTERM delivered")
        self.assertEqual(data.get("last_ax_phase"), "wake_poll")
        self.assertEqual(data.get("last_ax_timeout_count"), 2)
        self.assertIs(data.get("password_required"), True)
        self.assertEqual(list(self.state_dir.glob(".ax-phase-*")), [], "phase and .tmp must be deleted")

        # Verify helper_metrics.jsonl recorded split columns and does NOT trigger slow dispatch streak
        metrics = mod.load_helper_metrics()
        self.assertEqual(len(metrics), 1)
        self.assertEqual(metrics[0]["last_ax_phase"], "wake_poll")
        self.assertEqual(metrics[0]["gate_ms"], 12.5)
        self.assertEqual(metrics[0]["wake_ms"], 400.0)
        self.assertFalse(mod._is_true_app_ax_timeout(metrics[0]))

        # Sub-test: child ignores SIGTERM -> must escalate to SIGKILL after ~0.5s grace
        fake_ign = _write_exec(
            self.tmp / "fake_ign.py",
            """
            import json, signal, sys, time
            from pathlib import Path
            args = sys.argv[1:]
            pf = args[args.index("--phase-file") + 1]
            Path(pf).write_text(json.dumps({"phase": "scroll_find_conv", "timeout_count": 3}))
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(30.0)
            """,
        )
        mod_ign = _load_gar("gar_test_d_ign", self.state_dir, fake_ign)
        t0 = time.monotonic()
        c2, d2 = mod_ign.run_helper_json(["dispatch"], timeout_sec=0.6)
        elapsed = time.monotonic() - t0
        self.assertEqual(c2, 13)
        self.assertTrue(d2.get("timeout"))
        self.assertEqual(d2.get("last_ax_phase"), "scroll_find_conv")
        self.assertTrue(mod_ign._is_true_app_ax_timeout(d2))
        self.assertGreaterEqual(elapsed, 1.0, f"expected ~0.6s + 0.5s SIGTERM grace, got {elapsed:.2f}s")
        self.assertLess(elapsed, 3.0, f"SIGKILL escalation took too long: {elapsed:.2f}s")
        self.assertEqual(list(self.state_dir.glob(".ax-phase-*")), [])

        # Two lock/wake timeouts must NOT trigger slow restart; two real AX timeouts MUST trigger
        fake_lock_streak = [
            {"subcmd": "dispatch", "timeout": True, "last_ax_phase": "wake_poll", "lock_diag": {"password_required": True}},
            {"subcmd": "dispatch", "timeout": True, "last_ax_phase": "gate_enter", "lock_diag": {"display_asleep": True}},
        ]
        self.assertFalse(mod.evaluate_app_slow(fake_lock_streak)[0])
        real_ax_streak = [
            {"subcmd": "dispatch", "timeout": True, "last_ax_phase": "scroll_find_conv", "lock_diag": {}},
            {"subcmd": "dispatch", "timeout": True, "last_ax_phase": "click_send", "lock_diag": {}},
        ]
        self.assertTrue(mod.evaluate_app_slow(real_ax_streak)[0])

    # ------------------------------------------------------------------
    # E: Polling A/B anchor split & minimum confirmation hit counts
    # ------------------------------------------------------------------
    def test_e_poll_timer_ab_split_and_hit_thresholds(self) -> None:
        mod = _load_gar("gar_test_e", self.state_dir)

        # Case 1: Class A without suspect anchor must NOT set last_unlocked_nowake_ts
        tr = mod.new_poll_tracker()
        mod.apply_poll_skip_transition(tr, "nowake_a", 50.0)
        self.assertIsNone(tr["last_unlocked_nowake_ts"])

        # Case 2: Valid not_found at t=100 -> Class A at t=100.3 -> Class B real lock at t=800.3
        # Must settle ONLY to 100.3 (0.3s, NOT 700.3s) and clear all 3 anchors!
        tr["confirmed_not_found_hits"] = 1
        tr["last_scanned_not_found_ts"] = 100.0
        kind_a = mod.classify_poll_skip(11, {"ok": False, "code": 11, "conv_scan_skipped": True, "password_required": False, "window_unavailable_reason": "display_asleep_no_wake"})
        kind_b = mod.classify_poll_skip(11, {"ok": False, "code": 11, "conv_scan_skipped": True, "password_required": True, "window_unavailable_reason": "password_locked"})
        self.assertEqual(kind_a, "nowake_a")
        self.assertEqual(kind_b, "locked_or_skip_b")
        mod.apply_poll_skip_transition(tr, kind_a, 100.3)
        self.assertEqual(tr["last_unlocked_nowake_ts"], 100.3)
        mod.apply_poll_skip_transition(tr, kind_b, 800.3)
        self.assertAlmostEqual(tr["confirmed_not_found_sec"], 0.3, places=3)
        self.assertIsNone(tr["last_scanned_not_found_ts"])
        self.assertIsNone(tr["last_scanned_needs_attn_ts"])
        self.assertIsNone(tr["last_unlocked_nowake_ts"])

        # Case 3: Pure Class B lock sleep of 700s contributes 0.0s
        tr2 = mod.new_poll_tracker()
        tr2["needs_attention_hits"] = 1
        tr2["last_scanned_needs_attn_ts"] = 200.0
        mod.apply_poll_skip_transition(tr2, "locked_or_skip_b", 900.0)
        self.assertEqual(tr2["needs_attention_elapsed_sec"], 0.0)
        self.assertIsNone(tr2["last_scanned_needs_attn_ts"])

        # Case 4: Reset helper clears everything
        tr3 = mod.new_poll_tracker()
        tr3.update(confirmed_not_found_sec=10.0, confirmed_not_found_hits=2, last_scanned_not_found_ts=1.0, needs_attention_elapsed_sec=5.0, needs_attention_hits=1, last_scanned_needs_attn_ts=2.0, last_unlocked_nowake_ts=3.0)
        mod.reset_poll_tracker_all(tr3)
        self.assertEqual(tr3["confirmed_not_found_sec"], 0.0)
        self.assertEqual(tr3["confirmed_not_found_hits"], 0)
        self.assertIsNone(tr3["last_unlocked_nowake_ts"])

        # Case 5: Threshold constants check
        self.assertEqual(mod.CONFIRMED_NOT_FOUND_MIN_HITS, 3)
        self.assertEqual(mod.NEEDS_ATTENTION_MIN_HITS, 2)

    # ------------------------------------------------------------------
    # F: rename-conv exit code 20 passthrough vs best_effort silent skip + code 15 unchanged
    # ------------------------------------------------------------------
    def test_f_rename_conv_code_20_and_code_15_preserved(self) -> None:
        fake_h = _write_exec(
            self.tmp / "fake_rename.py",
            """
            import json, sys
            print(json.dumps({"ok": False, "code": 20, "renamed": False, "skipped_reason": "app_hidden"}))
            sys.exit(20)
            """,
        )
        mod = _load_gar("gar_test_f", self.state_dir, fake_h)

        # CLI must pass exit code 20 verbatim
        env = os.environ.copy()
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(fake_h)
        proc = subprocess.run(
            [sys.executable, str(CLI_BIN), "rename-conv", "--conv-id", "c1", "--title", "测试"],
            capture_output=True,
            text=True,
            env=env,
        )
        self.assertEqual(proc.returncode, 20, proc.stdout + proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["skipped_reason"], "app_hidden")

        # best_effort must silently skip without printing warning to stderr
        import io, contextlib
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            ok, reason = mod.rename_conversation_best_effort("c1", "测试")
        self.assertFalse(ok)
        self.assertEqual(reason, "app_hidden")
        self.assertEqual(buf.getvalue(), "", f"expected silent skip for code 20, got stderr={buf.getvalue()!r}")

        # Missing helper binary still exits 15 (code 15 semantics preserved)
        missing_h = self.tmp / "does_not_exist_helper"
        mod_15 = _load_gar("gar_test_f15", self.state_dir, missing_h)
        c15, _ = mod_15.run_helper_json(["check"], timeout_sec=1.0)
        self.assertEqual(c15, 15)

    # ------------------------------------------------------------------
    # G: Slow restart median excludes conv_scan_skipped and subtracts wake_ms
    # ------------------------------------------------------------------
    def test_g_slow_restart_median_excludes_skipped_and_wake_ms(self) -> None:
        mod = _load_gar("gar_test_g", self.state_dir)

        metrics_woke = [
            {"subcmd": "conv-status", "duration_sec": 20.1, "wake_ms": 20000.0, "ax_scan_ms": 100.0, "conv_scan_skipped": False, "code": 0}
            for _ in range(5)
        ] + [
            {"subcmd": "conv-status", "duration_sec": 30.0, "wake_ms": 0.0, "ax_scan_ms": 30000.0, "conv_scan_skipped": True, "code": 11}
            for _ in range(5)
        ]
        slow, _, details = mod.evaluate_app_slow(metrics_woke)
        self.assertFalse(slow, details)
        self.assertEqual(details["sample_count"], 5)
        self.assertAlmostEqual(details["conv_status_median_sec"], 0.1, places=2)

        # Legacy record fallback: duration_sec - wake_ms/1000.0
        metrics_legacy = [
            {"subcmd": "conv-status", "duration_sec": 20.0, "wake_ms": 10000.0}
            for _ in range(5)
        ]
        slow_leg, _, det_leg = mod.evaluate_app_slow(metrics_legacy)
        self.assertFalse(slow_leg, det_leg)
        self.assertAlmostEqual(det_leg["conv_status_median_sec"], 10.0, places=2)

        # Genuine slow AX scans MUST trigger
        metrics_slow = [
            {"subcmd": "conv-status", "duration_sec": 19.0, "wake_ms": 0.0, "ax_scan_ms": 19000.0, "conv_scan_skipped": False, "code": 0}
            for _ in range(5)
        ]
        slow_real, _, det_real = mod.evaluate_app_slow(metrics_slow)
        self.assertTrue(slow_real, det_real)
        self.assertEqual(det_real["reason_type"], "conv_status_slow")

        # [P1-1] Non-locked ax_ipc_degraded=True MUST count on BOTH conv-status (35s even with code=11/skipped) and dispatch
        cs_degraded_top = [
            {"subcmd": "conv-status", "duration_sec": 2.0, "code": 11, "conv_scan_skipped": True, "timeout": False, "ax_ipc_degraded": True, "last_ax_phase": "scroll_find_conv"}
            for _ in range(5)
        ]
        slow_csd, _, det_csd = mod.evaluate_app_slow(cs_degraded_top)
        self.assertTrue(slow_csd, det_csd)
        self.assertEqual(det_csd["reason_type"], "conv_status_slow")
        self.assertAlmostEqual(det_csd["conv_status_median_sec"], mod.HELPER_CONV_STATUS_TIMEOUT_SEC, places=2)

        cs_degraded_nested = [
            {"subcmd": "conv-status", "duration_sec": 2.0, "code": 11, "conv_scan_skipped": True, "timeout": False, "last_ax_phase": "scroll_find_conv", "lock_diag": {"ax_ipc_degraded": True}}
            for _ in range(5)
        ]
        slow_csn, _, det_csn = mod.evaluate_app_slow(cs_degraded_nested)
        self.assertTrue(slow_csn, det_csn)
        self.assertAlmostEqual(det_csn["conv_status_median_sec"], mod.HELPER_CONV_STATUS_TIMEOUT_SEC, places=2)

        dp_degraded = [
            {"subcmd": "dispatch", "duration_sec": 3.0, "code": 13, "timeout": False, "lock_diag": {"ax_ipc_degraded": True}, "last_ax_phase": "scroll_find_conv"},
            {"subcmd": "dispatch", "duration_sec": 3.0, "code": 13, "timeout": False, "ax_ipc_degraded": True, "last_ax_phase": "scroll_find_conv"},
        ]
        slow_dpd, _, det_dpd = mod.evaluate_app_slow(dp_degraded)
        self.assertTrue(slow_dpd, det_dpd)
        self.assertEqual(det_dpd["reason_type"], "dispatch_timeout_streak")

        # Counter-example: ax_ipc_degraded=True WITH password_required=True MUST be excluded on both paths
        cs_degraded_locked = [
            {"subcmd": "conv-status", "duration_sec": 2.0, "code": 11, "conv_scan_skipped": True, "timeout": False, "ax_ipc_degraded": True, "lock_diag": {"password_required": True, "ax_ipc_degraded": True}}
            for _ in range(5)
        ]
        slow_csl, _, det_csl = mod.evaluate_app_slow(cs_degraded_locked)
        self.assertFalse(slow_csl, det_csl)
        self.assertEqual(det_csl["sample_count"], 0)

        dp_degraded_locked = [
            {"subcmd": "dispatch", "duration_sec": 3.0, "code": 13, "timeout": False, "ax_ipc_degraded": True, "lock_diag": {"password_required": True}},
            {"subcmd": "dispatch", "duration_sec": 3.0, "code": 13, "timeout": False, "ax_ipc_degraded": True, "lock_diag": {"password_required": True}},
        ]
        slow_dpl, _, det_dpl = mod.evaluate_app_slow(dp_degraded_locked)
        self.assertFalse(slow_dpl, det_dpl)

    # ------------------------------------------------------------------
    # H: Scheme C caffeinate -i default, KEEP_DISPLAY_AWAKE=1 with -d + 2s ctypes revoke, --no-wake helper
    # ------------------------------------------------------------------
    def test_h_scheme_c_display_wake_lease_and_nowake(self) -> None:
        mod = _load_gar("gar_test_h", self.state_dir)

        with mock.patch.dict(os.environ, {"GEMINI_APP_KEEP_DISPLAY_AWAKE": ""}, clear=False):
            lease_default = mod.DisplayWakeLease(owner_pid=os.getpid())
            cmd_def = lease_default._build_cmd(300)
            self.assertIn("-i", cmd_def)
            self.assertNotIn("-d", cmd_def)
            self.assertIn("-w", cmd_def)

        with mock.patch.dict(os.environ, {"GEMINI_APP_KEEP_DISPLAY_AWAKE": "1"}, clear=False):
            lease_disp = mod.DisplayWakeLease(owner_pid=os.getpid())
            cmd_disp = lease_disp._build_cmd(300)
            self.assertIn("-i", cmd_disp)
            self.assertIn("-d", cmd_disp)
            fake_proc = mock.MagicMock()
            fake_proc.poll.return_value = None
            lease_disp.proc = fake_proc
            lease_disp.expires_at = time.monotonic() + 300
            lease_disp._last_lock_check_ts = time.monotonic() - 3.0
            with mock.patch.object(mod, "_is_screen_locked_fast", return_value=True):
                lease_disp.renew_if_needed(300)
            self.assertIsNone(lease_disp.proc, "lease must revoke when ctypes detects lock")
            fake_proc.terminate.assert_called()

        # Smoke-test real ctypes CGSession probe on macOS (must never crash)
        val = mod._is_screen_locked_fast()
        self.assertIn(val, (True, False, None))

        # should_poll_with_no_wake logic
        self.assertTrue(mod.should_poll_with_no_wake(now=100.0, latest_progress_ts=50.0, last_wake_probe_ts=0.0))
        self.assertTrue(mod.should_poll_with_no_wake(now=400.0, latest_progress_ts=0.0, last_wake_probe_ts=300.0))
        self.assertFalse(mod.should_poll_with_no_wake(now=400.0, latest_progress_ts=0.0, last_wake_probe_ts=100.0))

    # ------------------------------------------------------------------
    # I: pool.lock 8-process real concurrency + main_saved=False reload + unique .tmp cleanup + _LOCK_DEPTH
    # ------------------------------------------------------------------
    def test_i_pool_lock_8_process_concurrency_and_signal_safety(self) -> None:
        mod = _load_gar("gar_test_i", self.state_dir)
        mod.mutate_pool_locked(lambda p: p.__setitem__("conversations", {}))

        worker = textwrap.dedent(
            f"""
            import importlib.machinery, importlib.util, os, sys
            wid = sys.argv[1]
            os.environ["GEMINI_APP_RUN_STATE_DIR"] = {str(self.state_dir)!r}
            os.environ["GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT"] = "200"
            loader = importlib.machinery.SourceFileLoader(f"gar_i_{{wid}}", {str(CLI_BIN)!r})
            spec = importlib.util.spec_from_loader(loader.name, loader)
            mod = importlib.util.module_from_spec(spec)
            loader.exec_module(mod)
            for k in range(10):
                cid = f"w{{wid}}_c{{k}}"
                mod.mutate_pool_locked(lambda p, c=cid: p.setdefault("conversations", {{}}).__setitem__(c, {{"mount_dir": f"/tmp/m_{{c}}", "status": "idle", "busy_pid": 0}}))
            """
        )
        procs = [subprocess.Popen([sys.executable, "-c", worker, str(i)]) for i in range(8)]
        for p in procs:
            self.assertEqual(p.wait(timeout=15.0), 0)

        final_pool = mod.load_pool()
        self.assertEqual(len(final_pool["conversations"]), 80, "Lost Update detected across 8 concurrent writers!")
        self.assertEqual(list(self.state_dir.glob("*.tmp")), [], "leftover .tmp files found!")

        # Verify pool-lock-wait (>50ms) is recorded to lock_hold.jsonl
        hold_flag = self.tmp / "pool_held"
        holder = subprocess.Popen(
            [
                sys.executable,
                "-c",
                textwrap.dedent(
                    f"""
                    import fcntl, os, time
                    from pathlib import Path
                    fd = os.open({str(self.state_dir / 'pool.lock')!r}, os.O_CREAT | os.O_RDWR, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    Path({str(hold_flag)!r}).write_text("1")
                    time.sleep(0.12)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    os.close(fd)
                    """
                ),
            ]
        )
        deadline = time.monotonic() + 2.0
        while not hold_flag.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        mod.mutate_pool_locked(lambda _p: mod._POOL_NO_SAVE)
        holder.wait(timeout=2.0)
        hold_lines = [
            json.loads(ln)
            for ln in (self.state_dir / "lock_hold.jsonl").read_text(encoding="utf-8").splitlines()
            if ln.strip()
        ]
        self.assertTrue(any(e.get("action") == "pool-lock-wait" and e.get("wait_sec", 0) >= 0.05 for e in hold_lines), hold_lines)

        # main_saved=False + deferred release reload guard
        mod.mutate_pool_locked(
            lambda p: p.setdefault("conversations", {}).__setitem__(
                "c_busy", {"mount_dir": "/tmp", "status": "busy", "busy_pid": 12345}
            )
        )

        def dirty_then_fail(p: dict):
            # Re-entrant release_pool_lease MUST enqueue to _DEFERRED_RELEASES without deadlock
            mod.release_pool_lease("c_busy", 12345, last_done=False, last_outcome="cancelled")
            # Dirty in-memory mutation that MUST NOT be persisted when raising!
            p["conversations"]["c_dirty_ghost"] = {"mount_dir": "/bad"}
            raise RuntimeError("boom mid-mutation")

        with self.assertRaises(RuntimeError):
            mod.mutate_pool_locked(dirty_then_fail)

        self.assertEqual(mod._LOCK_DEPTH["pool"], 0)
        self.assertEqual(mod._DEFERRED_RELEASES, [])
        after = mod.load_pool()["conversations"]
        self.assertNotIn("c_dirty_ghost", after, "dirty in-memory mutation leaked on main_saved=False!")
        self.assertEqual(after["c_busy"]["status"], "idle")
        self.assertEqual(after["c_busy"]["last_outcome"], "cancelled")

        # _save_pool_unlocked cleans unique .tmp on BaseException during os.replace
        with mock.patch.object(mod.os, "replace", side_effect=KeyboardInterrupt("interrupted")):
            with self.assertRaises(KeyboardInterrupt):
                mod._save_pool_unlocked({"conversations": {}})
        self.assertEqual(list(self.state_dir.glob("*.tmp")), [], "unique .tmp not cleaned on BaseException!")

    # ------------------------------------------------------------------
    # J: steer_file two-way split fault injection (r4 P2-1)
    # ------------------------------------------------------------------
    def test_j_steer_file_two_way_split(self) -> None:
        brief = self.tmp / "brief_j.md"
        brief.write_text("steer test", encoding="utf-8")
        steer_file = self.tmp / "steer.txt"
        steer_file.write_text("change direction", encoding="utf-8")
        phase_file = self.tmp / "steer_stage.txt"
        phase_file.write_text("0", encoding="utf-8")
        log_file = self.tmp / "steer_calls.jsonl"

        fake_h = _write_exec(
            self.tmp / "fake_steer.py",
            f"""
            import json, sys
            from pathlib import Path
            args = sys.argv[1:]
            cmd = args[0]
            with open({str(log_file)!r}, "a", encoding="utf-8") as f:
                f.write(json.dumps({{"cmd": cmd}}) + "\\n")
            if cmd == "resolve-mount":
                print(json.dumps({{"ok": True, "folder_mode": "exact", "mount_dir": {str(self.proj_dir)!r}}}))
                sys.exit(0)
            if cmd == "dispatch":
                print(json.dumps({{"ok": True, "conv_id": "c_steer", "mount_dir": {str(self.proj_dir)!r}, "dispatch_mode": "new_menu"}}))
                sys.exit(0)
            if cmd == "conv-status":
                stage = int(Path({str(phase_file)!r}).read_text().strip())
                if stage == 0:
                    Path({str(phase_file)!r}).write_text("1")
                    print(json.dumps({{"ok": False, "code": 11, "conv_found": False, "conv_scan_skipped": True, "password_required": True, "window_unavailable_reason": "password_locked"}}))
                    sys.exit(11)
                print(json.dumps({{"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": True, "needs_attention": False}}))
                sys.exit(0)
            if cmd == "stop-conv":
                print(json.dumps({{"ok": True, "stopped": True}}))
                sys.exit(0)
            if cmd == "continue-conv":
                pdir = Path({str(self.proj_dir)!r})
                tdirs = sorted((pdir / ".gemini-task").glob("*"))
                if tdirs:
                    (tdirs[-1] / "result.md").write_text("steered ok\\nDONE\\n", encoding="utf-8")
                print(json.dumps({{"ok": True, "continued": True}}))
                sys.exit(0)
            print(json.dumps({{"ok": True}}))
            """,
        )

        mod = _load_gar("gar_test_j", self.state_dir, fake_h)
        # Verify steer_file is preserved after code==11 on first steer attempt, then consumed on retry!
        ok1, err1, resp1 = mod.steer_conv_locked("c_steer", str(self.proj_dir), "p1")
        self.assertFalse(ok1)
        self.assertTrue(resp1.get("_steer_retryable"))
        self.assertEqual(resp1.get("_code"), 11)
        self.assertIn("code=11", err1)

        # Terminal 18 (not found) -> _steer_retryable=False
        with mock.patch.object(
            mod,
            "run_helper_json",
            return_value=(0, {"ok": True, "conv_found": False, "conv_scan_skipped": False}),
        ):
            ok_18, _, resp_18 = mod.steer_conv_locked("c_steer", str(self.proj_dir), "p")
            self.assertFalse(ok_18)
            self.assertFalse(resp_18.get("_steer_retryable"))
            self.assertEqual(resp_18.get("_code"), 18)

        # Post stop-conv failure (14 / MAYBE_SENT) -> _steer_retryable=False
        seq = iter([
            (0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": True}),
            (0, {"ok": True, "stopped": True}),
            (14, {"ok": False, "code": 14, "error": "MAYBE_SENT"}),
        ])
        with mock.patch.object(mod, "run_helper_json", side_effect=lambda *a, **kw: next(seq)):
            ok_14, _, resp_14 = mod.steer_conv_locked("c_steer", str(self.proj_dir), "p")
            self.assertFalse(ok_14)
            self.assertFalse(resp_14.get("_steer_retryable"))
            self.assertEqual(resp_14.get("_code"), 14)

        # End-to-end cmd_run: stage 0 returns 11 (keeps steer.txt!), next iteration unlocks & consumes steer.txt -> .1.done
        phase_file.write_text("0", encoding="utf-8")
        steer_file.write_text("retry steer msg", encoding="utf-8")
        # Clear any old task dir created before
        shutil.rmtree(self.proj_dir / ".gemini-task", ignore_errors=True)
        ns = mod.argparse.Namespace(
            dir=str(self.proj_dir),
            brief=str(brief),
            timeout=1.0,
            poll=0.5,
            allow_folder_menu=False,
            allow_open_panel=False,
            conv_id=None,
            model=None,
            line=None,
            app_tag=None,
            conv_title=None,
            steer_file=str(steer_file),
            quality_gate=False,
        )
        rc = mod.cmd_run(ns)
        self.assertEqual(rc, 0)
        self.assertFalse(steer_file.exists(), "steer_file should be consumed after retry succeeds")
        self.assertTrue((self.tmp / "steer.txt.1.done").exists(), "expected steer.txt.1.done")

    # ------------------------------------------------------------------
    # K: Real SIGSTOP frozen child process timeout/kill/reap + Step 1 ax_helper JSON interop
    # ------------------------------------------------------------------
    def test_k_real_sigstop_and_step1_helper_interop(self) -> None:
        ready_file = self.tmp / "frozen_ready"
        child_pid_file = self.tmp / "frozen_pid"
        # Wrapper spawns the frozen helper, stops itself once phase_file is written!
        fake_stop = _write_exec(
            self.tmp / "fake_sigstop.py",
            f"""
            import json, os, signal, sys, time
            from pathlib import Path
            args = sys.argv[1:]
            pf = args[args.index("--phase-file") + 1]
            Path(pf).write_text(json.dumps({{"phase": "scroll_find_conv", "timeout_count": 1}}))
            Path({str(child_pid_file)!r}).write_text(str(os.getpid()))
            Path({str(ready_file)!r}).write_text("ready")
            # Freeze self with real SIGSTOP!
            os.kill(os.getpid(), signal.SIGSTOP)
            time.sleep(30.0)
            """,
        )
        mod = _load_gar("gar_test_k", self.state_dir, fake_stop)
        frozen_pid = None
        try:
            t0 = time.monotonic()
            code, data = mod.run_helper_json(["conv-status", "--conv-id", "c_frozen"], timeout_sec=0.5)
            elapsed = time.monotonic() - t0
            self.assertEqual(code, 13)
            self.assertTrue(data.get("timeout"))
            self.assertEqual(data.get("last_ax_phase"), "scroll_find_conv")
            self.assertLess(elapsed, 3.0)
            self.assertEqual(list(self.state_dir.glob(".ax-phase-*")), [])
            if child_pid_file.exists():
                frozen_pid = int(child_pid_file.read_text().strip())
                self.assertFalse(mod.pid_alive(frozen_pid), f"SIGSTOPped child {frozen_pid} leaked!")
        finally:
            if frozen_pid and mod.pid_alive(frozen_pid):
                for sig in (signal.SIGCONT, signal.SIGKILL):
                    try:
                        os.kill(frozen_pid, sig)
                    except OSError:
                        pass

        # Real Step 1 compiled binary JSON protocol interop check
        if STEP1_HELPER_BIN.exists():
            mod_real = _load_gar("gar_test_k_real", self.state_dir, STEP1_HELPER_BIN)
            rc, data = mod_real.run_helper_json(["resolve-mount", "--dir", str(self.proj_dir)], timeout_sec=5.0)
            self.assertEqual(rc, 0, data)
            self.assertIn("gate_ms", data)
            self.assertIn("wake_ms", data)
            self.assertIn("ax_scan_ms", data)
            self.assertIn("last_ax_phase", data)
            self.assertEqual(list(self.state_dir.glob(".ax-phase-*")), [])

    # ------------------------------------------------------------------
    # L: [P1-1] restart_gemini_app_process dump stderr diag & 2.0s no_main_window gate
    # ------------------------------------------------------------------
    def test_l_restart_dump_stderr_diag_and_no_main_window_gate(self) -> None:
        mod = _load_gar("gar_test_l", self.state_dir)

        # Pure parser coverage
        parsed = mod._extract_dump_stderr_diag({
            "error": (
                "未找到 Gemini 主窗口 "
                "[window_unavailable_reason=password_locked, screen_locked=Optional(true), "
                "display_asleep=false, password_required=true, keybag_lock_state=-1, "
                "saver_probe_mode=native, note=nil]"
            )
        })
        self.assertEqual(parsed["window_unavailable_reason"], "password_locked")
        self.assertIs(parsed["screen_locked"], True)
        self.assertIs(parsed["display_asleep"], False)
        self.assertIs(parsed["password_required"], True)
        self.assertEqual(parsed["keybag_lock_state"], -1)
        self.assertEqual(parsed["saver_probe_mode"], "native")
        self.assertIsNone(parsed["note"])

        parsed_opt_false = mod._extract_dump_stderr_diag({
            "error": "未找到 Gemini 主窗口 [window_unavailable_reason=no_main_window, screen_locked=Optional(false), display_asleep=false, password_required=false]"
        })
        self.assertIs(parsed_opt_false["screen_locked"], False)
        self.assertIs(parsed_opt_false["password_required"], False)

        # Case 1: password_required=true in dump stderr -> abort <1s, never invoke open -g googlegemini://newchat
        open_calls_lock: list[list[str]] = []
        launched_lock = [False]

        def fake_subproc_lock(cmd, **_kwargs):
            open_calls_lock.append(list(cmd))
            if cmd[:2] == ["open", "-g"] and "/Applications/Gemini.app" in cmd:
                launched_lock[0] = True
            return mock.MagicMock(returncode=0, stdout="", stderr="")

        def fake_pids_lock():
            return [(4242, "00:01")] if launched_lock[0] else []

        lock_stderr = (
            "未找到 Gemini 主窗口（真密码锁屏） "
            "[window_unavailable_reason=password_locked, screen_locked=Optional(true), "
            "display_asleep=false, password_required=true, keybag_lock_state=1, saver_probe_mode=native]"
        )
        t0 = time.monotonic()
        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", side_effect=fake_pids_lock), \
             mock.patch.object(mod.os, "kill"), \
             mock.patch.object(mod.subprocess, "run", side_effect=fake_subproc_lock), \
             mock.patch.object(mod, "run_helper_json", return_value=(11, {"ok": False, "code": 11, "error": lock_stderr})):
            ok, msg, elapsed = mod.restart_gemini_app_process()
        wall = time.monotonic() - t0
        self.assertFalse(ok)
        self.assertIn("锁屏需密码", msg)
        self.assertLess(wall, 1.0, f"expected early abort <1s, got {wall:.2f}s (elapsed={elapsed:.2f}s)")
        self.assertFalse(any("googlegemini://newchat" in c for c in open_calls_lock), open_calls_lock)

        # Case 1b: [P1-3] Pre-kill lock blocks with zero kill and zero open
        kill_calls_pre: list[tuple[int, int]] = []
        subproc_calls_pre: list[list[str]] = []
        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=True), \
             mock.patch.object(mod, "get_gemini_app_pids", return_value=[(9999, "01:00")]), \
             mock.patch.object(mod.os, "kill", side_effect=lambda p, s: kill_calls_pre.append((p, s))), \
             mock.patch.object(mod.subprocess, "run", side_effect=lambda cmd, **_kw: (subproc_calls_pre.append(list(cmd)) or mock.MagicMock(returncode=0, stdout="", stderr=""))):
            ok_pre, msg_pre, _ = mod.restart_gemini_app_process()
        self.assertFalse(ok_pre)
        self.assertIn("锁屏", msg_pre)
        self.assertEqual(kill_calls_pre, [])
        self.assertEqual(subproc_calls_pre, [])

        # Case 1c: [P1-3] Pre-launch lock (flipped during quit wait) blocks with zero open
        subproc_calls_mid: list[list[str]] = []
        check_calls_mid = [0]

        def fake_helper_mid(args, timeout_sec=None):
            if args == ["check"]:
                check_calls_mid[0] += 1
                if check_calls_mid[0] == 1:
                    return 0, {"ok": True, "password_required": False, "screen_locked": False, "display_asleep": False}
                return 11, {"ok": False, "code": 11, "password_required": True, "screen_locked": True, "window_unavailable_reason": "password_locked"}
            return 0, {"ok": True}

        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", return_value=[]), \
             mock.patch.object(mod.os, "kill"), \
             mock.patch.object(mod.subprocess, "run", side_effect=lambda cmd, **_kw: (subproc_calls_mid.append(list(cmd)) or mock.MagicMock(returncode=0, stdout="", stderr=""))), \
             mock.patch.object(mod, "run_helper_json", side_effect=fake_helper_mid):
            ok_mid, msg_mid, _ = mod.restart_gemini_app_process()
        self.assertFalse(ok_mid)
        self.assertIn("锁屏需密码", msg_mid)
        self.assertFalse(any(c and c[0] == "open" for c in subproc_calls_mid), subproc_calls_mid)

        # Case 1d: [P1-3] Pure clamshell blocks pre-kill with zero kill and zero open
        kill_calls_clam: list[tuple[int, int]] = []
        subproc_calls_clam: list[list[str]] = []
        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", return_value=[(8888, "01:00")]), \
             mock.patch.object(mod.os, "kill", side_effect=lambda p, s: kill_calls_clam.append((p, s))), \
             mock.patch.object(mod.subprocess, "run", side_effect=lambda cmd, **_kw: (subproc_calls_clam.append(list(cmd)) or mock.MagicMock(returncode=0, stdout="", stderr=""))), \
             mock.patch.object(mod, "run_helper_json", return_value=(11, {"ok": False, "code": 11, "password_required": False, "screen_locked": False, "display_asleep": True, "window_unavailable_reason": "display_asleep_clamshell"})):
            ok_clam, msg_clam, _ = mod.restart_gemini_app_process()
        self.assertFalse(ok_clam)
        self.assertIn("display_asleep_clamshell", msg_clam)
        self.assertEqual(kill_calls_clam, [])
        self.assertEqual(subproc_calls_clam, [])

        # Case 2: unlocked no_main_window stderr -> must wait >=2.0s and trigger open -g googlegemini://newchat exactly once
        open_calls_nmw: list[list[str]] = []
        launched_nmw = [False]
        nmw_stderr = (
            "未找到 Gemini 主窗口 "
            "[window_unavailable_reason=no_main_window, screen_locked=Optional(false), "
            "display_asleep=false, password_required=false, keybag_lock_state=0, saver_probe_mode=native]"
        )
        fake_clock = [100.0]
        newchat_ts: list[float] = []
        dump_count = [0]

        def fake_mono():
            return fake_clock[0]

        def fake_sleep(sec):
            fake_clock[0] += float(sec)

        def fake_pids_nmw():
            return [(4242, "00:01")] if launched_nmw[0] else []

        def fake_subproc_nmw(cmd, **_kwargs):
            open_calls_nmw.append(list(cmd))
            if cmd[:2] == ["open", "-g"] and "/Applications/Gemini.app" in cmd:
                launched_nmw[0] = True
            if "googlegemini://newchat" in cmd:
                newchat_ts.append(fake_clock[0])
            return mock.MagicMock(returncode=0, stdout="", stderr="")

        def fake_dump_nmw(args, timeout_sec=None):
            dump_count[0] += 1
            if newchat_ts:
                return 0, {"ok": True}
            return 11, {"ok": False, "code": 11, "error": nmw_stderr}

        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", side_effect=fake_pids_nmw), \
             mock.patch.object(mod.os, "kill"), \
             mock.patch.object(mod.time, "monotonic", side_effect=fake_mono), \
             mock.patch.object(mod.time, "sleep", side_effect=fake_sleep), \
             mock.patch.object(mod.subprocess, "run", side_effect=fake_subproc_nmw), \
             mock.patch.object(mod, "run_helper_json", side_effect=fake_dump_nmw):
            ok2, msg2, elapsed2 = mod.restart_gemini_app_process()
        self.assertTrue(ok2, msg2)
        newchat_cmds = [c for c in open_calls_nmw if "googlegemini://newchat" in c]
        self.assertEqual(len(newchat_cmds), 1, open_calls_nmw)
        self.assertIn("-g", newchat_cmds[0])
        self.assertGreaterEqual(elapsed2, 2.0, f"expected wait >=2.0s before newchat, got {elapsed2:.2f}s")

        # Existing JSON keys must NOT be overwritten by stderr diag merge
        existing_data = {"ok": False, "code": 11, "password_required": False, "error": lock_stderr}
        diag = mod._extract_dump_stderr_diag(existing_data)
        merged = dict(existing_data)
        for k, v in diag.items():
            if k not in merged:
                merged[k] = v
        self.assertIs(merged["password_required"], False)
        self.assertEqual(merged["window_unavailable_reason"], "password_locked")

    # ------------------------------------------------------------------
    # M: [P1-2] DisplayWakeLease suspend_for_lock prevents resurrection until resume_after_unlock
    # ------------------------------------------------------------------
    def test_m_display_wake_lease_suspend_prevents_resurrection(self) -> None:
        mod = _load_gar("gar_test_m", self.state_dir)

        for keep_disp in ("", "1"):
            with self.subTest(keep_display=keep_disp):
                with mock.patch.dict(os.environ, {"GEMINI_APP_KEEP_DISPLAY_AWAKE": keep_disp}, clear=False):
                    lease = mod.DisplayWakeLease(owner_pid=os.getpid())
                    start_calls: list[float] = []

                    def fake_start(rem, _calls=start_calls, _lease=lease):
                        _calls.append(rem)
                        _lease.proc = mock.MagicMock()
                        _lease.proc.poll.return_value = None
                        _lease.expires_at = time.monotonic() + rem
                        return True

                    with mock.patch.object(lease, "start", side_effect=fake_start), \
                         mock.patch.object(mod, "_is_screen_locked_fast", return_value=False):
                        lease.suspend_for_lock()
                        self.assertTrue(lease.suspended_for_lock)
                        for _ in range(5):
                            lease._last_lock_check_ts = time.monotonic() - 10.0
                            lease.renew_if_needed(300)
                        self.assertEqual(len(start_calls), 0, "renew_if_needed must never restart while suspended_for_lock")
                        self.assertTrue(lease.resume_after_unlock(300))
                        self.assertFalse(lease.suspended_for_lock)
                        self.assertEqual(len(start_calls), 1, "resume_after_unlock must restart exactly once")

        # KEEP_DISPLAY_AWAKE=1 slice detecting lock sets suspended_for_lock and blocks subsequent renew
        with mock.patch.dict(os.environ, {"GEMINI_APP_KEEP_DISPLAY_AWAKE": "1"}, clear=False):
            lease2 = mod.DisplayWakeLease(owner_pid=os.getpid())
            start_calls2: list[float] = []
            fake_proc = mock.MagicMock()
            fake_proc.poll.return_value = None
            lease2.proc = fake_proc
            lease2.expires_at = time.monotonic() + 300
            lease2._last_lock_check_ts = time.monotonic() - 10.0
            with mock.patch.object(lease2, "start", side_effect=lambda rem: (start_calls2.append(rem) or True)), \
                 mock.patch.object(mod, "_is_screen_locked_fast", return_value=True):
                lease2.renew_if_needed(300)
            self.assertTrue(lease2.suspended_for_lock)
            self.assertIsNone(lease2.proc)
            with mock.patch.object(lease2, "start", side_effect=lambda rem: (start_calls2.append(rem) or True)), \
                 mock.patch.object(mod, "_is_screen_locked_fast", return_value=False):
                lease2.renew_if_needed(300)
                lease2.renew_if_needed(300)
            self.assertEqual(len(start_calls2), 0)

        # [P2-4] KEEP_DISPLAY_AWAKE=1 slice returning None (indeterminate) also suspends and revokes -d
        with mock.patch.dict(os.environ, {"GEMINI_APP_KEEP_DISPLAY_AWAKE": "1"}, clear=False):
            lease3 = mod.DisplayWakeLease(owner_pid=os.getpid())
            start_calls3: list[float] = []
            fake_proc3 = mock.MagicMock()
            fake_proc3.poll.return_value = None
            lease3.proc = fake_proc3
            lease3.expires_at = time.monotonic() + 300
            lease3._last_lock_check_ts = time.monotonic() - 10.0
            with mock.patch.object(lease3, "start", side_effect=lambda rem: (start_calls3.append(rem) or True)), \
                 mock.patch.object(mod, "_is_screen_locked_fast", return_value=None):
                lease3.renew_if_needed(300)
            self.assertTrue(lease3.suspended_for_lock)
            self.assertIsNone(lease3.proc)
            self.assertEqual(len(start_calls3), 0)

    # ------------------------------------------------------------------
    # N: [P2-1] _is_cold_start_allowed rejects lock_signal_indeterminate
    # ------------------------------------------------------------------
    def test_n_cold_start_rejects_lock_signal_indeterminate(self) -> None:
        mod = _load_gar("gar_test_n", self.state_dir)
        base = {
            "gemini_running": False,
            "window_unavailable_reason": "app_not_running",
            "password_required": False,
        }
        self.assertTrue(mod._is_cold_start_allowed(base))
        self.assertFalse(mod._is_cold_start_allowed({**base, "lock_signal_indeterminate": True}))

    # ------------------------------------------------------------------
    # O: [P1-1] cmd_run poll loop triggers auto-restart on unlocked ax_ipc_degraded/timeout, never when locked
    # ------------------------------------------------------------------
    def test_o_poll_ax_degraded_triggers_restart_and_locked_blocks(self) -> None:
        scenarios = [
            (
                "unlocked_degraded_5x",
                {
                    "ok": False,
                    "code": 13,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "scroll_find_conv",
                },
                13,
                True,
            ),
            (
                "unlocked_timeout_5x",
                {
                    "ok": False,
                    "code": 13,
                    "timeout": True,
                    "conv_found": False,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "scroll_find_conv",
                },
                13,
                True,
            ),
            (
                "locked_degraded_5x_must_not_restart",
                {
                    "ok": False,
                    "code": 11,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": True,
                    "screen_locked": True,
                    "display_asleep": False,
                    "window_unavailable_reason": "password_locked",
                    "last_ax_phase": "scroll_find_conv",
                },
                11,
                False,
            ),
        ]
        for label, cs_payload, cs_code, expect_restart in scenarios:
            with self.subTest(case=label):
                case_dir = self.tmp / label
                st_dir = case_dir / "state"
                pr_dir = case_dir / "proj"
                st_dir.mkdir(parents=True, exist_ok=True)
                pr_dir.mkdir(parents=True, exist_ok=True)
                brief = case_dir / "brief.md"
                brief.write_text("poll restart test", encoding="utf-8")
                mod = _load_gar(f"gar_test_o_{label}", st_dir)
                cs_count = [0]
                restart_triggers: list[str] = []

                def fake_helper(args, timeout_sec=None, **_kw):
                    cmd = args[0] if args else ""
                    if cmd == "resolve-mount":
                        return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
                    if cmd == "dispatch":
                        return 0, {"ok": True, "conv_id": f"c_{label}", "mount_dir": str(pr_dir), "dispatch_mode": "new_menu"}
                    if cmd == "conv-status":
                        cs_count[0] += 1
                        if cs_count[0] <= 5:
                            mod.record_helper_metric(
                                "conv-status",
                                2.0,
                                ok=False,
                                timeout=bool(cs_payload.get("timeout")),
                                code=cs_code,
                                conv_scan_skipped=bool(cs_payload.get("conv_scan_skipped")),
                                last_ax_phase=str(cs_payload.get("last_ax_phase") or ""),
                                lock_diag=mod.extract_ax_lock_diagnostics(cs_payload),
                            )
                            return cs_code, dict(cs_payload)
                        tdirs = sorted((pr_dir / ".gemini-task").glob("*"))
                        if tdirs:
                            (tdirs[-1] / "result.md").write_text("poll done\nDONE\n", encoding="utf-8")
                        return 0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": False, "needs_attention": False}
                    return 0, {"ok": True}

                def fake_restart(_pool, trigger="dispatch", **_kw):
                    restart_triggers.append(trigger)
                    return True, {"restarted": True}

                env_ov = {
                    "GEMINI_APP_RUN_DISABLE_AUTO_RESTART": "",
                    "GEMINI_APP_RUN_ENABLE_AUTO_RESTART": "1",
                }
                ns = mod.argparse.Namespace(
                    dir=str(pr_dir),
                    brief=str(brief),
                    timeout=1.0,
                    poll=0.2,
                    allow_folder_menu=False,
                    allow_open_panel=False,
                    conv_id=None,
                    model=None,
                    line=None,
                    app_tag=None,
                    conv_title=None,
                    steer_file=None,
                    quality_gate=False,
                )
                with mock.patch.dict(os.environ, env_ov, clear=False), \
                     mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
                     mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
                     mock.patch.object(mod, "get_continue_check_interval_sec", return_value=0.0), \
                     mock.patch.object(mod, "maybe_auto_restart_gemini_app_locked", side_effect=fake_restart), \
                     mock.patch.object(mod.time, "sleep", return_value=None):
                    rc = mod.cmd_run(ns)
                self.assertEqual(rc, 0, f"{label}: unexpected rc={rc}")
                self.assertGreaterEqual(cs_count[0], 6)
                poll_triggers = [t for t in restart_triggers if t == "poll"]
                if expect_restart:
                    self.assertIn("poll", poll_triggers, f"{label}: expected trigger='poll', got {restart_triggers}")
                else:
                    self.assertEqual(poll_triggers, [], f"{label}: locked state must never trigger poll restart, got {restart_triggers}")

    # ------------------------------------------------------------------
    # P: [P1-2] Unlocked ax_ipc_degraded across all 4 callsites & locked fallback still returns 11
    # ------------------------------------------------------------------
    def test_p_ax_degraded_4_callsites_and_locked_still_11(self) -> None:
        mod = _load_gar("gar_test_p", self.state_dir)
        unlocked_cb = {
            "ok": False,
            "code": 13,
            "conv_found": False,
            "conv_scan_skipped": True,
            "ax_ipc_degraded": True,
            "password_required": False,
            "screen_locked": False,
            "display_asleep": False,
            "last_ax_phase": "scroll_find_conv",
            "error": "AX IPC 连续超时熔断",
        }
        locked_cb = {
            "ok": False,
            "code": 11,
            "conv_found": False,
            "conv_scan_skipped": True,
            "ax_ipc_degraded": True,
            "password_required": True,
            "screen_locked": True,
            "display_asleep": False,
            "window_unavailable_reason": "password_locked",
            "last_ax_phase": "scroll_find_conv",
            "error": "锁屏伴随熔断",
        }

        # 0) is_screen_or_window_unavailable contract
        self.assertEqual(mod.is_screen_or_window_unavailable(unlocked_cb, 13), (False, ""))
        self.assertEqual(mod.is_screen_or_window_unavailable(unlocked_cb, 11, allow_cold_start=True), (False, ""))
        self.assertEqual(mod.is_screen_or_window_unavailable(locked_cb, 11), (True, "password_locked"))
        self.assertEqual(mod.is_screen_or_window_unavailable(locked_cb, 11, allow_cold_start=True), (True, "password_locked"))

        # 1) filter_preferred_convs_live
        with mock.patch.object(mod, "run_helper_json", return_value=(13, unlocked_cb)):
            filtered, excluded, _dirty, abort_pair = mod.filter_preferred_convs_live(
                ["c_pref"], [], {"conversations": {}}
            )
        self.assertIsNone(abort_pair)
        self.assertEqual(filtered, [])
        self.assertEqual(excluded, ["c_pref"])

        with mock.patch.object(mod, "run_helper_json", return_value=(11, locked_cb)):
            _f2, _e2, _d2, abort_locked = mod.filter_preferred_convs_live(
                ["c_pref"], [], {"conversations": {}}
            )
        self.assertIsNotNone(abort_locked)
        self.assertEqual(abort_locked[0], 11)

        # 2) check_conv_health_locked
        with mock.patch.object(mod, "run_helper_json", return_value=(13, unlocked_cb)):
            ok_h, code_h, _msg_h, _data_h = mod.check_conv_health_locked("c_h", {"conversations": {}})
        self.assertFalse(ok_h)
        self.assertEqual(code_h, 13)

        with mock.patch.object(mod, "run_helper_json", return_value=(11, locked_cb)):
            ok_hl, code_hl, _msg_hl, _data_hl = mod.check_conv_health_locked("c_h", {"conversations": {}})
        self.assertFalse(ok_hl)
        self.assertEqual(code_hl, 11)

        # 3) steer_conv_locked
        with mock.patch.object(mod, "run_helper_json", return_value=(13, unlocked_cb)):
            ok_s, _err_s, out_s = mod.steer_conv_locked("c_s", str(self.proj_dir), "hi")
        self.assertFalse(ok_s)
        self.assertEqual(out_s.get("_code"), 13)
        self.assertEqual(out_s.get("code"), 13)
        self.assertIs(out_s.get("_steer_retryable"), False)

        with mock.patch.object(mod, "run_helper_json", return_value=(11, locked_cb)):
            ok_sl, _err_sl, out_sl = mod.steer_conv_locked("c_s", str(self.proj_dir), "hi")
        self.assertFalse(ok_sl)
        self.assertEqual(out_sl.get("_code"), 11)
        self.assertIs(out_sl.get("_steer_retryable"), True)

        # 4) precheck-conv-status in cmd_run must skip degraded candidate and continue to dispatch (not abort 11)
        brief = self.tmp / "brief_p.md"
        brief.write_text("precheck degraded test", encoding="utf-8")
        now_ts = time.time()
        mod.save_pool({
            "conversations": {
                "c_stale": {
                    "conv_id": "c_stale",
                    "mount_dir": str(self.proj_dir),
                    "status": "idle",
                    "turns": 0,
                    "last_used_ts": now_ts,
                    "last_done": True,
                }
            }
        })
        seen_cmds: list[str] = []

        def fake_precheck_helper(args, timeout_sec=None, **_kw):
            cmd = args[0] if args else ""
            seen_cmds.append(cmd)
            if cmd == "resolve-mount":
                return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(self.proj_dir)}
            if cmd == "conv-status":
                return 13, dict(unlocked_cb)
            if cmd == "dispatch":
                tdirs = sorted((self.proj_dir / ".gemini-task").glob("*"))
                if tdirs:
                    (tdirs[-1] / "result.md").write_text("dispatched ok\nDONE\n", encoding="utf-8")
                return 0, {"ok": True, "conv_id": "c_new", "mount_dir": str(self.proj_dir), "dispatch_mode": "new_menu"}
            return 0, {"ok": True}

        ns_p = mod.argparse.Namespace(
            dir=str(self.proj_dir),
            brief=str(brief),
            timeout=1.0,
            poll=0.2,
            allow_folder_menu=False,
            allow_open_panel=False,
            conv_id=None,
            model=None,
            line=None,
            app_tag=None,
            conv_title=None,
            steer_file=None,
            quality_gate=False,
        )
        with mock.patch.object(mod, "run_helper_json", side_effect=fake_precheck_helper), \
             mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
             mock.patch.object(mod.time, "sleep", return_value=None):
            rc_p = mod.cmd_run(ns_p)
        self.assertEqual(rc_p, 0)
        self.assertIn("conv-status", seen_cmds)
        self.assertIn("dispatch", seen_cmds)

    # ------------------------------------------------------------------
    # Q: [P2-1] _check_restart_lock_blocked fails closed when c_code==0 misses lock keys
    # ------------------------------------------------------------------
    def test_q_restart_lock_gate_missing_keys_fail_closed(self) -> None:
        mod = _load_gar("gar_test_q", self.state_dir)
        cases = [
            ("missing_password_required", (0, {"ok": True}), False, True),
            ("none_password_required", (0, {"ok": True, "password_required": None}), False, True),
            ("explicit_false_basic_ok", (0, {"ok": True, "password_required": False}), False, False),
            ("awake_missing_screen_locked", (0, {"ok": True, "password_required": False, "display_asleep": False}), True, True),
            ("awake_missing_display_asleep", (0, {"ok": True, "password_required": False, "screen_locked": False}), True, True),
            ("awake_all_explicit_false_ok", (0, {"ok": True, "password_required": False, "screen_locked": False, "display_asleep": False}), True, False),
        ]
        for name, check_ret, req_awake, exp_blocked in cases:
            with self.subTest(case=name):
                with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
                     mock.patch.object(mod, "run_helper_json", return_value=check_ret):
                    blocked, reason = mod._check_restart_lock_blocked(require_unlocked_awake=req_awake)
                self.assertEqual(blocked, exp_blocked, f"{name}: blocked={blocked}, reason={reason}")
                if exp_blocked:
                    self.assertTrue(reason)

        swift_src = (REPO_ROOT / "ax_helper.swift").read_text(encoding="utf-8")
        self.assertIn('\\"password_required\\":\\(out.password_required ?? true)', swift_src)

    # ------------------------------------------------------------------
    # R: [P2-2] NON_APP_TIMEOUT_PHASES & app_not_running excluded; acquireMainWindow guards !gAXCircuitBroken
    # ------------------------------------------------------------------
    def test_r_non_app_timeout_phases_and_app_not_running_excluded(self) -> None:
        mod = _load_gar("gar_test_r", self.state_dir)
        self.assertIn("", mod.NON_APP_TIMEOUT_PHASES)
        self.assertIn("init", mod.NON_APP_TIMEOUT_PHASES)
        for bad_sample in (
            {"timeout": True, "last_ax_phase": ""},
            {"timeout": True, "last_ax_phase": "init"},
            {"ax_ipc_degraded": True, "last_ax_phase": ""},
            {"ax_ipc_degraded": True, "last_ax_phase": "init"},
            {"timeout": True, "last_ax_phase": "scroll_find_conv", "window_unavailable_reason": "app_not_running"},
            {"ax_ipc_degraded": True, "last_ax_phase": "scroll_find_conv", "lock_diag": {"window_unavailable_reason": "app_not_running"}},
        ):
            with self.subTest(sample=bad_sample):
                self.assertFalse(mod._is_true_app_ax_timeout(bad_sample), bad_sample)
        self.assertTrue(mod._is_true_app_ax_timeout({"timeout": True, "last_ax_phase": "scroll_find_conv"}))

        swift_src = (REPO_ROOT / "ax_helper.swift").read_text(encoding="utf-8")
        self.assertIn("if mode == .allowCreate && failure.reason == .wakeTimeoutNoWindow && !gAXCircuitBroken {", swift_src)

    # ------------------------------------------------------------------
    # S: [P1-2/P2-2] followup-send keeps locked+degraded as 11, unlocked degraded as 13, mismatch as 13+mount_mismatch
    # ------------------------------------------------------------------
    def test_s_followup_ax_degraded_locked_vs_unlocked_and_mismatch_preserved(self) -> None:
        cases = [
            (
                "locked_degraded_keeps_11",
                11,
                {
                    "ok": False,
                    "code": 11,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": True,
                    "screen_locked": True,
                    "display_asleep": False,
                    "window_unavailable_reason": "password_locked",
                    "last_ax_phase": "scroll_find_conv",
                    "error": "AX IPC 连续超时熔断，未能续跑会话",
                },
                11,
                False,
                None,
            ),
            (
                "unlocked_degraded_returns_13",
                13,
                {
                    "ok": False,
                    "code": 13,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "scroll_find_conv",
                    "error": "AX IPC 连续超时熔断，侧边栏扫描中止",
                },
                13,
                False,
                None,
            ),
            (
                "unlocked_maybe_sent_degraded_keeps_14",
                14,
                {
                    "ok": False,
                    "code": 14,
                    "error": "点击发送后未清空（MAYBE_SENT）",
                    "ax_ipc_degraded": True,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "ax_scan",
                },
                14,
                False,
                None,
            ),
            (
                "locked_maybe_sent_keeps_11",
                11,
                {
                    "ok": False,
                    "code": 11,
                    "error": "点击发送后锁屏且状态未知（MAYBE_SENT）",
                    "ax_ipc_degraded": True,
                    "password_required": True,
                    "screen_locked": True,
                    "display_asleep": False,
                    "window_unavailable_reason": "password_locked",
                    "last_ax_phase": "ax_scan",
                },
                11,
                False,
                None,
            ),
            (
                "mismatch_13_marks_pool_and_suggests_new",
                13,
                {
                    "ok": False,
                    "code": 13,
                    "conv_found": False,
                    "error": "防串话护栏拦截：侧边栏未找到本件租用的会话",
                },
                13,
                True,
                "mount_mismatch",
            ),
        ]
        for label, c_code, c_payload, exp_rc, exp_suggest_new, exp_outcome in cases:
            with self.subTest(case=label):
                case_dir = self.tmp / f"s_{label}"
                st_dir = case_dir / "state"
                pr_dir = case_dir / "proj"
                st_dir.mkdir(parents=True, exist_ok=True)
                pr_dir.mkdir(parents=True, exist_ok=True)
                brief = case_dir / "brief.md"
                brief.write_text("followup test", encoding="utf-8")
                mod = _load_gar(f"gar_test_s_{label}", st_dir)
                mod.save_pool({
                    "conversations": {
                        "c_fu": {
                            "conv_id": "c_fu",
                            "mount_dir": str(pr_dir),
                            "status": "idle",
                            "turns": 1,
                            "last_used_ts": time.time(),
                            "last_done": True,
                        }
                    }
                })

                def fake_fu_helper(args, timeout_sec=None, **_kw):
                    cmd = args[0] if args else ""
                    if cmd == "resolve-mount":
                        return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
                    if cmd == "conv-status":
                        return 0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": False, "needs_attention": False}
                    if cmd == "continue-conv":
                        return c_code, dict(c_payload)
                    return 0, {"ok": True}

                ns_s = mod.argparse.Namespace(
                    dir=str(pr_dir),
                    brief=str(brief),
                    timeout=1.0,
                    poll=0.2,
                    allow_folder_menu=False,
                    allow_open_panel=False,
                    conv_id="c_fu",
                    model=None,
                    line=None,
                    app_tag=None,
                    conv_title=None,
                    steer_file=None,
                    quality_gate=False,
                )
                with mock.patch.object(mod, "run_helper_json", side_effect=fake_fu_helper), \
                     mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
                     mock.patch.object(mod.time, "sleep", return_value=None):
                    rc_s = mod.cmd_run(ns_s)
                self.assertEqual(rc_s, exp_rc, label)
                state_files = list((st_dir / "tasks").glob("*.json"))
                self.assertEqual(len(state_files), 1, state_files)
                st_data = json.loads(state_files[0].read_text(encoding="utf-8"))
                err_s = str(st_data.get("error") or "")
                if exp_suggest_new:
                    self.assertIn("请改用新派", err_s, f"{label}: {err_s}")
                else:
                    self.assertNotIn("请改用新派", err_s, f"{label}: {err_s}")
                if label == "unlocked_maybe_sent_degraded_keeps_14":
                    self.assertIn("MAYBE_SENT", err_s, f"{label}: {err_s}")
                if exp_outcome is not None:
                    pool_after = mod.load_pool()
                    self.assertEqual(pool_after["conversations"]["c_fu"].get("last_outcome"), exp_outcome)

    # ------------------------------------------------------------------
    # T: [P1-1] 首拍拿窗阶段熔断 last_ax_phase="ax_scan" 连续 5 拍触发 trigger="poll" 重启
    # ------------------------------------------------------------------
    def test_t_first_beat_ax_scan_circuit_break_triggers_poll_restart(self) -> None:
        case_dir = self.tmp / "t_first_beat_restart"
        st_dir = case_dir / "state"
        pr_dir = case_dir / "proj"
        st_dir.mkdir(parents=True, exist_ok=True)
        pr_dir.mkdir(parents=True, exist_ok=True)
        brief = case_dir / "brief.md"
        brief.write_text("first beat freeze test", encoding="utf-8")
        mod = _load_gar("gar_test_t", st_dir)
        mod.save_pool({
            "conversations": {
                "c_t": {
                    "conv_id": "c_t",
                    "mount_dir": str(pr_dir),
                    "status": "idle",
                    "turns": 1,
                    "last_used_ts": time.time(),
                    "last_done": True,
                }
            }
        })

        cs_calls = 0
        restart_triggers: list[str] = []

        def fake_helper(args, timeout_sec=None, **_kw):
            nonlocal cs_calls
            cmd = args[0] if args else ""
            if cmd == "resolve-mount":
                return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
            if cmd == "dispatch":
                return 0, {"ok": True, "conv_id": "c_t", "mount_dir": str(pr_dir), "dispatch_mode": "reuse"}
            if cmd == "conv-status":
                cs_calls += 1
                payload = {
                    "ok": False,
                    "code": 13,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "ax_scan",
                    "last_ax_timeout_count": 3,
                    "error": "AX IPC 连续超时熔断，未能获取主窗口",
                }
                mod.record_helper_metric(
                    "conv-status",
                    1.0,
                    ok=False,
                    timeout=False,
                    code=13,
                    conv_scan_skipped=True,
                    last_ax_phase="ax_scan",
                    last_ax_timeout_count=3,
                    lock_diag={
                        "ax_ipc_degraded": True,
                        "password_required": False,
                        "screen_locked": False,
                        "display_asleep": False,
                    },
                )
                return 13, payload
            return 0, {"ok": True}

        def fake_restart(_pool, *, trigger="dispatch", now_ts=None):
            restart_triggers.append(trigger)
            return True, {"restarted": True}

        clock = {"t": time.time()}

        def fake_time():
            return clock["t"]

        def fake_sleep(_sec):
            clock["t"] += 1.0

        ns = mod.argparse.Namespace(
            dir=str(pr_dir),
            brief=str(brief),
            timeout=6.0,
            poll=0.2,
            allow_folder_menu=False,
            allow_open_panel=False,
            conv_id=None,
            model=None,
            line=None,
            app_tag=None,
            conv_title=None,
            steer_file=None,
            quality_gate=False,
        )
        with mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
             mock.patch.object(mod, "maybe_auto_restart_gemini_app_locked", side_effect=fake_restart), \
             mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
             mock.patch.object(mod, "is_auto_restart_enabled", return_value=True), \
             mock.patch.object(mod.time, "time", side_effect=fake_time), \
             mock.patch.object(mod.time, "sleep", side_effect=fake_sleep):
            mod.cmd_run(ns)

        self.assertGreaterEqual(cs_calls, 5, f"cs_calls={cs_calls}")
        self.assertIn("poll", restart_triggers, f"restart_triggers={restart_triggers}")

    # ------------------------------------------------------------------
    # U: [P1-2] code=0, ok=True, in_progress=False, ax_ipc_degraded=True 被前置拦截
    # ------------------------------------------------------------------
    def test_u_ax_ipc_degraded_fake_ok_blocked_in_poll_and_slot_idle(self) -> None:
        mod = _load_gar("gar_test_u", self.state_dir)
        fake_ok = {
            "ok": True,
            "code": 0,
            "conv_found": True,
            "conv_scan_skipped": False,
            "in_progress": False,
            "needs_attention": False,
            "ax_ipc_degraded": True,
            "last_ax_phase": "scroll_find_conv",
        }
        self.assertEqual(mod.classify_poll_skip(0, fake_ok), "locked_or_skip_b")

        with mock.patch.object(mod, "run_helper_json", return_value=(0, fake_ok)), \
             mock.patch.object(mod.time, "sleep", return_value=None):
            self.assertFalse(mod.wait_prepared_slot_idle("c_u", max_wait_sec=0.5))

    # ------------------------------------------------------------------
    # V: [P1-2] followup-send 收到中途锁屏伴随侧栏后熔断（含 code=14 带锁诊断）稳定保 11
    # ------------------------------------------------------------------
    def test_v_followup_midway_lock_post_sidebar_circuit_break_keeps_11(self) -> None:
        cases = [
            (
                "code_11_post_sidebar",
                11,
                {
                    "ok": False,
                    "code": 11,
                    "conv_found": False,
                    "conv_scan_skipped": True,
                    "ax_ipc_degraded": True,
                    "password_required": True,
                    "screen_locked": True,
                    "display_asleep": False,
                    "window_unavailable_reason": "password_locked",
                    "last_ax_phase": "scroll_find_conv",
                    "error": "AX IPC 连续超时熔断，正文区检查中止",
                },
            ),
            (
                "code_14_with_lock_diag",
                14,
                {
                    "ok": False,
                    "code": 14,
                    "conv_found": True,
                    "ax_ipc_degraded": True,
                    "password_required": True,
                    "screen_locked": True,
                    "display_asleep": False,
                    "window_unavailable_reason": "password_locked",
                    "last_ax_phase": "scroll_find_conv",
                    "error": "切换会话后未就绪",
                },
            ),
        ]
        for label, c_code, c_payload in cases:
            with self.subTest(case=label):
                case_dir = self.tmp / f"v_{label}"
                st_dir = case_dir / "state"
                pr_dir = case_dir / "proj"
                st_dir.mkdir(parents=True, exist_ok=True)
                pr_dir.mkdir(parents=True, exist_ok=True)
                brief = case_dir / "brief.md"
                brief.write_text("midway lock test", encoding="utf-8")
                mod = _load_gar(f"gar_test_v_{label}", st_dir)
                mod.save_pool({
                    "conversations": {
                        "c_v": {
                            "conv_id": "c_v",
                            "mount_dir": str(pr_dir),
                            "status": "idle",
                            "turns": 1,
                            "last_used_ts": time.time(),
                            "last_done": True,
                        }
                    }
                })

                def fake_helper(args, timeout_sec=None, **_kw):
                    cmd = args[0] if args else ""
                    if cmd == "resolve-mount":
                        return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
                    if cmd == "conv-status":
                        return 0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": False, "needs_attention": False}
                    if cmd == "continue-conv":
                        return c_code, dict(c_payload)
                    return 0, {"ok": True}

                ns = mod.argparse.Namespace(
                    dir=str(pr_dir),
                    brief=str(brief),
                    timeout=1.0,
                    poll=0.2,
                    allow_folder_menu=False,
                    allow_open_panel=False,
                    conv_id="c_v",
                    model=None,
                    line=None,
                    app_tag=None,
                    conv_title=None,
                    steer_file=None,
                    quality_gate=False,
                )
                with mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
                     mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
                     mock.patch.object(mod.time, "sleep", return_value=None):
                    rc = mod.cmd_run(ns)
                self.assertEqual(rc, 11, label)

    # ------------------------------------------------------------------
    # W: [P2-1] 未达慢速阈值时零 app-restart 锁申请（含并发窗口二次无锁预判）
    # ------------------------------------------------------------------
    def test_w_poll_restart_no_lock_when_below_slow_threshold(self) -> None:
        case_dir = self.tmp / "w_no_restart_lock"
        st_dir = case_dir / "state"
        pr_dir = case_dir / "proj"
        st_dir.mkdir(parents=True, exist_ok=True)
        pr_dir.mkdir(parents=True, exist_ok=True)
        brief = case_dir / "brief.md"
        brief.write_text("no restart lock test", encoding="utf-8")
        mod = _load_gar("gar_test_w", st_dir)
        mod.save_pool({
            "conversations": {
                "c_w": {
                    "conv_id": "c_w",
                    "mount_dir": str(pr_dir),
                    "status": "idle",
                    "turns": 1,
                    "last_used_ts": time.time(),
                    "last_done": True,
                }
            }
        })

        # 仅写入 2 条慢样本（未达 5 条窗口阈值）
        for _ in range(2):
            mod.record_helper_metric(
                "conv-status",
                20.0,
                ok=True,
                timeout=False,
                code=0,
                conv_scan_skipped=False,
                last_ax_phase="scroll_find_conv",
                ax_scan_ms=20000.0,
            )

        app_restart_lock_calls = 0
        orig_fair_lock = mod.fair_lock

        def spy_fair_lock(label, *args, **kwargs):
            nonlocal app_restart_lock_calls
            if label == "app-restart":
                app_restart_lock_calls += 1
            return orig_fair_lock(label, *args, **kwargs)

        def fake_helper(args, timeout_sec=None, **_kw):
            cmd = args[0] if args else ""
            if cmd == "resolve-mount":
                return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
            if cmd == "dispatch":
                return 0, {"ok": True, "conv_id": "c_w", "mount_dir": str(pr_dir), "dispatch_mode": "reuse"}
            if cmd == "conv-status":
                return 0, {"ok": True, "conv_found": True, "conv_scan_skipped": False, "in_progress": True, "needs_attention": False}
            return 0, {"ok": True}

        clock = {"t": time.time()}

        def fake_time():
            return clock["t"]

        def fake_sleep(_sec):
            clock["t"] += 0.6

        ns = mod.argparse.Namespace(
            dir=str(pr_dir),
            brief=str(brief),
            timeout=1.5,
            poll=0.2,
            allow_folder_menu=False,
            allow_open_panel=False,
            conv_id=None,
            model=None,
            line=None,
            app_tag=None,
            conv_title=None,
            steer_file=None,
            quality_gate=False,
        )
        # 场景 1：真实未达慢阈值
        with mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
             mock.patch.object(mod, "fair_lock", side_effect=spy_fair_lock), \
             mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
             mock.patch.object(mod, "is_auto_restart_enabled", return_value=True), \
             mock.patch.object(mod.time, "time", side_effect=fake_time), \
             mock.patch.object(mod.time, "sleep", side_effect=fake_sleep):
            mod.cmd_run(ns)
        self.assertEqual(app_restart_lock_calls, 0, f"expected 0, got {app_restart_lock_calls}")

        # 场景 2：即使 should_attempt_auto_restart 被外部放行，拿锁前的无锁 evaluate_app_slow 仍阻断抢锁
        clock["t"] = time.time()
        with mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
             mock.patch.object(mod, "fair_lock", side_effect=spy_fair_lock), \
             mock.patch.object(mod, "should_attempt_auto_restart", return_value=True), \
             mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
             mock.patch.object(mod, "is_auto_restart_enabled", return_value=True), \
             mock.patch.object(mod.time, "time", side_effect=fake_time), \
             mock.patch.object(mod.time, "sleep", side_effect=fake_sleep):
            mod.cmd_run(ns)
        self.assertEqual(app_restart_lock_calls, 0, f"expected 0 even with should_attempt_auto_restart=True, got {app_restart_lock_calls}")

    # ------------------------------------------------------------------
    # X: [P1-2] restart_gemini_app_process handles dump circuit-break exit 13 (no open -g) & 11 (immediate abort)
    # ------------------------------------------------------------------
    def test_x_restart_dump_circuit_break_13_and_11(self) -> None:
        mod = _load_gar("gar_test_x", self.state_dir)

        # Case 1: unlocked dump circuit break (code=13, empty window_unavailable_reason)
        open_calls_13: list[list[str]] = []
        launched_13 = [False]
        mono = {"t": 100.0}

        def fake_subproc_13(cmd, **_kwargs):
            open_calls_13.append(list(cmd))
            if cmd[:2] == ["open", "-g"] and "/Applications/Gemini.app" in cmd:
                launched_13[0] = True
            return mock.MagicMock(returncode=0, stdout="", stderr="")

        def fake_pids_13():
            return [(5151, "00:01")] if launched_13[0] else []

        def fake_mono():
            return mono["t"]

        def fake_sleep_13(sec):
            mono["t"] += max(0.5, float(sec))

        cb_13_stderr = (
            "AX IPC 连续超时熔断，未能完整读取 AX 树 "
            "[ax_ipc_degraded=true, last_ax_phase=ax_scan] "
            "[window_unavailable_reason=, screen_locked=Optional(false), "
            "display_asleep=false, password_required=false, keybag_lock_state=0, saver_probe_mode=native]"
        )
        dump_calls_13 = [0]

        def fake_helper_13(args, timeout_sec=None, **_kw):
            if args and args[0] == "check":
                return (0, {"ok": True, "password_required": False, "screen_locked": False, "display_asleep": False, "lock_signal_indeterminate": False})
            dump_calls_13[0] += 1
            return (13, {"ok": False, "code": 13, "error": cb_13_stderr})

        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", side_effect=fake_pids_13), \
             mock.patch.object(mod.os, "kill"), \
             mock.patch.object(mod.subprocess, "run", side_effect=fake_subproc_13), \
             mock.patch.object(mod, "APP_LAUNCH_WAIT_SEC", 4.0), \
             mock.patch.object(mod.time, "monotonic", side_effect=fake_mono), \
             mock.patch.object(mod.time, "sleep", side_effect=fake_sleep_13), \
             mock.patch.object(mod, "run_helper_json", side_effect=fake_helper_13):
            ok_13, msg_13, _ = mod.restart_gemini_app_process()
        self.assertFalse(ok_13, msg_13)
        self.assertGreaterEqual(dump_calls_13[0], 1)
        self.assertIn("主窗口未就绪", msg_13)
        self.assertFalse(any("googlegemini://newchat" in c for c in open_calls_13), open_calls_13)

        # Case 2: midway lock dump circuit break (code=11, password_required=true) -> abort immediately
        open_calls_11: list[list[str]] = []
        launched_11 = [False]
        dump_calls_11 = [0]

        def fake_subproc_11(cmd, **_kwargs):
            open_calls_11.append(list(cmd))
            if cmd[:2] == ["open", "-g"] and "/Applications/Gemini.app" in cmd:
                launched_11[0] = True
            return mock.MagicMock(returncode=0, stdout="", stderr="")

        def fake_pids_11():
            return [(5252, "00:01")] if launched_11[0] else []

        def fake_helper_11(args, timeout_sec=None, **_kw):
            if args and args[0] == "check":
                return (0, {"ok": True, "password_required": False, "screen_locked": False, "display_asleep": False, "lock_signal_indeterminate": False})
            dump_calls_11[0] += 1
            return (11, {
                "ok": False,
                "code": 11,
                "error": (
                    "AX IPC 连续超时熔断，未能完整读取 AX 树 "
                    "[ax_ipc_degraded=true, last_ax_phase=ax_scan] "
                    "[window_unavailable_reason=password_locked, screen_locked=Optional(true), "
                    "display_asleep=false, password_required=true, keybag_lock_state=1, saver_probe_mode=native]"
                ),
            })

        t0 = time.monotonic()
        with mock.patch.object(mod, "_is_screen_locked_fast", return_value=False), \
             mock.patch.object(mod, "get_gemini_app_pids", side_effect=fake_pids_11), \
             mock.patch.object(mod.os, "kill"), \
             mock.patch.object(mod.subprocess, "run", side_effect=fake_subproc_11), \
             mock.patch.object(mod, "run_helper_json", side_effect=fake_helper_11):
            ok_11, msg_11, _ = mod.restart_gemini_app_process()
        wall = time.monotonic() - t0
        self.assertFalse(ok_11, msg_11)
        self.assertIn("锁屏需密码", msg_11)
        self.assertEqual(dump_calls_11[0], 1)
        self.assertLess(wall, 1.0, f"expected early abort <1s, got {wall:.2f}s")
        self.assertFalse(any("googlegemini://newchat" in c for c in open_calls_11), open_calls_11)

    # ------------------------------------------------------------------
    # Y: [P2-1] dispatch AX timeout excludes candidate this round without marking pool last_outcome="failed"
    # ------------------------------------------------------------------
    def test_y_dispatch_ax_timeout_excludes_without_marking_pool_failed(self) -> None:
        cases = [
            (
                "ax_timeout_keeps_done",
                "c_innocent",
                {
                    "ok": False,
                    "code": 14,
                    "conv_id": "c_innocent",
                    "dispatch_mode": "reuse",
                    "ax_ipc_degraded": True,
                    "password_required": False,
                    "screen_locked": False,
                    "display_asleep": False,
                    "last_ax_phase": "ax_scan",
                    "error": "AX IPC 连续超时熔断",
                },
                "done",
            ),
            (
                "real_conv_fail_marks_failed",
                "c_bad",
                {
                    "ok": False,
                    "code": 14,
                    "conv_id": "c_bad",
                    "dispatch_mode": "reuse",
                    "error": "发送失败（输入框不可用）",
                },
                "failed",
            ),
        ]
        for label, cid, first_dispatch_payload, exp_outcome in cases:
            with self.subTest(case=label):
                case_dir = self.tmp / f"y_{label}"
                st_dir = case_dir / "state"
                pr_dir = case_dir / "proj"
                st_dir.mkdir(parents=True, exist_ok=True)
                pr_dir.mkdir(parents=True, exist_ok=True)
                brief = case_dir / "brief.md"
                brief.write_text("p2-1 test", encoding="utf-8")
                mod = _load_gar(f"gar_test_y_{label}", st_dir)
                mod.save_pool({
                    "conversations": {
                        cid: {
                            "conv_id": cid,
                            "mount_dir": str(pr_dir),
                            "status": "idle",
                            "turns": 1,
                            "last_used_ts": time.time(),
                            "last_done": True,
                            "last_outcome": "done",
                        }
                    }
                })
                dispatch_args_seen: list[list[str]] = []

                def fake_helper(args, timeout_sec=None, **_kw):
                    cmd = args[0] if args else ""
                    if cmd == "resolve-mount":
                        return 0, {"ok": True, "folder_mode": "exact", "mount_dir": str(pr_dir)}
                    if cmd == "conv-status":
                        return 0, {
                            "ok": True,
                            "conv_found": True,
                            "conv_scan_skipped": False,
                            "in_progress": False,
                            "needs_attention": False,
                        }
                    if cmd == "dispatch":
                        dispatch_args_seen.append(list(args))
                        if len(dispatch_args_seen) == 1:
                            return 14, dict(first_dispatch_payload)
                        return 13, {"ok": False, "code": 13, "error": "stop after second dispatch"}
                    return 0, {"ok": True}

                ns = mod.argparse.Namespace(
                    dir=str(pr_dir),
                    brief=str(brief),
                    timeout=5.0,
                    poll=0.2,
                    allow_folder_menu=False,
                    allow_open_panel=False,
                    conv_id=None,
                    model=None,
                    line=None,
                    app_tag=None,
                    conv_title=None,
                    steer_file=None,
                    quality_gate=False,
                )
                with mock.patch.object(mod, "run_helper_json", side_effect=fake_helper), \
                     mock.patch.object(mod, "try_dismiss_backup_prompt_nonblocking", return_value=(False, {})), \
                     mock.patch.object(mod, "is_auto_restart_enabled", return_value=False), \
                     mock.patch.object(mod.time, "sleep", return_value=None):
                    mod.cmd_run(ns)

                self.assertEqual(len(dispatch_args_seen), 2, dispatch_args_seen)
                second_args = dispatch_args_seen[1]
                self.assertIn("--exclude-conv", second_args, second_args)
                excluded_vals = [
                    second_args[i + 1]
                    for i, a in enumerate(second_args)
                    if a == "--exclude-conv" and i + 1 < len(second_args)
                ]
                self.assertIn(cid, excluded_vals, second_args)
                pool_after = mod.load_pool()
                self.assertEqual(pool_after["conversations"][cid].get("last_outcome"), exp_outcome, label)


if __name__ == "__main__":
    unittest.main()
