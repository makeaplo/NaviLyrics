#!/usr/bin/env python3
"""
NaviLyrics Personal Data Vault Store (Zero-Dependency Python 3).

Provides atomic, gzip-compressed, non-destructive union-merge backups for a
user's personal NaviLyrics data (AI insights, AI translation records & lyrics,
user-selected lyrics overrides, listening history, playback behavior, snoozes,
and archived listening sessions) plus rolling snapshots for time-travel safety.

By design:
- Credentials (Navidrome passwords, DeepSeek API keys) are NEVER stored here.
- Uploading from a fresh/wiped device can NEVER erase existing NAS vault data.
"""

from __future__ import annotations

import datetime as dt
import gzip
import hashlib
import json
import os
import re
import tempfile
import threading
from pathlib import Path
from typing import Any

_ACCOUNT_HASH_RE = re.compile(r"^[0-9a-fA-F]{16,128}$")
_MAX_SNAPSHOTS = 10
_MAX_SESSIONS = 4000
_MAX_HISTORY = 2000
_MAX_BEHAVIOR = 3000


def _utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _parse_iso_timestamp(value: Any) -> float:
    """Parses ISO-8601 strings or Unix timestamps into float epoch seconds for comparison."""
    if isinstance(value, (int, float)):
        return float(value)
    if not isinstance(value, str):
        return float("-inf")
    text = value.strip()
    if not text:
        return float("-inf")
    try:
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        return dt.datetime.fromisoformat(text).timestamp()
    except Exception:
        return float("-inf")


def _sanitize_account_hash(raw: Any) -> str:
    value = str(raw or "").strip().lower()
    if not _ACCOUNT_HASH_RE.fullmatch(value):
        raise ValueError("Invalid accountHash (expected 16-128 hex characters)")
    return value


def _sanitize_optional_hash(raw: Any) -> str | None:
    value = str(raw or "").strip().lower()
    if not value:
        return None
    if not _ACCOUNT_HASH_RE.fullmatch(value):
        return None
    return value


def _sanitize_alias_hashes(raw: Any) -> list[str]:
    if not raw:
        return []
    if isinstance(raw, str):
        items = raw.split(",")
    elif isinstance(raw, list):
        items = raw
    else:
        return []
    result: list[str] = []
    seen: set[str] = set()
    for item in items:
        clean = _sanitize_optional_hash(item)
        if clean and clean not in seen:
            seen.add(clean)
            result.append(clean)
    return result


def _canonical_digest(obj: Any) -> str:
    raw = json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def _empty_vault(account_hash: str) -> dict[str, Any]:
    return {
        "schemaVersion": 1,
        "accountHash": account_hash,
        "updatedAt": _utc_now_iso(),
        "aiInsights": [],
        "aiTranslations": {
            "records": [],
            "skippedSongIDs": [],
        },
        "translatedLyrics": [],
        "userLyricsOverrides": [],
        "listeningHistory": [],
        "playbackBehavior": [],
        "snoozedTracks": {},
        "listeningSessions": [],
    }


def _normalize_vault(raw: dict[str, Any], account_hash: str) -> dict[str, Any]:
    ai_trans = raw.get("aiTranslations")
    if not isinstance(ai_trans, dict):
        ai_trans = {}
    records = ai_trans.get("records") if isinstance(ai_trans.get("records"), list) else []
    skipped = ai_trans.get("skippedSongIDs") if isinstance(ai_trans.get("skippedSongIDs"), list) else []

    snoozed_raw = raw.get("snoozedTracks")
    snoozed: dict[str, Any] = {}
    if isinstance(snoozed_raw, dict):
        for k, v in snoozed_raw.items():
            key = str(k or "").strip()
            if key and v is not None:
                snoozed[key] = v

    return {
        "schemaVersion": int(raw.get("schemaVersion") or 1),
        "accountHash": account_hash,
        "updatedAt": str(raw.get("updatedAt") or _utc_now_iso()),
        "aiInsights": [x for x in (raw.get("aiInsights") or []) if isinstance(x, dict)],
        "aiTranslations": {
            "records": [x for x in records if isinstance(x, dict)],
            "skippedSongIDs": sorted({str(x).strip() for x in skipped if str(x).strip()}),
        },
        "translatedLyrics": [x for x in (raw.get("translatedLyrics") or []) if isinstance(x, dict)],
        "userLyricsOverrides": [x for x in (raw.get("userLyricsOverrides") or []) if isinstance(x, dict)],
        "listeningHistory": [x for x in (raw.get("listeningHistory") or []) if isinstance(x, dict)],
        "playbackBehavior": [x for x in (raw.get("playbackBehavior") or []) if isinstance(x, dict)],
        "snoozedTracks": snoozed,
        "listeningSessions": [x for x in (raw.get("listeningSessions") or []) if isinstance(x, dict)],
    }


def _counts_for_vault(vault: dict[str, Any]) -> dict[str, int]:
    trans = vault.get("aiTranslations") if isinstance(vault.get("aiTranslations"), dict) else {}
    return {
        "aiInsights": len(vault.get("aiInsights") or []),
        "aiTranslations": len(trans.get("records") or []),
        "skippedLyrics": len(trans.get("skippedSongIDs") or []),
        "translatedLyrics": len(vault.get("translatedLyrics") or []),
        "userLyricsOverrides": len(vault.get("userLyricsOverrides") or []),
        "listeningHistory": len(vault.get("listeningHistory") or []),
        "playbackBehavior": len(vault.get("playbackBehavior") or []),
        "snoozedTracks": len(vault.get("snoozedTracks") or {}),
        "listeningSessions": len(vault.get("listeningSessions") or []),
    }


def _merge_by_key_and_timestamp(
    existing_items: list[dict[str, Any]],
    incoming_items: list[dict[str, Any]],
    key_fn: Any,
    ts_fn: Any,
) -> list[dict[str, Any]]:
    by_key: dict[str, dict[str, Any]] = {}
    for item in existing_items:
        k = key_fn(item)
        if k:
            by_key[k] = item
    for item in incoming_items:
        k = key_fn(item)
        if not k:
            continue
        prev = by_key.get(k)
        if prev is None:
            by_key[k] = item
        elif ts_fn(item) > ts_fn(prev):
            by_key[k] = item
    return [by_key[k] for k in sorted(by_key.keys())]


def _merge_history(
    existing_items: list[dict[str, Any]],
    incoming_items: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    by_id: dict[str, dict[str, Any]] = {}
    for item in existing_items:
        sid = str(item.get("id") or "").strip()
        if sid:
            by_id[sid] = dict(item)

    for item in incoming_items:
        sid = str(item.get("id") or "").strip()
        if not sid:
            continue
        prev = by_id.get(sid)
        if prev is None:
            by_id[sid] = dict(item)
            continue
        merged = dict(prev)
        prev_ts = _parse_iso_timestamp(prev.get("lastPlayedAt"))
        inc_ts = _parse_iso_timestamp(item.get("lastPlayedAt"))
        if inc_ts > prev_ts:
            merged.update(item)
        merged["playCount"] = max(int(prev.get("playCount") or 1), int(item.get("playCount") or 1))
        if not merged.get("artworkIdentifier") and item.get("artworkIdentifier"):
            merged["artworkIdentifier"] = item["artworkIdentifier"]
        if not merged.get("suffix") and item.get("suffix"):
            merged["suffix"] = item["suffix"]
        if not merged.get("bitRate") and item.get("bitRate"):
            merged["bitRate"] = item["bitRate"]
        by_id[sid] = merged

    ordered = sorted(by_id.values(), key=lambda x: _parse_iso_timestamp(x.get("lastPlayedAt")), reverse=True)
    return ordered[:_MAX_HISTORY]


def _behavior_activity_ts(item: dict[str, Any]) -> float:
    return max(
        _parse_iso_timestamp(item.get("lastPlayedAt")),
        _parse_iso_timestamp(item.get("lastCompletedAt")),
        _parse_iso_timestamp(item.get("lastSkippedAt")),
    )


def _merge_behavior(
    existing_items: list[dict[str, Any]],
    incoming_items: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    by_id: dict[str, dict[str, Any]] = {}
    for item in existing_items:
        sid = str(item.get("id") or "").strip()
        if sid:
            by_id[sid] = dict(item)

    for item in incoming_items:
        sid = str(item.get("id") or "").strip()
        if not sid:
            continue
        prev = by_id.get(sid)
        if prev is None:
            by_id[sid] = dict(item)
            continue
        merged = dict(prev)
        if _behavior_activity_ts(item) > _behavior_activity_ts(prev):
            for field in ("title", "artist", "album", "duration", "artworkIdentifier"):
                if item.get(field) not in (None, "", 0):
                    merged[field] = item[field]

        for count_field in (
            "playCount",
            "completionCount",
            "skipCount",
            "automaticPlayCount",
            "automaticCompletionCount",
        ):
            pv = prev.get(count_field)
            iv = item.get(count_field)
            if pv is not None or iv is not None:
                merged[count_field] = max(int(pv or 0), int(iv or 0))

        for ts_field in ("lastPlayedAt", "lastCompletedAt", "lastSkippedAt"):
            pv = prev.get(ts_field)
            iv = item.get(ts_field)
            if pv is None:
                if iv is not None:
                    merged[ts_field] = iv
            elif iv is not None and _parse_iso_timestamp(iv) > _parse_iso_timestamp(pv):
                merged[ts_field] = iv

        skips_a = prev.get("earlySkips") if isinstance(prev.get("earlySkips"), list) else []
        skips_b = item.get("earlySkips") if isinstance(item.get("earlySkips"), list) else []
        if skips_a or skips_b:
            deduped = sorted(
                {str(x): x for x in (skips_a + skips_b)}.values(),
                key=_parse_iso_timestamp,
            )
            merged["earlySkips"] = deduped[-3:]

        by_id[sid] = merged

    ordered = sorted(by_id.values(), key=_behavior_activity_ts, reverse=True)
    return ordered[:_MAX_BEHAVIOR]


def _merge_sessions(
    existing_items: list[dict[str, Any]],
    incoming_items: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    by_id: dict[str, dict[str, Any]] = {}
    for item in existing_items:
        sid = str(item.get("id") or "").strip()
        if sid:
            by_id[sid] = item
    for item in incoming_items:
        sid = str(item.get("id") or "").strip()
        if sid and sid not in by_id:
            by_id[sid] = item
    ordered = sorted(by_id.values(), key=lambda x: _parse_iso_timestamp(x.get("startedAt")))
    if len(ordered) > _MAX_SESSIONS:
        ordered = ordered[-_MAX_SESSIONS:]
    return ordered


def _vault_content_signature(vault: dict[str, Any]) -> str:
    content = {k: v for k, v in vault.items() if k != "updatedAt"}
    return _canonical_digest(content)


def merge_vault_payloads(
    existing: dict[str, Any] | None,
    incoming_raw: dict[str, Any],
    account_hash: str,
) -> tuple[dict[str, Any], bool, bool]:
    """
    Non-destructively merges `incoming_raw` into `existing`.

    Returns `(merged_vault, server_changed, client_needs_pull)`:
    - `server_changed`: True if the NAS vault gained new or newer data.
    - `client_needs_pull`: True if the merged vault contains data that was
      missing or older in `incoming_raw` (e.g. a freshly reinstalled iPhone).
    """
    base = _normalize_vault(existing, account_hash) if existing is not None else _empty_vault(account_hash)
    incoming = _normalize_vault(incoming_raw, account_hash)

    base_sig = _vault_content_signature(base) if existing is not None else ""
    incoming_sig = _vault_content_signature(incoming)

    merged_insights = _merge_by_key_and_timestamp(
        base["aiInsights"],
        incoming["aiInsights"],
        key_fn=lambda x: str((x.get("record") or {}).get("targetKey") or "").strip(),
        ts_fn=lambda x: _parse_iso_timestamp((x.get("record") or {}).get("generatedAt")),
    )

    merged_trans_records = _merge_by_key_and_timestamp(
        base["aiTranslations"]["records"],
        incoming["aiTranslations"]["records"],
        key_fn=lambda x: str(x.get("songID") or "").strip(),
        ts_fn=lambda x: _parse_iso_timestamp(x.get("translatedAt")),
    )
    translated_ids = {str(x.get("songID") or "").strip() for x in merged_trans_records}
    merged_skipped = sorted(
        (set(base["aiTranslations"]["skippedSongIDs"]) | set(incoming["aiTranslations"]["skippedSongIDs"]))
        - translated_ids
    )

    merged_translated_lyrics = _merge_by_key_and_timestamp(
        base["translatedLyrics"],
        incoming["translatedLyrics"],
        key_fn=lambda x: str(x.get("songID") or "").strip(),
        ts_fn=lambda x: _parse_iso_timestamp(x.get("savedAt")),
    )

    merged_overrides = _merge_by_key_and_timestamp(
        base["userLyricsOverrides"],
        incoming["userLyricsOverrides"],
        key_fn=lambda x: str(x.get("songID") or "").strip(),
        ts_fn=lambda x: _parse_iso_timestamp(x.get("savedAt")),
    )

    merged_history = _merge_history(base["listeningHistory"], incoming["listeningHistory"])
    merged_behavior = _merge_behavior(base["playbackBehavior"], incoming["playbackBehavior"])

    merged_snoozes: dict[str, Any] = dict(base["snoozedTracks"])
    for sid, expires in incoming["snoozedTracks"].items():
        prev_exp = merged_snoozes.get(sid)
        if prev_exp is None or _parse_iso_timestamp(expires) > _parse_iso_timestamp(prev_exp):
            merged_snoozes[sid] = expires

    merged_sessions = _merge_sessions(base["listeningSessions"], incoming["listeningSessions"])

    merged = {
        "schemaVersion": max(base["schemaVersion"], incoming["schemaVersion"], 1),
        "accountHash": account_hash,
        "updatedAt": base["updatedAt"],
        "aiInsights": merged_insights,
        "aiTranslations": {
            "records": merged_trans_records,
            "skippedSongIDs": merged_skipped,
        },
        "translatedLyrics": merged_translated_lyrics,
        "userLyricsOverrides": merged_overrides,
        "listeningHistory": merged_history,
        "playbackBehavior": merged_behavior,
        "snoozedTracks": merged_snoozes,
        "listeningSessions": merged_sessions,
    }

    merged_sig = _vault_content_signature(merged)
    server_changed = existing is None or merged_sig != base_sig
    client_needs_pull = merged_sig != incoming_sig

    if server_changed:
        merged["updatedAt"] = _utc_now_iso()

    return merged, server_changed, client_needs_pull


class PersonalVaultStore:
    def __init__(self, data_dir: Path) -> None:
        self.vault_root = data_dir / "vault"
        self._lock = threading.Lock()

    def _account_dir(self, account_hash: str) -> Path:
        return self.vault_root / _sanitize_account_hash(account_hash)

    def _vault_path(self, account_hash: str) -> Path:
        return self._account_dir(account_hash) / "vault.json.gz"

    def _manifest_path(self, account_hash: str) -> Path:
        return self._account_dir(account_hash) / "manifest.json"

    def _snapshots_dir(self, account_hash: str) -> Path:
        return self._account_dir(account_hash) / "snapshots"

    def _user_slots_path(self) -> Path:
        return self.vault_root / "user_slots.json"

    def _load_user_slots_unlocked(self) -> dict[str, str]:
        path = self._user_slots_path()
        if not path.exists():
            return {}
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            slots = raw.get("slots") if isinstance(raw, dict) else None
            if not isinstance(slots, dict):
                return {}
            result: dict[str, str] = {}
            for k, v in slots.items():
                ck = _sanitize_optional_hash(k)
                cv = _sanitize_optional_hash(v)
                if ck and cv:
                    result[ck] = cv
            return result
        except Exception:
            return {}

    def _bind_user_slot_unlocked(self, user_slot_key: str | None, canonical_hash: str) -> None:
        clean_slot = _sanitize_optional_hash(user_slot_key)
        if not clean_slot:
            return
        slots = self._load_user_slots_unlocked()
        if slots.get(clean_slot) == canonical_hash:
            return
        slots[clean_slot] = canonical_hash
        payload = {
            "schemaVersion": 1,
            "updatedAt": _utc_now_iso(),
            "slots": slots,
        }
        self._atomic_write_bytes(
            self._user_slots_path(),
            json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True).encode("utf-8"),
        )

    def _resolve_account_hash_unlocked(
        self,
        account_hash: str,
        user_slot_key: str | None = None,
        alias_hashes: Any = None,
        bind_on_write: bool = False,
    ) -> str:
        clean = _sanitize_account_hash(account_hash)
        clean_slot = _sanitize_optional_hash(user_slot_key)
        clean_aliases = _sanitize_alias_hashes(alias_hashes)
        slots = self._load_user_slots_unlocked() if clean_slot else {}

        # 1. Bound user slot always resolves to the user's established canonical NAS vault,
        #    regardless of which network URL (LAN IP / Tailscale / public domain) the app used to sign in.
        if clean_slot:
            mapped = slots.get(clean_slot)
            if mapped and self._vault_path(mapped).exists():
                return mapped

        # 2. Direct existing vault for requested accountHash.
        if self._vault_path(clean).exists():
            if clean_slot:
                self._bind_user_slot_unlocked(clean_slot, clean)
            return clean

        # 3. Existing vault under an alternate route hash for the same user.
        for alias in clean_aliases:
            if self._vault_path(alias).exists():
                if clean_slot:
                    self._bind_user_slot_unlocked(clean_slot, alias)
                return alias

        # 4. New vault slot (bind userSlotKey only when actually writing a vault).
        if clean_slot and bind_on_write:
            self._bind_user_slot_unlocked(clean_slot, clean)
        return clean

    @staticmethod
    def _atomic_write_bytes(path: Path, data: bytes) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(data)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise

    def _read_vault_unlocked(self, account_hash: str) -> dict[str, Any] | None:
        path = self._vault_path(account_hash)
        if path.exists():
            try:
                raw = gzip.decompress(path.read_bytes())
                decoded = json.loads(raw.decode("utf-8"))
                if isinstance(decoded, dict):
                    return decoded
            except Exception:
                pass
        # Automatic corruption recovery: fall back to newest valid rolling snapshot if primary file is damaged.
        sdir = self._snapshots_dir(account_hash)
        if sdir.exists():
            snapshots = sorted(
                [p for p in sdir.iterdir() if p.is_file() and p.name.endswith(".json.gz")],
                key=lambda p: p.name,
                reverse=True,
            )
            for snap in snapshots:
                try:
                    raw = gzip.decompress(snap.read_bytes())
                    decoded = json.loads(raw.decode("utf-8"))
                    if isinstance(decoded, dict):
                        return decoded
                except Exception:
                    continue
        return None

    def _snapshot_count_unlocked(self, account_hash: str) -> int:
        sdir = self._snapshots_dir(account_hash)
        if not sdir.exists():
            return 0
        return sum(1 for p in sdir.iterdir() if p.is_file() and p.name.endswith(".json.gz"))

    def _create_rolling_snapshot_unlocked(self, account_hash: str) -> None:
        current_path = self._vault_path(account_hash)
        if not current_path.exists():
            return
        raw_gz = current_path.read_bytes()
        sdir = self._snapshots_dir(account_hash)
        sdir.mkdir(parents=True, exist_ok=True)
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")
        short_hash = hashlib.sha256(raw_gz).hexdigest()[:8]
        snap_path = sdir / f"{stamp}-{short_hash}.json.gz"
        if not snap_path.exists():
            self._atomic_write_bytes(snap_path, raw_gz)

        snapshots = sorted(
            [p for p in sdir.iterdir() if p.is_file() and p.name.endswith(".json.gz")],
            key=lambda p: p.name,
        )
        excess = len(snapshots) - _MAX_SNAPSHOTS
        for stale in snapshots[: max(excess, 0)]:
            stale.unlink(missing_ok=True)

    def get_manifest(
        self,
        account_hash: str,
        user_slot_key: str | None = None,
        alias_hashes: Any = None,
    ) -> dict[str, Any]:
        with self._lock:
            clean = self._resolve_account_hash_unlocked(
                account_hash,
                user_slot_key=user_slot_key,
                alias_hashes=alias_hashes,
                bind_on_write=False,
            )
            mpath = self._manifest_path(clean)
            if mpath.exists():
                try:
                    data = json.loads(mpath.read_text(encoding="utf-8"))
                    if isinstance(data, dict):
                        data["snapshotCount"] = self._snapshot_count_unlocked(clean)
                        return data
                except Exception:
                    pass
            return {
                "status": "empty",
                "accountHash": clean,
                "schemaVersion": 1,
                "updatedAt": None,
                "sizeBytes": 0,
                "compressedBytes": 0,
                "sha256": "",
                "snapshotCount": 0,
                "counts": _counts_for_vault(_empty_vault(clean)),
            }

    def read_vault_json_bytes(
        self,
        account_hash: str,
        user_slot_key: str | None = None,
        alias_hashes: Any = None,
    ) -> bytes | None:
        with self._lock:
            clean = self._resolve_account_hash_unlocked(
                account_hash,
                user_slot_key=user_slot_key,
                alias_hashes=alias_hashes,
                bind_on_write=False,
            )
            path = self._vault_path(clean)
            if path.exists():
                try:
                    raw = gzip.decompress(path.read_bytes())
                    json.loads(raw.decode("utf-8"))
                    return raw
                except Exception:
                    pass
            recovered = self._read_vault_unlocked(clean)
            if recovered is None:
                return None
            return json.dumps(recovered, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    def sync_vault(
        self,
        account_hash: str,
        incoming_payload: dict[str, Any],
        device_model: str = "",
        app_version: str = "",
        user_slot_key: str | None = None,
        alias_hashes: Any = None,
    ) -> dict[str, Any]:
        with self._lock:
            clean = self._resolve_account_hash_unlocked(
                account_hash,
                user_slot_key=user_slot_key,
                alias_hashes=alias_hashes,
                bind_on_write=True,
            )
            existing = self._read_vault_unlocked(clean)
            merged, server_changed, client_needs_pull = merge_vault_payloads(
                existing=existing,
                incoming_raw=incoming_payload,
                account_hash=clean,
            )

            vpath = self._vault_path(clean)
            mpath = self._manifest_path(clean)

            if server_changed or not vpath.exists():
                if existing is not None and server_changed:
                    self._create_rolling_snapshot_unlocked(clean)

                json_bytes = json.dumps(merged, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
                gz_bytes = gzip.compress(json_bytes, compresslevel=6)
                self._atomic_write_bytes(vpath, gz_bytes)

                manifest = {
                    "status": "ok",
                    "accountHash": clean,
                    "schemaVersion": merged["schemaVersion"],
                    "updatedAt": merged["updatedAt"],
                    "sizeBytes": len(json_bytes),
                    "compressedBytes": len(gz_bytes),
                    "sha256": hashlib.sha256(json_bytes).hexdigest(),
                    "snapshotCount": self._snapshot_count_unlocked(clean),
                    "lastDeviceModel": device_model or "iPhone",
                    "lastAppVersion": app_version or "",
                    "counts": _counts_for_vault(merged),
                }
                self._atomic_write_bytes(
                    mpath,
                    json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8"),
                )
            else:
                manifest = self.get_manifest_unlocked(clean, merged)

            return {
                "status": "ok",
                "serverChanged": server_changed,
                "clientNeedsPull": client_needs_pull,
                "manifest": manifest,
            }

    def get_manifest_unlocked(self, clean: str, fallback_vault: dict[str, Any]) -> dict[str, Any]:
        mpath = self._manifest_path(clean)
        if mpath.exists():
            try:
                data = json.loads(mpath.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    data["snapshotCount"] = self._snapshot_count_unlocked(clean)
                    return data
            except Exception:
                pass
        vpath = self._vault_path(clean)
        gz_len = vpath.stat().st_size if vpath.exists() else 0
        json_bytes = json.dumps(fallback_vault, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        return {
            "status": "ok",
            "accountHash": clean,
            "schemaVersion": fallback_vault.get("schemaVersion", 1),
            "updatedAt": fallback_vault.get("updatedAt"),
            "sizeBytes": len(json_bytes),
            "compressedBytes": gz_len,
            "sha256": hashlib.sha256(json_bytes).hexdigest(),
            "snapshotCount": self._snapshot_count_unlocked(clean),
            "counts": _counts_for_vault(fallback_vault),
        }

    def global_summary(self) -> dict[str, Any]:
        with self._lock:
            if not self.vault_root.exists():
                return {"accountCount": 0, "totalAIInsights": 0, "totalTranslations": 0, "totalUserLyrics": 0}
            accounts = 0
            total_insights = 0
            total_translations = 0
            total_user_lyrics = 0
            latest_updated: str | None = None
            for child in self.vault_root.iterdir():
                if not child.is_dir():
                    continue
                mpath = child / "manifest.json"
                if not mpath.exists():
                    continue
                try:
                    m = json.loads(mpath.read_text(encoding="utf-8"))
                    accounts += 1
                    counts = m.get("counts") or {}
                    total_insights += int(counts.get("aiInsights") or 0)
                    total_translations += int(counts.get("aiTranslations") or 0)
                    total_user_lyrics += int(counts.get("userLyricsOverrides") or 0)
                    upd = m.get("updatedAt")
                    if upd and (latest_updated is None or str(upd) > latest_updated):
                        latest_updated = str(upd)
                except Exception:
                    continue
            return {
                "accountCount": accounts,
                "totalAIInsights": total_insights,
                "totalTranslations": total_translations,
                "totalUserLyrics": total_user_lyrics,
                "latestUpdatedAt": latest_updated,
            }
