#!/usr/bin/env python3
"""Unit & handler tests for Tools/AnalyticsServer/server.py (stdlib only, no sockets required)."""

from __future__ import annotations

import datetime as dt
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
        self.assertEqual(health["serverVersion"], "0.9.0")
        self.assertIn("dashboard_v1", health["capabilities"])
        self.assertIn("muse_pack_v1", health["capabilities"])
        self.assertIn("vault_backup_v1", health["capabilities"])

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

    def test_personal_vault_non_destructive_sync_restore_and_snapshots(self) -> None:
        import gzip

        account_hash = "e51b502ad0e2246f738c0003fb80747ff977a59ba9a65ab4bba46d90914e9bf8"

        # 1. Invalid accountHash rejected (path traversal protection)
        code, _ = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/vault/manifest?accountHash=../etc")
        self.assertEqual(code, 400)

        # 2. Empty manifest initially
        code, body = _dispatch(self.srv.AnalyticsHandler, "GET", f"/api/v1/vault/manifest?accountHash={account_hash}")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(body)["status"], "empty")

        # 3. Initial sync uploads AI insight + translation + user lyrics + history + session
        payload1 = {
            "accountHash": account_hash,
            "deviceModel": "iPhone 16 Pro",
            "appVersion": "0.8.1",
            "vault": {
                "schemaVersion": 1,
                "aiInsights": [
                    {
                        "record": {
                            "targetKey": "album-1",
                            "kind": "album",
                            "title": "八度空间",
                            "subtitle": "周杰伦",
                            "generatedAt": "2026-12-15T01:00:00Z",
                            "model": "deepseek-chat",
                        },
                        "insight": {
                            "objectiveNotes": "obj1",
                            "subjectiveNotes": "sub1",
                            "listeningMood": "mood1",
                            "tags": ["华语"],
                            "generatedAt": "2026-12-15T01:00:00Z",
                        },
                    }
                ],
                "aiTranslations": {
                    "records": [
                        {
                            "songID": "s-en-1",
                            "title": "Weather",
                            "artist": "Novo Amor",
                            "album": "乐趣精选",
                            "translatedLineCount": 24,
                            "translatedAt": "2026-12-15T01:05:00Z",
                            "model": "deepseek-chat",
                        }
                    ],
                    "skippedSongIDs": ["s-cn-1"],
                },
                "translatedLyrics": [
                    {"songID": "s-en-1", "origin": "online", "rawLRC": "[00:01.00]Test", "savedAt": "2026-12-15T01:05:00Z"}
                ],
                "userLyricsOverrides": [
                    {"songID": "s-user-1", "origin": "online", "rawLRC": "[00:02.00]Custom", "savedAt": "2026-12-12T11:26:00Z"}
                ],
                "listeningHistory": [
                    {"id": "s-1", "title": "半岛铁盒", "artist": "周杰伦", "album": "八度空间", "duration": 319, "lastPlayedAt": "2026-12-15T01:00:00Z", "playCount": 5}
                ],
                "playbackBehavior": [
                    {"id": "s-1", "title": "半岛铁盒", "artist": "周杰伦", "album": "八度空间", "duration": 319, "playCount": 5, "completionCount": 4, "skipCount": 0, "lastPlayedAt": "2026-12-15T01:00:00Z"}
                ],
                "snoozedTracks": {"s-mute": "2027-01-14T00:00:00Z"},
                "listeningSessions": [
                    {"id": "sess-1", "startedAt": "2026-12-15T01:00:00Z", "songID": "s-1"}
                ],
            },
        }
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/vault/sync",
            gzip.compress(json.dumps(payload1).encode("utf-8")),
            headers={"Content-Encoding": "gzip"},
        )
        self.assertEqual(code, 200)
        res1 = json.loads(body)
        self.assertTrue(res1["serverChanged"])
        self.assertFalse(res1["clientNeedsPull"])
        self.assertEqual(res1["manifest"]["counts"]["aiInsights"], 1)
        self.assertEqual(res1["manifest"]["counts"]["aiTranslations"], 1)
        self.assertEqual(res1["manifest"]["counts"]["userLyricsOverrides"], 1)

        # 4. Sync from a brand-new EMPTY wiped device must NEVER erase NAS vault,
        # and must signal clientNeedsPull=True!
        empty_payload = {
            "accountHash": account_hash,
            "vault": {"schemaVersion": 1},
        }
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/vault/sync",
            json.dumps(empty_payload).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        res_empty = json.loads(body)
        self.assertFalse(res_empty["serverChanged"])
        self.assertTrue(res_empty["clientNeedsPull"])
        self.assertEqual(res_empty["manifest"]["counts"]["aiInsights"], 1)
        self.assertEqual(res_empty["manifest"]["counts"]["userLyricsOverrides"], 1)

        # 5. Adding a 2nd AI insight creates a rolling snapshot and merges cleanly
        payload2 = {
            "accountHash": account_hash,
            "vault": {
                "schemaVersion": 1,
                "aiInsights": [
                    {
                        "record": {
                            "targetKey": "artist-1",
                            "kind": "artist",
                            "title": "周杰伦",
                            "subtitle": "10 张专辑",
                            "generatedAt": "2026-12-15T02:00:00Z",
                            "model": "deepseek-chat",
                        },
                        "insight": {
                            "objectiveNotes": "obj2",
                            "subjectiveNotes": "sub2",
                            "listeningMood": "mood2",
                            "tags": ["华语流行"],
                            "generatedAt": "2026-12-15T02:00:00Z",
                        },
                    }
                ],
            },
        }
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/vault/sync",
            json.dumps(payload2).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        res2 = json.loads(body)
        self.assertTrue(res2["serverChanged"])
        self.assertTrue(res2["clientNeedsPull"])
        self.assertEqual(res2["manifest"]["counts"]["aiInsights"], 2)
        self.assertEqual(res2["manifest"]["snapshotCount"], 1)

        # 6. Download returns full merged vault with both AI insights intact
        code, dl_body = _dispatch(self.srv.AnalyticsHandler, "GET", f"/api/v1/vault/download?accountHash={account_hash}")
        self.assertEqual(code, 200)
        vault = json.loads(dl_body)
        keys = {x["record"]["targetKey"] for x in vault["aiInsights"]}
        self.assertEqual(keys, {"album-1", "artist-1"})
        self.assertEqual(len(vault["userLyricsOverrides"]), 1)
        self.assertEqual(len(vault["listeningSessions"]), 1)

        # 7. Bearer token protects vault endpoints
        self.srv.INGEST_TOKEN = "vault-secret"
        code, _ = _dispatch(self.srv.AnalyticsHandler, "GET", f"/api/v1/vault/manifest?accountHash={account_hash}")
        self.assertEqual(code, 401)
        code, _ = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            f"/api/v1/vault/manifest?accountHash={account_hash}",
            headers={"Authorization": "Bearer vault-secret"},
        )
        self.assertEqual(code, 200)

    def test_vault_user_slot_preserves_single_backup_across_different_routes_and_isolates_users(self) -> None:
        hash_tailscale = "11112222333344445555666677778888"
        hash_lan_reinstall = "9999aaaabbbbccccddddeeeeffff0000"
        hash_domain_reinstall = "aaaabbbbccccdddd1111222233334444"
        hash_other_user = "ffff0000111122223333444455556666"
        slot_alice = "a11ce000000000000000000000000001"
        slot_bob = "b0b00000000000000000000000000002"

        # 1. Alice initially backs up using Tailscale route hash + userSlotKey
        alice_payload = {
            "accountHash": hash_tailscale,
            "userSlotKey": slot_alice,
            "vault": {
                "schemaVersion": 1,
                "listeningHistory": [
                    {
                        "id": "song-1",
                        "title": "普通朋友",
                        "artist": "陶喆",
                        "album": "I'm OK",
                        "duration": 250,
                        "playCount": 12,
                        "lastPlayedAt": "2026-12-19T12:00:00Z",
                    }
                ],
            },
        }
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/vault/sync",
            json.dumps(alice_payload).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        res1 = json.loads(body)
        self.assertEqual(res1["manifest"]["accountHash"], hash_tailscale)
        self.assertEqual(res1["manifest"]["counts"]["listeningHistory"], 1)

        # 2. Alice wipes her phone and signs in from home LAN IP (brand-new accountHash, same userSlotKey)
        code, m_body = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            f"/api/v1/vault/manifest?accountHash={hash_lan_reinstall}&userSlotKey={slot_alice}",
        )
        self.assertEqual(code, 200)
        manifest_lan = json.loads(m_body)
        self.assertEqual(manifest_lan["status"], "ok")
        self.assertEqual(manifest_lan["accountHash"], hash_tailscale)
        self.assertEqual(manifest_lan["counts"]["listeningHistory"], 1)

        # 3. Sync from wiped LAN reinstall must resolve to Alice's existing slot and signal clientNeedsPull=True
        wiped_lan_sync = {
            "accountHash": hash_lan_reinstall,
            "userSlotKey": slot_alice,
            "vault": {"schemaVersion": 1},
        }
        code, s_body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/vault/sync",
            json.dumps(wiped_lan_sync).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        res_wiped = json.loads(s_body)
        self.assertFalse(res_wiped["serverChanged"])
        self.assertTrue(res_wiped["clientNeedsPull"])
        self.assertEqual(res_wiped["manifest"]["accountHash"], hash_tailscale)

        # 4. Download via public domain reinstall hash + same userSlotKey returns Alice's exact vault
        code, dl_body = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            f"/api/v1/vault/download?accountHash={hash_domain_reinstall}&userSlotKey={slot_alice}",
        )
        self.assertEqual(code, 200)
        dl = json.loads(dl_body)
        self.assertEqual(len(dl["listeningHistory"]), 1)
        self.assertEqual(dl["listeningHistory"][0]["title"], "普通朋友")

        # 5. Another user (Bob) on the same NAS stays strictly isolated and sees empty manifest
        code, bob_body = _dispatch(
            self.srv.AnalyticsHandler,
            "GET",
            f"/api/v1/vault/manifest?accountHash={hash_other_user}&userSlotKey={slot_bob}",
        )
        self.assertEqual(code, 200)
        bob_manifest = json.loads(bob_body)
        self.assertEqual(bob_manifest["status"], "empty")
        self.assertEqual(bob_manifest["counts"]["listeningHistory"], 0)

    def test_vault_rejects_gzip_bomb_and_recovers_from_corrupt_primary_via_snapshot(self) -> None:
        import gzip

        # 1. Bounded gunzip rejects decompressed payload exceeding MAX_VAULT_BYTES with HTTP 413
        old_cap = self.srv.MAX_VAULT_BYTES
        try:
            self.srv.MAX_VAULT_BYTES = 1024
            big_json = json.dumps({"accountHash": "abcd1234abcd1234", "pad": "A" * 4096}).encode("utf-8")
            compressed_bomb = gzip.compress(big_json)
            self.assertLess(len(compressed_bomb), 1024)
            code, _ = _dispatch(
                self.srv.AnalyticsHandler,
                "POST",
                "/api/v1/vault/sync",
                compressed_bomb,
                headers={"Content-Encoding": "gzip"},
            )
            self.assertEqual(code, 413)
        finally:
            self.srv.MAX_VAULT_BYTES = old_cap

        # 2. Corrupt primary vault.json.gz automatically recovers from newest rolling snapshot
        acct = "c0ffee0011223344556677889900aabb"
        store = self.srv.get_vault_store()
        store.sync_vault(
            acct,
            {
                "schemaVersion": 1,
                "listeningHistory": [
                    {
                        "id": "s-recover",
                        "title": "流沙",
                        "artist": "陶喆",
                        "album": "David Tao",
                        "duration": 240,
                        "playCount": 3,
                        "lastPlayedAt": "2026-12-19T12:00:00Z",
                    }
                ],
            },
        )
        # Second write creates a rolling snapshot containing s-recover
        store.sync_vault(
            acct,
            {
                "schemaVersion": 1,
                "listeningHistory": [
                    {
                        "id": "s-recover-2",
                        "title": "找自己",
                        "artist": "陶喆",
                        "album": "I'm OK",
                        "duration": 260,
                        "playCount": 4,
                        "lastPlayedAt": "2026-12-19T13:00:00Z",
                    }
                ],
            },
        )
        # Corrupt the primary vault file on disk
        primary_path = store._vault_path(acct)
        primary_path.write_bytes(b"corrupted-garbage-not-gzip")

        recovered_bytes = store.read_vault_json_bytes(acct)
        self.assertIsNotNone(recovered_bytes)
        recovered = json.loads(recovered_bytes.decode("utf-8"))
        self.assertEqual({x["id"] for x in recovered["listeningHistory"]}, {"s-recover"})

    def test_shadow_evaluation_ingest_counterfactual_and_verdict(self) -> None:
        # 1. Ingest a batch with 1 shadow evaluation + post-round listening sessions
        batch = {
            "schemaVersion": 1,
            "batchID": "batch-shadow-1",
            "sentAt": "2026-12-21T01:00:00Z",
            "trigger": "test",
            "device": {
                "deviceID": "dev-1",
                "appVersion": "0.9.1",
                "buildNumber": "29",
                "osVersion": "iOS 18",
                "deviceModel": "iPhone",
            },
            "uiEvents": [],
            "listeningSessions": [
                # Removed prod track 'p-skip' was skipped by user -> Shadow Dodge!
                {
                    "id": "sess-dodge",
                    "startedAt": "2026-12-21T00:15:00Z",
                    "endedAt": "2026-12-21T00:15:12Z",
                    "songID": "p-skip",
                    "title": "Repeated Song",
                    "artist": "Headliner",
                    "album": "A",
                    "durationSeconds": 220,
                    "playedSeconds": 12,
                    "completionRatio": 0.05,
                    "hourOfDay": 0,
                    "dayOfWeek": 2,
                    "isWeekend": False,
                    "sourceContext": "heartbeat_mode",
                    "wasSkipped": True,
                    "wasCompleted": False,
                    "networkType": "wifi",
                    "crossfadeUsed": True,
                    "isHeartbeatMode": True,
                },
                # Added shadow track 's-hit' was independently played & completed 1 day later -> Shadow Prophecy!
                {
                    "id": "sess-prophecy",
                    "startedAt": "2026-12-22T02:00:00Z",
                    "endedAt": "2026-12-22T02:04:00Z",
                    "songID": "s-hit",
                    "title": "Hidden Gem",
                    "artist": "Second Tier Fav",
                    "album": "B",
                    "durationSeconds": 240,
                    "playedSeconds": 238,
                    "completionRatio": 0.99,
                    "hourOfDay": 2,
                    "dayOfWeek": 3,
                    "isWeekend": False,
                    "sourceContext": "album",
                    "wasSkipped": False,
                    "wasCompleted": True,
                    "networkType": "wifi",
                    "crossfadeUsed": False,
                    "isHeartbeatMode": False,
                },
            ],
            "diagnosticLogs": [],
            "shadowEvaluations": [
                {
                    "id": "shadow-eval-1",
                    "createdAt": "2026-12-21T00:10:00Z",
                    "experimentID": "artist_cooldown_v1",
                    "experimentName": "长听跨轮歌手降温 v1",
                    "prodEngine": "local-v3",
                    "shadowEngine": "local-v3-shadow:artist_cooldown_v1",
                    "steerMode": "flow",
                    "trigger": "heartbeat_replenish",
                    "seedSongID": "seed-1",
                    "seedTitle": "稻香",
                    "seedArtist": "周杰伦",
                    "sessionWindowSize": 24,
                    "candidateCount": 1855,
                    "overlapCount": 1,
                    "replacedCount": 1,
                    "prodMetrics": {
                        "trackCount": 2,
                        "uniqueArtistCount": 1,
                        "topArtistName": "Headliner",
                        "topArtistCount": 2,
                        "topArtistShare": 1.0,
                        "avgAcousticSimilarity": 0.84,
                        "avgBPMJump": 10.0,
                        "adjacentSameArtistCount": 1,
                    },
                    "shadowMetrics": {
                        "trackCount": 2,
                        "uniqueArtistCount": 2,
                        "topArtistName": "Headliner",
                        "topArtistCount": 1,
                        "topArtistShare": 0.5,
                        "avgAcousticSimilarity": 0.82,
                        "avgBPMJump": 8.0,
                        "adjacentSameArtistCount": 0,
                    },
                    "prodTracks": [
                        {"songID": "keep-1", "title": "Keeper", "artist": "Headliner", "album": "A", "bpm": 100, "acousticSimilarity": 0.86, "reason": "顺着当前"},
                        {"songID": "p-skip", "title": "Repeated Song", "artist": "Headliner", "album": "A", "bpm": 110, "acousticSimilarity": 0.82, "reason": "顺着当前"},
                    ],
                    "shadowTracks": [
                        {"songID": "keep-1", "title": "Keeper", "artist": "Headliner", "album": "A", "bpm": 100, "acousticSimilarity": 0.86, "reason": "顺着当前"},
                        {"songID": "s-hit", "title": "Hidden Gem", "artist": "Second Tier Fav", "album": "B", "bpm": 108, "acousticSimilarity": 0.82, "reason": "声学契合"},
                    ],
                    "elapsedMs": 12.4,
                }
            ],
        }
        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/ingest",
            json.dumps(batch).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        res = json.loads(body)
        self.assertIn("shadow_eval_v1", res["capabilities"])
        self.assertEqual(res["accepted"]["shadowEvaluations"], 1)

        # 2. Dashboard & /api/v1/shadow compute counterfactual dodge + prophecy accurately
        code, dash_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard?days=all&build=all")
        self.assertEqual(code, 200)
        shadow = json.loads(dash_body)["shadow"]
        self.assertEqual(shadow["summary"]["totalRounds"], 1)
        self.assertEqual(shadow["summary"]["diffRounds"], 1)
        self.assertEqual(shadow["summary"]["counterfactual"]["shadowDodges"], 1)
        self.assertEqual(shadow["summary"]["counterfactual"]["shadowProphecies"], 1)
        self.assertEqual(shadow["rounds"][0]["removedTracks"][0]["postOutcome"], "skipped")
        self.assertEqual(shadow["rounds"][0]["addedTracks"][0]["postOutcome"], "prophecy_hit")

        # 3. Record human verdict via POST /api/v1/shadow/verdict
        code, v_body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/shadow/verdict",
            json.dumps({"id": "shadow-eval-1", "verdict": "shadow_better", "note": "换得更舒服"}).encode("utf-8"),
        )
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(v_body)["updated"], 1)

        code, sh_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/shadow?experiment=artist_cooldown_v1")
        self.assertEqual(code, 200)
        sh = json.loads(sh_body)
        self.assertEqual(sh["summary"]["verdicts"]["shadowBetter"], 1)
        self.assertEqual(sh["summary"]["verdicts"]["shadowWinRate"], 1.0)
        self.assertEqual(sh["summary"]["verdicts"]["noRegressionRate"], 1.0)
        self.assertEqual(sh["rounds"][0]["verdictNote"], "换得更舒服")

    def test_muse_rich_clap_vibes_key_and_2d_map(self) -> None:
        import hashlib
        import struct

        def _vec_hex(dims: int, v0: float, v1: float) -> str:
            vals = [0.0] * dims
            vals[0] = v0
            vals[1] = v1
            return r"\\x" + struct.pack(f"<{dims}f", *vals).hex()

        proj_hex = r"\\x" + struct.pack("<6f", -2.0, 0.0, 2.0, 4.0, 0.0, 2.0).hex()
        id_map_json = json.dumps(["id_a", "id_b", "id_c"])

        sample_sql = "\n".join([
            "COPY public.score (item_id, title, author, album, album_artist, tempo, key, scale, mood_vector, energy, other_features, year, rating, file_path, search_u) FROM stdin;",
            "id_a\tNight Drive\tArtist A\tAlb A\tArtist A\t90.0\tC\tminor\tpop:0.8,chill:0.7,ambient:0.6,female vocalists:0.5,soft:0.4\t0.15\tdanceable:0.42,aggressive:0.20,happy:0.48,party:0.25,relaxed:0.82,sad:0.60\t2024\t\\N\t/music/a.flac\ta",
            "id_b\tMoonlight\tArtist B\tAlb B\tArtist B\t92.0\tG\tminor\tpop:0.75,chill:0.72\t0.17\tdanceable:0.45,aggressive:0.22,happy:0.50,party:0.28,relaxed:0.80,sad:0.58\t2024\t\\N\t/music/b.flac\tb",
            "id_c\tClub Drop\tArtist C\tAlb C\tArtist C\t128.0\tF#\tminor\tdance:0.9,party:0.88\t0.34\tdanceable:0.91,aggressive:0.78,happy:0.80,party:0.92,relaxed:0.20,sad:0.15\t2024\t\\N\t/music/c.flac\tc",
            r"\.",
            "COPY public.embedding (item_id, embedding) FROM stdin;",
            f"id_a\t{_vec_hex(200, 1.0, 0.0)}",
            f"id_b\t{_vec_hex(200, 0.5, 0.866)}",
            f"id_c\t{_vec_hex(200, 0.9, 0.435)}",
            r"\.",
            "COPY public.clap_embedding (item_id, embedding) FROM stdin;",
            f"id_a\t{_vec_hex(512, 1.0, 0.0)}",
            f"id_b\t{_vec_hex(512, 0.99, 0.14)}",
            f"id_c\t{_vec_hex(512, 0.0, 1.0)}",
            r"\.",
            "COPY public.map_projection_data (index_name, projection_data, id_map_json, embedding_dimension, created_at) FROM stdin;",
            f"main_map\t{proj_hex}\t{id_map_json}\t2\t2026-12-25 17:00:00",
            r"\.",
            "",
        ]).encode("utf-8")

        code, body = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/muse/import?filename=rich.sql", sample_sql)
        self.assertEqual(code, 200)
        manifest = json.loads(body)
        self.assertEqual(manifest["stats"]["clapCount"], 3)
        self.assertEqual(manifest["stats"]["vibesCount"], 3)
        self.assertEqual(manifest["stats"]["keyCount"], 3)
        self.assertEqual(manifest["stats"]["mapCount"], 3)
        self.assertIn("clap", manifest["files"])
        self.assertEqual(manifest["files"]["clap"]["dimensions"], 512)

        # Verify /api/v1/muse/clap binary & SHA-256
        code, clap_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/clap")
        self.assertEqual(code, 200)
        self.assertEqual(len(clap_raw), 3 * 512 * 4)
        self.assertEqual(hashlib.sha256(clap_raw).hexdigest(), manifest["files"]["clap"]["sha256"])

        # Verify tracks.json rich fields
        code, tracks_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/tracks")
        self.assertEqual(code, 200)
        tracks = {t["id"]: t for t in json.loads(tracks_raw)}
        self.assertEqual(tracks["id_a"]["key"], "C")
        self.assertAlmostEqual(tracks["id_a"]["vibes"]["relaxed"], 0.82)
        self.assertEqual(len(tracks["id_a"]["moodScores"]), 5)
        self.assertEqual(tracks["id_a"]["mapXY"], [-1.0, -1.0])
        self.assertEqual(tracks["id_b"]["mapXY"], [1.0, 1.0])

        # Verify hybrid similarity favors id_b (CLAP twin) while pure musicnn favors id_c
        code, sim_hyb = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/similar?songID=id_a&mode=hybrid")
        self.assertEqual(code, 200)
        hyb = json.loads(sim_hyb)
        self.assertEqual(hyb["mode"], "hybrid")
        self.assertEqual(hyb["neighbors"][0]["id"], "id_b")
        self.assertTrue(hyb["neighbors"][0]["harmonicMatch"])  # C <-> G (fifth)
        self.assertGreater(hyb["neighbors"][0]["vibeSimilarity"], 0.9)

        code, sim_m = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/similar?songID=id_a&mode=musicnn")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(sim_m)["neighbors"][0]["id"], "id_c")

        # Verify /api/v1/muse/map returns real SQLite play counts (no DB_PATH NameError)
        play_batch = {
            "schemaVersion": 1,
            "batchID": "batch-map-play-1",
            "sentAt": "2026-12-26T00:10:00Z",
            "trigger": "test",
            "device": {"deviceID": "dev-map", "appVersion": "0.9.1", "buildNumber": "32", "osVersion": "iOS 18", "deviceModel": "iPhone"},
            "uiEvents": [],
            "listeningSessions": [
                {
                    "id": "sess-map-a",
                    "startedAt": "2026-12-26T00:05:00Z",
                    "endedAt": "2026-12-26T00:08:30Z",
                    "songID": "id_a",
                    "title": "Night Drive",
                    "artist": "Artist A",
                    "album": "Alb A",
                    "durationSeconds": 210,
                    "playedSeconds": 208,
                    "completionRatio": 0.99,
                    "hourOfDay": 8,
                    "dayOfWeek": 7,
                    "isWeekend": True,
                    "sourceContext": "heartbeat_mode",
                    "wasSkipped": False,
                    "wasCompleted": True,
                    "networkType": "wifi",
                    "crossfadeUsed": True,
                    "isHeartbeatMode": True,
                }
            ],
            "diagnosticLogs": [],
        }
        code, _ = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/ingest", json.dumps(play_batch).encode("utf-8"))
        self.assertEqual(code, 200)

        code, map_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/muse/map")
        self.assertEqual(code, 200)
        mp = json.loads(map_body)
        self.assertEqual(mp["count"], 3)
        self.assertTrue(mp["hasClap"])
        pts_by_id = {p["id"]: p for p in mp["points"]}
        self.assertEqual(pts_by_id["id_a"]["plays"], 1)
        self.assertEqual(pts_by_id["id_b"]["plays"], 0)
        self.assertIsNotNone(pts_by_id["id_a"].get("vibesPct"))

    def test_muse_calibrated_vibes_separate_compressed_real_world_scores(self) -> None:
        from muse_pack import _compute_calibrated_vibes, vibe_similarity

        # Simulate 24 real-world AudioMuse tracks compressed into [0.58, 0.70]
        tracks = []
        for i in range(24):
            frac = i / 23.0
            tracks.append({
                "id": f"t{i}",
                "vibes": {
                    "relaxed": round(0.58 + 0.12 * (1.0 - frac), 3),
                    "sad": round(0.58 + 0.10 * (1.0 - frac), 3),
                    "danceable": round(0.60 + 0.10 * frac, 3),
                    "party": round(0.58 + 0.12 * frac, 3),
                    "happy": round(0.60 + 0.08 * frac, 3),
                    "aggressive": round(0.58 + 0.09 * frac, 3),
                },
            })
        cal = _compute_calibrated_vibes(tracks)
        # Calmest track vs next-calmest should be very similar; calmest vs club banger should be far apart
        sim_twins = vibe_similarity(cal["t0"], cal["t1"])
        sim_clash = vibe_similarity(cal["t0"], cal["t23"])
        self.assertIsNotNone(sim_twins)
        self.assertIsNotNone(sim_clash)
        self.assertGreater(sim_twins, 0.90)
        self.assertLess(sim_clash, 0.10)

    def test_apple_reunion_zip_import_cleaning_and_clear(self) -> None:
        import zipfile

        # Nested ZIP matching Apple Privacy Part 1 structure
        csv_text = "\n".join([
            "Country,Track Identifier,Media type,Date Played,Hours,Play Duration Milliseconds,End Reason Type,Source Type,Play Count,Skip Count,Ignore For Recommendations,Track Reference,Track Description",
            # Video row must be skipped
            "China,100,VIDEO,20240101,10,180000,NATURAL_END_OF_TRACK,IPHONE,5,0,false,100,Singer - Video Song",
            # Traditional Chinese song played across 3 distinct days >90d ago -> kept & normalized to Simplified!
            "China,201,AUDIO,20210410,10,200000,NATURAL_END_OF_TRACK,IPHONE,2,0,false,201,林俊傑 - 心牆",
            "China,201,AUDIO,20210412,11,200000,NATURAL_END_OF_TRACK,IPHONE,1,0,false,201,林俊傑 - 心牆",
            "China,202,AUDIO,20210425,12,200000,NATURAL_END_OF_TRACK,IPHONE,3,0,false,202,林俊傑 - 心牆",
            # Ignore For Recommendations == true on ANY row excludes entire song
            "China,301,AUDIO,20230101,10,200000,NATURAL_END_OF_TRACK,IPHONE,5,0,false,301,Artist X - Ignored Song",
            "China,301,AUDIO,20230102,10,200000,NATURAL_END_OF_TRACK,IPHONE,5,0,false,301,Artist X - Ignored Song",
            "China,301,AUDIO,20230103,10,200000,NATURAL_END_OF_TRACK,IPHONE,5,0,true,301,Artist X - Ignored Song",
            # Played within last 90 days (max date = 20261211) -> excluded as recent
            "China,401,AUDIO,20261101,10,200000,NATURAL_END_OF_TRACK,IPHONE,4,0,false,401,Artist Y - Recent Hit",
            "China,401,AUDIO,20261110,10,200000,NATURAL_END_OF_TRACK,IPHONE,4,0,false,401,Artist Y - Recent Hit",
            "China,401,AUDIO,20261211,10,200000,NATURAL_END_OF_TRACK,IPHONE,4,0,false,401,Artist Y - Recent Hit",
            # Single-day binge (100 plays in 1 day) -> excluded (< 3 distinct days)
            "China,501,AUDIO,20220501,10,200000,NATURAL_END_OF_TRACK,IPHONE,100,0,false,501,Artist Z - One Day Binge",
        ]).encode("utf-8")

        inner_buf = io.BytesIO()
        with zipfile.ZipFile(inner_buf, "w", zipfile.ZIP_DEFLATED) as izf:
            izf.writestr("Apple_Media_Services/Apple Music Activity/Apple Music - Play History Daily Tracks.csv", csv_text)
        outer_buf = io.BytesIO()
        with zipfile.ZipFile(outer_buf, "w", zipfile.ZIP_DEFLATED) as ozf:
            ozf.writestr("Part1/Apple_Media_Services.zip", inner_buf.getvalue())

        code, body = _dispatch(
            self.srv.AnalyticsHandler,
            "POST",
            "/api/v1/reunion/import?filename=part1.zip",
            outer_buf.getvalue(),
        )
        self.assertEqual(code, 200)
        manifest = json.loads(body)
        self.assertEqual(manifest["status"], "ok")
        self.assertEqual(manifest["entryCount"], 1)
        self.assertEqual(manifest["stats"]["skippedNonAudio"], 1)

        code, entries_body = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/reunion/entries")
        self.assertEqual(code, 200)
        entries = json.loads(entries_body)["entries"]
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["normArtist"], "林俊杰")
        self.assertEqual(entries[0]["normTitle"], "心墙")
        self.assertEqual(entries[0]["qualifyingDays"], 3)
        self.assertEqual(entries[0]["qualifyingPlays"], 6)
        self.assertEqual(entries[0]["qualifyingDates"], ["2021-04-10", "2021-04-12", "2021-04-25"])
        self.assertEqual(entries[0]["lastQualifyingDate"], "2021-04-25")

        # Part-2 ZIP without Daily CSV must return 400 and leave existing data untouched
        bad_buf = io.BytesIO()
        with zipfile.ZipFile(bad_buf, "w") as bzf:
            bzf.writestr("GameCenter/scores.csv", "a,b\n1,2\n")
        code, _ = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/reunion/import?filename=part2.zip", bad_buf.getvalue())
        self.assertEqual(code, 400)
        code, after_bad = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/reunion/manifest")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(after_bad)["entryCount"], 1)

        # Clear wipes cleanly
        code, clr_body = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/reunion/clear", b"{}")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(clr_body)["status"], "empty")
        code, after_clr = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/reunion/manifest")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(after_clr)["status"], "empty")

    def test_reunion_seven_day_organic_replay_telemetry(self) -> None:
        with self.srv.DB_LOCK:
            self.srv.DB_CONN.execute("DELETE FROM ui_events")
            self.srv.DB_CONN.execute("DELETE FROM listening_sessions")
            self.srv.DB_CONN.commit()
        now = dt.datetime.now(dt.timezone.utc)
        d10 = (now - dt.timedelta(days=10)).replace(microsecond=0)
        d8 = (now - dt.timedelta(days=8)).replace(microsecond=0)

        def _iso(t: dt.datetime) -> str:
            return t.isoformat().replace("+00:00", "Z")

        batch = {
            "batchID": "batch-reunion-33",
            "schemaVersion": 1,
            "sentAt": _iso(now),
            "trigger": "manual",
            "device": {
                "deviceID": "dev-reunion-test",
                "appVersion": "0.9.1",
                "buildNumber": "33",
                "osVersion": "18.0",
                "deviceModel": "iPhone",
            },
            "uiEvents": [
                {"id": "u1", "timestamp": _iso(d10), "name": "reunion_impression", "screen": "home",
                 "properties": {"songID": "s_hit", "engine": "apple-reunion-actr-2plus1-v1"}},
                {"id": "u2", "timestamp": _iso(d10), "name": "reunion_click", "screen": "home",
                 "properties": {"songID": "s_hit", "engine": "apple-reunion-actr-2plus1-v1"}},
                {"id": "u3", "timestamp": _iso(d10), "name": "reunion_wrong_match", "screen": "home",
                 "properties": {"songID": "s_bad", "engine": "apple-reunion-actr-2plus1-v1"}},
            ],
            "listeningSessions": [
                # Song A: discovered via reunion 10d ago, then actively searched 2 days later -> ORGANIC REPLAY HIT!
                {"id": "r1", "startedAt": _iso(d10), "endedAt": _iso(d10 + dt.timedelta(seconds=200)),
                 "songID": "s_hit", "title": "发如雪", "artist": "周杰伦", "album": "十一月的萧邦",
                 "durationSeconds": 240, "playedSeconds": 200, "completionRatio": 0.83,
                 "hourOfDay": 20, "dayOfWeek": 3, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
                {"id": "r2", "startedAt": _iso(d8), "endedAt": _iso(d8 + dt.timedelta(seconds=220)),
                 "songID": "s_hit", "title": "发如雪", "artist": "周杰伦", "album": "十一月的萧邦",
                 "durationSeconds": 240, "playedSeconds": 220, "completionRatio": 0.92,
                 "hourOfDay": 21, "dayOfWeek": 5, "isWeekend": False,
                 "sourceContext": "search", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
                # Song B: discovered via reunion 10d ago, only replayed SAME DAY + via heartbeat later -> NOT organic replay
                {"id": "r3", "startedAt": _iso(d10), "endedAt": _iso(d10 + dt.timedelta(seconds=180)),
                 "songID": "s_hb", "title": "心墙", "artist": "林俊杰", "album": "A",
                 "durationSeconds": 200, "playedSeconds": 180, "completionRatio": 0.9,
                 "hourOfDay": 20, "dayOfWeek": 3, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
                {"id": "r4", "startedAt": _iso(d10 + dt.timedelta(minutes=5)), "endedAt": _iso(d10 + dt.timedelta(minutes=8)),
                 "songID": "s_hb", "title": "心墙", "artist": "林俊杰", "album": "A",
                 "durationSeconds": 200, "playedSeconds": 180, "completionRatio": 0.9,
                 "hourOfDay": 20, "dayOfWeek": 3, "isWeekend": False,
                 "sourceContext": "search", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
                {"id": "r5", "startedAt": _iso(d8), "endedAt": _iso(d8 + dt.timedelta(seconds=180)),
                 "songID": "s_hb", "title": "心墙", "artist": "林俊杰", "album": "A",
                 "durationSeconds": 200, "playedSeconds": 180, "completionRatio": 0.9,
                 "hourOfDay": 21, "dayOfWeek": 5, "isWeekend": False,
                 "sourceContext": "heartbeat_mode", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": True},
                # Song C: discovered via reunion 10d ago, never replayed -> denominator only
                {"id": "r6", "startedAt": _iso(d10), "endedAt": _iso(d10 + dt.timedelta(seconds=160)),
                 "songID": "s_miss", "title": "Galway Girl", "artist": "Ed Sheeran", "album": "Divide",
                 "durationSeconds": 170, "playedSeconds": 160, "completionRatio": 0.94,
                 "hourOfDay": 20, "dayOfWeek": 3, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
            ],
            "diagnosticLogs": [],
        }

        code, _ = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/ingest", json.dumps(batch).encode("utf-8"))
        self.assertEqual(code, 200)
        code, dash_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard?days=all&build=all")
        self.assertEqual(code, 200)
        dash = json.loads(dash_raw)
        tel = dash["reunion"]["telemetry"]
        self.assertEqual(tel["impressions"], 1)
        self.assertEqual(tel["clicks"], 1)
        self.assertEqual(tel["wrongMatches"], 1)
        self.assertEqual(tel["qualifiedTracks"], 3)
        self.assertEqual(tel["observed7dTracks"], 3)
        self.assertEqual(tel["observed7dReplayedTracks"], 1)
        self.assertEqual(tel["organicReplayed7dTracks"], 1)
        self.assertEqual(tel["inProgressTracks"], 0)
        self.assertEqual(tel["inProgressReplayedTracks"], 0)
        self.assertAlmostEqual(tel["organicReplayRate7d"], 0.333, places=3)
        self.assertEqual(tel["replayedSongs"][0]["songID"], "s_hit")
        self.assertEqual(tel["replayedSongs"][0]["organicSource"], "search")

    def test_reunion_seven_day_cohort_excludes_in_progress_and_auto_advance_and_tracks_favorites(self) -> None:
        with self.srv.DB_LOCK:
            self.srv.DB_CONN.execute("DELETE FROM ui_events")
            self.srv.DB_CONN.execute("DELETE FROM listening_sessions")
            self.srv.DB_CONN.commit()
        now = dt.datetime.now(dt.timezone.utc)
        d9 = (now - dt.timedelta(days=9)).replace(microsecond=0)
        d7 = (now - dt.timedelta(days=7)).replace(microsecond=0)
        d3 = (now - dt.timedelta(days=3)).replace(microsecond=0)
        d1 = (now - dt.timedelta(days=1)).replace(microsecond=0)

        def _iso(t: dt.datetime) -> str:
            return t.isoformat().replace("+00:00", "Z")

        # Legacy Build 19 home_rediscover session + local-v3 favorite MUST be ignored!
        legacy_batch = {
            "batchID": "batch-legacy-19",
            "schemaVersion": 1,
            "sentAt": _iso(d9),
            "trigger": "manual",
            "device": {
                "deviceID": "dev-cohort-test",
                "appVersion": "0.8.2",
                "buildNumber": "19",
                "osVersion": "18.0",
                "deviceModel": "iPhone",
            },
            "uiEvents": [
                {"id": "leg_f1", "timestamp": _iso(d9), "name": "recommendation_feedback", "screen": "player",
                 "properties": {"songID": "legacy_song", "source": "home_rediscover", "action": "favorite", "engine": "local-v3"}},
            ],
            "listeningSessions": [
                {"id": "leg_s1", "startedAt": _iso(d9), "endedAt": _iso(d9 + dt.timedelta(seconds=200)),
                 "songID": "legacy_song", "title": "Legacy", "artist": "Old", "album": "Old",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 20, "dayOfWeek": 2, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False},
            ],
            "diagnosticLogs": [],
        }
        code, _ = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/ingest", json.dumps(legacy_batch).encode("utf-8"))
        self.assertEqual(code, 200)

        batch = {
            "batchID": "batch-cohort-36",
            "schemaVersion": 1,
            "sentAt": _iso(now),
            "trigger": "manual",
            "device": {
                "deviceID": "dev-cohort-test",
                "appVersion": "0.9.1",
                "buildNumber": "36",
                "osVersion": "18.0",
                "deviceModel": "iPhone",
            },
            "uiEvents": [
                {"id": "c1", "timestamp": _iso(d9), "name": "reunion_click", "screen": "home",
                 "properties": {"songID": "song_a", "engine": "apple-reunion-actr-2plus1-v1"}},
                {"id": "c2", "timestamp": _iso(d9), "name": "reunion_click", "screen": "home",
                 "properties": {"songID": "song_c", "engine": "apple-reunion-actr-2plus1-v1"}},
                {"id": "c3", "timestamp": _iso(d3), "name": "reunion_click", "screen": "home",
                 "properties": {"songID": "song_b", "engine": "apple-reunion-actr-2plus1-v1"}},
                # Lock-screen favorite on reunited song_b
                {"id": "f1", "timestamp": _iso(d3), "name": "recommendation_feedback", "screen": "lock_screen",
                 "properties": {"songID": "song_b", "source": "home_rediscover", "action": "favorite", "engine": "apple-reunion-actr-2plus1-v1"}},
            ],
            "listeningSessions": [
                # Song A: 9d ago rediscovered, never replayed -> observed=1, hit=0
                {"id": "sa1", "startedAt": _iso(d9), "endedAt": _iso(d9 + dt.timedelta(seconds=200)),
                 "songID": "song_a", "title": "Song A", "artist": "Art A", "album": "Alb",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 20, "dayOfWeek": 2, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False, "isAutoAdvanced": False},
                # Song C: 9d ago rediscovered, auto-advanced in album 2 days later -> MUST NOT count as organic replay!
                {"id": "sc1", "startedAt": _iso(d9), "endedAt": _iso(d9 + dt.timedelta(seconds=200)),
                 "songID": "song_c", "title": "Song C", "artist": "Art C", "album": "Alb",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 20, "dayOfWeek": 2, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False, "isAutoAdvanced": False},
                {"id": "sc2", "startedAt": _iso(d7), "endedAt": _iso(d7 + dt.timedelta(seconds=200)),
                 "songID": "song_c", "title": "Song C", "artist": "Art C", "album": "Alb",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 20, "dayOfWeek": 4, "isWeekend": False,
                 "sourceContext": "album", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False, "isAutoAdvanced": True},
                # Song B: 3d ago rediscovered, actively replayed yesterday -> inProgress=1, inProgressReplayed=1, NOT in observed7d!
                {"id": "sb1", "startedAt": _iso(d3), "endedAt": _iso(d3 + dt.timedelta(seconds=200)),
                 "songID": "song_b", "title": "Song B", "artist": "Art B", "album": "Alb",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 20, "dayOfWeek": 1, "isWeekend": False,
                 "sourceContext": "home_rediscover", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False, "isAutoAdvanced": False},
                {"id": "sb2", "startedAt": _iso(d1), "endedAt": _iso(d1 + dt.timedelta(seconds=200)),
                 "songID": "song_b", "title": "Song B", "artist": "Art B", "album": "Alb",
                 "durationSeconds": 200, "playedSeconds": 200, "completionRatio": 1.0,
                 "hourOfDay": 21, "dayOfWeek": 3, "isWeekend": False,
                 "sourceContext": "search", "wasSkipped": False, "wasCompleted": True,
                 "networkType": "wifi", "crossfadeUsed": False, "isHeartbeatMode": False, "isAutoAdvanced": False},
            ],
            "diagnosticLogs": [],
        }

        code, _ = _dispatch(self.srv.AnalyticsHandler, "POST", "/api/v1/ingest", json.dumps(batch).encode("utf-8"))
        self.assertEqual(code, 200)
        code, dash_raw = _dispatch(self.srv.AnalyticsHandler, "GET", "/api/v1/dashboard?days=all&build=all")
        self.assertEqual(code, 200)
        tel = json.loads(dash_raw)["reunion"]["telemetry"]
        # Strictly 0.0% (0/2) for matured cohort, plus 1 in-progress (1 already replayed) — never 0.0% (1/1)!
        self.assertEqual(tel["observed7dTracks"], 2)
        self.assertEqual(tel["observed7dReplayedTracks"], 0)
        self.assertEqual(tel["organicReplayed7dTracks"], 0)
        self.assertEqual(tel["organicReplayRate7d"], 0.0)
        self.assertEqual(tel["inProgressTracks"], 1)
        self.assertEqual(tel["inProgressReplayedTracks"], 1)
        self.assertEqual(tel["qualifiedTracks"], 3)
        self.assertEqual(tel["qualifiedRate"], 1.0)
        self.assertEqual(tel["favoritedTracks"], 1)
        self.assertAlmostEqual(tel["favoriteRate"], 0.333, places=3)
        self.assertEqual(len(tel["replayedSongs"]), 1)
        self.assertEqual(tel["replayedSongs"][0]["songID"], "song_b")
        self.assertFalse(tel["replayedSongs"][0]["withinObservedCohort"])


if __name__ == "__main__":
    unittest.main()
