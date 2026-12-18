//! Hybrid Logical Clock (Crockford Base32) and Schema v4 `sync_tombstones` helpers.

use super::*;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

const CROCKFORD_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

static HLC_STATE: AtomicU64 = AtomicU64::new(0);
static PROCESS_ACTOR_ID: OnceLock<u64> = OnceLock::new();

fn process_actor_id() -> u64 {
    *PROCESS_ACTOR_ID.get_or_init(|| {
        use rand::RngCore;
        let mut buf = [0u8; 8];
        rand::thread_rng().fill_bytes(&mut buf);
        u64::from_le_bytes(buf) & 0x0000_FFFF_FFFF_FFFF
    })
}

fn encode_b32_fixed(mut val: u64, chars: usize) -> String {
    let mut out = vec![b'0'; chars];
    for idx in (0..chars).rev() {
        out[idx] = CROCKFORD_ALPHABET[(val & 0x1F) as usize];
        val >>= 5;
    }
    String::from_utf8(out).unwrap_or_default()
}

fn decode_b32_u64(s: &str) -> Option<u64> {
    let mut acc: u64 = 0;
    for b in s.bytes() {
        let digit: u64 = match b.to_ascii_uppercase() {
            b'0' | b'O' => 0,
            b'1' | b'I' | b'L' => 1,
            b'2'..=b'9' => (b - b'0') as u64,
            b'A'..=b'H' => (b.to_ascii_uppercase() - b'A' + 10) as u64,
            b'J'..=b'K' => (b.to_ascii_uppercase() - b'J' + 18) as u64,
            b'M'..=b'N' => (b.to_ascii_uppercase() - b'M' + 20) as u64,
            b'P'..=b'T' => (b.to_ascii_uppercase() - b'P' + 22) as u64,
            b'V'..=b'Z' => (b.to_ascii_uppercase() - b'V' + 27) as u64,
            _ => return None,
        };
        acc = acc.checked_shl(5)? | digit;
    }
    Some(acc)
}

/// Encode `(pt_ms, logical, actor_id)` as a fixed-width 24-char lexicographically sortable
/// Crockford Base32 HLC string (filename-safe on case-insensitive APFS).
pub fn format_hlc_b32(pt_ms: u64, logical: u16, actor_id: u64) -> String {
    let pt48 = pt_ms & 0x0000_FFFF_FFFF_FFFF;
    let act48 = actor_id & 0x0000_FFFF_FFFF_FFFF;
    let mut s = String::with_capacity(24);
    s.push_str(&encode_b32_fixed(pt48, 10));
    s.push_str(&encode_b32_fixed(logical as u64, 4));
    s.push_str(&encode_b32_fixed(act48, 10));
    s
}

/// Generate a strictly monotonic Crockford Base32 HLC string for the current physical clock.
pub fn next_hlc_b32() -> String {
    next_hlc_b32_for_ts(now_ms())
}

/// Generate a strictly monotonic Crockford Base32 HLC string anchored at `ts_ms`.
pub fn next_hlc_b32_for_ts(ts_ms: i64) -> String {
    let pt = ts_ms.max(0) as u64 & 0x0000_FFFF_FFFF_FFFF;
    // Pack `(pt48 << 16) | logical16` into one AtomicU64 for wait-free monotonicity.
    loop {
        let prev = HLC_STATE.load(Ordering::Relaxed);
        let prev_pt = prev >> 16;
        let prev_log = prev & 0xFFFF;
        let next = if pt > prev_pt {
            pt << 16
        } else if prev_log < 0xFFFF {
            (prev_pt << 16) | (prev_log + 1)
        } else {
            (prev_pt.saturating_add(1)) << 16
        };
        if HLC_STATE
            .compare_exchange_weak(prev, next, Ordering::SeqCst, Ordering::Relaxed)
            .is_ok()
        {
            return format_hlc_b32(next >> 16, (next & 0xFFFF) as u16, process_actor_id());
        }
    }
}

/// Extract the physical wall-clock milliseconds from a Crockford Base32 HLC string (or numeric ms string).
pub fn hlc_b32_to_ts_ms(hlc: &str) -> Option<i64> {
    let trimmed = hlc.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.len() >= 10 && trimmed.len() == 24 && trimmed.is_ascii() {
        if let Some(pt) = decode_b32_u64(&trimmed[..10]) {
            return Some(pt as i64);
        }
    }
    if let Ok(ms) = trimmed.parse::<i64>() {
        return Some(ms);
    }
    if trimmed.len() >= 10 && trimmed.is_ascii() {
        return decode_b32_u64(&trimmed[..10]).map(|v| v as i64);
    }
    None
}

/// One row from Schema v4 `sync_tombstones`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncTombstoneRow {
    pub entity_type: String,
    pub entity_id: String,
    pub edge_key: String,
    pub hlc: String,
}

pub(crate) fn has_sync_tombstones_table(conn: &Connection) -> bool {
    conn.prepare_cached(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sync_tombstones' LIMIT 1",
    )
    .and_then(|mut s| s.query_row([], |_| Ok(true)).optional())
    .ok()
    .flatten()
    .unwrap_or(false)
}

/// Record a structured entity or M:N edge tombstone in `sync_tombstones` inside an open transaction.
pub(crate) fn record_tombstone_in_tx(
    tx: &Transaction<'_>,
    entity_type: &str,
    entity_id: &str,
    edge_key: &str,
    ts_ms: i64,
) -> StoreResult<()> {
    let et = entity_type.trim();
    let eid = entity_id.trim();
    if et.is_empty() || eid.is_empty() {
        return Ok(());
    }
    if !has_sync_tombstones_table(tx) {
        return Ok(());
    }
    let hlc = next_hlc_b32_for_ts(ts_ms);
    tx.prepare_cached(
        "INSERT INTO sync_tombstones (entity_type, entity_id, edge_key, hlc)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(entity_type, entity_id, edge_key) DO UPDATE SET
            hlc = CASE WHEN excluded.hlc > sync_tombstones.hlc THEN excluded.hlc ELSE sync_tombstones.hlc END",
    )?
    .execute(params![et, eid, edge_key, hlc])?;
    Ok(())
}

/// Clear an entity or edge tombstone when the entity/edge is explicitly recreated in the same replica.
pub(crate) fn clear_tombstone_in_tx(
    tx: &Transaction<'_>,
    entity_type: &str,
    entity_id: &str,
    edge_key: &str,
) -> StoreResult<()> {
    if !has_sync_tombstones_table(tx) {
        return Ok(());
    }
    tx.prepare_cached(
        "DELETE FROM sync_tombstones WHERE entity_type = ?1 AND entity_id = ?2 AND edge_key = ?3",
    )?
    .execute(params![entity_type, entity_id, edge_key])?;
    Ok(())
}

impl Store {
    /// Record structured M:N edge or entity tombstones `(entity_type, entity_id, edge_key)` into
    /// Schema v4 `sync_tombstones` (no truncation cap).
    pub fn record_edge_tombstones(
        &mut self,
        entries: &[(&str, &str, &str)],
        deleted_at_ms: i64,
    ) -> StoreResult<usize> {
        if entries.is_empty() || !self.is_writable() {
            return Ok(0);
        }
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut written = 0usize;
        for &(et, eid, ekey) in entries {
            if !et.trim().is_empty() && !eid.trim().is_empty() {
                record_tombstone_in_tx(&tx, et, eid, ekey, deleted_at_ms)?;
                written += 1;
            }
        }
        tx.commit()?;
        Ok(written)
    }

    /// Load all rows from Schema v4 `sync_tombstones` (empty Vec on legacy v1..v3 DBs).
    pub fn load_sync_tombstones(&self) -> StoreResult<Vec<SyncTombstoneRow>> {
        if !has_sync_tombstones_table(&self.conn) {
            return Ok(Vec::new());
        }
        let mut stmt = self.conn.prepare(
            "SELECT entity_type, entity_id, edge_key, hlc FROM sync_tombstones ORDER BY hlc ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(SyncTombstoneRow {
                entity_type: r.get(0)?,
                entity_id: r.get(1)?,
                edge_key: r.get(2)?,
                hlc: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}
