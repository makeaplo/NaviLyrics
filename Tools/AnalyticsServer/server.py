#!/usr/bin/env python3
"""
NaviLyrics Self-Hosted Analytics & Diagnostics Receiver (Zero-Dependency Python 3).

Runs cleanly on QNAP Container Station / Docker / any Python 3.10+ host.
Stores incoming batches into SQLite (/data/analytics.db) and appends daily JSONL
archives (/data/logs/YYYY-MM-DD.jsonl) for easy inspection or AI analysis.
"""

from __future__ import annotations

import atexit
from collections import defaultdict
import datetime as dt
import gzip
import io
import json
import os
import re
import signal
import sqlite3
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

_SERVER_DIR = str(Path(__file__).resolve().parent)
if _SERVER_DIR not in sys.path:
    sys.path.insert(0, _SERVER_DIR)

from apple_history import AppleReunionStore  # noqa: E402
from muse_pack import MusePackStore  # noqa: E402
from vault_store import PersonalVaultStore  # noqa: E402

HOST = os.environ.get("NAVILYRICS_HOST", "0.0.0.0")
PORT = int(os.environ.get("NAVILYRICS_PORT", "8787"))
DATA_DIR = Path(os.environ.get("NAVILYRICS_DATA_DIR", "/data"))
INGEST_TOKEN = os.environ.get("NAVILYRICS_INGEST_TOKEN", "").strip()
MAX_BODY_BYTES = int(os.environ.get("NAVILYRICS_MAX_BODY_BYTES", str(2 * 1024 * 1024)))
MAX_MUSE_IMPORT_BYTES = int(os.environ.get("NAVILYRICS_MAX_MUSE_IMPORT_BYTES", str(128 * 1024 * 1024)))
MAX_VAULT_BYTES = int(os.environ.get("NAVILYRICS_MAX_VAULT_BYTES", str(32 * 1024 * 1024)))
SERVER_VERSION = "0.9.0"
SCHEMA_MIGRATION = 4
CAPABILITIES = [
    "track_issues",
    "diag_dedupe",
    "session_v07",
    "dashboard_v1",
    "muse_pack_v1",
    "muse_pack_v2_rich",
    "vault_backup_v1",
    "vault_user_slots_v2",
    "shadow_eval_v1",
    "apple_reunion_v1",
]
DASHBOARD_HTML_PATH = Path(__file__).resolve().with_name("dashboard.html")

_MUSE_STORE_LOCK = threading.Lock()
_MUSE_STORE_INSTANCE: MusePackStore | None = None
_MUSE_STORE_DIR: Path | None = None

_VAULT_STORE_LOCK = threading.Lock()
_VAULT_STORE_INSTANCE: PersonalVaultStore | None = None
_VAULT_STORE_DIR: Path | None = None

_REUNION_STORE_LOCK = threading.Lock()
_REUNION_STORE_INSTANCE: AppleReunionStore | None = None
_REUNION_STORE_DIR: Path | None = None


def get_muse_store() -> MusePackStore:
    global _MUSE_STORE_INSTANCE, _MUSE_STORE_DIR
    with _MUSE_STORE_LOCK:
        if _MUSE_STORE_INSTANCE is None or _MUSE_STORE_DIR != DATA_DIR:
            _MUSE_STORE_INSTANCE = MusePackStore(DATA_DIR)
            _MUSE_STORE_DIR = DATA_DIR
        return _MUSE_STORE_INSTANCE


def get_reunion_store() -> AppleReunionStore:
    global _REUNION_STORE_INSTANCE, _REUNION_STORE_DIR
    with _REUNION_STORE_LOCK:
        if _REUNION_STORE_INSTANCE is None or _REUNION_STORE_DIR != DATA_DIR:
            _REUNION_STORE_INSTANCE = AppleReunionStore(DATA_DIR)
            _REUNION_STORE_DIR = DATA_DIR
        return _REUNION_STORE_INSTANCE


def _current_session_play_counts() -> dict[str, int]:
    play_counts: dict[str, int] = {}
    try:
        with DB_LOCK:
            for sid, cnt in DB_CONN.execute(
                "SELECT song_id, COUNT(*) FROM listening_sessions WHERE song_id != '' GROUP BY song_id"
            ):
                if sid:
                    play_counts[str(sid)] = int(cnt)
    except Exception:
        pass
    return play_counts


def _current_muse_tracks() -> list[dict[str, Any]] | None:
    try:
        raw = get_muse_store().read_tracks_bytes()
        if raw:
            parsed = json.loads(raw.decode("utf-8"))
            if isinstance(parsed, list):
                return parsed
    except Exception:
        pass
    return None


def get_vault_store() -> PersonalVaultStore:
    global _VAULT_STORE_INSTANCE, _VAULT_STORE_DIR
    with _VAULT_STORE_LOCK:
        if _VAULT_STORE_INSTANCE is None or _VAULT_STORE_DIR != DATA_DIR:
            _VAULT_STORE_INSTANCE = PersonalVaultStore(DATA_DIR)
            _VAULT_STORE_DIR = DATA_DIR
        return _VAULT_STORE_INSTANCE

DB_LOCK = threading.Lock()
_BATCHES_SINCE_CHECKPOINT = 0
_WAL_CHECKPOINT_INTERVAL = 50
_JSONL_RETENTION_DAYS = 30


def _gunzip_bounded(raw: bytes, max_bytes: int) -> bytes:
    """Decompresses gzip payloads with a strict output cap to prevent zip-bomb OOM."""
    chunks: list[bytes] = []
    total = 0
    with gzip.GzipFile(fileobj=io.BytesIO(raw), mode="rb") as gz:
        while True:
            chunk = gz.read(65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise OverflowError(f"Decompressed payload exceeds {max_bytes} bytes")
            chunks.append(chunk)
    return b"".join(chunks)


def checkpoint_and_close_db() -> None:
    try:
        with DB_LOCK:
            if "DB_CONN" in globals() and DB_CONN is not None:
                DB_CONN.execute("PRAGMA wal_checkpoint(TRUNCATE);")
                DB_CONN.close()
    except Exception:
        pass


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def init_storage() -> sqlite3.Connection:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    (DATA_DIR / "logs").mkdir(parents=True, exist_ok=True)
    db_path = DATA_DIR / "analytics.db"
    conn = sqlite3.connect(str(db_path), check_same_thread=False)
    conn.execute("PRAGMA busy_timeout=5000;")
    conn.execute("PRAGMA synchronous=NORMAL;")
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA journal_size_limit=2097152;")
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    except Exception:
        pass
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS batches (
            batch_id TEXT PRIMARY KEY,
            received_at TEXT NOT NULL,
            sent_at TEXT,
            device_id TEXT,
            app_version TEXT,
            build_number TEXT,
            os_version TEXT,
            device_model TEXT,
            trigger_source TEXT,
            ui_event_count INTEGER NOT NULL DEFAULT 0,
            session_count INTEGER NOT NULL DEFAULT 0,
            diagnostic_count INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS ui_events (
            id TEXT PRIMARY KEY,
            batch_id TEXT NOT NULL,
            device_id TEXT,
            timestamp TEXT NOT NULL,
            name TEXT NOT NULL,
            screen TEXT NOT NULL,
            properties_json TEXT
        );

        CREATE TABLE IF NOT EXISTS listening_sessions (
            id TEXT PRIMARY KEY,
            batch_id TEXT NOT NULL,
            device_id TEXT,
            started_at TEXT NOT NULL,
            ended_at TEXT NOT NULL,
            song_id TEXT NOT NULL,
            title TEXT NOT NULL,
            artist TEXT NOT NULL,
            album TEXT NOT NULL,
            duration_seconds REAL NOT NULL,
            played_seconds REAL NOT NULL,
            completion_ratio REAL NOT NULL,
            hour_of_day INTEGER NOT NULL,
            day_of_week INTEGER NOT NULL,
            is_weekend INTEGER NOT NULL,
            source_context TEXT NOT NULL,
            was_skipped INTEGER NOT NULL,
            was_completed INTEGER NOT NULL,
            network_type TEXT NOT NULL,
            crossfade_used INTEGER NOT NULL,
            bpm INTEGER,
            bit_rate INTEGER,
            sampling_rate INTEGER,
            bit_depth INTEGER,
            suffix TEXT,
            genre TEXT,
            year INTEGER,
            playback_rate REAL NOT NULL DEFAULT 1.0,
            seek_count INTEGER NOT NULL DEFAULT 0,
            pause_count INTEGER NOT NULL DEFAULT 0,
            skip_position_seconds REAL,
            is_heartbeat_mode INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS diagnostic_logs (
            row_id INTEGER PRIMARY KEY AUTOINCREMENT,
            event_id TEXT,
            batch_id TEXT NOT NULL,
            device_id TEXT,
            timestamp TEXT NOT NULL,
            category TEXT NOT NULL,
            event TEXT NOT NULL,
            fields_json TEXT
        );

        CREATE TABLE IF NOT EXISTS track_issues (
            id TEXT PRIMARY KEY,
            created_at TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'open',
            resolved_at TEXT,
            resolution_note TEXT,
            device_id TEXT,
            song_id TEXT NOT NULL,
            title TEXT NOT NULL,
            artist TEXT NOT NULL,
            album TEXT NOT NULL,
            suffix TEXT,
            bit_rate INTEGER,
            duration_seconds REAL,
            progress_seconds REAL,
            issue_type TEXT NOT NULL,
            issue_label TEXT,
            note TEXT
        );

        CREATE TABLE IF NOT EXISTS shadow_evaluations (
            id TEXT PRIMARY KEY,
            batch_id TEXT NOT NULL,
            device_id TEXT,
            created_at TEXT NOT NULL,
            experiment_id TEXT NOT NULL,
            experiment_name TEXT NOT NULL,
            prod_engine TEXT NOT NULL,
            shadow_engine TEXT NOT NULL,
            steer_mode TEXT NOT NULL,
            trigger_source TEXT NOT NULL,
            seed_song_id TEXT,
            seed_title TEXT,
            seed_artist TEXT,
            session_window_size INTEGER NOT NULL DEFAULT 0,
            candidate_count INTEGER NOT NULL DEFAULT 0,
            overlap_count INTEGER NOT NULL DEFAULT 0,
            replaced_count INTEGER NOT NULL DEFAULT 0,
            prod_metrics_json TEXT NOT NULL,
            shadow_metrics_json TEXT NOT NULL,
            prod_tracks_json TEXT NOT NULL,
            shadow_tracks_json TEXT NOT NULL,
            elapsed_ms REAL NOT NULL DEFAULT 0,
            verdict TEXT NOT NULL DEFAULT 'pending',
            verdict_note TEXT,
            verdict_at TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_ui_events_name ON ui_events(name);
        CREATE INDEX IF NOT EXISTS idx_sessions_started ON listening_sessions(started_at);
        CREATE INDEX IF NOT EXISTS idx_sessions_hour ON listening_sessions(hour_of_day);
        CREATE INDEX IF NOT EXISTS idx_diag_category ON diagnostic_logs(category, event);
        CREATE INDEX IF NOT EXISTS idx_track_issues_status ON track_issues(status, created_at);
        CREATE INDEX IF NOT EXISTS idx_shadow_eval_exp ON shadow_evaluations(experiment_id, created_at);
        """
    )
    existing_cols = {
        row[1] for row in conn.execute("PRAGMA table_info(listening_sessions)").fetchall()
    }
    session_migrations = [
        ("bpm", "INTEGER"),
        ("bit_rate", "INTEGER"),
        ("sampling_rate", "INTEGER"),
        ("bit_depth", "INTEGER"),
        ("suffix", "TEXT"),
        ("genre", "TEXT"),
        ("year", "INTEGER"),
        ("playback_rate", "REAL NOT NULL DEFAULT 1.0"),
        ("seek_count", "INTEGER NOT NULL DEFAULT 0"),
        ("pause_count", "INTEGER NOT NULL DEFAULT 0"),
        ("skip_position_seconds", "REAL"),
        ("is_heartbeat_mode", "INTEGER NOT NULL DEFAULT 0"),
        ("is_auto_advanced", "INTEGER NOT NULL DEFAULT 0"),
    ]
    for col_name, col_type in session_migrations:
        if col_name not in existing_cols:
            conn.execute(f"ALTER TABLE listening_sessions ADD COLUMN {col_name} {col_type}")

    diag_cols = {
        row[1] for row in conn.execute("PRAGMA table_info(diagnostic_logs)").fetchall()
    }
    if "event_id" not in diag_cols:
        conn.execute("ALTER TABLE diagnostic_logs ADD COLUMN event_id TEXT")
    conn.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_diag_event_id ON diagnostic_logs(event_id) WHERE event_id IS NOT NULL"
    )

    # Idempotently backfill historical track_issue_flag events from ui_events into track_issues.
    legacy_flags = conn.execute(
        "SELECT id, device_id, timestamp, properties_json FROM ui_events WHERE name = 'track_issue_flag'"
    ).fetchall()
    for ev_id, dev_id, ev_ts, props_raw in legacy_flags:
        try:
            props = json.loads(props_raw or "{}")
        except Exception:
            continue
        if not isinstance(props, dict) or not props.get("songID"):
            continue

        def _f(v: Any) -> float | None:
            try:
                return float(v) if v not in (None, "") else None
            except Exception:
                return None

        def _i(v: Any) -> int | None:
            try:
                return int(v) if v not in (None, "") else None
            except Exception:
                return None

        conn.execute(
            """
            INSERT OR IGNORE INTO track_issues (
                id, created_at, status, device_id, song_id, title, artist, album,
                suffix, bit_rate, duration_seconds, progress_seconds,
                issue_type, issue_label, note
            ) VALUES (?, ?, 'open', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                str(ev_id),
                str(ev_ts),
                str(dev_id or "unknown"),
                str(props.get("songID") or ""),
                str(props.get("title") or ""),
                str(props.get("artist") or ""),
                str(props.get("album") or ""),
                str(props.get("suffix") or "") or None,
                _i(props.get("bitRate")),
                _f(props.get("durationSeconds")),
                _f(props.get("progressSeconds")),
                str(props.get("issueType") or "other"),
                str(props.get("issueLabel") or ""),
                str(props.get("note") or ""),
            ),
        )
    conn.commit()
    return conn


DB_CONN = init_storage()


def append_jsonl(payload: dict[str, Any], received_at: str) -> None:
    day = received_at[:10]
    logs_dir = DATA_DIR / "logs"
    logs_dir.mkdir(parents=True, exist_ok=True)
    log_path = logs_dir / f"{day}.jsonl"
    record = {"receivedAt": received_at, **payload}
    with log_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, ensure_ascii=False) + "\n")
    _prune_old_jsonl_logs(logs_dir)


def _prune_old_jsonl_logs(logs_dir: Path) -> None:
    try:
        cutoff = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=_JSONL_RETENTION_DAYS)).strftime("%Y-%m-%d")
        for p in logs_dir.iterdir():
            if p.is_file() and p.name.endswith(".jsonl") and len(p.name) == 16 and p.name[:10] < cutoff:
                p.unlink(missing_ok=True)
    except Exception:
        pass


def ingest_batch(payload: dict[str, Any]) -> dict[str, Any]:
    received_at = utc_now_iso()
    batch_id = str(payload.get("batchID") or f"batch-{received_at}")
    sent_at = str(payload.get("sentAt") or received_at)
    trigger = str(payload.get("trigger") or "unknown")
    device = payload.get("device") if isinstance(payload.get("device"), dict) else {}
    device_id = str(device.get("deviceID") or "unknown")
    app_version = str(device.get("appVersion") or "?")
    build_number = str(device.get("buildNumber") or "?")
    os_version = str(device.get("osVersion") or "?")
    device_model = str(device.get("deviceModel") or "iPhone")

    ui_events = payload.get("uiEvents") if isinstance(payload.get("uiEvents"), list) else []
    sessions = payload.get("listeningSessions") if isinstance(payload.get("listeningSessions"), list) else []
    diagnostics = payload.get("diagnosticLogs") if isinstance(payload.get("diagnosticLogs"), list) else []
    shadow_evals = payload.get("shadowEvaluations") if isinstance(payload.get("shadowEvaluations"), list) else []

    with DB_LOCK:
        cur = DB_CONN.cursor()
        cur.execute(
            """
            INSERT OR IGNORE INTO batches (
                batch_id, received_at, sent_at, device_id, app_version,
                build_number, os_version, device_model, trigger_source,
                ui_event_count, session_count, diagnostic_count
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                batch_id,
                received_at,
                sent_at,
                device_id,
                app_version,
                build_number,
                os_version,
                device_model,
                trigger,
                len(ui_events),
                len(sessions),
                len(diagnostics),
            ),
        )

        for ev in ui_events:
            if not isinstance(ev, dict):
                continue
            ev_id = str(ev.get("id") or "")
            ev_ts = str(ev.get("timestamp") or sent_at)
            ev_name = str(ev.get("name") or "")
            ev_props = ev.get("properties") if isinstance(ev.get("properties"), dict) else {}
            cur.execute(
                """
                INSERT OR IGNORE INTO ui_events (
                    id, batch_id, device_id, timestamp, name, screen, properties_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    ev_id,
                    batch_id,
                    device_id,
                    ev_ts,
                    ev_name,
                    str(ev.get("screen") or ""),
                    json.dumps(ev_props, ensure_ascii=False),
                ),
            )
            if ev_name == "track_issue_flag" and ev_props.get("songID"):
                def _to_float(val: Any) -> float | None:
                    try:
                        return float(val) if val not in (None, "") else None
                    except Exception:
                        return None

                def _to_int(val: Any) -> int | None:
                    try:
                        return int(val) if val not in (None, "") else None
                    except Exception:
                        return None

                cur.execute(
                    """
                    INSERT OR IGNORE INTO track_issues (
                        id, created_at, status, device_id, song_id, title, artist, album,
                        suffix, bit_rate, duration_seconds, progress_seconds,
                        issue_type, issue_label, note
                    ) VALUES (?, ?, 'open', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        ev_id or f"issue-{received_at}",
                        ev_ts,
                        device_id,
                        str(ev_props.get("songID") or ""),
                        str(ev_props.get("title") or ""),
                        str(ev_props.get("artist") or ""),
                        str(ev_props.get("album") or ""),
                        str(ev_props.get("suffix") or "") or None,
                        _to_int(ev_props.get("bitRate")),
                        _to_float(ev_props.get("durationSeconds")),
                        _to_float(ev_props.get("progressSeconds")),
                        str(ev_props.get("issueType") or "other"),
                        str(ev_props.get("issueLabel") or ""),
                        str(ev_props.get("note") or ""),
                    ),
                )

        def _opt_int(val: Any) -> int | None:
            try:
                if val in (None, ""):
                    return None
                n = int(val)
                return n if n > 0 else None
            except Exception:
                return None

        def _opt_float(val: Any) -> float | None:
            try:
                if val in (None, ""):
                    return None
                return float(val)
            except Exception:
                return None

        for s in sessions:
            if not isinstance(s, dict):
                continue
            cur.execute(
                """
                INSERT OR IGNORE INTO listening_sessions (
                    id, batch_id, device_id, started_at, ended_at, song_id,
                    title, artist, album, duration_seconds, played_seconds,
                    completion_ratio, hour_of_day, day_of_week, is_weekend,
                    source_context, was_skipped, was_completed, network_type,
                    crossfade_used, bpm, bit_rate, sampling_rate, bit_depth,
                    suffix, genre, year, playback_rate, seek_count,
                    pause_count, skip_position_seconds, is_heartbeat_mode,
                    is_auto_advanced
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    str(s.get("id") or ""),
                    batch_id,
                    device_id,
                    str(s.get("startedAt") or sent_at),
                    str(s.get("endedAt") or sent_at),
                    str(s.get("songID") or ""),
                    str(s.get("title") or ""),
                    str(s.get("artist") or ""),
                    str(s.get("album") or ""),
                    float(s.get("durationSeconds") or 0.0),
                    float(s.get("playedSeconds") or 0.0),
                    float(s.get("completionRatio") or 0.0),
                    int(s.get("hourOfDay") or 0),
                    int(s.get("dayOfWeek") or 1),
                    1 if s.get("isWeekend") else 0,
                    str(s.get("sourceContext") or "unknown"),
                    1 if s.get("wasSkipped") else 0,
                    1 if s.get("wasCompleted") else 0,
                    str(s.get("networkType") or "unknown"),
                    1 if s.get("crossfadeUsed") else 0,
                    _opt_int(s.get("bpm")),
                    _opt_int(s.get("bitRate")),
                    _opt_int(s.get("samplingRate")),
                    _opt_int(s.get("bitDepth")),
                    (str(s.get("suffix")).strip() or None) if s.get("suffix") is not None else None,
                    (str(s.get("genre")).strip() or None) if s.get("genre") is not None else None,
                    _opt_int(s.get("year")),
                    float(s.get("playbackRate") or 1.0),
                    max(int(s.get("seekCount") or 0), 0),
                    max(int(s.get("pauseCount") or 0), 0),
                    _opt_float(s.get("skipPositionSeconds")),
                    1 if s.get("isHeartbeatMode") else 0,
                    1 if s.get("isAutoAdvanced") else 0,
                ),
            )

        for d in diagnostics:
            if not isinstance(d, dict):
                continue
            diag_id = str(d.get("id") or "").strip() or None
            cur.execute(
                """
                INSERT OR IGNORE INTO diagnostic_logs (
                    event_id, batch_id, device_id, timestamp, category, event, fields_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    diag_id,
                    batch_id,
                    device_id,
                    str(d.get("timestamp") or sent_at),
                    str(d.get("category") or ""),
                    str(d.get("event") or ""),
                    json.dumps(d.get("fields") or {}, ensure_ascii=False),
                ),
            )

        for sh in shadow_evals:
            if not isinstance(sh, dict):
                continue
            sh_id = str(sh.get("id") or "").strip()
            if not sh_id:
                continue
            cur.execute(
                """
                INSERT OR IGNORE INTO shadow_evaluations (
                    id, batch_id, device_id, created_at, experiment_id, experiment_name,
                    prod_engine, shadow_engine, steer_mode, trigger_source,
                    seed_song_id, seed_title, seed_artist,
                    session_window_size, candidate_count, overlap_count, replaced_count,
                    prod_metrics_json, shadow_metrics_json, prod_tracks_json, shadow_tracks_json,
                    elapsed_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    sh_id,
                    batch_id,
                    device_id,
                    str(sh.get("createdAt") or sent_at),
                    str(sh.get("experimentID") or "unknown"),
                    str(sh.get("experimentName") or sh.get("experimentID") or "未命名实验"),
                    str(sh.get("prodEngine") or "local-v3"),
                    str(sh.get("shadowEngine") or "shadow"),
                    str(sh.get("steerMode") or "flow"),
                    str(sh.get("trigger") or "heartbeat_replenish"),
                    str(sh.get("seedSongID") or "") or None,
                    str(sh.get("seedTitle") or "") or None,
                    str(sh.get("seedArtist") or "") or None,
                    max(int(sh.get("sessionWindowSize") or 0), 0),
                    max(int(sh.get("candidateCount") or 0), 0),
                    max(int(sh.get("overlapCount") or 0), 0),
                    max(int(sh.get("replacedCount") or 0), 0),
                    json.dumps(sh.get("prodMetrics") or {}, ensure_ascii=False),
                    json.dumps(sh.get("shadowMetrics") or {}, ensure_ascii=False),
                    json.dumps(sh.get("prodTracks") or [], ensure_ascii=False),
                    json.dumps(sh.get("shadowTracks") or [], ensure_ascii=False),
                    float(sh.get("elapsedMs") or 0.0),
                ),
            )

        DB_CONN.commit()
        global _BATCHES_SINCE_CHECKPOINT
        _BATCHES_SINCE_CHECKPOINT += 1
        if _BATCHES_SINCE_CHECKPOINT >= _WAL_CHECKPOINT_INTERVAL:
            _BATCHES_SINCE_CHECKPOINT = 0
            try:
                DB_CONN.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            except Exception:
                pass
        append_jsonl(payload, received_at)

    return {
        "status": "ok",
        "batchID": batch_id,
        "serverVersion": SERVER_VERSION,
        "capabilities": CAPABILITIES,
        "receivedAt": received_at,
        "accepted": {
            "uiEvents": len(ui_events),
            "listeningSessions": len(sessions),
            "diagnosticLogs": len(diagnostics),
            "shadowEvaluations": len(shadow_evals),
        },
    }


def build_summary() -> dict[str, Any]:
    with DB_LOCK:
        cur = DB_CONN.cursor()
        batch_count = cur.execute("SELECT COUNT(*) FROM batches").fetchone()[0]
        ui_count = cur.execute("SELECT COUNT(*) FROM ui_events").fetchone()[0]
        session_count = cur.execute("SELECT COUNT(*) FROM listening_sessions").fetchone()[0]
        diag_count = cur.execute("SELECT COUNT(*) FROM diagnostic_logs").fetchone()[0]
        open_issues = cur.execute("SELECT COUNT(*) FROM track_issues WHERE status = 'open'").fetchone()[0]

        top_ui = [
            {"name": row[0], "count": row[1]}
            for row in cur.execute(
                "SELECT name, COUNT(*) AS c FROM ui_events GROUP BY name ORDER BY c DESC LIMIT 12"
            ).fetchall()
        ]
        hourly = [
            {"hour": row[0], "sessions": row[1]}
            for row in cur.execute(
                "SELECT hour_of_day, COUNT(*) FROM listening_sessions GROUP BY hour_of_day ORDER BY hour_of_day ASC"
            ).fetchall()
        ]
        recent_errors = [
            {
                "timestamp": row[0],
                "category": row[1],
                "event": row[2],
                "fields": json.loads(row[3] or "{}"),
            }
            for row in cur.execute(
                """
                SELECT timestamp, category, event, fields_json
                FROM diagnostic_logs
                WHERE lower(event) LIKE '%fail%' OR lower(event) LIKE '%error%'
                ORDER BY row_id DESC LIMIT 20
                """
            ).fetchall()
        ]

    return {
        "status": "ok",
        "serverTime": utc_now_iso(),
        "totals": {
            "batches": batch_count,
            "uiEvents": ui_count,
            "listeningSessions": session_count,
            "diagnosticLogs": diag_count,
            "openTrackIssues": open_issues,
        },
        "topUIEvents": top_ui,
        "listeningByHour": hourly,
        "recentErrors": recent_errors,
    }


def list_track_issues(status_filter: str = "open") -> dict[str, Any]:
    with DB_LOCK:
        cur = DB_CONN.cursor()
        if status_filter == "all":
            rows = cur.execute(
                """
                SELECT id, created_at, status, resolved_at, resolution_note, song_id,
                       title, artist, album, suffix, bit_rate, duration_seconds,
                       progress_seconds, issue_type, issue_label, note
                FROM track_issues ORDER BY created_at DESC LIMIT 200
                """
            ).fetchall()
        else:
            rows = cur.execute(
                """
                SELECT id, created_at, status, resolved_at, resolution_note, song_id,
                       title, artist, album, suffix, bit_rate, duration_seconds,
                       progress_seconds, issue_type, issue_label, note
                FROM track_issues WHERE status = ? ORDER BY created_at DESC LIMIT 200
                """,
                (status_filter,),
            ).fetchall()

    items = [
        {
            "id": r[0],
            "createdAt": r[1],
            "status": r[2],
            "resolvedAt": r[3],
            "resolutionNote": r[4],
            "songID": r[5],
            "title": r[6],
            "artist": r[7],
            "album": r[8],
            "suffix": r[9],
            "bitRate": r[10],
            "durationSeconds": r[11],
            "progressSeconds": r[12],
            "issueType": r[13],
            "issueLabel": r[14],
            "note": r[15],
        }
        for r in rows
    ]
    return {"status": "ok", "filter": status_filter, "count": len(items), "issues": items}


def resolve_track_issues(issue_ids: list[str], status: str = "resolved", note: str = "") -> dict[str, Any]:
    now = utc_now_iso()
    clean_status = status if status in ("resolved", "ignored", "open") else "resolved"
    updated = 0
    with DB_LOCK:
        cur = DB_CONN.cursor()
        for iid in issue_ids:
            cur.execute(
                "UPDATE track_issues SET status = ?, resolved_at = ?, resolution_note = ? WHERE id = ?",
                (clean_status, now, note, str(iid)),
            )
            updated += cur.rowcount
        DB_CONN.commit()
    return {"status": "ok", "updated": updated, "newStatus": clean_status}


_ARTIST_SPLIT_RE = re.compile(
    r"\s*(?:feat\.|ft\.|featuring|with|/|∕|、|，|,|&|;|；|\bx\b|×)\s*",
    re.IGNORECASE,
)


def _artist_tokens(artist: str) -> set[str]:
    cleaned = (artist or "").strip().lower()
    if not cleaned:
        return set()
    tokens: set[str] = set()
    for part in _ARTIST_SPLIT_RE.split(cleaned):
        token = part.strip(" ()（）[]")
        if token:
            tokens.add(token)
    return tokens


def _artists_overlap(lhs: str, rhs: str) -> bool:
    left = _artist_tokens(lhs)
    right = _artist_tokens(rhs)
    return bool(left and right and (left & right))


def _is_early_skip(was_skipped: int, played_seconds: float, duration_seconds: float) -> bool:
    if not was_skipped:
        return False
    if played_seconds < 3.0 or played_seconds >= 15.0:
        return False
    if duration_seconds > 0 and played_seconds >= duration_seconds * 0.5:
        return False
    return True


def _cutoff_iso(days_param: str) -> str | None:
    if days_param in ("", "all"):
        return None
    try:
        days = int(days_param)
        if days <= 0:
            return None
    except ValueError:
        return None
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)
    return cutoff.replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _parse_iso_utc(ts: str | None) -> dt.datetime | None:
    if not ts:
        return None
    try:
        cleaned = str(ts).replace("Z", "+00:00")
        parsed = dt.datetime.fromisoformat(cleaned)
        if parsed.tzinfo is None:
            return parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc)
    except Exception:
        return None


def set_shadow_verdict(eval_id: str, verdict: str, note: str = "") -> dict[str, Any]:
    if verdict not in ("shadow_better", "tie", "prod_better", "pending"):
        verdict = "pending"
    eval_id = eval_id.strip()
    if not eval_id:
        return {"status": "error", "message": "Missing evaluation id"}
    now = utc_now_iso()
    verdict_at = None if verdict == "pending" else now
    clean_note = note.strip()
    with DB_LOCK:
        cur = DB_CONN.cursor()
        cur.execute(
            "UPDATE shadow_evaluations SET verdict = ?, verdict_note = ?, verdict_at = ? WHERE id = ?",
            (verdict, clean_note, verdict_at, eval_id),
        )
        updated = cur.rowcount
        DB_CONN.commit()
    return {"status": "ok", "updated": updated, "id": eval_id, "verdict": verdict, "verdictAt": verdict_at}


def build_shadow_report(
    days_param: str = "all",
    build_param: str = "all",
    experiment_filter: str = "all",
) -> dict[str, Any]:
    cutoff = _cutoff_iso(days_param)
    build_filter = build_param.strip() if build_param and build_param.strip() != "all" else None
    exp_filter = experiment_filter.strip() if experiment_filter and experiment_filter.strip() != "all" else None

    clauses: list[str] = []
    params: list[Any] = []
    if cutoff is not None:
        clauses.append("s.created_at >= ?")
        params.append(cutoff)
    if build_filter is not None:
        clauses.append("b.build_number = ?")
        params.append(build_filter)
    if exp_filter is not None:
        clauses.append("s.experiment_id = ?")
        params.append(exp_filter)
    where_sql = (" WHERE " + " AND ".join(clauses)) if clauses else ""

    with DB_LOCK:
        cur = DB_CONN.cursor()
        exp_rows = cur.execute(
            """
            SELECT experiment_id, MAX(experiment_name), COUNT(*)
            FROM shadow_evaluations
            GROUP BY experiment_id
            ORDER BY MAX(created_at) DESC
            """
        ).fetchall()
        experiments = [
            {"experimentID": r[0], "experimentName": r[1] or r[0], "count": r[2]}
            for r in exp_rows
        ]

        rows = cur.execute(
            f"""
            SELECT s.id, s.created_at, s.experiment_id, s.experiment_name,
                   s.prod_engine, s.shadow_engine, s.steer_mode, s.trigger_source,
                   s.seed_song_id, s.seed_title, s.seed_artist,
                   s.session_window_size, s.candidate_count, s.overlap_count, s.replaced_count,
                   s.prod_metrics_json, s.shadow_metrics_json, s.prod_tracks_json, s.shadow_tracks_json,
                   s.elapsed_ms, s.verdict, s.verdict_note, s.verdict_at, b.build_number
            FROM shadow_evaluations s
            LEFT JOIN batches b ON b.batch_id = s.batch_id
            {where_sql}
            ORDER BY s.created_at DESC
            LIMIT 80
            """,
            params,
        ).fetchall()

        earliest_ts = rows[-1][1] if rows else None
        sessions_by_song: dict[str, list[tuple[dt.datetime, int, int, float]]] = defaultdict(list)
        if earliest_ts:
            sess_rows = cur.execute(
                """
                SELECT song_id, started_at, was_completed, was_skipped, played_seconds
                FROM listening_sessions
                WHERE started_at >= ?
                ORDER BY started_at ASC
                """,
                (earliest_ts,),
            ).fetchall()
            for sid, started_at, was_comp, was_skip, played_sec in sess_rows:
                parsed = _parse_iso_utc(started_at)
                if parsed is not None:
                    sessions_by_song[sid].append(
                        (parsed, int(was_comp or 0), int(was_skip or 0), float(played_sec or 0.0))
                    )

    total_rounds = len(rows)
    diff_rounds = 0
    overlap_rates: list[float] = []
    replaced_counts: list[int] = []
    elapsed_list: list[float] = []
    prod_unique_artists: list[float] = []
    shadow_unique_artists: list[float] = []
    prod_top_shares: list[float] = []
    shadow_top_shares: list[float] = []
    prod_sims: list[float] = []
    shadow_sims: list[float] = []
    prod_bpm_jumps: list[float] = []
    shadow_bpm_jumps: list[float] = []

    shadow_dodges = 0
    prod_completed_removed = 0
    shadow_prophecies = 0

    verdict_counts = {"shadow_better": 0, "tie": 0, "prod_better": 0, "pending": 0}
    rounds_out: list[dict[str, Any]] = []

    for r in rows:
        (
            eval_id, created_at, exp_id, exp_name,
            prod_engine, shadow_engine, steer_mode, trigger_source,
            seed_song_id, seed_title, seed_artist,
            session_window_size, candidate_count, overlap_count, replaced_count,
            prod_metrics_raw, shadow_metrics_raw, prod_tracks_raw, shadow_tracks_raw,
            elapsed_ms, verdict, verdict_note, verdict_at, build_number
        ) = r

        try:
            prod_metrics = json.loads(prod_metrics_raw or "{}")
        except Exception:
            prod_metrics = {}
        try:
            shadow_metrics = json.loads(shadow_metrics_raw or "{}")
        except Exception:
            shadow_metrics = {}
        try:
            prod_tracks = json.loads(prod_tracks_raw or "[]")
        except Exception:
            prod_tracks = []
        try:
            shadow_tracks = json.loads(shadow_tracks_raw or "[]")
        except Exception:
            shadow_tracks = []

        if replaced_count > 0:
            diff_rounds += 1
        track_denom = max(len(prod_tracks), 1)
        overlap_rates.append(overlap_count / track_denom)
        replaced_counts.append(replaced_count)
        elapsed_list.append(float(elapsed_ms or 0.0))

        if isinstance(prod_metrics.get("uniqueArtistCount"), (int, float)):
            prod_unique_artists.append(float(prod_metrics["uniqueArtistCount"]))
        if isinstance(shadow_metrics.get("uniqueArtistCount"), (int, float)):
            shadow_unique_artists.append(float(shadow_metrics["uniqueArtistCount"]))
        if isinstance(prod_metrics.get("topArtistShare"), (int, float)):
            prod_top_shares.append(float(prod_metrics["topArtistShare"]))
        if isinstance(shadow_metrics.get("topArtistShare"), (int, float)):
            shadow_top_shares.append(float(shadow_metrics["topArtistShare"]))
        if isinstance(prod_metrics.get("avgAcousticSimilarity"), (int, float)):
            prod_sims.append(float(prod_metrics["avgAcousticSimilarity"]))
        if isinstance(shadow_metrics.get("avgAcousticSimilarity"), (int, float)):
            shadow_sims.append(float(shadow_metrics["avgAcousticSimilarity"]))
        if isinstance(prod_metrics.get("avgBPMJump"), (int, float)):
            prod_bpm_jumps.append(float(prod_metrics["avgBPMJump"]))
        if isinstance(shadow_metrics.get("avgBPMJump"), (int, float)):
            shadow_bpm_jumps.append(float(shadow_metrics["avgBPMJump"]))

        v_key = verdict if verdict in verdict_counts else "pending"
        verdict_counts[v_key] += 1

        prod_ids = {t.get("songID") for t in prod_tracks if isinstance(t, dict)}
        shadow_ids = {t.get("songID") for t in shadow_tracks if isinstance(t, dict)}
        eval_dt = _parse_iso_utc(created_at)

        removed_tracks: list[dict[str, Any]] = []
        for t in prod_tracks:
            if not isinstance(t, dict) or t.get("songID") in shadow_ids:
                continue
            item = dict(t)
            outcome = "unplayed"
            if eval_dt is not None:
                horizon_12h = eval_dt + dt.timedelta(hours=12)
                for s_dt, was_comp, was_skip, _played in sessions_by_song.get(str(t.get("songID") or ""), []):
                    if eval_dt <= s_dt <= horizon_12h:
                        if was_skip:
                            outcome = "skipped"
                            shadow_dodges += 1
                            break
                        if was_comp:
                            outcome = "completed"
                            prod_completed_removed += 1
                            break
            item["postOutcome"] = outcome
            removed_tracks.append(item)

        added_tracks: list[dict[str, Any]] = []
        for t in shadow_tracks:
            if not isinstance(t, dict) or t.get("songID") in prod_ids:
                continue
            item = dict(t)
            outcome = "unobserved"
            if eval_dt is not None:
                horizon_7d = eval_dt + dt.timedelta(days=7)
                for s_dt, was_comp, _was_skip, _played in sessions_by_song.get(str(t.get("songID") or ""), []):
                    if eval_dt <= s_dt <= horizon_7d and was_comp:
                        outcome = "prophecy_hit"
                        shadow_prophecies += 1
                        break
            item["postOutcome"] = outcome
            added_tracks.append(item)

        rounds_out.append(
            {
                "id": eval_id,
                "createdAt": created_at,
                "experimentID": exp_id,
                "experimentName": exp_name,
                "prodEngine": prod_engine,
                "shadowEngine": shadow_engine,
                "steerMode": steer_mode,
                "trigger": trigger_source,
                "seedSongID": seed_song_id,
                "seedTitle": seed_title,
                "seedArtist": seed_artist,
                "sessionWindowSize": session_window_size,
                "candidateCount": candidate_count,
                "overlapCount": overlap_count,
                "replacedCount": replaced_count,
                "prodMetrics": prod_metrics,
                "shadowMetrics": shadow_metrics,
                "removedTracks": removed_tracks,
                "addedTracks": added_tracks,
                "prodTracks": prod_tracks,
                "shadowTracks": shadow_tracks,
                "elapsedMs": round(float(elapsed_ms or 0.0), 1),
                "verdict": v_key,
                "verdictNote": verdict_note or "",
                "verdictAt": verdict_at,
                "buildNumber": build_number or "?",
            }
        )

    def _avg(values: list[float], digits: int = 2) -> float | None:
        if not values:
            return None
        return round(sum(values) / len(values), digits)

    reviewed = verdict_counts["shadow_better"] + verdict_counts["tie"] + verdict_counts["prod_better"]
    decisive = verdict_counts["shadow_better"] + verdict_counts["prod_better"]
    shadow_win_rate = round(verdict_counts["shadow_better"] / decisive, 3) if decisive else None
    no_regression_rate = (
        round((verdict_counts["shadow_better"] + verdict_counts["tie"]) / reviewed, 3) if reviewed else None
    )

    return {
        "status": "ok",
        "experiments": experiments,
        "summary": {
            "totalRounds": total_rounds,
            "diffRounds": diff_rounds,
            "reviewedRounds": reviewed,
            "pendingRounds": verdict_counts["pending"],
            "avgOverlapRate": _avg(overlap_rates, 3),
            "avgReplacedCount": _avg([float(x) for x in replaced_counts], 2),
            "avgElapsedMs": _avg(elapsed_list, 1),
            "prodAvgUniqueArtists": _avg(prod_unique_artists, 2),
            "shadowAvgUniqueArtists": _avg(shadow_unique_artists, 2),
            "prodAvgTopArtistShare": _avg(prod_top_shares, 3),
            "shadowAvgTopArtistShare": _avg(shadow_top_shares, 3),
            "prodAvgAcousticSim": _avg(prod_sims, 3),
            "shadowAvgAcousticSim": _avg(shadow_sims, 3),
            "prodAvgBPMJump": _avg(prod_bpm_jumps, 1),
            "shadowAvgBPMJump": _avg(shadow_bpm_jumps, 1),
            "counterfactual": {
                "shadowDodges": shadow_dodges,
                "prodCompletedRemoved": prod_completed_removed,
                "shadowProphecies": shadow_prophecies,
            },
            "verdicts": {
                "shadowBetter": verdict_counts["shadow_better"],
                "tie": verdict_counts["tie"],
                "prodBetter": verdict_counts["prod_better"],
                "pending": verdict_counts["pending"],
                "shadowWinRate": shadow_win_rate,
                "noRegressionRate": no_regression_rate,
            },
        },
        "rounds": rounds_out,
    }


def build_dashboard(days_param: str = "all", build_param: str = "all") -> dict[str, Any]:
    cutoff = _cutoff_iso(days_param)
    build_filter = build_param.strip() if build_param and build_param.strip() != "all" else None

    def _where(ts_col: str, batch_alias: str = "b") -> tuple[str, list[Any]]:
        clauses: list[str] = []
        params: list[Any] = []
        if cutoff is not None:
            clauses.append(f"{ts_col} >= ?")
            params.append(cutoff)
        if build_filter is not None:
            clauses.append(f"{batch_alias}.build_number = ?")
            params.append(build_filter)
        return (" WHERE " + " AND ".join(clauses)) if clauses else "", params

    with DB_LOCK:
        cur = DB_CONN.cursor()

        # Available builds (unfiltered so selector always shows all known builds)
        build_rows = cur.execute(
            """
            SELECT b.app_version, b.build_number, COUNT(DISTINCT b.batch_id),
                   COALESCE(SUM(b.session_count), 0), COALESCE(SUM(b.ui_event_count), 0),
                   MAX(b.received_at)
            FROM batches b
            GROUP BY b.app_version, b.build_number
            ORDER BY CAST(b.build_number AS INTEGER) DESC, b.app_version DESC
            """
        ).fetchall()
        available_builds = [
            {
                "appVersion": r[0] or "?",
                "buildNumber": r[1] or "?",
                "batches": r[2],
                "sessions": r[3],
                "uiEvents": r[4],
                "lastSeen": r[5],
            }
            for r in build_rows
        ]

        # Batches count in current filter
        b_where, b_params = _where("b.received_at", "b")
        batches_count = cur.execute(
            f"SELECT COUNT(*) FROM batches b{b_where}", b_params
        ).fetchone()[0]

        # Listening sessions in current filter
        s_where, s_params = _where("s.started_at", "b")
        session_rows = cur.execute(
            f"""
            SELECT s.id, s.started_at, s.ended_at, s.song_id, s.title, s.artist, s.album,
                   s.duration_seconds, s.played_seconds, s.completion_ratio,
                   s.hour_of_day, s.day_of_week, s.is_weekend, s.source_context,
                   s.was_skipped, s.was_completed, s.network_type, s.crossfade_used,
                   s.bpm, s.bit_rate, s.suffix, s.genre, s.seek_count, s.pause_count,
                   s.is_heartbeat_mode, b.app_version, b.build_number
            FROM listening_sessions s
            LEFT JOIN batches b ON b.batch_id = s.batch_id
            {s_where}
            ORDER BY s.started_at DESC
            """,
            s_params,
        ).fetchall()

        # Song lookup map for enriching UI feedback events
        song_meta_map: dict[str, dict[str, str]] = {}
        for row in cur.execute(
            "SELECT song_id, title, artist, album FROM listening_sessions ORDER BY started_at DESC"
        ).fetchall():
            if row[0] and row[0] not in song_meta_map:
                song_meta_map[row[0]] = {"title": row[1], "artist": row[2], "album": row[3]}

        # UI events in current filter
        u_where, u_params = _where("u.timestamp", "b")
        ui_rows = cur.execute(
            f"""
            SELECT u.id, u.timestamp, u.name, u.screen, u.properties_json,
                   b.app_version, b.build_number
            FROM ui_events u
            LEFT JOIN batches b ON b.batch_id = u.batch_id
            {u_where}
            ORDER BY u.timestamp DESC
            """,
            u_params,
        ).fetchall()

        # Diagnostic logs in current filter
        d_where, d_params = _where("d.timestamp", "b")
        diag_rows = cur.execute(
            f"""
            SELECT d.timestamp, d.category, d.event, d.fields_json,
                   b.app_version, b.build_number
            FROM diagnostic_logs d
            LEFT JOIN batches b ON b.batch_id = d.batch_id
            {d_where}
            ORDER BY d.row_id DESC
            """,
            d_params,
        ).fetchall()

        open_issues_count = cur.execute(
            "SELECT COUNT(*) FROM track_issues WHERE status = 'open'"
        ).fetchone()[0]

    # --- Aggregate Sessions ---
    total_sessions = len(session_rows)
    completed_sessions = 0
    skipped_sessions = 0
    early_skip_sessions = 0
    total_played_sec = 0.0
    heartbeat_sessions = 0
    unique_songs: set[str] = set()
    unique_artists: set[str] = set()
    min_started: str | None = None
    max_started: str | None = None

    hourly_map = {
        h: {"hour": h, "total": 0, "weekday": 0, "weekend": 0, "seconds": 0.0}
        for h in range(24)
    }
    artist_agg: dict[str, dict[str, Any]] = {}
    song_agg: dict[str, dict[str, Any]] = {}
    source_agg: dict[str, dict[str, Any]] = {}
    format_agg: dict[str, dict[str, Any]] = {}
    genre_agg: dict[str, dict[str, Any]] = {}
    network_agg: dict[str, int] = {}
    build_sessions_map: dict[tuple[str, str], list[tuple[Any, ...]]] = {}

    for r in session_rows:
        (
            _sid, started_at, _ended_at, song_id, title, artist, album,
            dur, played, comp_ratio, hour, _dow, is_weekend, source_ctx,
            was_skipped, was_completed, net_type, crossfade_used,
            bpm, _bit_rate, suffix, genre, _seek_cnt, _pause_cnt,
            is_hb, app_ver, build_no,
        ) = r
        dur = float(dur or 0.0)
        played = float(played or 0.0)
        completed = 1 if was_completed else 0
        skipped = 1 if was_skipped else 0
        early = 1 if _is_early_skip(skipped, played, dur) else 0

        completed_sessions += completed
        skipped_sessions += skipped
        early_skip_sessions += early
        total_played_sec += played
        if is_hb:
            heartbeat_sessions += 1
        if song_id:
            unique_songs.add(song_id)
        if artist:
            unique_artists.add(artist)
        if started_at:
            if min_started is None or started_at < min_started:
                min_started = started_at
            if max_started is None or started_at > max_started:
                max_started = started_at

        h_bucket = hourly_map.get(int(hour or 0) % 24)
        if h_bucket is not None:
            h_bucket["total"] += 1
            h_bucket["seconds"] += played
            if is_weekend:
                h_bucket["weekend"] += 1
            else:
                h_bucket["weekday"] += 1

        a_key = (artist or "").strip() or "未知歌手"
        a_entry = artist_agg.setdefault(
            a_key, {"artist": a_key, "sessions": 0, "completed": 0, "skipped": 0, "seconds": 0.0}
        )
        a_entry["sessions"] += 1
        a_entry["completed"] += completed
        a_entry["skipped"] += skipped
        a_entry["seconds"] += played

        s_key = song_id or f"{title}::{artist}"
        s_entry = song_agg.setdefault(
            s_key,
            {
                "songID": song_id,
                "title": title or "未知曲目",
                "artist": artist or "未知歌手",
                "album": album or "",
                "suffix": (suffix or "").lower(),
                "sessions": 0,
                "completed": 0,
                "skipped": 0,
                "seconds": 0.0,
            },
        )
        s_entry["sessions"] += 1
        s_entry["completed"] += completed
        s_entry["skipped"] += skipped
        s_entry["seconds"] += played

        src_key = (source_ctx or "unknown").strip() or "unknown"
        src_entry = source_agg.setdefault(
            src_key, {"source": src_key, "sessions": 0, "completed": 0, "skipped": 0, "seconds": 0.0}
        )
        src_entry["sessions"] += 1
        src_entry["completed"] += completed
        src_entry["skipped"] += skipped
        src_entry["seconds"] += played

        fmt_key = (suffix or "unknown").strip().lower() or "unknown"
        fmt_entry = format_agg.setdefault(fmt_key, {"format": fmt_key, "sessions": 0, "seconds": 0.0})
        fmt_entry["sessions"] += 1
        fmt_entry["seconds"] += played

        gen_key = (genre or "").strip() or "未标注"
        gen_entry = genre_agg.setdefault(gen_key, {"genre": gen_key, "sessions": 0, "seconds": 0.0})
        gen_entry["sessions"] += 1
        gen_entry["seconds"] += played

        net_key = (net_type or "unknown").strip().lower() or "unknown"
        network_agg[net_key] = network_agg.get(net_key, 0) + 1

        b_key = (str(app_ver or "?"), str(build_no or "?"))
        build_sessions_map.setdefault(b_key, []).append(r)

    hourly = [
        {
            "hour": v["hour"],
            "total": v["total"],
            "weekday": v["weekday"],
            "weekend": v["weekend"],
            "minutes": round(v["seconds"] / 60.0, 1),
        }
        for _, v in sorted(hourly_map.items())
    ]

    top_artists = sorted(
        (
            {
                "artist": v["artist"],
                "sessions": v["sessions"],
                "completed": v["completed"],
                "skipped": v["skipped"],
                "minutes": round(v["seconds"] / 60.0, 1),
                "completionRate": round(v["completed"] / v["sessions"], 3) if v["sessions"] else 0.0,
            }
            for v in artist_agg.values()
        ),
        key=lambda x: (-x["minutes"], -x["sessions"], x["artist"]),
    )[:12]

    top_songs = sorted(
        (
            {
                "songID": v["songID"],
                "title": v["title"],
                "artist": v["artist"],
                "album": v["album"],
                "suffix": v["suffix"],
                "sessions": v["sessions"],
                "completed": v["completed"],
                "skipped": v["skipped"],
                "minutes": round(v["seconds"] / 60.0, 1),
            }
            for v in song_agg.values()
        ),
        key=lambda x: (-x["sessions"], -x["minutes"], x["title"]),
    )[:12]

    sources = sorted(
        (
            {
                "source": v["source"],
                "sessions": v["sessions"],
                "completed": v["completed"],
                "skipped": v["skipped"],
                "minutes": round(v["seconds"] / 60.0, 1),
            }
            for v in source_agg.values()
        ),
        key=lambda x: (-x["sessions"], x["source"]),
    )

    formats = sorted(
        (
            {"format": v["format"], "sessions": v["sessions"], "minutes": round(v["seconds"] / 60.0, 1)}
            for v in format_agg.values()
        ),
        key=lambda x: (-x["sessions"], x["format"]),
    )

    genres = sorted(
        (
            {"genre": v["genre"], "sessions": v["sessions"], "minutes": round(v["seconds"] / 60.0, 1)}
            for v in genre_agg.values()
        ),
        key=lambda x: (-x["sessions"], x["genre"]),
    )[:10]

    recent_sessions = [
        {
            "startedAt": r[1],
            "songID": r[3],
            "title": r[4],
            "artist": r[5],
            "album": r[6],
            "durationSeconds": round(float(r[7] or 0.0), 1),
            "playedSeconds": round(float(r[8] or 0.0), 1),
            "completionRatio": round(float(r[9] or 0.0), 3),
            "sourceContext": r[13],
            "wasSkipped": bool(r[14]),
            "wasCompleted": bool(r[15]),
            "earlySkip": _is_early_skip(1 if r[14] else 0, float(r[8] or 0.0), float(r[7] or 0.0)),
            "networkType": r[16],
            "crossfadeUsed": bool(r[17]),
            "bpm": r[18],
            "suffix": (r[20] or "").lower() or None,
            "genre": r[21],
            "isHeartbeatMode": bool(r[24]),
            "appVersion": r[25] or "?",
            "buildNumber": r[26] or "?",
        }
        for r in session_rows[:40]
    ]

    # --- Per-Build Recommendation Quality (including adjacent same-artist rate) ---
    by_build: list[dict[str, Any]] = []
    for (app_ver, build_no), rows in sorted(
        build_sessions_map.items(),
        key=lambda item: (int(item[0][1]) if item[0][1].isdigit() else -1, item[0][0]),
        reverse=True,
    ):
        chron = list(reversed(rows))  # oldest -> newest
        hb_rows = [x for x in chron if x[24] or x[13] == "heartbeat_mode"]
        comp = sum(1 for x in rows if x[15])
        skip = sum(1 for x in rows if x[14])
        early = sum(1 for x in rows if _is_early_skip(1 if x[14] else 0, float(x[8] or 0.0), float(x[7] or 0.0)))
        adj_pairs = 0
        comp_pairs = 0
        def _iso_ts(val: str | None) -> float | None:
            if not val:
                return None
            try:
                return dt.datetime.fromisoformat(str(val).replace("Z", "+00:00")).timestamp()
            except Exception:
                return None

        for prev_s, cur_s in zip(hb_rows, hb_rows[1:]):
            t1 = _iso_ts(prev_s[2] or prev_s[1])
            t2 = _iso_ts(cur_s[1])
            if t1 is not None and t2 is not None and (t2 - t1) > 1800:
                continue
            if prev_s[5] and cur_s[5]:
                comp_pairs += 1
                if _artists_overlap(str(prev_s[5]), str(cur_s[5])):
                    adj_pairs += 1
        by_build.append(
            {
                "appVersion": app_ver,
                "buildNumber": build_no,
                "sessions": len(rows),
                "heartbeatSessions": len(hb_rows),
                "completed": comp,
                "skipped": skip,
                "earlySkipped": early,
                "completionRate": round(comp / len(rows), 3) if rows else 0.0,
                "earlySkipRate": round(early / len(rows), 3) if rows else 0.0,
                "adjacentSameArtistPairs": adj_pairs,
                "comparablePairs": comp_pairs,
                "adjacentSameArtistRate": round(adj_pairs / comp_pairs, 3) if comp_pairs else None,
            }
        )

    # --- Aggregate UI Events (Recommendation Outcomes, Feedback, Replenishes) ---
    engine_stats: dict[str, dict[str, Any]] = {}
    feedback_counts: dict[tuple[str, str, str], int] = {}
    recent_feedback: list[dict[str, Any]] = []
    replenish_history: list[dict[str, Any]] = []
    top_ui_counts: dict[str, int] = {}

    def _eng(name: str) -> dict[str, Any]:
        key = (name or "unknown").strip() or "unknown"
        return engine_stats.setdefault(
            key,
            {
                "engine": key,
                "impressions": 0,
                "clicks": 0,
                "qualified": 0,
                "completed": 0,
                "skipped": 0,
                "earlySkipped": 0,
                "replenishes": 0,
                "favorites": 0,
                "snoozes": 0,
            },
        )

    for _uid, ts, name, screen, props_raw, app_ver, build_no in ui_rows:
        top_ui_counts[name] = top_ui_counts.get(name, 0) + 1
        try:
            props = json.loads(props_raw or "{}")
            if not isinstance(props, dict):
                props = {}
        except Exception:
            props = {}

        if name in ("recommendation_impression", "reunion_impression"):
            default_eng = "apple-reunion-actr-2plus1-v1" if name == "reunion_impression" else "legacy"
            _eng(str(props.get("engine") or default_eng))["impressions"] += 1
        elif name in ("recommendation_click", "reunion_click", "reunion_play_next"):
            default_eng = "apple-reunion-actr-2plus1-v1" if name.startswith("reunion_") else "legacy"
            _eng(str(props.get("engine") or default_eng))["clicks"] += 1
        elif name == "recommendation_outcome":
            e = _eng(str(props.get("engine") or "legacy"))
            outcome = str(props.get("outcome") or "")
            if outcome == "qualified":
                e["qualified"] += 1
            elif outcome == "completed":
                e["completed"] += 1
            elif outcome == "skipped":
                e["skipped"] += 1
                try:
                    psec = float(props.get("playedSeconds") or 0)
                    if 3 <= psec < 15:
                        e["earlySkipped"] += 1
                except Exception:
                    pass
        elif name in ("recommendation_feedback", "recommendation_snooze", "reunion_snooze"):
            action = "snooze_30d" if name in ("recommendation_snooze", "reunion_snooze") else str(props.get("action") or "unknown")
            default_eng = "apple-reunion-actr-2plus1-v1" if name == "reunion_snooze" else "legacy"
            engine_name = str(props.get("engine") or default_eng)
            src_name = str(props.get("source") or "unattributed")
            auto_flag = str(props.get("automatic") or "unattributed")
            feedback_counts[(action, src_name, auto_flag)] = feedback_counts.get((action, src_name, auto_flag), 0) + 1
            if action == "favorite":
                _eng(engine_name)["favorites"] += 1
            elif action == "snooze_30d":
                _eng(engine_name)["snoozes"] += 1
            if len(recent_feedback) < 20:
                sid = str(props.get("songID") or "")
                meta = song_meta_map.get(sid, {})
                recent_feedback.append(
                    {
                        "timestamp": ts,
                        "screen": screen,
                        "action": action,
                        "engine": engine_name,
                        "source": src_name,
                        "automatic": auto_flag,
                        "songID": sid,
                        "title": meta.get("title") or sid,
                        "artist": meta.get("artist") or "",
                        "buildNumber": build_no or "?",
                    }
                )
        elif name in ("heartbeat_mode_replenish", "start_heartbeat_mode"):
            engine_name = str(props.get("engine") or "legacy")
            if name == "heartbeat_mode_replenish":
                _eng(engine_name)["replenishes"] += 1
            if len(replenish_history) < 20:
                replenish_history.append(
                    {
                        "timestamp": ts,
                        "event": name,
                        "engine": engine_name,
                        "count": props.get("count") or props.get("initialCount"),
                        "candidateCount": props.get("candidateCount"),
                        "seedSongID": props.get("seedSongID"),
                        "buildNumber": build_no or "?",
                    }
                )

    by_engine = sorted(engine_stats.values(), key=lambda x: (-x["qualified"] - x["impressions"], x["engine"]))
    feedback_breakdown = sorted(
        (
            {"action": k[0], "source": k[1], "automatic": k[2], "count": v}
            for k, v in feedback_counts.items()
        ),
        key=lambda x: (-x["count"], x["action"]),
    )

    # --- Aggregate Diagnostics (Crossfade, ALAC, Lyrics, Errors) ---
    cf_starts = 0
    cf_finishes = 0
    cf_reasons: dict[str, int] = {}
    cf_recent: list[dict[str, Any]] = []
    alac_converted = 0
    alac_seek_wait = 0
    alac_seek_swap = 0
    lyrics_loaded = 0
    lyrics_empty = 0
    error_groups: dict[tuple[str, str, str], int] = {}
    recent_errors: list[dict[str, Any]] = []

    for ts, cat, ev, fields_raw, app_ver, build_no in diag_rows:
        try:
            fields = json.loads(fields_raw or "{}")
            if not isinstance(fields, dict):
                fields = {}
        except Exception:
            fields = {}

        if cat == "Crossfade":
            if ev == "start":
                cf_starts += 1
            elif ev == "finish":
                cf_finishes += 1
                reason = str(fields.get("reason") or "unknown")
                cf_reasons[reason] = cf_reasons.get(reason, 0) + 1
                if len(cf_recent) < 15:
                    cf_recent.append(
                        {
                            "timestamp": ts,
                            "reason": reason,
                            "outgoingTime": fields.get("outgoingTime"),
                            "transitionID": fields.get("transitionID"),
                            "buildNumber": build_no or "?",
                        }
                    )
        elif cat == "AudioCache":
            if ev == "flacConvertedToALAC":
                alac_converted += 1
            elif ev == "awaitingLocalALACForSeek":
                alac_seek_wait += 1
            elif ev == "swappedToLocalALAC":
                alac_seek_swap += 1
        elif cat == "Lyrics":
            if ev == "loaded":
                lyrics_loaded += 1
            elif ev == "empty":
                lyrics_empty += 1

        ev_lower = (ev or "").lower()
        if "fail" in ev_lower or "error" in ev_lower or "timeout" in ev_lower:
            msg = str(fields.get("message") or fields.get("error") or ev)
            error_groups[(cat, ev, msg)] = error_groups.get((cat, ev, msg), 0) + 1
            if len(recent_errors) < 25:
                sid = str(fields.get("songID") or "")
                meta = song_meta_map.get(sid, {})
                recent_errors.append(
                    {
                        "timestamp": ts,
                        "category": cat,
                        "event": ev,
                        "message": msg,
                        "songID": sid,
                        "title": meta.get("title") or "",
                        "artist": meta.get("artist") or "",
                        "fields": fields,
                        "appVersion": app_ver or "?",
                        "buildNumber": build_no or "?",
                    }
                )

    lyrics_total = lyrics_loaded + lyrics_empty
    all_issues = list_track_issues("all")["issues"]

    reunion_manifest = get_reunion_store().get_manifest(
        muse_tracks=_current_muse_tracks(),
        local_play_counts=_current_session_play_counts(),
    )
    reunion_manifest["telemetry"] = _build_reunion_telemetry()

    return {
        "status": "ok",
        "meta": {
            "serverVersion": SERVER_VERSION,
            "serverTime": utc_now_iso(),
            "authRequired": bool(INGEST_TOKEN),
            "filters": {"days": days_param or "all", "build": build_filter or "all"},
            "availableBuilds": available_builds,
            "sampleNote": (
                f"当前筛选范围内仅 {total_sessions} 条听歌会话，适合观察方向与明细，暂不做强统计推断。"
                if total_sessions < 50
                else None
            ),
        },
        "overview": {
            "batches": batches_count,
            "uiEvents": len(ui_rows),
            "diagnostics": len(diag_rows),
            "totalSessions": total_sessions,
            "completedSessions": completed_sessions,
            "skippedSessions": skipped_sessions,
            "earlySkipSessions": early_skip_sessions,
            "completionRate": round(completed_sessions / total_sessions, 3) if total_sessions else 0.0,
            "earlySkipRate": round(early_skip_sessions / total_sessions, 3) if total_sessions else 0.0,
            "totalMinutes": round(total_played_sec / 60.0, 1),
            "uniqueSongs": len(unique_songs),
            "uniqueArtists": len(unique_artists),
            "heartbeatSessions": heartbeat_sessions,
            "openTrackIssues": open_issues_count,
            "errorCount": sum(error_groups.values()),
            "dateRange": {"min": min_started, "max": max_started},
        },
        "portrait": {
            "hourly": hourly,
            "topArtists": top_artists,
            "topSongs": top_songs,
            "sources": sources,
            "formats": formats,
            "genres": genres,
            "recentSessions": recent_sessions,
        },
        "recommendations": {
            "byEngine": by_engine,
            "byBuild": by_build,
            "feedbackBreakdown": feedback_breakdown,
            "recentFeedback": recent_feedback,
            "replenishHistory": replenish_history,
        },
        "health": {
            "crossfade": {
                "starts": cf_starts,
                "finishes": cf_finishes,
                "byReason": cf_reasons,
                "recent": cf_recent,
            },
            "alacCache": {
                "converted": alac_converted,
                "seekWait": alac_seek_wait,
                "seekSwap": alac_seek_swap,
            },
            "lyrics": {
                "loaded": lyrics_loaded,
                "empty": lyrics_empty,
                "hitRate": round(lyrics_loaded / lyrics_total, 3) if lyrics_total else None,
            },
            "networks": [
                {"network": k, "sessions": v}
                for k, v in sorted(network_agg.items(), key=lambda x: (-x[1], x[0]))
            ],
            "errorGroups": [
                {"category": k[0], "event": k[1], "message": k[2], "count": v}
                for k, v in sorted(error_groups.items(), key=lambda x: (-x[1], x[0]))
            ],
            "recentErrors": recent_errors,
            "topUIEvents": [
                {"name": k, "count": v}
                for k, v in sorted(top_ui_counts.items(), key=lambda x: (-x[1], x[0]))[:12]
            ],
        },
        "issues": all_issues,
        "muse": get_muse_store().get_manifest(),
        "shadow": build_shadow_report(days_param=days_param, build_param=build_param),
        "reunion": reunion_manifest,
    }


ORGANIC_REPLAY_SOURCES = frozenset(
    {
        "search",
        "album",
        "artist",
        "playlist",
        "favorites",
        "all_songs",
        "home_recent",
        "home_heavy_rotation",
    }
)


def _parse_iso_dt(ts: str | None) -> dt.datetime | None:
    if not ts:
        return None
    raw = str(ts).strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(raw)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.astimezone(dt.timezone.utc)
    except ValueError:
        return None


APPLE_REUNION_MIN_BUILD = 33


def _is_apple_reunion_build(build_str: Any) -> bool:
    try:
        return int(str(build_str or "").strip()) >= APPLE_REUNION_MIN_BUILD
    except ValueError:
        return False


def _build_reunion_telemetry() -> dict[str, Any]:
    """Computes Apple Reunion (Build 33+) funnel metrics (qualified play rate, favorite rate,
    and strictly cohort-aligned 7-day organic replay rate), excluding legacy pre-Build-33
    home_rediscover rows so historical shelf data never pollutes the pilot."""
    impressions = 0
    clicks = 0
    wrong_matches = 0
    snoozes = 0
    reunion_favorited_ids: set[str] = set()
    first_rediscover: dict[str, dict[str, Any]] = {}
    organic_replays: dict[str, dict[str, Any]] = {}

    with DB_LOCK:
        ui_counts = DB_CONN.execute(
            """
            SELECT name, COUNT(*)
            FROM ui_events
            WHERE name IN ('reunion_impression', 'reunion_click', 'reunion_play_next', 'reunion_wrong_match', 'reunion_snooze')
            GROUP BY name
            """
        ).fetchall()
        for name, cnt in ui_counts:
            if name == "reunion_impression":
                impressions = int(cnt)
            elif name in ("reunion_click", "reunion_play_next"):
                clicks += int(cnt)
            elif name == "reunion_wrong_match":
                wrong_matches = int(cnt)
            elif name == "reunion_snooze":
                snoozes = int(cnt)

        feedback_rows = DB_CONN.execute(
            """
            SELECT u.properties_json, b.build_number
            FROM ui_events u
            LEFT JOIN batches b ON u.batch_id = b.batch_id
            WHERE u.name = 'recommendation_feedback'
            ORDER BY u.timestamp ASC
            """
        ).fetchall()
        for props_raw, build_no in feedback_rows:
            if not _is_apple_reunion_build(build_no):
                continue
            try:
                props = json.loads(props_raw or "{}")
            except Exception:
                continue
            if not isinstance(props, dict):
                continue
            if str(props.get("source") or "") != "home_rediscover":
                continue
            engine = str(props.get("engine") or "")
            if engine and not engine.startswith("apple-reunion"):
                continue
            sid = str(props.get("songID") or "").strip()
            action = str(props.get("action") or "")
            if not sid:
                continue
            if action == "favorite":
                reunion_favorited_ids.add(sid)
            elif action == "unfavorite":
                reunion_favorited_ids.discard(sid)

        rows = DB_CONN.execute(
            """
            SELECT s.song_id, s.title, s.artist, s.started_at, s.played_seconds, s.was_completed,
                   s.source_context, s.is_heartbeat_mode, s.is_auto_advanced, b.build_number
            FROM listening_sessions s
            LEFT JOIN batches b ON s.batch_id = b.batch_id
            WHERE s.played_seconds >= 30 OR s.was_completed = 1
            ORDER BY s.started_at ASC
            """
        ).fetchall()

    now_utc = dt.datetime.now(dt.timezone.utc)
    for song_id, title, artist, started_at, played_sec, was_completed, src, is_hb, is_auto_adv, build_no in rows:
        sid = str(song_id or "").strip()
        if not sid:
            continue
        ts = _parse_iso_dt(started_at)
        if ts is None:
            continue
        src_s = str(src or "")
        if src_s == "home_rediscover":
            # Exclude pre-Build-33 legacy "home_rediscover" shelf sessions from Apple Reunion metrics.
            if not _is_apple_reunion_build(build_no):
                continue
            if sid not in first_rediscover:
                first_rediscover[sid] = {
                    "songID": sid,
                    "title": title or sid,
                    "artist": artist or "",
                    "firstAt": ts,
                    "firstDay": ts.date().isoformat(),
                }
            continue

        # Only manual user-initiated replays on a subsequent calendar day within 7 days count
        # (excludes Heartbeat Mode AND automatic sequential album/playlist advances).
        if sid in first_rediscover and sid not in organic_replays:
            if src_s in ORGANIC_REPLAY_SOURCES and not bool(is_hb) and not bool(is_auto_adv):
                entry = first_rediscover[sid]
                delta_sec = (ts - entry["firstAt"]).total_seconds()
                if 0 < delta_sec <= 7 * 86400 and ts.date().isoformat() != entry["firstDay"]:
                    organic_replays[sid] = {
                        "songID": sid,
                        "title": title or entry["title"],
                        "artist": artist or entry["artist"],
                        "firstReunionDate": entry["firstDay"],
                        "organicReplayDate": ts.date().isoformat(),
                        "organicSource": src_s,
                    }

    observed_7d = 0
    observed_7d_replayed = 0
    in_progress = 0
    in_progress_replayed = 0
    for sid, entry in first_rediscover.items():
        matured = (now_utc - entry["firstAt"]).total_seconds() >= 7 * 86400
        did_replay = sid in organic_replays
        if matured:
            observed_7d += 1
            if did_replay:
                observed_7d_replayed += 1
        else:
            in_progress += 1
            if did_replay:
                in_progress_replayed += 1
        if did_replay:
            organic_replays[sid]["withinObservedCohort"] = matured

    qualified_count = len(first_rediscover)
    favorited_count = len(reunion_favorited_ids)
    replayed_list = sorted(
        organic_replays.values(),
        key=lambda x: x["organicReplayDate"],
        reverse=True,
    )
    return {
        "impressions": impressions,
        "clicks": clicks,
        "wrongMatches": wrong_matches,
        "snoozes": snoozes,
        "qualifiedTracks": qualified_count,
        "qualifiedRate": round(min(qualified_count / clicks, 1.0), 3) if clicks > 0 else None,
        "favoritedTracks": favorited_count,
        "favoriteRate": round(min(favorited_count / qualified_count, 1.0), 3) if qualified_count > 0 else None,
        "observed7dTracks": observed_7d,
        "observed7dReplayedTracks": observed_7d_replayed,
        "inProgressTracks": in_progress,
        "inProgressReplayedTracks": in_progress_replayed,
        # Strictly cohort-aligned numerator & denominator (only tracks observed >= 7 days)
        "organicReplayed7dTracks": observed_7d_replayed,
        "organicReplayRate7d": round(observed_7d_replayed / observed_7d, 3) if observed_7d > 0 else None,
        "replayedSongs": replayed_list[:12],
    }


class AnalyticsHandler(BaseHTTPRequestHandler):
    server_version = "NaviLyricsAnalytics/1.0"

    def _send_json(self, status_code: int, body: dict[str, Any]) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _send_html(self, status_code: int, html: str) -> None:
        raw = html.encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _send_bytes(self, status_code: int, raw: bytes, content_type: str) -> None:
        self.send_response(status_code)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _is_authorized(self) -> bool:
        if not INGEST_TOKEN:
            return True
        auth = (self.headers.get("Authorization") or "").strip()
        return auth == f"Bearer {INGEST_TOKEN}"

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        if path in ("/", "/dashboard"):
            if DASHBOARD_HTML_PATH.exists():
                self._send_html(200, DASHBOARD_HTML_PATH.read_text(encoding="utf-8"))
            else:
                self._send_html(
                    404,
                    "<!doctype html><meta charset='utf-8'><title>NaviLyrics</title>"
                    "<p>dashboard.html 未找到，请将 dashboard.html 与 server.py 放在同一目录。</p>",
                )
            return

        if path == "/health":
            self._send_json(
                200,
                {
                    "status": "ok",
                    "service": "navilyrics-analytics",
                    "serverVersion": SERVER_VERSION,
                    "schemaVersion": 1,
                    "schemaMigration": SCHEMA_MIGRATION,
                    "capabilities": CAPABILITIES,
                    "authRequired": bool(INGEST_TOKEN),
                    "serverTime": utc_now_iso(),
                },
            )
            return

        if path == "/api/v1/summary":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            self._send_json(200, build_summary())
            return

        if path == "/api/v1/dashboard":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            days_param = (qs.get("days") or ["all"])[0]
            build_param = (qs.get("build") or ["all"])[0]
            self._send_json(200, build_dashboard(days_param=days_param, build_param=build_param))
            return

        if path == "/api/v1/issues":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            status_filter = (qs.get("status") or ["open"])[0]
            if status_filter not in ("open", "resolved", "ignored", "all"):
                status_filter = "open"
            self._send_json(200, list_track_issues(status_filter))
            return

        if path == "/api/v1/shadow":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            days_param = (qs.get("days") or ["all"])[0]
            build_param = (qs.get("build") or ["all"])[0]
            exp_param = (qs.get("experiment") or ["all"])[0]
            self._send_json(
                200,
                build_shadow_report(
                    days_param=days_param,
                    build_param=build_param,
                    experiment_filter=exp_param,
                ),
            )
            return

        if path == "/api/v1/muse/manifest":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            self._send_json(200, get_muse_store().get_manifest())
            return

        if path == "/api/v1/muse/tracks":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            raw = get_muse_store().read_tracks_bytes()
            if raw is None:
                self._send_json(404, {"status": "empty", "message": "No AudioMuse pack imported yet"})
                return
            self._send_bytes(200, raw, "application/json; charset=utf-8")
            return

        if path == "/api/v1/muse/vectors":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            raw = get_muse_store().read_vectors_bytes()
            if raw is None:
                self._send_json(404, {"status": "empty", "message": "No AudioMuse pack imported yet"})
                return
            self._send_bytes(200, raw, "application/octet-stream")
            return

        if path == "/api/v1/muse/clap":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            raw = get_muse_store().read_clap_bytes()
            if raw is None:
                self._send_json(404, {"status": "empty", "message": "No AudioMuse CLAP vectors in current pack"})
                return
            self._send_bytes(200, raw, "application/octet-stream")
            return

        if path == "/api/v1/muse/map":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            self._send_json(200, get_muse_store().get_map_points(play_counts=_current_session_play_counts()))
            return

        if path == "/api/v1/reunion/manifest":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            self._send_json(
                200,
                get_reunion_store().get_manifest(
                    muse_tracks=_current_muse_tracks(),
                    local_play_counts=_current_session_play_counts(),
                ),
            )
            return

        if path == "/api/v1/reunion/entries":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            payload = get_reunion_store().read_payload()
            if payload is None:
                self._send_json(404, {"status": "empty", "message": "尚未导入 Apple Music 播放历史"})
                return
            self._send_json(200, payload)
            return

        if path == "/api/v1/muse/search":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            q = (qs.get("q") or [""])[0]
            try:
                limit = int((qs.get("limit") or ["20"])[0])
            except ValueError:
                limit = 20
            items = get_muse_store().search_tracks(q, limit=limit)
            self._send_json(200, {"status": "ok", "count": len(items), "items": items})
            return

        if path == "/api/v1/muse/similar":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            song_id = (qs.get("songID") or [""])[0].strip()
            if not song_id:
                self._send_json(400, {"status": "error", "message": "Missing songID parameter"})
                return
            try:
                limit = int((qs.get("limit") or ["10"])[0])
            except ValueError:
                limit = 10
            same_artist = (qs.get("sameArtist") or ["0"])[0] in ("1", "true", "yes")
            mode = (qs.get("mode") or ["hybrid"])[0].strip().lower()
            result = get_muse_store().find_similar(
                song_id=song_id,
                limit=limit,
                exclude_same_artist=not same_artist,
                mode=mode,
            )
            code = 200 if result.get("status") == "ok" else 404
            self._send_json(code, result)
            return

        if path == "/api/v1/vault/manifest":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            account_hash = (qs.get("accountHash") or [""])[0].strip()
            user_slot_key = (qs.get("userSlotKey") or [""])[0].strip() or None
            alias_hashes = (qs.get("aliasHashes") or [""])[0].strip() or None
            try:
                manifest = get_vault_store().get_manifest(
                    account_hash,
                    user_slot_key=user_slot_key,
                    alias_hashes=alias_hashes,
                )
                self._send_json(200, manifest)
            except ValueError as exc:
                self._send_json(400, {"status": "error", "message": str(exc)})
            return

        if path == "/api/v1/vault/download":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            account_hash = (qs.get("accountHash") or [""])[0].strip()
            user_slot_key = (qs.get("userSlotKey") or [""])[0].strip() or None
            alias_hashes = (qs.get("aliasHashes") or [""])[0].strip() or None
            try:
                raw = get_vault_store().read_vault_json_bytes(
                    account_hash,
                    user_slot_key=user_slot_key,
                    alias_hashes=alias_hashes,
                )
            except ValueError as exc:
                self._send_json(400, {"status": "error", "message": str(exc)})
                return
            if raw is None:
                self._send_json(404, {"status": "empty", "message": "No personal vault backup stored for this account yet"})
                return
            self._send_bytes(200, raw, "application/json; charset=utf-8")
            return

        self._send_json(404, {"status": "error", "message": "Not Found"})

    def _handle_muse_import(self, qs: dict[str, list[str]]) -> None:
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            self._send_json(400, {"status": "error", "message": "Invalid Content-Length"})
            return

        if length < 0 or length > MAX_MUSE_IMPORT_BYTES:
            self._send_json(413, {"status": "error", "message": "Backup SQL too large (max 128 MB)"})
            return

        store = get_muse_store()
        if length == 0:
            try:
                manifest = store.import_latest_from_import_dir()
                self._send_json(200, manifest)
            except FileNotFoundError as exc:
                self._send_json(404, {"status": "error", "message": str(exc)})
            except ValueError as exc:
                self._send_json(400, {"status": "error", "message": str(exc)})
            except Exception as exc:
                self._send_json(500, {"status": "error", "message": str(exc)})
            return

        source_name = (qs.get("filename") or ["upload.sql"])[0].strip() or "upload.sql"
        source_name = Path(source_name).name
        tmp_path: Path | None = None
        try:
            DATA_DIR.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(
                mode="wb",
                prefix="muse_upload_",
                suffix=".sql",
                dir=str(DATA_DIR),
                delete=False,
            ) as tmp:
                tmp_path = Path(tmp.name)
                remaining = length
                while remaining > 0:
                    chunk = self.rfile.read(min(remaining, 65536))
                    if not chunk:
                        break
                    tmp.write(chunk)
                    remaining -= len(chunk)

            # Allow small JSON body {"mode": "scan"} to trigger directory import
            if length < 512:
                head = tmp_path.read_bytes().strip()
                if head.startswith(b"{"):
                    try:
                        obj = json.loads(head.decode("utf-8"))
                        if isinstance(obj, dict) and obj.get("mode") == "scan":
                            manifest = store.import_latest_from_import_dir()
                            self._send_json(200, manifest)
                            return
                    except Exception:
                        pass

            manifest = store.import_sql_file(tmp_path, source_name=source_name)
            self._send_json(200, manifest)
        except FileNotFoundError as exc:
            self._send_json(404, {"status": "error", "message": str(exc)})
        except ValueError as exc:
            self._send_json(400, {"status": "error", "message": str(exc)})
        except Exception as exc:
            self._send_json(500, {"status": "error", "message": str(exc)})
        finally:
            if tmp_path is not None:
                tmp_path.unlink(missing_ok=True)

    def _handle_vault_sync(self) -> None:
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            self._send_json(400, {"status": "error", "message": "Invalid Content-Length"})
            return

        if length <= 0 or length > MAX_VAULT_BYTES:
            self._send_json(413, {"status": "error", "message": "Vault payload empty or too large (max 32 MB)"})
            return

        raw_body = self.rfile.read(length)
        content_encoding = (self.headers.get("Content-Encoding") or "").strip().lower()
        if content_encoding == "gzip":
            try:
                raw_body = _gunzip_bounded(raw_body, MAX_VAULT_BYTES)
            except OverflowError:
                self._send_json(413, {"status": "error", "message": "Decompressed vault payload too large (max 32 MB)"})
                return
            except Exception:
                self._send_json(400, {"status": "error", "message": "Invalid gzip body"})
                return

        try:
            envelope = json.loads(raw_body.decode("utf-8"))
        except Exception:
            self._send_json(400, {"status": "error", "message": "Invalid JSON body"})
            return

        if not isinstance(envelope, dict):
            self._send_json(400, {"status": "error", "message": "Expected JSON object"})
            return

        account_hash = str(envelope.get("accountHash") or "").strip()
        user_slot_key = str(envelope.get("userSlotKey") or "").strip() or None
        alias_hashes = envelope.get("aliasHashes")
        vault_payload = envelope.get("vault") if isinstance(envelope.get("vault"), dict) else envelope
        device_model = str(envelope.get("deviceModel") or "iPhone")
        app_version = str(envelope.get("appVersion") or "")

        try:
            result = get_vault_store().sync_vault(
                account_hash=account_hash,
                incoming_payload=vault_payload,
                device_model=device_model,
                app_version=app_version,
                user_slot_key=user_slot_key,
                alias_hashes=alias_hashes,
            )
            self._send_json(200, result)
        except ValueError as exc:
            self._send_json(400, {"status": "error", "message": str(exc)})
        except Exception as exc:
            self._send_json(500, {"status": "error", "message": str(exc)})

    def _handle_reunion_import(self, qs: dict[str, list[str]]) -> None:
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            self._send_json(400, {"status": "error", "message": "Invalid Content-Length"})
            return
        if length <= 0 or length > MAX_MUSE_IMPORT_BYTES:
            self._send_json(413, {"status": "error", "message": "上传文件为空或超过 128 MB 限制"})
            return
        raw_body = self.rfile.read(length)
        source_name = (qs.get("filename") or [""])[0].strip() or "Apple Music Play History"
        try:
            get_reunion_store().import_bytes(raw_body, source_name=source_name)
            manifest = get_reunion_store().get_manifest(
                muse_tracks=_current_muse_tracks(),
                local_play_counts=_current_session_play_counts(),
            )
            self._send_json(200, manifest)
        except ValueError as exc:
            self._send_json(400, {"status": "error", "message": str(exc)})
        except Exception as exc:
            self._send_json(500, {"status": "error", "message": str(exc)})

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)
        if path not in (
            "/api/v1/ingest",
            "/api/v1/issues/resolve",
            "/api/v1/shadow/verdict",
            "/api/v1/muse/import",
            "/api/v1/reunion/import",
            "/api/v1/reunion/clear",
            "/api/v1/vault/sync",
        ):
            self._send_json(404, {"status": "error", "message": "Not Found"})
            return

        if not self._is_authorized():
            self._send_json(401, {"status": "error", "message": "Unauthorized"})
            return

        if path == "/api/v1/muse/import":
            self._handle_muse_import(qs)
            return

        if path == "/api/v1/reunion/import":
            self._handle_reunion_import(qs)
            return

        if path == "/api/v1/reunion/clear":
            self._send_json(200, get_reunion_store().clear())
            return

        if path == "/api/v1/vault/sync":
            self._handle_vault_sync()
            return

        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            self._send_json(400, {"status": "error", "message": "Invalid Content-Length"})
            return

        if length <= 0 or length > MAX_BODY_BYTES:
            self._send_json(413, {"status": "error", "message": "Payload empty or too large"})
            return

        raw_body = self.rfile.read(length)
        try:
            payload = json.loads(raw_body.decode("utf-8"))
        except Exception:
            self._send_json(400, {"status": "error", "message": "Invalid JSON body"})
            return

        if not isinstance(payload, dict):
            self._send_json(400, {"status": "error", "message": "Expected JSON object"})
            return

        try:
            if path == "/api/v1/issues/resolve":
                ids = payload.get("ids") if isinstance(payload.get("ids"), list) else []
                result = resolve_track_issues(
                    [str(x) for x in ids],
                    status=str(payload.get("status") or "resolved"),
                    note=str(payload.get("note") or ""),
                )
            elif path == "/api/v1/shadow/verdict":
                result = set_shadow_verdict(
                    str(payload.get("id") or ""),
                    verdict=str(payload.get("verdict") or "pending"),
                    note=str(payload.get("note") or ""),
                )
            else:
                result = ingest_batch(payload)
            self._send_json(200, result)
        except Exception as exc:
            self._send_json(500, {"status": "error", "message": str(exc)})

    def log_message(self, format: str, *args: Any) -> None:
        print(f"[{utc_now_iso()}] {self.address_string()} - {format % args}", flush=True)


def main() -> None:
    atexit.register(checkpoint_and_close_db)
    httpd = ThreadingHTTPServer((HOST, PORT), AnalyticsHandler)

    def _handle_signal(_signum: int, _frame: Any) -> None:
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _handle_signal)
        except Exception:
            pass

    print(
        f"NaviLyrics Analytics Server listening on http://{HOST}:{PORT} "
        f"(data={DATA_DIR}, token={'enabled' if INGEST_TOKEN else 'disabled'})",
        flush=True,
    )
    try:
        httpd.serve_forever()
    finally:
        httpd.server_close()
        checkpoint_and_close_db()


if __name__ == "__main__":
    main()
