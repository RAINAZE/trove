//! Pure-Rust HMAC-SHA256 Attenuated Object-Capability (OCap) tokens for Trove MCP 3.0.
//!
//! Security invariants:
//! - Keys and revocation list live strictly outside libraries in `STATE_DIR/cap-keys.json` (`0o600`).
//! - Default write governance policy is `writeMode: "propose_only"` — agents stage proposals in
//!   `STATE_DIR/agent-sandbox/<library_id>.sqlite` for human Visual Diff approval rather than
//!   silently mutating the main library.
//! - Attenuation (`attenuate_claims`) is strictly monotonic: derived capabilities can only narrow
//!   library/folder/op/root/batch/expiry/write-mode authority, NEVER escalate.
//! - Capabilities NEVER bypass `NO_MCP` or Private Vault boundaries (`EffectiveScope = Cap ∩ Visible`).

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};
use trove_core::net_guard::ct_eq;

pub const OCAP_TOKEN_PREFIX: &str = "trove_cap_v1.";
pub const CAP_KEYS_FILENAME: &str = "cap-keys.json";
pub const DEFAULT_MAX_ITEMS_PER_TX: usize = 200;

static CAP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Write governance mode enforced by OCap capability tokens & session configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CapWriteMode {
    ReadOnly,
    #[default]
    ProposeOnly,
    DirectWrite,
}

impl CapWriteMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ReadOnly => "read_only",
            Self::ProposeOnly => "propose_only",
            Self::DirectWrite => "direct_write",
        }
    }

    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "read_only" | "readonly" | "ro" => Ok(Self::ReadOnly),
            "propose_only" | "propose" | "sandbox" => Ok(Self::ProposeOnly),
            "direct_write" | "direct" | "rw" => Ok(Self::DirectWrite),
            other => Err(format!(
                "writeMode 仅支持 read_only | propose_only | direct_write（收到 {other:?}）"
            )),
        }
    }

    /// Numeric privilege rank used for strict monotonic attenuation (`0 < 1 < 2`).
    #[inline]
    pub fn rank(self) -> u8 {
        match self {
            Self::ReadOnly => 0,
            Self::ProposeOnly => 1,
            Self::DirectWrite => 2,
        }
    }

    pub fn min_privilege(self, other: Self) -> Self {
        if self.rank() <= other.rank() {
            self
        } else {
            other
        }
    }
}

/// Self-contained HMAC-SHA256 signed Object-Capability claims.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CapabilityClaims {
    pub v: u32,
    pub jti: String,
    #[serde(default)]
    pub issuer: String,
    #[serde(default)]
    pub label: String,
    /// Optional allowlist of canonical library IDs (empty = bound library allowed).
    #[serde(default)]
    pub libs: Vec<String>,
    /// Optional allowlist of visible folder IDs (empty = all visible folders allowed).
    #[serde(default)]
    pub folders: Vec<String>,
    /// Allowed operation glob patterns (e.g. `["read.*", "item_update", "moodboard.*"]`).
    #[serde(default)]
    pub ops: Vec<String>,
    /// Explicit deny glob patterns (always take precedence over `ops`).
    #[serde(default)]
    pub deny_ops: Vec<String>,
    /// Write mode — defaults to `propose_only` (safe staging sandbox).
    #[serde(default)]
    pub write_mode: CapWriteMode,
    /// Maximum items an agent may mutate/propose in a single call.
    #[serde(default)]
    pub max_items_per_tx: Option<usize>,
    /// Optional host directory allowlist for `export_to_root` / `import_from_root`.
    #[serde(default)]
    pub allowed_roots: Vec<String>,
    /// Optional expiration timestamp (epoch ms).
    #[serde(default)]
    pub exp_ms: Option<i64>,
}

impl Default for CapabilityClaims {
    fn default() -> Self {
        Self {
            v: 1,
            jti: generate_jti(),
            issuer: "trove-gui".to_string(),
            label: "MCP Agent".to_string(),
            libs: Vec::new(),
            folders: Vec::new(),
            ops: vec![
                "read.*".to_string(),
                "item_update".to_string(),
                "item_batch_update".to_string(),
                "moodboard.*".to_string(),
                "stack.*".to_string(),
                "proposal.*".to_string(),
                "lease.*".to_string(),
            ],
            deny_ops: vec![
                "trash.*".to_string(),
                "folder_delete".to_string(),
                "tag_delete".to_string(),
            ],
            write_mode: CapWriteMode::ProposeOnly,
            max_items_per_tx: Some(DEFAULT_MAX_ITEMS_PER_TX),
            allowed_roots: Vec::new(),
            exp_ms: None,
        }
    }
}

impl CapabilityClaims {
    /// Normalize an MCP tool name or action name into canonical dot/underscore-agnostic form
    /// and check whether this capability permits it.
    pub fn permits_op(&self, op_name: &str, is_write: bool) -> bool {
        let norm = normalize_op_name(op_name);
        if self.deny_ops.iter().any(|pat| op_pattern_matches(pat, &norm)) {
            return false;
        }
        if is_write && self.write_mode == CapWriteMode::ReadOnly {
            return false;
        }
        if self.ops.is_empty() {
            return !is_write;
        }
        self.ops.iter().any(|pat| {
            let p = normalize_op_name(pat);
            if p == "read.*" && !is_write {
                return true;
            }
            if p == "write.*" && is_write {
                return true;
            }
            op_pattern_matches(&p, &norm)
        })
    }

    /// Check whether this capability permits operating on `library_id`.
    pub fn permits_library(&self, library_id: &str) -> bool {
        if self.libs.is_empty() {
            return true;
        }
        self.libs.iter().any(|l| l == library_id)
    }

    /// Check whether this capability permits touching `folder_id`.
    pub fn permits_folder(&self, folder_id: &str) -> bool {
        if self.folders.is_empty() {
            return true;
        }
        self.folders.iter().any(|f| f == folder_id)
    }

    pub fn effective_max_items_per_tx(&self) -> usize {
        self.max_items_per_tx.unwrap_or(DEFAULT_MAX_ITEMS_PER_TX).max(1)
    }
}

fn normalize_op_name(raw: &str) -> String {
    raw.trim().to_ascii_lowercase().replace('-', "_")
}

/// Simple deterministic glob matching supporting `*` wildcard and `.` / `_` equivalence
/// (e.g. `item.update` matches `item_update` and `moodboard.*` matches `moodboard_create`).
pub fn op_pattern_matches(pattern: &str, op: &str) -> bool {
    let p = normalize_op_name(pattern).replace('.', "_");
    let t = normalize_op_name(op).replace('.', "_");
    if p == "*" {
        return true;
    }
    if let Some(prefix) = p.strip_suffix('*') {
        return t.starts_with(prefix);
    }
    p == t
}

/// Strictly monotonic capability attenuation (`child` can only narrow `parent`).
pub fn attenuate_claims(
    parent: &CapabilityClaims,
    child: &CapabilityClaims,
) -> Result<CapabilityClaims, String> {
    if child.write_mode.rank() > parent.write_mode.rank() {
        return Err(format!(
            "能力衰减失败：不允许从 {:?} 提权到 {:?}",
            parent.write_mode, child.write_mode
        ));
    }

    // Intersect libs
    let libs = if parent.libs.is_empty() {
        child.libs.clone()
    } else if child.libs.is_empty() {
        parent.libs.clone()
    } else {
        let pset: HashSet<&str> = parent.libs.iter().map(String::as_str).collect();
        let inter: Vec<String> = child
            .libs
            .iter()
            .filter(|l| pset.contains(l.as_str()))
            .cloned()
            .collect();
        if inter.is_empty() {
            return Err("能力衰减失败：目标 libs 与父令牌无交集".into());
        }
        inter
    };

    // Intersect folders
    let folders = if parent.folders.is_empty() {
        child.folders.clone()
    } else if child.folders.is_empty() {
        parent.folders.clone()
    } else {
        let pset: HashSet<&str> = parent.folders.iter().map(String::as_str).collect();
        child
            .folders
            .iter()
            .filter(|f| pset.contains(f.as_str()))
            .cloned()
            .collect()
    };

    // Intersect allowed_roots
    let allowed_roots = if parent.allowed_roots.is_empty() {
        child.allowed_roots.clone()
    } else if child.allowed_roots.is_empty() {
        parent.allowed_roots.clone()
    } else {
        let pset: HashSet<&str> = parent.allowed_roots.iter().map(String::as_str).collect();
        child
            .allowed_roots
            .iter()
            .filter(|r| pset.contains(r.as_str()))
            .cloned()
            .collect()
    };

    // Filter child ops so every op is covered by parent
    let ops: Vec<String> = if child.ops.is_empty() {
        parent.ops.clone()
    } else {
        child
            .ops
            .iter()
            .filter(|op| {
                let norm = normalize_op_name(op);
                let is_w = !norm.starts_with("read.");
                parent.permits_op(&norm, is_w)
                    || parent.ops.iter().any(|p| op_pattern_matches(p, &norm))
            })
            .cloned()
            .collect()
    };

    // Union deny_ops (always additive)
    let mut deny_ops = parent.deny_ops.clone();
    for d in &child.deny_ops {
        if !deny_ops.contains(d) {
            deny_ops.push(d.clone());
        }
    }

    // Tightest max_items_per_tx
    let max_items_per_tx = match (parent.max_items_per_tx, child.max_items_per_tx) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    };

    // Earliest expiry
    let exp_ms = match (parent.exp_ms, child.exp_ms) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    };

    Ok(CapabilityClaims {
        v: 1,
        jti: if child.jti.trim().is_empty() {
            generate_jti()
        } else {
            child.jti.clone()
        },
        issuer: if child.issuer.trim().is_empty() {
            parent.jti.clone()
        } else {
            child.issuer.clone()
        },
        label: if child.label.trim().is_empty() {
            parent.label.clone()
        } else {
            child.label.clone()
        },
        libs,
        folders,
        ops,
        deny_ops,
        write_mode: parent.write_mode.min_privilege(child.write_mode),
        max_items_per_tx,
        allowed_roots,
        exp_ms,
    })
}

/// Pure-Rust RFC 2104 HMAC-SHA256 using workspace `sha2`.
pub fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    const BLOCK: usize = 64;
    let mut k_block = [0u8; BLOCK];
    if key.len() > BLOCK {
        let hashed = Sha256::digest(key);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; BLOCK];
    let mut opad = [0x5cu8; BLOCK];
    for i in 0..BLOCK {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(msg);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    let out_hash = outer.finalize();

    let mut out = [0u8; 32];
    out.copy_from_slice(&out_hash);
    out
}

fn fill_random_bytes(dst: &mut [u8]) {
    if let Ok(mut f) = File::open("/dev/urandom") {
        if f.read_exact(dst).is_ok() {
            return;
        }
    }
    let seq = CAP_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut h = Sha256::new();
    h.update(nanos.to_le_bytes());
    h.update(seq.to_le_bytes());
    h.update(std::process::id().to_le_bytes());
    let digest = h.finalize();
    for (i, b) in dst.iter_mut().enumerate() {
        *b = digest[i % 32];
    }
}

pub fn generate_jti() -> String {
    let mut bytes = [0u8; 12];
    fill_random_bytes(&mut bytes);
    let mut out = String::with_capacity(4 + 24);
    out.push_str("cap_");
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn hex_decode(s: &str) -> Option<Vec<u8>> {
    let trimmed = s.trim();
    if trimmed.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(trimmed.len() / 2);
    let bytes = trimmed.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let pair = std::str::from_utf8(&bytes[i..i + 2]).ok()?;
        out.push(u8::from_str_radix(pair, 16).ok()?);
    }
    Some(out)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CapKeyFileData {
    version: u32,
    signing_key_hex: String,
    #[serde(default)]
    default_write_mode: CapWriteMode,
    #[serde(default)]
    revoked_jtis: Vec<String>,
    #[serde(default)]
    updated_at_ms: i64,
}

/// Out-of-library OCap key & revocation store persisted at `STATE_DIR/cap-keys.json` (`0o600`).
#[derive(Debug, Clone)]
pub struct CapKeyStore {
    path: PathBuf,
    signing_key: Vec<u8>,
    pub default_write_mode: CapWriteMode,
    revoked_jtis: HashSet<String>,
}

pub fn cap_keys_path(state_dir: &Path) -> PathBuf {
    state_dir.join(CAP_KEYS_FILENAME)
}

impl CapKeyStore {
    pub fn load_or_create(state_dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(state_dir).map_err(|e| format!("create state_dir failed: {e}"))?;
        let path = cap_keys_path(state_dir);
        if path.is_file() {
            if let Ok(raw) = fs::read(&path) {
                if let Ok(parsed) = serde_json::from_slice::<CapKeyFileData>(&raw) {
                    if let Some(key) = hex_decode(&parsed.signing_key_hex) {
                        if key.len() >= 16 {
                            return Ok(Self {
                                path,
                                signing_key: key,
                                default_write_mode: parsed.default_write_mode,
                                revoked_jtis: parsed.revoked_jtis.into_iter().collect(),
                            });
                        }
                    }
                }
            }
        }
        let mut key = vec![0u8; 32];
        fill_random_bytes(&mut key);
        let store = Self {
            path,
            signing_key: key,
            default_write_mode: CapWriteMode::ProposeOnly,
            revoked_jtis: HashSet::new(),
        };
        store.save()?;
        Ok(store)
    }

    pub fn save(&self) -> Result<(), String> {
        let mut revoked: Vec<String> = self.revoked_jtis.iter().cloned().collect();
        revoked.sort();
        let data = CapKeyFileData {
            version: 1,
            signing_key_hex: hex_encode(&self.signing_key),
            default_write_mode: self.default_write_mode,
            revoked_jtis: revoked,
            updated_at_ms: crate::now_ms(),
        };
        let bytes = serde_json::to_vec_pretty(&data).map_err(|e| format!("encode cap keys: {e}"))?;
        let parent = self.path.parent().unwrap_or_else(|| Path::new("."));
        let tmp = parent.join(format!(
            ".{CAP_KEYS_FILENAME}.tmp.{}.{}",
            std::process::id(),
            crate::now_ms()
        ));
        fs::write(&tmp, &bytes).map_err(|e| format!("write cap keys tmp: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        fs::rename(&tmp, &self.path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            format!("rename cap keys: {e}")
        })?;
        Ok(())
    }

    pub fn set_default_write_mode(&mut self, mode: CapWriteMode) -> Result<(), String> {
        self.default_write_mode = mode;
        self.save()
    }

    pub fn revoked_count(&self) -> usize {
        self.revoked_jtis.len()
    }

    pub fn is_revoked(&self, jti: &str) -> bool {
        self.revoked_jtis.contains(jti)
    }

    pub fn revoke_jti(&mut self, jti: &str) -> Result<bool, String> {
        let clean = jti.trim();
        if clean.is_empty() {
            return Err("jti 不能为空".into());
        }
        let inserted = self.revoked_jtis.insert(clean.to_string());
        self.save()?;
        Ok(inserted)
    }

    /// Sign `claims` into a compact `trove_cap_v1.<payload_b64url>.<sig_b64url>` capability token.
    pub fn mint_token(&self, claims: &CapabilityClaims) -> Result<String, String> {
        let payload_json =
            serde_json::to_vec(claims).map_err(|e| format!("serialize OCap claims: {e}"))?;
        let payload_b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&payload_json);
        let mac = hmac_sha256(&self.signing_key, payload_b64.as_bytes());
        let sig_b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(mac);
        Ok(format!("{OCAP_TOKEN_PREFIX}{payload_b64}.{sig_b64}"))
    }

    /// Constant-time HMAC verification, expiration check, and revocation check.
    pub fn verify_token(&self, raw_token: &str, now_ms: i64) -> Result<CapabilityClaims, String> {
        let trimmed = raw_token.trim();
        let Some(rest) = trimmed.strip_prefix(OCAP_TOKEN_PREFIX) else {
            return Err("非法 OCap 令牌前缀（期望 trove_cap_v1.）".into());
        };
        let Some((payload_b64, sig_b64)) = rest.split_once('.') else {
            return Err("非法 OCap 令牌格式".into());
        };
        if payload_b64.is_empty() || sig_b64.is_empty() || sig_b64.contains('.') {
            return Err("非法 OCap 令牌分段".into());
        }
        let expected_mac = hmac_sha256(&self.signing_key, payload_b64.as_bytes());
        let expected_b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(expected_mac);
        if !ct_eq(expected_b64.as_bytes(), sig_b64.as_bytes()) {
            return Err("OCap 令牌 HMAC 签名校验失败".into());
        }
        let payload_bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(payload_b64.as_bytes())
            .map_err(|e| format!("OCap 令牌载荷 Base64 解码失败：{e}"))?;
        let claims: CapabilityClaims = serde_json::from_slice(&payload_bytes)
            .map_err(|e| format!("OCap 令牌载荷 JSON 解析失败：{e}"))?;
        if claims.v != 1 {
            return Err(format!("不支持的 OCap 版本：{}", claims.v));
        }
        if let Some(exp) = claims.exp_ms {
            if now_ms > exp {
                return Err("OCap 令牌已过期".into());
            }
        }
        if self.is_revoked(&claims.jti) {
            return Err(format!("OCap 令牌已被吊销（{}）", claims.jti));
        }
        Ok(claims)
    }

    /// Derive a strictly attenuated child token from a verified parent token.
    pub fn attenuate_token(
        &self,
        parent_token: &str,
        child_claims: &CapabilityClaims,
        now_ms: i64,
    ) -> Result<String, String> {
        let parent = self.verify_token(parent_token, now_ms)?;
        let narrowed = attenuate_claims(&parent, child_claims)?;
        self.mint_token(&narrowed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_state(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!("trove_ocap_{tag}_{}_{ns}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn ocap_hmac_mint_verify_attenuate_tamper_expiry_and_revoke() {
        let sdir = tmp_state("full");
        let mut ks = CapKeyStore::load_or_create(&sdir).unwrap();
        assert_eq!(ks.default_write_mode, CapWriteMode::ProposeOnly);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(cap_keys_path(&sdir)).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "cap-keys.json must be 0o600");
        }

        let now = 1_765_070_000_000i64;
        let parent = CapabilityClaims {
            label: "Claude Code · Poster".into(),
            libs: vec!["lib_A".into(), "lib_B".into()],
            folders: vec!["fld_1".into(), "fld_2".into()],
            ops: vec!["read.*".into(), "item_update".into(), "moodboard.*".into()],
            deny_ops: vec!["trash.*".into()],
            write_mode: CapWriteMode::ProposeOnly,
            max_items_per_tx: Some(100),
            exp_ms: Some(now + 60_000),
            ..Default::default()
        };

        let tok = ks.mint_token(&parent).unwrap();
        assert!(tok.starts_with(OCAP_TOKEN_PREFIX));
        let verified = ks.verify_token(&tok, now).unwrap();
        assert_eq!(verified, parent);
        assert!(verified.permits_op("search_items", false));
        assert!(verified.permits_op("item_update", true));
        assert!(verified.permits_op("moodboard_create", true));
        assert!(!verified.permits_op("trash_move", true));
        assert!(verified.permits_library("lib_A"));
        assert!(!verified.permits_library("lib_Z"));

        // Tampered payload fails constant-time HMAC
        let tampered = format!("{tok}x");
        assert!(ks.verify_token(&tampered, now).is_err());

        // Expired fails
        assert!(ks.verify_token(&tok, now + 120_000).is_err());

        // Attenuation cannot escalate ProposeOnly -> DirectWrite
        let escalate = CapabilityClaims {
            write_mode: CapWriteMode::DirectWrite,
            ..parent.clone()
        };
        assert!(ks.attenuate_token(&tok, &escalate, now).is_err());

        // Valid monotonic narrowing succeeds
        let child_req = CapabilityClaims {
            label: "Sub-agent ReadOnly".into(),
            libs: vec!["lib_A".into(), "lib_NONEXIST".into()],
            folders: vec!["fld_1".into()],
            ops: vec!["read.*".into()],
            deny_ops: vec!["export_to_root".into()],
            write_mode: CapWriteMode::ReadOnly,
            max_items_per_tx: Some(25),
            exp_ms: Some(now + 30_000),
            ..Default::default()
        };
        let child_tok = ks.attenuate_token(&tok, &child_req, now).unwrap();
        let child = ks.verify_token(&child_tok, now).unwrap();
        assert_eq!(child.write_mode, CapWriteMode::ReadOnly);
        assert_eq!(child.libs, vec!["lib_A"]);
        assert_eq!(child.folders, vec!["fld_1"]);
        assert_eq!(child.max_items_per_tx, Some(25));
        assert_eq!(child.exp_ms, Some(now + 30_000));
        assert!(!child.permits_op("item_update", true));
        assert!(child.deny_ops.contains(&"trash.*".to_string()));
        assert!(child.deny_ops.contains(&"export_to_root".to_string()));

        // Revocation persists across reload
        ks.revoke_jti(&parent.jti).unwrap();
        let ks2 = CapKeyStore::load_or_create(&sdir).unwrap();
        assert!(ks2.verify_token(&tok, now).is_err());

        let _ = fs::remove_dir_all(&sdir);
    }
}
