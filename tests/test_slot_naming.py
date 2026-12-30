#!/usr/bin/env python3
"""7-dim extreme tests, 500-case property tests, tri-state commit guard, and structural guardrails for slot_naming."""

from __future__ import annotations

import ast
import json
import os
import random
import re
import shutil
import string
import subprocess
import sys
import tempfile
import time
import unicodedata
import unittest
from pathlib import Path
from typing import Any, Dict, List

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import mcp_server
import pool_slots
import slot_naming

CLI_BIN = REPO_ROOT / "gemini-app-run"
HELPER_SRC = REPO_ROOT / "ax_helper.swift"
INSTALL_SH = REPO_ROOT / "install.sh"


class SlotNamingUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-slot-naming-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    # --- Dim 1: Validation, NFC, control chars, pipe replacement, truncation ---
    def test_validate_and_normalize_title_extremes(self) -> None:
        self.assertEqual(slot_naming.validate_and_normalize_title("  a | b   c  "), "a · b c")
        nfd = unicodedata.normalize("NFD", "café | 标题")
        nfc = unicodedata.normalize("NFC", "café · 标题")
        self.assertEqual(slot_naming.validate_and_normalize_title(nfd), nfc)
        self.assertEqual(len(slot_naming.validate_and_normalize_title("x" * 100)), 28)
        self.assertEqual(slot_naming.validate_and_normalize_title("x" * 28), "x" * 28)
        for bad in (None, 123, True, "", "   ", "\t", "a\nb", "a\rb", "a\x00b", "a\x1fb", "a\x7fb"):
            with self.assertRaises(ValueError, msg=f"bad title {bad!r}"):
                slot_naming.validate_and_normalize_title(bad)
        self.assertEqual(slot_naming.normalize_title_for_compare(None), "")
        self.assertEqual(slot_naming.normalize_title_for_compare("   "), "")
        self.assertTrue(slot_naming.should_skip_rename(nfd, nfc))
        self.assertFalse(slot_naming.should_skip_rename("", "abc"))
        self.assertFalse(slot_naming.should_skip_rename("abc", ""))
        self.assertFalse(slot_naming.should_skip_rename("a", "b"))

    # --- Dim 2: format_slot_key_title short, overlong, collision resistance, 500-case property ---
    def test_format_slot_key_title_500_property_and_no_collision(self) -> None:
        self.assertEqual(slot_naming.format_slot_key_title(""), "")
        self.assertEqual(slot_naming.format_slot_key_title("s1:plan"), "s1:plan")
        self.assertEqual(slot_naming.format_slot_key_title("s1|plan"), "s1·plan")
        k1 = "very-long-session-prefix-20261230:stage-a:diff-alpha"
        k2 = "very-long-session-prefix-20261230:stage-a:diff-beta"
        t1, t2 = slot_naming.format_slot_key_title(k1), slot_naming.format_slot_key_title(k2)
        self.assertNotEqual(t1, t2)
        self.assertTrue(1 <= len(t1) <= 28 and 1 <= len(t2) <= 28)
        self.assertIn("·", t1)

        rng = random.Random(20261230)
        alphabet = string.ascii_letters + string.digits + "_-.:/|"
        seen_long: Dict[str, str] = {}
        for i in range(500):
            seg_count = rng.randint(1, 5)
            segs = ["".join(rng.choices(alphabet, k=rng.randint(1, 18))) for _ in range(seg_count)]
            sk = f"s{i}:" + ":".join(segs)
            out = slot_naming.format_slot_key_title(sk)
            self.assertTrue(1 <= len(out) <= 28, (sk, out))
            self.assertNotIn("|", out)
            self.assertFalse(any(ord(c) < 32 or ord(c) == 127 for c in out))
            norm = slot_naming.normalize_title_for_compare(sk, max_chars=10000)
            if len(norm) <= 28:
                self.assertEqual(out, norm)
            else:
                # 500 组互异超长 key 哈希尾缀防碰撞
                self.assertNotIn(out, seen_long, (sk, seen_long.get(out), out))
                seen_long[out] = sk

    # --- Dim 3: allocate_slot_title #01..#120 long-name no truncation collision + retired reservation ---
    def test_allocate_slot_title_over_100_long_prefix_and_retired_union(self) -> None:
        long_mount = "/tmp/" + ("super_long_project_directory_name_alpha")
        pool: Dict[str, Any] = {"conversations": {}, "retired": {}}
        allocated: List[str] = []
        for idx in range(1, 115):
            t = slot_naming.allocate_slot_title(long_mount, pool)
            self.assertLessEqual(len(t), 28, t)
            self.assertNotIn(t, allocated, f"collision at #{idx}: {t}")
            allocated.append(t)
            if idx % 2 == 0:
                pool["retired"][f"r_{idx}"] = {"conv_title": t}
            else:
                pool["conversations"][f"c_{idx}"] = {"conv_title": t}
        self.assertTrue(any(t.endswith("-#100") for t in allocated))
        self.assertTrue(any(t.endswith("-#114") for t in allocated))
        # Empty mount_dir falls back to "slot"
        self.assertEqual(slot_naming.allocate_slot_title("", {"conversations": {}, "retired": {}}), "slot-#01")

    # --- Dim 4: decide_target_title priority, rename-once, hidden lazy backfill, prebuilt reuse ---
    def test_decide_target_title_full_matrix(self) -> None:
        pool = {"conversations": {"c0": {"conv_title": "proj-#01"}}, "retired": {}}
        # Priority: explicit > line > slot_key
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="proj-#01", explicit_title="EX", line_title="LN", slot_key="sk:plan",
                is_existing_slot=True, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("EX", True),
        )
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="proj-#01", explicit_title="", line_title="LN", slot_key="sk:plan",
                is_existing_slot=True, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("LN", True),
        )
        # Existing slot (followup / same slot_key) without explicit/line keeps existing title (0 renames)
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="sk:plan", explicit_title="", line_title="", slot_key="sk:plan",
                is_existing_slot=True, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("sk:plan", False),
        )
        # Existing slot previously hidden (existing_title=="") -> lazy backfill once
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="", explicit_title="", line_title="", slot_key="sk:plan",
                is_existing_slot=True, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("sk:plan", True),
        )
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="", explicit_title="", line_title="", slot_key="",
                is_existing_slot=True, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("proj-#02", True),
        )
        # Prebuilt clean slot without explicit/line/slot_key -> keep existing name (0 renames)
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="proj-#01", explicit_title="", line_title="", slot_key="",
                is_existing_slot=False, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("proj-#01", False),
        )
        # New menu slot with all 3 empty -> allocate unique slot title
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="", explicit_title="", line_title="", slot_key="",
                is_existing_slot=False, is_new_slot=True, mount_dir="/tmp/proj", pool=pool,
            ),
            ("proj-#02", True),
        )
        # Short-circuit when explicit equals existing (NFC/pipe equivalent)
        self.assertEqual(
            slot_naming.decide_target_title(
                existing_title="a·b", explicit_title="a|b", line_title="", slot_key="",
                is_existing_slot=False, is_new_slot=False, mount_dir="/tmp/proj", pool=pool,
            ),
            ("a·b", False),
        )

    # --- Dim 5: commit_confirmed_conv_title tri-state guard ---
    def test_commit_confirmed_conv_title_tristate_guard(self) -> None:
        pool: Dict[str, Any] = {
            "conversations": {
                "c_live": {"busy_pid": 1001, "conv_title": ""},
                "c_idle": {"busy_pid": 0, "conv_title": ""},
            },
            "retired": {
                "c_ret_empty": {"conv_title": ""},
                "c_ret_named": {"conv_title": "old-name"},
            },
        }
        # Guard 1: retired never resurrected into conversations; empty tombstone gets backfilled & returns True to flush disk
        self.assertTrue(slot_naming.commit_confirmed_conv_title(pool, "c_ret_empty", "new-name", expected_busy_pid=1001))
        self.assertNotIn("c_ret_empty", pool["conversations"])
        self.assertEqual(pool["retired"]["c_ret_empty"]["conv_title"], "new-name")
        self.assertFalse(slot_naming.commit_confirmed_conv_title(pool, "c_ret_named", "overwrite"))
        self.assertEqual(pool["retired"]["c_ret_named"]["conv_title"], "old-name")

        # Guard 2: missing conv_id does not insert ghost entry
        self.assertFalse(slot_naming.commit_confirmed_conv_title(pool, "c_ghost", "ghost-title"))
        self.assertNotIn("c_ghost", pool["conversations"])

        # Guard 3: busy_pid mismatch rejects overwriting another task's slot
        self.assertFalse(slot_naming.commit_confirmed_conv_title(pool, "c_live", "wrong-owner", expected_busy_pid=2002))
        self.assertEqual(pool["conversations"]["c_live"]["conv_title"], "")

        # Matching busy_pid or idle (busy_pid==0) commits normalized title
        self.assertTrue(slot_naming.commit_confirmed_conv_title(pool, "c_live", "good | owner", expected_busy_pid=1001))
        self.assertEqual(pool["conversations"]["c_live"]["conv_title"], "good · owner")
        self.assertTrue(slot_naming.commit_confirmed_conv_title(pool, "c_idle", "idle-ok", expected_busy_pid=9999))
        self.assertEqual(pool["conversations"]["c_idle"]["conv_title"], "idle-ok")

    def test_commit_confirmed_tombstone_backfill_persists_with_mutate_pool_locked(self) -> None:
        pool_file = self.tmp / "conv_pool.json"
        lock_file = self.tmp / "conv_pool.lock"
        init_pool = {
            "conversations": {},
            "retired": {
                "c_ret_empty": {"mount_dir": "/tmp/proj", "conv_title": ""},
                "c_ret_named": {"mount_dir": "/tmp/proj", "conv_title": "proj-#01"},
            },
        }
        pool_file.write_text(json.dumps(init_pool, ensure_ascii=False), encoding="utf-8")
        saves: List[Dict[str, Any]] = []

        def _load() -> Dict[str, Any]:
            return json.loads(pool_file.read_text(encoding="utf-8"))

        def _save(p: Dict[str, Any]) -> None:
            saves.append(json.loads(json.dumps(p)))
            pool_file.write_text(json.dumps(p, ensure_ascii=False), encoding="utf-8")

        pool_slots.mutate_pool_locked(
            lambda p: None if slot_naming.commit_confirmed_conv_title(p, "c_ret_empty", "proj-#02") else pool_slots.POOL_NO_SAVE,
            pool_file=pool_file, pool_lock_file=lock_file, load_fn=_load, save_fn=_save,
            pid_alive_fn=lambda _: True, action="test-tomb-backfill",
        )
        self.assertEqual(len(saves), 1, "空标题墓碑回填必须触发原子落盘")
        disk1 = _load()
        self.assertEqual(disk1["retired"]["c_ret_empty"]["conv_title"], "proj-#02")
        self.assertNotIn("c_ret_empty", disk1["conversations"])
        self.assertEqual(slot_naming.allocate_slot_title("/tmp/proj", disk1), "proj-#03")

        # Named tombstone returns False -> POOL_NO_SAVE -> must not overwrite or trigger save
        pool_slots.mutate_pool_locked(
            lambda p: None if slot_naming.commit_confirmed_conv_title(p, "c_ret_named", "proj-#99") else pool_slots.POOL_NO_SAVE,
            pool_file=pool_file, pool_lock_file=lock_file, load_fn=_load, save_fn=_save,
            pid_alive_fn=lambda _: True, action="test-tomb-named-noop",
        )
        self.assertEqual(len(saves), 1, "已有标题墓碑不得触发覆写落盘")
        self.assertEqual(_load()["retired"]["c_ret_named"]["conv_title"], "proj-#01")

    def test_apply_rename_result_to_state_transition_matrix_and_model_sync(self) -> None:
        st: Dict[str, Any] = {}
        # initial fail -> sets rename_error
        slot_naming.apply_rename_result_to_state(st, "", False, "rename boom", "")
        self.assertEqual((st["conv_title"], st["rename_ok"], st["rename_error"]), ("", False, "rename boom"))
        self.assertNotIn("rename_skipped_reason", st)

        # fail -> ok: clears rename_error
        slot_naming.apply_rename_result_to_state(st, "proj-#01", True, "", "")
        self.assertEqual((st["conv_title"], st["rename_ok"]), ("proj-#01", True))
        self.assertNotIn("rename_error", st)
        self.assertNotIn("rename_skipped_reason", st)

        # ok -> fail: clears conv_title and sets rename_error
        slot_naming.apply_rename_result_to_state(st, "", False, "err2", "")
        self.assertEqual((st["conv_title"], st["rename_ok"], st["rename_error"]), ("", False, "err2"))
        self.assertNotIn("rename_skipped_reason", st)

        # fail -> hidden: clears rename_error, sets rename_skipped_reason, keeps conv_title=""
        slot_naming.apply_rename_result_to_state(st, "", False, "", "window_hidden")
        self.assertEqual((st["conv_title"], st["rename_ok"], st["rename_skipped_reason"]), ("", False, "window_hidden"))
        self.assertNotIn("rename_error", st)

        # hidden -> ok: clears rename_skipped_reason
        slot_naming.apply_rename_result_to_state(st, "proj-#02", True, "", "", model_resp={"model_tier": "Neon", "model_readable": True})
        self.assertEqual((st["conv_title"], st["rename_ok"], st["model_tier"], st["model_readable"]), ("proj-#02", True, "Neon", True))
        self.assertNotIn("rename_skipped_reason", st)
        self.assertNotIn("rename_error", st)

        # model_resp with model_tier only defaults model_readable=True; unreadable clears model_tier
        slot_naming.apply_rename_result_to_state(st, "proj-#02", True, "", "", model_resp={"model_tier": "Pro"})
        self.assertEqual((st["model_tier"], st["model_readable"]), ("Pro", True))
        slot_naming.apply_rename_result_to_state(st, "proj-#02", True, "", "", model_resp={"model_readable": False})
        self.assertEqual((st["model_tier"], st["model_readable"]), ("", False))

        # record_rename_meta=False with all empty clears rename_ok
        slot_naming.apply_rename_result_to_state(st, "", False, "", "", record_rename_meta=False)
        self.assertNotIn("rename_ok", st)
        self.assertNotIn("rename_error", st)
        self.assertNotIn("rename_skipped_reason", st)

    # --- Dim 6: Pure leaf import, Bucket C reserved cap=8 & rank, release turns>0 -> retire, MCP conv_title ---
    def test_pure_leaf_import_bucket_c_release_upgrade_and_mcp_echo(self) -> None:
        p_leaf = subprocess.run(
            [sys.executable, "-c", "import sys, slot_naming; assert 'pool_slots' not in sys.modules and 'pool_refill' not in sys.modules; print('LEAF_OK')"],
            cwd=str(REPO_ROOT), capture_output=True, text=True,
        )
        self.assertEqual(p_leaf.returncode, 0, (p_leaf.stdout, p_leaf.stderr))
        self.assertIn("LEAF_OK", p_leaf.stdout)

        # Bucket C with unexpired reserved_until capped at 8 & never evicts Bucket A clean slots
        t0 = 30000.0
        mount = str(self.tmp / "proj")
        pool: Dict[str, Any] = {"conversations": {}, "retired": {}}
        for i in range(10):
            pool["conversations"][f"clean_{i:02d}"] = {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "turns": 0,
                "last_used_ts": t0 - 100 + i, "last_done": True, "last_outcome": "done",
                "reserved_until": 0.0, "slot_key": "", "slot_expires_at": 0.0, "conv_title": f"proj-#{i+1:02d}",
            }
        for i in range(12):
            pool["conversations"][f"used_{i:02d}"] = {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "turns": 2,
                "last_used_ts": t0 + 1000 + i, "last_done": True, "last_outcome": "done",
                "reserved_until": t0 + 3600.0 if i < 10 else 0.0,
                "slot_key": "", "slot_expires_at": 0.0, "conv_title": f"u-#{i+1:02d}",
            }
        pool_slots.prune_idle_pool_entries(pool, max_idle_per_mount=12, max_total_active=14, now=t0)
        rem_clean = [c for c in pool["conversations"] if c.startswith("clean_")]
        rem_used = [c for c in pool["conversations"] if c.startswith("used_")]
        self.assertEqual(len(rem_clean), 10, "Bucket A 干净空槽绝不可被桶 C 挤占淘汰")
        self.assertLessEqual(len(rem_used), 4)
        self.assertTrue(all(pool["conversations"][c]["reserved_until"] > t0 for c in rem_used))
        # Evicted named entries preserved in retired tombstones
        self.assertTrue(any(m.get("conv_title") for m in pool["retired"].values()))

        # Per-mount Bucket C cap=8 even when global cap is large
        pool2: Dict[str, Any] = {"conversations": {}, "retired": {}}
        for i in range(12):
            pool2["conversations"][f"u_{i:02d}"] = {
                "mount_dir": mount, "status": "idle", "busy_pid": 0, "turns": 1,
                "last_used_ts": t0 + i, "last_done": True, "last_outcome": "done",
                "reserved_until": t0 + 3600.0, "slot_key": "", "slot_expires_at": 0.0,
            }
        pool_slots.prune_idle_pool_entries(pool2, max_idle_per_mount=12, max_total_active=50, now=t0)
        self.assertEqual(len(pool2["conversations"]), pool_slots.DEFAULT_MAX_USED_IDLE_PER_MOUNT)

        # release_or_retire_slot upgrades healthy turns>0 release to retire
        p_rel: Dict[str, Any] = {
            "conversations": {
                "c_used": {"mount_dir": mount, "status": "idle", "busy_pid": 0, "turns": 1, "last_used_ts": t0, "last_done": True, "last_outcome": "done", "slot_key": "s:used", "slot_expires_at": t0 + 3600, "conv_title": "s:used"},
                "c_zero": {"mount_dir": mount, "status": "idle", "busy_pid": 0, "turns": 0, "last_used_ts": t0, "last_done": True, "last_outcome": "done", "slot_key": "s:zero", "slot_expires_at": t0 + 3600, "conv_title": "s:zero"},
            },
            "retired": {},
        }
        rc_u, resp_u, _ = pool_slots.release_or_retire_slot(p_rel, action="release", slot_key="s:used", now=t0)
        self.assertEqual((rc_u, resp_u["effective_action"], resp_u["reason"]), (0, "retired", "release_used_upgraded_to_retire"))
        self.assertEqual(p_rel["retired"]["c_used"]["conv_title"], "s:used")
        rc_z, resp_z, _ = pool_slots.release_or_retire_slot(p_rel, action="release", slot_key="s:zero", now=t0)
        self.assertEqual((rc_z, resp_z["effective_action"], resp_z["reason"]), (0, "released", "released_to_shared"))

        # MCP _lookup_confirmed_conv_title: meta first, read-only pool fallback, never unconfirmed
        orig_state = mcp_server.STATE_DIR
        try:
            mcp_server.STATE_DIR = self.tmp
            (self.tmp / "conv_pool.json").write_text(
                json.dumps({"conversations": {"c_pool": {"conv_title": "confirmed-pool"}}, "retired": {}}),
                encoding="utf-8",
            )
            self.assertEqual(mcp_server._lookup_confirmed_conv_title({"conv_title": "from-meta"}, "c_pool"), "from-meta")
            self.assertEqual(mcp_server._lookup_confirmed_conv_title({}, "c_pool"), "confirmed-pool")
            self.assertEqual(mcp_server._lookup_confirmed_conv_title({}, "c_missing"), "")
        finally:
            mcp_server.STATE_DIR = orig_state

    # --- Dim 7: Hard limits, Py3.9 AST BitOr, install.sh & ax_helper.swift source guardrails ---
    def test_structural_caps_py39_bitor_and_source_guardrails(self) -> None:
        line_caps = {
            "pool_slots.py": 600,
            "slot_naming.py": 600,
            "pool_refill.py": 600,
            "mcp_server.py": 598,
        }
        fn_cap_files = {"pool_slots.py", "slot_naming.py", "pool_refill.py"}
        no_ann_bitor_files = {"pool_slots.py", "slot_naming.py", "pool_refill.py", "mcp_server.py"}
        for fname in ("pool_slots.py", "slot_naming.py", "pool_refill.py", "mcp_server.py", "gemini-app-run"):
            path = REPO_ROOT / fname
            src = path.read_text(encoding="utf-8")
            if fname in line_caps:
                self.assertLessEqual(len(src.splitlines()), line_caps[fname], f"{fname} exceeds {line_caps[fname]}L")
            tree = ast.parse(src, filename=str(path))
            for node in ast.walk(tree):
                if fname in fn_cap_files and isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    fn_len = (node.end_lineno or node.lineno) - node.lineno + 1
                    self.assertLessEqual(fn_len, 80, f"{fname}:{node.name} = {fn_len}L > 80L")
                if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in ("isinstance", "issubclass") and len(node.args) >= 2:
                    for sub in ast.walk(node.args[1]):
                        self.assertFalse(isinstance(sub, ast.BitOr), f"Py3.9 runtime BitOr in {fname}:{node.lineno}")
                if fname in no_ann_bitor_files:
                    anns = []
                    if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                        if node.returns:
                            anns.append(node.returns)
                        for a in node.args.posonlyargs + node.args.args + node.args.kwonlyargs:
                            if a.annotation:
                                anns.append(a.annotation)
                    elif isinstance(node, ast.AnnAssign) and node.annotation:
                        anns.append(node.annotation)
                    for ann in anns:
                        for sub in ast.walk(ann):
                            self.assertFalse(isinstance(sub, ast.BitOr), f"Py3.9 annotation BitOr in {fname}:{getattr(ann, 'lineno', 0)}")

        # install.sh includes slot_naming.py & pool_refill.py
        inst_src = INSTALL_SH.read_text(encoding="utf-8")
        self.assertIn('"slot_naming.py"', inst_src)
        self.assertIn('"pool_refill.py"', inst_src)

        # ax_helper.swift source guardrails
        swift_src = HELPER_SRC.read_text(encoding="utf-8")
        swift_code = "\n".join(re.sub(r"//.*", "", ln) for ln in swift_src.splitlines())
        self.assertNotIn("kMaxReuseScanCandidates", swift_code)
        self.assertIn("func selectReusableMountedConversation(", swift_code)
        self.assertIn("conversationMatchesMountDir", swift_code)
        self.assertIn("conversationBodyHasMountPath", swift_code)
        disp_start = swift_code.index('if cmd == "dispatch" {')
        disp_end = swift_code.index("func toolConfirmationName(", disp_start)
        disp_block = swift_code[disp_start:disp_end]
        self.assertIn("effectivePreferred.isEmpty", disp_block)
        # new_menu runs selectModelIfNeeded BEFORE ensureRestored() after connectFolderViaMenu succeeds
        nm_start = disp_block.index("} else if allowFolderMenu {")
        nm_end = disp_block.index("} else {", nm_start + 20)
        nm_block = disp_block[nm_start:nm_end]
        idx_conn = nm_block.index("connectFolderViaMenu(")
        idx_model = nm_block.index("selectModelIfNeeded(", idx_conn)
        idx_send = nm_block.index("inputAndSendPromptBackground(", idx_model)
        self.assertLess(idx_conn, idx_model)
        self.assertLess(idx_model, idx_send)
        self.assertIn("dispatchMode: out.dispatch_mode", swift_code)


if __name__ == "__main__":
    unittest.main()
