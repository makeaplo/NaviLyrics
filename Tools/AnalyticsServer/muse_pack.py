#!/usr/bin/env python3
"""Zero-dependency AudioMuse-AI pg_dump (.sql) parser and offline feature-pack manager.

Reads official AudioMuse-AI Backup & Restore SQL dumps (public.score + public.embedding),
validates 200-dim Float32 embeddings, normalizes vectors to unit length, computes library
energy percentiles, and publishes an atomic versioned pack:
  - manifest.json  (snapshotID, schemaVersion, modelID, dimensions, SHA-256, stats)
  - tracks.json    (compact metadata indexed by row 0..N-1)
  - vectors.f32    (little-endian unit-normalized Float32 matrix: N * 200 * 4 bytes)
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
import os
import re
import struct
import threading
import unicodedata
from pathlib import Path
from typing import Any, BinaryIO, TextIO

SCHEMA_VERSION = 1
MODEL_ID = "musicnn-200"
DIMENSIONS = 200
VECTOR_BYTES = DIMENSIONS * 4

_COPY_HEADER_RE = re.compile(r"^COPY\s+([^\s]+)\s+\(([^)]+)\)\s+FROM stdin;$")
_ARTIST_SPLIT_RE = re.compile(
    r"\s*(?:feat\.|ft\.|featuring|with|/|∕|、|，|,|&|;|；|\bx\b|×)\s*",
    re.IGNORECASE,
)


def _utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _unescape_pg_copy(val: str) -> str | None:
    if val == r"\N":
        return None
    if "\\" not in val:
        return val
    out: list[str] = []
    i = 0
    n = len(val)
    while i < n:
        c = val[i]
        if c == "\\" and i + 1 < n:
            nxt = val[i + 1]
            if nxt == "t":
                out.append("\t")
            elif nxt == "n":
                out.append("\n")
            elif nxt == "r":
                out.append("\r")
            elif nxt == "\\":
                out.append("\\")
            elif nxt == "b":
                out.append("\b")
            elif nxt == "f":
                out.append("\f")
            elif nxt == "v":
                out.append("\v")
            else:
                out.append(nxt)
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _norm_text(text: str) -> str:
    s = unicodedata.normalize("NFKC", text or "").lower()
    for a, b in (("’", "'"), ("‘", "'"), ("“", '"'), ("”", '"'), ("∕", "/"), ("‐", "-"), ("–", "-"), ("—", "-")):
        s = s.replace(a, b)
    return re.sub(r"\s+", " ", s).strip()


def _artist_tokens(artist: str) -> set[str]:
    cleaned = _norm_text(artist)
    if not cleaned:
        return set()
    return {
        part.strip(" ()（）[]")
        for part in _ARTIST_SPLIT_RE.split(cleaned)
        if part.strip(" ()（）[]")
    }


def _parse_mood_tags(raw_mood: str | None, limit: int = 3) -> list[str]:
    if not raw_mood:
        return []
    pairs: list[tuple[float, str]] = []
    for chunk in raw_mood.split(","):
        chunk = chunk.strip()
        if not chunk:
            continue
        if ":" in chunk:
            label, _, score_s = chunk.rpartition(":")
            try:
                score = float(score_s)
            except ValueError:
                score = 0.0
            label = label.strip()
        else:
            label, score = chunk, 0.0
        if label:
            pairs.append((score, label))
    pairs.sort(key=lambda x: (-x[0], x[1]))
    return [label for _, label in pairs[:limit]]


def _parse_float(val: str | None) -> float | None:
    if val is None or val == "":
        return None
    try:
        v = float(val)
        return v if math.isfinite(v) else None
    except ValueError:
        return None


def _compute_percentiles(values: list[float | None]) -> list[float | None]:
    valid = sorted(v for v in values if v is not None)
    n = len(valid)
    if n == 0:
        return [None] * len(values)
    if n == 1:
        return [0.5 if v is not None else None for v in values]

    # Average rank for ties -> normalized to [0, 1]
    first_idx: dict[float, int] = {}
    last_idx: dict[float, int] = {}
    for i, v in enumerate(valid):
        if v not in first_idx:
            first_idx[v] = i
        last_idx[v] = i

    denom = float(n - 1)
    result: list[float | None] = []
    for v in values:
        if v is None:
            result.append(None)
        else:
            avg_rank = 0.5 * (first_idx[v] + last_idx[v])
            result.append(round(avg_rank / denom, 4))
    return result


def parse_audiomuse_sql(stream: TextIO) -> dict[str, Any]:
    """Stream-parse public.score and public.embedding from an AudioMuse pg_dump SQL stream."""
    scores: dict[str, dict[str, Any]] = {}
    embeddings: dict[str, bytes] = {}
    invalid_vectors = 0
    duplicate_score_ids = 0
    saw_score_table = False
    saw_embedding_table = False

    cur_table: str | None = None
    col_idx: dict[str, int] = {}

    for line in stream:
        if cur_table is None:
            if line.startswith("COPY "):
                m = _COPY_HEADER_RE.match(line.strip())
                if m and m.group(1) in ("public.score", "public.embedding"):
                    cur_table = m.group(1)
                    cols = [c.strip().strip('"') for c in m.group(2).split(",")]
                    col_idx = {c: i for i, c in enumerate(cols)}
                    if cur_table == "public.score":
                        saw_score_table = True
                    elif cur_table == "public.embedding":
                        saw_embedding_table = True
            continue

        stripped = line.rstrip("\r\n")
        if stripped == r"\.":
            cur_table = None
            col_idx = {}
            continue

        fields = stripped.split("\t")
        if cur_table == "public.score":
            iid_pos = col_idx.get("item_id")
            if iid_pos is None or iid_pos >= len(fields):
                continue
            item_id = _unescape_pg_copy(fields[iid_pos])
            if not item_id:
                continue
            if item_id in scores:
                duplicate_score_ids += 1
                continue

            def _get(col: str) -> str | None:
                pos = col_idx.get(col)
                if pos is None or pos >= len(fields):
                    return None
                return _unescape_pg_copy(fields[pos])

            tempo = _parse_float(_get("tempo"))
            if tempo is not None and not (30.0 <= tempo <= 260.0):
                tempo = None
            energy = _parse_float(_get("energy"))
            if energy is not None and energy < 0.0:
                energy = None

            scores[item_id] = {
                "id": item_id,
                "title": (_get("title") or "").strip(),
                "author": (_get("author") or "").strip(),
                "album": (_get("album") or "").strip(),
                "bpm": round(tempo, 1) if tempo is not None else None,
                "energy": round(energy, 5) if energy is not None else None,
                # scale is intentionally ignored (AudioMuse outputs 'minor' for all tracks)
                "mood": _parse_mood_tags(_get("mood_vector"), limit=3),
                "filePath": (_get("file_path") or "").strip() or None,
            }

        elif cur_table == "public.embedding":
            iid_pos = col_idx.get("item_id")
            emb_pos = col_idx.get("embedding")
            if iid_pos is None or emb_pos is None or max(iid_pos, emb_pos) >= len(fields):
                continue
            item_id = _unescape_pg_copy(fields[iid_pos])
            hex_val = _unescape_pg_copy(fields[emb_pos])
            if not item_id or not hex_val or not hex_val.startswith(r"\x"):
                invalid_vectors += 1
                continue
            try:
                raw = bytes.fromhex(hex_val[2:])
            except ValueError:
                invalid_vectors += 1
                continue
            if len(raw) != VECTOR_BYTES:
                invalid_vectors += 1
                continue
            vec = struct.unpack(f"<{DIMENSIONS}f", raw)
            if not all(math.isfinite(x) for x in vec):
                invalid_vectors += 1
                continue
            norm_sq = sum(x * x for x in vec)
            if not math.isfinite(norm_sq) or norm_sq <= 0.0:
                invalid_vectors += 1
                continue
            inv_norm = 1.0 / math.sqrt(norm_sq)
            unit_vec = struct.pack(f"<{DIMENSIONS}f", *(x * inv_norm for x in vec))
            embeddings[item_id] = unit_vec

    if not saw_score_table or not saw_embedding_table:
        raise ValueError("未在备份文件中找到 AudioMuse 的 public.score 或 public.embedding 表，请确认是官方 Backup 导出的 .sql 文件。")

    # Keep only tracks that have BOTH score metadata and a valid 200-dim unit embedding.
    matched_ids = sorted(iid for iid in scores if iid in embeddings)
    if not matched_ids:
        raise ValueError("备份文件中没有同时包含曲目信息与有效 200 维向量的歌曲。")

    raw_energies = [scores[iid]["energy"] for iid in matched_ids]
    energy_pcts = _compute_percentiles(raw_energies)

    tracks: list[dict[str, Any]] = []
    vec_chunks: list[bytes] = []
    valid_bpms: list[float] = []
    valid_energies: list[float] = []

    for row_idx, iid in enumerate(matched_ids):
        sc = scores[iid]
        ep = energy_pcts[row_idx]
        if sc["bpm"] is not None:
            valid_bpms.append(sc["bpm"])
        if sc["energy"] is not None:
            valid_energies.append(sc["energy"])
        entry: dict[str, Any] = {
            "id": iid,
            "row": row_idx,
            "title": sc["title"],
            "author": sc["author"],
            "album": sc["album"],
            "bpm": sc["bpm"],
            "energy": sc["energy"],
            "energyPct": ep,
            "mood": sc["mood"],
        }
        if sc["filePath"]:
            entry["filePath"] = sc["filePath"]
        tracks.append(entry)
        vec_chunks.append(embeddings[iid])

    valid_bpms.sort()
    median_bpm = valid_bpms[len(valid_bpms) // 2] if valid_bpms else None

    return {
        "tracks": tracks,
        "vectorsBytes": b"".join(vec_chunks),
        "stats": {
            "scoreRows": len(scores),
            "embeddingRows": len(embeddings),
            "exportedTracks": len(tracks),
            "droppedWithoutVector": len(scores) - len(tracks),
            "invalidVectors": invalid_vectors,
            "duplicateScoreIDs": duplicate_score_ids,
            "bpmCount": len(valid_bpms),
            "bpmMin": round(valid_bpms[0], 1) if valid_bpms else None,
            "bpmMedian": round(median_bpm, 1) if median_bpm is not None else None,
            "bpmMax": round(valid_bpms[-1], 1) if valid_bpms else None,
            "energyCount": len(valid_energies),
            "energyMin": round(min(valid_energies), 4) if valid_energies else None,
            "energyMax": round(max(valid_energies), 4) if valid_energies else None,
        },
    }


class MusePackStore:
    """Thread-safe atomic manager for AudioMuse feature packs under DATA_DIR/muse."""

    def __init__(self, data_dir: Path) -> None:
        self._data_dir = data_dir
        self._lock = threading.Lock()
        self._cached_snapshot_id: str | None = None
        self._cached_tracks: list[dict[str, Any]] = []
        self._cached_by_id: dict[str, dict[str, Any]] = {}
        self._cached_vectors: list[tuple[float, ...]] = []

    @property
    def muse_dir(self) -> Path:
        return self._data_dir / "muse"

    @property
    def import_dir(self) -> Path:
        return self._data_dir / "muse_import"

    @property
    def manifest_path(self) -> Path:
        return self.muse_dir / "manifest.json"

    @property
    def tracks_path(self) -> Path:
        return self.muse_dir / "tracks.json"

    @property
    def vectors_path(self) -> Path:
        return self.muse_dir / "vectors.f32"

    def import_sql_file(self, sql_path: Path, source_name: str | None = None) -> dict[str, Any]:
        with sql_path.open("r", encoding="utf-8", errors="replace") as fh:
            return self.import_sql_stream(fh, source_name=source_name or sql_path.name)

    def import_sql_bytes(self, raw_bytes: bytes, source_name: str = "upload.sql") -> dict[str, Any]:
        import io

        with io.TextIOWrapper(io.BytesIO(raw_bytes), encoding="utf-8", errors="replace") as fh:
            return self.import_sql_stream(fh, source_name=source_name)

    def import_latest_from_import_dir(self) -> dict[str, Any]:
        self.import_dir.mkdir(parents=True, exist_ok=True)
        sql_files = sorted(
            (p for p in self.import_dir.glob("*.sql") if p.is_file()),
            key=lambda p: p.stat().st_mtime,
            reverse=True,
        )
        if not sql_files:
            raise FileNotFoundError(
                f"目录 {self.import_dir} 中未找到 .sql 备份文件，请先从 AudioMuse 导出后放入或直接网页上传。"
            )
        return self.import_sql_file(sql_files[0], source_name=sql_files[0].name)

    def import_sql_stream(self, stream: TextIO, source_name: str = "backup.sql") -> dict[str, Any]:
        parsed = parse_audiomuse_sql(stream)
        tracks_bytes = json.dumps(parsed["tracks"], ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        vectors_bytes: bytes = parsed["vectorsBytes"]

        tracks_sha = hashlib.sha256(tracks_bytes).hexdigest()
        vectors_sha = hashlib.sha256(vectors_bytes).hexdigest()
        generated_at = _utc_now_iso()
        snapshot_id = f"muse-{generated_at.replace(':', '').replace('-', '')}-{vectors_sha[:8]}"

        manifest: dict[str, Any] = {
            "status": "ok",
            "schemaVersion": SCHEMA_VERSION,
            "snapshotID": snapshot_id,
            "generatedAt": generated_at,
            "modelID": MODEL_ID,
            "dimensions": DIMENSIONS,
            "trackCount": len(parsed["tracks"]),
            "sourceFile": source_name,
            "files": {
                "tracks": {
                    "path": "/api/v1/muse/tracks",
                    "bytes": len(tracks_bytes),
                    "sha256": tracks_sha,
                },
                "vectors": {
                    "path": "/api/v1/muse/vectors",
                    "bytes": len(vectors_bytes),
                    "sha256": vectors_sha,
                },
            },
            "stats": parsed["stats"],
        }
        manifest_bytes = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")

        with self._lock:
            self.muse_dir.mkdir(parents=True, exist_ok=True)
            t_tmp = self.muse_dir / f".tracks.{snapshot_id}.tmp"
            v_tmp = self.muse_dir / f".vectors.{snapshot_id}.tmp"
            m_tmp = self.muse_dir / f".manifest.{snapshot_id}.tmp"
            try:
                t_tmp.write_bytes(tracks_bytes)
                v_tmp.write_bytes(vectors_bytes)
                m_tmp.write_bytes(manifest_bytes)
                os.replace(t_tmp, self.tracks_path)
                os.replace(v_tmp, self.vectors_path)
                os.replace(m_tmp, self.manifest_path)
            except Exception:
                for p in (t_tmp, v_tmp, m_tmp):
                    p.unlink(missing_ok=True)
                raise

            # Invalidate in-memory cache so next read picks up fresh snapshot
            self._cached_snapshot_id = None
            self._cached_tracks = []
            self._cached_by_id = {}
            self._cached_vectors = []

        return manifest

    def get_manifest(self) -> dict[str, Any]:
        if not self.manifest_path.exists():
            return {"status": "empty", "schemaVersion": SCHEMA_VERSION, "trackCount": 0}
        try:
            data = json.loads(self.manifest_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except Exception:
            pass
        return {"status": "empty", "schemaVersion": SCHEMA_VERSION, "trackCount": 0}

    def read_tracks_bytes(self) -> bytes | None:
        if not self.tracks_path.exists():
            return None
        return self.tracks_path.read_bytes()

    def read_vectors_bytes(self) -> bytes | None:
        if not self.vectors_path.exists():
            return None
        return self.vectors_path.read_bytes()

    def _ensure_loaded_locked(self) -> bool:
        manifest = self.get_manifest()
        snap_id = manifest.get("snapshotID")
        if manifest.get("status") != "ok" or not snap_id:
            return False
        if self._cached_snapshot_id == snap_id and self._cached_tracks:
            return True
        if not self.tracks_path.exists() or not self.vectors_path.exists():
            return False

        tracks = json.loads(self.tracks_path.read_text(encoding="utf-8"))
        raw_vecs = self.vectors_path.read_bytes()
        expected = len(tracks) * VECTOR_BYTES
        if len(raw_vecs) != expected:
            return False

        fmt = f"<{DIMENSIONS}f"
        vectors = [
            struct.unpack_from(fmt, raw_vecs, i * VECTOR_BYTES)
            for i in range(len(tracks))
        ]
        self._cached_tracks = tracks
        self._cached_by_id = {t["id"]: t for t in tracks}
        self._cached_vectors = vectors
        self._cached_snapshot_id = snap_id
        return True

    def search_tracks(self, query: str, limit: int = 20) -> list[dict[str, Any]]:
        q = _norm_text(query)
        limit = max(1, min(limit, 50))
        with self._lock:
            if not self._ensure_loaded_locked():
                return []
            if not q:
                return self._cached_tracks[:limit]
            hits: list[tuple[int, dict[str, Any]]] = []
            for t in self._cached_tracks:
                title = _norm_text(t.get("title") or "")
                author = _norm_text(t.get("author") or "")
                album = _norm_text(t.get("album") or "")
                if title == q:
                    rank = 0
                elif title.startswith(q):
                    rank = 1
                elif q in title:
                    rank = 2
                elif q in author:
                    rank = 3
                elif q in album:
                    rank = 4
                else:
                    continue
                hits.append((rank, t))
            hits.sort(key=lambda x: (x[0], x[1].get("title") or ""))
            return [t for _, t in hits[:limit]]

    def find_similar(
        self,
        song_id: str,
        limit: int = 10,
        exclude_same_artist: bool = True,
    ) -> dict[str, Any]:
        limit = max(1, min(limit, 30))
        with self._lock:
            if not self._ensure_loaded_locked():
                return {"status": "empty", "message": "尚未导入 AudioMuse 特征包"}
            seed = self._cached_by_id.get(song_id)
            if seed is None:
                return {"status": "not_found", "message": f"特征包中未找到歌曲 ID: {song_id}"}

            seed_row = int(seed["row"])
            seed_vec = self._cached_vectors[seed_row]
            seed_artists = _artist_tokens(seed.get("author") or "")
            seed_bpm = seed.get("bpm")
            seed_ep = seed.get("energyPct")

            scored: list[tuple[float, dict[str, Any]]] = []
            for idx, track in enumerate(self._cached_tracks):
                if idx == seed_row:
                    continue
                if exclude_same_artist and seed_artists:
                    if seed_artists & _artist_tokens(track.get("author") or ""):
                        continue
                vec = self._cached_vectors[idx]
                sim = sum(a * b for a, b in zip(seed_vec, vec))
                scored.append((sim, track))

            scored.sort(key=lambda x: -x[0])
            neighbors = []
            for sim, track in scored[:limit]:
                t_bpm = track.get("bpm")
                t_ep = track.get("energyPct")
                bpm_diff = round(abs(t_bpm - seed_bpm), 1) if (t_bpm is not None and seed_bpm is not None) else None
                energy_diff = round(abs(t_ep - seed_ep), 3) if (t_ep is not None and seed_ep is not None) else None
                neighbors.append(
                    {
                        **track,
                        "similarity": round(sim, 4),
                        "bpmDiff": bpm_diff,
                        "energyPctDiff": energy_diff,
                    }
                )

            return {
                "status": "ok",
                "snapshotID": self._cached_snapshot_id,
                "seed": seed,
                "excludeSameArtist": exclude_same_artist,
                "neighbors": neighbors,
            }
