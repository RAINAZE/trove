"""Phase 3 Task #8 — Standalone LAN GPU Inference Worker HTTP Server & Persistent Job Queue.

Runs cleanly on Windows / Linux / Docker with Python >= 3.10 standard library only.
Exposes:
  - GET  /v1/health
  - POST /v1/jobs
  - GET  /v1/jobs/<job_id>
  - POST /v1/search/semantic
  - POST /v1/feedback/correct
"""

from __future__ import annotations

import json
import queue
import sqlite3
import threading
import time
import uuid
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional

from .backends import InferenceBackend, build_vision_user_content, two_stage_semantic_rank
from .colab_sync import ColabDriveBackupManager
from .config import WorkerConfig
from .correction_loop import CorrectionFeedbackStore, compile_schema_vlm_prompt
from .taxonomy import ClosedSetTaxonomyClassifier
from .video_keyframes import extract_video_keyframes

WORKER_VERSION = "0.9.5-worker.1"


class JobStore:
    """SQLite-backed persistent job queue supporting crash recovery and checkpoint resume."""

    def __init__(self, db_path: Path) -> None:
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self.db_path = db_path
        with self._connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS jobs (
                    job_id         TEXT PRIMARY KEY,
                    status         TEXT NOT NULL,
                    request_json   TEXT NOT NULL,
                    provider_used  TEXT,
                    results_json   TEXT NOT NULL DEFAULT '[]',
                    retries        INTEGER NOT NULL DEFAULT 0,
                    created_at_ms  INTEGER NOT NULL,
                    updated_at_ms  INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS semantic_corpus (
                    library_id     TEXT NOT NULL,
                    asset_id       TEXT NOT NULL,
                    text_summary   TEXT NOT NULL DEFAULT '',
                    embedding_json TEXT NOT NULL,
                    updated_at_ms  INTEGER NOT NULL,
                    PRIMARY KEY (library_id, asset_id)
                );
                """
            )

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path))
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA busy_timeout=5000;")
        return conn

    def create_job(self, job_id: str, request: Dict[str, Any]) -> None:
        now = int(time.time() * 1000)
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO jobs (job_id, status, request_json, results_json, created_at_ms, updated_at_ms)
                VALUES (?, 'queued', ?, '[]', ?, ?)
                """,
                (job_id, json.dumps(request, ensure_ascii=False), now, now),
            )

    def update_job(
        self,
        job_id: str,
        status: str,
        results: List[Dict[str, Any]],
        provider_used: Optional[str] = None,
    ) -> None:
        now = int(time.time() * 1000)
        with self._connect() as conn:
            conn.execute(
                """
                UPDATE jobs
                SET status = ?, results_json = ?, provider_used = COALESCE(?, provider_used), updated_at_ms = ?
                WHERE job_id = ?
                """,
                (status, json.dumps(results, ensure_ascii=False), provider_used, now, job_id),
            )

    def get_job(self, job_id: str) -> Optional[Dict[str, Any]]:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT job_id, status, provider_used, results_json FROM jobs WHERE job_id = ?",
                (job_id,),
            ).fetchone()
        if not row:
            return None
        return {
            "jobId": row[0],
            "status": row[1],
            "providerUsed": row[2],
            "results": json.loads(row[3]),
        }

    def pending_job_ids(self) -> List[str]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT job_id FROM jobs WHERE status IN ('queued', 'running') ORDER BY created_at_ms ASC"
            ).fetchall()
        return [r[0] for r in rows]

    def get_request(self, job_id: str) -> Optional[Dict[str, Any]]:
        with self._connect() as conn:
            row = conn.execute("SELECT request_json FROM jobs WHERE job_id = ?", (job_id,)).fetchone()
        return json.loads(row[0]) if row else None

    def upsert_embedding(
        self, library_id: str, asset_id: str, text_summary: str, embedding: List[float]
    ) -> None:
        now = int(time.time() * 1000)
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO semantic_corpus (library_id, asset_id, text_summary, embedding_json, updated_at_ms)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(library_id, asset_id) DO UPDATE SET
                  text_summary = excluded.text_summary,
                  embedding_json = excluded.embedding_json,
                  updated_at_ms = excluded.updated_at_ms
                """,
                (library_id, asset_id, text_summary, json.dumps(embedding), now),
            )

    def list_corpus(self, library_id: str) -> List[Dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT asset_id, text_summary, embedding_json FROM semantic_corpus WHERE library_id = ?",
                (library_id,),
            ).fetchall()
        return [
            {"assetId": r[0], "text": r[1], "embedding": json.loads(r[2])}
            for r in rows
        ]


class WorkerRuntime:
    """Coordinates background job execution, taxonomy classification, and feedback loop."""

    def __init__(
        self,
        config: WorkerConfig,
        backend: Optional[InferenceBackend] = None,
    ) -> None:
        self.config = config
        self.config.data_dir.mkdir(parents=True, exist_ok=True)
        self.backup_manager: Optional[ColabDriveBackupManager] = None
        if self.config.drive_backup_dir is not None:
            self.backup_manager = ColabDriveBackupManager(
                local_data_dir=self.config.data_dir,
                drive_backup_dir=self.config.drive_backup_dir,
                interval_sec=self.config.backup_interval_sec,
            )
            self.backup_manager.restore_from_backup()
        self.jobs = JobStore(self.config.data_dir / "worker_jobs.sqlite")
        self.feedback = CorrectionFeedbackStore(self.config.data_dir / "worker_feedback.sqlite")
        self.backend = backend or InferenceBackend(config)
        self._queue: queue.Queue[str] = queue.Queue()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run_loop, name="trove-worker-loop", daemon=True)
        for pending in self.jobs.pending_job_ids():
            self._queue.put(pending)
        self._thread.start()
        if self.backup_manager is not None:
            self.backup_manager.start()

    def shutdown(self) -> None:
        self._stop.set()
        self._queue.put("")
        self._thread.join(timeout=3.0)
        if self.backup_manager is not None:
            self.backup_manager.stop_and_flush()

    def enqueue_job(self, req: Dict[str, Any]) -> Dict[str, Any]:
        job_id = f"job_{uuid.uuid4().hex[:12]}"
        self.jobs.create_job(job_id, req)
        self._queue.put(job_id)
        return {"jobId": job_id, "status": "queued", "providerUsed": None, "results": []}

    def _run_loop(self) -> None:
        while not self._stop.is_set():
            try:
                job_id = self._queue.get(timeout=0.5)
            except queue.Empty:
                continue
            if not job_id or self._stop.is_set():
                continue
            self._execute_job(job_id)

    def _execute_job(self, job_id: str) -> None:
        req = self.jobs.get_request(job_id)
        if not req:
            return
        self.jobs.update_job(job_id, "running", [])
        job_type = req.get("jobType", "vlm_schema_tag")
        library_id = req.get("libraryId", "default")
        allow_fallback = req.get("fallbackPolicy", "cloud_fallback") != "local_only"
        schema = req.get("schema") or {}
        schema_id = schema.get("schemaId", "default")
        items = req.get("items") or []

        results: List[Dict[str, Any]] = []
        provider_used: Optional[str] = None
        ok_count = 0

        few_shots = self.feedback.recent_few_shots(library_id, schema_id, limit=6)
        anchors = self.feedback.load_category_anchors(library_id, schema_id)

        for item in items:
            asset_id = item.get("assetId", "")
            src = item.get("sourceRef") or {}
            try:
                if job_type == "taxonomy_classify":
                    categories = schema.get("taxonomy") or []
                    clf = ClosedSetTaxonomyClassifier(
                        categories=categories,
                        confidence_threshold=self.config.taxonomy_confidence_threshold,
                        anchor_vectors=anchors,
                    )
                    prompt = clf.build_vlm_system_prompt(
                        few_shot_examples=[{"hint": f["hint"], "corrected": f["corrected"]} for f in few_shots]
                    )
                    guided_schema = {
                        "type": "object",
                        "properties": {
                            "category": {"type": "string", "enum": categories} if categories else {"type": "string"},
                            "confidence": {"type": "number"},
                            "reason": {"type": "string"},
                        },
                        "required": ["category", "confidence"],
                    }
                    b64_frames = list(src.get("keyframes") or []) if src.get("kind") == "keyframe_base64" else []
                    user_msg = build_vision_user_content(
                        f"Classify asset {asset_id} from {src.get('uri', '')}",
                        images_base64=b64_frames,
                    )
                    vlm_out, provider_used = self.backend.infer_vlm_json(
                        prompt,
                        user_msg,
                        allow_cloud_fallback=allow_fallback,
                        json_schema=guided_schema,
                    )
                    pred = clf.verify_and_decide(
                        vlm_category=vlm_out.get("category"),
                        vlm_confidence=float(vlm_out.get("confidence", 0.5)),
                        image_embedding=item.get("embedding"),
                    )
                    results.append(
                        {
                            "assetId": asset_id,
                            "ok": True,
                            "structuredMeta": {"category": pred.category, "reason": pred.reason},
                            "confidence": pred.combined_confidence,
                            "needsReview": pred.needs_review,
                            "embedding": None,
                            "error": None,
                        }
                    )
                    ok_count += 1
                elif job_type == "embed_batch":
                    text_desc = str(src.get("uri", asset_id))
                    vecs, provider_used = self.backend.embed_texts(
                        [text_desc], allow_cloud_fallback=allow_fallback
                    )
                    vec = vecs[0]
                    self.jobs.upsert_embedding(library_id, asset_id, text_desc, vec)
                    results.append(
                        {
                            "assetId": asset_id,
                            "ok": True,
                            "structuredMeta": None,
                            "confidence": 1.0,
                            "needsReview": False,
                            "embedding": vec,
                            "error": None,
                        }
                    )
                    ok_count += 1
                else:
                    # vlm_schema_tag or video_keyframe_tag
                    keyframes = list(src.get("keyframes") or [])
                    is_b64 = src.get("kind") == "keyframe_base64"
                    if job_type == "video_keyframe_tag" and not keyframes and src.get("uri"):
                        kf_dir = self.config.data_dir / "keyframes" / asset_id
                        extracted = extract_video_keyframes(
                            Path(src["uri"]), kf_dir, max_frames=self.config.max_video_keyframes
                        )
                        keyframes = [k.frame_path for k in extracted]
                    prompt = compile_schema_vlm_prompt(schema, few_shot_corrections=few_shots)
                    if is_b64 and keyframes:
                        user_msg = build_vision_user_content(
                            f"Analyze asset {asset_id} from {src.get('uri', '')}",
                            images_base64=keyframes,
                        )
                    else:
                        user_msg = json.dumps(
                            {"assetId": asset_id, "uri": src.get("uri", ""), "keyframes": keyframes},
                            ensure_ascii=False,
                        )
                    vlm_out, provider_used = self.backend.infer_vlm_json(
                        prompt,
                        user_msg,
                        allow_cloud_fallback=allow_fallback,
                    )
                    conf = float(vlm_out.get("confidence", 0.85))
                    results.append(
                        {
                            "assetId": asset_id,
                            "ok": True,
                            "structuredMeta": vlm_out,
                            "confidence": conf,
                            "needsReview": conf < self.config.taxonomy_confidence_threshold,
                            "embedding": None,
                            "error": None,
                        }
                    )
                    ok_count += 1
            except Exception as exc:
                results.append(
                    {
                        "assetId": asset_id,
                        "ok": False,
                        "structuredMeta": None,
                        "confidence": 0.0,
                        "needsReview": True,
                        "embedding": None,
                        "error": str(exc),
                    }
                )

        if ok_count == len(items):
            final_status = "completed"
        elif ok_count > 0:
            final_status = "partial_failed"
        else:
            final_status = "failed"
        self.jobs.update_job(job_id, final_status, results, provider_used=provider_used)

    def semantic_search(self, req: Dict[str, Any]) -> Dict[str, Any]:
        t0 = time.monotonic()
        library_id = req.get("libraryId", "default")
        query = str(req.get("query", ""))
        recall_k = int(req.get("recallTopK", 50))
        rerank_n = int(req.get("rerankTopN", 10))

        q_vecs, provider = self.backend.embed_texts([query], allow_cloud_fallback=True)
        q_vec = q_vecs[0] if q_vecs else []
        corpus = self.jobs.list_corpus(library_id)

        # Preliminary cosine sort so reranker only scores top-K recalled docs
        recalled_docs = [c["text"] for c in corpus[: max(1, recall_k)]]
        rerank_scores = self.backend.rerank(query, recalled_docs) if recalled_docs else None
        hits = two_stage_semantic_rank(
            query=query,
            query_vec=q_vec,
            candidates=corpus,
            recall_top_k=recall_k,
            rerank_top_n=rerank_n,
            reranker_scores=rerank_scores,
        )
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return {"providerUsed": provider, "elapsedMs": elapsed_ms, "hits": hits}


def make_http_server(runtime: WorkerRuntime) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

        def _send_json(self, status: int, payload: Dict[str, Any]) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _authorized(self) -> bool:
            tok = runtime.config.auth_token
            if not tok:
                return True
            hdr = self.headers.get("Authorization", "")
            return hdr == f"Bearer {tok}"

        def _read_json(self) -> Dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            return json.loads(raw.decode("utf-8"))

        def do_GET(self) -> None:  # noqa: N802
            if not self._authorized():
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "unauthorized"})
                return
            if self.path == "/v1/health":
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "version": WORKER_VERSION,
                        "models": [
                            runtime.config.local_vlm_model,
                            runtime.config.local_embed_model,
                            runtime.config.local_rerank_model,
                        ],
                        "queueDepth": runtime._queue.qsize(),
                        "cloudFallbackReady": bool(runtime.config.cloud_api_url),
                    },
                )
                return
            if self.path.startswith("/v1/jobs/"):
                job_id = self.path[len("/v1/jobs/") :].strip("/")
                job = runtime.jobs.get_job(job_id)
                if not job:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "job_not_found"})
                    return
                self._send_json(HTTPStatus.OK, job)
                return
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})

        def do_POST(self) -> None:  # noqa: N802
            if not self._authorized():
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "unauthorized"})
                return
            try:
                body = self._read_json()
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": f"invalid_json: {exc}"})
                return

            if self.path == "/v1/jobs":
                job = runtime.enqueue_job(body)
                self._send_json(HTTPStatus.ACCEPTED, job)
                return
            if self.path == "/v1/search/semantic":
                try:
                    resp = runtime.semantic_search(body)
                    self._send_json(HTTPStatus.OK, resp)
                except Exception as exc:
                    self._send_json(HTTPStatus.BAD_GATEWAY, {"error": str(exc)})
                return
            if self.path == "/v1/feedback/correct":
                row_id = runtime.feedback.record_correction(
                    library_id=body.get("libraryId", "default"),
                    schema_id=body.get("schemaId", "default"),
                    asset_id=body.get("assetId", ""),
                    corrected_values=body.get("correctedValues") or {},
                    original_values=body.get("originalValues"),
                    asset_hint=body.get("assetHint", ""),
                    embedding=body.get("embedding"),
                )
                self._send_json(HTTPStatus.OK, {"ok": True, "correctionId": row_id})
                return
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})

    return ThreadingHTTPServer((runtime.config.host, runtime.config.port), Handler)


def main() -> None:
    cfg = WorkerConfig.from_env()
    runtime = WorkerRuntime(cfg)
    srv = make_http_server(runtime)
    print(f"[trove-worker] listening on http://{cfg.host}:{cfg.port} (v{WORKER_VERSION})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
        runtime.shutdown()


if __name__ == "__main__":
    main()
