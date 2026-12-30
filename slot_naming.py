#!/usr/bin/env python3
"""Pure stdlib leaf module for slot naming, title validation, tri-state commit guard, and pool formatting."""

from __future__ import annotations

import hashlib
import json
import re
import unicodedata
from pathlib import Path
from typing import Any, Dict, Optional, Set, Tuple

MAX_CONV_TITLE_CHARS = 28
APP_TAG_LEN = 4
_SLOT_SEP_RE = re.compile(r"[:/·]+")


def _safe_int(val: Any, default: int = 0) -> int:
    try:
        return default if (isinstance(val, bool) or val is None) else int(val)
    except (TypeError, ValueError):
        return default


def _has_control_chars(raw: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in raw)


def _strip_control_chars(raw: str) -> str:
    return "".join(" " if (ord(ch) < 32 or ord(ch) == 127) else ch for ch in raw)


def validate_and_normalize_title(raw: Any, *, max_chars: int = MAX_CONV_TITLE_CHARS) -> str:
    """校验并归一化会话标题：拒绝非字符串、C0/DEL 控制符与全空白，执行 NFC、空白折叠、|->· 及长度截断。"""
    if not isinstance(raw, str):
        raise ValueError("会话标题必须为字符串")
    if _has_control_chars(raw):
        raise ValueError(f"会话标题包含非法控制字符：{raw!r}")
    text = unicodedata.normalize("NFC", raw).replace("|", "·")
    text = " ".join(text.split()).strip()
    if not text:
        raise ValueError("会话标题不能为空或全空白")
    cap = max(1, int(max_chars))
    return text[:cap].rstrip()


def normalize_title_for_compare(raw: Any, *, max_chars: int = MAX_CONV_TITLE_CHARS) -> str:
    """容错归一化标题供比对/展示使用；None 或空白返回空串。"""
    if not isinstance(raw, str) or not raw:
        return ""
    text = unicodedata.normalize("NFC", _strip_control_chars(raw)).replace("|", "·")
    text = " ".join(text.split()).strip()
    if not text:
        return ""
    cap = max(1, int(max_chars))
    return text[:cap].rstrip()


def should_skip_rename(
    existing_title: Any,
    target_title: Any,
    *,
    max_chars: int = MAX_CONV_TITLE_CHARS,
) -> bool:
    """若现有名与目标名归一化后均非空且相等，则跳过无意义侧栏改名。"""
    cur = normalize_title_for_compare(existing_title, max_chars=max_chars)
    tgt = normalize_title_for_compare(target_title, max_chars=max_chars)
    return bool(cur and tgt and cur == tgt)


def format_slot_key_title(slot_key: Any, *, max_chars: int = MAX_CONV_TITLE_CHARS) -> str:
    """将 slot_key 映射为侧栏可读标题（1..max_chars）：超长保留首段前缀 + 末段语义标签 + ·<sha1[:4]>。"""
    if not isinstance(slot_key, str) or not slot_key.strip():
        return ""
    norm = normalize_title_for_compare(slot_key, max_chars=10000)
    if not norm:
        return ""
    cap = max(1, int(max_chars))
    if len(norm) <= cap:
        return norm
    digest = hashlib.sha1(norm.encode("utf-8")).hexdigest()[:4]
    hash_suffix = f"·{digest}"
    if cap <= len(hash_suffix):
        return digest[:cap]
    avail = cap - len(hash_suffix)
    parts = [p for p in _SLOT_SEP_RE.split(norm) if p]
    if len(parts) >= 2 and avail >= 3:
        first, last = parts[0], parts[-1]
        inner = avail - 1
        if len(first) + len(last) <= inner:
            head = f"{first}·{last}"
        else:
            last_budget = min(len(last), max(4, inner // 2))
            first_budget = min(len(first), inner - last_budget)
            rem = inner - first_budget - last_budget
            if rem > 0:
                if len(last) > last_budget:
                    add = min(rem, len(last) - last_budget)
                    last_budget += add
                    rem -= add
                if rem > 0 and len(first) > first_budget:
                    first_budget += min(rem, len(first) - first_budget)
            head = f"{first[:first_budget]}·{last[:last_budget]}"
    else:
        head = norm[:avail].rstrip("· ") or norm[:avail]
    return f"{head}{hash_suffix}"[:cap]


def _collect_used_titles(pool: Any, *, max_chars: int = MAX_CONV_TITLE_CHARS) -> Set[str]:
    used: Set[str] = set()
    if not isinstance(pool, dict):
        return used
    for section in ("conversations", "retired"):
        bucket = pool.get(section)
        if not isinstance(bucket, dict):
            continue
        for meta in bucket.values():
            if isinstance(meta, dict):
                norm = normalize_title_for_compare(meta.get("conv_title"), max_chars=max_chars)
                if norm:
                    used.add(norm)
    return used


def allocate_slot_title(
    mount_dir: Any,
    pool: Any,
    *,
    max_chars: int = MAX_CONV_TITLE_CHARS,
) -> str:
    """结合活跃池与退休墓碑已占用标题，动态计算后缀宽度分配唯一槽号（消除 #100+ 截断撞名）。"""
    cap = max(1, int(max_chars))
    used = _collect_used_titles(pool, max_chars=cap)
    raw_base = Path(str(mount_dir)).name if mount_dir else ""
    prefix = normalize_title_for_compare(raw_base, max_chars=cap) or "slot"
    n = 1
    while True:
        suffix = f"-#{n:02d}" if n < 100 else f"-#{n}"
        if len(suffix) >= cap:
            cand = suffix[-cap:]
        else:
            head_budget = max(1, cap - len(suffix))
            head = prefix[:head_budget].rstrip() or prefix[:1]
            cand = f"{head}{suffix}"
        cand_norm = normalize_title_for_compare(cand, max_chars=cap)
        if cand_norm and cand_norm not in used:
            return cand_norm
        n += 1


def decide_target_title(
    *,
    existing_title: Any = "",
    explicit_title: Any = "",
    line_title: Any = "",
    slot_key: Any = "",
    is_existing_slot: bool = False,
    is_new_slot: bool = False,
    mount_dir: Any = "",
    pool: Any = None,
    max_chars: int = MAX_CONV_TITLE_CHARS,
) -> Tuple[str, bool]:
    """统一决策目标标题与是否需要改名，遵循优先级与“已有槽只改一次 + 隐藏态懒补命”语义。"""
    cur = normalize_title_for_compare(existing_title, max_chars=max_chars)
    exp = normalize_title_for_compare(explicit_title, max_chars=max_chars)
    lin = normalize_title_for_compare(line_title, max_chars=max_chars)
    sk_title = format_slot_key_title(slot_key, max_chars=max_chars)

    if exp:
        target = exp
    elif lin:
        target = lin
    elif is_existing_slot:
        if cur:
            return cur, False
        target = sk_title or allocate_slot_title(mount_dir, pool, max_chars=max_chars)
    elif sk_title:
        target = sk_title
    elif is_new_slot:
        target = allocate_slot_title(mount_dir, pool, max_chars=max_chars)
    elif cur:
        return cur, False
    else:
        target = allocate_slot_title(mount_dir, pool, max_chars=max_chars)

    if not target:
        return "", False
    if should_skip_rename(cur, target, max_chars=max_chars):
        return target, False
    return target, True


def commit_confirmed_conv_title(
    pool: Any,
    conv_id: str,
    confirmed_title: str,
    *,
    expected_busy_pid: int = 0,
    max_chars: int = MAX_CONV_TITLE_CHARS,
) -> bool:
    """三态回写守卫：仅允许改名已确认的标题写入归属仍匹配的活跃槽，严禁复活墓碑、插幽灵项或覆盖他任务。"""
    cid = str(conv_id or "").strip()
    title = normalize_title_for_compare(confirmed_title, max_chars=max_chars)
    if not cid or not title or not isinstance(pool, dict):
        return False

    retired = pool.get("retired")
    if isinstance(retired, dict) and cid in retired:
        tomb = retired.get(cid)
        if isinstance(tomb, dict) and not normalize_title_for_compare(tomb.get("conv_title"), max_chars=max_chars):
            tomb["conv_title"] = title
            return True
        return False

    convs = pool.get("conversations")
    if not isinstance(convs, dict) or cid not in convs or not isinstance(convs[cid], dict):
        return False

    entry = convs[cid]
    if expected_busy_pid > 0:
        cur_pid = _safe_int(entry.get("busy_pid"), 0)
        if cur_pid not in (0, int(expected_busy_pid)):
            return False

    entry["conv_title"] = title
    return True


def format_conv_title(
    line: Any,
    brief_short: Any,
    app_tag: Any,
    *,
    max_chars: int = MAX_CONV_TITLE_CHARS,
    app_tag_len: int = APP_TAG_LEN,
) -> str:
    """构造侧栏标题「<线名>·<件名短>·#<4位编号>」，总长严格不超过 max_chars(28)。"""
    clean_line = " ".join(str(line or "").split()).strip() or "默认"
    clean_brief = " ".join(str(brief_short or "").split()).strip() or "任务"
    clean_tag = "".join(ch for ch in str(app_tag or "") if ch.isalnum())[-app_tag_len:] or "0000"
    suffix = f"·#{clean_tag}"
    budget = max(2, int(max_chars) - len(suffix) - 1)
    if len(clean_line) + len(clean_brief) > budget:
        max_line = min(len(clean_line), 10)
        if budget - max_line < 1:
            max_line = max(1, budget - 1)
        clean_line = clean_line[:max_line]
        clean_brief = clean_brief[: max(1, budget - len(clean_line))]
    return f"{clean_line}·{clean_brief}{suffix}"[:max_chars]


def apply_slot_title_after_claim(
    conv_id: str,
    *,
    explicit_title: str,
    line_title: str,
    slot_key: str,
    is_existing_slot: bool,
    is_new_slot: bool,
    mount_dir: str,
    expected_busy_pid: int,
    load_pool_fn: Any,
    mutate_pool_fn: Any,
    rename_fn: Any,
    pool_no_save: Any,
) -> Tuple[str, bool, str, str]:
    """认领后统一决策目标标题、按需改名并仅在确认成功后通过三态守卫回写 conv_pool.json。"""
    pool_snap = load_pool_fn()
    cur_ent = pool_snap.get("conversations", {}).get(conv_id) if isinstance(pool_snap, dict) else None
    existing = str(cur_ent.get("conv_title") or "") if isinstance(cur_ent, dict) else ""
    target, need_rename = decide_target_title(
        existing_title=existing,
        explicit_title=explicit_title,
        line_title=line_title,
        slot_key=slot_key,
        is_existing_slot=is_existing_slot,
        is_new_slot=is_new_slot,
        mount_dir=mount_dir,
        pool=pool_snap,
    )
    if not target:
        return existing, False, "", ""
    if not need_rename:
        return target, True, "", ""
    ok, err, skipped = rename_fn(conv_id, target)
    if ok:
        mutate_pool_fn(
            lambda p: None if commit_confirmed_conv_title(p, conv_id, target, expected_busy_pid=expected_busy_pid) else pool_no_save,
            action="commit-title",
        )
        return target, True, "", ""
    return existing, False, err, skipped


def apply_rename_result_to_state(
    state: Dict[str, Any],
    conv_title: str,
    rename_ok: bool,
    rename_err: str,
    skipped_reason: str,
    *,
    record_rename_meta: bool = True,
    model_resp: Optional[Dict[str, Any]] = None,
) -> None:
    """同步写入任务 state 的已确认标题、改名状态与可选模型字段，先清除旧错误/跳过字段避免跨重派残留。"""
    state["conv_title"] = str(conv_title or "")
    state.pop("rename_error", None)
    state.pop("rename_skipped_reason", None)
    if record_rename_meta or conv_title or rename_err or skipped_reason:
        state["rename_ok"] = bool(rename_ok)
        if rename_err:
            state["rename_error"] = str(rename_err)
        if skipped_reason:
            state["rename_skipped_reason"] = str(skipped_reason)
    else:
        state.pop("rename_ok", None)
    if isinstance(model_resp, dict):
        if model_resp.get("model_tier"):
            state["model_tier"] = str(model_resp.get("model_tier"))
            state["model_readable"] = bool(model_resp.get("model_readable", True))
        elif "model_readable" in model_resp:
            state["model_readable"] = bool(model_resp.get("model_readable"))
            if not state["model_readable"]:
                state["model_tier"] = ""


def format_code13_diag(counts: Dict[str, Any], mount_dir: str) -> str:
    """格式化 code=13 池诊断摘要（纯函数，无 pool_slots 依赖）。"""
    return (
        f"[shared_idle={counts['shared_idle']} used_idle={counts.get('used_idle', 0)} "
        f"dedicated_idle={counts['dedicated_idle']} busy={counts['busy']} "
        f"salvage={counts['salvage']} retired={counts['retired']} max_turns={counts['max_turns']}] "
        f"可执行 `gemini-app-run prepare-pool --dir {mount_dir}` 补槽、调用 `release_slot` 释放闲置专属槽，"
        f"或显式传 `allow_folder_menu=true`。"
    )


def format_pool_status(
    pool: Dict[str, Any],
    counts: Dict[str, int],
    thresholds: Dict[str, Any],
    *,
    max_idle_per_mount: int,
    max_retired_tombstones: int,
    as_json: bool = False,
    include_retired: bool = False,
) -> str:
    """格式化 pool-status 文本或 JSON 输出，展示 used_idle 与已确认标题。"""
    convs = pool.get("conversations") if isinstance(pool.get("conversations"), dict) else {}
    retired = pool.get("retired") if isinstance(pool.get("retired"), dict) else {}
    if as_json:
        payload: Dict[str, Any] = {
            "conversations": convs,
            "retired_count": counts["retired"],
            "summary": counts,
            **thresholds,
        }
        if include_retired:
            payload["retired"] = retired
        return json.dumps(payload, ensure_ascii=False, indent=2)

    summary_tag = (
        f"shared_idle={counts['shared_idle']}/{max_idle_per_mount} "
        f"used_idle={counts.get('used_idle', 0)} "
        f"dedicated_idle={counts['dedicated_idle']}/{thresholds['max_dedicated_idle_per_mount']} "
        f"retired={counts['retired']}/{max_retired_tombstones}"
    )
    if convs:
        lines = [f"会话复用池（共 {len(convs)} 个槽位 | {summary_tag}）："]
    else:
        lines = [f"当前会话复用池为空（请运行 prepare-pool --dir <父目录> 预建干净空槽）。| {summary_tag}"]

    for cid, e in sorted(convs.items()):
        if not isinstance(e, dict):
            continue
        sk_part = f" | 槽键={e['slot_key']}" if e.get("slot_key") else ""
        title_val = normalize_title_for_compare(e.get("conv_title"))
        title_part = f" | 标题={title_val}" if title_val else ""
        lines.append(
            f"  - {cid} | 挂载={e.get('mount_dir')} | 状态={e.get('status')} "
            f"| PID={e.get('busy_pid', 0)} | 轮数={e.get('turns', 0)}{sk_part}{title_part}"
        )

    if include_retired:
        lines.append(f"已退休墓碑（共 {len(retired)} 条）：")
        for cid, m in sorted(retired.items()):
            if not isinstance(m, dict):
                continue
            title_val = normalize_title_for_compare(m.get("conv_title"))
            title_part = f" | 标题={title_val}" if title_val else ""
            lines.append(
                f"  - {cid} | 挂载={m.get('mount_dir')} | 轮数={m.get('turns', 0)} "
                f"| 原因={m.get('reason', '')} | 槽键={m.get('slot_key', '')}{title_part}"
            )
    return "\n".join(lines)
