//! Pure-Rust zero-dependency `mmap` append-only vector engine (`VecIndex v2`) for 500k+ semantic,
//! face, and Sliced-W2 color search:
//! - Deterministic 2-round blockwise FWHT orthogonal rotation (`768 = 3×256`, general power-of-two blocks)
//! - 1-bit RaBitQ residual codes + 4-bit asymmetric bit-plane FastScan unbiased distance estimation
//! - Adaptive IVF-1024 contiguous inverted buckets with strict Private Vault centroid zero-leakage isolation
//! - Memory-mapped rotated symmetric INT8 vectors (`int8.bin`, NEON-accelerated exact cosine fine rerank)
//! - Transparent automatic v1 -> v2 on-disk migration + crash-safe CRC32 WAL (`VWL2` / `VWD1`)
//! - Orthogonal QR null-space recipe search with multi-mode anti-mean-collapse
//! - Fast Incremental Cholesky DPP (search diversity / Warburg resonance / MCP 16-tile convex hull)
//! - Pure-Rust SNN + deterministic weighted Leiden `cluster_graph`.

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::vec_cluster::{
    build_snn_graph, run_leiden, ClusterGraphConfig, ClusterGraphMember, ClusterGraphResult,
};
use crate::vec_dpp::{select_dpp_mode, DppConfig};
use crate::vec_rabitq::{
    dot_f32_f32_fast, dot_f32_i8_fast, encode_rabitq_residual, nearest_centroid_idx, normalize_f32,
    quantize_unit_i8, train_spherical_kmeans, FwhtRotator, RabitqQuery4Bit, DEFAULT_FWHT_SEED,
};

const HEADER_MAGIC: &[u8; 8] = b"TRV_VEC1";
const HEADER_VERSION_V1: u32 = 1;
const HEADER_VERSION_V2: u32 = 2;
const HEADER_SIZE_V1: usize = 32;
const HEADER_SIZE_V2: usize = 64;
const WAL_REC_MAGIC_V1: &[u8; 4] = b"VWL1";
const WAL_REC_MAGIC_V2: &[u8; 4] = b"VWL2";
/// Compact CRC32-protected `OP_DELETE` tombstone WAL record: `magic(4) + uid(8) + crc32(4) = 16 B`.
const WAL_DEL_MAGIC: &[u8; 4] = b"VWD1";
const WAL_DEL_REC_SIZE: usize = 4 + 8 + 4;
const WAL_COMPACT_THRESHOLD: usize = 4096;
const IVF_MAGIC: &[u8; 4] = b"IVF2";
const VAULT_EXCL_MAGIC: &[u8; 4] = b"VEX1";
const DEFAULT_IVF_MIN_BUILD: usize = 2048;
/// Maximum item UIDs per FFI `get_vectors_batch` lookup (matches v0.9.5 contract).
pub const MAX_GET_VECTORS_BATCH: usize = 2048;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecIndexStats {
    pub dim: usize,
    pub total_slots: usize,
    pub alive_count: usize,
    pub tombstones: usize,
    pub wal_pending: usize,
    pub binary_bytes: usize,
    pub mmap_bytes: usize,
    pub format_version: u32,
    pub ivf_buckets: usize,
    pub ivf_bucketed_slots: usize,
    pub rabitq_bytes: usize,
    pub centroid_excluded_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecSearchHit {
    pub item_uid: u64,
    pub score: f32,
    pub cosine: Option<f32>,
    pub vec_rank: Option<usize>,
    pub fts_rank: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dpp_role: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecRecipeTerm {
    pub item_uid: u64,
    pub weight: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VecRecipeMode {
    Linear,
    Orthogonal,
}

impl VecRecipeMode {
    pub fn from_str_opt(raw: Option<&str>) -> Self {
        match raw.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
            Some("orthogonal") | Some("ortho") | Some("nullspace") | Some("qr") => Self::Orthogonal,
            _ => Self::Linear,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct VecRecipeOptions {
    pub mode: VecRecipeMode,
    /// Orthogonal subspace concept erasure strength `gamma` in `[0, 1]` (default `0.95`).
    pub erasure_gamma: f32,
    /// Mild negative repulsion coefficient `eta` in `[0, 0.5]` (default `0.15`).
    pub repel_eta: f32,
    /// Minimum pairwise cosine below which multi-style positive terms split into sub-modes (default `0.55`).
    pub multi_mode_threshold: f32,
    /// Maximum sub-modes for anti-mean-collapse MaxSim (default `3`, `1` disables splitting).
    pub max_modes: usize,
}

impl Default for VecRecipeOptions {
    fn default() -> Self {
        Self {
            mode: VecRecipeMode::Linear,
            erasure_gamma: 0.95,
            repel_eta: 0.15,
            multi_mode_threshold: 0.55,
            max_modes: 3,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecRecipeSearchResult {
    pub hits: Vec<VecSearchHit>,
    pub missing_uids: Vec<u64>,
    #[serde(default)]
    pub mode_count: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecCluster {
    pub uids: Vec<u64>,
    pub centroid_uid: u64,
    pub avg_score: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecClusterResult {
    pub clusters: Vec<VecCluster>,
    pub unclustered_uids: Vec<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VecFusionMode {
    #[default]
    Rrf,
    Calibrated,
}

#[derive(Debug, Clone)]
pub struct VecSearchOptions<'a> {
    pub top_k: usize,
    pub coarse_k: usize,
    pub scope_uids: Option<&'a HashSet<u64>>,
    pub fts_ranked: Option<&'a [(u64, usize)]>,
    pub rrf_k: f32,
    pub vec_weight: f32,
    pub fts_weight: f32,
}

impl<'a> Default for VecSearchOptions<'a> {
    fn default() -> Self {
        Self {
            top_k: 50,
            coarse_k: 512,
            scope_uids: None,
            fts_ranked: None,
            rrf_k: 60.0,
            vec_weight: 1.0,
            fts_weight: 1.0,
        }
    }
}

/// Extended zero-slot v2 search options preserving full backwards compatibility with `VecSearchOptions`.
#[derive(Debug, Clone, Default)]
pub struct VecSearchV2Options<'a> {
    pub base: VecSearchOptions<'a>,
    /// Complement exclusion set (e.g. locked Private Vault UIDs — avoids sending 499k allowed UIDs).
    pub exclude_uids: Option<&'a HashSet<u64>>,
    /// Optional IVF bucket probe count override (`None` = adaptive based on `ivf_k`, `top_k`, `coarse_k`).
    pub nprobe: Option<usize>,
    /// Optional raw lexical BM25F scores `(uid, score)` for calibrated fusion.
    pub lexical_scores: Option<&'a [(u64, f32)]>,
    /// Fusion mode (`Rrf` default, or `Calibrated` z-score + BM25F saturation).
    pub fusion_mode: VecFusionMode,
    /// Optional Fast Incremental Cholesky DPP post-reranking (`SearchDiversify`, `WarburgResonance`, `McpConvexHull`).
    pub dpp: Option<DppConfig>,
}

// ============================================================================
// Safe Read-Only Mmap Wrapper (Unix `libc::mmap`, portable fallback elsewhere)
// ============================================================================

struct ReadOnlyMmap {
    #[cfg(unix)]
    ptr: *mut libc::c_void,
    #[cfg(unix)]
    len: usize,
    #[cfg(not(unix))]
    fallback: Vec<u8>,
}

// SAFETY: Mapping is `PROT_READ` immutable backing bytes; `ptr` is valid until `Drop`.
#[cfg(unix)]
unsafe impl Send for ReadOnlyMmap {}
#[cfg(unix)]
unsafe impl Sync for ReadOnlyMmap {}

impl ReadOnlyMmap {
    fn empty() -> Self {
        #[cfg(unix)]
        {
            Self {
                ptr: std::ptr::null_mut(),
                len: 0,
            }
        }
        #[cfg(not(unix))]
        {
            Self {
                fallback: Vec::new(),
            }
        }
    }

    fn map_file(path: &Path, expected_len: usize) -> Result<Self, String> {
        if expected_len == 0 || !path.is_file() {
            return Ok(Self::empty());
        }
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let file = File::open(path).map_err(|e| format!("open mmap file failed: {e}"))?;
            let meta_len = file
                .metadata()
                .map_err(|e| format!("stat mmap file failed: {e}"))?
                .len() as usize;
            let len = expected_len.min(meta_len);
            if len == 0 {
                return Ok(Self::empty());
            }
            let ptr = unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    len,
                    libc::PROT_READ,
                    libc::MAP_SHARED,
                    file.as_raw_fd(),
                    0,
                )
            };
            if ptr == libc::MAP_FAILED {
                return Err(format!(
                    "mmap failed for {}: {}",
                    path.display(),
                    std::io::Error::last_os_error()
                ));
            }
            Ok(Self { ptr, len })
        }
        #[cfg(not(unix))]
        {
            let mut buf = fs::read(path).map_err(|e| format!("read int8 file failed: {e}"))?;
            buf.truncate(expected_len);
            Ok(Self { fallback: buf })
        }
    }

    #[inline]
    fn as_i8_slice(&self) -> &[i8] {
        #[cfg(unix)]
        {
            if self.ptr.is_null() || self.len == 0 {
                &[]
            } else {
                unsafe { std::slice::from_raw_parts(self.ptr as *const i8, self.len) }
            }
        }
        #[cfg(not(unix))]
        {
            unsafe {
                std::slice::from_raw_parts(self.fallback.as_ptr() as *const i8, self.fallback.len())
            }
        }
    }

    #[inline]
    fn len_bytes(&self) -> usize {
        #[cfg(unix)]
        {
            self.len
        }
        #[cfg(not(unix))]
        {
            self.fallback.len()
        }
    }
}

#[cfg(unix)]
impl Drop for ReadOnlyMmap {
    fn drop(&mut self) {
        if !self.ptr.is_null() && self.len > 0 {
            unsafe {
                libc::munmap(self.ptr, self.len);
            }
        }
    }
}

// ============================================================================
// CRC32 + Quantization / Cosine Helpers
// ============================================================================

#[inline]
fn crc32_ieee(data: &[u8]) -> u32 {
    crc32fast::hash(data)
}

#[inline]
fn hamming_words(a: &[u64], b: &[u64]) -> u32 {
    let mut dist = 0u32;
    for (&x, &y) in a.iter().zip(b.iter()) {
        dist += (x ^ y).count_ones();
    }
    dist
}

/// Exact cosine similarity between two symmetric INT8 quantized vectors (scale factors cancel out).
/// Because `Q` is orthogonal, `cosine(Q a, Q b) == cosine(a, b)` directly in rotated space.
#[inline]
fn cosine_i8_i8(a: &[i8], b: &[i8]) -> f32 {
    let n = a.len().min(b.len());
    let mut dot0 = 0i32;
    let mut dot1 = 0i32;
    let mut na0 = 0i32;
    let mut na1 = 0i32;
    let mut nb0 = 0i32;
    let mut nb1 = 0i32;
    let chunks = n / 2;
    for c in 0..chunks {
        let base = c * 2;
        let x0 = a[base] as i32;
        let y0 = b[base] as i32;
        let x1 = a[base + 1] as i32;
        let y1 = b[base + 1] as i32;
        dot0 += x0 * y0;
        dot1 += x1 * y1;
        na0 += x0 * x0;
        na1 += x1 * x1;
        nb0 += y0 * y0;
        nb1 += y1 * y1;
    }
    let mut dot = dot0 + dot1;
    let mut na = na0 + na1;
    let mut nb = nb0 + nb1;
    if (n & 1) != 0 {
        let x = a[n - 1] as i32;
        let y = b[n - 1] as i32;
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    if na <= 0 || nb <= 0 {
        return 0.0;
    }
    let denom = ((na as f64) * (nb as f64)).sqrt();
    if denom <= 0.0 {
        0.0
    } else {
        ((dot as f64) / denom).clamp(-1.0, 1.0) as f32
    }
}

#[inline]
fn pack_sign_bits_from_i8(row: &[i8], words_per_bin: usize, out_bits: &mut [u64]) -> usize {
    for w in out_bits.iter_mut().take(words_per_bin) {
        *w = 0;
    }
    let mut ones = 0usize;
    for (d, &q) in row.iter().enumerate() {
        if q >= 0 {
            out_bits[d >> 6] |= 1u64 << (d & 63);
            ones += 1;
        }
    }
    ones
}

#[inline]
fn coarse_hamming_limit(dim: usize, threshold: f32) -> u32 {
    let t = threshold.clamp(-1.0, 1.0);
    if t <= 0.0 {
        return dim as u32;
    }
    let p = t.acos() / std::f32::consts::PI;
    let d_f = dim as f32;
    let sigma = (d_f * p * (1.0 - p)).sqrt();
    let limit = (d_f * (p + 0.12) + 4.5 * sigma).ceil();
    (limit as u32).min(dim as u32)
}

#[inline]
fn dsu_find(parent: &mut [usize], mut x: usize) -> usize {
    while parent[x] != x {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    x
}

// ============================================================================
// Main VecIndex v2 Engine
// ============================================================================

pub struct VecIndex {
    dir: PathBuf,
    dim: usize,
    words_per_bin: usize,
    rotator: FwhtRotator,
    /// Number of slots committed in the base mmapped files (`uids.bin` / `bits.bin` / `scales.bin` / `rabitq.bin` / `int8.bin`).
    base_slots: usize,
    /// All slot UIDs (`0..base_slots` from base + `base_slots..` from WAL).
    uids: Vec<u64>,
    /// Resident 1-bit RaBitQ residual codes (`total_slots * words_per_bin` u64 words).
    bits: Vec<u64>,
    /// Per-slot INT8 dequantization scale (`total_slots` f32).
    scales: Vec<f32>,
    /// Per-slot RaBitQ unbiased rescaling factors `[f_rescale, popcnt_f32]` (`total_slots` entries = 8 B/vec).
    rabitq_factors: Vec<[f32; 2]>,
    /// Alive bitmask (1 bit per slot; cleared on overwrite/delete).
    alive_bits: Vec<u64>,
    /// Latest live slot index for each `item_uid`.
    uid_to_slot: HashMap<u64, usize>,
    /// Memory-mapped rotated INT8 matrix for `[0..base_slots]`.
    mmap_int8: ReadOnlyMmap,
    /// Small resident rotated INT8 tail buffer for uncommitted WAL entries `[base_slots..]`.
    wal_int8: Vec<i8>,
    /// Number of uncommitted `OP_DELETE` (`VWD1`) tombstones currently appended to `wal.bin`.
    wal_delete_ops: usize,
    /// IVF-1024 bucket count (`0` when unbucketed).
    ivf_k: usize,
    /// Flattened rotated unit centroids (`ivf_k * dim` f32).
    ivf_centroids: Vec<f32>,
    /// Contiguous base-slot offset table (`ivf_k + 1` u32; bucket `b` spans `offsets[b]..offsets[b+1]`).
    ivf_offsets: Vec<u32>,
    /// Number of contiguous public slots covered by IVF buckets (`[0..ivf_bucketed_slots]`).
    /// Vault-excluded base slots sit isolated in `[ivf_bucketed_slots..base_slots]` with zero centroid!
    ivf_bucketed_slots: usize,
    /// UIDs strictly excluded from IVF centroid training & bucketing (Private Vault / `ai_indexing_allowed = 0`).
    centroid_excluded_uids: HashSet<u64>,
    /// Minimum public vector count required before building IVF buckets on `compact()`.
    ivf_min_build: usize,
}

impl VecIndex {
    pub fn open(index_dir: &Path, dim: usize) -> Result<Self, String> {
        if dim == 0 || dim > 16_384 {
            return Err(format!("invalid vector dimension: {dim}"));
        }
        fs::create_dir_all(index_dir).map_err(|e| format!("create vec index dir failed: {e}"))?;
        let words_per_bin = dim.div_ceil(64);
        let hdr_path = index_dir.join("header.bin");

        let mut header_ver = HEADER_VERSION_V2;
        let mut header_count: u64 = 0;
        let mut rot_seed = DEFAULT_FWHT_SEED;
        let mut header_ivf_k: usize = 0;
        let mut header_ivf_bucketed: usize = 0;

        if hdr_path.is_file() {
            let hdr = fs::read(&hdr_path).map_err(|e| format!("read vec header failed: {e}"))?;
            if hdr.len() >= HEADER_SIZE_V1 && &hdr[0..8] == HEADER_MAGIC {
                let ver = u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]);
                let file_dim = u32::from_le_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]) as usize;
                let count = u64::from_le_bytes([
                    hdr[20], hdr[21], hdr[22], hdr[23], hdr[24], hdr[25], hdr[26], hdr[27],
                ]);
                if ver != HEADER_VERSION_V1 && ver != HEADER_VERSION_V2 {
                    return Err(format!("unsupported vec index version: {ver}"));
                }
                if file_dim != dim {
                    return Err(format!(
                        "vec index dimension mismatch: disk={file_dim}, requested={dim}"
                    ));
                }
                header_ver = ver;
                header_count = count;
                if ver == HEADER_VERSION_V2 && hdr.len() >= HEADER_SIZE_V2 {
                    let stored_crc = u32::from_le_bytes([hdr[60], hdr[61], hdr[62], hdr[63]]);
                    if stored_crc == crc32_ieee(&hdr[..60]) {
                        let s = u64::from_le_bytes([
                            hdr[32], hdr[33], hdr[34], hdr[35], hdr[36], hdr[37], hdr[38], hdr[39],
                        ]);
                        if s != 0 {
                            rot_seed = s;
                        }
                        header_ivf_k =
                            u32::from_le_bytes([hdr[40], hdr[41], hdr[42], hdr[43]]) as usize;
                        header_ivf_bucketed = usize::try_from(u64::from_le_bytes([
                            hdr[44], hdr[45], hdr[46], hdr[47], hdr[48], hdr[49], hdr[50], hdr[51],
                        ]))
                        .unwrap_or(0);
                    }
                }
            }
        } else {
            write_header_v2_atomic(&hdr_path, dim, words_per_bin, 0, rot_seed, 0, 0, 0)?;
        }

        // Seamless automatic v1 -> v2 migration (preserves all live base + WAL vectors & rotates into FWHT/RaBitQ space)
        if header_ver == HEADER_VERSION_V1 {
            return Self::open_and_migrate_v1(index_dir, dim, words_per_bin, header_count);
        }

        let rotator = FwhtRotator::new(dim, rot_seed);
        let centroid_excluded_uids = load_vault_excluded(index_dir);

        let mut base_slots = 0usize;
        let mut uids = Vec::new();
        let mut bits = Vec::new();
        let mut scales = Vec::new();
        let mut rabitq_factors = Vec::new();

        if header_count > 0 {
            let uid_bytes = fs::read(index_dir.join("uids.bin"))
                .map_err(|e| format!("read uids.bin failed: {e}"))?;
            let bit_bytes = fs::read(index_dir.join("bits.bin"))
                .map_err(|e| format!("read bits.bin failed: {e}"))?;
            let scale_bytes = fs::read(index_dir.join("scales.bin"))
                .map_err(|e| format!("read scales.bin failed: {e}"))?;
            let rabitq_bytes = fs::read(index_dir.join("rabitq.bin")).unwrap_or_default();
            let int8_file_bytes = fs::metadata(index_dir.join("int8.bin"))
                .map(|m| usize::try_from(m.len()).unwrap_or(usize::MAX))
                .unwrap_or(0);

            let word_row_bytes = words_per_bin
                .checked_mul(8)
                .ok_or_else(|| "vec index word row bytes overflow".to_string())?;
            let mut avail = (uid_bytes.len() / 8)
                .min(bit_bytes.len() / word_row_bytes)
                .min(scale_bytes.len() / 4)
                .min(int8_file_bytes / dim);
            if !rabitq_bytes.is_empty() {
                avail = avail.min(rabitq_bytes.len() / 8);
            }
            base_slots = usize::try_from(header_count)
                .unwrap_or(usize::MAX)
                .min(avail);

            let bit_cap = base_slots
                .checked_mul(words_per_bin)
                .ok_or_else(|| "vec index bit capacity overflow".to_string())?;
            let uid_end = base_slots
                .checked_mul(8)
                .ok_or_else(|| "vec index uid byte length overflow".to_string())?;
            let bit_end = base_slots
                .checked_mul(word_row_bytes)
                .ok_or_else(|| "vec index bit byte length overflow".to_string())?;
            let scale_end = base_slots
                .checked_mul(4)
                .ok_or_else(|| "vec index scale byte length overflow".to_string())?;

            uids.reserve_exact(base_slots);
            bits.reserve_exact(bit_cap);
            scales.reserve_exact(base_slots);
            rabitq_factors.reserve_exact(base_slots);

            for ch in uid_bytes[..uid_end].chunks_exact(8) {
                uids.push(u64::from_le_bytes([
                    ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                ]));
            }
            for ch in bit_bytes[..bit_end].chunks_exact(8) {
                bits.push(u64::from_le_bytes([
                    ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                ]));
            }
            for ch in scale_bytes[..scale_end].chunks_exact(4) {
                scales.push(f32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]));
            }
            if rabitq_bytes.len() >= base_slots * 8 {
                for ch in rabitq_bytes[..base_slots * 8].chunks_exact(8) {
                    let f_res = f32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]);
                    let pop = f32::from_le_bytes([ch[4], ch[5], ch[6], ch[7]]);
                    rabitq_factors.push([f_res, pop]);
                }
            } else {
                rabitq_factors.resize(base_slots, [0.0, 0.0]);
            }
        }

        let expected_int8_bytes = base_slots
            .checked_mul(dim)
            .ok_or_else(|| "vec index int8 byte length overflow".to_string())?;
        let mmap_int8 = ReadOnlyMmap::map_file(&index_dir.join("int8.bin"), expected_int8_bytes)?;
        if base_slots > 0 && mmap_int8.len_bytes() < expected_int8_bytes {
            base_slots = mmap_int8.len_bytes() / dim;
            uids.truncate(base_slots);
            bits.truncate(base_slots.saturating_mul(words_per_bin));
            scales.truncate(base_slots);
            rabitq_factors.truncate(base_slots);
        }

        // Load optional IVF-1024 bucket structure
        let (ivf_k, ivf_centroids, ivf_offsets, ivf_bucketed_slots) =
            if header_ivf_k > 0 && header_ivf_bucketed <= base_slots {
                match load_ivf_file(index_dir, dim, header_ivf_k, base_slots) {
                    Some((k, c, off, buck)) => (k, c, off, buck),
                    None => (0, Vec::new(), Vec::new(), 0),
                }
            } else {
                (0, Vec::new(), Vec::new(), 0)
            };

        let mut idx = Self {
            dir: index_dir.to_path_buf(),
            dim,
            words_per_bin,
            rotator,
            base_slots,
            uids,
            bits,
            scales,
            rabitq_factors,
            alive_bits: Vec::new(),
            uid_to_slot: HashMap::with_capacity(base_slots),
            mmap_int8,
            wal_int8: Vec::new(),
            wal_delete_ops: 0,
            ivf_k,
            ivf_centroids,
            ivf_offsets,
            ivf_bucketed_slots,
            centroid_excluded_uids,
            ivf_min_build: DEFAULT_IVF_MIN_BUILD,
        };

        // Rebuild alive_bits & uid_to_slot from base slots
        idx.ensure_alive_capacity(base_slots);
        for slot in 0..base_slots {
            let uid = idx.uids[slot];
            if let Some(prev) = idx.uid_to_slot.insert(uid, slot) {
                idx.set_alive(prev, false);
            }
            idx.set_alive(slot, true);
        }

        // Replay incremental crash-safe WAL (`wal.bin`)
        idx.replay_wal()?;
        Ok(idx)
    }

    /// Seamlessly upgrade a legacy `header.bin v1` directory into `VecIndex v2` (FWHT + RaBitQ).
    fn open_and_migrate_v1(
        index_dir: &Path,
        dim: usize,
        words_per_bin: usize,
        header_count: u64,
    ) -> Result<Self, String> {
        let mut base_slots = 0usize;
        let mut v1_uids: Vec<u64> = Vec::new();
        let mut v1_scales: Vec<f32> = Vec::new();
        let mut v1_int8: Vec<i8> = Vec::new();

        if header_count > 0 {
            let uid_bytes = fs::read(index_dir.join("uids.bin")).unwrap_or_default();
            let bit_bytes = fs::read(index_dir.join("bits.bin")).unwrap_or_default();
            let scale_bytes = fs::read(index_dir.join("scales.bin")).unwrap_or_default();
            let int8_bytes = fs::read(index_dir.join("int8.bin")).unwrap_or_default();
            let word_row_bytes = words_per_bin
                .checked_mul(8)
                .ok_or_else(|| "vec v1 migration word row overflow".to_string())?;
            let avail = (uid_bytes.len() / 8)
                .min(bit_bytes.len() / word_row_bytes)
                .min(scale_bytes.len() / 4)
                .min(int8_bytes.len() / dim);
            base_slots = usize::try_from(header_count)
                .unwrap_or(usize::MAX)
                .min(avail);
            v1_uids.reserve_exact(base_slots);
            v1_scales.reserve_exact(base_slots);
            v1_int8.reserve_exact(base_slots * dim);
            for ch in uid_bytes[..base_slots * 8].chunks_exact(8) {
                v1_uids.push(u64::from_le_bytes([
                    ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                ]));
            }
            for ch in scale_bytes[..base_slots * 4].chunks_exact(4) {
                v1_scales.push(f32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]));
            }
            for &b in &int8_bytes[..base_slots * dim] {
                v1_int8.push(b as i8);
            }
        }

        let mut live_map: HashMap<u64, usize> = HashMap::with_capacity(base_slots);
        for slot in 0..base_slots {
            live_map.insert(v1_uids[slot], slot);
        }

        // Replay legacy v1 WAL (`VWL1` / `VWD1`)
        let wal_path = index_dir.join("wal.bin");
        if wal_path.is_file() {
            if let Ok(data) = fs::read(&wal_path) {
                let rec_sz_v1 = 4 + 8 + 4 + (words_per_bin * 8) + dim + 4;
                let mut pos = 0usize;
                while pos + 4 <= data.len() {
                    let magic = &data[pos..pos + 4];
                    if magic == WAL_REC_MAGIC_V1 {
                        if pos + rec_sz_v1 > data.len() {
                            break;
                        }
                        let rec = &data[pos..pos + rec_sz_v1];
                        let stored_crc = u32::from_le_bytes([
                            rec[rec_sz_v1 - 4],
                            rec[rec_sz_v1 - 3],
                            rec[rec_sz_v1 - 2],
                            rec[rec_sz_v1 - 1],
                        ]);
                        if crc32_ieee(&rec[..rec_sz_v1 - 4]) != stored_crc {
                            break;
                        }
                        let uid = u64::from_le_bytes([
                            rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                        ]);
                        let scale = f32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                        let i8_start = 16 + words_per_bin * 8;
                        let slot = v1_uids.len();
                        v1_uids.push(uid);
                        v1_scales.push(scale);
                        for &b in &rec[i8_start..i8_start + dim] {
                            v1_int8.push(b as i8);
                        }
                        live_map.insert(uid, slot);
                        pos += rec_sz_v1;
                    } else if magic == WAL_DEL_MAGIC {
                        if pos + WAL_DEL_REC_SIZE > data.len() {
                            break;
                        }
                        let rec = &data[pos..pos + WAL_DEL_REC_SIZE];
                        let stored_crc = u32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                        if crc32_ieee(&rec[..12]) != stored_crc {
                            break;
                        }
                        let uid = u64::from_le_bytes([
                            rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                        ]);
                        live_map.remove(&uid);
                        pos += WAL_DEL_REC_SIZE;
                    } else {
                        break;
                    }
                }
            }
        }

        let rotator = FwhtRotator::new(dim, DEFAULT_FWHT_SEED);
        let centroid_excluded_uids = load_vault_excluded(index_dir);
        let mut idx = Self {
            dir: index_dir.to_path_buf(),
            dim,
            words_per_bin,
            rotator,
            base_slots: 0,
            uids: Vec::new(),
            bits: Vec::new(),
            scales: Vec::new(),
            rabitq_factors: Vec::new(),
            alive_bits: Vec::new(),
            uid_to_slot: HashMap::new(),
            mmap_int8: ReadOnlyMmap::empty(),
            wal_int8: Vec::new(),
            wal_delete_ops: 0,
            ivf_k: 0,
            ivf_centroids: Vec::new(),
            ivf_offsets: Vec::new(),
            ivf_bucketed_slots: 0,
            centroid_excluded_uids,
            ivf_min_build: DEFAULT_IVF_MIN_BUILD,
        };

        if live_map.is_empty() {
            write_header_v2_atomic(
                &index_dir.join("header.bin"),
                dim,
                words_per_bin,
                0,
                DEFAULT_FWHT_SEED,
                0,
                0,
                0,
            )?;
            let _ = fs::remove_file(&wal_path);
            return Ok(idx);
        }

        let mut ordered_live: Vec<(u64, usize)> = live_map.into_iter().collect();
        ordered_live.sort_unstable_by_key(|&(uid, _)| uid);

        let n = ordered_live.len();
        idx.uids.reserve_exact(n);
        idx.bits.reserve_exact(n * words_per_bin);
        idx.scales.reserve_exact(n);
        idx.rabitq_factors.reserve_exact(n);
        idx.wal_int8.reserve_exact(n * dim);
        idx.ensure_alive_capacity(n);

        let mut raw_f32 = vec![0.0f32; dim];
        let mut unit_f32 = vec![0.0f32; dim];
        let mut rot_f32 = vec![0.0f32; dim];
        let mut scratch = vec![0.0f32; dim];
        let mut tmp_bits = vec![0u64; words_per_bin];
        let mut tmp_i8 = vec![0i8; dim];

        for (uid, old_slot) in ordered_live {
            let scale = v1_scales[old_slot];
            let row = &v1_int8[old_slot * dim..(old_slot + 1) * dim];
            for d in 0..dim {
                raw_f32[d] = (row[d] as f32) * scale;
            }
            let nonzero = normalize_f32(&raw_f32, &mut unit_f32);
            if nonzero {
                idx.rotator
                    .rotate_with_scratch(&unit_f32, &mut rot_f32, &mut scratch);
            } else {
                rot_f32.fill(0.0);
            }
            let (f_res, pop) = encode_rabitq_residual(&rot_f32, None, words_per_bin, &mut tmp_bits);
            let new_scale = quantize_unit_i8(&rot_f32, &mut tmp_i8);

            let slot = idx.uids.len();
            idx.uids.push(uid);
            idx.bits.extend_from_slice(&tmp_bits);
            idx.scales.push(new_scale);
            idx.rabitq_factors.push([f_res, pop]);
            idx.wal_int8.extend_from_slice(&tmp_i8);
            idx.uid_to_slot.insert(uid, slot);
            idx.set_alive(slot, true);
        }

        idx.compact()?;
        Ok(idx)
    }

    #[inline]
    pub fn dim(&self) -> usize {
        self.dim
    }

    #[inline]
    pub fn ivf_k(&self) -> usize {
        self.ivf_k
    }

    #[inline]
    pub fn ivf_centroids(&self) -> &[f32] {
        &self.ivf_centroids
    }

    #[inline]
    pub fn ivf_bucketed_slots(&self) -> usize {
        self.ivf_bucketed_slots
    }

    #[inline]
    pub fn set_ivf_min_build(&mut self, min_build: usize) {
        self.ivf_min_build = min_build.max(32);
    }

    /// Replace the set of UIDs excluded from IVF centroid training/bucketing (e.g. Private Vault).
    pub fn set_centroid_excluded<I: IntoIterator<Item = u64>>(
        &mut self,
        uids: I,
    ) -> Result<(), String> {
        self.centroid_excluded_uids = uids.into_iter().collect();
        save_vault_excluded(&self.dir, &self.centroid_excluded_uids)
    }

    /// Mark additional UIDs as excluded from IVF centroids (Vault isolation).
    pub fn mark_centroid_excluded(&mut self, uids: &[u64]) -> Result<usize, String> {
        let mut added = 0usize;
        for &u in uids {
            if self.centroid_excluded_uids.insert(u) {
                added += 1;
            }
        }
        if added > 0 {
            save_vault_excluded(&self.dir, &self.centroid_excluded_uids)?;
        }
        Ok(added)
    }

    /// Remove UIDs from centroid exclusion list.
    pub fn clear_centroid_excluded(&mut self, uids: &[u64]) -> Result<usize, String> {
        let mut removed = 0usize;
        for &u in uids {
            if self.centroid_excluded_uids.remove(&u) {
                removed += 1;
            }
        }
        if removed > 0 {
            save_vault_excluded(&self.dir, &self.centroid_excluded_uids)?;
        }
        Ok(removed)
    }

    #[inline]
    pub fn centroid_excluded_count(&self) -> usize {
        self.centroid_excluded_uids.len()
    }

    /// Read-only lookup of a stored vector (dequantized from rotated INT8 and inverse-FWHT rotated
    /// back to original L2-normalized `f32`).
    pub fn get_vector_f32(&self, item_uid: u64) -> Option<Vec<f32>> {
        let &slot = self.uid_to_slot.get(&item_uid)?;
        if !self.is_alive(slot) {
            return None;
        }
        let scale = self.scales[slot];
        let row = self.int8_row(slot);
        if !row.iter().any(|&q| q != 0) {
            return Some(vec![0.0f32; self.dim]);
        }
        let rot: Vec<f32> = row.iter().map(|&q| (q as f32) * scale).collect();
        let mut orig = vec![0.0f32; self.dim];
        self.rotator.unrotate(&rot, &mut orig);
        Some(orig)
    }

    /// Read-only lookup in rotated space (zero unrotation cost for internal DPP / cosine math).
    #[inline]
    fn get_rotated_unit_f32(&self, slot: usize) -> Vec<f32> {
        let scale = self.scales[slot];
        let row = self.int8_row(slot);
        let mut v: Vec<f32> = row.iter().map(|&q| (q as f32) * scale).collect();
        let mut out = vec![0.0f32; self.dim];
        if normalize_f32(&v, &mut out) {
            out
        } else {
            v.fill(0.0);
            v
        }
    }

    /// Alias of [`Self::get_vector_f32`].
    #[inline]
    pub fn get_vector(&self, item_uid: u64) -> Option<Vec<f32>> {
        self.get_vector_f32(item_uid)
    }

    /// Batch dequantized vector lookup for multiple alive `item_uids` (preserving first-seen order
    /// and deduplicating repeated UIDs; missing or tombstoned UIDs are omitted).
    pub fn get_vectors_batch(&self, item_uids: &[u64]) -> Vec<(u64, Vec<f32>)> {
        if item_uids.is_empty() {
            return Vec::new();
        }
        let mut seen = HashSet::with_capacity(item_uids.len());
        let mut out = Vec::with_capacity(item_uids.len());
        for &uid in item_uids {
            if !seen.insert(uid) {
                continue;
            }
            if let Some(vec) = self.get_vector_f32(uid) {
                out.push((uid, vec));
            }
        }
        out
    }

    /// Positive/negative visual recipe search (`VecRecipeMode::Linear`, backwards-compatible signature).
    pub fn recipe_search(
        &self,
        terms: &[VecRecipeTerm],
        text_vec_f32: Option<&[f32]>,
        text_weight: f32,
        exclude_term_uids: bool,
        opts: &VecSearchOptions<'_>,
    ) -> Result<VecRecipeSearchResult, String> {
        let v2_opts = VecSearchV2Options {
            base: opts.clone(),
            ..Default::default()
        };
        self.recipe_search_v2(
            terms,
            text_vec_f32,
            text_weight,
            exclude_term_uids,
            &VecRecipeOptions::default(),
            &v2_opts,
        )
    }

    /// Enhanced visual recipe search supporting:
    /// - `VecRecipeMode::Linear`: exact weighted centroid `Σ w_i v_i + w_t q_text`
    /// - `VecRecipeMode::Orthogonal`: Modified Gram-Schmidt QR tangent-space negative concept erasure
    ///   plus automatic multi-mode splitting (`max_modes <= 3`, MaxSim aggregation) to prevent
    ///   multi-style moodboards from collapsing to an unrelated mean!
    pub fn recipe_search_v2(
        &self,
        terms: &[VecRecipeTerm],
        text_vec_f32: Option<&[f32]>,
        text_weight: f32,
        exclude_term_uids: bool,
        recipe_opts: &VecRecipeOptions,
        opts: &VecSearchV2Options<'_>,
    ) -> Result<VecRecipeSearchResult, String> {
        if let Some(tv) = text_vec_f32 {
            if tv.len() != self.dim {
                return Err(format!(
                    "query dim {} does not match index dim {}",
                    tv.len(),
                    self.dim
                ));
            }
        }

        let mut missing_uids = Vec::new();
        let mut missing_seen: HashSet<u64> = HashSet::new();
        let mut excluded_uids: HashSet<u64> = if exclude_term_uids {
            HashSet::with_capacity(terms.len())
        } else {
            HashSet::new()
        };
        if let Some(ext_ex) = opts.exclude_uids {
            excluded_uids.extend(ext_ex.iter().copied());
        }

        // Collect rotated unit vectors in f64 directly from int8_row (isometric under orthogonal Q!)
        let mut all_terms_rot: Vec<(u64, f64, Vec<f64>)> = Vec::with_capacity(terms.len());
        for term in terms {
            if exclude_term_uids {
                excluded_uids.insert(term.item_uid);
            }
            let Some(&slot) = self
                .uid_to_slot
                .get(&term.item_uid)
                .filter(|&&s| self.is_alive(s))
            else {
                if missing_seen.insert(term.item_uid) {
                    missing_uids.push(term.item_uid);
                }
                continue;
            };
            if !term.weight.is_finite() || term.weight == 0.0 {
                continue;
            }
            let row = self.int8_row(slot);
            let mut norm_sq_i64 = 0i64;
            for &q in row {
                let qi = q as i64;
                norm_sq_i64 += qi * qi;
            }
            if norm_sq_i64 <= 0 {
                continue;
            }
            let inv_n = 1.0 / (norm_sq_i64 as f64).sqrt();
            let v_rot: Vec<f64> = row.iter().map(|&q| (q as f64) * inv_n).collect();
            all_terms_rot.push((term.item_uid, term.weight as f64, v_rot));
        }

        // Rotate optional text vector into the same FWHT space
        let text_rot_f64: Option<Vec<f64>> = if let Some(tv) = text_vec_f32 {
            if text_weight.is_finite() && text_weight != 0.0 {
                let mut u = vec![0.0f32; self.dim];
                if normalize_f32(tv, &mut u) {
                    let mut r = vec![0.0f32; self.dim];
                    self.rotator.rotate(&u, &mut r);
                    Some(r.into_iter().map(|x| x as f64).collect())
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };

        let merged_exclude = if excluded_uids.is_empty() {
            None
        } else {
            Some(&excluded_uids)
        };

        // Branch 1: Classic Linear mode (exact backwards compatibility)
        if recipe_opts.mode == VecRecipeMode::Linear {
            let mut acc = vec![0.0f64; self.dim];
            for (_, w, v) in &all_terms_rot {
                for (a, &x) in acc.iter_mut().zip(v.iter()) {
                    *a += x * (*w);
                }
            }
            if let Some(ref tr) = text_rot_f64 {
                let tw = text_weight as f64;
                for (a, &x) in acc.iter_mut().zip(tr.iter()) {
                    *a += x * tw;
                }
            }
            let norm_sq: f64 = acc.iter().map(|&x| x * x).sum();
            if !norm_sq.is_finite() || norm_sq <= 1e-12 {
                return Ok(VecRecipeSearchResult {
                    hits: Vec::new(),
                    missing_uids,
                    mode_count: 0,
                });
            }
            let inv = 1.0 / norm_sq.sqrt();
            let q_rot: Vec<f32> = acc.iter().map(|&x| (x * inv) as f32).collect();
            let hits = self.search_rotated_v2(&q_rot, opts, merged_exclude)?;
            return Ok(VecRecipeSearchResult {
                hits,
                missing_uids,
                mode_count: 1,
            });
        }

        // Branch 2: Orthogonal QR Null-Space Concept Erasure + Multi-Mode Anti-Mean-Collapse
        let mut pos_terms: Vec<(u64, f64, &Vec<f64>)> = Vec::new();
        let mut neg_terms: Vec<(u64, f64, &Vec<f64>)> = Vec::new();
        for (uid, w, v) in &all_terms_rot {
            if *w > 0.0 {
                pos_terms.push((*uid, *w, v));
            } else if *w < 0.0 {
                neg_terms.push((*uid, w.abs(), v));
            }
        }

        // Build orthonormal basis U_- of negative subspace via Modified Gram-Schmidt (2-pass re-ortho)
        let mut neg_basis: Vec<Vec<f64>> = Vec::with_capacity(neg_terms.len().min(16));
        let mut neg_weighted_sum = vec![0.0f64; self.dim];
        let mut neg_w_tot = 0.0f64;
        for &(_, w_abs, v) in &neg_terms {
            neg_w_tot += w_abs;
            for (dst, &x) in neg_weighted_sum.iter_mut().zip(v.iter()) {
                *dst += x * w_abs;
            }
            if neg_basis.len() < 16 {
                let mut u = v.clone();
                for _pass in 0..2 {
                    for b in &neg_basis {
                        let proj: f64 = u.iter().zip(b.iter()).map(|(a, c)| a * c).sum();
                        for (ui, &bi) in u.iter_mut().zip(b.iter()) {
                            *ui -= proj * bi;
                        }
                    }
                }
                let n2: f64 = u.iter().map(|&x| x * x).sum();
                if n2 > 1e-10 {
                    let inv = 1.0 / n2.sqrt();
                    for x in &mut u {
                        *x *= inv;
                    }
                    neg_basis.push(u);
                }
            }
        }
        if neg_w_tot > 1e-12 {
            let n2: f64 = neg_weighted_sum.iter().map(|&x| x * x).sum();
            if n2 > 1e-12 {
                let inv = 1.0 / n2.sqrt();
                for x in &mut neg_weighted_sum {
                    *x *= inv;
                }
            }
        }

        let gamma = (recipe_opts.erasure_gamma as f64).clamp(0.0, 1.0);
        let eta = (recipe_opts.repel_eta as f64).clamp(0.0, 0.5);
        let tw = if text_weight.is_finite() {
            text_weight as f64
        } else {
            0.0
        };

        let project_query = |base_pos: &[f64]| -> Option<Vec<f32>> {
            let mut q = base_pos.to_vec();
            if let Some(ref tr) = text_rot_f64 {
                for (qi, &ti) in q.iter_mut().zip(tr.iter()) {
                    *qi += tw * ti;
                }
            }
            // Project out negative concept subspace: `q <- q - gamma * U_- (U_-^T q)`
            if gamma > 0.0 && !neg_basis.is_empty() {
                for b in &neg_basis {
                    let proj: f64 = q.iter().zip(b.iter()).map(|(a, c)| a * c).sum();
                    for (qi, &bi) in q.iter_mut().zip(b.iter()) {
                        *qi -= gamma * proj * bi;
                    }
                }
            }
            // Gentle controlled repulsion along normalized negative centroid
            if eta > 0.0 && neg_w_tot > 1e-12 {
                for (qi, &ni) in q.iter_mut().zip(neg_weighted_sum.iter()) {
                    *qi -= eta * ni;
                }
            }
            let n2: f64 = q.iter().map(|&x| x * x).sum();
            if !n2.is_finite() || n2 <= 1e-10 {
                return None;
            }
            let inv = 1.0 / n2.sqrt();
            Some(q.into_iter().map(|x| (x * inv) as f32).collect())
        };

        // Determine whether multi-style positive terms should split into coherent sub-modes
        let max_modes = recipe_opts.max_modes.clamp(1, 6);
        let split_thresh = (recipe_opts.multi_mode_threshold as f64).clamp(-1.0, 0.99);
        let mut mode_queries: Vec<Vec<f32>> = Vec::new();

        if pos_terms.is_empty() {
            // Pure text + negative concept erasure
            if text_rot_f64.is_some() {
                let zero_pos = vec![0.0f64; self.dim];
                if let Some(q) = project_query(&zero_pos) {
                    mode_queries.push(q);
                }
            }
        } else {
            let mut min_pair_cos = 1.0f64;
            if pos_terms.len() >= 2 && max_modes >= 2 {
                for i in 0..pos_terms.len() {
                    for j in (i + 1)..pos_terms.len() {
                        let c: f64 = pos_terms[i]
                            .2
                            .iter()
                            .zip(pos_terms[j].2.iter())
                            .map(|(a, b)| a * b)
                            .sum();
                        if c < min_pair_cos {
                            min_pair_cos = c;
                        }
                    }
                }
            }

            if pos_terms.len() >= 2 && max_modes >= 2 && min_pair_cos < split_thresh {
                // Deterministic furthest-point seeding to preserve distinct visual modes (anti-mean-collapse)
                let mut seed_indices: Vec<usize> = Vec::with_capacity(max_modes);
                // First seed: highest weight, tie-break lowest UID
                let first_seed = pos_terms
                    .iter()
                    .enumerate()
                    .max_by(|(_, a), (_, b)| a.1.total_cmp(&b.1).then_with(|| b.0.cmp(&a.0)))
                    .map(|(i, _)| i)
                    .unwrap_or(0);
                seed_indices.push(first_seed);

                while seed_indices.len() < max_modes && seed_indices.len() < pos_terms.len() {
                    let mut best_cand: Option<(usize, f64)> = None;
                    for i in 0..pos_terms.len() {
                        if seed_indices.contains(&i) {
                            continue;
                        }
                        let mut max_sim_to_seeds = f64::NEG_INFINITY;
                        for &si in &seed_indices {
                            let c: f64 = pos_terms[i]
                                .2
                                .iter()
                                .zip(pos_terms[si].2.iter())
                                .map(|(a, b)| a * b)
                                .sum();
                            if c > max_sim_to_seeds {
                                max_sim_to_seeds = c;
                            }
                        }
                        if max_sim_to_seeds < split_thresh {
                            let is_better = match best_cand {
                                None => true,
                                Some((bi, bsim)) => {
                                    max_sim_to_seeds < bsim - 1e-9
                                        || ((max_sim_to_seeds - bsim).abs() <= 1e-9
                                            && pos_terms[i].0 < pos_terms[bi].0)
                                }
                            };
                            if is_better {
                                best_cand = Some((i, max_sim_to_seeds));
                            }
                        }
                    }
                    match best_cand {
                        Some((next_s, _)) => seed_indices.push(next_s),
                        None => break,
                    }
                }

                // Assign each positive term to its nearest seed and compute per-mode unit centroid
                let mut mode_acc: Vec<Vec<f64>> = vec![vec![0.0f64; self.dim]; seed_indices.len()];
                for (_, w, v) in &pos_terms {
                    let mut best_m = 0usize;
                    let mut best_c = f64::NEG_INFINITY;
                    for (m_idx, &si) in seed_indices.iter().enumerate() {
                        let c: f64 = v
                            .iter()
                            .zip(pos_terms[si].2.iter())
                            .map(|(a, b)| a * b)
                            .sum();
                        if c > best_c {
                            best_c = c;
                            best_m = m_idx;
                        }
                    }
                    for (dst, &x) in mode_acc[best_m].iter_mut().zip(v.iter()) {
                        *dst += x * (*w);
                    }
                }
                for acc in mode_acc {
                    let n2: f64 = acc.iter().map(|&x| x * x).sum();
                    if n2 > 1e-12 {
                        let inv = 1.0 / n2.sqrt();
                        let unit: Vec<f64> = acc.into_iter().map(|x| x * inv).collect();
                        if let Some(q) = project_query(&unit) {
                            mode_queries.push(q);
                        }
                    }
                }
            } else {
                // Single coherent positive mode
                let mut acc = vec![0.0f64; self.dim];
                for (_, w, v) in &pos_terms {
                    for (dst, &x) in acc.iter_mut().zip(v.iter()) {
                        *dst += x * (*w);
                    }
                }
                let n2: f64 = acc.iter().map(|&x| x * x).sum();
                if n2 > 1e-12 {
                    let inv = 1.0 / n2.sqrt();
                    for x in &mut acc {
                        *x *= inv;
                    }
                    if let Some(q) = project_query(&acc) {
                        mode_queries.push(q);
                    }
                }
            }
        }

        if mode_queries.is_empty() {
            return Ok(VecRecipeSearchResult {
                hits: Vec::new(),
                missing_uids,
                mode_count: 0,
            });
        }

        if mode_queries.len() == 1 {
            let hits = self.search_rotated_v2(&mode_queries[0], opts, merged_exclude)?;
            return Ok(VecRecipeSearchResult {
                hits,
                missing_uids,
                mode_count: 1,
            });
        }

        // Multi-mode MaxSim aggregation (no mean collapse!)
        let mode_count = mode_queries.len();
        let mut sub_opts = opts.clone();
        sub_opts.dpp = None; // apply optional DPP once after MaxSim merge
        sub_opts.base.fts_ranked = None;
        sub_opts.lexical_scores = None;
        sub_opts.base.top_k = opts.base.top_k.max(64).min(20_000);

        let mut max_scores: HashMap<u64, f32> = HashMap::new();
        for mq in &mode_queries {
            let sub_hits = self.search_rotated_v2(mq, &sub_opts, merged_exclude)?;
            for h in sub_hits {
                let s = h.cosine.unwrap_or(h.score);
                max_scores
                    .entry(h.item_uid)
                    .and_modify(|prev| {
                        if s > *prev {
                            *prev = s;
                        }
                    })
                    .or_insert(s);
            }
        }

        let mut merged_fine: Vec<(u64, f32)> = max_scores.into_iter().collect();
        merged_fine.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

        let hits = self.finalize_ranked_hits(merged_fine, opts, merged_exclude);
        Ok(VecRecipeSearchResult {
            hits,
            missing_uids,
            mode_count,
        })
    }

    /// Pure-Rust Shared Nearest Neighbor (SNN) + deterministic weighted Leiden graph clustering.
    ///
    /// - When `item_uids` is empty, clusters all alive non-zero vectors (optionally restricted by `allowed_uids`).
    /// - 100% permutation-invariant, avoids `O(N^2)` dense matrices for large `N` via parallel RaBitQ candidate search.
    pub fn cluster_graph(
        &self,
        item_uids: &[u64],
        cfg: &ClusterGraphConfig,
    ) -> ClusterGraphResult {
        let mut unique_uids: Vec<u64> = if item_uids.is_empty() {
            self.uid_to_slot
                .iter()
                .filter_map(|(&u, &s)| self.is_alive(s).then_some(u))
                .collect()
        } else {
            item_uids.to_vec()
        };
        unique_uids.sort_unstable();
        unique_uids.dedup();

        if unique_uids.is_empty() {
            return ClusterGraphResult {
                clusters: Vec::new(),
                unclustered_uids: Vec::new(),
                members: Vec::new(),
            };
        }
        let min_cluster_size = cfg.min_cluster_size.max(2);
        if cfg.max_clusters == 0 || unique_uids.len() < min_cluster_size {
            let members = unique_uids
                .iter()
                .map(|&uid| ClusterGraphMember {
                    item_uid: uid,
                    cluster_id: 0,
                    rank_in_cluster: 0,
                    member_score: 0.0,
                    cluster_avg_score: 0.0,
                })
                .collect();
            return ClusterGraphResult {
                clusters: Vec::new(),
                unclustered_uids: unique_uids,
                members,
            };
        }

        let min_cos = if cfg.min_cosine.is_finite() {
            cfg.min_cosine.clamp(0.0, 0.999)
        } else {
            0.55
        };
        let knn_k = cfg.knn_k.clamp(2, 64);

        let mut active_uids: Vec<u64> = Vec::with_capacity(unique_uids.len());
        let mut active_slots: Vec<usize> = Vec::with_capacity(unique_uids.len());
        let mut unclustered: Vec<u64> = Vec::new();

        for uid in unique_uids {
            let Some(&slot) = self.uid_to_slot.get(&uid) else {
                unclustered.push(uid);
                continue;
            };
            if !self.is_alive(slot) {
                unclustered.push(uid);
                continue;
            }
            let row = self.int8_row(slot);
            if !row.iter().any(|&q| q != 0) {
                unclustered.push(uid);
                continue;
            }
            active_uids.push(uid);
            active_slots.push(slot);
        }

        let m = active_slots.len();
        if m < min_cluster_size {
            unclustered.extend(active_uids);
            unclustered.sort_unstable();
            let members = unclustered
                .iter()
                .map(|&uid| ClusterGraphMember {
                    item_uid: uid,
                    cluster_id: 0,
                    rank_in_cluster: 0,
                    member_score: 0.0,
                    cluster_avg_score: 0.0,
                })
                .collect();
            return ClusterGraphResult {
                clusters: Vec::new(),
                unclustered_uids: unclustered,
                members,
            };
        }

        // Build sparse directed Top-K cosine neighbor lists
        let knn_lists: Vec<Vec<(usize, f32)>> = if m <= 4096 {
            let scan_one = |i: usize| -> Vec<(usize, f32)> {
                let row_i = self.int8_row(active_slots[i]);
                let mut nbrs: Vec<(usize, f32)> = Vec::new();
                for j in 0..m {
                    if i == j {
                        continue;
                    }
                    let c = cosine_i8_i8(row_i, self.int8_row(active_slots[j]));
                    if c >= min_cos {
                        nbrs.push((j, c));
                    }
                }
                if nbrs.len() > knn_k {
                    nbrs.select_nth_unstable_by(knn_k, |a, b| {
                        b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0))
                    });
                    nbrs.truncate(knn_k);
                }
                nbrs.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                nbrs
            };
            if m >= 128 {
                (0..m).into_par_iter().map(scan_one).collect()
            } else {
                (0..m).map(scan_one).collect()
            }
        } else {
            // Large scale (> 4k..100k): parallel 4-bit RaBitQ coarse top-C inside active set -> exact INT8 kNN
            let mut slot_to_local: HashMap<usize, usize> = HashMap::with_capacity(m);
            for (li, &sl) in active_slots.iter().enumerate() {
                slot_to_local.insert(sl, li);
            }
            let wpb = self.words_per_bin;
            // Pack normalized sign bits & RaBitQ zero-centroid factors for active subset
            let mut sub_bits = vec![0u64; m * wpb];
            let mut sub_factors = vec![[0.0f32; 2]; m];
            for (li, &sl) in active_slots.iter().enumerate() {
                let v_rot = self.get_rotated_unit_f32(sl);
                let (fr, pop) = encode_rabitq_residual(
                    &v_rot,
                    None,
                    wpb,
                    &mut sub_bits[li * wpb..(li + 1) * wpb],
                );
                sub_factors[li] = [fr, pop];
            }
            let coarse_cap = (knn_k * 6).clamp(64, 256).min(m);
            (0..m)
                .into_par_iter()
                .map(|i| {
                    let q_rot = self.get_rotated_unit_f32(active_slots[i]);
                    let rq = RabitqQuery4Bit::from_rotated_unit(q_rot, wpb);
                    let mut ests: Vec<(f32, usize)> = Vec::with_capacity(m);
                    for j in 0..m {
                        if i == j {
                            continue;
                        }
                        let [fr, pop] = sub_factors[j];
                        let est = rq.estimate_dot(&sub_bits[j * wpb..(j + 1) * wpb], fr, pop, 0.0);
                        ests.push((est, j));
                    }
                    if ests.len() > coarse_cap {
                        ests.select_nth_unstable_by(coarse_cap, |a, b| {
                            b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1))
                        });
                        ests.truncate(coarse_cap);
                    }
                    let row_i = self.int8_row(active_slots[i]);
                    let mut nbrs: Vec<(usize, f32)> = Vec::new();
                    for (_, j) in ests {
                        let c = cosine_i8_i8(row_i, self.int8_row(active_slots[j]));
                        if c >= min_cos {
                            nbrs.push((j, c));
                        }
                    }
                    if nbrs.len() > knn_k {
                        nbrs.select_nth_unstable_by(knn_k, |a, b| {
                            b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0))
                        });
                        nbrs.truncate(knn_k);
                    }
                    nbrs.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                    nbrs
                })
                .collect()
        };

        let adj = build_snn_graph(&knn_lists, min_cos, cfg.use_snn);
        let comm = run_leiden(&adj, cfg.resolution);

        let mut groups: HashMap<usize, Vec<usize>> = HashMap::new();
        for (i, &c) in comm.iter().enumerate() {
            groups.entry(c).or_default().push(i);
        }

        // Compute medoids & intra-cluster cosine scores
        struct ScoredCluster {
            cluster: VecCluster,
            member_scores: Vec<(u64, f32)>,
        }
        let mut raw: Vec<ScoredCluster> = Vec::new();
        for (_, members) in groups {
            if members.len() < min_cluster_size {
                for idx in members {
                    unclustered.push(active_uids[idx]);
                }
                continue;
            }
            let k = members.len();
            let mut sum_per_member = vec![0.0f64; k];
            let mut total_pair_cos = 0.0f64;
            let mut pair_count = 0usize;

            if k <= 256 {
                for a in 0..k {
                    let ra = self.int8_row(active_slots[members[a]]);
                    for b in (a + 1)..k {
                        let rb = self.int8_row(active_slots[members[b]]);
                        let c = cosine_i8_i8(ra, rb).clamp(-1.0, 1.0) as f64;
                        sum_per_member[a] += c;
                        sum_per_member[b] += c;
                        total_pair_cos += c;
                        pair_count += 1;
                    }
                }
            } else {
                // O(k * dim) centroid approximation for huge clusters (>256 members)
                let mut cent = vec![0.0f64; self.dim];
                for &mi in &members {
                    let v = self.get_rotated_unit_f32(active_slots[mi]);
                    for (dst, &x) in cent.iter_mut().zip(v.iter()) {
                        *dst += x as f64;
                    }
                }
                let n2: f64 = cent.iter().map(|&x| x * x).sum();
                let inv = if n2 > 1e-12 { 1.0 / n2.sqrt() } else { 0.0 };
                let cent_f32: Vec<f32> = cent.into_iter().map(|x| (x * inv) as f32).collect();
                for (pos, &mi) in members.iter().enumerate() {
                    let sl = active_slots[mi];
                    let c = dot_f32_i8_fast(&cent_f32, self.int8_row(sl), self.scales[sl])
                        .clamp(-1.0, 1.0) as f64;
                    sum_per_member[pos] = c * ((k - 1) as f64);
                    total_pair_cos += c;
                }
                pair_count = k;
            }

            let denom = (k - 1).max(1) as f64;
            let mut scored_members: Vec<(u64, f64)> = members
                .iter()
                .enumerate()
                .map(|(pos, &idx)| (active_uids[idx], sum_per_member[pos] / denom))
                .collect();
            scored_members.sort_by(|a, b| {
                if (a.1 - b.1).abs() <= 1e-9 {
                    a.0.cmp(&b.0)
                } else {
                    b.1.total_cmp(&a.1)
                }
            });

            let uids_out: Vec<u64> = scored_members.iter().map(|&(u, _)| u).collect();
            let centroid_uid = uids_out[0];
            let avg_score = if pair_count > 0 {
                (total_pair_cos / (pair_count as f64)) as f32
            } else {
                0.0
            };
            let member_scores: Vec<(u64, f32)> = scored_members
                .into_iter()
                .map(|(u, s)| (u, s as f32))
                .collect();
            raw.push(ScoredCluster {
                cluster: VecCluster {
                    uids: uids_out,
                    centroid_uid,
                    avg_score,
                },
                member_scores,
            });
        }

        raw.sort_by(|a, b| {
            b.cluster
                .uids
                .len()
                .cmp(&a.cluster.uids.len())
                .then_with(|| b.cluster.avg_score.total_cmp(&a.cluster.avg_score))
                .then_with(|| a.cluster.centroid_uid.cmp(&b.cluster.centroid_uid))
        });

        if raw.len() > cfg.max_clusters {
            for dropped in raw.drain(cfg.max_clusters..) {
                unclustered.extend(dropped.cluster.uids);
            }
        }
        unclustered.sort_unstable();

        let mut clusters = Vec::with_capacity(raw.len());
        let mut flat_members = Vec::with_capacity(m + unclustered.len());
        for (c_idx, sc) in raw.into_iter().enumerate() {
            let cid = (c_idx + 1) as u32;
            let c_avg = sc.cluster.avg_score;
            for (rank, (uid, m_score)) in sc.member_scores.into_iter().enumerate() {
                flat_members.push(ClusterGraphMember {
                    item_uid: uid,
                    cluster_id: cid,
                    rank_in_cluster: (rank + 1) as u32,
                    member_score: m_score,
                    cluster_avg_score: c_avg,
                });
            }
            clusters.push(sc.cluster);
        }
        for &uid in &unclustered {
            flat_members.push(ClusterGraphMember {
                item_uid: uid,
                cluster_id: 0,
                rank_in_cluster: 0,
                member_score: 0.0,
                cluster_avg_score: 0.0,
            });
        }

        ClusterGraphResult {
            clusters,
            unclustered_uids: unclustered,
            members: flat_members,
        }
    }

    /// Deterministic greedy cohesion clustering of a subset of `item_uids` (e.g. Moodboard cards).
    pub fn cluster_uids(
        &self,
        item_uids: &[u64],
        threshold: f32,
        max_clusters: usize,
    ) -> VecClusterResult {
        if item_uids.is_empty() {
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: Vec::new(),
            };
        }
        let mut unique_uids: Vec<u64> = item_uids.to_vec();
        unique_uids.sort_unstable();
        unique_uids.dedup();
        if max_clusters == 0 || unique_uids.len() < 2 {
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: unique_uids,
            };
        }
        let thresh = if threshold.is_finite() {
            threshold.clamp(0.0, 1.0)
        } else {
            0.72
        };

        let mut active_uids: Vec<u64> = Vec::with_capacity(unique_uids.len());
        let mut active_slots: Vec<usize> = Vec::with_capacity(unique_uids.len());
        let mut unclustered: Vec<u64> = Vec::new();

        for uid in unique_uids {
            let Some(&slot) = self.uid_to_slot.get(&uid) else {
                unclustered.push(uid);
                continue;
            };
            if !self.is_alive(slot) {
                unclustered.push(uid);
                continue;
            }
            let row = self.int8_row(slot);
            if !row.iter().any(|&q| q != 0) {
                unclustered.push(uid);
                continue;
            }
            active_uids.push(uid);
            active_slots.push(slot);
        }

        let m = active_slots.len();
        if m < 2 {
            unclustered.extend(active_uids);
            unclustered.sort_unstable();
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: unclustered,
            };
        }

        let use_hamming = m > 1024;
        let wpb = self.words_per_bin;
        let max_hamming = coarse_hamming_limit(self.dim, thresh);
        let mut active_bits: Vec<u64> = Vec::new();
        let mut is_skewed: Vec<bool> = Vec::new();
        if use_hamming {
            active_bits.resize(m * wpb, 0);
            is_skewed.reserve_exact(m);
            let skew_lo = (self.dim * 15) / 100;
            let skew_hi = (self.dim * 85) / 100;
            for (i, &slot) in active_slots.iter().enumerate() {
                let dst = &mut active_bits[i * wpb..(i + 1) * wpb];
                let ones = if self.ivf_k > 0 && slot < self.ivf_bucketed_slots {
                    pack_sign_bits_from_i8(self.int8_row(slot), wpb, dst)
                } else {
                    let b_slice = &self.bits[slot * wpb..(slot + 1) * wpb];
                    dst.copy_from_slice(b_slice);
                    b_slice.iter().map(|w| w.count_ones() as usize).sum()
                };
                is_skewed.push(ones < skew_lo || ones > skew_hi);
            }
        }

        let scan_row = |i: usize| -> Vec<(usize, usize, f32)> {
            let row_i = self.int8_row(active_slots[i]);
            let mut local = Vec::new();
            for j in (i + 1)..m {
                if use_hamming && !is_skewed[i] && !is_skewed[j] {
                    let bi = &active_bits[i * wpb..(i + 1) * wpb];
                    let bj = &active_bits[j * wpb..(j + 1) * wpb];
                    if hamming_words(bi, bj) > max_hamming {
                        continue;
                    }
                }
                let cos = cosine_i8_i8(row_i, self.int8_row(active_slots[j]));
                if cos >= thresh {
                    local.push((i, j, cos));
                }
            }
            local
        };

        let mut edges: Vec<(usize, usize, f32)> = if m >= 128 {
            (0..m).into_par_iter().flat_map(scan_row).collect()
        } else {
            (0..m).flat_map(scan_row).collect()
        };

        let mut adj: Vec<Vec<usize>> = vec![Vec::new(); m];
        for &(i, j, _cos) in &edges {
            adj[i].push(j);
            adj[j].push(i);
        }

        edges.sort_by(|a, b| {
            if (a.2 - b.2).abs() <= 1e-9 {
                a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1))
            } else {
                b.2.total_cmp(&a.2)
            }
        });

        let mut assigned = vec![false; m];
        let mut raw_clusters: Vec<VecCluster> = Vec::new();
        let mut in_candidates = vec![false; m];
        let mut cand_sum = vec![0.0f64; m];
        let mut candidates: Vec<usize> = Vec::new();

        for &(seed_a, seed_b, _seed_cos) in &edges {
            if assigned[seed_a] || assigned[seed_b] {
                continue;
            }
            assigned[seed_a] = true;
            assigned[seed_b] = true;
            let mut members: Vec<usize> = vec![seed_a, seed_b];

            candidates.clear();
            let row_a = self.int8_row(active_slots[seed_a]);
            let row_b = self.int8_row(active_slots[seed_b]);
            for &nbr in adj[seed_a].iter().chain(adj[seed_b].iter()) {
                if assigned[nbr] || in_candidates[nbr] {
                    continue;
                }
                in_candidates[nbr] = true;
                let row_n = self.int8_row(active_slots[nbr]);
                cand_sum[nbr] = (cosine_i8_i8(row_n, row_a) as f64)
                    + (cosine_i8_i8(row_n, row_b) as f64);
                candidates.push(nbr);
            }

            loop {
                let cluster_len = members.len() as f64;
                let mut best_cand: Option<(usize, f64)> = None;
                for &c in &candidates {
                    if assigned[c] {
                        continue;
                    }
                    let avg = cand_sum[c] / cluster_len;
                    if avg + 1e-9 < (thresh as f64) {
                        continue;
                    }
                    let is_better = match best_cand {
                        None => true,
                        Some((bi, bavg)) => {
                            avg > bavg + 1e-9
                                || ((avg - bavg).abs() <= 1e-9 && active_uids[c] < active_uids[bi])
                        }
                    };
                    if is_better {
                        best_cand = Some((c, avg));
                    }
                }

                let Some((next_member, _)) = best_cand else {
                    break;
                };

                assigned[next_member] = true;
                let row_new = self.int8_row(active_slots[next_member]);
                for &c in &candidates {
                    if !assigned[c] {
                        cand_sum[c] +=
                            cosine_i8_i8(self.int8_row(active_slots[c]), row_new) as f64;
                    }
                }
                members.push(next_member);
                for &nbr in &adj[next_member] {
                    if assigned[nbr] || in_candidates[nbr] {
                        continue;
                    }
                    in_candidates[nbr] = true;
                    let row_n = self.int8_row(active_slots[nbr]);
                    let mut s = 0.0f64;
                    for &mem in &members {
                        s += cosine_i8_i8(row_n, self.int8_row(active_slots[mem])) as f64;
                    }
                    cand_sum[nbr] = s;
                    candidates.push(nbr);
                }
            }

            for &c in &candidates {
                in_candidates[c] = false;
                cand_sum[c] = 0.0;
            }

            let k = members.len();
            let mut sum_per_member = vec![0.0f64; k];
            let mut total_pair_cos = 0.0f64;
            let mut pair_count = 0usize;
            for a in 0..k {
                let ra = self.int8_row(active_slots[members[a]]);
                for b in (a + 1)..k {
                    let rb = self.int8_row(active_slots[members[b]]);
                    let c = cosine_i8_i8(ra, rb).clamp(-1.0, 1.0) as f64;
                    sum_per_member[a] += c;
                    sum_per_member[b] += c;
                    total_pair_cos += c;
                    pair_count += 1;
                }
            }
            let denom = (k - 1) as f64;
            let mut scored_members: Vec<(u64, f64)> = members
                .iter()
                .enumerate()
                .map(|(pos, &idx)| (active_uids[idx], sum_per_member[pos] / denom))
                .collect();
            scored_members.sort_by(|a, b| {
                if (a.1 - b.1).abs() <= 1e-9 {
                    a.0.cmp(&b.0)
                } else {
                    b.1.total_cmp(&a.1)
                }
            });

            let uids_out: Vec<u64> = scored_members.iter().map(|&(u, _)| u).collect();
            let centroid_uid = uids_out[0];
            let avg_score = if pair_count > 0 {
                (total_pair_cos / (pair_count as f64)) as f32
            } else {
                0.0
            };
            raw_clusters.push(VecCluster {
                uids: uids_out,
                centroid_uid,
                avg_score,
            });
        }

        for i in 0..m {
            if !assigned[i] {
                unclustered.push(active_uids[i]);
            }
        }

        raw_clusters.sort_by(|a, b| {
            b.uids
                .len()
                .cmp(&a.uids.len())
                .then_with(|| b.avg_score.total_cmp(&a.avg_score))
                .then_with(|| a.centroid_uid.cmp(&b.centroid_uid))
        });

        if raw_clusters.len() > max_clusters {
            for dropped in raw_clusters.drain(max_clusters..) {
                unclustered.extend(dropped.uids);
            }
        }
        unclustered.sort_unstable();

        VecClusterResult {
            clusters: raw_clusters,
            unclustered_uids: unclustered,
        }
    }

    /// Find semantically near-duplicate clusters directly over rotated quantized vectors.
    pub fn find_near_duplicates(
        &self,
        threshold: f32,
        max_groups: usize,
        allowed_uids: Option<&HashSet<u64>>,
    ) -> Vec<Vec<(u64, f32)>> {
        const MAX_EDGES_PER_NODE: usize = 32;
        const MAX_GROUP_SIZE: usize = 64;
        const EXACT_ALL_PAIRS_CAP: usize = 65_536;

        if max_groups == 0 || self.uid_to_slot.len() < 2 {
            return Vec::new();
        }
        if let Some(allowed) = allowed_uids {
            if allowed.len() < 2 {
                return Vec::new();
            }
        }

        let thresh = threshold.clamp(0.0, 1.0);
        let wpb = self.words_per_bin;
        let expected_n = match allowed_uids {
            Some(a) => a.len().min(self.uid_to_slot.len()),
            None => self.uid_to_slot.len(),
        };

        let mut active_slots: Vec<usize> = Vec::with_capacity(expected_n);
        for slot in 0..self.uids.len() {
            if !self.is_alive(slot) {
                continue;
            }
            if let Some(allowed) = allowed_uids {
                if !allowed.contains(&self.uids[slot]) {
                    continue;
                }
            }
            active_slots.push(slot);
        }
        let n = active_slots.len();
        if n < 2 {
            return Vec::new();
        }

        let mut active_bits: Vec<u64> = vec![0u64; n * wpb];
        let mut is_skewed: Vec<bool> = Vec::with_capacity(n);
        let skew_lo = (self.dim * 15) / 100;
        let skew_hi = (self.dim * 85) / 100;
        for (i, &slot) in active_slots.iter().enumerate() {
            let dst = &mut active_bits[i * wpb..(i + 1) * wpb];
            let ones = if self.ivf_k > 0 && slot < self.ivf_bucketed_slots {
                pack_sign_bits_from_i8(self.int8_row(slot), wpb, dst)
            } else {
                let b_slice = &self.bits[slot * wpb..(slot + 1) * wpb];
                dst.copy_from_slice(b_slice);
                b_slice.iter().map(|w| w.count_ones() as usize).sum()
            };
            is_skewed.push(ones < skew_lo || ones > skew_hi);
        }

        let max_hamming = coarse_hamming_limit(self.dim, thresh);

        let mut edges: Vec<(usize, usize, f32)> = if n <= EXACT_ALL_PAIRS_CAP {
            let scan_row = |i: usize| -> Vec<(usize, usize, f32)> {
                let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                let skewed_i = is_skewed[i];
                let mut row_i_cache: Option<&[i8]> = None;
                let mut local: Vec<(usize, f32)> = Vec::new();

                for j in (i + 1)..n {
                    if !skewed_i && !is_skewed[j] {
                        let bits_j = &active_bits[j * wpb..(j + 1) * wpb];
                        if hamming_words(bits_i, bits_j) > max_hamming {
                            continue;
                        }
                    }
                    let row_i = *row_i_cache.get_or_insert_with(|| self.int8_row(active_slots[i]));
                    let row_j = self.int8_row(active_slots[j]);
                    let cos = cosine_i8_i8(row_i, row_j);
                    if cos >= thresh {
                        local.push((j, cos));
                        if local.len() >= MAX_EDGES_PER_NODE * 2 {
                            local.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                            local.truncate(MAX_EDGES_PER_NODE);
                        }
                    }
                }
                if local.len() > MAX_EDGES_PER_NODE {
                    local.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                    local.truncate(MAX_EDGES_PER_NODE);
                }
                local.into_iter().map(|(j, cos)| (i, j, cos)).collect()
            };

            if n >= 256 {
                (0..n).into_par_iter().flat_map(scan_row).collect()
            } else {
                (0..n).flat_map(scan_row).collect()
            }
        } else {
            let bits_per_key: usize = if thresh >= 0.90 { 10 } else { 8 };
            let num_tables: usize = 24;
            let num_buckets = 1usize << bits_per_key;
            let dim = self.dim;

            (0..num_tables)
                .into_par_iter()
                .flat_map(|tbl| {
                    let mut bit_pos = Vec::with_capacity(bits_per_key);
                    let mut seed = (tbl as u64).wrapping_add(1).wrapping_mul(0x9E37_79B9_7F4A_7C15);
                    for _ in 0..bits_per_key {
                        seed ^= seed >> 30;
                        seed = seed.wrapping_mul(0xBF58_476D_1CE4_E5B9);
                        seed ^= seed >> 27;
                        seed = seed.wrapping_mul(0x94D0_49BB_1331_11EB);
                        seed ^= seed >> 31;
                        bit_pos.push((seed as usize) % dim);
                    }

                    let mut buckets: Vec<Vec<usize>> = vec![Vec::new(); num_buckets];
                    for i in 0..n {
                        let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                        let mut key = 0usize;
                        for (b_idx, &pos) in bit_pos.iter().enumerate() {
                            if ((bits_i[pos >> 6] >> (pos & 63)) & 1) != 0 {
                                key |= 1usize << b_idx;
                            }
                        }
                        buckets[key].push(i);
                    }

                    let mut tbl_edges: Vec<(usize, usize, f32)> = Vec::new();
                    for bucket in buckets {
                        let blen = bucket.len();
                        if blen < 2 {
                            continue;
                        }
                        let stride_cap = if blen > 1024 { 256 } else { blen };
                        for a_pos in 0..blen {
                            let i = bucket[a_pos];
                            let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                            let skewed_i = is_skewed[i];
                            let mut row_i_cache: Option<&[i8]> = None;
                            let mut hits_for_i = 0usize;
                            let end_pos = (a_pos + 1 + stride_cap).min(blen);
                            for &j in &bucket[(a_pos + 1)..end_pos] {
                                if !skewed_i && !is_skewed[j] {
                                    let bits_j = &active_bits[j * wpb..(j + 1) * wpb];
                                    if hamming_words(bits_i, bits_j) > max_hamming {
                                        continue;
                                    }
                                }
                                let row_i = *row_i_cache
                                    .get_or_insert_with(|| self.int8_row(active_slots[i]));
                                let row_j = self.int8_row(active_slots[j]);
                                let cos = cosine_i8_i8(row_i, row_j);
                                if cos >= thresh {
                                    let (u, v) = if i < j { (i, j) } else { (j, i) };
                                    tbl_edges.push((u, v, cos));
                                    hits_for_i += 1;
                                    if hits_for_i >= MAX_EDGES_PER_NODE {
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    tbl_edges
                })
                .collect()
        };

        if edges.is_empty() {
            return Vec::new();
        }

        edges.sort_by(|a, b| {
            b.2.total_cmp(&a.2)
                .then_with(|| a.0.cmp(&b.0))
                .then_with(|| a.1.cmp(&b.1))
        });

        let mut parent: Vec<usize> = (0..n).collect();
        let mut comp_size: Vec<usize> = vec![1; n];
        for &(i, j, _cos) in &edges {
            let ra = dsu_find(&mut parent, i);
            let rb = dsu_find(&mut parent, j);
            if ra != rb && comp_size[ra] + comp_size[rb] <= MAX_GROUP_SIZE {
                if comp_size[ra] >= comp_size[rb] {
                    parent[rb] = ra;
                    comp_size[ra] += comp_size[rb];
                } else {
                    parent[ra] = rb;
                    comp_size[rb] += comp_size[ra];
                }
            }
        }

        let mut comp_members: HashMap<usize, Vec<usize>> = HashMap::new();
        for i in 0..n {
            let root = dsu_find(&mut parent, i);
            if comp_size[root] >= 2 {
                comp_members.entry(root).or_default().push(i);
            }
        }

        let mut scored_groups: Vec<(f32, Vec<(u64, f32)>)> = Vec::with_capacity(comp_members.len());
        for (_, members) in comp_members {
            let m = members.len();
            if m < 2 {
                continue;
            }
            let mut sum_per_member = vec![0.0f64; m];
            let mut total_pair_cos = 0.0f64;
            let mut pair_count = 0usize;
            for a in 0..m {
                let row_a = self.int8_row(active_slots[members[a]]);
                for b in (a + 1)..m {
                    let row_b = self.int8_row(active_slots[members[b]]);
                    let c = cosine_i8_i8(row_a, row_b).clamp(0.0, 1.0) as f64;
                    sum_per_member[a] += c;
                    sum_per_member[b] += c;
                    total_pair_cos += c;
                    pair_count += 1;
                }
            }
            let denom = (m - 1) as f64;
            let mut group: Vec<(u64, f32)> = Vec::with_capacity(m);
            for (k, &idx) in members.iter().enumerate() {
                let uid = self.uids[active_slots[idx]];
                let member_score = (sum_per_member[k] / denom) as f32;
                group.push((uid, member_score));
            }
            group.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            let avg_group = if pair_count > 0 {
                (total_pair_cos / (pair_count as f64)) as f32
            } else {
                0.0
            };
            scored_groups.push((avg_group, group));
        }

        scored_groups.sort_by(|a, b| {
            b.0.total_cmp(&a.0)
                .then_with(|| b.1.len().cmp(&a.1.len()))
                .then_with(|| a.1[0].0.cmp(&b.1[0].0))
        });
        scored_groups.truncate(max_groups);
        scored_groups.into_iter().map(|(_, g)| g).collect()
    }

    /// Tombstone (mark deleted) existing `item_uid` entries in O(K) and durably append
    /// CRC32-protected `OP_DELETE` (`VWD1`) tombstone records to `wal.bin`.
    pub fn remove_batch(&mut self, item_uids: &[u64]) -> usize {
        let mut removed_uids: Vec<u64> = Vec::new();
        for &uid in item_uids {
            if let Some(slot) = self.uid_to_slot.remove(&uid) {
                self.set_alive(slot, false);
                removed_uids.push(uid);
            }
        }
        let removed = removed_uids.len();
        if removed == 0 {
            return 0;
        }

        let mut wal_buf = Vec::with_capacity(removed * WAL_DEL_REC_SIZE);
        for uid in &removed_uids {
            let rec_start = wal_buf.len();
            wal_buf.extend_from_slice(WAL_DEL_MAGIC);
            wal_buf.extend_from_slice(&uid.to_le_bytes());
            let crc = crc32_ieee(&wal_buf[rec_start..]);
            wal_buf.extend_from_slice(&crc.to_le_bytes());
        }

        let wal_path = self.dir.join("wal.bin");
        if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&wal_path) {
            if f.write_all(&wal_buf).is_ok() {
                let _ = f.sync_data();
            }
        }
        self.wal_delete_ops += removed;

        let wal_pending = self.uids.len().saturating_sub(self.base_slots) + self.wal_delete_ops;
        if wal_pending >= WAL_COMPACT_THRESHOLD {
            let _ = self.compact();
        }
        removed
    }

    #[inline]
    fn ensure_alive_capacity(&mut self, slots: usize) {
        let need_words = slots.div_ceil(64);
        if self.alive_bits.len() < need_words {
            self.alive_bits.resize(need_words, 0);
        }
    }

    #[inline]
    fn set_alive(&mut self, slot: usize, alive: bool) {
        let w = slot >> 6;
        let mask = 1u64 << (slot & 63);
        if alive {
            self.alive_bits[w] |= mask;
        } else {
            self.alive_bits[w] &= !mask;
        }
    }

    #[inline]
    fn is_alive(&self, slot: usize) -> bool {
        let w = slot >> 6;
        let mask = 1u64 << (slot & 63);
        (self.alive_bits[w] & mask) != 0
    }

    #[inline]
    fn int8_row(&self, slot: usize) -> &[i8] {
        if slot < self.base_slots {
            let off = slot * self.dim;
            &self.mmap_int8.as_i8_slice()[off..off + self.dim]
        } else {
            let rel = (slot - self.base_slots) * self.dim;
            &self.wal_int8[rel..rel + self.dim]
        }
    }

    fn wal_record_size_v2(&self) -> usize {
        // magic(4) + uid(8) + scale(4) + f_rescale(4) + popcnt(4) + bits(wpb*8) + int8(dim) + crc32(4)
        4 + 8 + 4 + 4 + 4 + (self.words_per_bin * 8) + self.dim + 4
    }

    fn replay_wal(&mut self) -> Result<(), String> {
        let wal_path = self.dir.join("wal.bin");
        if !wal_path.is_file() {
            return Ok(());
        }
        let data = fs::read(&wal_path).map_err(|e| format!("read wal.bin failed: {e}"))?;
        let rec_sz_v2 = self.wal_record_size_v2();
        let rec_sz_v1 = 4 + 8 + 4 + (self.words_per_bin * 8) + self.dim + 4;
        let mut pos = 0usize;

        while pos + 4 <= data.len() {
            let magic = &data[pos..pos + 4];
            if magic == WAL_REC_MAGIC_V2 {
                if pos + rec_sz_v2 > data.len() {
                    break;
                }
                let rec = &data[pos..pos + rec_sz_v2];
                let stored_crc = u32::from_le_bytes([
                    rec[rec_sz_v2 - 4],
                    rec[rec_sz_v2 - 3],
                    rec[rec_sz_v2 - 2],
                    rec[rec_sz_v2 - 1],
                ]);
                if crc32_ieee(&rec[..rec_sz_v2 - 4]) != stored_crc {
                    break;
                }
                let uid = u64::from_le_bytes([
                    rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                ]);
                let scale = f32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                let f_rescale = f32::from_le_bytes([rec[16], rec[17], rec[18], rec[19]]);
                let popcnt_f32 = f32::from_le_bytes([rec[20], rec[21], rec[22], rec[23]]);
                let bits_start = 24usize;
                let bits_end = bits_start + self.words_per_bin * 8;
                let i8_end = bits_end + self.dim;

                let slot = self.uids.len();
                self.uids.push(uid);
                self.scales.push(scale);
                self.rabitq_factors.push([f_rescale, popcnt_f32]);
                for ch in rec[bits_start..bits_end].chunks_exact(8) {
                    self.bits.push(u64::from_le_bytes([
                        ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                    ]));
                }
                for &b in &rec[bits_end..i8_end] {
                    self.wal_int8.push(b as i8);
                }
                self.ensure_alive_capacity(slot + 1);
                if let Some(prev) = self.uid_to_slot.insert(uid, slot) {
                    self.set_alive(prev, false);
                }
                self.set_alive(slot, true);
                pos += rec_sz_v2;
            } else if magic == WAL_REC_MAGIC_V1 {
                if pos + rec_sz_v1 > data.len() {
                    break;
                }
                let rec = &data[pos..pos + rec_sz_v1];
                let stored_crc = u32::from_le_bytes([
                    rec[rec_sz_v1 - 4],
                    rec[rec_sz_v1 - 3],
                    rec[rec_sz_v1 - 2],
                    rec[rec_sz_v1 - 1],
                ]);
                if crc32_ieee(&rec[..rec_sz_v1 - 4]) != stored_crc {
                    break;
                }
                let uid = u64::from_le_bytes([
                    rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                ]);
                let scale = f32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                let i8_start = 16 + self.words_per_bin * 8;
                let mut raw = vec![0.0f32; self.dim];
                for d in 0..self.dim {
                    raw[d] = (rec[i8_start + d] as i8 as f32) * scale;
                }
                let mut unit = vec![0.0f32; self.dim];
                let mut rot = vec![0.0f32; self.dim];
                if normalize_f32(&raw, &mut unit) {
                    self.rotator.rotate(&unit, &mut rot);
                }
                let mut tmp_bits = vec![0u64; self.words_per_bin];
                let mut tmp_i8 = vec![0i8; self.dim];
                let (f_res, pop) =
                    encode_rabitq_residual(&rot, None, self.words_per_bin, &mut tmp_bits);
                let new_scale = quantize_unit_i8(&rot, &mut tmp_i8);
                let slot = self.uids.len();
                self.uids.push(uid);
                self.scales.push(new_scale);
                self.rabitq_factors.push([f_res, pop]);
                self.bits.extend_from_slice(&tmp_bits);
                self.wal_int8.extend_from_slice(&tmp_i8);
                self.ensure_alive_capacity(slot + 1);
                if let Some(prev) = self.uid_to_slot.insert(uid, slot) {
                    self.set_alive(prev, false);
                }
                self.set_alive(slot, true);
                pos += rec_sz_v1;
            } else if magic == WAL_DEL_MAGIC {
                if pos + WAL_DEL_REC_SIZE > data.len() {
                    break;
                }
                let rec = &data[pos..pos + WAL_DEL_REC_SIZE];
                let stored_crc = u32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                if crc32_ieee(&rec[..12]) != stored_crc {
                    break;
                }
                let uid = u64::from_le_bytes([
                    rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                ]);
                if let Some(slot) = self.uid_to_slot.remove(&uid) {
                    self.set_alive(slot, false);
                }
                self.wal_delete_ops += 1;
                pos += WAL_DEL_REC_SIZE;
            } else {
                break;
            }
        }
        // Self-heal torn/corrupted tail after mid-write crash (SIGKILL/power loss) so
        // subsequent `append(true)` writes to `wal.bin` are never shadowed behind corrupt bytes.
        if pos < data.len() {
            if let Ok(f) = OpenOptions::new().write(true).open(&wal_path) {
                let _ = f.set_len(pos as u64);
                let _ = f.sync_data();
            }
        }
        Ok(())
    }

    /// Append/upsert a batch of `(item_uid, f32 vector)` pairs crash-safely via `wal.bin` (`VWL2`).
    pub fn upsert_batch(&mut self, item_uids: &[u64], vectors_f32: &[f32]) -> Result<usize, String> {
        self.upsert_batch_with_options(item_uids, vectors_f32, false)
    }

    /// Append/upsert a batch with explicit `exclude_from_centroids` Private Vault isolation flag.
    /// When `exclude_from_centroids == true`, all UIDs in the batch are persisted in `vault_excl.bin`
    /// BEFORE WAL commit/compaction so they can NEVER contaminate global IVF centroids.
    pub fn upsert_batch_with_options(
        &mut self,
        item_uids: &[u64],
        vectors_f32: &[f32],
        exclude_from_centroids: bool,
    ) -> Result<usize, String> {
        let count = item_uids.len();
        if count == 0 {
            return Ok(0);
        }
        let expected_floats = count
            .checked_mul(self.dim)
            .ok_or_else(|| "vector batch size overflow".to_string())?;
        if vectors_f32.len() < expected_floats {
            return Err(format!(
                "vectors_f32 length {} < count*dim {}",
                vectors_f32.len(),
                expected_floats
            ));
        }

        if exclude_from_centroids {
            self.mark_centroid_excluded(item_uids)?;
        }

        let rec_sz = self.wal_record_size_v2();
        let mut wal_buf = Vec::with_capacity(count * rec_sz);
        let mut tmp_unit = vec![0.0f32; self.dim];
        let mut tmp_rot = vec![0.0f32; self.dim];
        let mut scratch = vec![0.0f32; self.dim];
        let mut tmp_bits = vec![0u64; self.words_per_bin];
        let mut tmp_i8 = vec![0i8; self.dim];

        self.uids.reserve(count);
        self.bits.reserve(count * self.words_per_bin);
        self.scales.reserve(count);
        self.rabitq_factors.reserve(count);
        self.wal_int8.reserve(count * self.dim);
        self.ensure_alive_capacity(self.uids.len() + count);

        for i in 0..count {
            let uid = item_uids[i];
            let v = &vectors_f32[i * self.dim..(i + 1) * self.dim];
            if normalize_f32(v, &mut tmp_unit) {
                self.rotator
                    .rotate_with_scratch(&tmp_unit, &mut tmp_rot, &mut scratch);
            } else {
                tmp_rot.fill(0.0);
            }
            let (f_rescale, popcnt_f32) =
                encode_rabitq_residual(&tmp_rot, None, self.words_per_bin, &mut tmp_bits);
            let scale = quantize_unit_i8(&tmp_rot, &mut tmp_i8);

            let rec_start = wal_buf.len();
            wal_buf.extend_from_slice(WAL_REC_MAGIC_V2);
            wal_buf.extend_from_slice(&uid.to_le_bytes());
            wal_buf.extend_from_slice(&scale.to_le_bytes());
            wal_buf.extend_from_slice(&f_rescale.to_le_bytes());
            wal_buf.extend_from_slice(&popcnt_f32.to_le_bytes());
            for &w in &tmp_bits {
                wal_buf.extend_from_slice(&w.to_le_bytes());
            }
            for &q in &tmp_i8 {
                wal_buf.push(q as u8);
            }
            let crc = crc32_ieee(&wal_buf[rec_start..]);
            wal_buf.extend_from_slice(&crc.to_le_bytes());

            let slot = self.uids.len();
            self.uids.push(uid);
            self.bits.extend_from_slice(&tmp_bits);
            self.scales.push(scale);
            self.rabitq_factors.push([f_rescale, popcnt_f32]);
            self.wal_int8.extend_from_slice(&tmp_i8);
            if let Some(prev) = self.uid_to_slot.insert(uid, slot) {
                self.set_alive(prev, false);
            }
            self.set_alive(slot, true);
        }

        let wal_path = self.dir.join("wal.bin");
        let mut f = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&wal_path)
            .map_err(|e| format!("open wal.bin failed: {e}"))?;
        f.write_all(&wal_buf)
            .map_err(|e| format!("write wal.bin failed: {e}"))?;
        let _ = f.sync_data();
        drop(f);

        let wal_pending = self.uids.len().saturating_sub(self.base_slots) + self.wal_delete_ops;
        if wal_pending >= WAL_COMPACT_THRESHOLD {
            if let Err(e) = self.compact() {
                return Err(format!("vec index compaction failed (WAL preserved): {e}"));
            }
        }
        Ok(count)
    }

    /// Compact base segments + WAL into clean tombstoned-free mmapped v2 files with optional
    /// IVF-1024 inverted buckets (strictly excluding `centroid_excluded_uids` from centroid training!).
    pub fn compact(&mut self) -> Result<(), String> {
        self.compact_with_excluded(None)
    }

    /// Compact with optional one-shot update to `centroid_excluded_uids`.
    pub fn compact_with_excluded(
        &mut self,
        extra_excluded: Option<&HashSet<u64>>,
    ) -> Result<(), String> {
        if let Some(ex) = extra_excluded {
            self.centroid_excluded_uids.extend(ex.iter().copied());
            save_vault_excluded(&self.dir, &self.centroid_excluded_uids)?;
        }

        // 1. Partition alive slots canonically into `public_slots` and `vault_slots`
        let mut public_slots: Vec<(u64, usize)> = Vec::new();
        let mut vault_slots: Vec<(u64, usize)> = Vec::new();
        for old_slot in 0..self.uids.len() {
            if !self.is_alive(old_slot) {
                continue;
            }
            let uid = self.uids[old_slot];
            if self.centroid_excluded_uids.contains(&uid) {
                vault_slots.push((uid, old_slot));
            } else {
                public_slots.push((uid, old_slot));
            }
        }
        public_slots.sort_unstable_by_key(|&(uid, _)| uid);
        vault_slots.sort_unstable_by_key(|&(uid, _)| uid);

        let alive_count = public_slots.len() + vault_slots.len();
        let bit_cap = alive_count
            .checked_mul(self.words_per_bin)
            .ok_or_else(|| "vec compact bit capacity overflow".to_string())?;

        // 2. Train deterministic IVF centroids strictly on `public_slots` when `>= ivf_min_build`
        let (new_ivf_k, new_ivf_centroids, new_ivf_offsets, new_ivf_bucketed, ordered_plan): (
            usize,
            Vec<f32>,
            Vec<u32>,
            usize,
            Vec<(usize, Option<usize>)>,
        ) = if public_slots.len() >= self.ivf_min_build {
            let n_pub = public_slots.len();
            let target_k = (n_pub / 48).clamp(16, 1024);
            let sample_n = n_pub.min((target_k * 16).clamp(1024, 16_384));
            let mut sample_vecs = Vec::with_capacity(sample_n * self.dim);
            // Deterministic stride sampling strictly over sorted `public_slots`
            for s in 0..sample_n {
                let idx_p = (s * n_pub) / sample_n;
                let old_slot = public_slots[idx_p].1;
                sample_vecs.extend_from_slice(&self.get_rotated_unit_f32(old_slot));
            }
            let (k, centroids) = train_spherical_kmeans(
                &sample_vecs,
                sample_n,
                self.dim,
                target_k,
                8,
                self.rotator.seed(),
            );

            // Parallel assignment of all public slots to nearest centroid
            let assigns: Vec<usize> = public_slots
                .par_iter()
                .map(|&(_, old_slot)| {
                    let v = self.get_rotated_unit_f32(old_slot);
                    nearest_centroid_idx(&v, &centroids, k, self.dim)
                })
                .collect();

            let mut bucket_lists: Vec<Vec<usize>> = vec![Vec::new(); k];
            for (i, &cid) in assigns.iter().enumerate() {
                bucket_lists[cid].push(public_slots[i].1);
            }
            let mut offsets: Vec<u32> = Vec::with_capacity(k + 1);
            let mut plan: Vec<(usize, Option<usize>)> = Vec::with_capacity(alive_count);
            let mut cursor = 0u32;
            offsets.push(0);
            for (cid, list) in bucket_lists.into_iter().enumerate() {
                for old_slot in list {
                    plan.push((old_slot, Some(cid)));
                    cursor += 1;
                }
                offsets.push(cursor);
            }
            let bucketed = plan.len();
            // Append isolated Vault slots with `centroid = None`
            for &(_, old_slot) in &vault_slots {
                plan.push((old_slot, None));
            }
            (k, centroids, offsets, bucketed, plan)
        } else {
            let mut plan: Vec<(usize, Option<usize>)> = Vec::with_capacity(alive_count);
            for &(_, old_slot) in &public_slots {
                plan.push((old_slot, None));
            }
            for &(_, old_slot) in &vault_slots {
                plan.push((old_slot, None));
            }
            (0, Vec::new(), Vec::new(), 0, plan)
        };

        let mut new_uids = Vec::with_capacity(alive_count);
        let mut new_bits = Vec::with_capacity(bit_cap);
        let mut new_scales = Vec::with_capacity(alive_count);
        let mut new_rabitq = Vec::with_capacity(alive_count);
        let mut new_uid_to_slot = HashMap::with_capacity(alive_count);

        let tmp_uids_p = self.dir.join(".uids.bin.tmp");
        let tmp_bits_p = self.dir.join(".bits.bin.tmp");
        let tmp_scales_p = self.dir.join(".scales.bin.tmp");
        let tmp_rabitq_p = self.dir.join(".rabitq.bin.tmp");
        let tmp_int8_p = self.dir.join(".int8.bin.tmp");
        let tmp_ivf_p = self.dir.join(".ivf.bin.tmp");
        let cleanup_tmps = || {
            let _ = fs::remove_file(&tmp_uids_p);
            let _ = fs::remove_file(&tmp_bits_p);
            let _ = fs::remove_file(&tmp_scales_p);
            let _ = fs::remove_file(&tmp_rabitq_p);
            let _ = fs::remove_file(&tmp_int8_p);
            let _ = fs::remove_file(&tmp_ivf_p);
        };

        let write_res: Result<(), String> = (|| {
            use std::io::BufWriter;
            const COMPACT_BUF_CAP: usize = 256 * 1024;
            let mut f_u = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_uids_p).map_err(|e| format!("create tmp uids: {e}"))?,
            );
            let mut f_b = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_bits_p).map_err(|e| format!("create tmp bits: {e}"))?,
            );
            let mut f_s = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_scales_p).map_err(|e| format!("create tmp scales: {e}"))?,
            );
            let mut f_r = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_rabitq_p).map_err(|e| format!("create tmp rabitq: {e}"))?,
            );
            let mut f_i = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_int8_p).map_err(|e| format!("create tmp int8: {e}"))?,
            );

            let mut tmp_bits = vec![0u64; self.words_per_bin];
            let mut tmp_vec = vec![0.0f32; self.dim];

            for &(old_slot, maybe_cid) in &ordered_plan {
                let uid = self.uids[old_slot];
                let scale = self.scales[old_slot];
                let i8_slice = self.int8_row(old_slot);

                let (b_slice_ref, rabitq_pair): (&[u64], [f32; 2]) = if let Some(cid) = maybe_cid {
                    for d in 0..self.dim {
                        tmp_vec[d] = (i8_slice[d] as f32) * scale;
                    }
                    let cent = &new_ivf_centroids[cid * self.dim..(cid + 1) * self.dim];
                    let (fr, pop) = encode_rabitq_residual(
                        &tmp_vec,
                        Some(cent),
                        self.words_per_bin,
                        &mut tmp_bits,
                    );
                    (&tmp_bits, [fr, pop])
                } else if self.ivf_k > 0 && old_slot < self.ivf_bucketed_slots {
                    // Previously bucketed slot becoming unbucketed -> re-encode against zero centroid
                    for d in 0..self.dim {
                        tmp_vec[d] = (i8_slice[d] as f32) * scale;
                    }
                    let (fr, pop) = encode_rabitq_residual(
                        &tmp_vec,
                        None,
                        self.words_per_bin,
                        &mut tmp_bits,
                    );
                    (&tmp_bits, [fr, pop])
                } else {
                    (
                        &self.bits
                            [old_slot * self.words_per_bin..(old_slot + 1) * self.words_per_bin],
                        self.rabitq_factors[old_slot],
                    )
                };

                let new_slot = new_uids.len();
                new_uids.push(uid);
                new_bits.extend_from_slice(b_slice_ref);
                new_scales.push(scale);
                new_rabitq.push(rabitq_pair);
                new_uid_to_slot.insert(uid, new_slot);

                f_u.write_all(&uid.to_le_bytes())
                    .map_err(|e| format!("write uid: {e}"))?;
                for &w in b_slice_ref {
                    f_b.write_all(&w.to_le_bytes())
                        .map_err(|e| format!("write bits: {e}"))?;
                }
                f_s.write_all(&scale.to_le_bytes())
                    .map_err(|e| format!("write scale: {e}"))?;
                f_r.write_all(&rabitq_pair[0].to_le_bytes())
                    .map_err(|e| format!("write rabitq rescale: {e}"))?;
                f_r.write_all(&rabitq_pair[1].to_le_bytes())
                    .map_err(|e| format!("write rabitq pop: {e}"))?;
                let raw_u8 = unsafe {
                    std::slice::from_raw_parts(i8_slice.as_ptr() as *const u8, i8_slice.len())
                };
                f_i.write_all(raw_u8)
                    .map_err(|e| format!("write int8: {e}"))?;
            }
            let _ = f_u
                .into_inner()
                .map_err(|e| format!("flush uids: {e}"))?
                .sync_data();
            let _ = f_b
                .into_inner()
                .map_err(|e| format!("flush bits: {e}"))?
                .sync_data();
            let _ = f_s
                .into_inner()
                .map_err(|e| format!("flush scales: {e}"))?
                .sync_data();
            let _ = f_r
                .into_inner()
                .map_err(|e| format!("flush rabitq: {e}"))?
                .sync_data();
            let _ = f_i
                .into_inner()
                .map_err(|e| format!("flush int8: {e}"))?
                .sync_data();

            if new_ivf_k > 0 {
                write_ivf_file(
                    &tmp_ivf_p,
                    self.dim,
                    new_ivf_k,
                    &new_ivf_centroids,
                    &new_ivf_offsets,
                )?;
            }
            Ok(())
        })();
        if let Err(e) = write_res {
            cleanup_tmps();
            return Err(e);
        }

        // Map the newly staged int8 segment BEFORE renaming or mutating `self.*`.
        let new_slots = new_uids.len();
        let expected_int8_bytes = new_slots.checked_mul(self.dim).ok_or_else(|| {
            cleanup_tmps();
            "vec compact int8 byte length overflow".to_string()
        })?;
        let new_mmap = match ReadOnlyMmap::map_file(&tmp_int8_p, expected_int8_bytes) {
            Ok(m) if m.len_bytes() == expected_int8_bytes => m,
            Ok(m) => {
                cleanup_tmps();
                return Err(format!(
                    "compact int8.bin truncated: expected {} bytes, mapped {}",
                    expected_int8_bytes,
                    m.len_bytes()
                ));
            }
            Err(e) => {
                cleanup_tmps();
                return Err(e);
            }
        };

        let flags = (if new_ivf_k > 0 { 1u32 } else { 0 })
            | (if !self.centroid_excluded_uids.is_empty() {
                2u32
            } else {
                0
            });
        let commit_res: Result<(), String> = (|| {
            fs::rename(&tmp_uids_p, self.dir.join("uids.bin"))
                .map_err(|e| format!("rename uids: {e}"))?;
            fs::rename(&tmp_bits_p, self.dir.join("bits.bin"))
                .map_err(|e| format!("rename bits: {e}"))?;
            fs::rename(&tmp_scales_p, self.dir.join("scales.bin"))
                .map_err(|e| format!("rename scales: {e}"))?;
            fs::rename(&tmp_rabitq_p, self.dir.join("rabitq.bin"))
                .map_err(|e| format!("rename rabitq: {e}"))?;
            fs::rename(&tmp_int8_p, self.dir.join("int8.bin"))
                .map_err(|e| format!("rename int8: {e}"))?;
            if new_ivf_k > 0 {
                fs::rename(&tmp_ivf_p, self.dir.join("ivf.bin"))
                    .map_err(|e| format!("rename ivf: {e}"))?;
            } else {
                let _ = fs::remove_file(self.dir.join("ivf.bin"));
            }
            write_header_v2_atomic(
                &self.dir.join("header.bin"),
                self.dim,
                self.words_per_bin,
                new_slots,
                self.rotator.seed(),
                new_ivf_k,
                new_ivf_bucketed,
                flags,
            )?;
            Ok(())
        })();
        if let Err(e) = commit_res {
            cleanup_tmps();
            return Err(e);
        }
        let _ = fs::remove_file(self.dir.join("wal.bin"));

        let mut new_alive_bits = vec![0u64; new_slots.div_ceil(64)];
        for slot in 0..new_slots {
            new_alive_bits[slot >> 6] |= 1u64 << (slot & 63);
        }
        self.base_slots = new_slots;
        self.uids = new_uids;
        self.bits = new_bits;
        self.scales = new_scales;
        self.rabitq_factors = new_rabitq;
        self.uid_to_slot = new_uid_to_slot;
        self.wal_int8.clear();
        self.wal_int8.shrink_to_fit();
        self.wal_delete_ops = 0;
        self.alive_bits = new_alive_bits;
        self.mmap_int8 = new_mmap;
        self.ivf_k = new_ivf_k;
        self.ivf_centroids = new_ivf_centroids;
        self.ivf_offsets = new_ivf_offsets;
        self.ivf_bucketed_slots = new_ivf_bucketed;
        Ok(())
    }

    pub fn stats(&self) -> VecIndexStats {
        let total_slots = self.uids.len();
        let alive_count = self.uid_to_slot.len();
        VecIndexStats {
            dim: self.dim,
            total_slots,
            alive_count,
            tombstones: total_slots.saturating_sub(alive_count),
            wal_pending: total_slots.saturating_sub(self.base_slots) + self.wal_delete_ops,
            binary_bytes: self.bits.len() * 8,
            mmap_bytes: self.mmap_int8.len_bytes(),
            format_version: HEADER_VERSION_V2,
            ivf_buckets: self.ivf_k,
            ivf_bucketed_slots: self.ivf_bucketed_slots,
            rabitq_bytes: self.rabitq_factors.len() * 8,
            centroid_excluded_count: self.centroid_excluded_uids.len(),
        }
    }

    /// Two-stage search (`VecSearchOptions`, backwards-compatible signature).
    pub fn search_scoped_rrf(
        &self,
        query_f32: &[f32],
        opts: &VecSearchOptions<'_>,
    ) -> Result<Vec<VecSearchHit>, String> {
        let v2 = VecSearchV2Options {
            base: opts.clone(),
            ..Default::default()
        };
        self.search_v2(query_f32, &v2)
    }

    /// Full `VecIndex v2` search: FWHT rotation -> adaptive IVF-1024 + 4-bit RaBitQ FastScan ->
    /// NEON rotated INT8 fine rerank -> RRF or Calibrated fusion -> optional Fast Cholesky DPP.
    pub fn search_v2(
        &self,
        query_f32: &[f32],
        opts: &VecSearchV2Options<'_>,
    ) -> Result<Vec<VecSearchHit>, String> {
        if query_f32.len() != self.dim {
            return Err(format!(
                "query dim {} does not match index dim {}",
                query_f32.len(),
                self.dim
            ));
        }
        if opts.base.top_k == 0 || self.uid_to_slot.is_empty() {
            return Ok(Vec::new());
        }
        if let Some(scope) = opts.base.scope_uids {
            if scope.is_empty() {
                return Ok(Vec::new());
            }
        }
        let mut q_unit = vec![0.0f32; self.dim];
        let mut q_rot = vec![0.0f32; self.dim];
        if normalize_f32(query_f32, &mut q_unit) {
            self.rotator.rotate(&q_unit, &mut q_rot);
        }
        self.search_rotated_v2(&q_rot, opts, opts.exclude_uids)
    }

    fn search_rotated_v2(
        &self,
        q_rot: &[f32],
        opts: &VecSearchV2Options<'_>,
        exclude_uids: Option<&HashSet<u64>>,
    ) -> Result<Vec<VecSearchHit>, String> {
        if opts.base.top_k == 0 || self.uid_to_slot.is_empty() {
            return Ok(Vec::new());
        }
        if let Some(scope) = opts.base.scope_uids {
            if scope.is_empty() {
                return Ok(Vec::new());
            }
        }

        let rq = RabitqQuery4Bit::from_rotated_unit(q_rot.to_vec(), self.words_per_bin);
        let dpp_pool_min = opts.dpp.map_or(0, |d| (d.k * 4).clamp(64, 256));
        let min_coarse_for_top_k = opts
            .base
            .top_k
            .saturating_mul(2)
            .max(opts.base.top_k.min(2048).saturating_mul(4));
        let coarse_k = opts
            .base
            .coarse_k
            .max(min_coarse_for_top_k)
            .max(dpp_pool_min)
            .min(self.uid_to_slot.len());
        let wpb = self.words_per_bin;

        // Precompute centroid dots if IVF is built (only `<= 1024` centroids -> `< 0.05 ms`)
        let centroid_dots: Vec<f32> = if self.ivf_k > 0 {
            (0..self.ivf_k)
                .map(|cid| {
                    let c = &self.ivf_centroids[cid * self.dim..(cid + 1) * self.dim];
                    dot_f32_f32_fast(c, q_rot)
                })
                .collect()
        } else {
            Vec::new()
        };

        // Stage 1: Adaptive Coarse Selection (direct small scope / IVF-1024 RaBitQ / flat parallel RaBitQ)
        let scope_len = opts.base.scope_uids.map(|s| s.len());
        let use_ivf = self.ivf_k > 0
            && self.ivf_bucketed_slots > 0
            && match scope_len {
                None => true,
                Some(sl) => (sl as f64) >= (self.uid_to_slot.len() as f64) * 0.08,
            };

        let mut coarse: Vec<(f32, usize)> = if let Some(scope) = opts.base.scope_uids {
            if scope.len() <= coarse_k.saturating_mul(2) {
                scope
                    .iter()
                    .filter(|uid| exclude_uids.is_none_or(|ex| !ex.contains(uid)))
                    .filter_map(|uid| {
                        let &slot = self.uid_to_slot.get(uid)?;
                        if !self.is_alive(slot) {
                            return None;
                        }
                        let base_dot = self.slot_centroid_dot(slot, &centroid_dots);
                        let [fr, pop] = self.rabitq_factors[slot];
                        let est =
                            rq.estimate_dot(&self.bits[slot * wpb..(slot + 1) * wpb], fr, pop, base_dot);
                        Some((est, slot))
                    })
                    .collect()
            } else if use_ivf {
                self.coarse_ivf_rabitq_scan(
                    &rq,
                    &centroid_dots,
                    Some(scope),
                    exclude_uids,
                    coarse_k,
                    opts.nprobe,
                )
            } else {
                self.coarse_flat_rabitq_scan(
                    &rq,
                    &centroid_dots,
                    Some(scope),
                    exclude_uids,
                    coarse_k,
                )
            }
        } else if use_ivf {
            self.coarse_ivf_rabitq_scan(
                &rq,
                &centroid_dots,
                None,
                exclude_uids,
                coarse_k,
                opts.nprobe,
            )
        } else {
            self.coarse_flat_rabitq_scan(&rq, &centroid_dots, None, exclude_uids, coarse_k)
        };

        if coarse.len() > coarse_k {
            coarse.select_nth_unstable_by(coarse_k, |a, b| {
                b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1))
            });
            coarse.truncate(coarse_k);
        }

        // Stage 2: Exact cosine fine re-ranking directly on mmapped rotated INT8 (NEON-accelerated)
        let mut fine: Vec<(u64, f32)> = Vec::with_capacity(coarse.len());
        for (_, slot) in coarse {
            let row = self.int8_row(slot);
            let cos = dot_f32_i8_fast(q_rot, row, self.scales[slot]);
            fine.push((self.uids[slot], cos));
        }
        fine.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

        Ok(self.finalize_ranked_hits(fine, opts, exclude_uids))
    }

    #[inline]
    fn slot_centroid_dot(&self, slot: usize, centroid_dots: &[f32]) -> f32 {
        if self.ivf_k == 0 || slot >= self.ivf_bucketed_slots {
            return 0.0;
        }
        // Binary search `ivf_offsets` (length <= 1025 -> <= 10 steps)
        let s32 = slot as u32;
        let pos = self.ivf_offsets.partition_point(|&off| off <= s32);
        let cid = pos.saturating_sub(1).min(centroid_dots.len().saturating_sub(1));
        centroid_dots[cid]
    }

    fn coarse_ivf_rabitq_scan(
        &self,
        rq: &RabitqQuery4Bit,
        centroid_dots: &[f32],
        scope: Option<&HashSet<u64>>,
        exclude_uids: Option<&HashSet<u64>>,
        coarse_k: usize,
        nprobe_override: Option<usize>,
    ) -> Vec<(f32, usize)> {
        let k = self.ivf_k;
        let wpb = self.words_per_bin;
        // Adaptive nprobe ensuring Recall@10 >= 95% on clustered and isotropic/anisotropic distributions
        // while scaling upward for large `coarse_k` (> 10% of index) so high-top_k searches never starve.
        let default_nprobe = if k <= 64 {
            (k / 3).max(16).min(k)
        } else if k <= 256 {
            (k / 6).clamp(32, 64).min(k)
        } else {
            // For K=512..1024: probe ~96..128 buckets (~10% of buckets, < 0.8 ms at 500k, >96% Recall@10)
            (k / 8).clamp(64, 144).min(k)
        };
        let avg_bucket = (self.ivf_bucketed_slots.max(1) / k.max(1)).max(1);
        let min_probe = (coarse_k.saturating_mul(2) / avg_bucket).clamp(default_nprobe, k);
        let nprobe = nprobe_override
            .unwrap_or(min_probe)
            .max(1)
            .min(k);

        let mut ranked_buckets: Vec<(f32, usize)> = centroid_dots
            .iter()
            .enumerate()
            .map(|(cid, &d)| (d, cid))
            .collect();
        if nprobe < k {
            ranked_buckets.select_nth_unstable_by(nprobe, |a, b| {
                b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1))
            });
            ranked_buckets.truncate(nprobe);
        }

        let scan_bucket = |&(base_dot, cid): &(f32, usize)| -> Vec<(f32, usize)> {
            let start = self.ivf_offsets[cid] as usize;
            let end = self.ivf_offsets[cid + 1] as usize;
            let mut local = Vec::with_capacity(end.saturating_sub(start));
            for slot in start..end {
                if !self.is_alive(slot) {
                    continue;
                }
                let uid = self.uids[slot];
                if let Some(sc) = scope {
                    if !sc.contains(&uid) {
                        continue;
                    }
                }
                if let Some(ex) = exclude_uids {
                    if ex.contains(&uid) {
                        continue;
                    }
                }
                let [fr, pop] = self.rabitq_factors[slot];
                let est =
                    rq.estimate_dot(&self.bits[slot * wpb..(slot + 1) * wpb], fr, pop, base_dot);
                local.push((est, slot));
            }
            local
        };

        let mut out: Vec<(f32, usize)> = if nprobe >= 16 && self.ivf_bucketed_slots >= 4096 {
            ranked_buckets
                .par_iter()
                .flat_map(scan_bucket)
                .collect()
        } else {
            ranked_buckets.iter().flat_map(scan_bucket).collect()
        };

        // Always scan isolated unbucketed tail (`[ivf_bucketed_slots..total_slots]`: Vault items when unlocked + uncommitted WAL)
        for slot in self.ivf_bucketed_slots..self.uids.len() {
            if !self.is_alive(slot) {
                continue;
            }
            let uid = self.uids[slot];
            if let Some(sc) = scope {
                if !sc.contains(&uid) {
                    continue;
                }
            }
            if let Some(ex) = exclude_uids {
                if ex.contains(&uid) {
                    continue;
                }
            }
            let [fr, pop] = self.rabitq_factors[slot];
            let est = rq.estimate_dot(&self.bits[slot * wpb..(slot + 1) * wpb], fr, pop, 0.0);
            out.push((est, slot));
        }

        if coarse_k > 0 && out.len() > coarse_k {
            out.select_nth_unstable_by(coarse_k, |a, b| {
                b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1))
            });
            out.truncate(coarse_k);
        }
        out
    }

    fn coarse_flat_rabitq_scan(
        &self,
        rq: &RabitqQuery4Bit,
        centroid_dots: &[f32],
        scope: Option<&HashSet<u64>>,
        exclude_uids: Option<&HashSet<u64>>,
        coarse_k: usize,
    ) -> Vec<(f32, usize)> {
        let total = self.uids.len();
        let wpb = self.words_per_bin;
        let cmp_pair = |a: &(f32, usize), b: &(f32, usize)| {
            b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1))
        };

        if total < 32_768 {
            let mut out = Vec::with_capacity(self.uid_to_slot.len().min(total));
            for slot in 0..total {
                if !self.is_alive(slot) {
                    continue;
                }
                let uid = self.uids[slot];
                if let Some(sc) = scope {
                    if !sc.contains(&uid) {
                        continue;
                    }
                }
                if let Some(ex) = exclude_uids {
                    if ex.contains(&uid) {
                        continue;
                    }
                }
                let base_dot = self.slot_centroid_dot(slot, centroid_dots);
                let [fr, pop] = self.rabitq_factors[slot];
                let est =
                    rq.estimate_dot(&self.bits[slot * wpb..(slot + 1) * wpb], fr, pop, base_dot);
                out.push((est, slot));
            }
            return out;
        }

        let chunk_sz = 16_384usize;
        let num_chunks = total.div_ceil(chunk_sz);
        let per_chunk: Vec<Vec<(f32, usize)>> = (0..num_chunks)
            .into_par_iter()
            .map(|ci| {
                let start = ci * chunk_sz;
                let end = (start + chunk_sz).min(total);
                let mut local =
                    Vec::with_capacity((end - start).min(coarse_k.saturating_mul(2).max(256)));
                for slot in start..end {
                    if !self.is_alive(slot) {
                        continue;
                    }
                    let uid = self.uids[slot];
                    if let Some(sc) = scope {
                        if !sc.contains(&uid) {
                            continue;
                        }
                    }
                    if let Some(ex) = exclude_uids {
                        if ex.contains(&uid) {
                            continue;
                        }
                    }
                    let base_dot = self.slot_centroid_dot(slot, centroid_dots);
                    let [fr, pop] = self.rabitq_factors[slot];
                    let est = rq.estimate_dot(
                        &self.bits[slot * wpb..(slot + 1) * wpb],
                        fr,
                        pop,
                        base_dot,
                    );
                    local.push((est, slot));
                }
                if coarse_k > 0 && local.len() > coarse_k {
                    local.select_nth_unstable_by(coarse_k, cmp_pair);
                    local.truncate(coarse_k);
                }
                local
            })
            .collect();
        let total_len: usize = per_chunk.iter().map(Vec::len).sum();
        let mut out = Vec::with_capacity(total_len);
        for v in per_chunk {
            out.extend_from_slice(&v);
        }
        out
    }

    /// Stage 3 + Stage 4: Optional Hybrid RRF / Calibrated Fusion + Optional Fast Cholesky DPP.
    fn finalize_ranked_hits(
        &self,
        mut fine: Vec<(u64, f32)>,
        opts: &VecSearchV2Options<'_>,
        exclude_uids: Option<&HashSet<u64>>,
    ) -> Vec<VecSearchHit> {
        let fts_list = opts.base.fts_ranked.filter(|s| !s.is_empty());
        let lex_scores = opts.lexical_scores.filter(|s| !s.is_empty());

        let mut ranked: Vec<VecSearchHit> = if fts_list.is_none() && lex_scores.is_none() {
            let cap = opts
                .dpp
                .map_or(opts.base.top_k, |d| (d.k * 4).clamp(opts.base.top_k.max(128), 256));
            fine.truncate(cap);
            fine.into_iter()
                .enumerate()
                .map(|(rank, (uid, cos))| VecSearchHit {
                    item_uid: uid,
                    score: cos,
                    cosine: Some(cos),
                    vec_rank: Some(rank),
                    fts_rank: None,
                    dpp_role: None,
                })
                .collect()
        } else if opts.fusion_mode == VecFusionMode::Calibrated && lex_scores.is_some() {
            // Distribution-calibrated fusion: z-score sigmoid on dense cosine + bounded saturation on BM25F
            let ls = lex_scores.unwrap();
            let (mu, sigma) = if fine.len() >= 4 {
                let mean = fine.iter().map(|&(_, c)| c as f64).sum::<f64>() / (fine.len() as f64);
                let var = fine
                    .iter()
                    .map(|&(_, c)| {
                        let d = (c as f64) - mean;
                        d * d
                    })
                    .sum::<f64>()
                    / (fine.len() as f64);
                (mean as f32, (var.sqrt() as f32).max(0.05))
            } else {
                (0.25f32, 0.15f32)
            };
            let mut pos_lex: Vec<f32> = ls
                .iter()
                .map(|&(_, s)| s.abs())
                .filter(|&s| s.is_finite() && s > 0.0)
                .collect();
            pos_lex.sort_by(|a, b| a.total_cmp(b));
            let tau = if pos_lex.is_empty() {
                1.0
            } else {
                pos_lex[pos_lex.len() / 2].max(1e-4)
            };

            let mut fused: HashMap<u64, (f32, Option<f32>, Option<usize>, Option<usize>)> =
                HashMap::with_capacity(fine.len() + ls.len());
            for (rank, &(uid, cos)) in fine.iter().enumerate() {
                let z = ((cos - mu) / sigma).max(0.0);
                let cal_vec = 1.0 - (-0.65 * z).exp();
                fused.insert(uid, (opts.base.vec_weight * cal_vec, Some(cos), Some(rank), None));
            }
            for (rank, &(uid, raw_b)) in ls.iter().enumerate() {
                if let Some(scope) = opts.base.scope_uids {
                    if !scope.contains(&uid) {
                        continue;
                    }
                }
                if let Some(ex) = exclude_uids {
                    if ex.contains(&uid) {
                        continue;
                    }
                }
                let b = raw_b.abs().max(0.0);
                let cal_lex = b / (b + tau);
                let add = opts.base.fts_weight * cal_lex;
                fused
                    .entry(uid)
                    .and_modify(|e| {
                        e.0 += add;
                        e.3 = Some(rank + 1);
                    })
                    .or_insert((add, None, None, Some(rank + 1)));
            }
            let mut out: Vec<VecSearchHit> = fused
                .into_iter()
                .map(|(uid, (score, cosine, vec_rank, fts_rank))| VecSearchHit {
                    item_uid: uid,
                    score,
                    cosine,
                    vec_rank,
                    fts_rank,
                    dpp_role: None,
                })
                .collect();
            out.sort_by(|a, b| {
                b.score
                    .total_cmp(&a.score)
                    .then_with(|| a.item_uid.cmp(&b.item_uid))
            });
            out
        } else {
            // Classic Hybrid RRF fusion
            let rrf_k = opts.base.rrf_k.max(1.0);
            let mut fused: HashMap<u64, (f32, Option<f32>, Option<usize>, Option<usize>)> =
                HashMap::with_capacity(fine.len() + fts_list.map_or(0, |s| s.len()));
            for (rank, &(uid, cos)) in fine.iter().enumerate() {
                let add = opts.base.vec_weight / (rrf_k + (rank as f32) + 1.0);
                fused.insert(uid, (add, Some(cos), Some(rank), None));
            }
            if let Some(fts) = fts_list {
                for &(uid, frank) in fts {
                    if let Some(scope) = opts.base.scope_uids {
                        if !scope.contains(&uid) {
                            continue;
                        }
                    }
                    if let Some(ex) = exclude_uids {
                        if ex.contains(&uid) {
                            continue;
                        }
                    }
                    let add = opts.base.fts_weight / (rrf_k + (frank as f32) + 1.0);
                    fused
                        .entry(uid)
                        .and_modify(|e| {
                            e.0 += add;
                            e.3 = Some(frank);
                        })
                        .or_insert((add, None, None, Some(frank)));
                }
            }
            let mut out: Vec<VecSearchHit> = fused
                .into_iter()
                .map(|(uid, (score, cosine, vec_rank, fts_rank))| VecSearchHit {
                    item_uid: uid,
                    score,
                    cosine,
                    vec_rank,
                    fts_rank,
                    dpp_role: None,
                })
                .collect();
            out.sort_by(|a, b| {
                b.score
                    .total_cmp(&a.score)
                    .then_with(|| a.item_uid.cmp(&b.item_uid))
            });
            out
        };

        // Optional Stage 4: Fast Incremental Cholesky DPP reranking (one kernel, 3 modes!)
        if let Some(mut dpp_cfg) = opts.dpp {
            let pool_cap = (dpp_cfg.k * 4).clamp(128, 256).min(ranked.len());
            if pool_cap > 1 {
                ranked.truncate(pool_cap);
                let mut vec_bufs: Vec<Vec<f32>> = Vec::with_capacity(ranked.len());
                let mut scores: Vec<f32> = Vec::with_capacity(ranked.len());
                for h in &ranked {
                    let v = self
                        .uid_to_slot
                        .get(&h.item_uid)
                        .copied()
                        .filter(|&sl| self.is_alive(sl))
                        .map(|sl| self.get_rotated_unit_f32(sl))
                        .unwrap_or_else(|| vec![0.0f32; self.dim]);
                    vec_bufs.push(v);
                    scores.push(h.cosine.unwrap_or(h.score));
                }
                let refs: Vec<&[f32]> = vec_bufs.iter().map(Vec::as_slice).collect();
                dpp_cfg.k = dpp_cfg.k.min(opts.base.top_k).min(ranked.len());
                let picks = select_dpp_mode(&refs, &scores, &dpp_cfg);
                let mut out = Vec::with_capacity(picks.len());
                for p in picks {
                    let mut hit = ranked[p.index].clone();
                    hit.dpp_role = Some(p.role.as_str().to_string());
                    out.push(hit);
                }
                return out;
            }
        }

        ranked.truncate(opts.base.top_k);
        ranked
    }
}

// ============================================================================
// Atomic Binary Header / IVF / Vault-Exclusion Persistence
// ============================================================================

#[allow(clippy::too_many_arguments)]
fn write_header_v2_atomic(
    path: &Path,
    dim: usize,
    words_per_bin: usize,
    count: usize,
    rot_seed: u64,
    ivf_k: usize,
    ivf_bucketed_slots: usize,
    flags: u32,
) -> Result<(), String> {
    let mut buf = [0u8; HEADER_SIZE_V2];
    buf[0..8].copy_from_slice(HEADER_MAGIC);
    buf[8..12].copy_from_slice(&HEADER_VERSION_V2.to_le_bytes());
    buf[12..16].copy_from_slice(&(dim as u32).to_le_bytes());
    buf[16..20].copy_from_slice(&(words_per_bin as u32).to_le_bytes());
    buf[20..28].copy_from_slice(&(count as u64).to_le_bytes());
    buf[28..32].copy_from_slice(&flags.to_le_bytes());
    buf[32..40].copy_from_slice(&rot_seed.to_le_bytes());
    buf[40..44].copy_from_slice(&(ivf_k as u32).to_le_bytes());
    buf[44..52].copy_from_slice(&(ivf_bucketed_slots as u64).to_le_bytes());
    let crc = crc32_ieee(&buf[..60]);
    buf[60..64].copy_from_slice(&crc.to_le_bytes());

    let tmp = path.with_extension("bin.tmp");
    {
        let mut f = File::create(&tmp).map_err(|e| format!("create vec header tmp: {e}"))?;
        f.write_all(&buf)
            .map_err(|e| format!("write vec header tmp: {e}"))?;
        let _ = f.sync_data();
    }
    fs::rename(&tmp, path).map_err(|e| format!("rename vec header: {e}"))?;
    Ok(())
}

fn write_ivf_file(
    path: &Path,
    dim: usize,
    k: usize,
    centroids: &[f32],
    offsets: &[u32],
) -> Result<(), String> {
    let mut buf = Vec::with_capacity(16 + centroids.len() * 4 + offsets.len() * 4 + 4);
    buf.extend_from_slice(IVF_MAGIC);
    buf.extend_from_slice(&(k as u32).to_le_bytes());
    buf.extend_from_slice(&(dim as u32).to_le_bytes());
    buf.extend_from_slice(&(offsets.len() as u32).to_le_bytes());
    for &c in centroids {
        buf.extend_from_slice(&c.to_le_bytes());
    }
    for &off in offsets {
        buf.extend_from_slice(&off.to_le_bytes());
    }
    let crc = crc32_ieee(&buf);
    buf.extend_from_slice(&crc.to_le_bytes());
    let mut f = File::create(path).map_err(|e| format!("create tmp ivf: {e}"))?;
    f.write_all(&buf)
        .map_err(|e| format!("write tmp ivf: {e}"))?;
    let _ = f.sync_data();
    Ok(())
}

fn load_ivf_file(
    dir: &Path,
    expected_dim: usize,
    expected_k: usize,
    base_slots: usize,
) -> Option<(usize, Vec<f32>, Vec<u32>, usize)> {
    let data = fs::read(dir.join("ivf.bin")).ok()?;
    if data.len() < 20 || &data[0..4] != IVF_MAGIC {
        return None;
    }
    let stored_crc = u32::from_le_bytes([
        data[data.len() - 4],
        data[data.len() - 3],
        data[data.len() - 2],
        data[data.len() - 1],
    ]);
    if crc32_ieee(&data[..data.len() - 4]) != stored_crc {
        return None;
    }
    let k = u32::from_le_bytes([data[4], data[5], data[6], data[7]]) as usize;
    let dim = u32::from_le_bytes([data[8], data[9], data[10], data[11]]) as usize;
    let off_len = u32::from_le_bytes([data[12], data[13], data[14], data[15]]) as usize;
    if k != expected_k || dim != expected_dim || off_len != k + 1 {
        return None;
    }
    let cent_bytes = k.checked_mul(dim)?.checked_mul(4)?;
    let off_bytes = off_len.checked_mul(4)?;
    if data.len() != 16 + cent_bytes + off_bytes + 4 {
        return None;
    }
    let mut centroids = Vec::with_capacity(k * dim);
    for ch in data[16..16 + cent_bytes].chunks_exact(4) {
        centroids.push(f32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]));
    }
    let mut offsets = Vec::with_capacity(off_len);
    for ch in data[16 + cent_bytes..16 + cent_bytes + off_bytes].chunks_exact(4) {
        offsets.push(u32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]));
    }
    if offsets.first().copied() != Some(0) {
        return None;
    }
    for w in offsets.windows(2) {
        if w[1] < w[0] {
            return None;
        }
    }
    let bucketed = *offsets.last()? as usize;
    if bucketed > base_slots {
        return None;
    }
    Some((k, centroids, offsets, bucketed))
}

fn save_vault_excluded(dir: &Path, set: &HashSet<u64>) -> Result<(), String> {
    let path = dir.join("vault_excl.bin");
    if set.is_empty() {
        let _ = fs::remove_file(&path);
        return Ok(());
    }
    let mut sorted: Vec<u64> = set.iter().copied().collect();
    sorted.sort_unstable();
    let mut buf = Vec::with_capacity(8 + sorted.len() * 8 + 4);
    buf.extend_from_slice(VAULT_EXCL_MAGIC);
    buf.extend_from_slice(&(sorted.len() as u32).to_le_bytes());
    for u in sorted {
        buf.extend_from_slice(&u.to_le_bytes());
    }
    let crc = crc32_ieee(&buf);
    buf.extend_from_slice(&crc.to_le_bytes());
    let tmp = dir.join(".vault_excl.bin.tmp");
    {
        let mut f = File::create(&tmp).map_err(|e| format!("create vault_excl tmp: {e}"))?;
        f.write_all(&buf)
            .map_err(|e| format!("write vault_excl tmp: {e}"))?;
        let _ = f.sync_data();
    }
    fs::rename(&tmp, &path).map_err(|e| format!("rename vault_excl: {e}"))?;
    Ok(())
}

fn load_vault_excluded(dir: &Path) -> HashSet<u64> {
    let path = dir.join("vault_excl.bin");
    let Ok(data) = fs::read(&path) else {
        return HashSet::new();
    };
    if data.len() < 12 || &data[0..4] != VAULT_EXCL_MAGIC {
        return HashSet::new();
    }
    let stored_crc = u32::from_le_bytes([
        data[data.len() - 4],
        data[data.len() - 3],
        data[data.len() - 2],
        data[data.len() - 1],
    ]);
    if crc32_ieee(&data[..data.len() - 4]) != stored_crc {
        return HashSet::new();
    }
    let n = u32::from_le_bytes([data[4], data[5], data[6], data[7]]) as usize;
    if data.len() != 8 + n * 8 + 4 {
        return HashSet::new();
    }
    let mut out = HashSet::with_capacity(n);
    for ch in data[8..8 + n * 8].chunks_exact(8) {
        out.insert(u64::from_le_bytes([
            ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
        ]));
    }
    out
}

#[cfg(test)]
mod tests;
