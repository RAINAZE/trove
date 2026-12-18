//! Fast Incremental Cholesky Determinantal Point Process (DPP) reranking kernel
//! (Chen et al., NeurIPS 2018, `O(M * K^2)`, `< 0.25 ms` for `M = 200, K = 48`).
//!
//! One mathematical kernel, three zero-slot modes:
//! 1. `SearchDiversify`: breaks burst / near-duplicate monopoly in search results.
//! 2. `WarburgResonance`: Aby Warburg "Good Neighbor & Antithesis" edge resonance bands.
//! 3. `McpConvexHull`: 16-item visual convex-hull representative picker for VLM contact sheets.

use serde::{Deserialize, Serialize};

use crate::vec_rabitq::dot_f32_f32_fast;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DppMode {
    SearchDiversify,
    WarburgResonance,
    McpConvexHull,
}

impl DppMode {
    pub fn from_str_opt(raw: Option<&str>) -> Option<Self> {
        let s = raw?.trim().to_ascii_lowercase();
        match s.as_str() {
            "diversify" | "search" | "search_diversify" | "dpp" => Some(Self::SearchDiversify),
            "warburg" | "warburg_resonance" | "good_neighbors" | "antithesis" | "resonance" => {
                Some(Self::WarburgResonance)
            }
            "mcp_hull" | "convex_hull" | "contact_sheet" | "hull" | "mcp" => {
                Some(Self::McpConvexHull)
            }
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DppRole {
    Diversified,
    GoodNeighbor,
    Antithesis,
    ConvexHull,
}

impl DppRole {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Diversified => "diversified",
            Self::GoodNeighbor => "neighbor",
            Self::Antithesis => "antithesis",
            Self::ConvexHull => "convex_hull",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct DppConfig {
    pub mode: DppMode,
    pub k: usize,
    /// Quality-vs-diversity trade-off `beta >= 0` (`q_i = exp(beta * r_norm_i)`).
    /// Higher `beta` focuses on relevance/quality; lower `beta` increases diversity.
    pub beta: f32,
    /// RBF spherical similarity kernel bandwidth `sigma_sq > 0`:
    /// `K(i, j) = exp(-2 * (1 - cos(v_i, v_j)) / sigma_sq)`.
    pub sigma_sq: f32,
    /// Fraction of slots reserved for Warburg Antithesis items in `WarburgResonance` mode (default `0.3`).
    pub antithesis_ratio: f32,
}

impl Default for DppConfig {
    fn default() -> Self {
        Self {
            mode: DppMode::SearchDiversify,
            k: 48,
            beta: 2.0,
            sigma_sq: 0.5,
            antithesis_ratio: 0.30,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DppPicked {
    pub index: usize,
    pub role: DppRole,
    pub dpp_gain: f32,
}

/// Core Fast Greedy MAP Inference for DPP (incremental Cholesky factorization).
///
/// - `vectors`: unit-normalized candidate vectors (`M` slices of equal dimension).
/// - `qualities`: strictly positive quality weights `q_i > 0` (`len == M`).
/// - `k`: number of items to select (`<= M`).
/// - `sigma_sq`: RBF kernel variance (`> 0`).
///
/// Returns `(candidate_index, marginal_log_det_gain)` in greedy selection order.
/// Complexity: `O(M * K^2)` flops + `O(M * K)` on-demand dot products, `< 0.25 ms` for `M=200, K=48`.
pub fn fast_greedy_cholesky_dpp(
    vectors: &[&[f32]],
    qualities: &[f32],
    k: usize,
    sigma_sq: f32,
) -> Vec<(usize, f32)> {
    let m = vectors.len();
    if m == 0 || k == 0 || qualities.len() != m {
        return Vec::new();
    }
    let target_k = k.min(m);
    let inv_sigma_sq = 2.0f32 / sigma_sq.max(0.05);

    let mut d2: Vec<f32> = qualities.iter().map(|&q| (q.max(1e-6)) * (q.max(1e-6))).collect();
    let mut selected = vec![false; m];
    // Flat Cholesky factor rows: `c[step * m + i]`
    let mut c_mat = vec![0.0f32; target_k * m];
    let mut out = Vec::with_capacity(target_k);

    for step in 0..target_k {
        // 1. Pick argmax d2[i] among unselected candidates (deterministic lowest-index tie-break)
        let mut best_idx = usize::MAX;
        let mut best_d2 = -1.0f32;
        for i in 0..m {
            if !selected[i] && d2[i] > best_d2 {
                best_d2 = d2[i];
                best_idx = i;
            }
        }
        if best_idx == usize::MAX {
            break;
        }
        selected[best_idx] = true;
        let gain = best_d2.max(1e-12).ln();
        out.push((best_idx, gain));

        if step + 1 == target_k {
            break;
        }

        // If residual determinant collapsed (duplicate subspace), still allow remaining highest-d2 picks
        // cleanly without dividing by zero.
        if best_d2 <= 1e-12 {
            continue;
        }
        let inv_dj = 1.0f32 / best_d2.sqrt();
        let vj = vectors[best_idx];
        let qj = qualities[best_idx].max(1e-6);
        let row_off = step * m;

        // 2. Incremental Cholesky orthogonalization for all unselected candidates
        for i in 0..m {
            if selected[i] {
                continue;
            }
            let cos = dot_f32_f32_fast(vj, vectors[i]).clamp(-1.0, 1.0);
            let k_ji = (-(1.0 - cos) * inv_sigma_sq).exp();
            let l_ji = qj * qualities[i].max(1e-6) * k_ji;

            let mut dot_c = 0.0f32;
            for s in 0..step {
                let s_off = s * m;
                dot_c += unsafe {
                    *c_mat.get_unchecked(s_off + best_idx) * *c_mat.get_unchecked(s_off + i)
                };
            }
            let e_i = (l_ji - dot_c) * inv_dj;
            unsafe {
                *c_mat.get_unchecked_mut(row_off + i) = e_i;
            }
            let new_d2 = d2[i] - e_i * e_i;
            d2[i] = if new_d2 > 0.0 { new_d2 } else { 0.0 };
        }
    }

    out
}

/// Map relevance scores `r_i` to scale-invariant positive DPP qualities `exp(beta * (r_i - r_max))`.
///
/// Multiplying all `q_i` by constant `exp(-beta * r_max)` leaves the DPP MAP objective
/// `det(L_S)` strictly invariant while preventing `f32` overflow and avoiding artificial
/// min-max stretching of tight top-K cosine bands.
fn scores_to_qualities(scores: &[f32], beta: f32) -> Vec<f32> {
    if scores.is_empty() {
        return Vec::new();
    }
    let b = beta.clamp(0.0, 12.0);
    let mut r_max = f32::NEG_INFINITY;
    for &s in scores {
        if s.is_finite() && s > r_max {
            r_max = s;
        }
    }
    if !r_max.is_finite() {
        return vec![1.0; scores.len()];
    }
    scores
        .iter()
        .map(|&s| {
            let delta = if s.is_finite() {
                (s - r_max).clamp(-12.0, 0.0)
            } else {
                -12.0
            };
            (b * delta).exp().max(1e-5)
        })
        .collect()
}

/// Select `<= cfg.k` diverse / resonant / convex-hull candidates using one unified DPP kernel.
pub fn select_dpp_mode(
    vectors: &[&[f32]],
    scores: &[f32],
    cfg: &DppConfig,
) -> Vec<DppPicked> {
    let m = vectors.len();
    if m == 0 || cfg.k == 0 || scores.len() != m {
        return Vec::new();
    }
    let target_k = cfg.k.min(m);

    match cfg.mode {
        DppMode::SearchDiversify => {
            let qualities = scores_to_qualities(scores, cfg.beta);
            fast_greedy_cholesky_dpp(vectors, &qualities, target_k, cfg.sigma_sq)
                .into_iter()
                .map(|(index, dpp_gain)| DppPicked {
                    index,
                    role: DppRole::Diversified,
                    dpp_gain,
                })
                .collect()
        }

        DppMode::McpConvexHull => {
            // Maximize visual coverage (log-det volume) with very gentle quality bias so the
            // 16-tile contact sheet spans the convex hull of the candidate pool.
            let hull_beta = cfg.beta.min(0.35).max(0.0);
            let hull_sigma = cfg.sigma_sq.max(0.65);
            let qualities = scores_to_qualities(scores, hull_beta);
            fast_greedy_cholesky_dpp(vectors, &qualities, target_k, hull_sigma)
                .into_iter()
                .map(|(index, dpp_gain)| DppPicked {
                    index,
                    role: DppRole::ConvexHull,
                    dpp_gain,
                })
                .collect()
        }

        DppMode::WarburgResonance => {
            // Aby Warburg "Good Neighbor & Antithesis" edge resonance:
            // - Good Neighbors: resonant medium-high similarity band (peaked around cos ~ 0.68),
            //   suppressing trivial clones (cos > 0.93) while keeping diverse visual bridges.
            // - Antithesis: maximally contrasting / complementary counterpoint band.
            let anti_ratio = cfg.antithesis_ratio.clamp(0.0, 0.7);
            let k_anti = if target_k >= 2 && anti_ratio > 0.0 {
                ((target_k as f32) * anti_ratio).round().max(1.0) as usize
            } else {
                0
            }
            .min(target_k.saturating_sub(1));
            let k_good = target_k - k_anti;

            let good_qualities: Vec<f32> = scores
                .iter()
                .map(|&raw_c| {
                    let c = if raw_c.is_finite() {
                        raw_c.clamp(-1.0, 1.0)
                    } else {
                        0.0
                    };
                    // Bell curve centered on Warburg "good neighbor" resonance band (~0.68),
                    // softly damping trivial near-clones (> 0.93).
                    let dist = (c - 0.68) / 0.22;
                    let mut band = (-dist * dist).exp();
                    if c > 0.93 {
                        band *= 0.20;
                    }
                    (cfg.beta.clamp(0.5, 4.0) * band).exp()
                })
                .collect();

            let good_picks =
                fast_greedy_cholesky_dpp(vectors, &good_qualities, k_good, cfg.sigma_sq);
            let mut used = vec![false; m];
            let mut out = Vec::with_capacity(target_k);
            for (idx, gain) in good_picks {
                used[idx] = true;
                out.push(DppPicked {
                    index: idx,
                    role: DppRole::GoodNeighbor,
                    dpp_gain: gain,
                });
            }

            if k_anti > 0 {
                let mut rem_indices = Vec::with_capacity(m.saturating_sub(out.len()));
                let mut rem_vecs: Vec<&[f32]> = Vec::with_capacity(m.saturating_sub(out.len()));
                let mut anti_qualities = Vec::with_capacity(m.saturating_sub(out.len()));
                for i in 0..m {
                    if used[i] {
                        continue;
                    }
                    let c = if scores[i].is_finite() {
                        scores[i].clamp(-1.0, 1.0)
                    } else {
                        0.0
                    };
                    // Antithesis rewards semantic counterpoint (lower / opposing cosine)
                    let contrast = ((1.0 - c) * 0.5).clamp(0.0, 1.0);
                    rem_indices.push(i);
                    rem_vecs.push(vectors[i]);
                    anti_qualities.push((cfg.beta.clamp(0.5, 3.0) * contrast).exp());
                }
                let anti_picks = fast_greedy_cholesky_dpp(
                    &rem_vecs,
                    &anti_qualities,
                    k_anti,
                    cfg.sigma_sq.max(0.6),
                );
                for (local_i, gain) in anti_picks {
                    out.push(DppPicked {
                        index: rem_indices[local_i],
                        role: DppRole::Antithesis,
                        dpp_gain: gain,
                    });
                }
            }
            out
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vec_rabitq::normalize_f32;
    use std::time::Instant;

    fn make_unit(dim: usize, seed: u64) -> Vec<f32> {
        let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(7);
        let mut v = Vec::with_capacity(dim);
        for _ in 0..dim {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            let f = ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
            v.push(f * 2.0 - 1.0);
        }
        let mut out = vec![0.0f32; dim];
        normalize_f32(&v, &mut out);
        out
    }

    #[test]
    fn dpp_breaks_burst_monopoly_and_returns_requested_count() {
        let dim = 256usize;
        // 5 distinct visual scenes; scene 0 has a 30-photo burst with highest raw scores (0.95..0.92),
        // scenes 1..4 have slightly lower scores (0.88..0.82).
        let scenes: Vec<Vec<f32>> = (0..5).map(|i| make_unit(dim, 100 + i)).collect();
        let mut vecs: Vec<Vec<f32>> = Vec::new();
        let mut scores: Vec<f32> = Vec::new();
        let mut scene_id: Vec<usize> = Vec::new();

        // 30 near-identical burst photos of scene 0
        for b in 0..30usize {
            let noise = make_unit(dim, 1000 + b as u64);
            let raw: Vec<f32> = scenes[0]
                .iter()
                .zip(noise.iter())
                .map(|(&a, &n)| a + 0.03 * n)
                .collect();
            let mut u = vec![0.0f32; dim];
            normalize_f32(&raw, &mut u);
            vecs.push(u);
            scores.push(0.95 - (b as f32) * 0.001);
            scene_id.push(0);
        }
        // 4 other scenes (5 items each)
        for s in 1..5usize {
            for j in 0..5usize {
                let noise = make_unit(dim, 2000 + (s * 10 + j) as u64);
                let raw: Vec<f32> = scenes[s]
                    .iter()
                    .zip(noise.iter())
                    .map(|(&a, &n)| a + 0.05 * n)
                    .collect();
                let mut u = vec![0.0f32; dim];
                normalize_f32(&raw, &mut u);
                vecs.push(u);
                scores.push(0.88 - (s as f32) * 0.01 - (j as f32) * 0.002);
                scene_id.push(s);
            }
        }

        let refs: Vec<&[f32]> = vecs.iter().map(Vec::as_slice).collect();
        // Raw top-5 would be 100% scene 0 (burst monopoly)
        let picks = select_dpp_mode(
            &refs,
            &scores,
            &DppConfig {
                mode: DppMode::SearchDiversify,
                k: 5,
                beta: 1.5,
                sigma_sq: 0.5,
                antithesis_ratio: 0.3,
            },
        );
        let distinct_scenes: std::collections::HashSet<usize> =
            picks.iter().map(|p| scene_id[p.index]).collect();
        assert_eq!(
            distinct_scenes.len(),
            5,
            "DPP must break burst monopoly and cover all 5 scenes in top-5, got {distinct_scenes:?}"
        );

        // Warburg Good Neighbor + Antithesis mode returns both roles
        let warburg = select_dpp_mode(
            &refs,
            &scores,
            &DppConfig {
                mode: DppMode::WarburgResonance,
                k: 10,
                beta: 1.5,
                sigma_sq: 0.5,
                antithesis_ratio: 0.3,
            },
        );
        assert_eq!(warburg.len(), 10);
        assert!(warburg.iter().any(|p| p.role == DppRole::GoodNeighbor));
        assert!(warburg.iter().any(|p| p.role == DppRole::Antithesis));

        // MCP 16-tile convex hull mode covers all 5 scenes
        let hull = select_dpp_mode(
            &refs,
            &scores,
            &DppConfig {
                mode: DppMode::McpConvexHull,
                k: 16,
                beta: 0.25,
                sigma_sq: 0.8,
                antithesis_ratio: 0.0,
            },
        );
        assert_eq!(hull.len(), 16);
        assert!(hull.iter().all(|p| p.role == DppRole::ConvexHull));
        let hull_scenes: std::collections::HashSet<usize> =
            hull.iter().map(|p| scene_id[p.index]).collect();
        assert_eq!(hull_scenes.len(), 5);

        // Latency sanity check on M=200, K=48 (768d)
        let bench_vecs: Vec<Vec<f32>> = (0..200).map(|i| make_unit(768, 5000 + i)).collect();
        let bench_refs: Vec<&[f32]> = bench_vecs.iter().map(Vec::as_slice).collect();
        let bench_scores: Vec<f32> = (0..200).map(|i| 1.0 - (i as f32) * 0.002).collect();
        let t0 = Instant::now();
        let res = select_dpp_mode(
            &bench_refs,
            &bench_scores,
            &DppConfig {
                mode: DppMode::SearchDiversify,
                k: 48,
                ..Default::default()
            },
        );
        let dt_ms = t0.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(res.len(), 48);
        eprintln!("DPP latency: {dt_ms:.3} ms");
    }
}
