#!/usr/bin/env python3
"""Unit & handler tests for Tools/AnalyticsServer/server.py (stdlib only, no sockets required)."""

from __future__ import annotations

import io
import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parent
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))


class _FakeSocket:
    def __init__(self, raw_request: bytes) -> None:
        self._rfile = io.BytesIO(raw_request)
        self._wfile = io.BytesIO()

    def makefile(self, mode: str, *_args, **_kwargs):
        return self._rfile if "r" in mode else self._wfile

    def sendall(self, data: bytes) -> None:
        self._wfile.write(data)

    def raw_response(self) -> bytes:
        return self._wfile.getvalue()


def _dispatch(handler_cls, method: str, path: str, body: bytes = b"", headers: dict[str, str] | None = None):
    hdrs = dict(headers or {})
    if body:
        hdrs.setdefault("Content-Length", str(len(body)))
    lines = [f"{method} {path} HTTP/1.1", "Host: localhost"]
    for k, v in hdrs.items():
        lines.append(f"{k}: {v}")
    raw_req = ("\r\n".join(lines) + "\r\n\r\n").encode("utf-8") + body
    sock = _FakeSocket(raw_req)
    handler_cls(sock, ("127.0.0.1", 0), None)
    raw_resp = sock.raw_response()
    head, _, payload = raw_resp.partition(b"\r\n\r\n")
    status_line = head.splitlines()[0].decode("latin-1")
    status_code = int(status_line.split()[1])
    return status_code, payload


class AnalyticsDashboardServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp_dir = tempfile.mkdtemp(prefix="navilyrics_server_test_")
        os.environ["NAVILYRICS_DATA_DIR"] = cls.tmp_dir
        os.environ["NAVILYRICS_INGEST_TOKEN"] = ""
        import server as srv  # noqa: PLC0415

        cls.srv = srv
        cls.srv.DATA_DIR = Path(cls.tmp_dir)
        cls.srv.DB_CONN = cls.srv.init_storage()

    @classmethod
    def tearDownClass(cls) -> None:
        try:
            cls.srv.DB_CONN.close()
        except Exception:
            pass
        shutil.rmtree(cls.tmp_dir, ignore_errors=True)

    def setUp(self) -> None:
        self.srv.INGEST_TOKEN = ""

    def test_ingest_dashboard_and_issue_lifecycle(self) -> None:
        batch = {
            "batchID": "batch-test-13",
            "sentAt": "2026-12-13T05:00:00Z",
            "trigger": "manual",
            "device": {
                "deviceID": "dev-1",
                "appVersion": "0.7.3",
                "buildNumber": "13",
                "osVersion": "26.1",
                "deviceModel": "iPhone",
            },
            "uiEvents": [
                {
                    "id": "ui-1",
                    "timestamp": "2026-12-13T04:55:00Z",
                    "name": "recommendation_outcome",
                    "screen": "player",
                    "properties": {
                        "songID": "s1",
                        "outcome": "completed",
                        "engine": "local-v2",
                        "source": "heartbeat_mode",
                        "automatic": "true",
                    },
                },
                {
                    "id": "ui-2",
                    "timestamp": "2026-12-13T04:56:00Z",
                    "name": "recommendation_feedback",
                    "screen": "player",
                    "properties": {
                        "songID": "s1",
                        "action": "favorite",
                        "engine": "local-v2",
                        "source": "heartbeat_mode",
                        "automatic": "true",
                    },
                },
                {
                    "id": "issue-1",
                    "timestamp": "2026-12-13T04:57:00Z",
                    "name": "track_issue_flag",
                    "screen": "player",
                    "properties": {
                        "songID": "s2",
                        "title": "爱情有什么道理",
                        "artist": "李宗盛",
                        "album": "李宗盛经典金曲",
                        "issueType": "audio_defect",
                        "issueLabel": "音频异常",
                        "note": "前奏有突兀尖峰",
                    },
                },
            ],
            "listeningSessions": [
                {
                    "id": "sess-1",
                    "startedAt": "2026-12-13T04:50:00Z",
                    "endedAt": "2026-12-13T04:54:00Z",
                    "songID": "s1",
                    "title": "晴天",
                    "artist": "周杰伦",
                    "album": "叶惠美",
                    "durationSeconds": 240,
                    "playedSeconds": 240,
                    "completionRatio": 1.0,
                    "hourOfDay": 12,
                    "dayOfWeek": 1,
                    "isWeekend": True,
                    "sourceContext": "heartbeat_mode",
                    "wasSkipped": False,
                    "wasCompleted": True,
                    "networkType": "wifi",
                    "crossfadeUsed": True,
                    "suffix": "flac",
                    "genre": "Mandopop",
                    "isHeartbeatMode": True,
                },
                {
                    "id": "sess-2",
                    "startedAt": "2026-12-13T04:54:10Z",
                    "endedAt": "2026-12-13T04:54:18Z",
                    "songID": "s2",
                    "title": "千里之外",
                    "artist": "周杰伦 / 费玉清",
                    "album": "依然范特西",
                    "durationSeconds": 250,
                    "playedSeconds": 8,
                    "completionRatio": 0.032,
                    "hourOfDay": 12,
                    "dayOfWeek": 1,
                    "isWeekend": True,
                    "sourceContext": "heartbeat_mode",
                    "wasSkipped": True,
                    "wasCompleted": False,
                    "networkType": "wifi",
                    "crossfadeUsed": False,
                    "suffix": "flac",
                    "genre": "Mandopop",
                    "isHeartbeatMode": True,
                },
            ],
            "diagnosticLogs": [
                {
                    "id": "diag-1",
                    "timestamp": "2026-12-13T04:54:00Z",
                    "category": "Crossfade",
                    "event": "start",
                    "fields": {"transitionID": "t1"},
                },
                {
                    "id": "diag-2",
                    "timestamp": "2026-12-13T04:54:02Z",
                    "category": "Crossfade",
                    "event": "finish",
                    "fields": {"transitionID": "t1", "reason": "complete", "outgoingTime": "240.00s"},
                },
            ],
        }

        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/ingest",
            json.dumps(batch).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["status"], "ok")

        # Health includes dashboard_v1 & muse_pack_v1
        code, body = _dispatch(self.srv.AnalyticsHandler, "GET", "/health")
        self.assertEqual(code, 200)
        health = json.loads(body)
        self.assertEqual(health["serverVersion"], "0.7.5")
        self.assertIn("dashboard_v1", health["capabilities"])
        self.assertIn("muse_pack_v1", health["capabilities"])

        # Dashboard HTML served on / and /dashboard
        for route in ("/", "/dashboard"):
            code, html = _dispatch(self.srv.AnalyticsHandler, "GET", route)
            self.assertEqual(code, 200)
            self.assertIn("NaviLyrics 个人数据看板", html.decode("utf-8"))

        # Dashboard JSON reflects exact aggregates including duet overlap & early skip
        code, body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard?days=all&build=13")
        self.assertEqual(code, 200)
        dash = json.loads(body)
        self.assertEqual(dash["overview"]["totalSessions"], 2)
        self.assertEqual(dash["overview"]["completedSessions"], 1)
        self.assertEqual(dash["overview"]["earlySkipSessions"], 1)
        self.assertEqual(dash["overview"]["openTrackIssues"], 1)
        self.assertEqual(dash["health"]["crossfade"]["byReason"], {"complete": 1})

        build_row = dash["recommendations"]["byBuild"][0]
        self.assertEqual(build_row["buildNumber"], "13")
        self.assertEqual(build_row["comparablePairs"], 1)
        self.assertEqual(build_row["adjacentSameArtistPairs"], 1)

        # Resolve the track issue and verify open count drops to 0
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/issues/resolve",
            json.dumps({"ids": ["issue-1"], "status": "resolved", "note": "待换录音室版"}).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["updated"], 1)

        code, body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard?days=all&build=13")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["overview"]["openTrackIssues"], 0)

    def test_bearer_token_protects_api_but_allows_dashboard_shell(self) -> None:
        self.srv.INGEST_TOKEN = "my-secret-token"
        code, _ = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard")
        self.assertEqual(code, 401)

        code, _ = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            "/api/v1/dashboard",
            headers={"Authorization": "Bearer my-secret-token"},
        )
        self.assertEqual(code, 200)

        code, _ = _dispatch(self.srv.AnalyticsHandler, "GET", "/dashboard")
        self.assertEqual(code, 200)

        code, _ = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/manifest")
        self.assertEqual(code, 401)
        code, _ = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            "/api/v1/muse/manifest",
            headers={"Authorization": "Bearer my-secret-token"},
        )
        self.assertEqual(code, 200)

    def test_muse_sql_import_pack_similarity_and_corrupt_rejection(self) -> None:
        import hashlib
        import struct

        def _vec_hex(v0: float, v1: float) -> str:
            vals = [0.0] * 200
            vals[0] = v0
            vals[1] = v1
            return r"\\x" + struct.pack("<200f", *vals).hex()

        sample_sql = "\n".join([
            "-- Fake AudioMuse pg_dump",
            "COPY public.score (item_id, title, author, album, album_artist, tempo, key, scale, mood_vector, energy, other_features, year, rating, file_path, search_u) FROM stdin;",
            "id_a\tCruel Summer\tTaylor Swift\tLover\tTaylor Swift\t85.2\tA\tminor\tpop:0.9,bright:0.6\t0.25\t\\N\t2019\t\\N\t/music/a.flac\tcruel",
            "id_b\tCool\tDua Lipa\tFuture Nostalgia\tDua Lipa\t89.3\tB\tminor\tpop:0.8,dance:0.7\t0.27\t\\N\t2020\t\\N\t/music/b.flac\tcool",
            "id_c\tStyle\tTaylor Swift\t1989\tTaylor Swift\t95.0\tD\tminor\tpop:0.85\t0.24\t\\N\t2014\t\\N\t/music/c.flac\tstyle",
            "id_d\tAcoustic Ballad\tAdele\t21\tAdele\t68.0\tC\tminor\tcalm:0.9\t0.05\t\\N\t2011\t\\N\t/music/d.flac\tacoustic",
            r"\.",
            "COPY public.embedding (item_id, embedding) FROM stdin;",
            f"id_a\t{_vec_hex(1.0, 0.1)}",
            f"id_b\t{_vec_hex(0.98, 0.12)}",
            f"id_c\t{_vec_hex(0.99, 0.11)}",
            f"id_d\t{_vec_hex(0.0, 1.0)}",
            r"\.",
            "",
        ]).encode("utf-8")

        # Upload import
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/muse/import?filename=test_backup.sql",
            sample_sql,
        )
        self.assertEqual(code, 200)
        manifest = json.loads(body)
        self.assertEqual(manifest["status"], "ok")
        self.assertEqual(manifest["trackCount"], 4)
        self.assertEqual(manifest["dimensions"], 200)
        self.assertEqual(manifest["files"]["vectors"]["bytes"], 4 * 200 * 4)

        # Verify tracks & vectors SHA-256 match manifest
        code, tracks_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/tracks")
        self.assertEqual(code, 200)
        self.assertEqual(hashlib.sha256(tracks_raw).hexdigest(), manifest["files"]["tracks"]["sha256"])

        code, vecs_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/vectors")
        self.assertEqual(code, 200)
        self.assertEqual(hashlib.sha256(vecs_raw).hexdigest(), manifest["files"]["vectors"]["sha256"])

        # Search & similarity (excluding same artist Taylor Swift -> Cool must beat Acoustic Ballad)
        code, search_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/search?q=cruel")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(search_body)["items"][0]["id"], "id_a")

        code, sim_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/similar?songID=id_a&limit=5&sameArtist=0")
        self.assertEqual(code, 200)
        sim = json.loads(sim_body)
        neighbor_ids = [n["id"] for n in sim["neighbors"]]
        self.assertEqual(neighbor_ids, ["id_b", "id_d"])
        self.assertGreater(sim["neighbors"][0]["similarity"], 0.99)

        # Corrupt SQL must be rejected with 400 and leave existing valid pack intact
        code, _ = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/muse/import?filename=broken.sql",
            b"SELECT 1; -- not an AudioMuse dump",
        )
        self.assertEqual(code, 400)
        code, after_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/manifest")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(after_body)["snapshotID"], manifest["snapshotID"])


if __name__ == "__main__":
    unittest.main()
