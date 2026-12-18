//! Calibrated reciprocal-rank fusion for pre-ranked keyword and semantic lists.
//! Unlike VecIndex's raw BM25F mode, the keyword input has ranks but no scores.

use std::collections::HashMap;

#[derive(Default, Debug)]
pub struct RankedHit {
    pub uid: u64,
    pub score: f32,
    pub cosine: f32,
    pub lexical_rank: u32,
    pub semantic_rank: u32,
}

fn calibrate(mut scores: Vec<f32>, floor: f32) -> (Vec<f32>, f32) {
    match scores.len() {
        0 => return (scores, 0.0),
        1 => return (vec![0.75], 1.5),
        _ => {}
    }
    let n = scores.len() as f64;
    let mean = scores.iter().map(|&x| f64::from(x)).sum::<f64>() / n;
    let var = scores.iter().map(|&x| (f64::from(x) - mean).powi(2)).sum::<f64>() / n;
    let std = var.sqrt().max(f64::from(floor));
    let mut peak = 0.0_f32;
    for x in &mut scores {
        let z = ((f64::from(*x) - mean) / std) as f32;
        peak = peak.max(z);
        *x = (1.0 / (1.0 + f64::from(-0.85 * z).exp())) as f32;
    }
    (scores, peak)
}

/// Ranks are one-based, with zero meaning absent. Preserve the first occurrence
/// per channel so callers can retrieve the original probability and video time.
pub fn fuse_ranked(lexical: &[u64], semantic: &[u64], cosines: &[f32], limit: usize) -> Vec<RankedHit> {
    assert_eq!(semantic.len(), cosines.len());
    let (dense, peak) = calibrate(cosines.to_vec(), 0.015);
    let proxy = (0..lexical.len()).map(|i| (std::f64::consts::E + i as f64).ln().recip() as f32);
    let (lex, _) = calibrate(proxy.collect(), 0.05);
    let mut lex_weight = 0.90_f32;
    let mut vec_weight = 1.10_f32;
    if !lexical.is_empty() && !semantic.is_empty() {
        if peak < 1.35 {
            lex_weight *= 1.30;
            vec_weight *= 0.85;
        } else if peak < 1.85 {
            lex_weight *= 1.12;
        }
    }
    let mut by_uid = HashMap::<u64, RankedHit>::with_capacity(lexical.len() + semantic.len());
    for (ids, calibrated, weight, is_dense) in [
        (lexical, lex, lex_weight, false),
        (semantic, dense, vec_weight, true),
    ] {
        for (i, (&uid, p)) in ids.iter().zip(calibrated).enumerate() {
            if uid == 0 {
                continue;
            }
            let hit = by_uid.entry(uid).or_insert_with(|| RankedHit {
                uid, cosine: -1.0, ..Default::default()
            });
            let rank = if is_dense { &mut hit.semantic_rank } else { &mut hit.lexical_rank };
            if *rank == 0 {
                *rank = i as u32 + 1;
                hit.score += weight * (0.55 + 0.45 * p) / (60.0 + *rank as f32);
                if is_dense {
                    hit.cosine = cosines[i];
                }
            }
        }
    }

    let mut hits: Vec<_> = by_uid.into_values().collect();
    hits.sort_unstable_by(|a, b| b.score.total_cmp(&a.score).then(a.uid.cmp(&b.uid)));
    // Group near ties before applying the cosine tie-break. An epsilon inside
    // the comparator itself would not define a transitive ordering.
    let mut start = 0;
    while start < hits.len().min(limit) {
        let mut end = start + 1;
        while end < hits.len() && hits[start].score - hits[end].score <= 1e-6 {
            end += 1;
        }
        hits[start..end].sort_by(|a, b| b.cosine.total_cmp(&a.cosine));
        start = end;
    }
    hits.truncate(limit);
    hits
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calibrated_ranks_match_native_reference_with_duplicates_and_flat_scores() {
        let lexical = [1, 2, 3, 1];
        let semantic = [4, 3, 4, 5];
        let hits = fuse_ranked(&lexical, &semantic, &[0.91, 0.78, 0.64, 0.62], 10);
        let expected = [(3, 0.025833819), (4, 0.016228221), (1, 0.014981211),
                        (2, 0.012759162), (5, 0.011764663)];
        assert_eq!(hits.len(), expected.len());
        for (hit, (id, score)) in hits.iter().zip(expected) {
            assert_eq!(hit.uid, id);
            assert!((hit.score - score).abs() < 1e-8);
        }
        assert_eq!((hits[0].lexical_rank, hits[0].semantic_rank), (3, 2));
        assert_eq!(hits[1].semantic_rank, 1);
        let flat = fuse_ranked(&lexical, &semantic, &[0.8; 4], 3);
        assert_eq!(flat.iter().map(|h| h.uid).collect::<Vec<_>>(), [3, 1, 2]);
        assert!((flat[0].score - 0.025004428).abs() < 1e-8);
        assert_eq!(fuse_ranked(&lexical, &[4], &[0.88], 1)[0].uid, 4);
        assert_eq!(fuse_ranked(&lexical, &[], &[], 10).len(), 3);
        assert!(fuse_ranked(&[], &[], &[], 10).is_empty());
    }
}
