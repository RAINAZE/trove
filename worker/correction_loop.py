"""Phase 5 Task #14 — Schema-Driven Attribute Prompting & Human-in-the-Loop Correction Store.

Compiles any space JSON Schema (outfit style, body/visual attributes, rating categories, etc.)
into a strict VLM System Prompt, persists human corrections in local SQLite as Few-Shot examples
and visual anchor embeddings, and feeds them back into future inference batches.
"""

from __future__ import annotations

import json
import sqlite3
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence


class CorrectionFeedbackStore:
    """SQLite-backed Few-Shot correction & anchor store for continuous accuracy convergence."""

    def __init__(self, db_path: Path) -> None:
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self.db_path = db_path
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path))
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA busy_timeout=5000;")
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS human_corrections (
                    id              INTEGER PRIMARY KEY AUTOINCREMENT,
                    library_id      TEXT NOT NULL,
                    schema_id       TEXT NOT NULL,
                    asset_id        TEXT NOT NULL,
                    asset_hint      TEXT NOT NULL DEFAULT '',
                    original_json   TEXT,
                    corrected_json  TEXT NOT NULL,
                    embedding_json  TEXT,
                    created_at_ms   INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_corr_lib_schema
                    ON human_corrections(library_id, schema_id, created_at_ms DESC);
                """
            )

    def record_correction(
        self,
        library_id: str,
        schema_id: str,
        asset_id: str,
        corrected_values: Dict[str, Any],
        original_values: Optional[Dict[str, Any]] = None,
        asset_hint: str = "",
        embedding: Optional[Sequence[float]] = None,
    ) -> int:
        now_ms = int(time.time() * 1000)
        with self._connect() as conn:
            cur = conn.execute(
                """
                INSERT INTO human_corrections
                    (library_id, schema_id, asset_id, asset_hint, original_json, corrected_json, embedding_json, created_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    library_id,
                    schema_id,
                    asset_id,
                    asset_hint,
                    json.dumps(original_values, ensure_ascii=False) if original_values else None,
                    json.dumps(corrected_values, ensure_ascii=False),
                    json.dumps(list(embedding)) if embedding else None,
                    now_ms,
                ),
            )
            return int(cur.lastrowid)

    def recent_few_shots(
        self,
        library_id: str,
        schema_id: str,
        limit: int = 8,
    ) -> List[Dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT asset_id, asset_hint, corrected_json
                FROM human_corrections
                WHERE library_id = ? AND schema_id = ?
                ORDER BY created_at_ms DESC
                LIMIT ?
                """,
                (library_id, schema_id, limit),
            ).fetchall()
        out: List[Dict[str, Any]] = []
        for aid, hint, cjson in rows:
            out.append(
                {
                    "assetId": aid,
                    "hint": hint,
                    "corrected": json.loads(cjson),
                }
            )
        return out

    def load_category_anchors(
        self,
        library_id: str,
        schema_id: str,
        category_field: str = "category",
    ) -> Dict[str, List[List[float]]]:
        """Aggregate verified embeddings by category for ClosedSetTaxonomyClassifier."""
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT corrected_json, embedding_json
                FROM human_corrections
                WHERE library_id = ? AND schema_id = ? AND embedding_json IS NOT NULL
                ORDER BY created_at_ms DESC
                """,
                (library_id, schema_id),
            ).fetchall()
        anchors: Dict[str, List[List[float]]] = {}
        for cjson, ejson in rows:
            corrected = json.loads(cjson)
            cat = corrected.get(category_field)
            if isinstance(cat, str) and cat:
                vec = json.loads(ejson)
                if isinstance(vec, list) and vec:
                    anchors.setdefault(cat, []).append([float(x) for x in vec])
        return anchors


def compile_schema_vlm_prompt(
    schema_def: Dict[str, Any],
    few_shot_corrections: Optional[List[Dict[str, Any]]] = None,
) -> str:
    """Assemble a deterministic VLM System Prompt constrained by a space's JSON Schema fields."""
    fields = schema_def.get("fields", [])
    lines = [
        "You are a structured visual metadata extractor for a digital asset manager.",
        "Return ONLY a valid JSON object matching the field constraints below:",
    ]
    for f in fields:
        key = f.get("key", "")
        ftype = f.get("type", "text")
        label = f.get("label", key)
        if ftype == "enum":
            vals = json.dumps(f.get("values", []), ensure_ascii=False)
            lines.append(f'- "{key}" ({label}, enum): MUST be exactly one of {vals}')
        elif ftype == "multi_tag":
            vals = json.dumps(f.get("values", []), ensure_ascii=False)
            closed = "STRICTLY from" if f.get("closedSet") or f.get("closed_set") else "preferring"
            lines.append(f'- "{key}" ({label}, string[]): array of tags {closed} {vals}')
        elif ftype in ("number", "slider"):
            lines.append(
                f'- "{key}" ({label}, number): numeric value in [{f.get("min", 0)}, {f.get("max", 10)}]'
            )
        elif ftype == "boolean":
            lines.append(f'- "{key}" ({label}, boolean): true or false')
        else:
            lines.append(f'- "{key}" ({label}, string): concise description')

    if few_shot_corrections:
        lines.append("\nPrior human-corrected examples (follow these conventions strictly):")
        for ex in few_shot_corrections[:6]:
            lines.append(f"Example: {json.dumps(ex, ensure_ascii=False)}")
    return "\n".join(lines)
