#!/usr/bin/env python3
"""Background clean-slot pool refiller with per-mount atomic cooldown, single-instance flock, and priority yielding."""

from __future__ import annotations

import contextlib
import dataclasses
import fcntl
import hashlib
import json
import math
import os
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Callable, Dict, Optional, Tuple

import pool_slots
import slot_naming

DEFAULT_REFILL_LOW_WATERMARK = 3
DEFAULT_REFILL_TARGET_IDLE = 10
DEFAULT_REFILL_COOLDOWN_SEC = 300.0
DEFAULT_REFILL_MAX_CONSEC_FAILS = 2
REFILL_LOG_MAX_BYTES = 256 * 1024
DEFAULT_YIELD_POLL_SEC = 0.2
DEFAULT_YIELD_MAX_WAIT_SEC = 15.0


@dataclasses.dataclass(frozen=True)
class RefillConfig:
    enabled: bool
    low_watermark: int
    target_idle: int
    cooldown_sec: float
    max_consec_fails: int


def _parse_int_env(name: str, default: int, *, allow_zero: bool = False, min_val: int = 1) -> int:
    raw = os.environ.get(name, "").strip()
    if raw:
        with contextlib.suppress(ValueError):
            val = int(raw)
            if (allow_zero and val == 0) or val >= min_val:
                return val
            if allow_zero and val < 0:
                return 0
    return default


def _parse_float_env(name: str, default: float, *, min_val: float = 0.0) -> float:
    raw = os.environ.get(name, "").strip()
    if raw:
        with contextlib.suppress(ValueError):
            val = float(raw)
            if math.isfinite(val) and val >= min_val:
                return val
    return default


def resolve_refill_config(max_idle_per_mount: int) -> RefillConfig:
    """解析后台补槽配置并双保险钳位至 max_idle_per_mount。"""
    auto_enabled = os.environ.get("GEMINI_APP_RUN_AUTO_REFILL", "").strip().lower() not in ("0", "false", "off", "no")
    raw_low = _parse_int_env("GEMINI_APP_RUN_REFILL_LOW_WATERMARK", DEFAULT_REFILL_LOW_WATERMARK, allow_zero=True, min_val=1)
    raw_target = _parse_int_env("GEMINI_APP_RUN_REFILL_TARGET_IDLE", DEFAULT_REFILL_TARGET_IDLE, allow_zero=False, min_val=1)
    cap = max(1, int(max_idle_per_mount))
    effective_target = min(max(raw_target, raw_low), cap)
    effective_low = min(raw_low, effective_target)
    cooldown_sec = _parse_float_env("GEMINI_APP_RUN_REFILL_COOLDOWN_SEC", DEFAULT_REFILL_COOLDOWN_SEC, min_val=0.0)
    max_fails = _parse_int_env("GEMINI_APP_RUN_REFILL_MAX_CONSEC_FAILS", DEFAULT_REFILL_MAX_CONSEC_FAILS, min_val=1)
    return RefillConfig(
        enabled=bool(auto_enabled and effective_low > 0), low_watermark=effective_low,
        target_idle=effective_target, cooldown_sec=cooldown_sec, max_consec_fails=max_fails,
    )


def mount_hash(mount_canon: str) -> str:
    return hashlib.sha256(mount_canon.encode("utf-8")).hexdigest()[:16]


def _ensure_private_dir(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    with contextlib.suppress(OSError):
        os.chmod(path, 0o700)


def refill_state_path(state_dir: Path, mount_canon: str) -> Path:
    return state_dir / "refill_state" / f"refill-{mount_hash(mount_canon)}.json"


def refill_lock_path(state_dir: Path, mount_canon: str) -> Path:
    return state_dir / "refill_locks" / f"refill-{mount_hash(mount_canon)}.lock"


def refill_log_path(state_dir: Path, mount_canon: str) -> Path:
    return state_dir / "refill_logs" / f"refill-{mount_hash(mount_canon)}.log"


def load_refill_state(state_path: Path) -> Dict[str, Any]:
    if not state_path.is_file():
        return {}
    with contextlib.suppress(Exception):
        data = json.loads(state_path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            return data
    return {}


def save_refill_state(
    state_path: Path,
    data: Dict[str, Any],
    *,
    replace_fn: Callable[[Any, Any], Any] = os.replace,
) -> None:
    """0o600 原子写分目录冷却状态，任意 BaseException 均清理临时文件。"""
    _ensure_private_dir(state_path.parent)
    tmp_path = state_path.parent / f".{state_path.name}.{os.getpid()}.{threading.get_ident()}.{uuid.uuid4().hex[:8]}.tmp"
    payload = json.dumps(data, ensure_ascii=False, indent=2).encode("utf-8")
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as f:
            fd = -1
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())
        replace_fn(str(tmp_path), str(state_path))
    except BaseException:
        with contextlib.suppress(OSError):
            if fd >= 0:
                os.close(fd)
        with contextlib.suppress(OSError):
            os.unlink(str(tmp_path))
        raise


def is_in_cooldown(state_path: Path, now: Optional[float] = None) -> bool:
    ts = time.time() if now is None else now
    st = load_refill_state(state_path)
    return pool_slots._safe_float(st.get("cooldown_until")) > ts


def record_refill_cooldown(
    state_path: Path,
    cooldown_sec: float,
    reason: str,
    consec_fails: int,
    now: Optional[float] = None,
) -> Dict[str, Any]:
    ts = time.time() if now is None else now
    payload = {
        "cooldown_until": ts + max(0.0, float(cooldown_sec)),
        "last_reason": str(reason or ""),
        "consec_fails": int(consec_fails),
        "updated_ts": ts,
    }
    save_refill_state(state_path, payload)
    return payload


def clear_refill_failures(state_path: Path, now: Optional[float] = None) -> Dict[str, Any]:
    ts = time.time() if now is None else now
    payload = {"cooldown_until": 0.0, "last_reason": "ok", "consec_fails": 0, "updated_ts": ts}
    save_refill_state(state_path, payload)
    return payload


def is_refill_lock_busy(lock_path: Path) -> bool:
    """父进程纯探测单实例锁：拿锁成功即刻解锁并关闭 FD，绝不带锁 Popen。"""
    _ensure_private_dir(lock_path.parent)
    with open(lock_path, "a+", encoding="utf-8") as lf:
        try:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        with contextlib.suppress(OSError):
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
    return False


def _call_count(count_fn: Callable[..., Dict[str, int]], pool: Dict[str, Any], mount_canon: str, now: Optional[float]) -> Dict[str, int]:
    try:
        return count_fn(pool, mount_canon, now=now)
    except TypeError:
        return count_fn(pool, mount_canon)


def _count_clean_reserved_global(pool: Dict[str, Any], ts: float) -> int:
    convs = pool.get("conversations") if isinstance(pool.get("conversations"), dict) else {}
    total = 0
    for e in convs.values():
        if not isinstance(e, dict):
            continue
        if e.get("status") == "busy":
            continue
        if pool_slots._is_active_dedicated(e, ts):
            continue
        if pool_slots._safe_int(e.get("turns")) == 0 and pool_slots._safe_float(e.get("reserved_until")) > ts:
            total += 1
    return total


def can_refill_clean_slot(
    pool: Dict[str, Any], mount_canon: str, cfg: RefillConfig, max_idle_per_mount: int, max_total_active: int,
    *, check_low_watermark: bool, count_fn: Callable[..., Dict[str, int]], now: Optional[float] = None,
) -> bool:
    """共用准入谓词：同时校验单目录干净空槽阈值与全局非桶 C 总数（保护态 + 活跃专属 + 干净空槽）< max_total_active。"""
    ts = time.time() if now is None else now
    cap = max(1, int(max_idle_per_mount))
    eff_target = min(max(0, int(cfg.target_idle)), cap)
    eff_low = min(max(0, int(cfg.low_watermark)), eff_target)
    threshold = eff_low if check_low_watermark else eff_target
    if threshold <= 0:
        return False
    m_counts = _call_count(count_fn, pool, mount_canon, ts)
    if int(m_counts.get("shared_idle", 0)) >= threshold:
        return False
    g_counts = _call_count(count_fn, pool, "", ts)
    non_bucket_c = (
        int(g_counts.get("busy", 0)) + int(g_counts.get("salvage", 0))
        + int(g_counts.get("dedicated_idle", 0)) + int(g_counts.get("shared_idle", 0))
        + _count_clean_reserved_global(pool, ts)
    )
    return non_bucket_c < int(max_total_active)


def _open_refill_log(log_path: Path) -> Optional[Any]:
    try:
        _ensure_private_dir(log_path.parent)
        if log_path.is_file() and log_path.stat().st_size > REFILL_LOG_MAX_BYTES:
            with contextlib.suppress(OSError):
                os.truncate(str(log_path), 0)
        fd = os.open(str(log_path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.fchmod(fd, 0o600)
            return os.fdopen(fd, "a", encoding="utf-8")
        except BaseException:
            with contextlib.suppress(OSError):
                os.close(fd)
            raise
    except OSError:
        return None


def _reap_bg_proc(proc: Any) -> None:
    with contextlib.suppress(Exception):
        proc.wait()


def maybe_spawn_background_refill(
    state_dir: Path, cli_bin: Path, mount_canon: str, pool: Dict[str, Any],
    *, allow_folder_menu: bool, max_idle_per_mount: int, max_total_active: int,
    count_fn: Callable[..., Dict[str, int]], now: Optional[float] = None,
    env: Optional[Dict[str, str]] = None, popen_fn: Callable[..., Any] = subprocess.Popen,
) -> bool:
    """派发成功后按低水位、冷却与单实例锁条件异步拉起后台补槽子进程。"""
    if not allow_folder_menu or not mount_canon:
        return False
    cfg = resolve_refill_config(max_idle_per_mount)
    if not cfg.enabled or not can_refill_clean_slot(
        pool, mount_canon, cfg, max_idle_per_mount, max_total_active,
        check_low_watermark=True, count_fn=count_fn, now=now,
    ):
        return False
    if is_in_cooldown(refill_state_path(state_dir, mount_canon), now=now):
        return False
    if is_refill_lock_busy(refill_lock_path(state_dir, mount_canon)):
        return False

    log_fh = _open_refill_log(refill_log_path(state_dir, mount_canon))
    out_dest = log_fh if log_fh is not None else subprocess.DEVNULL
    cmd = [sys.executable, str(cli_bin), "refill-pool", "--dir", mount_canon, "--target", str(cfg.target_idle)]
    try:
        proc = popen_fn(
            cmd, stdin=subprocess.DEVNULL, stdout=out_dest, stderr=out_dest,
            close_fds=True, start_new_session=True, env=env,
        )
    except OSError:
        return False
    finally:
        if log_fh is not None:
            with contextlib.suppress(OSError):
                log_fh.close()
    if hasattr(proc, "wait"):
        threading.Thread(target=_reap_bg_proc, args=(proc,), daemon=True).start()
    return True


def _wait_for_higher_priority_yield(
    has_higher_priority_waiting_fn: Callable[[], bool],
    sleep_fn: Callable[[float], None],
    now_fn: Callable[[], float],
    *,
    poll_sec: float = DEFAULT_YIELD_POLL_SEC,
    max_wait_sec: float = DEFAULT_YIELD_MAX_WAIT_SEC,
) -> bool:
    deadline = now_fn() + max(0.0, float(max_wait_sec))
    while has_higher_priority_waiting_fn():
        if now_fn() >= deadline:
            return False
        sleep_fn(poll_sec)
    return True


def _register_and_name_slot(
    cid: str,
    actual_mount: str,
    *,
    mutate_pool_fn: Callable[..., Any],
    reap_fn: Callable[[Dict[str, Any]], bool],
    rename_fn: Callable[[str, str], Tuple[bool, str, str]],
    log_fn: Callable[[str], None],
    now_fn: Callable[[], float],
) -> None:
    mount_canon = pool_slots.canonical_mount_dir(actual_mount) or actual_mount
    title_box: list[str] = []

    def _reg(p: Dict[str, Any]) -> None:
        reap_fn(p)
        p["retired"].pop(cid, None)
        p["conversations"][cid] = {
            "mount_dir": mount_canon,
            "status": "idle",
            "busy_pid": 0,
            "task_id": "",
            "turns": 0,
            "last_used_ts": now_fn(),
            "last_done": True,
            "last_outcome": "done",
            "conv_title": "",
            "slot_key": "",
            "slot_bound_ts": 0.0,
            "slot_expires_at": 0.0,
        }
        title_box.append(slot_naming.allocate_slot_title(mount_canon, p))

    mutate_pool_fn(_reg, action="refill-pool-register")
    target_title = title_box[0] if title_box else ""
    if not target_title:
        return
    r_ok, r_err, skipped = rename_fn(cid, target_title)
    if r_ok:
        mutate_pool_fn(
            lambda p: None if slot_naming.commit_confirmed_conv_title(p, cid, target_title) else pool_slots.POOL_NO_SAVE,
            action="refill-pool-title",
        )
    elif skipped:
        log_fn(f"[refill-pool] 槽位 {cid} 改名已跳过（{skipped}），保留空标题待可见时懒补命。")
    else:
        log_fn(f"[refill-pool] 警告：槽位 {cid} 命名失败（{r_err}），不影响空槽入池。")


def _create_one_slot_under_lock(
    mount_canon: str,
    *,
    prepare_slot_fn: Callable[[str], Tuple[int, Dict[str, Any]]],
    wait_idle_fn: Callable[[str], bool],
    mutate_pool_fn: Callable[..., Any],
    reap_fn: Callable[[Dict[str, Any]], bool],
    rename_fn: Callable[[str, str], Tuple[bool, str, str]],
    log_fn: Callable[[str], None],
    now_fn: Callable[[], float],
) -> Tuple[str, int, str]:
    code, data = prepare_slot_fn(mount_canon)
    is_fatal = code in (10, 11) or data.get("folder_mode") == "unconnected" or bool(data.get("ax_ipc_degraded"))
    if is_fatal:
        reason = "unconnected" if data.get("folder_mode") == "unconnected" else ("ax_ipc_degraded" if data.get("ax_ipc_degraded") else f"code_{code}")
        return "fatal", (code if code in (10, 11) else 13), reason
    if code == 0 and data.get("ok"):
        cid = str(data.get("conv_id") or "")
        actual_mount = str(data.get("mount_dir") or mount_canon)
        if cid and data.get("slot_idle_ready") is False:
            wait_idle_fn(cid)
        if cid:
            _register_and_name_slot(
                cid,
                actual_mount,
                mutate_pool_fn=mutate_pool_fn,
                reap_fn=reap_fn,
                rename_fn=rename_fn,
                log_fn=log_fn,
                now_fn=now_fn,
            )
            return "ok", 0, cid
    return "fail", (code or 13), str(data.get("error") or f"code_{code}")


def _read_reaped_pool(mutate_pool_fn: Callable[..., Any], reap_fn: Callable[[Dict[str, Any]], bool]) -> Dict[str, Any]:
    snap_box: list[Dict[str, Any]] = []

    def _read_reap(p: Dict[str, Any]) -> Any:
        changed = reap_fn(p)
        snap_box.append(p)
        return None if changed else pool_slots.POOL_NO_SAVE

    mutate_pool_fn(_read_reap, action="refill-pool-check")
    return snap_box[0] if snap_box else {"conversations": {}, "retired": {}}


def _check_should_stop(
    *, st_path: Path, mount_canon: str, cfg: RefillConfig,
    max_idle_per_mount: int, max_total_active: int,
    mutate_pool_fn: Callable[..., Any], reap_fn: Callable[[Dict[str, Any]], bool],
    count_fn: Callable[..., Dict[str, int]], is_gemini_running_fn: Callable[[], bool],
    log_fn: Callable[[str], None], now_fn: Callable[[], float], consec_fails: int,
) -> bool:
    """锁前与持 dispatch.lock 后共用二次校验：未运行写冷却；已达目标清失败计数；全局满载写冷却。"""
    if not is_gemini_running_fn():
        record_refill_cooldown(st_path, cfg.cooldown_sec, "gemini_not_running", consec_fails, now=now_fn())
        log_fn("[refill-pool] Gemini.app 未运行，停止补槽并写入冷却（不强拉起）。")
        return True
    ts = now_fn()
    pool_now = _read_reaped_pool(mutate_pool_fn, reap_fn)
    if can_refill_clean_slot(
        pool_now, mount_canon, cfg, max_idle_per_mount, max_total_active,
        check_low_watermark=False, count_fn=count_fn, now=ts,
    ):
        return False
    eff_target = min(max(0, int(cfg.target_idle)), max(1, int(max_idle_per_mount)))
    shared_idle = int(_call_count(count_fn, pool_now, mount_canon, ts).get("shared_idle", 0))
    if eff_target <= 0 or shared_idle >= eff_target:
        clear_refill_failures(st_path, now=ts)
    else:
        record_refill_cooldown(st_path, cfg.cooldown_sec, "global_active_full", consec_fails, now=ts)
        log_fn("[refill-pool] 全局活跃槽位已满，停止补槽并写入冷却。")
    return True


def _run_refill_iterations(
    *, state_dir: Path, st_path: Path, mount_canon: str, cfg: RefillConfig,
    max_idle_per_mount: int, max_total_active: int,
    mutate_pool_fn: Callable[..., Any], reap_fn: Callable[[Dict[str, Any]], bool],
    count_fn: Callable[..., Dict[str, int]], is_gemini_running_fn: Callable[[], bool],
    has_higher_priority_waiting_fn: Callable[[], bool], fair_lock_fn: Callable[..., Any],
    bg_priority: int, prepare_slot_fn: Callable[[str], Tuple[int, Dict[str, Any]]],
    wait_idle_fn: Callable[[str], bool], rename_fn: Callable[[str, str], Tuple[bool, str, str]],
    log_fn: Callable[[str], None], yield_poll_sec: float, yield_max_wait_sec: float,
    sleep_fn: Callable[[float], None], now_fn: Callable[[], float],
) -> int:
    consec_fails = 0
    max_iters = max(1, cfg.target_idle + cfg.max_consec_fails + 2)
    stop_kw = dict(
        st_path=st_path, mount_canon=mount_canon, cfg=cfg, max_idle_per_mount=max_idle_per_mount,
        max_total_active=max_total_active, mutate_pool_fn=mutate_pool_fn, reap_fn=reap_fn,
        count_fn=count_fn, is_gemini_running_fn=is_gemini_running_fn, log_fn=log_fn, now_fn=now_fn,
    )
    for _ in range(max_iters):
        if not state_dir.exists() or _check_should_stop(consec_fails=consec_fails, **stop_kw):
            return 0
        if not _wait_for_higher_priority_yield(
            has_higher_priority_waiting_fn, sleep_fn, now_fn,
            poll_sec=yield_poll_sec, max_wait_sec=yield_max_wait_sec,
        ):
            log_fn("[refill-pool] 高优先级请求持续排队，主动让路退出。")
            return 0
        with fair_lock_fn("refill-pool", bg_priority) as locked:
            if not locked or not state_dir.exists() or _check_should_stop(consec_fails=consec_fails, **stop_kw):
                return 0
            status, rc, detail = _create_one_slot_under_lock(
                mount_canon, prepare_slot_fn=prepare_slot_fn, wait_idle_fn=wait_idle_fn,
                mutate_pool_fn=mutate_pool_fn, reap_fn=reap_fn, rename_fn=rename_fn,
                log_fn=log_fn, now_fn=now_fn,
            )
        if status == "ok":
            consec_fails = 0
            log_fn(f"[refill-pool] 补槽成功：{detail} ({mount_canon})")
            continue
        consec_fails += 1
        if status == "fatal" or consec_fails >= cfg.max_consec_fails:
            record_refill_cooldown(st_path, cfg.cooldown_sec, detail, consec_fails, now=now_fn())
            log_fn(f"[refill-pool] 补槽中止并写入冷却：{detail}（连续失败 {consec_fails} 次）。")
            return rc
    return 0


def _resolve_refill_mount(
    state_dir: Path, mount_canon: str, cfg: RefillConfig,
    resolve_mount_fn: Callable[[str], Tuple[int, Dict[str, Any]]],
    log_fn: Callable[[str], None], now_fn: Callable[[], float],
) -> Tuple[str, int]:
    """将待补槽目录经 resolve-mount 归一化到已连接父目录；未连接写冷却退 13，失败按原码退出。"""
    res_code, res_data = resolve_mount_fn(mount_canon)
    data = res_data if isinstance(res_data, dict) else {}
    if res_code != 0 or not data.get("ok"):
        rc = res_code if res_code != 0 else 13
        if res_code in (10, 11) or data.get("folder_mode") == "unconnected" or bool(data.get("ax_ipc_degraded")):
            record_refill_cooldown(refill_state_path(state_dir, mount_canon), cfg.cooldown_sec, f"resolve_mount_{rc}", 1, now=now_fn())
        log_fn(f"[refill-pool] 解析挂载目录失败（code={rc}）：{data.get('error') or mount_canon}")
        return "", rc
    mode, resolved = str(data.get("folder_mode") or ""), str(data.get("mount_dir") or "")
    if mode in ("exact", "parent") and resolved:
        return pool_slots.canonical_mount_dir(resolved) or mount_canon, 0
    record_refill_cooldown(refill_state_path(state_dir, mount_canon), cfg.cooldown_sec, "unconnected", 1, now=now_fn())
    log_fn(f"[refill-pool] 目录未连接（{mount_canon}），停止补槽并写入冷却。")
    return "", 13


def run_refill_loop(
    *, state_dir: Path, mount_canon: str, target_idle: Optional[int], force: bool,
    max_idle_per_mount: int, max_total_active: int,
    mutate_pool_fn: Callable[..., Any], reap_fn: Callable[[Dict[str, Any]], bool],
    count_fn: Callable[..., Dict[str, int]], is_gemini_running_fn: Callable[[], bool],
    has_higher_priority_waiting_fn: Callable[[], bool], fair_lock_fn: Callable[..., Any],
    bg_priority: int, prepare_slot_fn: Callable[[str], Tuple[int, Dict[str, Any]]],
    wait_idle_fn: Callable[[str], bool], rename_fn: Callable[[str, str], Tuple[bool, str, str]],
    log_fn: Callable[[str], None],
    resolve_mount_fn: Optional[Callable[[str], Tuple[int, Dict[str, Any]]]] = None,
    yield_poll_sec: float = DEFAULT_YIELD_POLL_SEC, yield_max_wait_sec: float = DEFAULT_YIELD_MAX_WAIT_SEC,
    sleep_fn: Callable[[float], None] = time.sleep, now_fn: Callable[[], float] = time.time,
) -> int:
    """单实例后台补槽主循环：每建 1 槽即放 dispatch.lock 并检高优让路，遇致命错误或连续失败立即写冷却停机。"""
    cfg = resolve_refill_config(max_idle_per_mount)
    if target_idle is not None and int(target_idle) > 0:
        eff_target = min(int(target_idle), max(1, int(max_idle_per_mount)))
        cfg = dataclasses.replace(cfg, target_idle=eff_target, low_watermark=min(cfg.low_watermark, eff_target))
    if resolve_mount_fn is not None:
        mount_canon, res_rc = _resolve_refill_mount(state_dir, mount_canon, cfg, resolve_mount_fn, log_fn, now_fn)
        if res_rc != 0:
            return res_rc
    st_path = refill_state_path(state_dir, mount_canon)
    if not force and is_in_cooldown(st_path, now=now_fn()):
        log_fn(f"[refill-pool] {mount_canon} 处于冷却期，跳过补槽。")
        return 0
    lk_path = refill_lock_path(state_dir, mount_canon)
    _ensure_private_dir(lk_path.parent)
    with open(lk_path, "a+", encoding="utf-8") as lf:
        try:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0
        try:
            lf.seek(0)
            lf.truncate()
            lf.write(f"{os.getpid()}\n")
            lf.flush()
            return _run_refill_iterations(
                state_dir=state_dir, st_path=st_path, mount_canon=mount_canon, cfg=cfg,
                max_idle_per_mount=max_idle_per_mount, max_total_active=max_total_active,
                mutate_pool_fn=mutate_pool_fn, reap_fn=reap_fn, count_fn=count_fn,
                is_gemini_running_fn=is_gemini_running_fn, has_higher_priority_waiting_fn=has_higher_priority_waiting_fn,
                fair_lock_fn=fair_lock_fn, bg_priority=bg_priority, prepare_slot_fn=prepare_slot_fn,
                wait_idle_fn=wait_idle_fn, rename_fn=rename_fn, log_fn=log_fn,
                yield_poll_sec=yield_poll_sec, yield_max_wait_sec=yield_max_wait_sec,
                sleep_fn=sleep_fn, now_fn=now_fn,
            )
        finally:
            with contextlib.suppress(OSError):
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
