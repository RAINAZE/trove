"""End-to-end unit & HTTP integration tests for the standalone Trove GPU Worker."""

from __future__ import annotations

import json
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Sequence, Tuple

from worker.backends import InferenceBackend, build_vision_user_content, two_stage_semantic_rank
from worker.colab_sync import ColabDriveBackupManager
from worker.config import WorkerConfig
from worker.correction_loop import CorrectionFeedbackStore, compile_schema_vlm_prompt
from worker.server import WorkerRuntime, make_http_server
from worker.taxonomy import ClosedSetTaxonomyClassifier
from worker.video_keyframes import KeyframeCandidate, deduplicate_and_cap_keyframes


class StubBackend(InferenceBackend):
    """Deterministic backend stub verifying taxonomy, schema tagging, embeddings, and fallback."""

    def __init__(self, config: WorkerConfig) -> None:
        super().__init__(config)
        self.vlm_calls: List[str] = []

    def infer_vlm_json(
        self,
        system_prompt: str,
        user_content: Any,
        allow_cloud_fallback: bool = True,
        json_schema: Dict[str, Any] | None = None,
    ) -> Tuple[Dict[str, Any], str]:
        self.vlm_calls.append(system_prompt)
        if json_schema is not None:
            self.last_json_schema = json_schema
        text = str(user_content)
        if "DRIFT" in text:
            return {"category": "RandomOpenTag", "confidence": 0.99}, "local_vlm"
        if "LOWCONF" in text:
            return {"category": "Colar/Banhado", "confidence": 0.65}, "local_vlm"
        if "FALLBACK" in text and allow_cloud_fallback:
            return {"category": "Colar/18K", "confidence": 0.94}, "cloud_fallback"
        return {"category": "Colar/18K", "confidence": 0.95, "outfit_style": ["礼服"]}, "local_vlm"

    def embed_texts(
        self,
        texts: Sequence[str],
        allow_cloud_fallback: bool = True,
    ) -> Tuple[List[List[float]], str]:
        vecs: List[List[float]] = []
        for t in texts:
            tl = t.lower()
            if "金" in tl or "18k" in tl or "colar" in tl:
                vecs.append([0.95, 0.05, 0.0])
            elif "银" in tl or "prata" in tl:
                vecs.append([0.05, 0.95, 0.0])
            else:
                vecs.append([0.1, 0.1, 0.9])
        return vecs, "local_embed"


class TestVideoKeyframes(unittest.TestCase):
    def test_dedup_and_cap_preserves_distinct_scenes(self) -> None:
        cands = [
            KeyframeCandidate(0.0, "f0.jpg", 0x0000_0000_0000_0000),
            KeyframeCandidate(1.0, "f1.jpg", 0x0000_0000_0000_0001),  # near-dup of f0 (dist 1)
            KeyframeCandidate(2.0, "f2.jpg", 0xFFFF_0000_0000_0000),
            KeyframeCandidate(3.0, "f3.jpg", 0x0000_FFFF_0000_0000),
            KeyframeCandidate(4.0, "f4.jpg", 0x0000_0000_FFFF_0000),
            KeyframeCandidate(5.0, "f5.jpg", 0x0000_0000_0000_FFFF),
        ]
        res = deduplicate_and_cap_keyframes(cands, max_frames=3, min_hamming_distance=6)
        self.assertEqual(len(res), 3)
        self.assertEqual(res[0].frame_path, "f0.jpg")
        self.assertEqual(res[-1].frame_path, "f5.jpg")


class TestClosedSetTaxonomy(unittest.TestCase):
    def test_dual_path_agreement_disagreement_and_drift_guard(self) -> None:
        clf = ClosedSetTaxonomyClassifier(
            categories=["Colar/18K", "Colar/Prata", "Anel/Inox"],
            confidence_threshold=0.80,
        )
        clf.add_anchor("Colar/18K", [1.0, 0.0, 0.0])
        clf.add_anchor("Colar/Prata", [0.0, 1.0, 0.0])

        # Agreed high-confidence -> auto accept
        p1 = clf.verify_and_decide("Colar/18K", 0.92, [0.98, 0.05, 0.0])
        self.assertFalse(p1.needs_review)
        self.assertEqual(p1.category, "Colar/18K")

        # Disagreement between VLM and visual anchor -> forced human review
        p2 = clf.verify_and_decide("Colar/18K", 0.95, [0.02, 0.99, 0.0])
        self.assertTrue(p2.needs_review)
        self.assertEqual(p2.reason, "vlm_nn_disagreement")

        # Open-vocab drift outside taxonomy -> fail-closed & forced review
        p3 = clf.verify_and_decide("GoldChainFreeform", 0.99, [0.99, 0.0, 0.0])
        self.assertTrue(p3.needs_review)
        self.assertEqual(p3.category, "Colar/18K")
        self.assertEqual(p3.reason, "vlm_out_of_whitelist")


class TestWorkerHttpE2E(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.cfg = WorkerConfig(
            host="127.0.0.1",
            port=0,
            auth_token="test-secret",
            data_dir=Path(self.tmp.name),
            cloud_api_url="https://cloud.mock",
        )
        self.backend = StubBackend(self.cfg)
        self.runtime = WorkerRuntime(self.cfg, backend=self.backend)
        self.srv = make_http_server(self.runtime)
        self.port = self.srv.server_address[1]
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.srv.shutdown()
        self.srv.server_close()
        self.runtime.shutdown()
        self.tmp.cleanup()

    def _req(self, method: str, path: str, body: Dict[str, Any] | None = None, token: str = "test-secret") -> Tuple[int, Dict[str, Any]]:
        url = f"http://127.0.0.1:{self.port}{path}"
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        data = None
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            return err.code, json.loads(err.read().decode("utf-8"))

    def test_auth_health_feedback_taxonomy_and_semantic_search(self) -> None:
        # 1. Unauthorized rejected
        st, _ = self._req("GET", "/v1/health", token="wrong")
        self.assertEqual(st, 401)

        # 2. Health OK
        st, health = self._req("GET", "/v1/health")
        self.assertEqual(st, 200)
        self.assertTrue(health["ok"])
        self.assertTrue(health["cloudFallbackReady"])

        # 3. Record human correction -> seeds both few-shot prompt & visual anchor
        st, corr = self._req(
            "POST",
            "/v1/feedback/correct",
            {
                "libraryId": "lib_main",
                "schemaId": "jewelry_v1",
                "assetId": "REF_01",
                "assetHint": "18K gold chain",
                "correctedValues": {"category": "Colar/18K"},
                "embedding": [0.99, 0.01, 0.0],
            },
        )
        self.assertEqual(st, 200)
        self.assertTrue(corr["ok"])

        # 4. Submit taxonomy classification batch (valid + drift item)
        st, job = self._req(
            "POST",
            "/v1/jobs",
            {
                "jobType": "taxonomy_classify",
                "libraryId": "lib_main",
                "fallbackPolicy": "cloud_fallback",
                "schema": {
                    "schemaId": "jewelry_v1",
                    "taxonomy": ["Colar/18K", "Colar/Banhado", "Anel/Inox"],
                },
                "items": [
                    {
                        "assetId": "A_GOOD",
                        "mediaType": "image",
                        "sourceRef": {"kind": "nas_path", "uri": "smb://nas/Colar/1.jpg"},
                        "embedding": [0.96, 0.04, 0.0],
                    },
                    {
                        "assetId": "A_DRIFT",
                        "mediaType": "image",
                        "sourceRef": {"kind": "nas_path", "uri": "smb://nas/DRIFT.jpg"},
                        "embedding": [0.95, 0.05, 0.0],
                    },
                ],
            },
        )
        self.assertEqual(st, 202)
        job_id = job["jobId"]

        # Poll until completed
        final = None
        for _ in range(40):
            _, cur = self._req("GET", f"/v1/jobs/{job_id}")
            if cur["status"] in ("completed", "partial_failed", "failed"):
                final = cur
                break
            time.sleep(0.05)
        self.assertIsNotNone(final)
        self.assertEqual(final["status"], "completed")
        by_id = {r["assetId"]: r for r in final["results"]}
        self.assertFalse(by_id["A_GOOD"]["needsReview"])
        self.assertEqual(by_id["A_GOOD"]["structuredMeta"]["category"], "Colar/18K")
        self.assertTrue(by_id["A_DRIFT"]["needsReview"])
        # Verify few-shot human correction was injected into VLM prompt
        self.assertTrue(any("18K gold chain" in p for p in self.backend.vlm_calls))

        # 5. Embed two items then run Chinese two-stage semantic search
        st, ejob = self._req(
            "POST",
            "/v1/jobs",
            {
                "jobType": "embed_batch",
                "libraryId": "lib_main",
                "items": [
                    {"assetId": "GOLD_1", "mediaType": "image", "sourceRef": {"kind": "nas_path", "uri": "18K 金色锁骨链"}},
                    {"assetId": "SILVER_1", "mediaType": "image", "sourceRef": {"kind": "nas_path", "uri": "Prata 纯银耳环"}},
                ],
            },
        )
        self.assertEqual(st, 202)
        for _ in range(40):
            _, cur = self._req("GET", f"/v1/jobs/{ejob['jobId']}")
            if cur["status"] == "completed":
                break
            time.sleep(0.05)

        st, sresp = self._req(
            "POST",
            "/v1/search/semantic",
            {"libraryId": "lib_main", "query": "金色锁骨链", "recallTopK": 10, "rerankTopN": 5},
        )
        self.assertEqual(st, 200)
        self.assertEqual(sresp["hits"][0]["assetId"], "GOLD_1")


class TestColabDriveHotBackup(unittest.TestCase):
    def test_24h_recycle_hot_backup_and_restore_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            local_v1 = root / "colab_ssd_day1"
            drive_backup = root / "drive_fuse_backup"
            local_v2 = root / "colab_ssd_day2_after_recycle"

            # Day 1: run on local SSD, write human correction, flush atomic hot-backup to Drive
            cfg1 = WorkerConfig(
                host="127.0.0.1",
                port=0,
                data_dir=local_v1,
                drive_backup_dir=drive_backup,
                backup_interval_sec=60,
            )
            rt1 = WorkerRuntime(cfg1, backend=StubBackend(cfg1))
            rt1.feedback.record_correction(
                library_id="lib_main",
                schema_id="jewelry_v1",
                asset_id="A_RING_1",
                corrected_values={"category": "Anel/Luxo"},
                asset_hint="18K luxury ring",
                embedding=[0.8, 0.2, 0.0],
            )
            rt1.shutdown()  # flushes atomic sqlite3.backup() to drive_backup

            self.assertTrue((drive_backup / "worker_feedback.sqlite").is_file())
            self.assertTrue((drive_backup / "worker_jobs.sqlite").is_file())

            # Day 2 (fresh recycled Colab SSD): runtime auto-restores from Drive backup
            cfg2 = WorkerConfig(
                host="127.0.0.1",
                port=0,
                data_dir=local_v2,
                drive_backup_dir=drive_backup,
                backup_interval_sec=60,
            )
            rt2 = WorkerRuntime(cfg2, backend=StubBackend(cfg2))
            try:
                shots = rt2.feedback.recent_few_shots("lib_main", "jewelry_v1")
                self.assertEqual(len(shots), 1)
                self.assertEqual(shots[0]["corrected"]["category"], "Anel/Luxo")
                anchors = rt2.feedback.load_category_anchors("lib_main", "jewelry_v1")
                self.assertIn("Anel/Luxo", anchors)
            finally:
                rt2.shutdown()

            # Verify Vision base64 payload builder
            msg = build_vision_user_content("Classify", images_base64=["QUJD"])
            self.assertIsInstance(msg, list)
            self.assertEqual(msg[1]["image_url"]["url"], "data:image/jpeg;base64,QUJD")


if __name__ == "__main__":
    unittest.main()
