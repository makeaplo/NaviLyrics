#!/usr/bin/env python3
"""
NaviLyrics Self-Hosted Analytics & Diagnostics Receiver (Zero-Dependency Python 3).

Runs cleanly on QNAP Container Station / Docker / any Python 3.10+ host.
Stores incoming batches into SQLite (/data/analytics.db) and appends daily JSONL
archives (/data/logs/YYYY-MM-DD.jsonl) for easy inspection or AI analysis.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import sqlite3
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

HOST = os.environ.get("NAVILYRICS_HOST", "0.0.0.0")
PORT = int(os.environ.get("NAVILYRICS_PORT", "8787"))
DATA_DIR = Path(os.environ.get("NAVILYRICS_DATA_DIR", "/data"))
INGEST_TOKEN = os.environ.get("NAVILYRICS_INGEST_TOKEN", "").strip()
MAX_BODY_BYTES = int(os.environ.get("NAVILYRICS_MAX_BODY_BYTES", str(2 * 1024 * 1024)))
SERVER_VERSION = "0.7.1"
SCHEMA_MIGRATION = 3
CAPABILITIES = ["track_issues", "diag_dedupe", "session_v07"]

DB_LOCK = threading.Lock()


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def init_storage() -> sqlite3.Connection:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    (DATA_DIR / "logs").mkdir(parents=True, exist_ok=True)
    db_path = DATA_DIR / "analytics.db"
    conn = sqlite3.connect(str(db_path), check_same_thread=False)
    conn.execute("PRAGMA journal_mode=WAL;")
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

        CREATE INDEX IF NOT EXISTS idx_ui_events_name ON ui_events(name);
        CREATE INDEX IF NOT EXISTS idx_sessions_started ON listening_sessions(started_at);
        CREATE INDEX IF NOT EXISTS idx_sessions_hour ON listening_sessions(hour_of_day);
        CREATE INDEX IF NOT EXISTS idx_diag_category ON diagnostic_logs(category, event);
        CREATE INDEX IF NOT EXISTS idx_track_issues_status ON track_issues(status, created_at);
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
    log_path = DATA_DIR / "logs" / f"{day}.jsonl"
    record = {"receivedAt": received_at, **payload}
    with log_path.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, ensure_ascii=False) + "\n")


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
                    pause_count, skip_position_seconds, is_heartbeat_mode
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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

        DB_CONN.commit()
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


class AnalyticsHandler(BaseHTTPRequestHandler):
    server_version = "NaviLyricsAnalytics/1.0"

    def _send_json(self, status_code: int, body: dict[str, Any]) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _is_authorized(self) -> bool:
        if not INGEST_TOKEN:
            return True
        auth = (self.headers.get("Authorization") or "").strip()
        return auth == f"Bearer {INGEST_TOKEN}"

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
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

        if path == "/api/v1/issues":
            if not self._is_authorized():
                self._send_json(401, {"status": "error", "message": "Unauthorized"})
                return
            status_filter = "open"
            if "status=all" in self.path:
                status_filter = "all"
            elif "status=resolved" in self.path:
                status_filter = "resolved"
            self._send_json(200, list_track_issues(status_filter))
            return

        self._send_json(404, {"status": "error", "message": "Not Found"})

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0]
        if path not in ("/api/v1/ingest", "/api/v1/issues/resolve"):
            self._send_json(404, {"status": "error", "message": "Not Found"})
            return

        if not self._is_authorized():
            self._send_json(401, {"status": "error", "message": "Unauthorized"})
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
            else:
                result = ingest_batch(payload)
            self._send_json(200, result)
        except Exception as exc:
            self._send_json(500, {"status": "error", "message": str(exc)})

    def log_message(self, format: str, *args: Any) -> None:
        print(f"[{utc_now_iso()}] {self.address_string()} - {format % args}", flush=True)


def main() -> None:
    print(
        f"NaviLyrics Analytics Server listening on http://{HOST}:{PORT} "
        f"(data={DATA_DIR}, token={'enabled' if INGEST_TOKEN else 'disabled'})",
        flush=True,
    )
    httpd = ThreadingHTTPServer((HOST, PORT), AnalyticsHandler)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
