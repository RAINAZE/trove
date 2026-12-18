//! Pure-Rust Shared Nearest Neighbor (SNN / Mutual-kNN) graph construction and
//! deterministic weighted Leiden community detection (`cluster_graph`) for `VecIndex v2`.
//!
//! Eliminates `O(F^2)` dense matrices and JSON float round-trips for 100k+ face/style clustering,
//! returning compact cluster & member records directly transmissible via `#77 trove_vec_transfer_binary`.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};

use crate::vec_index::VecCluster;

#[derive(Debug, Clone)]
pub struct ClusterGraphConfig {
    /// Sparse kNN degree per node (default `16`, clamped `2..=64`).
    pub knn_k: usize,
    /// Minimum cosine similarity for a candidate edge (default `0.55`).
    pub min_cosine: f32,
    /// Leiden modularity resolution parameter `gamma` (default `1.0`).
    pub resolution: f64,
    /// Maximum number of output clusters (default `512`).
    pub max_clusters: usize,
    /// Minimum members required to emit a cluster (default `2`).
    pub min_cluster_size: usize,
    /// Apply Shared Nearest Neighbor (SNN / Mutual-kNN Jaccard) hubness damping (default `true`).
    pub use_snn: bool,
}

impl Default for ClusterGraphConfig {
    fn default() -> Self {
        Self {
            knn_k: 16,
            min_cosine: 0.55,
            resolution: 1.0,
            max_clusters: 512,
            min_cluster_size: 2,
            use_snn: true,
        }
    }
}

/// Compact per-member cluster record matching `TroveVecBinaryHit` layout 1:1.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClusterGraphMember {
    pub item_uid: u64,
    /// `0` if unclustered/singleton, otherwise 1-based cluster ID (`1..=clusters.len()`).
    pub cluster_id: u32,
    /// `1` for cluster medoid (`centroid_uid`), `2..` for remaining members ordered by centrality (`0` if unclustered).
    pub rank_in_cluster: u32,
    /// Member average intra-cluster cosine similarity (`0.0` if unclustered).
    pub member_score: f32,
    /// Cluster-wide average pairwise cosine similarity (`0.0` if unclustered).
    pub cluster_avg_score: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClusterGraphResult {
    pub clusters: Vec<VecCluster>,
    pub unclustered_uids: Vec<u64>,
    pub members: Vec<ClusterGraphMember>,
}

/// Count common elements in two strictly ascending slices in `O(|a| + |b|)`.
#[inline]
fn sorted_intersect_count(a: &[usize], b: &[usize]) -> usize {
    let mut i = 0usize;
    let mut j = 0usize;
    let mut count = 0usize;
    while i < a.len() && j < b.len() {
        if a[i] == b[j] {
            count += 1;
            i += 1;
            j += 1;
        } else if a[i] < b[j] {
            i += 1;
        } else {
            j += 1;
        }
    }
    count
}

/// Build symmetric SNN / Mutual-kNN weighted undirected adjacency lists from directed top-k edges.
///
/// `knn_lists[u]` contains `(v, cosine)` sorted or unsorted with `v != u` and `cosine >= min_cosine`.
pub fn build_snn_graph(
    knn_lists: &[Vec<(usize, f32)>],
    min_cosine: f32,
    use_snn: bool,
) -> Vec<Vec<(usize, f64)>> {
    let n = knn_lists.len();
    if n == 0 {
        return Vec::new();
    }
    let mut sorted_nbrs: Vec<Vec<usize>> = Vec::with_capacity(n);
    for list in knn_lists {
        let mut s: Vec<usize> = list.iter().map(|&(v, _)| v).collect();
        s.sort_unstable();
        s.dedup();
        sorted_nbrs.push(s);
    }

    let mut edge_weights: HashMap<(usize, usize), f64> = HashMap::new();
    for (u, list) in knn_lists.iter().enumerate() {
        for &(v, cos) in list {
            if u == v || !cos.is_finite() || cos < min_cosine {
                continue;
            }
            let key = if u < v { (u, v) } else { (v, u) };
            let is_mutual = sorted_nbrs[v].binary_search(&u).is_ok();
            let w = if use_snn {
                let shared = sorted_intersect_count(&sorted_nbrs[u], &sorted_nbrs[v]);
                let union = sorted_nbrs[u].len() + sorted_nbrs[v].len() - shared;
                // Prune weak non-mutual hub bridges with zero shared neighbors
                if !is_mutual && shared == 0 && cos < (min_cosine + 0.12).min(0.95) {
                    continue;
                }
                let jacc = if union > 0 {
                    (shared as f64) / (union as f64)
                } else {
                    0.0
                };
                let mutual_mul = if is_mutual { 1.0 } else { 0.55 };
                (cos as f64) * mutual_mul * (0.4 + 0.6 * jacc)
            } else {
                cos as f64
            };
            if w > 0.0 {
                edge_weights
                    .entry(key)
                    .and_modify(|prev| {
                        if w > *prev {
                            *prev = w;
                        }
                    })
                    .or_insert(w);
            }
        }
    }

    let mut adj: Vec<Vec<(usize, f64)>> = vec![Vec::new(); n];
    let mut keys: Vec<((usize, usize), f64)> = edge_weights.into_iter().collect();
    keys.sort_unstable_by_key(|&(k, _)| k);
    for ((u, v), w) in keys {
        adj[u].push((v, w));
        adj[v].push((u, w));
    }
    adj
}

/// Deterministic weighted Leiden community detection (Local Moving + Connected Refinement + Aggregation).
///
/// Guarantees:
/// - 100% deterministic for identical `adj` ordering.
/// - Every returned community is internally connected (Leiden refinement invariant).
/// - Returns `comm[u]` in `0..num_comms` for each node `u in 0..adj.len()`.
pub fn run_leiden(adj: &[Vec<(usize, f64)>], resolution: f64) -> Vec<usize> {
    let n = adj.len();
    if n == 0 {
        return Vec::new();
    }
    let gamma = if resolution.is_finite() && resolution > 0.0 {
        resolution
    } else {
        1.0
    };

    // Level 0 graph (may have self-loops at higher aggregated levels)
    let mut cur_adj: Vec<Vec<(usize, f64)>> = adj.to_vec();
    let mut cur_self: Vec<f64> = vec![0.0; n];
    let mut orig_to_cur: Vec<usize> = (0..n).collect();

    for _level in 0..8 {
        let m_nodes = cur_adj.len();
        if m_nodes <= 1 {
            break;
        }
        let mut node_deg = vec![0.0f64; m_nodes];
        let mut two_m = 0.0f64;
        for u in 0..m_nodes {
            let mut d = cur_self[u];
            for &(_, w) in &cur_adj[u] {
                d += w;
            }
            node_deg[u] = d;
            two_m += d;
        }
        if two_m <= 1e-12 {
            break;
        }

        // Phase 1: Deterministic Fast Local Moving
        let mut comm: Vec<usize> = (0..m_nodes).collect();
        let mut comm_tot: Vec<f64> = node_deg.clone();
        let mut queue: VecDeque<usize> = (0..m_nodes).collect();
        let mut in_queue = vec![true; m_nodes];
        let mut any_moved = false;
        let max_pops = (m_nodes.saturating_mul(16)).max(256);
        let mut pops = 0usize;

        let mut neigh_comms: Vec<usize> = Vec::new();
        let mut neigh_weights: Vec<f64> = vec![0.0; m_nodes];
        let mut neigh_seen: Vec<bool> = vec![false; m_nodes];

        while let Some(u) = queue.pop_front() {
            in_queue[u] = false;
            pops += 1;
            if pops > max_pops {
                break;
            }
            if cur_adj[u].is_empty() {
                continue;
            }
            let c_cur = comm[u];
            let k_u = node_deg[u];
            comm_tot[c_cur] -= k_u;

            neigh_comms.clear();
            // Always consider current community
            neigh_seen[c_cur] = true;
            neigh_comms.push(c_cur);
            neigh_weights[c_cur] = 0.0;

            for &(v, w) in &cur_adj[u] {
                let cv = comm[v];
                if !neigh_seen[cv] {
                    neigh_seen[cv] = true;
                    neigh_comms.push(cv);
                    neigh_weights[cv] = w;
                } else {
                    neigh_weights[cv] += w;
                }
            }

            let cur_gain = neigh_weights[c_cur] - gamma * (k_u * comm_tot[c_cur]) / two_m;
            let mut best_c = c_cur;
            let mut best_gain = cur_gain;

            for &c in &neigh_comms {
                let g = neigh_weights[c] - gamma * (k_u * comm_tot[c]) / two_m;
                if g > best_gain + 1e-12 || ((g - best_gain).abs() <= 1e-12 && c < best_c) {
                    best_gain = g;
                    best_c = c;
                }
            }

            // Clear scratch markers
            for &c in &neigh_comms {
                neigh_seen[c] = false;
                neigh_weights[c] = 0.0;
            }

            comm[u] = best_c;
            comm_tot[best_c] += k_u;

            if best_c != c_cur {
                any_moved = true;
                for &(v, _) in &cur_adj[u] {
                    if comm[v] != best_c && !in_queue[v] {
                        in_queue[v] = true;
                        queue.push_back(v);
                    }
                }
            }
        }

        if !any_moved {
            break;
        }

        // Phase 2: Leiden Refinement — split any disconnected sub-components inside each community
        let refined = refine_connected_communities(&cur_adj, &comm);

        // Renumber refined communities densely in canonical first-seen order
        let mut remap: HashMap<usize, usize> = HashMap::new();
        let mut dense_comm = vec![0usize; m_nodes];
        let mut next_id = 0usize;
        for u in 0..m_nodes {
            let cid = *remap.entry(refined[u]).or_insert_with(|| {
                let id = next_id;
                next_id += 1;
                id
            });
            dense_comm[u] = cid;
        }

        // Update original-node -> super-node mapping
        for c in orig_to_cur.iter_mut() {
            *c = dense_comm[*c];
        }

        if next_id >= m_nodes || next_id <= 1 {
            break;
        }

        // Phase 3: Aggregate into super-graph
        let mut next_self = vec![0.0f64; next_id];
        let mut super_edges: HashMap<(usize, usize), f64> = HashMap::new();
        for u in 0..m_nodes {
            let cu = dense_comm[u];
            next_self[cu] += cur_self[u];
            for &(v, w) in &cur_adj[u] {
                let cv = dense_comm[v];
                if cu == cv {
                    // Each internal undirected edge `(u, v)` is visited twice (`u->v` and `v->u`)
                    next_self[cu] += w;
                } else if u < v {
                    let key = if cu < cv { (cu, cv) } else { (cv, cu) };
                    *super_edges.entry(key).or_insert(0.0) += w;
                }
            }
        }

        let mut next_adj: Vec<Vec<(usize, f64)>> = vec![Vec::new(); next_id];
        let mut skeys: Vec<((usize, usize), f64)> = super_edges.into_iter().collect();
        skeys.sort_unstable_by_key(|&(k, _)| k);
        for ((a, b), w) in skeys {
            next_adj[a].push((b, w));
            next_adj[b].push((a, w));
        }

        cur_adj = next_adj;
        cur_self = next_self;
    }

    // Final canonical dense renumbering on original graph + connectivity guarantee
    let final_refined = refine_connected_communities(adj, &orig_to_cur);
    let mut remap: HashMap<usize, usize> = HashMap::new();
    let mut out = vec![0usize; n];
    let mut next_id = 0usize;
    for u in 0..n {
        out[u] = *remap.entry(final_refined[u]).or_insert_with(|| {
            let id = next_id;
            next_id += 1;
            id
        });
    }
    out
}

/// Split any community into its connected components inside `adj` (Leiden connectedness invariant).
fn refine_connected_communities(adj: &[Vec<(usize, f64)>], comm: &[usize]) -> Vec<usize> {
    let n = adj.len();
    let mut out = vec![usize::MAX; n];
    let mut next_cid = 0usize;
    let mut q = VecDeque::new();

    for start in 0..n {
        if out[start] != usize::MAX {
            continue;
        }
        let target_c = comm[start];
        let cid = next_cid;
        next_cid += 1;
        out[start] = cid;
        q.push_back(start);
        while let Some(u) = q.pop_front() {
            for &(v, w) in &adj[u] {
                if w > 0.0 && out[v] == usize::MAX && comm[v] == target_c {
                    out[v] = cid;
                    q.push_back(v);
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn leiden_recovers_well_separated_communities_and_guarantees_connectivity() {
        // Two cliques of 5 nodes (0..5 and 5..10) connected by a weak single bridge (4-5)
        let n = 10usize;
        let mut knn: Vec<Vec<(usize, f32)>> = vec![Vec::new(); n];
        for i in 0..5 {
            for j in 0..5 {
                if i != j {
                    knn[i].push((j, 0.94));
                }
            }
        }
        for i in 5..10 {
            for j in 5..10 {
                if i != j {
                    knn[i].push((j, 0.92));
                }
            }
        }
        // Single weak bridge edge between node 4 and node 5
        knn[4].push((5, 0.56));
        knn[5].push((4, 0.56));

        let adj = build_snn_graph(&knn, 0.55, true);
        let comms = run_leiden(&adj, 1.0);
        let c_a = comms[0];
        let c_b = comms[5];
        assert_ne!(c_a, c_b, "Leiden + SNN must cleanly separate the two cliques");
        assert!((0..5).all(|i| comms[i] == c_a));
        assert!((5..10).all(|i| comms[i] == c_b));
    }
}
