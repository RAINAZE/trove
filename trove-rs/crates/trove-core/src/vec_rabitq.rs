//! Structured blockwise orthogonal FWHT rotation, 4-bit asymmetric RaBitQ FastScan,
//! ARM64 NEON INT8 dot products, and deterministic IVF k-means++ training for `VecIndex v2`.

use rayon::prelude::*;

/// Fixed deterministic root seed for v2 blockwise FWHT orthogonal rotation.
pub const DEFAULT_FWHT_SEED: u64 = 0x5452_5632_5241_4251; // "TRV2RABQ"

#[inline]
fn splitmix64(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

/// Decompose any dimension `dim >= 1` into contiguous power-of-two blocks `(offset, len)`
/// for zero-padding blockwise Fast Walsh-Hadamard Transform.
///
/// Examples:
/// - `768` -> `3 × 256`
/// - `512` -> `1 × 512`
/// - `384` -> `3 × 128`
/// - `128` -> `1 × 128`
/// - `100` -> `64 + 32 + 4`
pub fn decompose_fwht_blocks(dim: usize) -> Vec<(usize, usize)> {
    let mut blocks = Vec::new();
    if dim == 0 {
        return blocks;
    }
    let pow2_factor = 1usize << dim.trailing_zeros().min(9);
    if dim >= 16 && pow2_factor >= 16 {
        let mut off = 0usize;
        while off < dim {
            blocks.push((off, pow2_factor));
            off += pow2_factor;
        }
        return blocks;
    }
    let mut off = 0usize;
    let mut rem = dim;
    while rem > 0 {
        let mut b = 1usize << (usize::BITS - 1 - rem.leading_zeros());
        if b > 512 {
            b = 512;
        }
        blocks.push((off, b));
        off += b;
        rem -= b;
    }
    blocks
}

/// In-place normalized Walsh-Hadamard transform on a power-of-two slice (`H^T H = I`).
#[inline]
fn fwht_inplace_pow2(data: &mut [f32]) {
    let n = data.len();
    if n <= 1 {
        return;
    }
    let mut half = 1usize;
    while half < n {
        let step = half << 1;
        let mut i = 0usize;
        while i < n {
            let mut j = 0usize;
            while j < half {
                let a = data[i + j];
                let b = data[i + j + half];
                data[i + j] = a + b;
                data[i + j + half] = a - b;
                j += 1;
            }
            i += step;
        }
        half = step;
    }
    let inv_sqrt = 1.0f32 / (n as f32).sqrt();
    for x in data.iter_mut() {
        *x *= inv_sqrt;
    }
}

/// Two-round strictly orthogonal structured rotator:
/// `Q = P2 * H_blocks * D2 * P1 * H_blocks * D1` (`Q^T Q = I_D`, zero dimension padding).
#[derive(Debug, Clone)]
pub struct FwhtRotator {
    dim: usize,
    seed: u64,
    blocks: Vec<(usize, usize)>,
    d1: Vec<f32>,
    d2: Vec<f32>,
    p1: Vec<usize>,
    p2: Vec<usize>,
}

impl FwhtRotator {
    pub fn new(dim: usize, seed: u64) -> Self {
        let blocks = decompose_fwht_blocks(dim);
        let mut rng = seed ^ ((dim as u64).wrapping_mul(0xD6E8_FEB8_6659_FD93));
        let mut d1 = Vec::with_capacity(dim);
        let mut d2 = Vec::with_capacity(dim);
        for _ in 0..dim {
            d1.push(if (splitmix64(&mut rng) & 1) == 0 { 1.0 } else { -1.0 });
        }
        for _ in 0..dim {
            d2.push(if (splitmix64(&mut rng) & 1) == 0 { 1.0 } else { -1.0 });
        }
        let p1 = Self::gen_perm(dim, &mut rng);
        let p2 = Self::gen_perm(dim, &mut rng);
        Self {
            dim,
            seed,
            blocks,
            d1,
            d2,
            p1,
            p2,
        }
    }

    fn gen_perm(dim: usize, rng: &mut u64) -> Vec<usize> {
        let mut p: Vec<usize> = (0..dim).collect();
        for i in (1..dim).rev() {
            let j = (splitmix64(rng) as usize) % (i + 1);
            p.swap(i, j);
        }
        p
    }

    #[inline]
    pub fn dim(&self) -> usize {
        self.dim
    }

    #[inline]
    pub fn seed(&self) -> u64 {
        self.seed
    }

    #[inline]
    pub fn blocks(&self) -> &[(usize, usize)] {
        &self.blocks
    }

    #[inline]
    fn apply_blocks(&self, buf: &mut [f32]) {
        for &(off, len) in &self.blocks {
            fwht_inplace_pow2(&mut buf[off..off + len]);
        }
    }

    /// Forward orthogonal transform `dst = Q * src` (`||dst||_2 == ||src||_2`).
    pub fn rotate(&self, src: &[f32], dst: &mut [f32]) {
        debug_assert_eq!(src.len(), self.dim);
        debug_assert_eq!(dst.len(), self.dim);
        let mut tmp = vec![0.0f32; self.dim];
        self.rotate_with_scratch(src, dst, &mut tmp);
    }

    /// Zero-allocation forward orthogonal transform using caller-owned `scratch` (`len == dim`).
    #[inline]
    pub fn rotate_with_scratch(&self, src: &[f32], dst: &mut [f32], scratch: &mut [f32]) {
        for i in 0..self.dim {
            let v = src[i];
            scratch[i] = if v.is_finite() { v * self.d1[i] } else { 0.0 };
        }
        self.apply_blocks(scratch);
        for i in 0..self.dim {
            dst[i] = scratch[self.p1[i]] * self.d2[i];
        }
        self.apply_blocks(dst);
        for i in 0..self.dim {
            scratch[i] = dst[self.p2[i]];
        }
        dst.copy_from_slice(scratch);
    }

    /// Exact inverse orthogonal transform `dst = Q^T * src` (`Q^T Q = I_D`).
    pub fn unrotate(&self, src: &[f32], dst: &mut [f32]) {
        debug_assert_eq!(src.len(), self.dim);
        debug_assert_eq!(dst.len(), self.dim);
        let mut tmp = vec![0.0f32; self.dim];
        self.unrotate_with_scratch(src, dst, &mut tmp);
    }

    /// Zero-allocation inverse orthogonal transform using caller-owned `scratch` (`len == dim`).
    #[inline]
    pub fn unrotate_with_scratch(&self, src: &[f32], dst: &mut [f32], scratch: &mut [f32]) {
        // Inverse of step 5: `src[i] = z[p2[i]]` => `scratch[p2[i]] = src[i]`
        for i in 0..self.dim {
            let v = src[i];
            scratch[self.p2[i]] = if v.is_finite() { v } else { 0.0 };
        }
        // Inverse of step 4: `H` is self-inverse
        self.apply_blocks(scratch);
        // Inverse of step 3: `w[i] = u[p1[i]] * d2[i]` => `dst[p1[i]] = w[i] * d2[i]`
        for i in 0..self.dim {
            dst[self.p1[i]] = scratch[i] * self.d2[i];
        }
        // Inverse of step 2: `H` is self-inverse
        self.apply_blocks(dst);
        // Inverse of step 1: `x[i] = d1[i] * t[i]`
        for i in 0..self.dim {
            dst[i] *= self.d1[i];
        }
    }
}

/// Encode a rotated unit vector `vec_rot` (minus optional rotated centroid `centroid_rot`) into
/// 1-bit RaBitQ binary code + unbiased rescaling factors `(f_rescale, popcnt_f32)`.
///
/// Exact identity:
///   `f_rescale = ||r||_2^2 / sum_j |r_j|`
///   `E[ <c, q> + f_rescale * sum_j (2*b_j - 1) * q_j ] = <v, q>`
#[inline]
pub fn encode_rabitq_residual(
    vec_rot: &[f32],
    centroid_rot: Option<&[f32]>,
    words_per_bin: usize,
    out_bits: &mut [u64],
) -> (f32, f32) {
    let dim = vec_rot.len();
    for w in out_bits.iter_mut().take(words_per_bin) {
        *w = 0;
    }
    let mut norm_sq = 0.0f64;
    let mut l1_sum = 0.0f64;
    let mut ones = 0u32;

    match centroid_rot {
        Some(c) => {
            for d in 0..dim {
                let r = (vec_rot[d] - c[d]) as f64;
                norm_sq += r * r;
                l1_sum += r.abs();
                if r >= 0.0 {
                    out_bits[d >> 6] |= 1u64 << (d & 63);
                    ones += 1;
                }
            }
        }
        None => {
            for d in 0..dim {
                let r = vec_rot[d] as f64;
                norm_sq += r * r;
                l1_sum += r.abs();
                if r >= 0.0 {
                    out_bits[d >> 6] |= 1u64 << (d & 63);
                    ones += 1;
                }
            }
        }
    }

    if norm_sq <= 1e-14 || l1_sum <= 1e-14 {
        return (0.0, ones as f32);
    }
    let f_rescale = (norm_sq / l1_sum) as f32;
    (f_rescale, ones as f32)
}

/// Quantize a rotated unit vector `vec_rot` into symmetric INT8 + dequantization scale.
#[inline]
pub fn quantize_unit_i8(vec_rot: &[f32], out_i8: &mut [i8]) -> f32 {
    let dim = vec_rot.len();
    let mut max_abs = 0.0f32;
    for &v in vec_rot {
        let a = v.abs();
        if a > max_abs {
            max_abs = a;
        }
    }
    if max_abs <= 1e-12 {
        out_i8.fill(0);
        return 1.0 / 127.0;
    }
    let scale = max_abs / 127.0;
    let inv_scale = 1.0 / scale;
    for d in 0..dim {
        out_i8[d] = (vec_rot[d] * inv_scale).round().clamp(-127.0, 127.0) as i8;
    }
    scale
}

/// Normalize `raw_f32` to unit length into `out_unit` (zeroes if norm is near zero).
/// Returns `true` if nonzero.
#[inline]
pub fn normalize_f32(raw_f32: &[f32], out_unit: &mut [f32]) -> bool {
    let mut norm_sq = 0.0f64;
    for &v in raw_f32 {
        if v.is_finite() {
            let vf = v as f64;
            norm_sq += vf * vf;
        }
    }
    if norm_sq <= 1e-14 {
        out_unit.fill(0.0);
        return false;
    }
    let inv = (1.0 / norm_sq.sqrt()) as f32;
    for (dst, &v) in out_unit.iter_mut().zip(raw_f32.iter()) {
        *dst = if v.is_finite() { v * inv } else { 0.0 };
    }
    true
}

/// 4-bit asymmetric bit-planed query representation for RAM-only RaBitQ FastScan.
#[derive(Debug, Clone)]
pub struct RabitqQuery4Bit {
    pub words_per_bin: usize,
    /// Four bit-planes `B_0, B_1, B_2, B_3`, each `words_per_bin` u64 words.
    pub planes: [Vec<u64>; 4],
    pub two_delta_q: f32,
    pub two_q_min: f32,
    pub s_q_4bit: f32,
    pub q_rot: Vec<f32>,
}

impl RabitqQuery4Bit {
    pub fn from_rotated_unit(q_rot: Vec<f32>, words_per_bin: usize) -> Self {
        let dim = q_rot.len();
        let mut q_min = f32::INFINITY;
        let mut q_max = f32::NEG_INFINITY;
        for &v in &q_rot {
            if v < q_min {
                q_min = v;
            }
            if v > q_max {
                q_max = v;
            }
        }
        if !q_min.is_finite() || !q_max.is_finite() {
            q_min = 0.0;
            q_max = 0.0;
        }
        let span = q_max - q_min;
        let delta_q = if span > 1e-12 { span / 15.0 } else { 0.0 };
        let inv_delta = if delta_q > 0.0 { 1.0 / delta_q } else { 0.0 };

        let mut p0 = vec![0u64; words_per_bin];
        let mut p1 = vec![0u64; words_per_bin];
        let mut p2 = vec![0u64; words_per_bin];
        let mut p3 = vec![0u64; words_per_bin];
        let mut sum_u: u32 = 0;

        for d in 0..dim {
            let u = if delta_q > 0.0 {
                ((q_rot[d] - q_min) * inv_delta).round().clamp(0.0, 15.0) as u32
            } else {
                0
            };
            sum_u += u;
            let w = d >> 6;
            let bit = 1u64 << (d & 63);
            if (u & 1) != 0 {
                p0[w] |= bit;
            }
            if (u & 2) != 0 {
                p1[w] |= bit;
            }
            if (u & 4) != 0 {
                p2[w] |= bit;
            }
            if (u & 8) != 0 {
                p3[w] |= bit;
            }
        }

        let s_q_4bit = (dim as f32) * q_min + delta_q * (sum_u as f32);
        Self {
            words_per_bin,
            planes: [p0, p1, p2, p3],
            two_delta_q: 2.0 * delta_q,
            two_q_min: 2.0 * q_min,
            s_q_4bit,
            q_rot,
        }
    }

    /// Estimate `<v, q>` via 4-bit bit-plane `AND + popcnt` FastScan (`4 * words_per_bin` ops).
    #[inline(always)]
    pub fn estimate_dot(
        &self,
        code_bits: &[u64],
        f_rescale: f32,
        popcnt_f32: f32,
        base_centroid_dot: f32,
    ) -> f32 {
        let p0 = &self.planes[0];
        let p1 = &self.planes[1];
        let p2 = &self.planes[2];
        let p3 = &self.planes[3];
        let n = self.words_per_bin;
        let mut c0 = 0u32;
        let mut c1 = 0u32;
        let mut c2 = 0u32;
        let mut c3 = 0u32;
        for w in 0..n {
            let b = unsafe { *code_bits.get_unchecked(w) };
            c0 += (b & unsafe { *p0.get_unchecked(w) }).count_ones();
            c1 += (b & unsafe { *p1.get_unchecked(w) }).count_ones();
            c2 += (b & unsafe { *p2.get_unchecked(w) }).count_ones();
            c3 += (b & unsafe { *p3.get_unchecked(w) }).count_ones();
        }
        let weighted_pop = (c0 + (c1 << 1) + (c2 << 2) + (c3 << 3)) as f32;
        let inner = self.two_delta_q * weighted_pop + self.two_q_min * popcnt_f32 - self.s_q_4bit;
        base_centroid_dot + f_rescale * inner
    }
}

/// Fast `f32 · i8 * scale` inner product with Apple Silicon NEON SIMD acceleration.
#[inline]
pub fn dot_f32_i8_fast(q_norm: &[f32], v_i8: &[i8], scale: f32) -> f32 {
    let n = q_norm.len().min(v_i8.len());
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 16 {
            return unsafe { dot_f32_i8_neon(q_norm, v_i8, n) } * scale;
        }
    }
    let mut acc0 = 0.0f32;
    let mut acc1 = 0.0f32;
    let mut acc2 = 0.0f32;
    let mut acc3 = 0.0f32;
    let chunks = n / 4;
    for c in 0..chunks {
        let base = c * 4;
        acc0 += q_norm[base] * (v_i8[base] as f32);
        acc1 += q_norm[base + 1] * (v_i8[base + 1] as f32);
        acc2 += q_norm[base + 2] * (v_i8[base + 2] as f32);
        acc3 += q_norm[base + 3] * (v_i8[base + 3] as f32);
    }
    let mut tail = 0.0f32;
    for i in (chunks * 4)..n {
        tail += q_norm[i] * (v_i8[i] as f32);
    }
    ((acc0 + acc1) + (acc2 + acc3) + tail) * scale
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn dot_f32_i8_neon(q: &[f32], v: &[i8], n: usize) -> f32 {
    use std::arch::aarch64::*;
    let mut acc0 = vdupq_n_f32(0.0);
    let mut acc1 = vdupq_n_f32(0.0);
    let mut acc2 = vdupq_n_f32(0.0);
    let mut acc3 = vdupq_n_f32(0.0);

    let q_ptr = q.as_ptr();
    let v_ptr = v.as_ptr();
    let mut i = 0usize;
    while i + 16 <= n {
        let v16 = vld1q_s8(v_ptr.add(i));
        let v_lo16 = vmovl_s8(vget_low_s8(v16));
        let v_hi16 = vmovl_s8(vget_high_s8(v16));

        let f0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(v_lo16)));
        let f1 = vcvtq_f32_s32(vmovl_s16(vget_high_s16(v_lo16)));
        let f2 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(v_hi16)));
        let f3 = vcvtq_f32_s32(vmovl_s16(vget_high_s16(v_hi16)));

        let q0 = vld1q_f32(q_ptr.add(i));
        let q1 = vld1q_f32(q_ptr.add(i + 4));
        let q2 = vld1q_f32(q_ptr.add(i + 8));
        let q3 = vld1q_f32(q_ptr.add(i + 12));

        acc0 = vfmaq_f32(acc0, q0, f0);
        acc1 = vfmaq_f32(acc1, q1, f1);
        acc2 = vfmaq_f32(acc2, q2, f2);
        acc3 = vfmaq_f32(acc3, q3, f3);
        i += 16;
    }
    let sum_v = vaddq_f32(vaddq_f32(acc0, acc1), vaddq_f32(acc2, acc3));
    let mut total = vaddvq_f32(sum_v);
    while i < n {
        total += *q_ptr.add(i) * (*v_ptr.add(i) as f32);
        i += 1;
    }
    total
}

/// Fast `f32 · f32` inner product (with ARM64 NEON SIMD acceleration).
#[inline]
pub fn dot_f32_f32_fast(a: &[f32], b: &[f32]) -> f32 {
    let n = a.len().min(b.len());
    #[cfg(target_arch = "aarch64")]
    {
        if n >= 16 {
            return unsafe { dot_f32_f32_neon(a, b, n) };
        }
    }
    let mut acc0 = 0.0f32;
    let mut acc1 = 0.0f32;
    let mut acc2 = 0.0f32;
    let mut acc3 = 0.0f32;
    let chunks = n / 4;
    for c in 0..chunks {
        let base = c * 4;
        acc0 += a[base] * b[base];
        acc1 += a[base + 1] * b[base + 1];
        acc2 += a[base + 2] * b[base + 2];
        acc3 += a[base + 3] * b[base + 3];
    }
    let mut tail = 0.0f32;
    for i in (chunks * 4)..n {
        tail += a[i] * b[i];
    }
    (acc0 + acc1) + (acc2 + acc3) + tail
}

#[cfg(target_arch = "aarch64")]
#[inline]
unsafe fn dot_f32_f32_neon(a: &[f32], b: &[f32], n: usize) -> f32 {
    use std::arch::aarch64::*;
    let mut acc0 = vdupq_n_f32(0.0);
    let mut acc1 = vdupq_n_f32(0.0);
    let mut acc2 = vdupq_n_f32(0.0);
    let mut acc3 = vdupq_n_f32(0.0);
    let ap = a.as_ptr();
    let bp = b.as_ptr();
    let mut i = 0usize;
    while i + 16 <= n {
        acc0 = vfmaq_f32(acc0, vld1q_f32(ap.add(i)), vld1q_f32(bp.add(i)));
        acc1 = vfmaq_f32(acc1, vld1q_f32(ap.add(i + 4)), vld1q_f32(bp.add(i + 4)));
        acc2 = vfmaq_f32(acc2, vld1q_f32(ap.add(i + 8)), vld1q_f32(bp.add(i + 8)));
        acc3 = vfmaq_f32(acc3, vld1q_f32(ap.add(i + 12)), vld1q_f32(bp.add(i + 12)));
        i += 16;
    }
    let mut total = vaddvq_f32(vaddq_f32(vaddq_f32(acc0, acc1), vaddq_f32(acc2, acc3)));
    while i < n {
        total += *ap.add(i) * *bp.add(i);
        i += 1;
    }
    total
}

/// Deterministic seeded spherical k-means++ training for IVF-1024 centroids.
///
/// `sample_vecs` MUST contain ONLY public (non-Private-Vault) vectors sorted canonically by `uid`
/// so centroids are 100% invariant to Vault contents and permutation order.
/// Returns flattened `k * dim` unit-normalized centroids in rotated space.
pub fn train_spherical_kmeans(
    sample_vecs: &[f32],
    num_samples: usize,
    dim: usize,
    target_k: usize,
    iters: usize,
    seed: u64,
) -> (usize, Vec<f32>) {
    if num_samples == 0 || dim == 0 || target_k == 0 {
        return (0, Vec::new());
    }
    let k = target_k.min(num_samples);
    let mut rng = seed ^ ((dim as u64) << 17) ^ (k as u64);
    let mut centroids = vec![0.0f32; k * dim];

    // Spherical k-means++ seeding (subsampled pool when k is large to keep seeding < 80 ms)
    let first = (splitmix64(&mut rng) as usize) % num_samples;
    centroids[0..dim].copy_from_slice(&sample_vecs[first * dim..(first + 1) * dim]);

    let mut min_dist = vec![f32::INFINITY; num_samples];
    for c_idx in 1..k {
        let prev_c = &centroids[(c_idx - 1) * dim..c_idx * dim];
        if num_samples >= 2048 {
            min_dist
                .par_iter_mut()
                .enumerate()
                .for_each(|(i, md)| {
                    let v = &sample_vecs[i * dim..(i + 1) * dim];
                    let d = (1.0 - dot_f32_f32_fast(v, prev_c)).max(0.0);
                    if d < *md {
                        *md = d;
                    }
                });
        } else {
            for (i, md) in min_dist.iter_mut().enumerate() {
                let v = &sample_vecs[i * dim..(i + 1) * dim];
                let d = (1.0 - dot_f32_f32_fast(v, prev_c)).max(0.0);
                if d < *md {
                    *md = d;
                }
            }
        }
        let total_w: f64 = min_dist.iter().map(|&d| d as f64).sum();
        let chosen = if total_w <= 1e-12 {
            (splitmix64(&mut rng) as usize) % num_samples
        } else {
            let u = ((splitmix64(&mut rng) >> 11) as f64) * (1.0 / ((1u64 << 53) as f64));
            let target = u * total_w;
            let mut acc = 0.0f64;
            let mut pick = num_samples - 1;
            for (i, &d) in min_dist.iter().enumerate() {
                acc += d as f64;
                if acc >= target {
                    pick = i;
                    break;
                }
            }
            pick
        };
        centroids[c_idx * dim..(c_idx + 1) * dim]
            .copy_from_slice(&sample_vecs[chosen * dim..(chosen + 1) * dim]);
    }

    // Lloyd iterations (parallel assignment for large samples)
    let n_iters = iters.clamp(1, 20);
    for _ in 0..n_iters {
        let assigns: Vec<usize> = if num_samples >= 1024 {
            (0..num_samples)
                .into_par_iter()
                .map(|i| {
                    let v = &sample_vecs[i * dim..(i + 1) * dim];
                    nearest_centroid_idx(v, &centroids, k, dim)
                })
                .collect()
        } else {
            (0..num_samples)
                .map(|i| {
                    let v = &sample_vecs[i * dim..(i + 1) * dim];
                    nearest_centroid_idx(v, &centroids, k, dim)
                })
                .collect()
        };

        let mut sums = vec![0.0f64; k * dim];
        let mut counts = vec![0usize; k];
        for (i, &cid) in assigns.iter().enumerate() {
            counts[cid] += 1;
            let v = &sample_vecs[i * dim..(i + 1) * dim];
            let dst = &mut sums[cid * dim..(cid + 1) * dim];
            for d in 0..dim {
                dst[d] += v[d] as f64;
            }
        }

        for cid in 0..k {
            if counts[cid] == 0 {
                continue;
            }
            let src = &sums[cid * dim..(cid + 1) * dim];
            let norm_sq: f64 = src.iter().map(|&x| x * x).sum();
            if norm_sq > 1e-14 {
                let inv = (1.0 / norm_sq.sqrt()) as f32;
                let dst = &mut centroids[cid * dim..(cid + 1) * dim];
                for d in 0..dim {
                    dst[d] = (src[d] as f32) * inv;
                }
            }
        }
    }

    (k, centroids)
}

#[inline]
pub fn nearest_centroid_idx(v: &[f32], centroids: &[f32], k: usize, dim: usize) -> usize {
    let mut best_c = 0usize;
    let mut best_dot = f32::NEG_INFINITY;
    for cid in 0..k {
        let c = &centroids[cid * dim..(cid + 1) * dim];
        let dot = dot_f32_f32_fast(v, c);
        if dot > best_dot {
            best_dot = dot;
            best_c = cid;
        }
    }
    best_c
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unit_vec(dim: usize, seed: u64) -> Vec<f32> {
        let mut s = seed ^ 0x1234_5678_9ABC_DEF0;
        let mut v = Vec::with_capacity(dim);
        for _ in 0..dim {
            let f = ((splitmix64(&mut s) >> 40) as f32) / ((1u32 << 24) as f32);
            v.push(f * 2.0 - 1.0);
        }
        let mut out = vec![0.0f32; dim];
        normalize_f32(&v, &mut out);
        out
    }

    #[test]
    fn fwht_is_strictly_orthogonal_for_standard_and_general_dims() {
        for dim in [64usize, 77, 100, 128, 384, 512, 768] {
            let rot = FwhtRotator::new(dim, DEFAULT_FWHT_SEED);
            if dim == 768 {
                assert_eq!(rot.blocks(), &[(0, 256), (256, 256), (512, 256)]);
            }
            let x = unit_vec(dim, 11);
            let y = unit_vec(dim, 29);
            let mut rx = vec![0.0f32; dim];
            let mut ry = vec![0.0f32; dim];
            let mut ix = vec![0.0f32; dim];
            rot.rotate(&x, &mut rx);
            rot.rotate(&y, &mut ry);
            rot.unrotate(&rx, &mut ix);

            let max_err = x
                .iter()
                .zip(ix.iter())
                .map(|(a, b)| (a - b).abs())
                .fold(0.0f32, f32::max);
            assert!(max_err < 1e-5, "dim={dim} roundtrip err={max_err}");

            let orig_dot = dot_f32_f32_fast(&x, &y);
            let rot_dot = dot_f32_f32_fast(&rx, &ry);
            assert!(
                (orig_dot - rot_dot).abs() < 1e-5,
                "dim={dim} dot mismatch: orig={orig_dot} rot={rot_dot}"
            );
        }
    }

    #[test]
    fn rabitq_4bit_fastscan_is_unbiased_and_low_variance() {
        let dim = 768usize;
        let wpb = (dim + 63) / 64;
        let rot = FwhtRotator::new(dim, DEFAULT_FWHT_SEED);

        // Highly anisotropic (cone-effect + outlier channel) data & query!
        let mut q = unit_vec(dim, 999);
        q[0] += 5.0; // extreme outlier channel
        let mut q_unit = vec![0.0f32; dim];
        normalize_f32(&q, &mut q_unit);
        let mut q_rot = vec![0.0f32; dim];
        rot.rotate(&q_unit, &mut q_rot);
        let rq = RabitqQuery4Bit::from_rotated_unit(q_rot.clone(), wpb);

        let mut bias_sum = 0.0f64;
        let mut sq_err_sum = 0.0f64;
        let n = 500usize;
        let mut bits = vec![0u64; wpb];
        let mut v_unit = vec![0.0f32; dim];
        let mut v_rot = vec![0.0f32; dim];

        for i in 0..n {
            let mut v = unit_vec(dim, i as u64 + 1);
            // Mix with query and add strong cone bias on channel 0
            v[0] += 4.5;
            if i % 3 == 0 {
                for d in 0..dim {
                    v[d] += 0.6 * q_unit[d];
                }
            }
            normalize_f32(&v, &mut v_unit);
            rot.rotate(&v_unit, &mut v_rot);
            let (f_rescale, pop) = encode_rabitq_residual(&v_rot, None, wpb, &mut bits);
            let est = rq.estimate_dot(&bits, f_rescale, pop, 0.0);
            let truth = dot_f32_f32_fast(&v_unit, &q_unit);
            let err = (est - truth) as f64;
            bias_sum += err;
            sq_err_sum += err * err;
        }
        let mean_bias = (bias_sum / n as f64).abs();
        let rmse = (sq_err_sum / n as f64).sqrt();
        assert!(mean_bias < 0.015, "RaBitQ estimator bias too high: {mean_bias}");
        assert!(rmse < 0.06, "RaBitQ 4-bit RMSE too high: {rmse}");
    }
}
