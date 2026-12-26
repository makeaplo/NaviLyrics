#!/usr/bin/env python3
"""Zero-dependency AudioMuse-AI pg_dump (.sql) parser and offline feature-pack manager.

Reads official AudioMuse-AI Backup & Restore SQL dumps:
  - public.score                (metadata, BPM, energy, 12-pitch key, 5D moodScores, 6D CLAP vibes)
  - public.embedding            (200-dim unit-normalized Musicnn Float32 vectors)
  - public.clap_embedding       (optional 512-dim unit-normalized CLAP Float32 vectors)
  - public.map_projection_data  (optional precomputed 2D UMAP library coordinates)

Publishes an atomic, backward-compatible versioned pack under DATA_DIR/muse/:
  - manifest.json  (snapshotID, schemaVersion=1, SHA-256 digests, stats)
  - tracks.json    (compact metadata indexed by row 0..N-1)
  - vectors.f32    (little-endian unit-normalized Musicnn Float32 matrix: N * 200 * 4 bytes)
  - clap.f32       (optional little-endian unit-normalized CLAP Float32 matrix: M * 512 * 4 bytes)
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
from typing import Any, TextIO

SCHEMA_VERSION = 1
MODEL_ID = "musicnn-200"
DIMENSIONS = 200
VECTOR_BYTES = DIMENSIONS * 4

CLAP_MODEL_ID = "clap-512"
CLAP_DIMENSIONS = 512
CLAP_VECTOR_BYTES = CLAP_DIMENSIONS * 4

VIBE_KEYS = ("danceable", "aggressive", "happy", "party", "relaxed", "sad")
VALID_KEYS = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
_FLAT_TO_SHARP = {"DB": "C#", "EB": "D#", "GB": "F#", "AB": "G#", "BB": "A#"}
_KEY_FIFTHS_INDEX = {
    "C": 0, "G": 1, "D": 2, "A": 3, "E": 4, "B": 5,
    "F#": 6, "C#": 7, "G#": 8, "D#": 9, "A#": 10, "F": 11,
}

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


def _parse_mood_data(raw_mood: str | None, top_limit: int = 3, score_limit: int = 5) -> tuple[list[str], dict[str, float]]:
    if not raw_mood:
        return [], {}
    pairs: list[tuple[float, str]] = []
    for chunk in raw_mood.split(","):
        chunk = chunk.strip()
        if not chunk:
            continue
        if ":" in chunk:
            label, _, score_s = chunk.rpartition(":")
            try:
                score = float(score_s)
                if not math.isfinite(score):
                    score = 0.0
            except ValueError:
                score = 0.0
            label = label.strip()
        else:
            label, score = chunk, 0.0
        if label:
            pairs.append((score, label))
    pairs.sort(key=lambda x: (-x[0], x[1]))
    top_labels = [label for _, label in pairs[:top_limit]]
    scored: dict[str, float] = {}
    for score, label in pairs[:score_limit]:
        if score > 0.0:
            scored[label] = round(score, 3)
    return top_labels, scored


def _parse_vibes(raw_other: str | None) -> dict[str, float] | None:
    """Parse AudioMuse other_features (6D CLAP vibes: danceable/aggressive/happy/party/relaxed/sad)."""
    if not raw_other:
        return None
    vibes: dict[str, float] = {}
    for chunk in raw_other.split(","):
        chunk = chunk.strip()
        if ":" not in chunk:
            continue
        label, _, score_s = chunk.rpartition(":")
        k = label.strip().lower()
        if k not in VIBE_KEYS:
            continue
        val = _parse_float(score_s.strip())
        if val is not None and 0.0 <= val <= 1.0:
            vibes[k] = round(val, 3)
    return vibes if vibes else None


def _parse_key(raw_key: str | None) -> str | None:
    if not raw_key:
        return None
    k = raw_key.strip().upper().replace("♯", "#").replace("♭", "B")
    k = _FLAT_TO_SHARP.get(k, k)
    return k if k in VALID_KEYS else None


def harmonic_distance(key_a: str | None, key_b: str | None) -> int | None:
    """Circle-of-fifths distance between two musical keys (0=same, 1=adjacent fifth/fourth, max 6)."""
    if not key_a or not key_b:
        return None
    ia = _KEY_FIFTHS_INDEX.get(key_a)
    ib = _KEY_FIFTHS_INDEX.get(key_b)
    if ia is None or ib is None:
        return None
    diff = abs(ia - ib)
    return min(diff, 12 - diff)


def vibe_similarity(va: dict[str, float] | None, vb: dict[str, float] | None) -> float | None:
    if not va or not vb:
        return None
    shared = [k for k in VIBE_KEYS if k in va and k in vb]
    if not shared:
        return None
    mad = sum(abs(va[k] - vb[k]) for k in shared) / len(shared)
    return round(max(0.0, min(1.0, 1.0 - mad * 1.45)), 4)


def _compute_calibrated_vibes(tracks: list[dict[str, Any]]) -> dict[str, dict[str, float]]:
    """Compute per-dimension library rank percentiles (0..1) for 6D CLAP vibes.

    Real AudioMuse CLAP outputs cluster tightly around [0.55, 0.72], which collapses raw
    differences and skews dominant-emotion coloring toward whichever dimension has a
    slightly higher baseline. When >= 20 tracks have vibes, rank-percentile calibration
    restores full dynamic range without requiring re-import of the .sql dump.
    """
    vibe_tracks = [t for t in tracks if isinstance(t.get("vibes"), dict) and t["vibes"]]
    if len(vibe_tracks) < 20:
        return {str(t["id"]): dict(t["vibes"]) for t in vibe_tracks}

    calibrated: dict[str, dict[str, float]] = {str(t["id"]): {} for t in vibe_tracks}
    for key in VIBE_KEYS:
        raws: list[float | None] = []
        for t in vibe_tracks:
            val = t["vibes"].get(key)
            raws.append(float(val) if isinstance(val, (int, float)) and math.isfinite(val) else None)
        pcts = _compute_percentiles(raws)
        for t, pct in zip(vibe_tracks, pcts):
            if pct is not None:
                calibrated[str(t["id"])][key] = pct
    return calibrated


def _parse_float(val: str | None) -> float | None:
    if val is None or val == "":
        return None
    try:
        v = float(val)
        return v if math.isfinite(v) else None
    except ValueError:
        return None


def _decode_unit_vector(hex_val: str | None, dims: int) -> bytes | None:
    if not hex_val or not hex_val.startswith(r"\x"):
        return None
    expected_bytes = dims * 4
    try:
        raw = bytes.fromhex(hex_val[2:])
    except ValueError:
        return None
    if len(raw) != expected_bytes:
        return None
    vec = struct.unpack(f"<{dims}f", raw)
    if not all(math.isfinite(x) for x in vec):
        return None
    norm_sq = sum(x * x for x in vec)
    if not math.isfinite(norm_sq) or norm_sq <= 0.0:
        return None
    inv_norm = 1.0 / math.sqrt(norm_sq)
    return struct.pack(f"<{dims}f", *(x * inv_norm for x in vec))


def _compute_percentiles(values: list[float | None]) -> list[float | None]:
    valid = sorted(v for v in values if v is not None)
    n = len(valid)
    if n == 0:
        return [None] * len(values)
    if n == 1:
        return [0.5 if v is not None else None for v in values]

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


def _parse_map_projection(proj_hex: str | None, id_map_raw: str | None, dim_str: str | None) -> dict[str, list[float]]:
    if not proj_hex or not id_map_raw or not proj_hex.startswith(r"\x"):
        return {}
    if dim_str and dim_str.strip() != "2":
        return {}
    try:
        ids = json.loads(id_map_raw)
        raw = bytes.fromhex(proj_hex[2:])
    except Exception:
        return {}
    if not isinstance(ids, list) or not ids:
        return {}
    n = len(ids)
    if len(raw) != n * 2 * 4:
        return {}

    coords: list[tuple[str, float, float]] = []
    for i, item_id in enumerate(ids):
        if not isinstance(item_id, str) or not item_id:
            continue
        x, y = struct.unpack_from("<2f", raw, i * 8)
        if math.isfinite(x) and math.isfinite(y):
            coords.append((item_id, x, y))
    if not coords:
        return {}

    xs = [c[1] for c in coords]
    ys = [c[2] for c in coords]
    min_x, max_x = min(xs), max(xs)
    min_y, max_y = min(ys), max(ys)
    span_x = max_x - min_x if max_x > min_x else 1.0
    span_y = max_y - min_y if max_y > min_y else 1.0

    out: dict[str, list[float]] = {}
    for item_id, x, y in coords:
        nx = ((x - min_x) / span_x) * 2.0 - 1.0
        ny = ((y - min_y) / span_y) * 2.0 - 1.0
        out[item_id] = [round(nx, 4), round(ny, 4)]
    return out


def parse_audiomuse_sql(stream: TextIO) -> dict[str, Any]:
    """Stream-parse score, Musicnn embedding, CLAP embedding, and 2D UMAP projection from AudioMuse pg_dump."""
    scores: dict[str, dict[str, Any]] = {}
    embeddings: dict[str, bytes] = {}
    clap_embeddings: dict[str, bytes] = {}
    map_coords: dict[str, list[float]] = {}
    invalid_vectors = 0
    invalid_clap_vectors = 0
    duplicate_score_ids = 0
    saw_score_table = False
    saw_embedding_table = False

    supported_tables = {
        "public.score",
        "public.embedding",
        "public.clap_embedding",
        "public.map_projection_data",
    }
    cur_table: str | None = None
    col_idx: dict[str, int] = {}

    for line in stream:
        if cur_table is None:
            if line.startswith("COPY "):
                m = _COPY_HEADER_RE.match(line.strip())
                if m and m.group(1) in supported_tables:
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

        def _get(col: str) -> str | None:
            pos = col_idx.get(col)
            if pos is None or pos >= len(fields):
                return None
            return _unescape_pg_copy(fields[pos])

        if cur_table == "public.score":
            item_id = _get("item_id")
            if not item_id:
                continue
            if item_id in scores:
                duplicate_score_ids += 1
                continue

            tempo = _parse_float(_get("tempo"))
            if tempo is not None and not (30.0 <= tempo <= 260.0):
                tempo = None
            energy = _parse_float(_get("energy"))
            if energy is not None and energy < 0.0:
                energy = None

            mood_labels, mood_scores = _parse_mood_data(_get("mood_vector"), top_limit=3, score_limit=5)
            vibes = _parse_vibes(_get("other_features"))
            key = _parse_key(_get("key"))

            scores[item_id] = {
                "id": item_id,
                "title": (_get("title") or "").strip(),
                "author": (_get("author") or "").strip(),
                "album": (_get("album") or "").strip(),
                "bpm": round(tempo, 1) if tempo is not None else None,
                "energy": round(energy, 5) if energy is not None else None,
                # scale is intentionally ignored (AudioMuse outputs 'minor' for all tracks)
                "key": key,
                "mood": mood_labels,
                "moodScores": mood_scores or None,
                "vibes": vibes,
                "filePath": (_get("file_path") or "").strip() or None,
            }

        elif cur_table == "public.embedding":
            item_id = _get("item_id")
            unit_vec = _decode_unit_vector(_get("embedding"), DIMENSIONS)
            if not item_id or unit_vec is None:
                invalid_vectors += 1
                continue
            embeddings[item_id] = unit_vec

        elif cur_table == "public.clap_embedding":
            item_id = _get("item_id")
            unit_vec = _decode_unit_vector(_get("embedding"), CLAP_DIMENSIONS)
            if not item_id or unit_vec is None:
                invalid_clap_vectors += 1
                continue
            clap_embeddings[item_id] = unit_vec

        elif cur_table == "public.map_projection_data":
            index_name = (_get("index_name") or "").strip()
            if index_name == "main_map" or not map_coords:
                parsed_map = _parse_map_projection(
                    _get("projection_data"),
                    _get("id_map_json"),
                    _get("embedding_dimension"),
                )
                if parsed_map:
                    map_coords = parsed_map

    if not saw_score_table or not saw_embedding_table:
        raise ValueError("未在备份文件中找到 AudioMuse 的 public.score 或 public.embedding 表，请确认是官方 Backup 导出的 .sql 文件。")

    matched_ids = sorted(iid for iid in scores if iid in embeddings)
    if not matched_ids:
        raise ValueError("备份文件中没有同时包含曲目信息与有效 200 维向量的歌曲。")

    raw_energies = [scores[iid]["energy"] for iid in matched_ids]
    energy_pcts = _compute_percentiles(raw_energies)

    tracks: list[dict[str, Any]] = []
    vec_chunks: list[bytes] = []
    clap_chunks: list[bytes] = []
    valid_bpms: list[float] = []
    valid_energies: list[float] = []
    vibes_count = 0
    key_count = 0
    map_count = 0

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
        if sc["key"]:
            entry["key"] = sc["key"]
            key_count += 1
        if sc["moodScores"]:
            entry["moodScores"] = sc["moodScores"]
        if sc["vibes"]:
            entry["vibes"] = sc["vibes"]
            vibes_count += 1
        if iid in clap_embeddings:
            entry["clapRow"] = len(clap_chunks)
            clap_chunks.append(clap_embeddings[iid])
        if iid in map_coords:
            entry["mapXY"] = map_coords[iid]
            map_count += 1
        if sc["filePath"]:
            entry["filePath"] = sc["filePath"]
        tracks.append(entry)
        vec_chunks.append(embeddings[iid])

    valid_bpms.sort()
    median_bpm = valid_bpms[len(valid_bpms) // 2] if valid_bpms else None

    return {
        "tracks": tracks,
        "vectorsBytes": b"".join(vec_chunks),
        "clapBytes": b"".join(clap_chunks) if clap_chunks else None,
        "clapCount": len(clap_chunks),
        "stats": {
            "scoreRows": len(scores),
            "embeddingRows": len(embeddings),
            "exportedTracks": len(tracks),
            "droppedWithoutVector": len(scores) - len(tracks),
            "invalidVectors": invalid_vectors,
            "invalidClapVectors": invalid_clap_vectors,
            "duplicateScoreIDs": duplicate_score_ids,
            "bpmCount": len(valid_bpms),
            "bpmMin": round(valid_bpms[0], 1) if valid_bpms else None,
            "bpmMedian": round(median_bpm, 1) if median_bpm is not None else None,
            "bpmMax": round(valid_bpms[-1], 1) if valid_bpms else None,
            "energyCount": len(valid_energies),
            "energyMin": round(min(valid_energies), 4) if valid_energies else None,
            "energyMax": round(max(valid_energies), 4) if valid_energies else None,
            "vibesCount": vibes_count,
            "keyCount": key_count,
            "clapCount": len(clap_chunks),
            "mapCount": map_count,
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
        self._cached_clap_vectors: list[tuple[float, ...]] = []
        self._cached_vibes_pct: dict[str, dict[str, float]] = {}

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

    @property
    def clap_path(self) -> Path:
        return self.muse_dir / "clap.f32"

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
        clap_bytes: bytes | None = parsed.get("clapBytes")
        clap_count: int = int(parsed.get("clapCount") or 0)

        tracks_sha = hashlib.sha256(tracks_bytes).hexdigest()
        vectors_sha = hashlib.sha256(vectors_bytes).hexdigest()
        generated_at = _utc_now_iso()
        snapshot_id = f"muse-{generated_at.replace(':', '').replace('-', '')}-{vectors_sha[:8]}"

        files_meta: dict[str, Any] = {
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
        }
        if clap_bytes and clap_count > 0:
            files_meta["clap"] = {
                "path": "/api/v1/muse/clap",
                "bytes": len(clap_bytes),
                "sha256": hashlib.sha256(clap_bytes).hexdigest(),
                "dimensions": CLAP_DIMENSIONS,
                "count": clap_count,
                "modelID": CLAP_MODEL_ID,
            }

        manifest: dict[str, Any] = {
            "status": "ok",
            "schemaVersion": SCHEMA_VERSION,
            "snapshotID": snapshot_id,
            "generatedAt": generated_at,
            "modelID": MODEL_ID,
            "dimensions": DIMENSIONS,
            "trackCount": len(parsed["tracks"]),
            "sourceFile": source_name,
            "files": files_meta,
            "stats": parsed["stats"],
        }
        manifest_bytes = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")

        with self._lock:
            self.muse_dir.mkdir(parents=True, exist_ok=True)
            t_tmp = self.muse_dir / f".tracks.{snapshot_id}.tmp"
            v_tmp = self.muse_dir / f".vectors.{snapshot_id}.tmp"
            c_tmp = self.muse_dir / f".clap.{snapshot_id}.tmp" if clap_bytes else None
            m_tmp = self.muse_dir / f".manifest.{snapshot_id}.tmp"
            try:
                t_tmp.write_bytes(tracks_bytes)
                v_tmp.write_bytes(vectors_bytes)
                if c_tmp is not None and clap_bytes is not None:
                    c_tmp.write_bytes(clap_bytes)
                m_tmp.write_bytes(manifest_bytes)
                os.replace(t_tmp, self.tracks_path)
                os.replace(v_tmp, self.vectors_path)
                if c_tmp is not None:
                    os.replace(c_tmp, self.clap_path)
                elif self.clap_path.exists():
                    self.clap_path.unlink(missing_ok=True)
                os.replace(m_tmp, self.manifest_path)
            except Exception:
                for p in (t_tmp, v_tmp, c_tmp, m_tmp):
                    if p is not None:
                        p.unlink(missing_ok=True)
                raise

            self._cached_snapshot_id = None
            self._cached_tracks = []
            self._cached_by_id = {}
            self._cached_vectors = []
            self._cached_clap_vectors = []
            self._cached_vibes_pct = {}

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

    def read_clap_bytes(self) -> bytes | None:
        if not self.clap_path.exists():
            return None
        return self.clap_path.read_bytes()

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

        clap_vectors: list[tuple[float, ...]] = []
        clap_meta = (manifest.get("files") or {}).get("clap")
        if clap_meta and self.clap_path.exists():
            raw_clap = self.clap_path.read_bytes()
            expected_clap_count = int(clap_meta.get("count") or 0)
            if expected_clap_count > 0 and len(raw_clap) == expected_clap_count * CLAP_VECTOR_BYTES:
                cfmt = f"<{CLAP_DIMENSIONS}f"
                clap_vectors = [
                    struct.unpack_from(cfmt, raw_clap, i * CLAP_VECTOR_BYTES)
                    for i in range(expected_clap_count)
                ]

        self._cached_tracks = tracks
        self._cached_by_id = {t["id"]: t for t in tracks}
        self._cached_vectors = vectors
        self._cached_clap_vectors = clap_vectors
        self._cached_vibes_pct = _compute_calibrated_vibes(tracks)
        self._cached_snapshot_id = snap_id
        return True

    def get_map_points(self, play_counts: dict[str, int] | None = None) -> dict[str, Any]:
        plays = play_counts or {}
        with self._lock:
            if not self._ensure_loaded_locked():
                return {"status": "empty", "points": []}
            points = []
            for t in self._cached_tracks:
                xy = t.get("mapXY")
                if not xy or len(xy) != 2:
                    continue
                tid = t["id"]
                points.append(
                    {
                        "id": tid,
                        "title": t.get("title") or "",
                        "author": t.get("author") or "",
                        "album": t.get("album") or "",
                        "x": xy[0],
                        "y": xy[1],
                        "bpm": t.get("bpm"),
                        "energyPct": t.get("energyPct"),
                        "key": t.get("key"),
                        "vibes": t.get("vibes"),
                        "vibesPct": self._cached_vibes_pct.get(tid),
                        "mood": t.get("mood") or [],
                        "plays": int(plays.get(tid, 0)),
                    }
                )
            return {
                "status": "ok",
                "snapshotID": self._cached_snapshot_id,
                "count": len(points),
                "hasClap": bool(self._cached_clap_vectors),
                "points": points,
            }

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
        mode: str = "hybrid",
    ) -> dict[str, Any]:
        limit = max(1, min(limit, 30))
        norm_mode = mode if mode in ("hybrid", "clap", "musicnn") else "hybrid"
        with self._lock:
            if not self._ensure_loaded_locked():
                return {"status": "empty", "message": "尚未导入 AudioMuse 特征包"}
            seed = self._cached_by_id.get(song_id)
            if seed is None:
                return {"status": "not_found", "message": f"特征包中未找到歌曲 ID: {song_id}"}

            seed_row = int(seed["row"])
            seed_vec = self._cached_vectors[seed_row]
            seed_clap_row = seed.get("clapRow")
            has_seed_clap = (
                seed_clap_row is not None
                and isinstance(seed_clap_row, int)
                and 0 <= seed_clap_row < len(self._cached_clap_vectors)
            )
            seed_clap_vec = self._cached_clap_vectors[seed_clap_row] if has_seed_clap else None
            effective_mode = norm_mode if (has_seed_clap and norm_mode != "musicnn") else "musicnn"

            seed_artists = _artist_tokens(seed.get("author") or "")
            seed_bpm = seed.get("bpm")
            seed_ep = seed.get("energyPct")
            seed_key = seed.get("key")
            seed_vibes = self._cached_vibes_pct.get(seed["id"]) or seed.get("vibes")

            scored: list[tuple[float, float, float | None, dict[str, Any]]] = []
            for idx, track in enumerate(self._cached_tracks):
                if idx == seed_row:
                    continue
                if exclude_same_artist and seed_artists:
                    if seed_artists & _artist_tokens(track.get("author") or ""):
                        continue
                vec = self._cached_vectors[idx]
                m_sim = sum(a * b for a, b in zip(seed_vec, vec))
                c_sim: float | None = None
                if seed_clap_vec is not None:
                    c_row = track.get("clapRow")
                    if isinstance(c_row, int) and 0 <= c_row < len(self._cached_clap_vectors):
                        c_vec = self._cached_clap_vectors[c_row]
                        c_sim = sum(a * b for a, b in zip(seed_clap_vec, c_vec))

                if effective_mode == "clap" and c_sim is not None:
                    sim = c_sim
                elif effective_mode == "hybrid" and c_sim is not None:
                    sim = 0.60 * c_sim + 0.40 * m_sim
                else:
                    sim = m_sim
                scored.append((sim, m_sim, c_sim, track))

            scored.sort(key=lambda x: -x[0])
            neighbors = []
            for sim, m_sim, c_sim, track in scored[:limit]:
                t_bpm = track.get("bpm")
                t_ep = track.get("energyPct")
                bpm_diff = round(abs(t_bpm - seed_bpm), 1) if (t_bpm is not None and seed_bpm is not None) else None
                energy_diff = round(abs(t_ep - seed_ep), 3) if (t_ep is not None and seed_ep is not None) else None
                h_dist = harmonic_distance(seed_key, track.get("key"))
                track_vibes = self._cached_vibes_pct.get(track["id"]) or track.get("vibes")
                v_sim = vibe_similarity(seed_vibes, track_vibes)
                neighbors.append(
                    {
                        **track,
                        "vibesPct": self._cached_vibes_pct.get(track["id"]),
                        "similarity": round(sim, 4),
                        "musicnnSim": round(m_sim, 4),
                        "clapSim": round(c_sim, 4) if c_sim is not None else None,
                        "vibeSimilarity": v_sim,
                        "harmonicDistance": h_dist,
                        "harmonicMatch": (h_dist is not None and h_dist <= 1),
                        "bpmDiff": bpm_diff,
                        "energyPctDiff": energy_diff,
                    }
                )

            return {
                "status": "ok",
                "snapshotID": self._cached_snapshot_id,
                "mode": effective_mode,
                "hasClap": has_seed_clap,
                "seed": {**seed, "vibesPct": self._cached_vibes_pct.get(seed["id"])},
                "excludeSameArtist": exclude_same_artist,
                "neighbors": neighbors,
            }
