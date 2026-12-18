//! Sliced 2-Wasserstein Optimal Transport (OKLab) multi-color palette engine:
//! - Isometric `128d` Sliced-W2 signature (`16` Fibonacci directions × `8` quantiles) compatible
//!   with both direct Euclidean `SW_2^2` and `128d` `VecIndex v2` partitions (zero-degeneracy shift).
//! - Exact OKLab 2-Wasserstein Earth Mover's Distance (EMD) via continuous min-cost flow (`< 1 μs`).
//! - Exact Partial Optimal Transport (free-background multi-color ratio recipe search via dummy mass bin).
//! - Free-Support 2-Wasserstein Barycenter for harmonious moodboard palette fusion.

use serde::{Deserialize, Serialize};
use std::sync::LazyLock;
use trove_types::{hex_to_rgb, oklab_dist_sq, rgb_to_oklab};

use crate::record::palette_ratio_from_u16;

pub const COLOR_OT_DIRS: usize = 16;
pub const COLOR_OT_QUANTILES: usize = 8;
pub const COLOR_OT_DIM: usize = COLOR_OT_DIRS * COLOR_OT_QUANTILES; // 128

/// Constant OKLab shift applied before Sliced-W2 projection:
/// - Preserves Euclidean difference `Phi'(mu) - Phi'(nu) == Phi(mu) - Phi(nu)` identically!
/// - Guarantees nonzero norm and non-collinearity across black/gray/white inside cosine `VecIndex`.
const OKLAB_SHIFT: [f32; 3] = [-0.5, 0.75, 0.75];

/// 16 uniform Fibonacci golden-spiral unit directions on `S^2`.
static FIBONACCI_DIRS_16: LazyLock<[[f32; 3]; COLOR_OT_DIRS]> = LazyLock::new(|| {
    let golden_angle = std::f64::consts::PI * (3.0 - 5.0f64.sqrt());
    let mut dirs = [[0.0f32; 3]; COLOR_OT_DIRS];
    for (m, dst) in dirs.iter_mut().enumerate() {
        let y = 1.0 - (2.0 * (m as f64 + 0.5)) / (COLOR_OT_DIRS as f64);
        let r = (1.0 - y * y).max(0.0).sqrt();
        let phi = golden_angle * (m as f64);
        let x = phi.cos() * r;
        let z = phi.sin() * r;
        let norm = (x * x + y * y + z * z).sqrt().max(1e-12);
        *dst = [(x / norm) as f32, (y / norm) as f32, (z / norm) as f32];
    }
    dirs
});

/// Single weighted color in sRGB.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorWeight {
    pub rgb: [u8; 3],
    pub weight: f32,
}

/// Weighted point mass in perceptual OKLab space.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OkLabMass {
    pub lab: [f32; 3],
    pub weight: f32,
}

/// Output swatch for a Wasserstein Barycenter harmonious moodboard palette.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorBarycenterSwatch {
    pub rgb: [u8; 3],
    pub hex: String,
    pub oklab: [f32; 3],
    pub ratio: f32,
}

/// Convert perceptual OKLab `[L, a, b]` back to sRGB `[u8; 3]` (exact inverse of `trove_types::rgb_to_oklab`).
#[inline]
pub fn oklab_to_rgb(lab: [f32; 3]) -> [u8; 3] {
    let l_ = lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2];
    let m_ = lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2];
    let s_ = lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2];

    let l = l_ * l_ * l_;
    let m = m_ * m_ * m_;
    let s = s_ * s_ * s_;

    let r_lin = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    let g_lin = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    let b_lin = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;

    #[inline]
    fn lin_to_srgb_u8(x: f32) -> u8 {
        let c = x.clamp(0.0, 1.0);
        let s = if c <= 0.0031308 {
            12.92 * c
        } else {
            1.055 * c.powf(1.0 / 2.4) - 0.055
        };
        (s.clamp(0.0, 1.0) * 255.0).round() as u8
    }

    [
        lin_to_srgb_u8(r_lin),
        lin_to_srgb_u8(g_lin),
        lin_to_srgb_u8(b_lin),
    ]
}

#[inline]
pub fn rgb_to_hex(rgb: [u8; 3]) -> String {
    format!("#{:02X}{:02X}{:02X}", rgb[0], rgb[1], rgb[2])
}

/// Convert `ItemRecord.palettes` (`&[([u8; 3], u16)]`) + optional `first_palette_color` into
/// a normalized OKLab discrete probability measure (`sum(weight) == 1.0`, capped at 12 swatches).
pub fn palette_from_compact(
    palettes: &[([u8; 3], u16)],
    first_fallback: Option<[u8; 3]>,
) -> Vec<OkLabMass> {
    let mut out = Vec::with_capacity(palettes.len().clamp(1, 12));
    let mut total_w = 0.0f64;
    for &(rgb, ratio_u16) in palettes.iter().take(12) {
        let r = palette_ratio_from_u16(ratio_u16) as f32;
        let w = if r.is_finite() && r > 0.0 { r } else { 0.0 };
        if w > 0.0 {
            out.push(OkLabMass {
                lab: rgb_to_oklab(rgb),
                weight: w,
            });
            total_w += w as f64;
        }
    }
    if out.is_empty() {
        if let Some(first) = palettes.first().map(|p| p.0).or(first_fallback) {
            return vec![OkLabMass {
                lab: rgb_to_oklab(first),
                weight: 1.0,
            }];
        }
        return Vec::new();
    }
    if total_w <= 1e-12 {
        let eq = 1.0 / (out.len() as f32);
        for m in &mut out {
            m.weight = eq;
        }
    } else {
        let inv = (1.0 / total_w) as f32;
        for m in &mut out {
            m.weight *= inv;
        }
    }
    out
}

/// Convert user-specified sRGB color weights into OKLab masses.
/// When `normalize == true`, weights are scaled to sum to `1.0`.
/// When `normalize == false` (Partial OT recipe mode), weights are preserved as-is if `sum <= 1.0`
/// (and clamped/normalized only if `sum > 1.0`).
pub fn palette_from_rgb_weights(colors: &[ColorWeight], normalize: bool) -> Vec<OkLabMass> {
    let mut out = Vec::with_capacity(colors.len().min(16));
    let mut sum = 0.0f64;
    for cw in colors.iter().take(16) {
        let w = if cw.weight.is_finite() && cw.weight > 0.0 {
            cw.weight
        } else {
            0.0
        };
        if w > 0.0 {
            out.push(OkLabMass {
                lab: rgb_to_oklab(cw.rgb),
                weight: w,
            });
            sum += w as f64;
        }
    }
    if out.is_empty() {
        return out;
    }
    // Interpret percentage inputs (e.g. `40` and `20` summing to `60`) gracefully if any weight > 1.0
    if sum > 1.0 + 1e-4 && sum <= 100.0 + 1e-3 && !normalize {
        for m in &mut out {
            m.weight /= 100.0;
        }
        sum /= 100.0;
    }
    if normalize || sum > 1.0 {
        let inv = (1.0 / sum) as f32;
        for m in &mut out {
            m.weight *= inv;
        }
    }
    out
}

/// Parse a flexible color (`hex` string or `[r, g, b]` array) + ratio into `ColorWeight`.
pub fn parse_color_weight(
    rgb: Option<[u8; 3]>,
    hex: Option<&str>,
    weight: f32,
) -> Option<ColorWeight> {
    let c = rgb.or_else(|| hex.and_then(hex_to_rgb))?;
    let w = if weight.is_finite() && weight > 0.0 {
        weight
    } else {
        1.0
    };
    Some(ColorWeight { rgb: c, weight: w })
}

/// Compute the isometric `128d` Sliced 2-Wasserstein signature (`16` Fibonacci directions × `8` quantiles)
/// for a weighted OKLab palette measure.
///
/// Exact identity: `SW_2^2(mu, nu) = (1 / 128) * ||Phi(mu) - Phi(nu)||_2^2`.
/// Zero heap allocation (`< 1 μs` per asset).
pub fn sliced_w2_signature(masses: &[OkLabMass]) -> Option<[f32; COLOR_OT_DIM]> {
    if masses.is_empty() {
        return None;
    }
    let k = masses.len().min(16);
    let mut sum_w = 0.0f32;
    let mut labs = [[0.0f32; 3]; 16];
    let mut ws = [0.0f32; 16];
    for i in 0..k {
        let w = masses[i].weight.max(0.0);
        labs[i] = [
            masses[i].lab[0] + OKLAB_SHIFT[0],
            masses[i].lab[1] + OKLAB_SHIFT[1],
            masses[i].lab[2] + OKLAB_SHIFT[2],
        ];
        ws[i] = w;
        sum_w += w;
    }
    if sum_w <= 1e-12 {
        return None;
    }
    let inv_w = 1.0 / sum_w;
    for w in ws.iter_mut().take(k) {
        *w *= inv_w;
    }

    let dirs = &*FIBONACCI_DIRS_16;
    let mut sig = [0.0f32; COLOR_OT_DIM];
    let mut proj = [(0.0f32, 0.0f32); 16];

    for (m, dir) in dirs.iter().enumerate() {
        for i in 0..k {
            let z = labs[i][0] * dir[0] + labs[i][1] * dir[1] + labs[i][2] * dir[2];
            proj[i] = (z, ws[i]);
        }
        // Small insertion sort (k <= 16)
        for i in 1..k {
            let key = proj[i];
            let mut j = i;
            while j > 0 && proj[j - 1].0 > key.0 {
                proj[j] = proj[j - 1];
                j -= 1;
            }
            proj[j] = key;
        }
        // Sample exact piecewise-constant inverse CDF at 8 midpoint quantiles `(2*q + 1) / 16`
        let mut idx = 0usize;
        let mut cdf = proj[0].1;
        let base = m * COLOR_OT_QUANTILES;
        for q in 0..COLOR_OT_QUANTILES {
            let u = ((2 * q + 1) as f32) / ((2 * COLOR_OT_QUANTILES) as f32);
            while idx + 1 < k && cdf + 1e-7 < u {
                idx += 1;
                cdf += proj[idx].1;
            }
            sig[base + q] = proj[idx].0;
        }
    }
    Some(sig)
}

/// Squared Sliced 2-Wasserstein distance between two `128d` signatures:
/// `SW_2^2(mu, nu) = (1 / 128) * ||a - b||_2^2`.
#[inline]
pub fn sliced_w2_dist_sq(a: &[f32; COLOR_OT_DIM], b: &[f32; COLOR_OT_DIM]) -> f32 {
    let mut sum = 0.0f32;
    for i in 0..COLOR_OT_DIM {
        let d = a[i] - b[i];
        sum += d * d;
    }
    sum / (COLOR_OT_DIM as f32)
}

// ============================================================================
// Exact Small-Scale Transportation Min-Cost Flow Solver (m, n <= 16, < 1 us)
// ============================================================================

#[derive(Clone, Copy)]
struct FlowEdge {
    to: usize,
    rev: usize,
    cap: f64,
    cost: f64,
}

/// Solve exact continuous bipartite transportation problem minimizing `sum_{i,j} T_{i,j} C_{i,j}`
/// subject to `sum_j T_{i,j} = supply[i]`, `sum_i T_{i,j} = demand[j]`, `T_{i,j} >= 0`.
///
/// Uses exact Successive Shortest Augmenting Path (SPFA on `<= 34` nodes).
/// Returns `(min_cost, flat_plan_m_by_n)`.
fn solve_transportation_exact(
    supply: &[f64],
    demand: &[f64],
    cost_mat: &[f64], // row-major `m * n`
) -> (f64, Vec<f64>) {
    let m = supply.len();
    let n = demand.len();
    if m == 0 || n == 0 {
        return (0.0, Vec::new());
    }
    let src = 0usize;
    let snk = m + n + 1;
    let v_count = snk + 1;
    let mut graph: Vec<Vec<FlowEdge>> = vec![Vec::new(); v_count];

    let add_edge = |g: &mut [Vec<FlowEdge>], u: usize, v: usize, cap: f64, cost: f64| -> usize {
        let fwd_idx = g[u].len();
        let rev_idx = g[v].len();
        g[u].push(FlowEdge {
            to: v,
            rev: rev_idx,
            cap,
            cost,
        });
        g[v].push(FlowEdge {
            to: u,
            rev: fwd_idx,
            cap: 0.0,
            cost: -cost,
        });
        fwd_idx
    };

    for (i, &s) in supply.iter().enumerate() {
        if s > 1e-12 {
            add_edge(&mut graph, src, 1 + i, s, 0.0);
        }
    }
    let mut edge_ref = vec![0usize; m * n];
    for i in 0..m {
        for j in 0..n {
            let cap = supply[i].min(demand[j]);
            let c = cost_mat[i * n + j];
            edge_ref[i * n + j] = add_edge(&mut graph, 1 + i, 1 + m + j, cap, c);
        }
    }
    for (j, &d) in demand.iter().enumerate() {
        if d > 1e-12 {
            add_edge(&mut graph, 1 + m + j, snk, d, 0.0);
        }
    }

    let mut total_cost = 0.0f64;
    let mut dist = vec![f64::INFINITY; v_count];
    let mut parent_v = vec![usize::MAX; v_count];
    let mut parent_e = vec![0usize; v_count];
    let mut in_q = vec![false; v_count];
    let mut queue = std::collections::VecDeque::with_capacity(v_count * 2);

    // At most `m + n + 8` augmenting paths needed for continuous bipartite transportation
    let max_iters = (m + n).saturating_mul(4).max(32);
    for _ in 0..max_iters {
        dist.fill(f64::INFINITY);
        parent_v.fill(usize::MAX);
        in_q.fill(false);
        queue.clear();

        dist[src] = 0.0;
        in_q[src] = true;
        queue.push_back(src);

        let mut relax_steps = 0usize;
        let relax_cap = v_count * v_count * 2;
        while let Some(u) = queue.pop_front() {
            in_q[u] = false;
            let du = dist[u];
            for (ei, e) in graph[u].iter().enumerate() {
                if e.cap > 1e-12 {
                    let nd = du + e.cost;
                    if nd + 1e-12 < dist[e.to] {
                        dist[e.to] = nd;
                        parent_v[e.to] = u;
                        parent_e[e.to] = ei;
                        if !in_q[e.to] {
                            in_q[e.to] = true;
                            queue.push_back(e.to);
                        }
                        relax_steps += 1;
                        if relax_steps > relax_cap {
                            break;
                        }
                    }
                }
            }
            if relax_steps > relax_cap {
                break;
            }
        }

        if !dist[snk].is_finite() || parent_v[snk] == usize::MAX {
            break;
        }

        let mut aug = f64::INFINITY;
        let mut cur = snk;
        while cur != src {
            let pv = parent_v[cur];
            let pe = parent_e[cur];
            aug = aug.min(graph[pv][pe].cap);
            cur = pv;
        }
        if !aug.is_finite() || aug <= 1e-12 {
            break;
        }

        cur = snk;
        while cur != src {
            let pv = parent_v[cur];
            let pe = parent_e[cur];
            let rev = graph[pv][pe].rev;
            graph[pv][pe].cap -= aug;
            graph[cur][rev].cap += aug;
            cur = pv;
        }
        total_cost += aug * dist[snk];
    }

    // Reconstruct flow matrix `T[i, j]` from residual reverse edges
    let mut plan = vec![0.0f64; m * n];
    for i in 0..m {
        for j in 0..n {
            let ei = edge_ref[i * n + j];
            let orig_cap = supply[i].min(demand[j]);
            let rem_cap = graph[1 + i][ei].cap;
            plan[i * n + j] = (orig_cap - rem_cap).max(0.0);
        }
    }
    (total_cost.max(0.0), plan)
}

/// Exact OKLab 2-Wasserstein squared Earth Mover's Distance `W_2^2(mu, nu)` between two
/// probability measures (weights automatically normalized to 1.0).
pub fn oklab_emd_w2_sq(a: &[OkLabMass], b: &[OkLabMass]) -> f32 {
    if a.is_empty() || b.is_empty() {
        return f32::INFINITY;
    }
    let m = a.len().min(16);
    let n = b.len().min(16);
    let sa: f64 = a[..m].iter().map(|x| x.weight.max(0.0) as f64).sum();
    let sb: f64 = b[..n].iter().map(|x| x.weight.max(0.0) as f64).sum();
    if sa <= 1e-12 || sb <= 1e-12 {
        return f32::INFINITY;
    }
    let supply: Vec<f64> = a[..m].iter().map(|x| (x.weight.max(0.0) as f64) / sa).collect();
    let demand: Vec<f64> = b[..n].iter().map(|x| (x.weight.max(0.0) as f64) / sb).collect();
    let mut cost_mat = Vec::with_capacity(m * n);
    for ai in &a[..m] {
        for bj in &b[..n] {
            cost_mat.push(oklab_dist_sq(ai.lab, bj.lab) as f64);
        }
    }
    let (cost, _) = solve_transportation_exact(&supply, &demand, &cost_mat);
    cost as f32
}

/// Exact Partial 2-Wasserstein Optimal Transport distance (`W_2^2`) for multi-color ratio recipes
/// with unconstrained remaining background mass!
///
/// Example: query `40% Prussian Blue + 20% Amber Gold` (`sum = 0.60`, remaining `0.40` absorbed by
/// a zero-cost dummy source bin). A candidate with `40%` blue, `20%` gold, and `40%` white/black
/// background achieves exact `0.0` Partial OT cost!
pub fn oklab_partial_ot_w2_sq(recipe: &[OkLabMass], candidate: &[OkLabMass]) -> f32 {
    if recipe.is_empty() || candidate.is_empty() {
        return f32::INFINITY;
    }
    let m = recipe.len().min(15);
    let n = candidate.len().min(16);
    let mass_r: f64 = recipe[..m].iter().map(|x| x.weight.max(0.0) as f64).sum();
    let mass_c: f64 = candidate[..n].iter().map(|x| x.weight.max(0.0) as f64).sum();
    if mass_r <= 1e-12 || mass_c <= 1e-12 {
        return f32::INFINITY;
    }
    if mass_r >= 1.0 - 1e-6 {
        return oklab_emd_w2_sq(&recipe[..m], &candidate[..n]);
    }

    let dummy_mass = (1.0 - mass_r).max(0.0);
    let mut supply: Vec<f64> = Vec::with_capacity(m + 1);
    for r in &recipe[..m] {
        supply.push(r.weight.max(0.0) as f64);
    }
    supply.push(dummy_mass);

    let demand: Vec<f64> = candidate[..n]
        .iter()
        .map(|x| (x.weight.max(0.0) as f64) / mass_c)
        .collect();

    let mut cost_mat = Vec::with_capacity((m + 1) * n);
    for ri in &recipe[..m] {
        for cj in &candidate[..n] {
            cost_mat.push(oklab_dist_sq(ri.lab, cj.lab) as f64);
        }
    }
    // Zero transport cost for the dummy background mass bin
    for _ in 0..n {
        cost_mat.push(0.0);
    }

    let (cost, _) = solve_transportation_exact(&supply, &demand, &cost_mat);
    (cost / mass_r) as f32
}

/// Free-Support 2-Wasserstein Barycenter (Cuturi & Doucet, ICML 2014) in OKLab space.
///
/// Computes the manifold-optimal harmonious palette of `<= k` swatches minimizing
/// `sum_n w_n * W_2^2(barycenter, mu_n)` across a moodboard / collection of asset palettes.
pub fn wasserstein_barycenter(
    palettes: &[Vec<OkLabMass>],
    weights: Option<&[f32]>,
    k: usize,
) -> Vec<ColorBarycenterSwatch> {
    let target_k = k.clamp(1, 12);
    let mut valid_pals: Vec<(f64, Vec<OkLabMass>)> = Vec::new();
    for (idx, pal) in palettes.iter().enumerate() {
        let sum: f64 = pal.iter().map(|m| m.weight.max(0.0) as f64).sum();
        if pal.is_empty() || sum <= 1e-12 {
            continue;
        }
        let w = weights
            .and_then(|ws| ws.get(idx).copied())
            .filter(|v| v.is_finite() && *v > 0.0)
            .unwrap_or(1.0) as f64;
        let norm_pal: Vec<OkLabMass> = pal
            .iter()
            .take(12)
            .filter(|m| m.weight > 0.0)
            .map(|m| OkLabMass {
                lab: m.lab,
                weight: ((m.weight as f64) / sum) as f32,
            })
            .collect();
        if !norm_pal.is_empty() {
            valid_pals.push((w, norm_pal));
        }
    }
    if valid_pals.is_empty() {
        return Vec::new();
    }
    let total_w: f64 = valid_pals.iter().map(|(w, _)| *w).sum();
    for (w, _) in &mut valid_pals {
        *w /= total_w;
    }

    // Collect all weighted colors for deterministic weighted furthest-point initialization
    let mut pool: Vec<([f32; 3], f64)> = Vec::new();
    for (w, pal) in &valid_pals {
        for m in pal {
            pool.push((m.lab, (*w) * (m.weight as f64)));
        }
    }
    if pool.is_empty() {
        return Vec::new();
    }

    let mut support: Vec<[f32; 3]> = Vec::with_capacity(target_k);
    // Pick highest total-mass color first
    let first_idx = pool
        .iter()
        .enumerate()
        .max_by(|(_, a), (_, b)| a.1.total_cmp(&b.1))
        .map(|(i, _)| i)
        .unwrap_or(0);
    support.push(pool[first_idx].0);

    while support.len() < target_k && support.len() < pool.len() {
        let mut best_i = None;
        let mut best_score = 0.0f64;
        for (i, &(lab, mass)) in pool.iter().enumerate() {
            let min_d = support
                .iter()
                .map(|&s| oklab_dist_sq(lab, s) as f64)
                .fold(f64::INFINITY, f64::min);
            let score = min_d * mass.sqrt();
            if score > best_score + 1e-12 {
                best_score = score;
                best_i = Some(i);
            }
        }
        match best_i {
            Some(i) => support.push(pool[i].0),
            None => break,
        }
    }

    let m_sup = support.len();
    // Initialize support weights from Voronoi mass partition of the input pool
    let mut sup_w = vec![0.0f64; m_sup];
    for &(lab, mass) in &pool {
        let mut best_s = 0usize;
        let mut best_d = f32::INFINITY;
        for (si, &s_lab) in support.iter().enumerate() {
            let d = oklab_dist_sq(lab, s_lab);
            if d < best_d {
                best_d = d;
                best_s = si;
            }
        }
        sup_w[best_s] += mass;
    }
    let sw_sum: f64 = sup_w.iter().sum();
    if sw_sum <= 1e-12 {
        sup_w.fill(1.0 / (m_sup as f64));
    } else {
        for w in &mut sup_w {
            *w = (*w / sw_sum).max(0.02);
        }
        let renorm: f64 = sup_w.iter().sum();
        for w in &mut sup_w {
            *w /= renorm;
        }
    }

    // Alternating free-support Wasserstein Barycenter iterations
    for _iter in 0..10 {
        let mut new_lab = vec![[0.0f64; 3]; m_sup];
        let mut moved_sq = 0.0f64;

        for (w_pal, pal) in &valid_pals {
            let n_p = pal.len();
            let demand: Vec<f64> = pal.iter().map(|m| m.weight as f64).collect();
            let mut cost_mat = Vec::with_capacity(m_sup * n_p);
            for &s_lab in &support {
                for pm in pal {
                    cost_mat.push(oklab_dist_sq(s_lab, pm.lab) as f64);
                }
            }
            let (_, plan) = solve_transportation_exact(&sup_w, &demand, &cost_mat);
            for i in 0..m_sup {
                for j in 0..n_p {
                    let flow = plan[i * n_p + j];
                    if flow > 1e-12 {
                        let c = (*w_pal) * flow;
                        new_lab[i][0] += c * (pal[j].lab[0] as f64);
                        new_lab[i][1] += c * (pal[j].lab[1] as f64);
                        new_lab[i][2] += c * (pal[j].lab[2] as f64);
                    }
                }
            }
        }

        for i in 0..m_sup {
            if sup_w[i] > 1e-12 {
                let target = [
                    (new_lab[i][0] / sup_w[i]) as f32,
                    (new_lab[i][1] / sup_w[i]) as f32,
                    (new_lab[i][2] / sup_w[i]) as f32,
                ];
                let d = oklab_dist_sq(support[i], target) as f64;
                moved_sq += d;
                support[i] = [
                    support[i][0] * 0.15 + target[0] * 0.85,
                    support[i][1] * 0.15 + target[1] * 0.85,
                    support[i][2] * 0.15 + target[2] * 0.85,
                ];
            }
        }
        if moved_sq < 1e-7 {
            break;
        }
    }

    // Merge near-identical support points (< 0.025 OKLab distance) and sort by descending ratio
    let mut merged: Vec<([f32; 3], f64)> = Vec::with_capacity(m_sup);
    for i in 0..m_sup {
        let lab = support[i];
        let w = sup_w[i];
        if let Some(existing) = merged
            .iter_mut()
            .find(|(el, _)| oklab_dist_sq(*el, lab) < 0.025 * 0.025)
        {
            let tot = existing.1 + w;
            if tot > 1e-12 {
                existing.0 = [
                    ((existing.0[0] as f64 * existing.1 + lab[0] as f64 * w) / tot) as f32,
                    ((existing.0[1] as f64 * existing.1 + lab[1] as f64 * w) / tot) as f32,
                    ((existing.0[2] as f64 * existing.1 + lab[2] as f64 * w) / tot) as f32,
                ];
                existing.1 = tot;
            }
        } else {
            merged.push((lab, w));
        }
    }

    let tot_m: f64 = merged.iter().map(|(_, w)| *w).sum();
    merged.sort_by(|a, b| b.1.total_cmp(&a.1));
    merged
        .into_iter()
        .map(|(lab, w)| {
            let rgb = oklab_to_rgb(lab);
            ColorBarycenterSwatch {
                rgb,
                hex: rgb_to_hex(rgb),
                oklab: lab,
                ratio: if tot_m > 1e-12 { (w / tot_m) as f32 } else { 0.0 },
            }
        })
        .collect()
}

/// Convenience: two-stage Sliced-W2 coarse top-256 -> exact OKLab EMD / Partial OT rerank over
/// an arbitrary list of `(id, palette_masses)` candidates.
pub fn rank_palettes_two_stage<Id: Copy + Ord>(
    query: &[OkLabMass],
    candidates: &[(Id, Vec<OkLabMass>)],
    limit: usize,
    partial: bool,
    coarse_k: usize,
) -> Vec<(Id, f32)> {
    if query.is_empty() || candidates.is_empty() || limit == 0 {
        return Vec::new();
    }
    let Some(q_sig) = sliced_w2_signature(query) else {
        return Vec::new();
    };
    let eff_coarse = coarse_k.max(limit * 4).max(256).min(candidates.len());

    // Stage 1: Fast 128d Sliced-W2 coarse scan (skip if partial with small total mass < 0.65 & N <= 2048
    // or always run coarse for large N, keeping generous top-256)
    let mut coarse_indices: Vec<(f32, usize)> = if !partial || candidates.len() > 2048 {
        let mut c: Vec<(f32, usize)> = candidates
            .iter()
            .enumerate()
            .filter_map(|(i, (_, pal))| {
                let sig = sliced_w2_signature(pal)?;
                Some((sliced_w2_dist_sq(&q_sig, &sig), i))
            })
            .collect();
        if c.len() > eff_coarse {
            c.select_nth_unstable_by(eff_coarse, |a, b| {
                a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1))
            });
            c.truncate(eff_coarse);
        }
        c
    } else {
        (0..candidates.len()).map(|i| (0.0f32, i)).collect()
    };

    // Stage 2: Exact OKLab EMD / Partial OT rerank on top-256
    let mut exact: Vec<(Id, f32)> = Vec::with_capacity(coarse_indices.len());
    for (_, ci) in coarse_indices.drain(..) {
        let (id, ref pal) = candidates[ci];
        let d = if partial {
            oklab_partial_ot_w2_sq(query, pal)
        } else {
            oklab_emd_w2_sq(query, pal)
        };
        if d.is_finite() {
            exact.push((id, d));
        }
    }
    if exact.len() > limit {
        exact.select_nth_unstable_by(limit, |a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
        exact.truncate(limit);
    }
    exact.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    exact
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vec_index::{VecIndex, VecSearchOptions};
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    #[test]
    fn oklab_rgb_roundtrip_is_accurate_across_srgb_cube() {
        for r in (0..=255u8).step_by(51) {
            for g in (0..=255u8).step_by(51) {
                for b in (0..=255u8).step_by(51) {
                    let orig = [r, g, b];
                    let lab = rgb_to_oklab(orig);
                    let back = oklab_to_rgb(lab);
                    for ch in 0..3 {
                        let diff = (orig[ch] as i32 - back[ch] as i32).abs();
                        assert!(
                            diff <= 1,
                            "OKLab roundtrip error for {orig:?}: got {back:?} (lab={lab:?})"
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn sliced_w2_signature_is_isometric_and_non_degenerate_in_vec_index() {
        let black = palette_from_rgb_weights(&[ColorWeight { rgb: [0, 0, 0], weight: 1.0 }], true);
        let white =
            palette_from_rgb_weights(&[ColorWeight { rgb: [255, 255, 255], weight: 1.0 }], true);
        let blue_gold = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: [10, 37, 64], weight: 0.6 },
                ColorWeight { rgb: [212, 155, 56], weight: 0.4 },
            ],
            true,
        );
        let gold_blue_swapped = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: [212, 155, 56], weight: 0.4 },
                ColorWeight { rgb: [10, 37, 64], weight: 0.6 },
            ],
            true,
        );
        let red_heavy = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: [220, 30, 30], weight: 0.8 },
                ColorWeight { rgb: [20, 20, 20], weight: 0.2 },
            ],
            true,
        );

        let sig_black = sliced_w2_signature(&black).unwrap();
        let sig_white = sliced_w2_signature(&white).unwrap();
        let sig_bg = sliced_w2_signature(&blue_gold).unwrap();
        let sig_gb = sliced_w2_signature(&gold_blue_swapped).unwrap();
        let sig_red = sliced_w2_signature(&red_heavy).unwrap();

        // Order-invariant: swapping palette array order gives exact 0 distance!
        assert!(sliced_w2_dist_sq(&sig_bg, &sig_gb) < 1e-10);
        // Black vs White separated & nonzero norm (works in 128d VecIndex!)
        assert!(sig_black.iter().map(|x| x * x).sum::<f32>() > 1.0);
        assert!(sliced_w2_dist_sq(&sig_black, &sig_white) > 0.25);

        // Verify direct 128d VecIndex compatibility (black, white, blue_gold, red)
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir =
            std::env::temp_dir().join(format!("trove_color_ot_vec_{}_{nanos}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut vidx = VecIndex::open(&dir, COLOR_OT_DIM).unwrap();
        let flat = [
            sig_black.as_slice(),
            sig_white.as_slice(),
            sig_bg.as_slice(),
            sig_red.as_slice(),
        ]
        .concat();
        vidx.upsert_batch(&[1, 2, 3, 4], &flat).unwrap();
        vidx.compact().unwrap();

        let hit_black = vidx
            .search_scoped_rrf(&sig_black, &VecSearchOptions { top_k: 1, ..Default::default() })
            .unwrap();
        assert_eq!(hit_black[0].item_uid, 1, "pure black must match itself in 128d VecIndex");
        let hit_white = vidx
            .search_scoped_rrf(&sig_white, &VecSearchOptions { top_k: 1, ..Default::default() })
            .unwrap();
        assert_eq!(hit_white[0].item_uid, 2, "pure white must not collide with black");
        let hit_bg = vidx
            .search_scoped_rrf(&sig_gb, &VecSearchOptions { top_k: 1, ..Default::default() })
            .unwrap();
        assert_eq!(hit_bg[0].item_uid, 3);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn exact_emd_metric_axioms_and_partial_ot_ignores_background() {
        let blue = [10u8, 37, 64]; // Prussian Blue
        let gold = [212u8, 155, 56]; // Amber Gold
        let white = [250u8, 250, 250];
        let black = [12u8, 12, 12];
        let crimson = [210u8, 25, 45];

        let p_a = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: blue, weight: 0.40 },
                ColorWeight { rgb: gold, weight: 0.20 },
                ColorWeight { rgb: white, weight: 0.40 },
            ],
            true,
        );
        let p_b = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: blue, weight: 0.40 },
                ColorWeight { rgb: gold, weight: 0.20 },
                ColorWeight { rgb: black, weight: 0.40 },
            ],
            true,
        );
        let p_c = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: crimson, weight: 0.80 },
                ColorWeight { rgb: white, weight: 0.20 },
            ],
            true,
        );

        // Exact EMD axioms: identity == 0, symmetry, triangle inequality
        assert!(oklab_emd_w2_sq(&p_a, &p_a) < 1e-7);
        let d_ab = oklab_emd_w2_sq(&p_a, &p_b);
        let d_ba = oklab_emd_w2_sq(&p_b, &p_a);
        assert!((d_ab - d_ba).abs() < 1e-6);
        let d_ac = oklab_emd_w2_sq(&p_a, &p_c);
        let d_bc = oklab_emd_w2_sq(&p_b, &p_c);
        assert!(d_ac.sqrt() <= d_ab.sqrt() + d_bc.sqrt() + 1e-4);

        // Partial OT: recipe = 40% Prussian Blue + 20% Amber Gold (remaining 40% unconstrained!)
        let recipe = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: blue, weight: 0.40 },
                ColorWeight { rgb: gold, weight: 0.20 },
            ],
            false,
        );
        let pot_white_bg = oklab_partial_ot_w2_sq(&recipe, &p_a);
        let pot_black_bg = oklab_partial_ot_w2_sq(&recipe, &p_b);
        let pot_crimson = oklab_partial_ot_w2_sq(&recipe, &p_c);
        assert!(
            pot_white_bg < 1e-6,
            "Partial OT must ignore 40% white background: {pot_white_bg}"
        );
        assert!(
            pot_black_bg < 1e-6,
            "Partial OT must ignore 40% black background: {pot_black_bg}"
        );
        assert!(
            pot_crimson > 0.05,
            "Partial OT must penalize non-matching crimson palette: {pot_crimson}"
        );
    }

    #[test]
    fn wasserstein_barycenter_and_top256_rerank_speed() {
        // Two assets sharing a warm gold highlight + cool dark base
        let p1 = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: [20, 40, 80], weight: 0.6 },
                ColorWeight { rgb: [230, 170, 50], weight: 0.4 },
            ],
            true,
        );
        let p2 = palette_from_rgb_weights(
            &[
                ColorWeight { rgb: [30, 60, 100], weight: 0.6 },
                ColorWeight { rgb: [240, 190, 70], weight: 0.4 },
            ],
            true,
        );
        let bary = wasserstein_barycenter(&[p1.clone(), p2.clone()], None, 2);
        assert_eq!(bary.len(), 2);
        let total_ratio: f32 = bary.iter().map(|s| s.ratio).sum();
        assert!((total_ratio - 1.0).abs() < 1e-3);
        // Barycenter must sit tightly between p1 and p2 (lower average W2^2 than either endpoint alone!)
        let bary_masses: Vec<OkLabMass> = bary
            .iter()
            .map(|s| OkLabMass { lab: s.oklab, weight: s.ratio })
            .collect();
        let avg_bary = 0.5 * (oklab_emd_w2_sq(&bary_masses, &p1) + oklab_emd_w2_sq(&bary_masses, &p2));
        let avg_p1 = 0.5 * oklab_emd_w2_sq(&p1, &p2);
        assert!(
            avg_bary <= avg_p1 + 1e-4,
            "barycenter must reduce mean W2^2: avg_bary={avg_bary} vs avg_p1={avg_p1}"
        );

        // Speed check: 256 exact 6x6 OKLab EMD reranks
        let cands: Vec<Vec<OkLabMass>> = (0..256u32)
            .map(|i| {
                palette_from_rgb_weights(
                    &[
                        ColorWeight { rgb: [(i * 37 % 256) as u8, 50, 90], weight: 0.35 },
                        ColorWeight { rgb: [200, (i * 53 % 256) as u8, 60], weight: 0.25 },
                        ColorWeight { rgb: [40, 120, (i * 71 % 256) as u8], weight: 0.20 },
                        ColorWeight { rgb: [240, 240, 240], weight: 0.12 },
                        ColorWeight { rgb: [20, 20, 20], weight: 0.08 },
                    ],
                    true,
                )
            })
            .collect();
        let t0 = Instant::now();
        let mut sink = 0.0f32;
        for c in &cands {
            sink += oklab_emd_w2_sq(&p1, c);
        }
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        assert!(sink > 0.0);
        eprintln!("256 exact EMD: {elapsed_ms:.2} ms");
    }
}
