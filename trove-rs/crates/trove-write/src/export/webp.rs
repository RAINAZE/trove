//! Lossless VP8L encoder for platforms without a WebP destination.

const VP8L_CACHE_BITS: u32 = 6;
const VP8L_CACHE_SIZE: usize = 1 << VP8L_CACHE_BITS;
const VP8L_MAX_LEN: usize = 4096;
const VP8L_MAX_DIST: usize = 1 << 18;
const VP8L_HASH_BITS: usize = 15;
const VP8L_HASH_SIZE: usize = 1 << VP8L_HASH_BITS;
const VP8L_CL_ORDER: [usize; 19] = [
    17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
];

struct LsbBitWriter {
    bytes: Vec<u8>,
    bit_buf: u64,
    bit_cnt: u32,
}

impl LsbBitWriter {
    fn with_capacity(cap: usize) -> Self {
        Self {
            bytes: Vec::with_capacity(cap),
            bit_buf: 0,
            bit_cnt: 0,
        }
    }

    #[inline]
    fn write_bits(&mut self, val: u32, nbits: u32) {
        if nbits == 0 {
            return;
        }
        debug_assert!(nbits <= 32);
        let mask = if nbits == 32 {
            u64::from(u32::MAX)
        } else {
            (1u64 << nbits) - 1
        };
        self.bit_buf |= (u64::from(val) & mask) << self.bit_cnt;
        self.bit_cnt += nbits;
        while self.bit_cnt >= 8 {
            self.bytes.push((self.bit_buf & 0xFF) as u8);
            self.bit_buf >>= 8;
            self.bit_cnt -= 8;
        }
    }

    fn finish(mut self) -> Vec<u8> {
        if self.bit_cnt > 0 {
            self.bytes.push((self.bit_buf & 0xFF) as u8);
            self.bit_buf = 0;
            self.bit_cnt = 0;
        }
        self.bytes
    }
}

#[inline]
fn vp8l_color_cache_hash(argb: u32) -> usize {
    (0x1e35_a7bd_u32.wrapping_mul(argb) >> (32 - VP8L_CACHE_BITS)) as usize
}

#[inline]
fn vp8l_prefix_encode(value_1based: u32) -> (u16, u32, u32) {
    debug_assert!(value_1based >= 1);
    if value_1based <= 4 {
        return ((value_1based - 1) as u16, 0, 0);
    }
    let val = value_1based - 1;
    let highest_bit = 31 - val.leading_zeros();
    let extra_bits = highest_bit - 1;
    let second_bit = (val >> extra_bits) & 1;
    let code = (2 + 2 * extra_bits + second_bit) as u16;
    let extra_val = val & ((1u32 << extra_bits) - 1);
    (code, extra_bits, extra_val)
}

#[inline]
fn vp8l_plane_code(dist: usize, width: usize) -> u32 {
    if dist == width {
        1 // RFC 9649 kDistanceMap[0] = (0, 1) -> above
    } else if dist == 1 {
        2 // kDistanceMap[1] = (1, 0) -> left
    } else if dist == width + 1 {
        3 // kDistanceMap[2] = (1, 1) -> top-left
    } else if width >= 2 && dist == width - 1 {
        4 // kDistanceMap[3] = (-1, 1) -> top-right
    } else {
        (dist as u32) + 120
    }
}

#[inline]
fn vp8l_hash_pair(a: u32, b: u32) -> usize {
    let h = a
        .wrapping_mul(0x1e35_a7bd)
        .wrapping_add(b.wrapping_mul(0x9e37_79b9));
    ((h ^ (h >> 16)) as usize) & (VP8L_HASH_SIZE - 1)
}

#[derive(Clone, Copy)]
enum Vp8lToken {
    Literal(u32),
    CacheHit(u8),
    Copy { len: u16, dist: u32 },
}

/// Build exact Kraft-complete length-limited (`<= max_bits`) canonical Huffman code lengths.
fn build_huffman_lengths(freqs: &[u32], max_bits: u8) -> Vec<u8> {
    use std::cmp::Reverse;
    use std::collections::BinaryHeap;

    let n = freqs.len();
    let mut lens = vec![0u8; n];
    let active: Vec<(usize, u32)> = freqs
        .iter()
        .enumerate()
        .filter_map(|(s, &f)| if f > 0 { Some((s, f)) } else { None })
        .collect();
    if active.is_empty() {
        return lens;
    }
    if active.len() == 1 {
        let s0 = active[0].0;
        lens[s0] = 1;
        // Normal Huffman needs Kraft sum == 1.0 -> add a 2nd dummy symbol of length 1 if needed.
        let s1 = if s0 == 0 { 1.min(n - 1) } else { 0 };
        if s1 != s0 {
            lens[s1] = 1;
        }
        return lens;
    }

    // Build standard binary Huffman tree using a min-heap
    struct Node {
        left: i32,
        right: i32,
        sym: i32,
    }
    let mut nodes: Vec<Node> = Vec::with_capacity(active.len() * 2);
    let mut heap: BinaryHeap<Reverse<(u64, usize)>> = BinaryHeap::with_capacity(active.len());
    for &(sym, freq) in &active {
        let idx = nodes.len();
        nodes.push(Node {
            left: -1,
            right: -1,
            sym: sym as i32,
        });
        heap.push(Reverse((freq as u64, idx)));
    }
    while heap.len() > 1 {
        let Reverse((fa, a)) = heap.pop().unwrap();
        let Reverse((fb, b)) = heap.pop().unwrap();
        let idx = nodes.len();
        nodes.push(Node {
            left: a as i32,
            right: b as i32,
            sym: -1,
        });
        heap.push(Reverse((fa + fb, idx)));
    }
    let root = heap.pop().unwrap().0 .1;
    let mut stack = vec![(root, 0u8)];
    let mut need_clamp = false;
    while let Some((ni, depth)) = stack.pop() {
        let nd = &nodes[ni];
        if nd.sym >= 0 {
            let d = depth.max(1);
            if d > max_bits {
                need_clamp = true;
            }
            lens[nd.sym as usize] = d.min(max_bits);
        } else {
            stack.push((nd.left as usize, depth.saturating_add(1)));
            stack.push((nd.right as usize, depth.saturating_add(1)));
        }
    }

    if need_clamp {
        // Exact Kraft repair so sum_{l>0} 2^(max_bits - l) == 2^max_bits
        let target: u64 = 1u64 << max_bits;
        let mut sorted_syms: Vec<(u32, usize)> = active.iter().map(|&(s, f)| (f, s)).collect();
        sorted_syms.sort_unstable(); // lowest freq first

        let mut kraft: u64 = active
            .iter()
            .map(|&(s, _)| 1u64 << (max_bits - lens[s]))
            .sum();

        while kraft > target {
            let mut changed = false;
            for &(_, s) in &sorted_syms {
                if lens[s] < max_bits {
                    let old_w = 1u64 << (max_bits - lens[s]);
                    lens[s] += 1;
                    let new_w = 1u64 << (max_bits - lens[s]);
                    kraft -= old_w - new_w;
                    changed = true;
                    if kraft <= target {
                        break;
                    }
                }
            }
            if !changed {
                break;
            }
        }
        while kraft < target {
            let mut changed = false;
            for &(_, s) in sorted_syms.iter().rev() {
                if lens[s] > 1 {
                    let delta = 1u64 << (max_bits - lens[s]);
                    if kraft + delta <= target {
                        lens[s] -= 1;
                        kraft += delta;
                        changed = true;
                        if kraft == target {
                            break;
                        }
                    }
                }
            }
            if !changed {
                break;
            }
        }
    }
    lens
}

/// Assign canonical LSB-first VP8L codes from `lens` (each entry: `(lsb_code, bit_len)`).
fn build_canonical_codes(lens: &[u8], max_bits: usize) -> Vec<(u32, u8)> {
    let mut bl_count = vec![0u32; max_bits + 1];
    for &l in lens {
        if l > 0 && (l as usize) <= max_bits {
            bl_count[l as usize] += 1;
        }
    }
    let mut next_code = vec![0u32; max_bits + 1];
    let mut code = 0u32;
    for bits in 1..=max_bits {
        code = (code + bl_count[bits - 1]) << 1;
        next_code[bits] = code;
    }
    let mut out = vec![(0u32, 0u8); lens.len()];
    for (sym, &l) in lens.iter().enumerate() {
        if l > 0 {
            let msb = next_code[l as usize];
            next_code[l as usize] += 1;
            let lsb = msb.reverse_bits() >> (32 - l as u32);
            out[sym] = (lsb, l);
        }
    }
    out
}

enum Vp8lPrefixTable {
    Simple1(u16),
    Simple2(u16, u16),
    Normal {
        lens: Vec<u8>,
        codes: Vec<(u32, u8)>,
    },
}

impl Vp8lPrefixTable {
    fn from_freqs(freqs: &[u32]) -> Self {
        let mut nonzero = Vec::new();
        for (s, &f) in freqs.iter().enumerate() {
            if f > 0 {
                nonzero.push(s);
            }
        }
        match nonzero.as_slice() {
            [] => Self::Simple1(0),
            &[s0] if s0 <= 255 => Self::Simple1(s0 as u16),
            &[s0, s1] if s0 <= 255 && s1 <= 255 => Self::Simple2(s0 as u16, s1 as u16),
            _ => {
                let lens = build_huffman_lengths(freqs, 15);
                let codes = build_canonical_codes(&lens, 15);
                Self::Normal { lens, codes }
            }
        }
    }

    fn write_header(&self, bw: &mut LsbBitWriter) {
        match self {
            Self::Simple1(s0) => {
                bw.write_bits(1, 1); // simple
                bw.write_bits(0, 1); // 1 symbol
                if *s0 <= 1 {
                    bw.write_bits(0, 1); // 1-bit symbol
                    bw.write_bits(u32::from(*s0), 1);
                } else {
                    bw.write_bits(1, 1); // 8-bit symbol
                    bw.write_bits(u32::from(*s0), 8);
                }
            }
            Self::Simple2(s0, s1) => {
                bw.write_bits(1, 1); // simple
                bw.write_bits(1, 1); // 2 symbols
                if *s0 <= 1 {
                    bw.write_bits(0, 1);
                    bw.write_bits(u32::from(*s0), 1);
                } else {
                    bw.write_bits(1, 1);
                    bw.write_bits(u32::from(*s0), 8);
                }
                bw.write_bits(u32::from(*s1), 8);
            }
            Self::Normal { lens, .. } => {
                // RLE encode `lens` using symbols 0..=18
                let mut rle: Vec<(u8, u8, u8)> = Vec::with_capacity(lens.len());
                let mut cl_freqs = [0u32; 19];
                let mut i = 0usize;
                let mut prev_nonzero = 8u8;
                while i < lens.len() {
                    let cur = lens[i];
                    let mut run = 1usize;
                    while i + run < lens.len() && lens[i + run] == cur {
                        run += 1;
                    }
                    if cur == 0 {
                        let mut rem = run;
                        while rem > 0 {
                            if rem >= 11 {
                                let take = rem.min(138);
                                rle.push((18, (take - 11) as u8, 7));
                                cl_freqs[18] += 1;
                                rem -= take;
                            } else if rem >= 3 {
                                let take = rem.min(10);
                                rle.push((17, (take - 3) as u8, 3));
                                cl_freqs[17] += 1;
                                rem -= take;
                            } else {
                                rle.push((0, 0, 0));
                                cl_freqs[0] += 1;
                                rem -= 1;
                            }
                        }
                    } else {
                        let mut rem = run;
                        if cur != prev_nonzero || i == 0 {
                            rle.push((cur, 0, 0));
                            cl_freqs[cur as usize] += 1;
                            prev_nonzero = cur;
                            rem -= 1;
                        }
                        while rem > 0 {
                            if rem >= 3 {
                                let take = rem.min(6);
                                rle.push((16, (take - 3) as u8, 2));
                                cl_freqs[16] += 1;
                                rem -= take;
                            } else {
                                rle.push((cur, 0, 0));
                                cl_freqs[cur as usize] += 1;
                                rem -= 1;
                            }
                        }
                    }
                    i += run;
                }

                let cl_lens = build_huffman_lengths(&cl_freqs, 7);
                let cl_codes = build_canonical_codes(&cl_lens, 7);

                let mut num_cl = 19usize;
                while num_cl > 4 && cl_lens[VP8L_CL_ORDER[num_cl - 1]] == 0 {
                    num_cl -= 1;
                }

                bw.write_bits(0, 1); // normal code
                bw.write_bits((num_cl - 4) as u32, 4);
                for &ord in &VP8L_CL_ORDER[..num_cl] {
                    bw.write_bits(u32::from(cl_lens[ord]), 3);
                }
                bw.write_bits(0, 1); // use_max_symbol = 0 (decode full alphabet)
                for &(sym, extra, nbits) in &rle {
                    let (code, clen) = cl_codes[sym as usize];
                    bw.write_bits(code, u32::from(clen));
                    if nbits > 0 {
                        bw.write_bits(u32::from(extra), u32::from(nbits));
                    }
                }
            }
        }
    }

    #[inline]
    fn write_symbol(&self, bw: &mut LsbBitWriter, sym: usize) {
        match self {
            Self::Simple1(_) => {}
            Self::Simple2(s0, _) => {
                bw.write_bits(u32::from(sym != usize::from(*s0)), 1);
            }
            Self::Normal { codes, .. } => {
                let (code, len) = codes[sym];
                bw.write_bits(code, u32::from(len));
            }
        }
    }
}

/// Encode tightly-packed straight-alpha RGBA8888 pixels into a spec-compliant compressed
/// lossless WebP (`VP8L`, RFC 9649) using Subtract-Green transform, 64-entry Color Cache,
/// hash-chain LZ77 backward references (with 2D plane distance codes), and canonical Huffman coding.
pub fn encode_webp_lossless_rgba(rgba: &[u8], width: u32, height: u32) -> Result<Vec<u8>, String> {
    if width == 0 || height == 0 || width > 16_383 || height > 16_383 {
        return Err(format!(
            "WebP 尺寸超限或非法：{width}×{height}（支持 1..=16383）"
        ));
    }
    let npixels = (width as usize)
        .checked_mul(height as usize)
        .ok_or_else(|| "WebP 像素数溢出".to_string())?;
    let expected = npixels
        .checked_mul(4)
        .ok_or_else(|| "WebP 像素数溢出".to_string())?;
    if rgba.len() < expected {
        return Err("WebP RGBA 缓冲区不足".into());
    }
    let slice = &rgba[..expected];
    let w_us = width as usize;

    // 1. Convert RGBA -> Subtract-Green transformed ARGB (`R' = R - G`, `B' = B - G`)
    let mut alpha_used = false;
    let mut pixels = Vec::with_capacity(npixels);
    for px in slice.chunks_exact(4) {
        let r = px[0];
        let g = px[1];
        let b = px[2];
        let a = px[3];
        if a < 255 {
            alpha_used = true;
        }
        let rg = r.wrapping_sub(g);
        let bg = b.wrapping_sub(g);
        let argb = ((a as u32) << 24) | ((rg as u32) << 16) | ((g as u32) << 8) | (bg as u32);
        pixels.push(argb);
    }

    // 2. Hash-chain LZ77 + 64-entry Color Cache tokenization
    let mut tokens: Vec<Vp8lToken> = Vec::with_capacity(npixels / 2 + 16);
    let mut head = vec![u32::MAX; VP8L_HASH_SIZE];
    let mut prev = vec![u32::MAX; npixels];
    let mut cache = [0u32; VP8L_CACHE_SIZE];
    let mut cache_valid = [false; VP8L_CACHE_SIZE];

    let mut green_freqs = vec![0u32; 256 + 24 + VP8L_CACHE_SIZE];
    let mut red_freqs = [0u32; 256];
    let mut blue_freqs = [0u32; 256];
    let mut alpha_freqs = [0u32; 256];
    let mut dist_freqs = [0u32; 40];

    let mut pos = 0usize;
    while pos < npixels {
        let cur = pixels[pos];

        // Check fast 2D & hash-chain LZ77 matches (need >= 2 pixels for a worthwhile match)
        let mut best_len = 0usize;
        let mut best_dist = 0usize;
        let max_match = (npixels - pos).min(VP8L_MAX_LEN);

        if max_match >= 2 {
            // Priority check: left (d=1) and above (d=width) RLE/vertical copies (distance codes 1 & 2!)
            for cand_d in [1usize, w_us] {
                if pos >= cand_d && pixels[pos - cand_d] == cur {
                    let mut mlen = 1usize;
                    while mlen < max_match && pixels[pos - cand_d + mlen] == pixels[pos + mlen] {
                        mlen += 1;
                    }
                    if mlen > best_len && mlen >= 2 {
                        best_len = mlen;
                        best_dist = cand_d;
                    }
                }
            }

            // Hash-chain search on 2-pixel window
            if best_len < 64 && pos + 1 < npixels {
                let h = vp8l_hash_pair(cur, pixels[pos + 1]);
                let mut cand = head[h];
                let mut depth = 0usize;
                while cand != u32::MAX && depth < 12 {
                    let cpos = cand as usize;
                    let dist = pos - cpos;
                    if dist > VP8L_MAX_DIST {
                        break;
                    }
                    if pixels[cpos] == cur && pixels[cpos + 1] == pixels[pos + 1] {
                        let mut mlen = 2usize;
                        while mlen < max_match && pixels[cpos + mlen] == pixels[pos + mlen] {
                            mlen += 1;
                        }
                        if mlen >= 3 && mlen > best_len {
                            best_len = mlen;
                            best_dist = dist;
                            if best_len >= 64 {
                                break;
                            }
                        }
                    }
                    cand = prev[cpos];
                    depth += 1;
                }
            }
        }

        if best_len >= 3 || (best_len >= 2 && (best_dist == 1 || best_dist == w_us)) {
            let (lcode, _, _) = vp8l_prefix_encode(best_len as u32);
            let pcode = vp8l_plane_code(best_dist, w_us);
            let (dcode, _, _) = vp8l_prefix_encode(pcode);
            green_freqs[256 + lcode as usize] += 1;
            dist_freqs[dcode as usize] += 1;
            tokens.push(Vp8lToken::Copy {
                len: best_len as u16,
                dist: best_dist as u32,
            });
            // Update hash chain & color cache for all copied pixels
            let end_pos = pos + best_len;
            while pos < end_pos {
                let px = pixels[pos];
                let ch = vp8l_color_cache_hash(px);
                cache[ch] = px;
                cache_valid[ch] = true;
                if pos + 1 < npixels {
                    let h = vp8l_hash_pair(px, pixels[pos + 1]);
                    prev[pos] = head[h];
                    head[h] = pos as u32;
                }
                pos += 1;
            }
        } else {
            let ch = vp8l_color_cache_hash(cur);
            if cache_valid[ch] && cache[ch] == cur {
                green_freqs[280 + ch] += 1;
                tokens.push(Vp8lToken::CacheHit(ch as u8));
            } else {
                let a = ((cur >> 24) & 0xFF) as usize;
                let r = ((cur >> 16) & 0xFF) as usize;
                let g = ((cur >> 8) & 0xFF) as usize;
                let b = (cur & 0xFF) as usize;
                green_freqs[g] += 1;
                red_freqs[r] += 1;
                blue_freqs[b] += 1;
                alpha_freqs[a] += 1;
                tokens.push(Vp8lToken::Literal(cur));
                cache[ch] = cur;
                cache_valid[ch] = true;
            }
            if pos + 1 < npixels {
                let h = vp8l_hash_pair(cur, pixels[pos + 1]);
                prev[pos] = head[h];
                head[h] = pos as u32;
            }
            pos += 1;
        }
    }

    // 3. Build optimal canonical Huffman prefix codes
    let g_tbl = Vp8lPrefixTable::from_freqs(&green_freqs);
    let r_tbl = Vp8lPrefixTable::from_freqs(&red_freqs);
    let b_tbl = Vp8lPrefixTable::from_freqs(&blue_freqs);
    let a_tbl = Vp8lPrefixTable::from_freqs(&alpha_freqs);
    let d_tbl = Vp8lPrefixTable::from_freqs(&dist_freqs);

    // 4. Emit RFC 9649 VP8L bitstream
    let mut bw = LsbBitWriter::with_capacity(expected / 4 + 256);
    bw.write_bits(0x2F, 8); // VP8L signature
    bw.write_bits(width - 1, 14);
    bw.write_bits(height - 1, 14);
    bw.write_bits(u32::from(alpha_used), 1);
    bw.write_bits(0, 3); // version = 0

    // Transform: Subtract-Green (type 2 = 0b10), then end of transforms (0)
    bw.write_bits(1, 1);
    bw.write_bits(2, 2);
    bw.write_bits(0, 1);

    // Color cache enabled: cache_bits = 6 (64 entries)
    bw.write_bits(1, 1);
    bw.write_bits(VP8L_CACHE_BITS, 4);

    // Single Huffman meta group
    bw.write_bits(0, 1);

    // Write 5 prefix code headers
    g_tbl.write_header(&mut bw);
    r_tbl.write_header(&mut bw);
    b_tbl.write_header(&mut bw);
    a_tbl.write_header(&mut bw);
    d_tbl.write_header(&mut bw);

    // Emit compressed token stream
    for tok in tokens {
        match tok {
            Vp8lToken::Literal(argb) => {
                let a = ((argb >> 24) & 0xFF) as usize;
                let r = ((argb >> 16) & 0xFF) as usize;
                let g = ((argb >> 8) & 0xFF) as usize;
                let b = (argb & 0xFF) as usize;
                g_tbl.write_symbol(&mut bw, g);
                r_tbl.write_symbol(&mut bw, r);
                b_tbl.write_symbol(&mut bw, b);
                a_tbl.write_symbol(&mut bw, a);
            }
            Vp8lToken::CacheHit(idx) => {
                g_tbl.write_symbol(&mut bw, 280 + usize::from(idx));
            }
            Vp8lToken::Copy { len, dist } => {
                let (lcode, l_eb, l_ev) = vp8l_prefix_encode(u32::from(len));
                g_tbl.write_symbol(&mut bw, 256 + usize::from(lcode));
                if l_eb > 0 {
                    bw.write_bits(l_ev, l_eb);
                }
                let pcode = vp8l_plane_code(dist as usize, w_us);
                let (dcode, d_eb, d_ev) = vp8l_prefix_encode(pcode);
                d_tbl.write_symbol(&mut bw, usize::from(dcode));
                if d_eb > 0 {
                    bw.write_bits(d_ev, d_eb);
                }
            }
        }
    }

    let vp8l = bw.finish();

    let pad = vp8l.len() & 1;
    let riff_size = (4 + 8 + vp8l.len() + pad) as u32;
    let mut out = Vec::with_capacity(12 + 8 + vp8l.len() + pad);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_size.to_le_bytes());
    out.extend_from_slice(b"WEBP");
    out.extend_from_slice(b"VP8L");
    out.extend_from_slice(&(vp8l.len() as u32).to_le_bytes());
    out.extend_from_slice(&vp8l);
    if pad == 1 {
        out.push(0);
    }
    Ok(out)
}
