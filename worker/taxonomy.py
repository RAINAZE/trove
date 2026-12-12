"""Phase 5 Task #13 — Closed-Set Product Taxonomy Classification Pipeline.

Eliminates open-vocabulary VLM tag drift by combining:
1. A strict closed-set category whitelist (Taxonomy Tree) injected into the VLM JSON Schema prompt.
2. Per-category anchor visual embeddings (3-5 verified reference images per leaf category).
3. Dual-path verification (VLM prediction + cosine nearest-neighbor anchor match) with a
   confidence gate routing uncertain items to `needs_review = True`.
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Sequence, Tuple


def cosine_similarity(a: Sequence[float], b: Sequence[float]) -> float:
    if not a or len(a) != len(b):
        return 0.0
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if na < 1e-12 or nb < 1e-12:
        return 0.0
    return dot / (na * nb)


@dataclass
class TaxonomyPrediction:
    category: Optional[str]
    vlm_category: Optional[str]
    vlm_confidence: float
    nn_category: Optional[str]
    nn_similarity: float
    combined_confidence: float
    needs_review: bool
    reason: str


@dataclass
class ClosedSetTaxonomyClassifier:
    categories: List[str]
    confidence_threshold: float = 0.80
    # category -> list of L2-comparable anchor embeddings (3-5 reference samples each)
    anchor_vectors: Dict[str, List[List[float]]] = field(default_factory=dict)

    def add_anchor(self, category: str, embedding: Sequence[float]) -> None:
        if category not in self.categories:
            raise ValueError(f"category '{category}' is not in closed-set taxonomy")
        self.anchor_vectors.setdefault(category, []).append(list(embedding))

    def build_vlm_system_prompt(self, few_shot_examples: Optional[List[Dict[str, str]]] = None) -> str:
        allowed_json = json.dumps(self.categories, ensure_ascii=False)
        lines = [
            "You are a strict closed-set product taxonomy classifier.",
            f"Allowed categories (CLOSED SET — MUST pick exactly one verbatim string): {allowed_json}",
            'Output strict JSON only: {"category": "<one allowed category>", "confidence": 0.0-1.0, "reason": "<short>"}',
            "Never invent new category names outside the allowed list.",
        ]
        if few_shot_examples:
            lines.append("Human-verified reference corrections:")
            for ex in few_shot_examples[:8]:
                lines.append(f"- {json.dumps(ex, ensure_ascii=False)}")
        return "\n".join(lines)

    def nearest_anchor_match(self, embedding: Sequence[float]) -> Tuple[Optional[str], float]:
        best_cat: Optional[str] = None
        best_sim = -1.0
        for cat, vecs in self.anchor_vectors.items():
            if not vecs:
                continue
            # Use max-top-2 mean similarity against reference anchors to stay robust to pose/lighting.
            sims = sorted((cosine_similarity(embedding, v) for v in vecs), reverse=True)
            top = sims[:2]
            score = sum(top) / len(top)
            if score > best_sim:
                best_sim = score
                best_cat = cat
        return best_cat, max(0.0, best_sim)

    def verify_and_decide(
        self,
        vlm_category: Optional[str],
        vlm_confidence: float,
        image_embedding: Optional[Sequence[float]] = None,
    ) -> TaxonomyPrediction:
        vlm_conf = max(0.0, min(1.0, float(vlm_confidence)))
        vlm_valid = vlm_category if vlm_category in self.categories else None

        nn_cat: Optional[str] = None
        nn_sim = 0.0
        has_anchors = bool(image_embedding) and any(self.anchor_vectors.values())
        if has_anchors and image_embedding is not None:
            nn_cat, nn_sim = self.nearest_anchor_match(image_embedding)

        # Case 1: VLM drifted outside whitelist -> fail closed to NN suggestion (forced review)
        if vlm_valid is None:
            return TaxonomyPrediction(
                category=nn_cat,
                vlm_category=vlm_category,
                vlm_confidence=vlm_conf,
                nn_category=nn_cat,
                nn_similarity=round(nn_sim, 4),
                combined_confidence=round(nn_sim * 0.6, 4),
                needs_review=True,
                reason="vlm_out_of_whitelist",
            )

        # Case 2: Both VLM and anchor NN available -> require agreement for auto-accept
        if has_anchors and nn_cat is not None:
            if nn_cat == vlm_valid:
                combined = 0.65 * vlm_conf + 0.35 * nn_sim
                needs_review = combined < self.confidence_threshold
                return TaxonomyPrediction(
                    category=vlm_valid,
                    vlm_category=vlm_valid,
                    vlm_confidence=vlm_conf,
                    nn_category=nn_cat,
                    nn_similarity=round(nn_sim, 4),
                    combined_confidence=round(combined, 4),
                    needs_review=needs_review,
                    reason="vlm_nn_agreed" if not needs_review else "below_confidence_threshold",
                )
            # Disagreement -> conservative confidence & mandatory human review
            combined = min(vlm_conf, nn_sim) * 0.75
            return TaxonomyPrediction(
                category=vlm_valid,
                vlm_category=vlm_valid,
                vlm_confidence=vlm_conf,
                nn_category=nn_cat,
                nn_similarity=round(nn_sim, 4),
                combined_confidence=round(combined, 4),
                needs_review=True,
                reason="vlm_nn_disagreement",
            )

        # Case 3: No anchor vectors yet -> rely on VLM whitelist + threshold
        needs_review = vlm_conf < self.confidence_threshold
        return TaxonomyPrediction(
            category=vlm_valid,
            vlm_category=vlm_valid,
            vlm_confidence=vlm_conf,
            nn_category=None,
            nn_similarity=0.0,
            combined_confidence=round(vlm_conf, 4),
            needs_review=needs_review,
            reason="vlm_only_high_conf" if not needs_review else "vlm_only_low_conf",
        )
