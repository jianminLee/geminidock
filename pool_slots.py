#!/usr/bin/env python3
"""Session-dedicated conversation slot manager, turn-cap settlement, and atomic pool.lock engine."""

from __future__ import annotations

import contextlib, copy, dataclasses, fcntl, json, math, os, re, stat, threading, time, unicodedata, uuid
from pathlib import Path
from typing import Any, Callable, Iterable

DEFAULT_MAX_TURNS_PER_CONV = 12
DEFAULT_MAX_IDLE_PER_MOUNT = 3
MIN_IDLE_PER_MOUNT = 1
DEFAULT_MAX_DEDICATED_IDLE_PER_MOUNT = 16
MAX_TOTAL_ACTIVE_CONVS = 50
MAX_RETIRED_TOMBSTONES = 200
RETIRED_MOUNT_FLOOR_MAX = 30
DEFAULT_SLOT_TTL_SEC = 86400.0
DEFAULT_SALVAGE_WINDOW_SEC = 1800.0
FOLLOWUP_GRACE_TURNS = 2
EXIT_CODE_CONV_UNHEALTHY = 18

_SLOT_KEY_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$")
_CONV_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$")

# 共享哨兵与重入状态，供 gemini-app-run 以对象别名绑定确保单测 patch 与信号重入一致
POOL_NO_SAVE = object()
LOCK_DEPTH: dict[str, int] = {"pool": 0}
DEFERRED_RELEASES: list[tuple[str, int, bool | None, str]] = []

class SlotBusyConflictError(RuntimeError):
    def __init__(self, slot_key: str, conv_id: str, busy_pid: int) -> None:
        super().__init__(f"slot_key {slot_key!r} 已被活跃会话 {conv_id} (PID {busy_pid}) 占用")
        self.slot_key, self.conv_id, self.busy_pid = slot_key, conv_id, busy_pid

class SlotMountConflictError(RuntimeError):
    def __init__(self, slot_key: str, conv_id: str, existing_mount: str, requested_mount: str) -> None:
        super().__init__(f"slot_key {slot_key!r} 已绑定至其他挂载目录 {existing_mount}（请求目录 {requested_mount}）")
        self.slot_key, self.conv_id, self.existing_mount, self.requested_mount = slot_key, conv_id, existing_mount, requested_mount

@dataclasses.dataclass
class SelectionDecision:
    preferred: list[str]
    excluded: list[str]
    slot_state: str  # "ok" | "slot_busy" | "mount_conflict" | "empty"
    bound_conv_id: str = ""
    busy_pid: int = 0
    mutated: bool = False
    diag: dict[str, Any] = dataclasses.field(default_factory=dict)

def _safe_int(val: Any, default: int = 0) -> int:
    try:
        return default if (isinstance(val, bool) or val is None) else int(val)
    except (TypeError, ValueError):
        return default

def _safe_float(val: Any, default: float = 0.0) -> float:
    try:
        f = default if (isinstance(val, bool) or val is None) else float(val)
        return f if math.isfinite(f) else default
    except (TypeError, ValueError):
        return default

def _default_pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False

def _env_num(name: str, default: Any, cast: Callable[[str], Any], min_val: float, *, allow_zero: bool = False, clamp: bool = False) -> Any:
    raw = os.environ.get(name, "").strip()
    if raw:
        with contextlib.suppress(ValueError):
            v = cast(raw)
            if not (isinstance(v, float) and not math.isfinite(v)):
                return max(min_val, v) if clamp else (v if ((allow_zero and v == 0) or v >= min_val) else default)
    return default

def get_max_turns_per_conv() -> int: return int(_env_num("GEMINI_APP_RUN_MAX_TURNS_PER_CONV", DEFAULT_MAX_TURNS_PER_CONV, int, 1, allow_zero=True))
def get_max_idle_per_mount() -> int: return int(_env_num("GEMINI_APP_RUN_MAX_IDLE_PER_MOUNT", DEFAULT_MAX_IDLE_PER_MOUNT, int, MIN_IDLE_PER_MOUNT, clamp=True))
def get_max_dedicated_idle_per_mount() -> int: return int(_env_num("GEMINI_APP_RUN_MAX_DEDICATED_IDLE_PER_MOUNT", DEFAULT_MAX_DEDICATED_IDLE_PER_MOUNT, int, 1))
def get_slot_ttl_sec() -> float: return float(_env_num("GEMINI_APP_RUN_SLOT_TTL_SEC", DEFAULT_SLOT_TTL_SEC, float, 0.1))
def get_salvage_window_sec() -> float: return float(_env_num("GEMINI_APP_RUN_SALVAGE_WINDOW_SEC", DEFAULT_SALVAGE_WINDOW_SEC, float, 0.1))
def effective_thresholds() -> dict[str, Any]: return {"max_turns_per_conv": get_max_turns_per_conv(), "max_dedicated_idle_per_mount": get_max_dedicated_idle_per_mount(), "slot_ttl_sec": get_slot_ttl_sec(), "salvage_window_sec": get_salvage_window_sec()}
def canonical_mount_dir(path: str | Path | None) -> str: return unicodedata.normalize("NFC", os.path.realpath(str(path))) if path else ""

def validate_slot_key(raw: Any) -> str:
    if raw is None:
        return ""
    if not isinstance(raw, str):
        raise ValueError("slot_key 必须为字符串")
    if not raw or raw != raw.strip() or ".." in raw or not _SLOT_KEY_RE.match(raw):
        raise ValueError(f"非法 slot_key：{raw!r}（须字母/数字开头，仅含 ._:@/-，长 1..128，不含 .. 或空白）")
    return raw

def validate_conv_id(raw: Any) -> str:
    if not isinstance(raw, str) or not raw or not _CONV_ID_RE.match(raw):
        raise ValueError(f"非法 conv_id：{raw!r}（须字母/数字开头，仅含 ._:-，长 1..256）")
    return raw

def validate_release_args(action: Any, slot_key: Any = None, conv_id: Any = None) -> tuple[str, str, str]:
    act = "release" if action is None else action
    if not isinstance(act, str) or act not in ("release", "retire"):
        raise ValueError(f"非法 action：{action!r}（仅支持 release 或 retire）")
    sk = "" if slot_key is None else validate_slot_key(slot_key)
    cid = "" if conv_id is None else validate_conv_id(conv_id)
    if not sk and not cid:
        raise ValueError("slot_key 与 conv_id 至少须指定其一")
    return act, sk, cid

def ensure_pool_shape(pool: Any) -> dict[str, Any]:
    if not isinstance(pool, dict):
        return {"conversations": {}, "retired": {}}
    pool["conversations"] = pool["conversations"] if isinstance(pool.get("conversations"), dict) else {}
    pool["retired"] = pool["retired"] if isinstance(pool.get("retired"), dict) else {}
    return pool

def load_pool_unlocked(pool_file: Path) -> dict[str, Any]:
    if pool_file.exists():
        with contextlib.suppress(Exception):
            data = json.loads(pool_file.read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("conversations"), dict):
                return ensure_pool_shape(data)
    return {"conversations": {}, "retired": {}}

def atomic_write_pool_json(pool_file: Path, pool: dict[str, Any], *, replace_fn: Callable[[Any, Any], Any] = os.replace) -> None:
    """原子落盘 conv_pool.json，保留原文件 st_mode 并在任意 BaseException 下清理临时文件。"""
    pool_file.parent.mkdir(parents=True, exist_ok=True)
    orig_mode = 0o600
    with contextlib.suppress(OSError):
        orig_mode = stat.S_IMODE(os.stat(pool_file).st_mode)
    tmp_path = pool_file.parent / f".{pool_file.name}.{os.getpid()}.{threading.get_ident()}.{uuid.uuid4().hex[:8]}.tmp"
    payload = json.dumps(ensure_pool_shape(pool), ensure_ascii=False, indent=2).encode("utf-8")
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(fd, orig_mode)
        with os.fdopen(fd, "wb") as f:
            fd = -1
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())
        replace_fn(str(tmp_path), str(pool_file))
    except BaseException:
        with contextlib.suppress(OSError):
            if fd >= 0:
                os.close(fd)
        with contextlib.suppress(OSError):
            os.unlink(str(tmp_path))
        raise

def save_pool_unlocked(pool_file: Path, pool: dict[str, Any], *, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, replace_fn: Callable[[Any, Any], Any] = os.replace, max_idle_per_mount: int | None = None, max_dedicated_idle_per_mount: int | None = None, now: float | None = None) -> None:
    ensure_pool_shape(pool)
    prune_idle_pool_entries(pool, max_idle_per_mount=max_idle_per_mount, max_dedicated_idle_per_mount=max_dedicated_idle_per_mount, now=now, pid_alive_fn=pid_alive_fn)
    atomic_write_pool_json(pool_file, pool, replace_fn=replace_fn)

def _flush_deferred(load_fn: Callable[[], dict[str, Any]], save_fn: Callable[[dict[str, Any]], None], reserve_sec_fn: Callable[[], float] | None) -> None:
    pending = list(DEFERRED_RELEASES)
    DEFERRED_RELEASES.clear()
    with contextlib.suppress(Exception):
        p_def, rsec = ensure_pool_shape(load_fn()), (reserve_sec_fn() if reserve_sec_fn is not None else 0.0)
        if any(apply_release_to_pool(p_def, c, p, last_done=d, last_outcome=o, reserve_sec=rsec) for c, p, d, o in pending):
            save_fn(p_def)

def mutate_pool_locked(fn: Callable[[dict[str, Any]], Any], *, pool_file: Path, pool_lock_file: Path, load_fn: Callable[[], dict[str, Any]] | None = None, save_fn: Callable[[dict[str, Any]], None] | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, record_lock_hold_fn: Callable[..., None] | None = None, reserve_sec_fn: Callable[[], float] | None = None, action: str = "pool-mutate") -> Any:
    """在独立 pool.lock 互斥下执行读-改-写，支持同进程重入与信号延迟释放刷盘。"""
    _load = load_fn or (lambda: load_pool_unlocked(pool_file))
    _save = save_fn or (lambda p: save_pool_unlocked(pool_file, p, pid_alive_fn=pid_alive_fn))

    def _run_once() -> Any:
        pool = ensure_pool_shape(_load())
        res = fn(pool)
        if res is not POOL_NO_SAVE:
            _save(pool)
        return res

    if LOCK_DEPTH["pool"] > 0:
        LOCK_DEPTH["pool"] += 1
        try:
            return _run_once()
        finally:
            LOCK_DEPTH["pool"] = max(0, LOCK_DEPTH["pool"] - 1)
    pool_lock_file.parent.mkdir(parents=True, exist_ok=True)
    t_wait = time.time()
    with open(pool_lock_file, "a+") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        t_acq = time.time()
        LOCK_DEPTH["pool"] += 1
        try:
            return _run_once()
        finally:
            if LOCK_DEPTH["pool"] == 1 and DEFERRED_RELEASES:
                _flush_deferred(_load, _save, reserve_sec_fn)
            LOCK_DEPTH["pool"] = max(0, LOCK_DEPTH["pool"] - 1)
            with contextlib.suppress(OSError):
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            if record_lock_hold_fn is not None:
                record_lock_hold_fn(action="pool-lock-wait", priority=0, wait_sec=max(0.0, t_acq - t_wait), hold_sec=max(0.0, time.time() - t_acq))

def load_pool_locked(*, pool_file: Path, pool_lock_file: Path, load_fn: Callable[[], dict[str, Any]] | None = None, record_lock_hold_fn: Callable[..., None] | None = None) -> dict[str, Any]:
    out: list[dict[str, Any]] = []
    mutate_pool_locked(lambda p: (out.append(p), POOL_NO_SAVE)[1], pool_file=pool_file, pool_lock_file=pool_lock_file, load_fn=load_fn, record_lock_hold_fn=record_lock_hold_fn, action="pool-read")
    return out[0] if out else {"conversations": {}, "retired": {}}

def _is_entry_healthy(e: dict[str, Any]) -> bool: return e.get("last_done") is not False and str(e.get("last_outcome") or "") in ("", "done")
def _is_live_busy(e: dict[str, Any], pid_alive_fn: Callable[[int], bool]) -> bool: return e.get("status") == "busy" and pid_alive_fn(_safe_int(e.get("busy_pid")))
def _is_active_dedicated(e: dict[str, Any], ts: float) -> bool: return bool(str(e.get("slot_key") or "")) and _safe_float(e.get("slot_expires_at")) > ts
def _is_active_salvage(e: dict[str, Any], now: float, mt: int, grace: int = FOLLOWUP_GRACE_TURNS, sw: float | None = None) -> bool:
    return _settle_over_limit_idle(e, now, mt, grace, sw)[0] == "salvage"

def _settle_over_limit_idle(entry: dict[str, Any], now: float, max_turns: int, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None) -> tuple[str, str, float]:
    """唯一超限结算纯函数：返回 (decision, reason, salvage_until)，decision ∈ {keep, salvage, retire}。"""
    if bool(entry.get("retire_pending")):
        return ("retire", "retire_pending_flushed", 0.0)
    turns = _safe_int(entry.get("turns"))
    if max_turns <= 0 or turns < max_turns:
        return ("keep", "", 0.0)
    last_done = entry.get("last_done")
    if turns >= max_turns + grace_turns:
        return ("retire", "max_turns_grace_exhausted" if last_done is False else "max_turns", 0.0)
    if last_done is not False:
        return ("retire", "max_turns", 0.0)
    existing = _safe_float(entry.get("salvage_until"))
    if existing > 0.0:
        return ("salvage", "", existing) if existing > now else ("retire", "salvage_expired", 0.0)
    window = get_salvage_window_sec() if salvage_window_sec is None else salvage_window_sec
    last_used = _safe_float(entry.get("last_used_ts"))
    return ("salvage", "", last_used + window) if (last_used > 0.0 and last_used + window > now) else ("retire", "salvage_expired", 0.0)

def _apply_settlement(pool: dict[str, Any], cid: str, entry: dict[str, Any], ts: float, mt: int, grace_turns: int, sw: float, max_retired: int) -> bool:
    decision, reason, salvage_until = _settle_over_limit_idle(entry, ts, mt, grace_turns, sw)
    if decision == "retire":
        retire_conv_in_pool(pool, cid, reason=reason, now=ts, max_retired=max_retired)
        return True
    if decision == "salvage":
        if _safe_float(entry.get("salvage_until")) != salvage_until:
            entry["salvage_until"] = salvage_until
            return True
        return False
    return entry.pop("salvage_until", None) is not None

def trim_retired_tombstones(pool: dict[str, Any], *, max_retired: int = MAX_RETIRED_TOMBSTONES) -> int:
    """跨目录公平有界墓碑裁剪（I7）：每目录保底 floor 条最新墓碑，其余按 (retired_ts, cid) 升序淘汰。"""
    ensure_pool_shape(pool)
    retired, cap = pool["retired"], max(0, int(max_retired))
    if len(retired) <= cap:
        return 0
    by_mount: dict[str, list[tuple[float, str]]] = {}
    for cid, meta in retired.items():
        m = canonical_mount_dir(meta.get("mount_dir")) if isinstance(meta, dict) else ""
        by_mount.setdefault(m, []).append((_safe_float(meta.get("retired_ts")) if isinstance(meta, dict) else 0.0, cid))
    active_mounts = [m for m in by_mount if m]
    floor = min(RETIRED_MOUNT_FLOOR_MAX, cap // max(1, len(active_mounts))) if active_mounts else 0
    keep: set[str] = set()
    for m in (active_mounts if floor > 0 else ()):
        keep.update(cid for _ts, cid in sorted(by_mount[m], key=lambda x: (-x[0], x[1]))[:floor])
    if len(keep) < cap:
        rest = [(_safe_float(meta.get("retired_ts")) if isinstance(meta, dict) else 0.0, cid) for cid, meta in retired.items() if cid not in keep]
        keep.update(cid for _ts, cid in sorted(rest, key=lambda x: (-x[0], x[1]))[: cap - len(keep)])
    evict = [c for c in retired if c not in keep]
    for cid in evict:
        del retired[cid]
    return len(evict)

def retire_conv_in_pool(pool: dict[str, Any], conv_id: str, *, reason: str, now: float | None = None, mount_dir: str = "", slot_key: str = "", turns: int | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES, trim: bool = True) -> dict[str, Any]:
    ensure_pool_shape(pool)
    ts = time.time() if now is None else now
    if not conv_id:
        return {}
    entry = pool["conversations"].pop(conv_id, None)
    ed = entry if isinstance(entry, dict) else {}
    tomb = {"mount_dir": mount_dir or str(ed.get("mount_dir") or ""), "turns": _safe_int(ed.get("turns")) if turns is None else int(turns), "retired_ts": ts, "reason": reason, "slot_key": slot_key or str(ed.get("slot_key") or "")}
    pool["retired"][conv_id] = tomb
    if trim:
        trim_retired_tombstones(pool, max_retired=max_retired)
    return tomb

def all_excluded_for_force_new(pool: dict[str, Any], extra_excluded: Iterable[str] = ()) -> list[str]:
    return sorted(set(ensure_pool_shape(pool)["conversations"].keys()) | set(pool["retired"].keys()) | {str(c) for c in extra_excluded if c})

def reap_stale_slots(pool: dict[str, Any], *, now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES) -> bool:
    """回收死 PID（显式标脏 last_done=False、不改 last_used_ts）、解绑过期专属槽并统一结算超限/抢救窗。"""
    ensure_pool_shape(pool)
    ts, mt, sw = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns), (get_salvage_window_sec() if salvage_window_sec is None else salvage_window_sec)
    convs, retired, changed = pool["conversations"], pool["retired"], False
    for dup in [c for c in list(convs.keys()) if c in retired]:
        ed = convs.get(dup)
        (retired if (isinstance(ed, dict) and _is_live_busy(ed, pid_alive_fn)) else convs).pop(dup, None)
        changed = True
    for cid, entry in list(convs.items()):
        if not isinstance(entry, dict):
            del convs[cid]
            changed = True
            continue
        if entry.get("status") == "busy":
            if pid_alive_fn(_safe_int(entry.get("busy_pid"))):
                continue
            entry.update(status="idle", busy_pid=0, task_id="")
            # 含健康/运行态字段的新版记录、专属槽或达轮数上限槽显式标脏；无字段 v1 共享旧槽交由 unfinished_convs 判别以兼容既有语义
            if ("last_done" in entry) or bool(entry.get("last_outcome")) or bool(entry.get("slot_key")) or (mt > 0 and _safe_int(entry.get("turns")) >= mt):
                entry["last_done"] = False
                if str(entry.get("last_outcome") or "") in ("", "running"):
                    entry["last_outcome"] = "crashed"
            changed = True
        sk = str(entry.get("slot_key") or "")
        if sk and _safe_float(entry.get("slot_expires_at")) <= ts:
            entry.update(slot_key="", slot_expires_at=0.0, slot_bound_ts=0.0)
            changed = True
            if (mt <= 0 or _safe_int(entry.get("turns")) < mt) and not _is_entry_healthy(entry):
                retire_conv_in_pool(pool, cid, reason="slot_ttl_expired_dirty", now=ts, slot_key=sk, max_retired=max_retired)
                continue
        if _apply_settlement(pool, cid, entry, ts, mt, grace_turns, sw, max_retired):
            changed = True
    return changed

def _select_bound_dedicated(pool: dict[str, Any], mount_canon: str, slot_key: str, ts: float, pid_alive_fn: Callable[[int], bool], unfinished: set[str], mt: int, max_retired: int) -> tuple[SelectionDecision | None, bool]:
    convs, mutated = pool["conversations"], False
    for cid, entry in list(convs.items()):
        if not isinstance(entry, dict) or str(entry.get("slot_key") or "") != slot_key:
            continue
        bpid, live_busy = _safe_int(entry.get("busy_pid")), _is_live_busy(entry, pid_alive_fn)
        if not live_busy and _safe_float(entry.get("slot_expires_at")) <= ts:
            continue
        emount = canonical_mount_dir(entry.get("mount_dir"))
        if emount and mount_canon and emount != mount_canon:
            return SelectionDecision([], all_excluded_for_force_new(pool), "mount_conflict", cid, bpid if live_busy else 0, mutated, {"bound_mount": emount, "target_mount": mount_canon}), mutated
        if live_busy:
            return SelectionDecision([], all_excluded_for_force_new(pool), "slot_busy", cid, bpid, mutated, {"bound_mount": emount}), mutated
        over_limit = mt > 0 and _safe_int(entry.get("turns")) >= mt
        if over_limit or not _is_entry_healthy(entry) or (entry.get("last_done") is None and cid in unfinished) or bool(entry.get("retire_pending")):
            retire_conv_in_pool(pool, cid, reason="max_turns" if over_limit else "bound_unhealthy", now=ts, max_retired=max_retired)
            mutated = True
            continue
        # 已绑健康专属槽：排除池内其余全部 conversations + retired 杜绝 ax_helper 漂移串槽
        return SelectionDecision([cid], sorted((set(convs.keys()) - {cid}) | set(pool["retired"].keys())), "ok", cid, 0, mutated, {"reused_dedicated": True}), mutated
    return None, mutated

def select_candidates_for_mount(pool: dict[str, Any], mount_dir: str, *, slot_key: str = "", now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, unfinished_convs: set[str] | None = None, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES) -> SelectionDecision:
    ensure_pool_shape(pool)
    ts, mount_canon = (time.time() if now is None else now), canonical_mount_dir(mount_dir)
    mt, sw = (get_max_turns_per_conv() if max_turns is None else max_turns), (get_salvage_window_sec() if salvage_window_sec is None else salvage_window_sec)
    unfinished, mutated = unfinished_convs or set(), False
    if slot_key:
        bound_dec, mutated = _select_bound_dedicated(pool, mount_canon, slot_key, ts, pid_alive_fn, unfinished, mt, max_retired)
        if bound_dec is not None:
            return bound_dec
    excluded_set, pref_rows = set(pool["retired"].keys()), []
    for cid, entry in list(pool["conversations"].items()):
        if not isinstance(entry, dict):
            continue
        if _is_live_busy(entry, pid_alive_fn) or _safe_float(entry.get("reserved_until")) > ts or _is_active_dedicated(entry, ts) or _is_active_salvage(entry, ts, mt, grace_turns, sw):
            excluded_set.add(cid)
            continue
        dec, reason, _su = _settle_over_limit_idle(entry, ts, mt, grace_turns, sw)
        if dec == "retire":
            retire_conv_in_pool(pool, cid, reason=reason, now=ts, max_retired=max_retired)
            excluded_set.add(cid)
            mutated = True
            continue
        if dec == "salvage" or not _is_entry_healthy(entry) or (entry.get("last_done") is None and cid in unfinished):
            excluded_set.add(cid)
            continue
        emount = canonical_mount_dir(entry.get("mount_dir"))
        if mount_canon and emount == mount_canon:
            pref_rows.append((_safe_int(entry.get("turns")), _safe_float(entry.get("last_used_ts")), cid))
        elif emount and mount_canon and emount != mount_canon:
            excluded_set.add(cid)
    pref_rows.sort(key=lambda x: (x[0], x[1], x[2]))
    preferred = [x[2] for x in pref_rows]
    return SelectionDecision(preferred, sorted(excluded_set), "ok" if preferred else "empty", mutated=mutated)

def _normalize_slot_key_binding(pool: dict[str, Any], conv_id: str, eff_sk: str, mount_canon: str, busy_pid: int, ts: float, pid_alive_fn: Callable[[int], bool], mt: int, max_retired: int) -> None:
    """I1 后置归一化：有效绑定期跨目录拒绑、他进程活 busy 拒绑，其余旧槽迁 retired 或解绑。"""
    others = [(c, e) for c, e in pool["conversations"].items() if c != conv_id and isinstance(e, dict) and str(e.get("slot_key") or "") == eff_sk]
    for ocid, o in others:
        live, obpid, emount = _is_live_busy(o, pid_alive_fn), _safe_int(o.get("busy_pid")), canonical_mount_dir(o.get("mount_dir"))
        if (live or _safe_float(o.get("slot_expires_at")) > ts) and emount and mount_canon and emount != mount_canon:
            raise SlotMountConflictError(eff_sk, ocid, emount, mount_canon)
        if live and obpid != int(busy_pid):
            raise SlotBusyConflictError(eff_sk, ocid, obpid)
    for ocid, o in others:
        oturns = _safe_int(o.get("turns"))
        if oturns > 0 or not _is_entry_healthy(o) or (mt > 0 and oturns >= mt) or bool(o.get("retire_pending")):
            retire_conv_in_pool(pool, ocid, reason="slot_rebound", now=ts, max_retired=max_retired)
        else:
            o.update(slot_key="", slot_bound_ts=0.0, slot_expires_at=0.0)

def apply_claim_to_pool(pool: dict[str, Any], conv_id: str, *, mount_dir: str, busy_pid: int, task_id: str, slot_key: str = "", preserve_slot_key: bool = False, conv_title: str = "", app_tag: str = "", now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, slot_ttl_sec: float | None = None, max_turns: int | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES) -> dict[str, Any]:
    ensure_pool_shape(pool)
    ts, ttl, mt, mount_canon = (time.time() if now is None else now), (get_slot_ttl_sec() if slot_ttl_sec is None else slot_ttl_sec), (get_max_turns_per_conv() if max_turns is None else max_turns), canonical_mount_dir(mount_dir)
    convs, was_retired = pool["conversations"], pool["retired"].pop(conv_id, None)
    prev = convs.get(conv_id) if isinstance(convs.get(conv_id), dict) else {}
    if was_retired is not None:
        eff_sk, retire_pending, retire_reason = "", True, str(was_retired.get("reason") or "concurrent_retire")
    else:
        retire_pending, retire_reason = bool(prev.get("retire_pending")), str(prev.get("retire_reason") or "")
        eff_sk = str(prev.get("slot_key") or "") if preserve_slot_key else slot_key
    if eff_sk:
        _normalize_slot_key_binding(pool, conv_id, eff_sk, mount_canon, busy_pid, ts, pid_alive_fn, mt, max_retired)
    prev_turns = _safe_int(prev.get("turns")) if prev else _safe_int((was_retired or {}).get("turns"))
    bound_ts = (_safe_float(prev.get("slot_bound_ts")) or ts) if (eff_sk and str(prev.get("slot_key") or "") == eff_sk) else (ts if eff_sk else 0.0)
    entry: dict[str, Any] = {
        "mount_dir": mount_canon or str(mount_dir), "status": "busy", "busy_pid": int(busy_pid), "task_id": str(task_id),
        "turns": prev_turns + 1, "last_used_ts": ts, "last_done": False, "last_outcome": "running", "reserved_until": 0.0,
        "slot_key": eff_sk, "slot_bound_ts": bound_ts, "slot_expires_at": (ts + ttl) if eff_sk else 0.0,
    }
    if preserve_slot_key and _safe_float(prev.get("salvage_until")) > 0.0:
        entry["salvage_until"] = _safe_float(prev.get("salvage_until"))
    if retire_pending:
        entry["retire_pending"] = True
        if retire_reason:
            entry["retire_reason"] = retire_reason
    for k, v in (("conv_title", conv_title), ("app_tag", app_tag)):
        if v or (preserve_slot_key and prev.get(k)):
            entry[k] = v or str(prev.get(k) or "")
    convs[conv_id] = entry
    return entry

def apply_release_to_pool(pool: dict[str, Any], conv_id: str, owner_pid: int, *, last_done: bool | None = None, last_outcome: str = "", reserve_sec: float = 0.0, now: float | None = None, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None, slot_ttl_sec: float | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES) -> bool:
    ensure_pool_shape(pool)
    entry = pool["conversations"].get(conv_id)
    if not isinstance(entry, dict) or _safe_int(entry.get("busy_pid")) != int(owner_pid):
        return False
    ts, mt = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns)
    sw, ttl = (get_salvage_window_sec() if salvage_window_sec is None else salvage_window_sec), (get_slot_ttl_sec() if slot_ttl_sec is None else slot_ttl_sec)
    entry.update(status="idle", busy_pid=0, task_id="", last_used_ts=ts)
    if last_done is not None:
        entry["last_done"] = bool(last_done)
    if last_outcome:
        entry["last_outcome"] = last_outcome
    if str(entry.get("slot_key") or ""):
        entry.update(slot_expires_at=ts + ttl, reserved_until=0.0)
    elif last_done is True or last_outcome == "done":
        entry["reserved_until"] = (ts + reserve_sec) if reserve_sec > 0 else 0.0
    _apply_settlement(pool, conv_id, entry, ts, mt, grace_turns, sw, max_retired)
    return True

def prune_idle_pool_entries(pool: dict[str, Any], max_idle_per_mount: int | None = None, *, max_dedicated_idle_per_mount: int | None = None, max_total_active: int = MAX_TOTAL_ACTIVE_CONVS, max_retired: int = MAX_RETIRED_TOMBSTONES, now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS) -> int:
    """物理分桶裁剪：桶 A(共享空闲<=3) + 桶 B(专属空闲<=16) + 全局非受保护硬顶(50-protected)，硬守 C+R<=250。"""
    ensure_pool_shape(pool)
    ts, mt = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns)
    shared_cap = get_max_idle_per_mount() if max_idle_per_mount is None else max(MIN_IDLE_PER_MOUNT, int(max_idle_per_mount))
    ded_cap = get_max_dedicated_idle_per_mount() if max_dedicated_idle_per_mount is None else max(1, int(max_dedicated_idle_per_mount))
    protected_count, shared_by_mount, ded_by_mount = 0, {}, {}

    def _evict(cid: str, reason: str) -> None:
        e = pool["conversations"].get(cid)
        if isinstance(e, dict) and (_safe_int(e.get("turns")) > 0 or not _is_entry_healthy(e)):
            retire_conv_in_pool(pool, cid, reason=reason, now=ts, max_retired=max_retired, trim=False)
        else:
            pool["conversations"].pop(cid, None)

    for cid, entry in list(pool["conversations"].items()):
        if not isinstance(entry, dict):
            continue
        if _is_live_busy(entry, pid_alive_fn) or _safe_float(entry.get("reserved_until")) > ts or _is_active_salvage(entry, ts, mt, grace_turns):
            protected_count += 1
            continue
        row = (0 if _is_entry_healthy(entry) else 1, -_safe_float(entry.get("last_used_ts")), _safe_int(entry.get("turns")), cid)
        (ded_by_mount if _is_active_dedicated(entry, ts) else shared_by_mount).setdefault(canonical_mount_dir(entry.get("mount_dir")), []).append(row)
    pruned, survivors = 0, []
    for bucket, cap, reason in ((shared_by_mount, shared_cap, "pruned_shared"), (ded_by_mount, ded_cap, "pruned_dedicated")):
        for rows in bucket.values():
            rows.sort()
            survivors.extend(rows[:cap])
            for _h, _nts, _t, cid in rows[cap:]:
                _evict(cid, reason)
                pruned += 1
    max_unprotected = max(0, int(max_total_active) - protected_count)
    if len(survivors) > max_unprotected:
        survivors.sort()
        for _h, _nts, _t, cid in survivors[max_unprotected:]:
            _evict(cid, "pruned_global_cap")
            pruned += 1
    trim_retired_tombstones(pool, max_retired=max_retired)
    return pruned

def check_pool_conv_followup_allowed(pool: dict[str, Any], conv_id: str, *, now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None) -> tuple[bool, int, str, dict[str, Any]]:
    ensure_pool_shape(pool)
    ts, mt = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns)
    def _deny(msg: str, **extra: Any) -> tuple[bool, int, str, dict[str, Any]]:
        return (False, EXIT_CODE_CONV_UNHEALTHY, msg, {"conv_id": conv_id, **extra})
    if conv_id in pool["retired"]:
        return _deny(f"原会话 {conv_id} 已退休摘池，无法追问，请改用新派", retired=True)
    entry = pool["conversations"].get(conv_id)
    if isinstance(entry, dict):
        if _is_live_busy(entry, pid_alive_fn):
            return _deny(f"原会话 {conv_id} 仍在运行中（PID {_safe_int(entry.get('busy_pid'))}），无法追问，请改用新派", in_progress=True)
        if bool(entry.get("retire_pending")):
            return _deny(f"原会话 {conv_id} 已标记待退休，无法追问，请改用新派", retire_pending=True)
        turns = _safe_int(entry.get("turns"))
        if mt > 0 and turns >= mt:
            if turns >= mt + grace_turns:
                return _deny(f"原会话 {conv_id} 已达单槽轮数宽限上限（{turns}/{mt}+{grace_turns}），无法追问，请改用新派", max_turns_exceeded=True, turns=turns)
            if entry.get("last_done") is not False:
                return _deny(f"原会话 {conv_id} 已达单槽轮数上限（{turns}/{mt}），无法追问，请改用新派", max_turns_exceeded=True, turns=turns)
            if _settle_over_limit_idle(entry, ts, mt, grace_turns, salvage_window_sec)[0] != "salvage":
                return _deny(f"原会话 {conv_id} 超限抢救窗口已过期（turns={turns}/{mt}），无法追问，请改用新派", salvage_expired=True, turns=turns)
    return (True, 0, "ok", {})

def release_or_retire_slot(pool: dict[str, Any], *, action: str, slot_key: str = "", conv_id: str = "", now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, max_turns: int | None = None, grace_turns: int = FOLLOWUP_GRACE_TURNS, salvage_window_sec: float | None = None, max_retired: int = MAX_RETIRED_TOMBSTONES) -> tuple[int, dict[str, Any], bool]:
    ensure_pool_shape(pool)
    ts, mt = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns)
    reaped = reap_stale_slots(pool, now=ts, pid_alive_fn=pid_alive_fn, max_turns=mt, grace_turns=grace_turns, salvage_window_sec=salvage_window_sec, max_retired=max_retired)
    th = effective_thresholds()
    def _resp(code: int, reason: str, eff_act: str, sk: str, cid: str, bpid: int = 0, **extra: Any) -> dict[str, Any]:
        return {"ok": code == 0, "code": code, "reason": reason, "action": action, "effective_action": eff_act, "slot_key": sk, "conv_id": cid, "busy_pid": bpid, **extra, **th}
    convs, retired = pool["conversations"], pool["retired"]
    by_sk_cid = next((c for c, e in convs.items() if isinstance(e, dict) and str(e.get("slot_key") or "") == slot_key), "") if slot_key else ""
    by_cid_entry = convs.get(conv_id) if (conv_id and isinstance(convs.get(conv_id), dict)) else None
    if slot_key and conv_id and ((by_sk_cid and by_sk_cid != conv_id) or (by_cid_entry is not None and str(by_cid_entry.get("slot_key") or "") != slot_key)):
        return 2, _resp(2, "mismatch", "rejected_mismatch", slot_key, conv_id), reaped
    target_cid = conv_id if by_cid_entry is not None else by_sk_cid
    target_entry = by_cid_entry if by_cid_entry is not None else (convs.get(by_sk_cid) if by_sk_cid else None)
    if not target_cid or not isinstance(target_entry, dict):
        tomb_cid, tomb = (conv_id, retired[conv_id]) if (conv_id and isinstance(retired.get(conv_id), dict)) else ("", None)
        if tomb is not None and slot_key and str(tomb.get("slot_key") or "") not in ("", slot_key):
            return 2, _resp(2, "mismatch", "rejected_mismatch", slot_key, conv_id), reaped
        if tomb is None and slot_key and not conv_id:
            matches = sorted(((_safe_float(m.get("retired_ts")), c, m) for c, m in retired.items() if isinstance(m, dict) and str(m.get("slot_key") or "") == slot_key), key=lambda x: (-x[0], x[1]))
            if matches:
                tomb_cid, tomb = matches[0][1], matches[0][2]
        if tomb is not None:
            return 0, _resp(0, "already_retired", "already_retired", slot_key or str(tomb.get("slot_key") or ""), conv_id or tomb_cid, retired_ts=_safe_float(tomb.get("retired_ts")), previous_reason=str(tomb.get("reason") or "")), reaped
        return 0, _resp(0, "not_found", "noop", slot_key, conv_id), reaped
    bpid, eff_sk = _safe_int(target_entry.get("busy_pid")), str(target_entry.get("slot_key") or slot_key)
    if _is_live_busy(target_entry, pid_alive_fn):
        return EXIT_CODE_CONV_UNHEALTHY, _resp(EXIT_CODE_CONV_UNHEALTHY, "slot_busy", "rejected_busy", eff_sk, target_cid, bpid), reaped
    if action == "retire" or not _is_entry_healthy(target_entry) or (mt > 0 and _safe_int(target_entry.get("turns")) >= mt) or bool(target_entry.get("retire_pending")):
        ret_reason = "manual_retire" if action == "retire" else "release_upgraded_to_retire"
        tomb = retire_conv_in_pool(pool, target_cid, reason=ret_reason, now=ts, slot_key=eff_sk, max_retired=max_retired)
        return 0, _resp(0, ret_reason, "retired", eff_sk, target_cid, retired_ts=tomb["retired_ts"]), True
    target_entry.update(slot_key="", slot_bound_ts=0.0, slot_expires_at=0.0, reserved_until=0.0)
    target_entry.pop("salvage_until", None)
    return 0, _resp(0, "released_to_shared", "released", eff_sk, target_cid), True

def pool_summary_counts(pool: dict[str, Any], mount_dir: str = "", *, now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, max_turns: int | None = None) -> dict[str, int]:
    ensure_pool_shape(pool)
    ts, mt, m_canon = (time.time() if now is None else now), (get_max_turns_per_conv() if max_turns is None else max_turns), canonical_mount_dir(mount_dir)
    shared_idle = dedicated_idle = busy = salvage = 0
    for e in pool["conversations"].values():
        if not isinstance(e, dict) or (m_canon and canonical_mount_dir(e.get("mount_dir")) != m_canon):
            continue
        if _is_live_busy(e, pid_alive_fn):
            busy += 1
        elif _is_active_salvage(e, ts, mt):
            salvage += 1
        elif _is_active_dedicated(e, ts):
            dedicated_idle += 1
        elif _safe_float(e.get("reserved_until")) <= ts and _is_entry_healthy(e) and (mt <= 0 or _safe_int(e.get("turns")) < mt):
            shared_idle += 1
    retired_count = sum(1 for m in pool["retired"].values() if not m_canon or (isinstance(m, dict) and canonical_mount_dir(m.get("mount_dir")) == m_canon))
    return {"shared_idle": shared_idle, "dedicated_idle": dedicated_idle, "busy": busy, "salvage": salvage, "retired": retired_count, "max_turns": mt}

def format_code13_diag(pool: dict[str, Any], mount_dir: str, *, pid_alive_fn: Callable[[int], bool] = _default_pid_alive) -> str:
    c = pool_summary_counts(pool, mount_dir, pid_alive_fn=pid_alive_fn)
    return f"[shared_idle={c['shared_idle']} dedicated_idle={c['dedicated_idle']} busy={c['busy']} salvage={c['salvage']} retired={c['retired']} max_turns={c['max_turns']}] 可执行 `gemini-app-run prepare-pool --dir {mount_dir}` 补槽、调用 `release_slot` 释放闲置专属槽，或显式传 `allow_folder_menu=true`。"

def inspect_pool_free(pool: dict[str, Any], mount_dir: str, *, slot_key: str = "", now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive, unfinished_convs: set[str] | None = None) -> tuple[int, dict[str, Any]]:
    """纯只读探测：不修改传入 pool，内存中即时模拟死 PID 回收与 TTL 过期。"""
    ts = time.time() if now is None else now
    snapshot = copy.deepcopy(ensure_pool_shape(pool))
    reap_stale_slots(snapshot, now=ts, pid_alive_fn=pid_alive_fn)
    decision = select_candidates_for_mount(snapshot, mount_dir, slot_key=slot_key, now=ts, pid_alive_fn=pid_alive_fn, unfinished_convs=unfinished_convs)
    counts = pool_summary_counts(snapshot, mount_dir, now=ts, pid_alive_fn=pid_alive_fn)
    free_count = len(decision.preferred)
    payload: dict[str, Any] = {"ok": decision.slot_state != "mount_conflict" and free_count > 0, "free_count": free_count, "busy_count": counts["busy"], "dedicated_idle_count": counts["dedicated_idle"], "salvage_count": counts["salvage"], "retired_count": counts["retired"], "total_for_mount": free_count + counts["busy"], "free_conv_ids": decision.preferred}
    if slot_key:
        payload.update(slot_key=slot_key, slot_state=decision.slot_state, bound_conv_id=decision.bound_conv_id)
        if decision.slot_state == "mount_conflict":
            payload["error"] = f"slot_key {slot_key!r} 已绑定至其他挂载目录 {decision.diag.get('bound_mount', '')}"
            return 2, payload
    return (0 if free_count > 0 else 1), payload

def format_pool_status(pool: dict[str, Any], *, as_json: bool = False, include_retired: bool = False, now: float | None = None, pid_alive_fn: Callable[[int], bool] = _default_pid_alive) -> str:
    ensure_pool_shape(pool)
    counts, th = pool_summary_counts(pool, now=now, pid_alive_fn=pid_alive_fn), effective_thresholds()
    if as_json:
        payload: dict[str, Any] = {"conversations": pool["conversations"], "retired_count": counts["retired"], "summary": counts, **th}
        if include_retired:
            payload["retired"] = pool["retired"]
        return json.dumps(payload, ensure_ascii=False, indent=2)
    summary_tag = f"shared_idle={counts['shared_idle']}/{get_max_idle_per_mount()} dedicated_idle={counts['dedicated_idle']}/{th['max_dedicated_idle_per_mount']} retired={counts['retired']}/{MAX_RETIRED_TOMBSTONES}"
    convs = pool["conversations"]
    lines = [f"会话复用池（共 {len(convs)} 个槽位 | {summary_tag}）："] if convs else [f"当前会话复用池为空（首次派活会自动发现已挂载父目录的空闲历史会话，或运行 prepare-pool --dir <父目录> 预建）。| {summary_tag}"]
    for cid, e in sorted(convs.items()):
        if isinstance(e, dict):
            sk_part = f" | 槽键={e['slot_key']}" if e.get("slot_key") else ""
            lines.append(f"  - {cid} | 挂载={e.get('mount_dir')} | 状态={e.get('status')} | PID={e.get('busy_pid', 0)} | 轮数={e.get('turns', 0)}{sk_part}")
    if include_retired:
        lines.append(f"已退休墓碑（共 {len(pool['retired'])} 条）：")
        lines.extend(f"  - {cid} | 挂载={m.get('mount_dir')} | 轮数={m.get('turns', 0)} | 原因={m.get('reason', '')} | 槽键={m.get('slot_key', '')}" for cid, m in sorted(pool["retired"].items()) if isinstance(m, dict))
    return "\n".join(lines)
