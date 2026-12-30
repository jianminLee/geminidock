#!/usr/bin/env python3
"""7-dim extreme tests for pool_refill: config clamp, admission, atomic 0o600 cooldown, flock, yield, hidden code=20, E2E."""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import mcp_server
import pool_refill
import pool_slots
import slot_naming

CLI_BIN = REPO_ROOT / "gemini-app-run"

FAKE_REFILL_HELPER = """#!__PY__
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
cmd = args[0] if args else ""
def val(flag, default=""):
    for i, a in enumerate(args):
        if a == flag and i + 1 < len(args): return args[i + 1]
        if a.startswith(flag + "="): return a.split("=", 1)[1]
    return default
def emit(obj, rc=0):
    print(json.dumps(obj, ensure_ascii=False)); sys.exit(rc)
log_p = os.environ.get("FAKE_LOG", "")
if log_p:
    with open(log_p, "a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": cmd, "conv_id": val("--conv-id"), "title": val("--title"), "dir": val("--dir")}, ensure_ascii=False) + "\\n")
if cmd == "resolve-mount":
    d = os.path.realpath(val("--dir"))
    for r in json.loads(os.environ.get("FAKE_CONNECTED", "[]")):
        rr = os.path.realpath(r)
        if d == rr or d.startswith(rr + os.sep):
            emit({"ok": True, "folder_mode": "exact" if d == rr else "parent", "mount_dir": rr, "connected_folders": [rr]})
    emit({"ok": True, "folder_mode": "unconnected", "mount_dir": "", "connected_folders": []})
if cmd == "prepare-pool-slot":
    mode = os.environ.get("FAKE_PREP_MODE", "ok")
    if mode == "code11": emit({"ok": False, "code": 11, "error": "locked"}, 11)
    if mode == "unconnected": emit({"ok": False, "code": 13, "folder_mode": "unconnected", "error": "unconnected"}, 13)
    if mode == "ax_degraded": emit({"ok": False, "code": 13, "ax_ipc_degraded": True, "error": "ax"}, 13)
    if mode == "fail13": emit({"ok": False, "code": 13, "error": "menu failed"}, 13)
    cnt_f = Path(os.environ["FAKE_STATE_DIR"]) / "refill_prep_cnt.txt"
    n = int(cnt_f.read_text()) + 1 if cnt_f.exists() else 1
    cnt_f.write_text(str(n))
    d_in = os.path.realpath(val("--dir"))
    m_out = d_in
    for r in json.loads(os.environ.get("FAKE_CONNECTED", "[]")):
        rr = os.path.realpath(r)
        if d_in == rr or d_in.startswith(rr + os.sep):
            m_out = rr; break
    emit({"ok": True, "conv_id": f"sidebar.conversation.c_rf_{n}", "mount_dir": m_out, "slot_idle_ready": True})
if cmd == "rename-conv":
    seq_raw = os.environ.get("FAKE_RENAME_SEQ", "").strip()
    if seq_raw:
        seq = [s.strip() for s in seq_raw.split(",") if s.strip()]
        rcnt_f = Path(os.environ["FAKE_STATE_DIR"]) / "rename_seq_cnt.txt"
        idx = int(rcnt_f.read_text()) if rcnt_f.exists() else 0
        rcnt_f.write_text(str(idx + 1))
        rmode = seq[min(idx, len(seq) - 1)]
    else:
        rmode = os.environ.get("FAKE_RENAME_MODE", "ok")
    if rmode == "hidden":
        emit({"ok": False, "code": 20, "skipped_reason": "window_hidden", "renamed": False}, 20)
    if rmode == "fail":
        emit({"ok": False, "code": 14, "error": "rename failed", "renamed": False}, 14)
    emit({"ok": True, "code": 0, "renamed": True, "conv_id": val("--conv-id"), "conv_title": val("--title")})
if cmd == "conv-status":
    emit({"ok": True, "gemini_running": True, "conv_found": True, "in_progress": False, "needs_attention": False})
if cmd == "dispatch":
    cnt_f = Path(os.environ["FAKE_STATE_DIR"]) / "disp_cnt.txt"
    n = int(cnt_f.read_text()) + 1 if cnt_f.exists() else 1
    cnt_f.write_text(str(n))
    pref = []
    for i, a in enumerate(args):
        if a == "--preferred-conv" and i + 1 < len(args): pref.append(args[i + 1])
    cid = pref[0] if pref else f"sidebar.conversation.c_disp_{n}"
    mode = "reuse" if pref else "new_menu"
    td_root = Path(val("--dir")) / ".gemini-task"
    if td_root.is_dir():
        for td in sorted(td_root.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
            rp = td / "result.md"
            if os.environ.get("FAKE_REDISPATCH_MODE") == "1" and n == 1:
                if not rp.exists():
                    rp.write_text("状态: working\\n\\n## 阶段\\npartial\\n", encoding="utf-8"); break
            elif not rp.exists() or os.environ.get("FAKE_REDISPATCH_MODE") == "1":
                rp.write_text("状态: ok\\n\\n## 结果\\nOK\\n\\nDONE\\n", encoding="utf-8"); break
    out = {"ok": True, "conv_id": cid, "mount_dir": val("--mount-dir") or val("--dir"), "dispatch_mode": mode, "foreground_sec": 0.0}
    mseq_raw = os.environ.get("FAKE_DISPATCH_MODELS", "").strip()
    if mseq_raw:
        mseq = [m.strip() for m in mseq_raw.split(",")]
        mval = mseq[min(n - 1, len(mseq) - 1)]
        if mval == "UNREADABLE":
            out.update(model_tier="", model_readable=False)
        elif mval:
            out.update(model_tier=mval, model_readable=True, model_changed=(n > 1))
    emit(out)
if cmd == "continue-conv":
    if os.environ.get("FAKE_REDISPATCH_MODE") == "1":
        emit({"ok": False, "code": 0, "continued": False, "error": "simulated continue send fail"}, 0)
    td_root = Path(val("--mount-dir")) / ".gemini-task"
    if td_root.is_dir():
        for td in sorted(td_root.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
            rp = td / "result.md"
            if not rp.exists():
                rp.write_text("状态: ok\\n\\n## 结果\\nOK\\n\\nDONE\\n", encoding="utf-8"); break
    emit({"ok": True, "continued": True, "conv_id": val("--conv-id"), "mount_dir": val("--mount-dir")})
emit({"ok": True})
"""


def _mk_slot(mount: str, *, turns: int = 0, **kw: Any) -> Dict[str, Any]:
    return {
        "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "", "turns": turns,
        "last_used_ts": 100.0, "last_done": True, "last_outcome": "done", "conv_title": "",
        "slot_key": "", "slot_expires_at": 0.0, "reserved_until": 0.0, **kw,
    }


class PoolRefillTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-pool-refill-"))
        self.state_dir = self.tmp / "state"
        self.mount_a = self.tmp / "proj_a"
        self.mount_b = self.tmp / "proj_b"
        for d in (self.state_dir, self.mount_a, self.mount_b):
            d.mkdir()
        self.brief = self.tmp / "brief.md"
        self.brief.write_text("# Brief\nTest.\n", encoding="utf-8")
        self.log_file = self.tmp / "helper.jsonl"
        self.helper = self.tmp / "fake-helper"
        self.helper.write_text(FAKE_REFILL_HELPER.replace("__PY__", sys.executable), encoding="utf-8")
        self.helper.chmod(0o755)
        self.pids_file = self.tmp / "fake_pids.txt"
        self.pids_file.write_text(f"{os.getpid()}\n", encoding="utf-8")

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    # --- Dim 1: Config double-clamping & disable switches ---
    def test_resolve_refill_config_double_clamp_and_switches(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = pool_refill.resolve_refill_config(12)
            self.assertEqual((cfg.enabled, cfg.low_watermark, cfg.target_idle, cfg.cooldown_sec, cfg.max_consec_fails), (True, 3, 10, 300.0, 2))
            cfg_small = pool_refill.resolve_refill_config(2)
            self.assertEqual((cfg_small.enabled, cfg_small.low_watermark, cfg_small.target_idle), (True, 2, 2))
        with mock.patch.dict(os.environ, {"GEMINI_APP_RUN_REFILL_LOW_WATERMARK": "0"}, clear=True):
            self.assertFalse(pool_refill.resolve_refill_config(12).enabled)
        for off in ("0", "false", "off", "NO"):
            with mock.patch.dict(os.environ, {"GEMINI_APP_RUN_AUTO_REFILL": off}, clear=True):
                self.assertFalse(pool_refill.resolve_refill_config(12).enabled)
        with mock.patch.dict(os.environ, {"GEMINI_APP_RUN_REFILL_LOW_WATERMARK": "8", "GEMINI_APP_RUN_REFILL_TARGET_IDLE": "4"}, clear=True):
            c_up = pool_refill.resolve_refill_config(12)
            self.assertEqual((c_up.low_watermark, c_up.target_idle), (8, 8))

    # --- Dim 2: can_refill_clean_slot boundary (low vs target, Bucket C does not block, non-Bucket-C blocks) ---
    def test_can_refill_clean_slot_boundaries(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        cfg = pool_refill.RefillConfig(enabled=True, low_watermark=3, target_idle=5, cooldown_sec=300.0, max_consec_fails=2)
        t0 = 1000.0
        pool: Dict[str, Any] = {"conversations": {f"c_{i}": _mk_slot(m_a, turns=0) for i in range(2)}, "retired": {}}
        # 45 Bucket C slots (mix of reserved & expired reserved_until=0.0) MUST NOT count as clean_shared_idle or block refilling
        for i in range(45):
            pool["conversations"][f"u_{i}"] = _mk_slot(m_a, turns=2, reserved_until=(t0 + 3600 if i < 20 else 0.0))
        count_fn = lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now, pid_alive_fn=lambda _: True)
        cnts = count_fn(pool, m_a, now=t0)
        self.assertEqual((cnts["shared_idle"], cnts["used_idle"]), (2, 45))
        self.assertTrue(pool_refill.can_refill_clean_slot(pool, m_a, cfg, 12, 50, check_low_watermark=True, count_fn=count_fn, now=t0))

        # Reaching low_watermark=3 stops spawn check, still allows loop check until target=5
        pool["conversations"]["c_2"] = _mk_slot(m_a, turns=0)
        self.assertFalse(pool_refill.can_refill_clean_slot(pool, m_a, cfg, 12, 50, check_low_watermark=True, count_fn=count_fn, now=t0))
        self.assertTrue(pool_refill.can_refill_clean_slot(pool, m_a, cfg, 12, 50, check_low_watermark=False, count_fn=count_fn, now=t0))

        # Global non-Bucket-C full (e.g. 47 dedicated + 3 clean = 50) blocks refill
        pool_full: Dict[str, Any] = {"conversations": {f"c_{i}": _mk_slot(m_a, turns=0) for i in range(2)}, "retired": {}}
        for i in range(48):
            pool_full["conversations"][f"d_{i}"] = _mk_slot(m_a, turns=1, slot_key=f"s:{i}", slot_expires_at=t0 + 3600)
        self.assertFalse(pool_refill.can_refill_clean_slot(pool_full, m_a, cfg, 12, 50, check_low_watermark=False, count_fn=count_fn, now=t0))

    # --- Dim 3: Per-mount 0o600 atomic cooldown state & BaseException tmp cleanup ---
    def test_atomic_0600_cooldown_per_mount_isolation_and_tmp_cleanup(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        m_b = pool_slots.canonical_mount_dir(self.mount_b)
        st_a = pool_refill.refill_state_path(self.state_dir, m_a)
        st_b = pool_refill.refill_state_path(self.state_dir, m_b)
        self.assertNotEqual(st_a, st_b)

        pool_refill.record_refill_cooldown(st_a, 300.0, "fatal_code_11", 1, now=5000.0)
        self.assertEqual(stat.S_IMODE(os.stat(st_a).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(st_a.parent).st_mode), 0o700)
        self.assertTrue(pool_refill.is_in_cooldown(st_a, now=5100.0))
        self.assertFalse(pool_refill.is_in_cooldown(st_a, now=5301.0))
        self.assertFalse(pool_refill.is_in_cooldown(st_b, now=5100.0))

        with self.assertRaises(KeyboardInterrupt):
            pool_refill.save_refill_state(st_b, {"cooldown_until": 9999.0}, replace_fn=lambda _s, _d: (_ for _ in ()).throw(KeyboardInterrupt("inj")))
        self.assertEqual(list(st_b.parent.glob(".*.tmp")), [])

    # --- Dim 4: Closed-FD flock single-instance & no pipe hang ---
    def test_flock_single_instance_closed_fd_and_no_pipe_hang(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        lk = pool_refill.refill_lock_path(self.state_dir, m_a)
        self.assertFalse(pool_refill.is_refill_lock_busy(lk))

        # Hold lock externally -> is_refill_lock_busy is True & maybe_spawn returns False
        with open(lk, "a+", encoding="utf-8") as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                self.assertTrue(pool_refill.is_refill_lock_busy(lk))
                spawned = pool_refill.maybe_spawn_background_refill(
                    self.state_dir, CLI_BIN, m_a, {"conversations": {}, "retired": {}},
                    allow_folder_menu=True, max_idle_per_mount=12, max_total_active=50,
                    count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
                )
                self.assertFalse(spawned)
            finally:
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
        self.assertFalse(pool_refill.is_refill_lock_busy(lk))

        # Verify Popen receives close_fds=True, start_new_session=True, stdin=DEVNULL, and parent closes log_fh
        captured: Dict[str, Any] = {}
        class _DummyProc:
            def wait(self) -> int:
                return 0
        def _fake_popen(cmd, **kw):
            captured["cmd"] = cmd
            captured["kw"] = kw
            return _DummyProc()
        ok = pool_refill.maybe_spawn_background_refill(
            self.state_dir, CLI_BIN, m_a, {"conversations": {}, "retired": {}},
            allow_folder_menu=True, max_idle_per_mount=12, max_total_active=50,
            count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
            popen_fn=_fake_popen,
        )
        self.assertTrue(ok)
        self.assertTrue(captured["kw"]["close_fds"] and captured["kw"]["start_new_session"])
        self.assertEqual(captured["kw"]["stdin"], subprocess.DEVNULL)
        self.assertTrue(captured["kw"]["stdout"].closed, "父进程必须在 Popen 后立即关闭日志文件句柄")

    # --- Dim 5: run_refill_loop: Gemini not running, high-priority yield, fatal abort, consec fails, hidden code=20 ---
    def test_refill_loop_stop_conditions_yield_and_hidden_code20(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        pool: Dict[str, Any] = {"conversations": {}, "retired": {}}
        logs: List[str] = []

        @contextlib.contextmanager
        def _dummy_lock(_action: str, _prio: int):
            yield True

        def _mutate(fn, **_kw):
            return fn(pool)

        # 1) Gemini not running -> writes cooldown, 0 prepare calls
        prep_calls: List[str] = []
        rc_nr = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=3, force=True,
            max_idle_per_mount=12, max_total_active=50, mutate_pool_fn=_mutate,
            reap_fn=lambda p: False, count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
            is_gemini_running_fn=lambda: False, has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_dummy_lock, bg_priority=2,
            prepare_slot_fn=lambda d: (prep_calls.append(d) or (0, {})),
            wait_idle_fn=lambda _c: True, rename_fn=lambda _c, _t: (True, "", ""), log_fn=logs.append,
        )
        self.assertEqual((rc_nr, len(prep_calls)), (0, 0))
        self.assertTrue(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, m_a)))

        # 2) High-priority yield: waits until clear, then builds slots with code=20 hidden (not counted as consec fail, no unconfirmed title)
        yield_checks = [True, True, False]
        sleeps: List[float] = []
        seq = [0]
        def _prep_ok(_d: str) -> Tuple[int, Dict[str, Any]]:
            seq[0] += 1
            return 0, {"ok": True, "conv_id": f"c_h_{seq[0]}", "mount_dir": m_a, "slot_idle_ready": True}
        rc_ok = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=50, mutate_pool_fn=_mutate,
            reap_fn=lambda p: False, count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
            is_gemini_running_fn=lambda: True,
            has_higher_priority_waiting_fn=lambda: yield_checks.pop(0) if yield_checks else False,
            fair_lock_fn=_dummy_lock, bg_priority=2,
            prepare_slot_fn=_prep_ok, wait_idle_fn=lambda _c: True,
            rename_fn=lambda _c, _t: (False, "", "window_hidden"), log_fn=logs.append,
            yield_poll_sec=0.05, yield_max_wait_sec=2.0, sleep_fn=sleeps.append,
        )
        self.assertEqual((rc_ok, len(sleeps), len(pool["conversations"])), (0, 2, 2))
        self.assertTrue(all(e["conv_title"] == "" for e in pool["conversations"].values()))
        self.assertFalse(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, m_a)))

        # 3) Fatal code=11 immediately aborts on first failure and records cooldown
        pool["conversations"].clear()
        rc_11 = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=50, mutate_pool_fn=_mutate,
            reap_fn=lambda p: False, count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
            is_gemini_running_fn=lambda: True, has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_dummy_lock, bg_priority=2,
            prepare_slot_fn=lambda _d: (11, {"ok": False, "code": 11}),
            wait_idle_fn=lambda _c: True, rename_fn=lambda _c, _t: (True, "", ""), log_fn=logs.append,
        )
        self.assertEqual(rc_11, 11)
        self.assertTrue(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, m_a)))

        # 4) 2 consecutive non-fatal failures abort and record cooldown
        fail_cnt = [0]
        def _prep_fail(_d: str) -> Tuple[int, Dict[str, Any]]:
            fail_cnt[0] += 1
            return 13, {"ok": False, "code": 13, "error": "transient"}
        rc_f = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=50, mutate_pool_fn=_mutate,
            reap_fn=lambda p: False, count_fn=lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now),
            is_gemini_running_fn=lambda: True, has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_dummy_lock, bg_priority=2,
            prepare_slot_fn=_prep_fail, wait_idle_fn=lambda _c: True,
            rename_fn=lambda _c, _t: (True, "", ""), log_fn=logs.append,
        )
        self.assertEqual((rc_f, fail_cnt[0]), (13, 2))
        self.assertTrue(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, m_a)))

    # --- Dim 6 & 7: CLI E2E (refill-pool with FAKE_PIDS_FILE, hidden code=20 + visible lazy backfill, invalid title exit 2) ---
    def _cli_env(self, extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
        env = os.environ.copy()
        env.update({
            "GEMINI_APP_RUN_STATE_DIR": str(self.state_dir),
            "GEMINI_APP_RUN_HELPER_BIN": str(self.helper),
            "FAKE_LOG": str(self.log_file),
            "FAKE_STATE_DIR": str(self.state_dir),
            "FAKE_CONNECTED": json.dumps([str(self.mount_a), str(self.mount_b)]),
            "GEMINI_APP_RUN_FAKE_PIDS_FILE": str(self.pids_file),
            "GEMINI_APP_RUN_REFILL_LOW_WATERMARK": "0",
            "GEMINI_APP_RUN_RESERVE_SEC": "0",
        })
        if extra:
            env.update(extra)
        return env

    def test_cli_refill_pool_fake_pids_and_hidden_to_visible_lazy_naming(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        # 1) CLI refill-pool with alive FAKE_PIDS_FILE builds 2 clean named slots
        p1 = subprocess.run(
            [str(CLI_BIN), "refill-pool", "--dir", str(self.mount_a), "--target", "2", "--force"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        pool1 = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertEqual(len(pool1["conversations"]), 2)
        titles = sorted(e["conv_title"] for e in pool1["conversations"].values())
        self.assertEqual(titles, ["proj_a-#01", "proj_a-#02"])

        # 2) Empty FAKE_PIDS_FILE -> stops immediately without building a 3rd slot & writes cooldown
        self.pids_file.write_text("", encoding="utf-8")
        p2 = subprocess.run(
            [str(CLI_BIN), "refill-pool", "--dir", str(self.mount_a), "--target", "4", "--force"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        pool2 = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertEqual(len(pool2["conversations"]), 2)
        self.assertTrue(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, m_a)))

        # 3) Hidden code=20 on new_menu -> leaves conv_title="" & sets rename_skipped_reason; visible followup lazy-names ONCE
        self.pids_file.write_text(f"{os.getpid()}\n", encoding="utf-8")
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {}, "retired": {}}), encoding="utf-8")
        p_hid = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--allow-folder-menu", "--timeout", "1", "--poll", "0.2"],
            env=self._cli_env({"FAKE_RENAME_MODE": "hidden"}), capture_output=True, text=True,
        )
        self.assertEqual(p_hid.returncode, 0, (p_hid.stdout, p_hid.stderr))
        pool_h = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        cid_h = next(iter(pool_h["conversations"]))
        self.assertEqual(pool_h["conversations"][cid_h].get("conv_title", ""), "")
        st_h = json.loads(sorted((self.state_dir / "tasks").glob("*.json"), key=lambda x: x.stat().st_mtime)[-1].read_text(encoding="utf-8"))
        self.assertEqual(st_h.get("conv_title"), "")
        self.assertEqual(st_h.get("rename_skipped_reason"), "window_hidden")

        # Now visible -> followup lazy-names to s1:plan ONCE; 2nd followup skips rename (0 rename calls)
        self.log_file.unlink(missing_ok=True)
        p_vis1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), f"--conv-id={cid_h}", "--timeout", "1", "--poll", "0.2"],
            env=self._cli_env({"FAKE_RENAME_MODE": "ok"}), capture_output=True, text=True,
        )
        self.assertEqual(p_vis1.returncode, 0, (p_vis1.stdout, p_vis1.stderr))
        ren1 = [json.loads(l) for l in self.log_file.read_text(encoding="utf-8").splitlines() if json.loads(l)["cmd"] == "rename-conv"]
        self.assertEqual(len(ren1), 1)
        self.assertEqual(ren1[0]["title"], "s1:plan")
        self.assertEqual(json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))["conversations"][cid_h]["conv_title"], "s1:plan")

        self.log_file.unlink(missing_ok=True)
        p_vis2 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), f"--conv-id={cid_h}", "--timeout", "1", "--poll", "0.2"],
            env=self._cli_env({"FAKE_RENAME_MODE": "ok"}), capture_output=True, text=True,
        )
        self.assertEqual(p_vis2.returncode, 0, (p_vis2.stdout, p_vis2.stderr))
        ren2 = [json.loads(l) for l in self.log_file.read_text(encoding="utf-8").splitlines() if json.loads(l)["cmd"] == "rename-conv"]
        self.assertEqual(ren2, [], "已有标题的 followup 未显式改名时必须 0 次调用 rename-conv")

        # 4) Illegal control char in --conv-title & standalone rename-conv -> exit 2
        p_bad1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), "--conv-title", "bad\ntitle"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p_bad1.returncode, 2)
        p_bad2 = subprocess.run(
            [str(CLI_BIN), "rename-conv", "--conv-id", cid_h, "--title", "bad\x07title"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p_bad2.returncode, 2)

    # --- P1-2: refill-pool --dir <subdir> normalizes via resolve-mount to parent root; unconnected exits 13 + cooldown ---
    def test_cli_refill_pool_subdir_resolves_to_parent_and_unconnected_exits_13(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        child_pkg = self.mount_a / "child_pkg"
        child_pkg.mkdir()
        child_canon = pool_slots.canonical_mount_dir(child_pkg)

        p_sub = subprocess.run(
            [str(CLI_BIN), "refill-pool", "--dir", str(child_pkg), "--target", "2", "--force"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p_sub.returncode, 0, (p_sub.stdout, p_sub.stderr))
        pool_sub = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertEqual(len(pool_sub["conversations"]), 2)
        self.assertEqual(int((self.state_dir / "refill_prep_cnt.txt").read_text(encoding="utf-8")), 2)
        self.assertTrue(all(e["mount_dir"] == m_a for e in pool_sub["conversations"].values()))
        self.assertTrue(pool_refill.refill_lock_path(self.state_dir, m_a).exists())
        self.assertTrue(pool_refill.refill_state_path(self.state_dir, m_a).exists())
        self.assertFalse(pool_refill.refill_lock_path(self.state_dir, child_canon).exists())
        self.assertFalse(pool_refill.refill_state_path(self.state_dir, child_canon).exists())

        unconn = self.tmp / "unconnected_dir"
        unconn.mkdir()
        unconn_canon = pool_slots.canonical_mount_dir(unconn)
        p_unc = subprocess.run(
            [str(CLI_BIN), "refill-pool", "--dir", str(unconn), "--target", "2", "--force"],
            env=self._cli_env(), capture_output=True, text=True,
        )
        self.assertEqual(p_unc.returncode, 13, (p_unc.stdout, p_unc.stderr))
        self.assertTrue(pool_refill.is_in_cooldown(pool_refill.refill_state_path(self.state_dir, unconn_canon)))
        self.assertEqual(int((self.state_dir / "refill_prep_cnt.txt").read_text(encoding="utf-8")), 2)

    # --- P1-1: continue redispatch updates state["conv_title"] & rename_* for both ok and code=20 hidden ---
    def test_cli_continue_redispatch_refreshes_state_conv_title_and_mcp_lookup(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        orig_mcp_state = mcp_server.STATE_DIR
        try:
            mcp_server.STATE_DIR = self.state_dir
            for rename_mode, expect_title, expect_ok, expect_skip in (
                ("ok", "proj_a-#02", True, None),
                ("hidden", "", False, "window_hidden"),
            ):
                with self.subTest(rename_mode=rename_mode):
                    for p in (self.state_dir / "disp_cnt.txt", self.log_file):
                        p.unlink(missing_ok=True)
                    if (self.state_dir / "tasks").is_dir():
                        shutil.rmtree(self.state_dir / "tasks")
                    if (self.mount_a / ".gemini-task").is_dir():
                        shutil.rmtree(self.mount_a / ".gemini-task")
                    old_cid = "sidebar.conversation.c_old_named"
                    (self.state_dir / "conv_pool.json").write_text(
                        json.dumps({"conversations": {old_cid: _mk_slot(m_a, turns=0, conv_title="proj_a-#01")}, "retired": {}}),
                        encoding="utf-8",
                    )
                    p_run = subprocess.run(
                        [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
                        env=self._cli_env({
                            "FAKE_REDISPATCH_MODE": "1",
                            "FAKE_RENAME_MODE": rename_mode,
                            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
                        }),
                        capture_output=True, text=True,
                    )
                    self.assertEqual(p_run.returncode, 0, (p_run.stdout, p_run.stderr))
                    st_files = sorted((self.state_dir / "tasks").glob("*.json"), key=lambda x: x.stat().st_mtime)
                    st = json.loads(st_files[-1].read_text(encoding="utf-8"))
                    new_cid = st.get("conv_id", "")
                    self.assertEqual(st.get("redispatch_count"), 1)
                    self.assertTrue(new_cid and new_cid != old_cid)
                    self.assertEqual(st.get("conv_title"), expect_title)
                    self.assertNotEqual(st.get("conv_title"), "proj_a-#01")
                    self.assertEqual(st.get("rename_ok"), expect_ok)
                    self.assertEqual(st.get("rename_skipped_reason"), expect_skip)
                    self.assertEqual(mcp_server._lookup_confirmed_conv_title(st, new_cid), expect_title)
        finally:
            mcp_server.STATE_DIR = orig_mcp_state

    # --- P1-3: TOCTOU double-check inside fair_lock_fn.__enter__ ---
    def test_refill_loop_toctou_double_check_under_fair_lock(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        m_b = pool_slots.canonical_mount_dir(self.mount_b)
        st_path = pool_refill.refill_state_path(self.state_dir, m_a)
        count_fn = lambda p, m, now=None: pool_slots.pool_summary_counts(p, m, now=now)

        # Case 1: Gemini exits right before/at fair_lock enter -> 0 prepare calls + gemini_not_running cooldown
        pool1: Dict[str, Any] = {"conversations": {}, "retired": {}}
        running_flag = [True]
        prep_calls1: List[str] = []

        @contextlib.contextmanager
        def _lock_flip_exit(_action: str, _prio: int):
            running_flag[0] = False
            yield True

        rc1 = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=50,
            mutate_pool_fn=lambda fn, **_kw: fn(pool1), reap_fn=lambda _p: False, count_fn=count_fn,
            is_gemini_running_fn=lambda: running_flag[0], has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_lock_flip_exit, bg_priority=2,
            prepare_slot_fn=lambda d: (prep_calls1.append(d) or (0, {})),
            wait_idle_fn=lambda _c: True, rename_fn=lambda _c, _t: (True, "", ""), log_fn=lambda _m: None,
        )
        st1 = pool_refill.load_refill_state(st_path)
        self.assertEqual((rc1, len(prep_calls1), st1.get("last_reason")), (0, 0, "gemini_not_running"))
        self.assertTrue(pool_refill.is_in_cooldown(st_path))

        # Case 2: Another process fills target clean slots at fair_lock enter -> 0 prepare calls + clears failures
        pool_refill.record_refill_cooldown(st_path, 0.0, "prev_err", 1, now=time.time() - 10.0)
        pool2: Dict[str, Any] = {"conversations": {}, "retired": {}}
        prep_calls2: List[str] = []

        @contextlib.contextmanager
        def _lock_fill_target(_action: str, _prio: int):
            pool2["conversations"]["ext_1"] = _mk_slot(m_a, turns=0)
            pool2["conversations"]["ext_2"] = _mk_slot(m_a, turns=0)
            yield True

        rc2 = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=50,
            mutate_pool_fn=lambda fn, **_kw: fn(pool2), reap_fn=lambda _p: False, count_fn=count_fn,
            is_gemini_running_fn=lambda: True, has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_lock_fill_target, bg_priority=2,
            prepare_slot_fn=lambda d: (prep_calls2.append(d) or (0, {})),
            wait_idle_fn=lambda _c: True, rename_fn=lambda _c, _t: (True, "", ""), log_fn=lambda _m: None,
        )
        st2 = pool_refill.load_refill_state(st_path)
        self.assertEqual((rc2, len(prep_calls2), st2.get("consec_fails"), st2.get("last_reason")), (0, 0, 0, "ok"))
        self.assertFalse(pool_refill.is_in_cooldown(st_path))

        # Case 3: Global active slots hit max_total_active at fair_lock enter -> 0 prepare calls + global_active_full cooldown
        pool3: Dict[str, Any] = {"conversations": {}, "retired": {}}
        prep_calls3: List[str] = []

        @contextlib.contextmanager
        def _lock_fill_global(_action: str, _prio: int):
            for i in range(4):
                pool3["conversations"][f"ded_{i}"] = _mk_slot(m_b, turns=1, slot_key=f"s:{i}", slot_expires_at=time.time() + 3600)
            yield True

        rc3 = pool_refill.run_refill_loop(
            state_dir=self.state_dir, mount_canon=m_a, target_idle=2, force=True,
            max_idle_per_mount=12, max_total_active=4,
            mutate_pool_fn=lambda fn, **_kw: fn(pool3), reap_fn=lambda _p: False, count_fn=count_fn,
            is_gemini_running_fn=lambda: True, has_higher_priority_waiting_fn=lambda: False,
            fair_lock_fn=_lock_fill_global, bg_priority=2,
            prepare_slot_fn=lambda d: (prep_calls3.append(d) or (0, {})),
            wait_idle_fn=lambda _c: True, rename_fn=lambda _c, _t: (True, "", ""), log_fn=lambda _m: None,
        )
        st3 = pool_refill.load_refill_state(st_path)
        self.assertEqual((rc3, len(prep_calls3), st3.get("last_reason")), (0, 0, "global_active_full"))
        self.assertTrue(pool_refill.is_in_cooldown(st_path))

    # --- P2-2: refill-pool --target <= 0 exits 2 & help lists refill-pool ---
    def test_cli_refill_pool_invalid_target_exits_2_and_help_lists_subcommand(self) -> None:
        for bad_target in ("0", "-3"):
            p = subprocess.run(
                [str(CLI_BIN), "refill-pool", "--dir", str(self.mount_a), "--target", bad_target],
                env=self._cli_env(), capture_output=True, text=True,
            )
            self.assertEqual(p.returncode, 2, (bad_target, p.stdout, p.stderr))
            self.assertIn("--target", p.stderr)
        self.assertFalse((self.state_dir / "refill_prep_cnt.txt").exists())

        p_help = subprocess.run([str(CLI_BIN), "--help"], env=self._cli_env(), capture_output=True, text=True)
        self.assertEqual(p_help.returncode, 0, p_help.stderr)
        self.assertIn("prepare-pool / refill-pool / pool-status", " ".join(p_help.stdout.split()))

    # --- P1-2 & P2-3: E2E rename transition matrix (fail->ok, fail->hidden, hidden->ok, ok->fail) + model sync on redispatch ---
    def test_cli_continue_redispatch_rename_seq_transitions_and_model_sync(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        orig_mcp_state = mcp_server.STATE_DIR
        try:
            mcp_server.STATE_DIR = self.state_dir
            cases = [
                ("fail,ok", "proj_a-#01", True, None, None, "Hydrogen,Neon", "Neon", True),
                ("fail,hidden", "", False, None, "window_hidden", "Hydrogen,UNREADABLE", "", False),
                ("hidden,ok", "proj_a-#01", True, None, None, "", "", None),
                ("ok,fail", "", False, "rename failed", None, "", "", None),
            ]
            for seq, exp_title, exp_ok, exp_err, exp_skip, mseq, exp_tier, exp_readable in cases:
                with self.subTest(seq=seq, mseq=mseq):
                    for p in (self.state_dir / "disp_cnt.txt", self.state_dir / "rename_seq_cnt.txt", self.log_file):
                        p.unlink(missing_ok=True)
                    for d in (self.state_dir / "tasks", self.mount_a / ".gemini-task"):
                        if d.is_dir():
                            shutil.rmtree(d)
                    old_cid = "sidebar.conversation.c_old_unnamed"
                    (self.state_dir / "conv_pool.json").write_text(
                        json.dumps({"conversations": {old_cid: _mk_slot(m_a, turns=0, conv_title="")}, "retired": {}}),
                        encoding="utf-8",
                    )
                    extra = {
                        "FAKE_REDISPATCH_MODE": "1",
                        "FAKE_RENAME_SEQ": seq,
                        "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
                    }
                    if mseq:
                        extra["FAKE_DISPATCH_MODELS"] = mseq
                    p_run = subprocess.run(
                        [str(CLI_BIN), "--dir", str(self.mount_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
                        env=self._cli_env(extra), capture_output=True, text=True,
                    )
                    self.assertEqual(p_run.returncode, 0, (seq, p_run.stdout, p_run.stderr))
                    st_files = sorted((self.state_dir / "tasks").glob("*.json"), key=lambda x: x.stat().st_mtime)
                    st = json.loads(st_files[-1].read_text(encoding="utf-8"))
                    new_cid = st.get("conv_id", "")
                    self.assertEqual(st.get("redispatch_count"), 1)
                    self.assertTrue(new_cid and new_cid != old_cid)
                    self.assertEqual(st.get("conv_title"), exp_title)
                    self.assertEqual(st.get("rename_ok"), exp_ok)
                    if exp_err is None:
                        self.assertNotIn("rename_error", st)
                    else:
                        self.assertEqual(st.get("rename_error"), exp_err)
                    if exp_skip is None:
                        self.assertNotIn("rename_skipped_reason", st)
                    else:
                        self.assertEqual(st.get("rename_skipped_reason"), exp_skip)
                    self.assertEqual(mcp_server._lookup_confirmed_conv_title(st, new_cid), exp_title)
                    if exp_readable is not None:
                        self.assertEqual(st.get("model_tier"), exp_tier)
                        self.assertEqual(st.get("model_readable"), exp_readable)
        finally:
            mcp_server.STATE_DIR = orig_mcp_state


if __name__ == "__main__":
    unittest.main()
