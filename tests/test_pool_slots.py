#!/usr/bin/env python3
"""7-dim extreme tests, property state machine, concurrency, and E2E smoke for pool_slots (8/8 Mutation Checks)."""

from __future__ import annotations

import ast, fcntl, importlib.machinery, importlib.util, json, multiprocessing, os, random
import shutil, signal, stat, subprocess, sys, tempfile, time, unicodedata, unittest
from pathlib import Path
from typing import Optional, Union
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import pool_slots

CLI_BIN = REPO_ROOT / "gemini-app-run"
MCP_BIN = REPO_ROOT / "mcp_server.py"

# 严格遵守真实 ax_helper.swift JSON 契约：绝不伪造 preferredBusyCount
FAKE_HELPER_PY = """#!__PY__
import json, os, sys, time
from pathlib import Path
args, log_file = sys.argv[1:], os.environ.get("FAKE_LOG", "")
cmd = args[0] if args else ""
def vals(flag): return [args[i + 1] if a == flag else a.split("=", 1)[1] for i, a in enumerate(args) if (a == flag and i + 1 < len(args)) or a.startswith(flag + "=")]
def val(flag, default=""): vs = vals(flag); return vs[-1] if vs else default
def emit(obj, rc=0): print(json.dumps(obj, ensure_ascii=False)); sys.exit(rc)
if log_file:
    with open(log_file, "a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": cmd, "conv_id": val("--conv-id"), "preferred": vals("--preferred-conv"), "excluded": vals("--exclude-conv"), "allow_folder_menu": "--allow-folder-menu" in args, "mount_dir": val("--mount-dir")}, ensure_ascii=False) + "\\n")
if cmd == "resolve-mount":
    d = os.path.realpath(val("--dir"))
    for r in json.loads(os.environ.get("FAKE_CONNECTED", "[]")):
        rr = os.path.realpath(r)
        if d == rr or d.startswith(rr + os.sep): emit({"ok": True, "folder_mode": "exact" if d == rr else "parent", "mount_dir": rr, "connected_folders": [rr]})
    emit({"ok": True, "folder_mode": "unconnected", "mount_dir": "", "connected_folders": []})
if cmd == "conv-status":
    cid = val("--conv-id")
    mode = json.loads(os.environ.get("FAKE_STATUS_MAP", "{}")).get(cid, "idle")
    if mode == "timeout": time.sleep(2.0); sys.exit(1)
    if mode == "err10": emit({"ok": False, "code": 10, "error": "no accessibility"}, 10)
    if mode == "retire_in_gap":
        pf = Path(os.environ["FAKE_STATE_DIR"]) / "conv_pool.json"
        p = json.loads(pf.read_text(encoding="utf-8"))
        ent = p.get("conversations", {}).pop(cid, {})
        p.setdefault("retired", {})[cid] = {"mount_dir": ent.get("mount_dir", ""), "turns": ent.get("turns", 1), "retired_ts": time.time(), "reason": "gap_retire", "slot_key": ent.get("slot_key", "")}
        pf.write_text(json.dumps(p, ensure_ascii=False), encoding="utf-8")
    if mode == "not_found": emit({"ok": True, "gemini_running": True, "conv_found": False, "in_progress": False, "needs_attention": False, "message": "not in sidebar"})
    if mode == "unreadable": emit({"ok": True, "gemini_running": True, "conv_found": False, "in_progress": False, "needs_attention": False, "message": "主窗口暂不可读：未能读取侧边栏"})
    emit({"ok": True, "gemini_running": True, "conv_found": True, "in_progress": mode == "in_progress", "needs_attention": mode == "needs_attention"})
if cmd == "dispatch":
    mode, pref, excl, mount = os.environ.get("FAKE_DISPATCH_MODE", "ok"), vals("--preferred-conv"), set(vals("--exclude-conv")), val("--mount-dir") or val("--dir")
    if mode == "code14_no_cid": emit({"ok": False, "code": 14, "dispatch_mode": "reuse", "error": "send failed without cid"}, 14)
    if mode == "code14_maybe_sent": emit({"ok": False, "code": 14, "dispatch_mode": "reuse", "conv_id": pref[0] if pref else "", "error": "MAYBE_SENT"}, 14)
    if mode == "invalid_once":
        marker = Path(os.environ["FAKE_STATE_DIR"]) / "invalid_once.done"
        if not marker.exists() and pref: marker.write_text("1", encoding="utf-8"); emit({"ok": False, "code": 13, "invalid_convs": [pref[0]], "error": "mount mismatch"}, 13)
    if mode == "empty_pool": emit({"ok": False, "code": 13, "pool_all_busy": False, "error": "no reusable slot"}, 13)
    chosen = pref[0] if pref else os.environ.get("FAKE_FALLBACK_CID", "sidebar.conversation.c_fresh")
    if chosen in excl: emit({"ok": False, "code": 13, "pool_all_busy": False, "error": "all excluded"}, 13)
    task_root = Path(val("--dir")) / ".gemini-task"
    if task_root.is_dir():
        for td in sorted(task_root.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
            rp = td / "result.md"
            if not rp.exists(): rp.write_text("状态: ok\\n\\n## 结果\\nOK\\n\\nDONE\\n", encoding="utf-8"); break
    emit({"ok": True, "conv_id": chosen, "mount_dir": mount, "dispatch_mode": "reuse", "foreground_sec": 0.0})
if cmd == "prepare-pool-slot":
    cnt_f = Path(os.environ["FAKE_STATE_DIR"]) / "prep_cnt.txt"
    n = int(cnt_f.read_text()) + 1 if cnt_f.exists() else 1
    cnt_f.write_text(str(n))
    emit({"ok": True, "conv_id": f"sidebar.conversation.c_prep_{n}", "mount_dir": val("--dir"), "slot_idle_ready": True})
emit({"ok": True, "continued": True, "conv_id": val("--conv-id"), "mount_dir": val("--mount-dir")})
"""


def _mk_entry(mount: Union[str, Path], **kw) -> dict:
    return {"mount_dir": str(mount), "status": "idle", "busy_pid": 0, "task_id": "", "turns": 0, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done", "slot_key": "", "slot_expires_at": 0.0, **kw}


def _mp_claim_worker(pool_file_str: str, lock_file_str: str, barrier, idx: int, slot_key: str, conv_id: str, mount: str, out_q) -> None:
    barrier.wait()
    try:
        pool_slots.mutate_pool_locked(lambda p: pool_slots.apply_claim_to_pool(p, conv_id, mount_dir=mount, busy_pid=os.getpid(), task_id=f"t{idx}", slot_key=slot_key, pid_alive_fn=lambda pid: pid == os.getpid()), pool_file=Path(pool_file_str), pool_lock_file=Path(lock_file_str))
        out_q.put(("ok", idx, conv_id))
    except pool_slots.SlotBusyConflictError as exc:
        out_q.put(("conflict", idx, exc.conv_id))


def _load_cli_module(state_dir: Path):
    loader = importlib.machinery.SourceFileLoader("gemini_app_run_slot_test", str(CLI_BIN))
    spec = importlib.util.spec_from_loader("gemini_app_run_slot_test", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec); loader.exec_module(mod)
    mod.STATE_DIR, mod.TASKS_DIR, mod.LOCK_FILE, mod.LOCK_QUEUE_DIR = state_dir, state_dir / "tasks", state_dir / "dispatch.lock", state_dir / "lock_queue"
    mod.LOCK_HOLD_LOG_FILE, mod.POOL_FILE = state_dir / "lock_hold.jsonl", state_dir / "conv_pool.json"
    mod.ensure_state_dirs(); return mod


class PoolSlotsUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-pool-slots-"))
        self.mount_a, self.mount_b, self.state_dir = self.tmp / "mount_a", self.tmp / "mount_b", self.tmp / "state"
        for d in (self.mount_a, self.mount_b, self.state_dir): d.mkdir()
        self.pool_file, self.lock_file = self.state_dir / "conv_pool.json", self.state_dir / "pool.lock"

    def tearDown(self) -> None: shutil.rmtree(self.tmp, ignore_errors=True)

    # --- Dim 1: Boundary, Salvage (non-sliding), Dead PID, M+2 cap, M=0 ---
    def test_turn_limits_salvage_non_sliding_and_grace_cap(self) -> None:
        t0, pool = 10000.0, {"conversations": {}, "retired": {}}
        pool_slots.apply_claim_to_pool(pool, "c_m", mount_dir=str(self.mount_a), busy_pid=101, task_id="t1", now=t0, max_turns=3)
        pool["conversations"]["c_m"]["turns"] = 2
        pool_slots.apply_release_to_pool(pool, "c_m", 101, last_done=True, last_outcome="done", now=t0 + 1, max_turns=3)
        self.assertIn("c_m", pool["conversations"])
        pool_slots.apply_claim_to_pool(pool, "c_m", mount_dir=str(self.mount_a), busy_pid=102, task_id="t2", now=t0 + 2, max_turns=3)
        pool_slots.apply_release_to_pool(pool, "c_m", 102, last_done=True, last_outcome="done", now=t0 + 3, max_turns=3)
        self.assertNotIn("c_m", pool["conversations"])
        self.assertEqual(pool["retired"]["c_m"]["reason"], "max_turns")

        # SIGKILL at M turns -> reap marks last_done=False, preserves last_used_ts, builds non-sliding salvage_until
        pool["conversations"]["c_kill"] = _mk_entry(self.mount_a, status="busy", busy_pid=999999, task_id="tk", turns=3, last_used_ts=t0, last_done=True, last_outcome="running", slot_key="s:plan", slot_expires_at=t0 + 86400)
        self.assertTrue(pool_slots.reap_stale_slots(pool, now=t0 + 100.0, pid_alive_fn=lambda _: False, max_turns=3, salvage_window_sec=1800.0))
        ent = pool["conversations"]["c_kill"]
        self.assertFalse(ent["last_done"])
        self.assertEqual((ent["last_used_ts"], ent["salvage_until"]), (t0, t0 + 1800.0))
        pool["conversations"]["c_kill_old"] = _mk_entry(self.mount_a, status="busy", busy_pid=999998, turns=3, last_used_ts=t0 - 5000.0)
        pool_slots.reap_stale_slots(pool, now=t0 + 100.0, pid_alive_fn=lambda _: False, max_turns=3, salvage_window_sec=1800.0)
        self.assertEqual(pool["retired"]["c_kill_old"]["reason"], "salvage_expired")

        # M+1 preserves original salvage_until (non-sliding); M+2 immediately retires even if last_done=False
        self.assertTrue(pool_slots.check_pool_conv_followup_allowed(pool, "c_kill", now=t0 + 200.0, max_turns=3)[0])
        pool_slots.apply_claim_to_pool(pool, "c_kill", mount_dir=str(self.mount_a), busy_pid=201, task_id="tf1", preserve_slot_key=True, now=t0 + 200.0, max_turns=3)
        pool_slots.apply_release_to_pool(pool, "c_kill", 201, last_done=False, last_outcome="stopped", now=t0 + 500.0, max_turns=3, salvage_window_sec=1800.0)
        self.assertEqual(pool["conversations"]["c_kill"]["salvage_until"], t0 + 1800.0)
        pool_slots.apply_claim_to_pool(pool, "c_kill", mount_dir=str(self.mount_a), busy_pid=202, task_id="tf2", preserve_slot_key=True, now=t0 + 600.0, max_turns=3)
        pool_slots.apply_release_to_pool(pool, "c_kill", 202, last_done=False, last_outcome="stopped", now=t0 + 610.0, max_turns=3, salvage_window_sec=1800.0)
        self.assertNotIn("c_kill", pool["conversations"])
        self.assertEqual(pool["retired"]["c_kill"]["reason"], "max_turns_grace_exhausted")

        # [P2-1] 缺省 salvage_until(0.0) 但 last_used_ts 在 30min 内的达限未完槽仍属有效抢救窗；超窗拒绝
        pool["conversations"]["c_salv_v1"] = _mk_entry(self.mount_a, turns=3, last_used_ts=t0, last_done=False, last_outcome="stopped")
        self.assertTrue(pool_slots._is_active_salvage(pool["conversations"]["c_salv_v1"], t0 + 600.0, 3) and pool_slots.check_pool_conv_followup_allowed(pool, "c_salv_v1", now=t0 + 600.0, max_turns=3)[:2] == (True, 0))
        self.assertEqual(pool_slots.check_pool_conv_followup_allowed(pool, "c_salv_v1", now=t0 + 1900.0, max_turns=3)[:2], (False, 18))
        # [P2-3] M=0 disables turn cap -> followup allowed at turns=50
        pool["conversations"]["c_unlim"] = _mk_entry(self.mount_a, turns=50)
        self.assertEqual(pool_slots.check_pool_conv_followup_allowed(pool, "c_unlim", now=t0, max_turns=0)[:2], (True, 0))

    def test_dirty_ttl_bucketing_and_cross_mount_floor(self) -> None:
        t0 = 20000.0
        pool = {"conversations": {"c_clean": _mk_entry(self.mount_a, turns=2, slot_key="k_clean", slot_expires_at=t0 - 1), "c_dirty": _mk_entry(self.mount_a, turns=2, last_done=False, last_outcome="crashed", slot_key="k_dirty", slot_expires_at=t0 - 1)}, "retired": {}}
        pool_slots.reap_stale_slots(pool, now=t0, max_turns=12)
        self.assertEqual(pool["conversations"]["c_clean"]["slot_key"], "")
        self.assertEqual(pool["retired"]["c_dirty"]["reason"], "slot_ttl_expired_dirty")

        # Physical bucketing: 3 dedicated + 2 shared -> 0 pruned; 18 dedicated -> evicts 2 oldest dedicated, shared untouched
        p2 = {"conversations": {f"c_ded_{i}": _mk_entry(self.mount_a, turns=1, last_used_ts=t0 + i, slot_key=f"k:{i}", slot_expires_at=t0 + 3600) for i in range(3)}, "retired": {}}
        for i in range(2):
            p2["conversations"][f"c_sh_{i}"] = _mk_entry(self.mount_a, turns=i, last_used_ts=t0 + 10 + i)
        self.assertEqual(pool_slots.prune_idle_pool_entries(p2, max_idle_per_mount=3, max_dedicated_idle_per_mount=16, now=t0), 0)
        for i in range(3, 18):
            p2["conversations"][f"c_ded_{i}"] = _mk_entry(self.mount_a, turns=1, last_used_ts=t0 + i, slot_key=f"k:{i}", slot_expires_at=t0 + 3600)
        self.assertEqual(pool_slots.prune_idle_pool_entries(p2, max_idle_per_mount=3, max_dedicated_idle_per_mount=16, now=t0), 2)
        self.assertTrue({"c_sh_0", "c_sh_1"}.issubset(p2["conversations"]) and {"c_ded_0", "c_ded_1"}.issubset(p2["retired"]))

        # Cross-mount retired tombstone floor >= 30 + explicit retired exclusion (M1 & M6)
        p3 = {"conversations": {"c_ok": _mk_entry(self.mount_a, turns=1, slot_key="k:ok", slot_expires_at=t0 + 3600)}, "retired": {}}
        for i in range(50):
            pool_slots.retire_conv_in_pool(p3, f"c_a_{i:03d}", reason="max_turns", now=t0 + i, mount_dir=str(self.mount_a))
        for i in range(200):
            pool_slots.retire_conv_in_pool(p3, f"c_b_{i:03d}", reason="max_turns", now=t0 + 1000 + i, mount_dir=str(self.mount_b))
        self.assertLessEqual(len(p3["retired"]), 200)
        self.assertGreaterEqual(sum(1 for c in p3["retired"] if c.startswith("c_a_")), 30)
        ret_ids = set(p3["retired"])
        self.assertTrue(ret_ids.issubset(set(pool_slots.select_candidates_for_mount(p3, str(self.mount_a), now=t0).excluded)))
        self.assertTrue(ret_ids.issubset(set(pool_slots.select_candidates_for_mount(p3, str(self.mount_a), slot_key="k:ok", now=t0).excluded)))
        self.assertTrue(ret_ids.issubset(set(pool_slots.all_excluded_for_force_new(p3))))

        # Deterministic global cap (M4) + batch retire single-trim (P2-2): 10 busy + 5*10 dedicated idle + 200 retired => C==50, C+R==250
        p4 = {"conversations": {}, "retired": {f"r_{i}": {"mount_dir": str(self.mount_a), "turns": 12, "retired_ts": t0 - 500 + i, "reason": "seed", "slot_key": ""} for i in range(200)}}
        for i in range(10):
            p4["conversations"][f"b_{i}"] = _mk_entry(self.mount_a, status="busy", busy_pid=8000 + i, turns=1, last_used_ts=t0 + i)
        for d in range(5):
            for j in range(10):
                p4["conversations"][f"d_{d}_{j}"] = _mk_entry(self.tmp / f"m_{d}", turns=1, last_used_ts=t0 + d * 10 + j, slot_key=f"s:{d}:{j}", slot_expires_at=t0 + 3600)
        pool_slots.prune_idle_pool_entries(p4, max_total_active=50, max_retired=200, now=t0, pid_alive_fn=lambda _: True)
        self.assertEqual((len(p4["conversations"]), len(p4["conversations"]) + len(p4["retired"])), (50, 250))

    # --- Dim 2: Validation, NFD/NFC, Python 3.9 AST BitOr & Structural Line Caps ---
    def test_validation_nfd_nfc_and_py39_ast_caps(self) -> None:
        self.assertEqual((pool_slots.validate_slot_key(None), pool_slots.validate_slot_key("a"), pool_slots.validate_slot_key("a" * 128)), ("", "a", "a" * 128))
        for bad in ("", " ", " a", "a ", "-rf", "a..b", "a\nb", "a\x00b", "a" * 129, 123, True):
            with self.assertRaises(ValueError, msg=f"bad slot_key {bad!r}"):
                pool_slots.validate_slot_key(bad)
        for bad_cid in ("", "-bad", "a b", "a/b", 123):
            with self.assertRaises(ValueError, msg=f"bad conv_id {bad_cid!r}"):
                pool_slots.validate_conv_id(bad_cid)
        self.assertEqual(pool_slots.validate_release_args("retire", slot_key="s:plan", conv_id=None), ("retire", "s:plan", ""))
        self.assertEqual(pool_slots.validate_release_args(None, slot_key=None, conv_id="c_1"), ("release", "", "c_1"))

        nfc_dir = self.tmp / unicodedata.normalize("NFC", "café")
        nfc_dir.mkdir(exist_ok=True)
        self.assertEqual(pool_slots.canonical_mount_dir(nfc_dir), pool_slots.canonical_mount_dir(str(self.tmp / unicodedata.normalize("NFD", "café"))))

        self.assertLessEqual(len((REPO_ROOT / "pool_slots.py").read_text(encoding="utf-8").splitlines()), 600)
        self.assertLessEqual(len(MCP_BIN.read_text(encoding="utf-8").splitlines()), 598)
        for path in (REPO_ROOT / "pool_slots.py", MCP_BIN, CLI_BIN):
            tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
            for node in ast.walk(tree):
                if path.name == "pool_slots.py" and isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    self.assertLessEqual((node.end_lineno or node.lineno) - node.lineno + 1, 80, f"pool_slots.py:{node.name} > 80L")
                if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in ("isinstance", "issubclass") and len(node.args) >= 2:
                    for sub in ast.walk(node.args[1]):
                        self.assertFalse(isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr), f"Py3.9 BitOr in {path}:{node.lineno}")

    # --- Dim 3: 220-Step Randomized Property State Machine (P>0, R=200 => C+R<=250) ---
    def test_randomized_state_machine_invariants(self) -> None:
        rng, mounts = random.Random(20261230), [str(self.mount_a), str(self.mount_b)]
        keys, live_pids, now, sp = ["", "", "s1:plan", "s1:diff", "s2:plan", "s3:diff:w1"], {10001, 10002, 10003}, 50000.0, {"conversations": {}, "retired": {}}
        alive = lambda x: x in live_pids
        for i in range(200):
            pool_slots.retire_conv_in_pool(sp, f"seed_r_{i}", reason="seed", now=now - 500 + i, mount_dir=mounts[i % 2])
        for i in range(5):
            live_pids.add(10001 + i)
            pool_slots.apply_claim_to_pool(sp, f"seed_b_{i}", mount_dir=mounts[i % 2], busy_pid=10001 + i, task_id=f"sb{i}", now=now, pid_alive_fn=alive, max_turns=4)
        cid_seq = 0
        for step in range(220):
            now += rng.choice([0.5, 5.0, 60.0, 2000.0])
            op = rng.choice(["dispatch", "dispatch", "release", "retire", "followup", "crash", "prune", "reap"])
            if op == "dispatch":
                m, sk = rng.choice(mounts), rng.choice(keys)
                pool_slots.reap_stale_slots(sp, now=now, pid_alive_fn=alive, max_turns=4, salvage_window_sec=100.0)
                dec = pool_slots.select_candidates_for_mount(sp, m, slot_key=sk, now=now, pid_alive_fn=alive, max_turns=4, salvage_window_sec=100.0)
                if dec.slot_state in ("ok", "empty"):
                    cid = dec.preferred[0] if dec.preferred else f"c_dyn_{cid_seq}"
                    cid_seq += 1
                    pid = 20000 + step
                    live_pids.add(pid)
                    try:
                        pool_slots.apply_claim_to_pool(sp, cid, mount_dir=m, busy_pid=pid, task_id=f"t{step}", slot_key=sk, now=now, pid_alive_fn=alive, slot_ttl_sec=300.0, max_turns=4)
                    except pool_slots.SlotBusyConflictError:
                        live_pids.discard(pid)
            elif op == "release":
                busys = [(c, e["busy_pid"]) for c, e in sp["conversations"].items() if e.get("status") == "busy"]
                if busys:
                    c, p = rng.choice(busys)
                    pool_slots.apply_release_to_pool(sp, c, p, last_done=rng.choice([True, False]), last_outcome=rng.choice(["done", "stopped"]), now=now, max_turns=4, salvage_window_sec=100.0, slot_ttl_sec=300.0)
                    live_pids.discard(p)
            elif op == "retire" and sp["conversations"]:
                pool_slots.release_or_retire_slot(sp, action=rng.choice(["release", "retire"]), conv_id=rng.choice(list(sp["conversations"])), now=now, pid_alive_fn=alive, max_turns=4, salvage_window_sec=100.0)
            elif op == "followup" and sp["conversations"]:
                c = rng.choice(list(sp["conversations"]))
                if pool_slots.check_pool_conv_followup_allowed(sp, c, now=now, pid_alive_fn=alive, max_turns=4)[0]:
                    pid = 30000 + step
                    live_pids.add(pid)
                    pool_slots.apply_claim_to_pool(sp, c, mount_dir=sp["conversations"][c]["mount_dir"], busy_pid=pid, task_id=f"f{step}", preserve_slot_key=True, now=now, pid_alive_fn=alive, slot_ttl_sec=300.0, max_turns=4)
            elif op in ("crash", "reap"):
                if op == "crash" and len(live_pids) > 3:
                    live_pids.discard(rng.choice(sorted(live_pids)))
                pool_slots.reap_stale_slots(sp, now=now, pid_alive_fn=alive, max_turns=4, salvage_window_sec=100.0)
            pool_slots.prune_idle_pool_entries(sp, max_idle_per_mount=3, max_dedicated_idle_per_mount=16, max_total_active=50, max_retired=200, now=now, pid_alive_fn=alive, max_turns=4)

            convs, ret = sp["conversations"], sp["retired"]
            self.assertEqual(set(convs) & set(ret), set(), f"step {step}: I3 overlap")
            seen_keys: set[str] = set()
            for cid, e in convs.items():
                sk = str(e.get("slot_key") or "")
                if sk:
                    self.assertNotIn(sk, seen_keys, f"step {step}: I1 dup {sk}")
                    seen_keys.add(sk)
                if e.get("status") == "idle":
                    self.assertLess(int(e.get("turns") or 0), 6, f"step {step}: M+2 zombie {cid}")
            self.assertLessEqual(len(ret), 200)
            prot = sum(1 for e in convs.values() if pool_slots._is_live_busy(e, alive) or pool_slots._safe_float(e.get("reserved_until")) > now or pool_slots._is_active_salvage(e, now, 4))
            if prot <= 50:
                self.assertLessEqual(len(convs), 50, f"step {step}: C={len(convs)}")
                self.assertLessEqual(len(convs) + len(ret), 250, f"step {step}: C+R={len(convs)+len(ret)}")

    # --- Dim 4: Concurrency, Idempotency (Opt #2), retire_pending, Aliases & Deferred Releases ---
    def test_concurrency_idempotency_retire_pending_and_aliases(self) -> None:
        ctx = multiprocessing.get_context("spawn")
        barrier, out_q = ctx.Barrier(8), ctx.Queue()
        procs = [ctx.Process(target=_mp_claim_worker, args=(str(self.pool_file), str(self.lock_file), barrier, i, "race:key", f"c_race_{i}", str(self.mount_a), out_q)) for i in range(8)]
        for p in procs:
            p.start()
        for p in procs:
            p.join(timeout=15)
            self.assertEqual(p.exitcode, 0)
        p_after = pool_slots.load_pool_unlocked(self.pool_file)
        self.assertEqual(len([c for c, e in p_after["conversations"].items() if e.get("slot_key") == "race:key"]), 1)
        self.assertEqual(set(p_after["conversations"]) & set(p_after["retired"]), set())

        # Opt #2 + [P2-2]: idempotent tombstone backfill & dual-arg tombstone slot_key mismatch -> code=2
        pool = {"conversations": {}, "retired": {}}
        tomb = pool_slots.retire_conv_in_pool(pool, "c_tomb", reason="manual_retire", now=12345.0, mount_dir=str(self.mount_a), slot_key="s:plan")
        rc, resp, _ = pool_slots.release_or_retire_slot(pool, action="retire", slot_key="s:plan", now=12350.0)
        self.assertEqual((rc, resp["effective_action"], resp["retired_ts"], resp["previous_reason"]), (0, "already_retired", tomb["retired_ts"], "manual_retire"))
        rc_mm, resp_mm, _ = pool_slots.release_or_retire_slot(pool, action="retire", conv_id="c_tomb", slot_key="s:other", now=12351.0)
        self.assertEqual((rc_mm, resp_mm["reason"], resp_mm["effective_action"]), (2, "mismatch", "rejected_mismatch"))
        rc_nf, resp_nf, _ = pool_slots.release_or_retire_slot(pool, action="retire", conv_id="c_missing", slot_key="s:plan", now=12352.0)
        self.assertEqual((rc_nf, resp_nf["reason"], resp_nf["effective_action"], resp_nf["conv_id"]), (0, "not_found", "noop", "c_missing"))

        # Concurrent retire window -> retire_pending flushed on both normal release & dead PID reap
        for mode in ("normal", "crash"):
            p2 = {"conversations": {}, "retired": {}}
            pool_slots.retire_conv_in_pool(p2, "c_win", reason="concurrent_retire", now=100.0, mount_dir=str(self.mount_a))
            cl = pool_slots.apply_claim_to_pool(p2, "c_win", mount_dir=str(self.mount_a), busy_pid=777, task_id="tw", slot_key="s:x", now=101.0)
            self.assertTrue(cl.get("retire_pending") and cl["slot_key"] == "" and "c_win" not in p2["retired"])
            if mode == "normal":
                pool_slots.apply_release_to_pool(p2, "c_win", 777, last_done=True, last_outcome="done", now=102.0)
            else:
                pool_slots.reap_stale_slots(p2, now=102.0, pid_alive_fn=lambda _: False)
            self.assertEqual(p2["retired"]["c_win"]["reason"], "retire_pending_flushed")

        # Object alias identity + deferred release + st_mode preserve + KeyboardInterrupt tmp cleanup
        mod = _load_cli_module(self.state_dir)
        self.assertTrue(mod._POOL_NO_SAVE is pool_slots.POOL_NO_SAVE and mod._LOCK_DEPTH is pool_slots.LOCK_DEPTH and mod._DEFERRED_RELEASES is pool_slots.DEFERRED_RELEASES)
        self.pool_file.write_text(json.dumps({"conversations": {"c_def": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), turns=1)}, "retired": {}}), encoding="utf-8")
        os.chmod(self.pool_file, 0o640)
        def _inside(_p):
            mod.release_pool_lease("c_def", os.getpid(), last_done=True, last_outcome="done")
            self.assertEqual(len(mod._DEFERRED_RELEASES), 1)
            return mod._POOL_NO_SAVE
        mod.mutate_pool_locked(_inside)
        self.assertEqual((len(mod._DEFERRED_RELEASES), stat.S_IMODE(os.stat(self.pool_file).st_mode), mod.load_pool()["conversations"]["c_def"]["status"]), (0, 0o640, "idle"))
        with self.assertRaises(KeyboardInterrupt):
            pool_slots.atomic_write_pool_json(self.pool_file, {"conversations": {}, "retired": {}}, replace_fn=lambda _s, _d: (_ for _ in ()).throw(KeyboardInterrupt("inj")))
        self.assertEqual(list(self.state_dir.glob(".*.tmp")), [])

    # --- Dim 6: v2 Restart/Resume Read-Only Compat + patch.object(mod, ...) Penetration ---
    def test_v2_restart_compat_and_patch_penetration(self) -> None:
        mod = _load_cli_module(self.state_dir)
        v2_pool = {
            "conversations": {"c_busy_v2": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="tv2", turns=2, slot_key="s:v2", slot_expires_at=time.time() + 3600)},
            "retired": {"c_old": {"mount_dir": str(self.mount_a), "turns": 12, "retired_ts": 1.0, "reason": "max_turns", "slot_key": "s:old"}},
        }
        with mock.patch.multiple(mod, is_auto_restart_enabled=mock.Mock(return_value=True), load_app_health_state=mock.Mock(return_value={}), save_app_health_state=mock.Mock(), record_app_restart_event=mock.Mock(), evaluate_app_slow=mock.Mock(return_value=(True, "slow", {"reason_type": "conv_status_slow", "conv_status_median_sec": 20.0})), inspect_composer_draft=mock.Mock(return_value=(False, 0, "")), restart_gemini_app_process=mock.Mock(return_value=(True, "ok", 0.1))), \
             mock.patch.object(mod, "continue_conv_locked", return_value=(0, {"ok": True, "continued": True})) as m_cont:
            ok, info = mod.maybe_auto_restart_gemini_app_locked(v2_pool, trigger="dispatch")
        self.assertTrue(ok and info["resumed_count"] == 1 and info["total_busy"] == 1 and m_cont.call_count == 1 and v2_pool["conversations"]["c_busy_v2"]["slot_key"] == "s:v2" and "c_old" in v2_pool["retired"])

        # patch.object(mod, "pid_alive") & patch.object(mod, "get_max_idle_convs_per_mount") penetrate into pool_slots
        p_patch = {"conversations": {"c_fake_live": _mk_entry(self.mount_a, status="busy", busy_pid=55555, turns=1), "c_fake_dead": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), turns=1), "c_idle_1": _mk_entry(self.mount_a, last_used_ts=10.0), "c_idle_2": _mk_entry(self.mount_a, last_used_ts=20.0)}, "retired": {}}
        with mock.patch.object(mod, "pid_alive", side_effect=lambda pid: pid == 55555), mock.patch.object(mod, "get_max_idle_convs_per_mount", return_value=1):
            self.assertTrue(mod.reap_dead_pool_leases(p_patch))
            self.assertEqual((p_patch["conversations"]["c_fake_live"]["status"], p_patch["conversations"]["c_fake_dead"]["status"]), ("busy", "idle"))
            mod.save_pool(p_patch)
        disk = mod.load_pool()["conversations"]
        self.assertTrue("c_fake_live" in disk and sum(1 for c in ("c_idle_1", "c_idle_2") if c in disk) == 1)

        # [P1-1] dispatch_new_conversation_locked: 1) other-PID live busy -> 13 & ZERO helper call; 2) post-helper race -> 13 + orphan retired; 3) cross-mount -> 2 & ZERO helper call; 4) same-PID rebind -> c_old retired(slot_rebound)
        exp = time.time() + 3600
        self.pool_file.write_text(json.dumps({"conversations": {"c_live_s": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="t_live", turns=1, slot_key="s1:plan", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
        with mock.patch.object(mod, "run_helper_json", return_value=(0, {"ok": True, "conv_id": "c_new_race", "mount_dir": str(self.mount_a)})) as m_hlp:
            rc1, resp1, cid1 = mod.dispatch_new_conversation_locked(self.mount_a, str(self.mount_a), "p", "t_new", os.getpid() + 1, set(), False, slot_key="s1:plan")
            m_hlp.assert_not_called()
        self.assertEqual((rc1, resp1.get("ok"), resp1.get("reason"), cid1), (13, False, "slot_busy_timeout", ""))
        self.assertTrue("c_new_race" not in mod.load_pool()["conversations"] and mod.load_pool()["conversations"]["c_live_s"]["task_id"] == "t_live")
        # 2) Extreme post-helper race: _prep passes (empty), other PID steals s1:plan during run_helper_json -> 13 + c_new_race retired as claim_conflict_orphan
        self.pool_file.write_text(json.dumps({"conversations": {}, "retired": {}}), encoding="utf-8")
        def _steal_side(*_a, **_kw):
            self.pool_file.write_text(json.dumps({"conversations": {"c_other": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="t_steal", turns=1, slot_key="s1:plan", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
            return 0, {"ok": True, "conv_id": "c_new_race", "mount_dir": str(self.mount_a)}
        with mock.patch.object(mod, "run_helper_json", side_effect=_steal_side):
            rc2, resp2, cid2 = mod.dispatch_new_conversation_locked(self.mount_a, str(self.mount_a), "p", "t_r", os.getpid() + 1, set(), False, slot_key="s1:plan")
        p_r2 = mod.load_pool()
        self.assertTrue((rc2, resp2.get("reason"), cid2) == (13, "slot_busy_timeout", "") and p_r2["retired"]["c_new_race"]["reason"] == "claim_conflict_orphan" and p_r2["conversations"]["c_other"]["task_id"] == "t_steal")
        # 3) Cross-mount conflict (idle s1:plan on mount_a vs mount_b) -> 2, ZERO helper call, mount_a intact; 4) same-PID rebind -> c_old retired(slot_rebound)
        self.pool_file.write_text(json.dumps({"conversations": {"c_ma": _mk_entry(self.mount_a, turns=1, slot_key="s1:plan", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
        with mock.patch.object(mod, "run_helper_json", return_value=(0, {"ok": True, "conv_id": "c_mb", "mount_dir": str(self.mount_b)})) as m_xm:
            rc3, resp3, cid3 = mod.dispatch_new_conversation_locked(self.mount_b, str(self.mount_b), "p", "t_xm", os.getpid(), set(), False, slot_key="s1:plan")
            m_xm.assert_not_called()
        self.assertTrue((rc3, resp3.get("code"), cid3) == (2, 2, "") and mod.load_pool()["conversations"]["c_ma"]["slot_key"] == "s1:plan")
        self.pool_file.write_text(json.dumps({"conversations": {"c_old_me": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="t_o", turns=1, slot_key="s1:plan", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
        with mock.patch.object(mod, "run_helper_json", return_value=(0, {"ok": True, "conv_id": "c_rebound", "mount_dir": str(self.mount_a)})):
            rc4, resp4, cid4 = mod.dispatch_new_conversation_locked(self.mount_a, str(self.mount_a), "p", "t_re", os.getpid(), set(), False, slot_key="s1:plan")
        p_r4 = mod.load_pool()
        self.assertTrue((rc4, resp4.get("ok"), cid4) == (0, True, "c_rebound") and p_r4["retired"]["c_old_me"]["reason"] == "slot_rebound" and p_r4["conversations"]["c_rebound"]["slot_key"] == "s1:plan")
        # [P1-1 M2] _normalize_slot_key_binding check-before-mutate atomicity + _claim_slot_or_retire_orphan cross-mount orphan
        p_xm = {"conversations": {"c_idle": _mk_entry(self.mount_a, turns=1, slot_key="s1:plan", slot_expires_at=exp), "c_xm": _mk_entry(self.mount_b, turns=1, slot_key="s1:plan", slot_expires_at=exp)}, "retired": {}}
        with self.assertRaises(pool_slots.SlotMountConflictError):
            pool_slots.apply_claim_to_pool(p_xm, "c_new_a", mount_dir=str(self.mount_a), busy_pid=os.getpid(), task_id="txm", slot_key="s1:plan")
        self.assertTrue(p_xm["conversations"]["c_idle"]["slot_key"] == "s1:plan" and p_xm["retired"] == {})
        self.pool_file.write_text(json.dumps({"conversations": {"c_mb_xm": _mk_entry(self.mount_b, turns=1, slot_key="s1:xm", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
        rc_xo, resp_xo = mod._claim_slot_or_retire_orphan("c_xm_orp", str(self.mount_a), os.getpid(), "tx", "s1:xm")
        p_xo = mod.load_pool()
        self.assertTrue(rc_xo == 2 and (resp_xo or {}).get("code") == 2 and p_xo["retired"]["c_xm_orp"]["reason"] == "claim_conflict_orphan" and p_xo["retired"]["c_xm_orp"]["slot_key"] == "")
        # [P1-2 M6] _claim_slot_or_retire_orphan never retires an already live-busy conversation
        self.pool_file.write_text(json.dumps({"conversations": {"c_s1": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="ts1", turns=1, slot_key="s1:plan", slot_expires_at=exp), "c_live_cid": _mk_entry(self.mount_a, status="busy", busy_pid=os.getpid(), task_id="ts2", turns=1, slot_key="s2:diff", slot_expires_at=exp)}, "retired": {}}), encoding="utf-8")
        rc_lv, _ = mod._claim_slot_or_retire_orphan("c_live_cid", str(self.mount_a), os.getpid() + 1, "tl", "s1:plan")
        p_lv = mod.load_pool()
        self.assertTrue(rc_lv == 13 and "c_live_cid" in p_lv["conversations"] and "c_live_cid" not in p_lv["retired"])


class PoolSlotsEndToEndTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-pool-e2e-"))
        self.mount_a, self.mount_b, self.state_dir = self.tmp / "proj_a", self.tmp / "proj_b", self.tmp / "state"
        for d in (self.mount_a, self.mount_b, self.state_dir): d.mkdir()
        self.brief = self.tmp / "brief.md"
        self.brief.write_text("# Task\nDo work.\n", encoding="utf-8")
        self.log_file, self.helper = self.tmp / "helper.jsonl", self.tmp / "fake-helper"
        self.helper.write_text(FAKE_HELPER_PY.replace("__PY__", sys.executable), encoding="utf-8")
        self.helper.chmod(0o755)

    def tearDown(self) -> None: shutil.rmtree(self.tmp, ignore_errors=True)

    def _env(self, extra: Optional[dict[str, str]] = None) -> dict[str, str]:
        env = os.environ.copy()
        env.update({"GEMINI_APP_RUN_STATE_DIR": str(self.state_dir), "GEMINI_APP_RUN_HELPER_BIN": str(self.helper), "FAKE_LOG": str(self.log_file), "FAKE_STATE_DIR": str(self.state_dir), "FAKE_CONNECTED": json.dumps([str(self.mount_a), str(self.mount_b)]), "GEMINI_APP_RUN_RESERVE_SEC": "0", "GEMINI_APP_RUN_REFILL_LOW_WATERMARK": "0", "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.1", "GEMINI_APP_MAX_POOL_BUSY_RETRIES": "1"})
        if extra: env.update(extra)
        return env

    def _logs(self) -> list[dict]:
        return [json.loads(ln) for ln in self.log_file.read_text(encoding="utf-8").splitlines() if ln.strip()] if self.log_file.exists() else []

    def _run_cli(self, *args: str, env_extra: Optional[dict[str, str]] = None) -> subprocess.CompletedProcess:
        return subprocess.run([str(CLI_BIN), *args], env=self._env(env_extra), capture_output=True, text=True)

    # --- Dim 5a: bound_ui_busy, [P2-1] unreadable pass-through, Step 2 reselect, [P2-3] code==14 zero popup ---
    def test_step2_bound_ui_busy_unreadable_reselect_and_code14_zero_popup(self) -> None:
        m_a, pool_file = pool_slots.canonical_mount_dir(self.mount_a), self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({"conversations": {
            "c_bound": _mk_entry(m_a, turns=1, slot_key="s1:plan", slot_expires_at=time.time() + 3600),
            "c_shared": _mk_entry(m_a, last_used_ts=90.0),
        }, "retired": {}}), encoding="utf-8")
        # 1) Bound Step 2 in_progress -> bound_ui_busy, ZERO dispatch calls, structured diag
        p1 = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_STATUS_MAP": json.dumps({"c_bound": "in_progress"})})
        self.assertEqual(p1.returncode, 13, (p1.stdout, p1.stderr))
        self.assertTrue(all(tok in p1.stderr for tok in ("reason=slot_busy_timeout", "slot_key=s1:plan", "bound_conv_id=c_bound")))
        self.assertEqual([l for l in self._logs() if l["cmd"] == "dispatch"], [])

        # 2) [P2-1] Main window unreadable -> passes to Step 3 WITH c_shared excluded & zero popup
        self.log_file.unlink(missing_ok=True)
        p2 = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_STATUS_MAP": json.dumps({"c_bound": "unreadable"})})
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        disps = [l for l in self._logs() if l["cmd"] == "dispatch"]
        self.assertTrue(len(disps) == 1 and disps[0]["preferred"] == ["c_bound"] and "c_shared" in disps[0]["excluded"] and not disps[0]["allow_folder_menu"])

        # 3) Step 2 not_found -> retires c_bound + reselect_needed -> c_shared gets full Step 2 conv-status
        self.log_file.unlink(missing_ok=True)
        p3 = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_STATUS_MAP": json.dumps({"c_bound": "not_found", "c_shared": "idle"})})
        self.assertEqual(p3.returncode, 0, (p3.stdout, p3.stderr))
        self.assertEqual([l["conv_id"] for l in self._logs() if l["cmd"] == "conv-status"], ["c_bound", "c_shared"])
        pool3 = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertTrue("c_bound" in pool3["retired"] and pool3["conversations"]["c_shared"]["slot_key"] == "s1:plan")

        # 4) [P2-3] Step 3 code==14 with NO conv_id -> retires bound_cid & NEVER passes --allow-folder-menu; mutual exclusion exit 2
        self.log_file.unlink(missing_ok=True)
        p4 = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_DISPATCH_MODE": "code14_no_cid"})
        self.assertEqual(p4.returncode, 14, (p4.stdout, p4.stderr))
        self.assertTrue(all(not d["allow_folder_menu"] for d in self._logs() if d["cmd"] == "dispatch"))
        self.assertIn("c_shared", json.loads(pool_file.read_text(encoding="utf-8"))["retired"])
        self.assertEqual(self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--conv-id=c_1", "--slot-key=s1:plan").returncode, 2)
        self.assertEqual(_load_cli_module(self.state_dir).cmd_pool_status(mock.MagicMock(spec=[])), 0)

        # 5) [P1-2] dispatch_deadline_ts fires before max_pool_busy_retries -> preserves all 5 slot_busy_timeout diag fields in stderr & state.json
        pool_file.write_text(json.dumps({"conversations": {"c_busy_dl": _mk_entry(m_a, status="busy", busy_pid=os.getpid(), task_id="tb", turns=1, slot_key="s1:busy", slot_expires_at=time.time() + 3600)}, "retired": {}}), encoding="utf-8")
        p_dl = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:busy", "--timeout", "1", "--poll", "0.2", env_extra={"GEMINI_APP_RUN_DISPATCH_TIMEOUT_SEC": "0.3", "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "5.0", "GEMINI_APP_MAX_POOL_BUSY_RETRIES": "5"})
        self.assertEqual(p_dl.returncode, 13, (p_dl.stdout, p_dl.stderr))
        dl_st = next(s for s in (json.loads(f.read_text(encoding="utf-8")) for f in (self.state_dir / "tasks").glob("*.json")) if s.get("slot_key") == "s1:busy")
        dl_toks = ("reason=slot_busy_timeout", "slot_key=s1:busy", "bound_conv_id=c_busy_dl", f"busy_pid={os.getpid()}", "slot_busy_detail=pid_busy")
        self.assertTrue(all(t in p_dl.stderr and t in str(dl_st.get("error") or "") for t in dl_toks), (p_dl.stderr, dl_st.get("error")))

    # --- Dim 5b: Step 3 invalid_convs atomic retire+reselect, MAYBE_SENT no slot switch, mutated=True persist ---
    def test_invalid_convs_maybe_sent_and_mutated_persist(self) -> None:
        m_a, pool_file = pool_slots.canonical_mount_dir(self.mount_a), self.state_dir / "conv_pool.json"
        # 1) [P1-4 M5 + P2-1] Step 1 dec.mutated persists bound_unhealthy WITHOUT Step 3 running (Step 2 chk_code=10 short-circuits)
        pool_file.write_text(json.dumps({"conversations": {
            "c_unhealthy": _mk_entry(m_a, turns=1, last_done=False, last_outcome="failed", slot_key="s_mut:plan", slot_expires_at=time.time() + 3600),
            "c_sh_chk": _mk_entry(m_a, last_used_ts=70.0),
        }, "retired": {}}), encoding="utf-8")
        self.log_file.unlink(missing_ok=True)
        p_mut = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s_mut:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_STATUS_MAP": json.dumps({"c_sh_chk": "err10"})})
        self.assertEqual((p_mut.returncode, [l for l in self._logs() if l["cmd"] == "dispatch"]), (10, []), (p_mut.stdout, p_mut.stderr))
        disk_mut = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertNotIn("c_unhealthy", disk_mut["conversations"])
        self.assertEqual(disk_mut["retired"]["c_unhealthy"]["reason"], "bound_unhealthy")

        # 1b) [P1-1] Step 1 hits c_bound, concurrent retire in Step 2 gap -> Step 3 falls back to c_shared (not poisoned by stale Step 1 excluded)
        pool_file.write_text(json.dumps({"conversations": {
            "c_bound_gap": _mk_entry(m_a, turns=1, slot_key="s1:plan", slot_expires_at=time.time() + 3600),
            "c_shared_gap": _mk_entry(m_a, last_used_ts=60.0),
        }, "retired": {}}), encoding="utf-8")
        self.log_file.unlink(missing_ok=True)
        p_gap = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s1:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_STATUS_MAP": json.dumps({"c_bound_gap": "retire_in_gap"})})
        self.assertEqual(p_gap.returncode, 0, (p_gap.stdout, p_gap.stderr))
        self.assertEqual(json.loads(pool_file.read_text(encoding="utf-8"))["conversations"]["c_shared_gap"]["slot_key"], "s1:plan")

        # 2) Step 3 invalid_convs hitting bound_cid -> atomically retires c_b1 + reselects c_s1
        pool_file.write_text(json.dumps({"conversations": {
            "c_b1": _mk_entry(m_a, turns=1, slot_key="s_inv:plan", slot_expires_at=time.time() + 3600),
            "c_s1": _mk_entry(m_a, last_used_ts=80.0),
        }, "retired": {}}), encoding="utf-8")
        self.log_file.unlink(missing_ok=True)
        p_inv = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s_inv:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_DISPATCH_MODE": "invalid_once"})
        self.assertEqual(p_inv.returncode, 0, (p_inv.stdout, p_inv.stderr))
        disk_inv = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertEqual(disk_inv["retired"]["c_b1"]["reason"], "bound_mount_mismatch")
        self.assertEqual(disk_inv["conversations"]["c_s1"]["slot_key"], "s_inv:plan")

        # 3) MAYBE_SENT on bound slot -> zero slot switch, zero retry, bound slot stays intact
        self.log_file.unlink(missing_ok=True)
        p_ms = self._run_cli("--dir", str(self.mount_a), "--brief", str(self.brief), "--slot-key=s_inv:plan", "--timeout", "1", "--poll", "0.2", env_extra={"FAKE_DISPATCH_MODE": "code14_maybe_sent"})
        self.assertEqual(p_ms.returncode, 14, (p_ms.stdout, p_ms.stderr))
        self.assertEqual(len([l for l in self._logs() if l["cmd"] == "dispatch"]), 1)
        self.assertEqual(json.loads(pool_file.read_text(encoding="utf-8"))["conversations"]["c_s1"]["slot_key"], "s_inv:plan")

    # --- Dim 7a: Real MCP stdio (symlink CLI, 4 tools, release_slot 0/18/2, dispatch.lock running preserves slot_key) ---
    def test_real_mcp_stdio_slots_and_lock_running(self) -> None:
        m_a, pool_file = pool_slots.canonical_mount_dir(self.mount_a), self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({"conversations": {
            "c_s1": _mk_entry(m_a, last_used_ts=10.0), "c_s2": _mk_entry(m_a, last_used_ts=20.0),
            "c_busy": _mk_entry(m_a, status="busy", busy_pid=os.getpid(), turns=1, last_done=False, last_outcome="running", slot_key="busy:key", slot_expires_at=time.time() + 3600),
        }, "retired": {}}), encoding="utf-8")
        link_bin = self.tmp / "sym-gemini-app-run"
        link_bin.symlink_to(CLI_BIN)
        env = self._env({"GEMINI_APP_RUN_BIN": str(link_bin)})
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "1"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "dispatch", "arguments": {"dir": str(self.mount_a), "brief_text": "Plan", "slot_key": "s1:plan", "wait_seconds": 15}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "dispatch", "arguments": {"dir": str(self.mount_a), "brief_text": "Diff", "slot_key": "s1:diff", "wait_seconds": 15}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "release_slot", "arguments": {"action": "retire", "slot_key": "s1:plan"}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "release_slot", "arguments": {"action": "retire", "slot_key": "busy:key"}}},
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "release_slot", "arguments": {"action": "release", "slot_key": "s1:diff", "conv_id": "c_busy"}}},
        ]
        proc = subprocess.Popen([sys.executable, str(MCP_BIN)], cwd=str(self.tmp), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        resps, bg_pid = {}, 0
        lock_fd = None
        try:
            assert proc.stdin and proc.stdout
            def _rpc(obj: dict) -> dict:
                proc.stdin.write(json.dumps(obj) + "\n"); proc.stdin.flush()
                return json.loads(proc.stdout.readline())
            for req in reqs:
                resps[req["id"]] = _rpc(req)
            # Hold dispatch.lock > wait_seconds -> MCP returns running WITH slot_key preserved (and status also preserves it)
            lock_fd = open(self.state_dir / "dispatch.lock", "a+")
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX)
            resps[8] = _rpc({"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "dispatch", "arguments": {"dir": str(self.mount_a), "brief_text": "Locked", "slot_key": "s1:locked", "wait_seconds": 0.3}}})
            d_run = json.loads(resps[8]["result"]["content"][0]["text"])
            bg_pid = int(d_run.get("pid") or 0)
            self.assertEqual((d_run["status"], d_run["slot_key"]), ("running", "s1:locked"))
            if d_run.get("task_id"):
                resps[9] = _rpc({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "status", "arguments": {"task_id": d_run["task_id"]}}})
                self.assertEqual(json.loads(resps[9]["result"]["content"][0]["text"])["slot_key"], "s1:locked")
            proc.stdin.close(); proc.wait(timeout=15)
        finally:
            if bg_pid > 0:
                try: os.kill(bg_pid, signal.SIGTERM)
                except OSError: pass
            if lock_fd is not None: fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN); lock_fd.close()
            for s in (proc.stdout, proc.stderr):
                if s: s.close()
        self.assertEqual([t["name"] for t in resps[2]["result"]["tools"]], ["dispatch", "followup", "status", "release_slot"])
        d_plan, d_diff = json.loads(resps[3]["result"]["content"][0]["text"]), json.loads(resps[4]["result"]["content"][0]["text"])
        self.assertTrue(d_plan["slot_key"] == "s1:plan" and d_diff["slot_key"] == "s1:diff" and d_plan["conv_id"] != d_diff["conv_id"])
        r_ok, r_18, r_2 = (json.loads(resps[i]["result"]["content"][0]["text"]) for i in (5, 6, 7))
        self.assertTrue(not resps[5]["result"].get("isError") and r_ok["effective_action"] == "retired" and "max_turns_per_conv" in r_ok)
        self.assertTrue(resps[6]["result"].get("isError") and (r_18["code"], r_18["reason"]) == (18, "slot_busy"))
        self.assertTrue(resps[7]["result"].get("isError") and (r_2["code"], r_2["reason"]) == (2, "mismatch"))
        self.assertEqual(subprocess.run([str(link_bin), "--dir", str(self.mount_a), "--brief", str(self.brief), f"--conv-id={d_plan['conv_id']}"], env=env, capture_output=True, text=True).returncode, 18)
        self.assertEqual(subprocess.run([str(link_bin), "--dir", str(self.mount_b), "--brief", str(self.brief), "--slot-key=s1:diff"], env=env, capture_output=True, text=True).returncode, 2)

    # --- Dim 7b: pool-status (Opt #1), pool-free --slot-key --json, install.sh --prefix / --dry-run ---
    def test_cli_status_pool_free_and_install_prefix(self) -> None:
        m_a = pool_slots.canonical_mount_dir(self.mount_a)
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            "c_d1": _mk_entry(m_a, turns=1, slot_key="s1:diff", slot_expires_at=time.time() + 3600),
            "c_sh": _mk_entry(m_a, last_used_ts=50.0),
        }, "retired": {"c_r": {"mount_dir": m_a, "turns": 12, "retired_ts": 1.0, "reason": "max_turns", "slot_key": ""}}}), encoding="utf-8")
        p_st = self._run_cli("pool-status")
        self.assertEqual(p_st.returncode, 0)
        self.assertTrue(all(tok in p_st.stdout for tok in ("shared_idle=", "dedicated_idle=", "retired=", "状态=idle")))
        p_pf = self._run_cli("pool-free", "--dir", str(self.mount_a), "--slot-key=s1:diff", "--json")
        self.assertEqual(p_pf.returncode, 0, (p_pf.stdout, p_pf.stderr))
        self.assertEqual((json.loads(p_pf.stdout)["slot_state"], json.loads(p_pf.stdout)["bound_conv_id"]), ("ok", "c_d1"))
        fake_home, prefix = self.tmp / "fake_home", self.tmp / "installed"
        fake_home.mkdir()
        inst_env = self._env({"HOME": str(fake_home)})
        if not (REPO_ROOT / "gemini-ax-helper").exists():
            self.assertEqual(subprocess.run(["bash", str(REPO_ROOT / "install.sh"), "--dry-run"], env=inst_env, capture_output=True, text=True).returncode, 0)
        else:
            p_inst = subprocess.run(["bash", str(REPO_ROOT / "install.sh"), "--prefix", str(prefix), "--no-compile", "--skip-check"], env=inst_env, capture_output=True, text=True)
            self.assertTrue(p_inst.returncode == 0 and (prefix / "pool_slots.py").is_file(), (p_inst.stdout, p_inst.stderr))
            p_hlp = subprocess.run([str(prefix / "gemini-app-run"), "pool-status", "--json"], env=self._env(), capture_output=True, text=True)
            self.assertTrue(p_hlp.returncode == 0 and "max_turns_per_conv" in json.loads(p_hlp.stdout))


if __name__ == "__main__":
    unittest.main()
