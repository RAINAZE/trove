//! Out-of-library Agent Sandbox (`STATE_DIR/agent-sandbox/<library_id>.sqlite`).
//!
//! Data-safety & zero-pollution invariants:
//! - Strictly lives under `STATE_DIR/agent-sandbox/<library_id>.sqlite` (0 bytes written inside
//!   `.trovelib` or In-Place user directories -> zero iCloud churn, zero `.trovepack` privacy leak).
//! - Pure SQLite WAL with explicit Trove PRAGMAs (`journal_mode=WAL; synchronous=NORMAL;
//!   fullfsync=OFF; checkpoint_fullfsync=OFF; busy_timeout=5000; foreign_keys=ON;`).
//! - Houses `agent_proposals` (staging queue for `writeMode: "propose_only"`) and `agent_leases`
//!   (120s human-priority advisory curation leases).
//! - Approving a proposal executes all selected ops against `Store` and coalesces the resulting
//!   `undo_log` rows into ONE SINGLE atomic `undo_log` entry so one `⌘Z` (`Store::undo()`) reverts
//!   the entire approved batch cleanly.

use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::platform::stable_library_key_in;
use trove_core::{ItemRecord, Library, LibraryMode};
use trove_store::{AssetPatch, FolderCreate, HistoryState, Store, UndoOp};

use crate::privacy::{check_visible_item, guard_item_update_folder_params, is_mcp_restricted_action};

pub const AGENT_SANDBOX_DIRNAME: &str = "agent-sandbox";
pub const DEFAULT_LEASE_TTL_MS: i64 = 120_000;
pub const MIN_LEASE_TTL_MS: i64 = 5_000;
pub const MAX_LEASE_TTL_MS: i64 = 300_000;
const MAX_DIFF_PREVIEW_ITEMS: usize = 64;

const SANDBOX_SCHEMA_DDL: &str = r#"
CREATE TABLE IF NOT EXISTS agent_proposals (
    id                      TEXT PRIMARY KEY,
    library_id              TEXT NOT NULL,
    agent_label             TEXT NOT NULL DEFAULT 'MCP Agent',
    session_id              TEXT NOT NULL DEFAULT '',
    cap_jti                 TEXT NOT NULL DEFAULT '',
    status                  TEXT NOT NULL DEFAULT 'pending',
    summary                 TEXT NOT NULL DEFAULT '',
    rationale               TEXT NOT NULL DEFAULT '',
    base_rev                INTEGER NOT NULL DEFAULT 0,
    ops_json                TEXT NOT NULL,
    affected_asset_ids_json TEXT NOT NULL DEFAULT '[]',
    feedback                TEXT NOT NULL DEFAULT '',
    undo_seq                INTEGER,
    created_at_ms           INTEGER NOT NULL,
    updated_at_ms           INTEGER NOT NULL,
    resolved_at_ms          INTEGER
) STRICT;
CREATE INDEX IF NOT EXISTS idx_ap_status ON agent_proposals(status, created_at_ms DESC);

CREATE TABLE IF NOT EXISTS agent_leases (
    resource_key         TEXT PRIMARY KEY,
    holder_id            TEXT NOT NULL,
    agent_label          TEXT NOT NULL DEFAULT 'MCP Agent',
    reason               TEXT NOT NULL DEFAULT '',
    acquired_at_ms       INTEGER NOT NULL,
    expires_at_ms        INTEGER NOT NULL,
    invalidated_by_human INTEGER NOT NULL DEFAULT 0,
    invalidated_at_ms    INTEGER
) STRICT;
CREATE INDEX IF NOT EXISTS idx_al_expires ON agent_leases(expires_at_ms);
"#;

/// Resolve canonical library ID used to bind `STATE_DIR/agent-sandbox/<library_id>.sqlite`.
pub fn resolve_sandbox_library_id(lib: &Library, state_dir: &Path) -> String {
    lib.library_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| stable_library_key_in(state_dir, &lib.path))
}

fn sanitize_library_id_filename(library_id: &str) -> String {
    let mut out = String::with_capacity(library_id.len().min(96));
    for ch in library_id.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' || ch == '-' {
            out.push(ch);
            if out.len() >= 96 {
                break;
            }
        }
    }
    if out.is_empty() {
        "default_library".to_string()
    } else {
        out
    }
}

/// Canonical out-of-library path: `STATE_DIR/agent-sandbox/<library_id>.sqlite`.
pub fn sandbox_db_path(state_dir: &Path, library_id: &str) -> PathBuf {
    state_dir
        .join(AGENT_SANDBOX_DIRNAME)
        .join(format!("{}.sqlite", sanitize_library_id_filename(library_id)))
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DiffSnapshot {
    pub name: String,
    pub star: i64,
    pub triage: u8,
    pub tags: Vec<String>,
    pub folders: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProposalDiffItem {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub before: DiffSnapshot,
    pub after: DiffSnapshot,
    pub changes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposalOp {
    pub op_id: String,
    pub kind: String,
    pub summary: String,
    #[serde(default)]
    pub asset_ids: Vec<String>,
    pub params: Value,
    #[serde(default)]
    pub diff_items: Vec<ProposalDiffItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentProposalRecord {
    pub id: String,
    pub library_id: String,
    pub agent_label: String,
    pub session_id: String,
    pub cap_jti: String,
    pub status: String,
    pub summary: String,
    pub rationale: String,
    pub base_rev: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub resolved_at_ms: Option<i64>,
    pub feedback: String,
    pub undo_seq: Option<i64>,
    pub affected_asset_ids: Vec<String>,
    pub contact_sheet_ids: Vec<String>,
    pub ops: Vec<ProposalOp>,
}

impl AgentProposalRecord {
    /// A metadata patch is separable only if no other operation depends on its assets.
    pub fn can_split(&self, op: &ProposalOp) -> bool {
        if self.status != "pending" || op.asset_ids.len() < 2
            || !matches!(op.kind.as_str(), "item_update" | "item_batch_update")
        {
            return false;
        }
        let Some(params) = op.params.as_object() else { return false };
        if params.len() < 2 || !params.keys().all(|k| matches!(k.as_str(),
            "ids" | "tags_add" | "addTags" | "tags_remove" | "removeTags" | "star" | "triage"
        )) {
            return false;
        }
        let targets: HashSet<_> = op.asset_ids.iter().collect();
        self.ops.iter().filter(|other| op.op_id != other.op_id)
            .all(|other| other.asset_ids.iter().all(|id| !targets.contains(id)))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentLeaseRecord {
    pub resource_key: String,
    pub holder_id: String,
    pub agent_label: String,
    pub reason: String,
    pub acquired_at_ms: i64,
    pub expires_at_ms: i64,
    pub remaining_ms: i64,
    pub invalidated_by_human: bool,
}

#[derive(Debug, Clone)]
pub struct ProposalApprovalOutcome {
    pub proposal_id: String,
    pub applied_ops: usize,
    pub undo_seq: i64,
    pub touched_asset_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub history: HistoryState,
    pub results: Vec<Value>,
}

pub struct AgentSandbox {
    conn: Connection,
    db_path: PathBuf,
    library_id: String,
}

impl AgentSandbox {
    /// Open or initialize `STATE_DIR/agent-sandbox/<library_id>.sqlite` with strict WAL PRAGMAs.
    pub fn open(state_dir: &Path, library_id: &str) -> Result<Self, String> {
        let dir = state_dir.join(AGENT_SANDBOX_DIRNAME);
        fs::create_dir_all(&dir).map_err(|e| format!("create agent-sandbox dir failed: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
        }
        let db_path = sandbox_db_path(state_dir, library_id);
        let conn = Connection::open(&db_path)
            .map_err(|e| format!("open agent-sandbox sqlite {} failed: {e}", db_path.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&db_path, fs::Permissions::from_mode(0o600));
        }
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;\
             PRAGMA synchronous=NORMAL;\
             PRAGMA fullfsync=OFF;\
             PRAGMA checkpoint_fullfsync=OFF;\
             PRAGMA busy_timeout=5000;\
             PRAGMA foreign_keys=ON;",
        )
        .map_err(|e| format!("set agent-sandbox PRAGMAs failed: {e}"))?;
        conn.execute_batch(SANDBOX_SCHEMA_DDL)
            .map_err(|e| format!("init agent-sandbox schema failed: {e}"))?;
        Ok(Self {
            conn,
            db_path,
            library_id: library_id.to_string(),
        })
    }

    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    pub fn library_id(&self) -> &str {
        &self.library_id
    }

    /// Stage a new `pending` proposal in `agent_proposals` (never mutates main library).
    #[allow(clippy::too_many_arguments)]
    pub fn create_proposal(
        &self,
        agent_label: &str,
        session_id: &str,
        cap_jti: &str,
        summary: &str,
        rationale: &str,
        base_rev: u64,
        ops: Vec<ProposalOp>,
    ) -> Result<AgentProposalRecord, String> {
        if ops.is_empty() {
            return Err("提案至少需要包含 1 条有效操作（ops 不能为空）".into());
        }
        let now = crate::now_ms();
        let prop_id = crate::gen_workflow_id("prop");
        let mut affected = Vec::new();
        let mut seen = HashSet::new();
        for op in &ops {
            for aid in &op.asset_ids {
                if seen.insert(aid.clone()) {
                    affected.push(aid.clone());
                }
            }
        }
        let ops_json =
            serde_json::to_string(&ops).map_err(|e| format!("serialize ops_json: {e}"))?;
        let affected_json = serde_json::to_string(&affected)
            .map_err(|e| format!("serialize affected_asset_ids: {e}"))?;
        let clean_label = if agent_label.trim().is_empty() {
            "MCP Agent"
        } else {
            agent_label.trim()
        };
        let clean_summary = if summary.trim().is_empty() {
            ops.first()
                .map(|o| o.summary.as_str())
                .unwrap_or("Agent curation proposal")
        } else {
            summary.trim()
        };

        self.conn
            .execute(
                "INSERT INTO agent_proposals (
                    id, library_id, agent_label, session_id, cap_jti, status,
                    summary, rationale, base_rev, ops_json, affected_asset_ids_json,
                    feedback, undo_seq, created_at_ms, updated_at_ms, resolved_at_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, 'pending', ?6, ?7, ?8, ?9, ?10, '', NULL, ?11, ?11, NULL)",
                params![
                    prop_id,
                    self.library_id,
                    clean_label,
                    session_id,
                    cap_jti,
                    clean_summary,
                    rationale.trim(),
                    base_rev as i64,
                    ops_json,
                    affected_json,
                    now
                ],
            )
            .map_err(|e| format!("insert agent_proposal failed: {e}"))?;

        self.get_proposal(&prop_id)?
            .ok_or_else(|| "failed reloading newly created proposal".into())
    }

    /// Replace a pending review with a new one in one sandbox transaction.
    /// The original operation payload remains available for audit. No catalog write occurs.
    pub fn split_proposal(
        &self, lib: &Library, proposal_id: &str, op_id: &str,
    ) -> Result<AgentProposalRecord, String> {
        let txn = self.conn.unchecked_transaction().map_err(|e| e.to_string())?;
        let old = self.get_proposal(proposal_id)?.ok_or("proposal not found")?;
        let target = old.ops.iter().find(|op| op.op_id == op_id).ok_or("operation not found")?;
        if !old.can_split(target) {
            return Err("This operation requires a single approval".into());
        }
        let mut ops = Vec::new();
        for op in &old.ops {
            if op.op_id != op_id {
                let mut retained = op.clone();
                retained.op_id = format!("op_{}", ops.len());
                ops.push(retained);
                continue;
            }
            let mut args = op.params.as_object().unwrap().clone();
            for asset in &op.asset_ids {
                args.insert("ids".into(), json!([asset]));
                ops.push(build_item_update_proposal_op(lib, ops.len(), &args)?);
            }
        }
        let new = self.create_proposal(
            &old.agent_label, &old.session_id, &old.cap_jti, &old.summary, &old.rationale, lib.rev, ops,
        )?;
        self.cancel_proposal(&old.id, Some(&format!("split into {}", new.id)))?;
        txn.commit().map_err(|e| e.to_string())?;
        Ok(new)
    }

    pub fn get_proposal(&self, proposal_id: &str) -> Result<Option<AgentProposalRecord>, String> {
        let row = self
            .conn
            .query_row(
                "SELECT id, library_id, agent_label, session_id, cap_jti, status,
                        summary, rationale, base_rev, ops_json, affected_asset_ids_json,
                        feedback, undo_seq, created_at_ms, updated_at_ms, resolved_at_ms
                 FROM agent_proposals WHERE id = ?1",
                params![proposal_id.trim()],
                map_proposal_row,
            )
            .optional()
            .map_err(|e| format!("query agent_proposal failed: {e}"))?;
        Ok(row)
    }

    pub fn list_proposals(
        &self,
        status_filter: Option<&str>,
        limit: usize,
    ) -> Result<Vec<AgentProposalRecord>, String> {
        let lim = limit.clamp(1, 500) as i64;
        let mut out = Vec::new();
        if let Some(st) = status_filter
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("all"))
        {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, library_id, agent_label, session_id, cap_jti, status,
                            summary, rationale, base_rev, ops_json, affected_asset_ids_json,
                            feedback, undo_seq, created_at_ms, updated_at_ms, resolved_at_ms
                     FROM agent_proposals WHERE status = ?1
                     ORDER BY created_at_ms DESC LIMIT ?2",
                )
                .map_err(|e| format!("prepare list_proposals failed: {e}"))?;
            let rows = stmt
                .query_map(params![st.to_ascii_lowercase(), lim], map_proposal_row)
                .map_err(|e| format!("query list_proposals failed: {e}"))?;
            for r in rows.flatten() {
                out.push(r);
            }
        } else {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT id, library_id, agent_label, session_id, cap_jti, status,
                            summary, rationale, base_rev, ops_json, affected_asset_ids_json,
                            feedback, undo_seq, created_at_ms, updated_at_ms, resolved_at_ms
                     FROM agent_proposals
                     ORDER BY CASE status WHEN 'pending' THEN 0 ELSE 1 END, created_at_ms DESC
                     LIMIT ?1",
                )
                .map_err(|e| format!("prepare list_proposals failed: {e}"))?;
            let rows = stmt
                .query_map(params![lim], map_proposal_row)
                .map_err(|e| format!("query list_proposals failed: {e}"))?;
            for r in rows.flatten() {
                out.push(r);
            }
        }
        Ok(out)
    }

    pub fn pending_count(&self) -> Result<usize, String> {
        let n: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM agent_proposals WHERE status = 'pending'",
                [],
                |r| r.get(0),
            )
            .map_err(|e| format!("count pending proposals failed: {e}"))?;
        Ok(n.max(0) as usize)
    }

    pub fn mark_proposal_approved(
        &self,
        proposal_id: &str,
        undo_seq: i64,
        feedback: Option<&str>,
    ) -> Result<(), String> {
        let now = crate::now_ms();
        let fb = feedback.unwrap_or("").trim();
        let changed = self
            .conn
            .execute(
                "UPDATE agent_proposals
                 SET status = 'approved', undo_seq = ?1, feedback = ?2,
                     updated_at_ms = ?3, resolved_at_ms = ?3
                 WHERE id = ?4",
                params![undo_seq, fb, now, proposal_id.trim()],
            )
            .map_err(|e| format!("update approved proposal failed: {e}"))?;
        if changed == 0 {
            return Err(format!("提案不存在：{proposal_id}"));
        }
        Ok(())
    }

    pub fn reject_proposal(
        &self,
        proposal_id: &str,
        feedback: Option<&str>,
    ) -> Result<AgentProposalRecord, String> {
        let existing = self
            .get_proposal(proposal_id)?
            .ok_or_else(|| format!("提案不存在：{proposal_id}"))?;
        if existing.status != "pending" {
            return Err(format!(
                "提案 {} 当前状态为 {}，仅待审（pending）提案可驳回",
                existing.id, existing.status
            ));
        }
        let now = crate::now_ms();
        let fb = feedback.unwrap_or("").trim();
        self.conn
            .execute(
                "UPDATE agent_proposals
                 SET status = 'rejected', feedback = ?1, updated_at_ms = ?2, resolved_at_ms = ?2
                 WHERE id = ?3",
                params![fb, now, existing.id],
            )
            .map_err(|e| format!("reject proposal failed: {e}"))?;
        self.get_proposal(&existing.id)?
            .ok_or_else(|| "failed reloading rejected proposal".into())
    }

    pub fn cancel_proposal(
        &self,
        proposal_id: &str,
        reason: Option<&str>,
    ) -> Result<AgentProposalRecord, String> {
        let existing = self
            .get_proposal(proposal_id)?
            .ok_or_else(|| format!("提案不存在：{proposal_id}"))?;
        if existing.status != "pending" {
            return Err(format!(
                "提案 {} 当前状态为 {}，仅 pending 提案可取消",
                existing.id, existing.status
            ));
        }
        let now = crate::now_ms();
        let fb = reason.unwrap_or("cancelled by agent").trim();
        self.conn
            .execute(
                "UPDATE agent_proposals
                 SET status = 'cancelled', feedback = ?1, updated_at_ms = ?2, resolved_at_ms = ?2
                 WHERE id = ?3",
                params![fb, now, existing.id],
            )
            .map_err(|e| format!("cancel proposal failed: {e}"))?;
        self.get_proposal(&existing.id)?
            .ok_or_else(|| "failed reloading cancelled proposal".into())
    }

    // ------------------------------------------------------------------------
    // 120s Human-Priority Advisory Curation Leases (`agent_leases`)
    // ------------------------------------------------------------------------

    fn purge_expired_leases(&self, now_ms: i64) {
        let _ = self.conn.execute(
            "DELETE FROM agent_leases WHERE expires_at_ms <= ?1",
            params![now_ms],
        );
    }

    pub fn acquire_lease(
        &self,
        resource_key: &str,
        holder_id: &str,
        agent_label: &str,
        reason: &str,
        ttl_ms: Option<i64>,
    ) -> Result<AgentLeaseRecord, String> {
        let rkey = resource_key.trim();
        if rkey.is_empty() || rkey.len() > 256 {
            return Err("resource_key 不能为空且长度 <= 256".into());
        }
        let holder = holder_id.trim();
        if holder.is_empty() {
            return Err("holder_id 不能为空".into());
        }
        let now = crate::now_ms();
        self.purge_expired_leases(now);
        let ttl = ttl_ms
            .unwrap_or(DEFAULT_LEASE_TTL_MS)
            .clamp(MIN_LEASE_TTL_MS, MAX_LEASE_TTL_MS);

        if let Some(cur) = self.get_active_lease(rkey, now)? {
            if cur.holder_id != holder && !cur.invalidated_by_human {
                let rem_s = (cur.remaining_ms / 1000).max(1);
                return Err(format!(
                    "[lease_conflict] 资源 {rkey} 正由 {} 持有软租约（剩余 {rem_s}s，原因：{}），请稍候或切换分片",
                    cur.agent_label, cur.reason
                ));
            }
        }

        let expires = now.saturating_add(ttl);
        let label = if agent_label.trim().is_empty() {
            "MCP Agent"
        } else {
            agent_label.trim()
        };
        self.conn
            .execute(
                "INSERT INTO agent_leases (
                    resource_key, holder_id, agent_label, reason,
                    acquired_at_ms, expires_at_ms, invalidated_by_human, invalidated_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, NULL)
                 ON CONFLICT(resource_key) DO UPDATE SET
                    holder_id = excluded.holder_id,
                    agent_label = excluded.agent_label,
                    reason = excluded.reason,
                    acquired_at_ms = excluded.acquired_at_ms,
                    expires_at_ms = excluded.expires_at_ms,
                    invalidated_by_human = 0,
                    invalidated_at_ms = NULL",
                params![rkey, holder, label, reason.trim(), now, expires],
            )
            .map_err(|e| format!("acquire lease failed: {e}"))?;

        self.get_active_lease(rkey, now)?
            .ok_or_else(|| "failed reloading acquired lease".into())
    }

    pub fn renew_lease(
        &self,
        resource_key: &str,
        holder_id: &str,
        ttl_ms: Option<i64>,
    ) -> Result<AgentLeaseRecord, String> {
        let rkey = resource_key.trim();
        let holder = holder_id.trim();
        let now = crate::now_ms();
        self.purge_expired_leases(now);
        let Some(cur) = self.get_active_lease(rkey, now)? else {
            return Err(format!("租约不存在或已过期：{rkey}"));
        };
        if cur.invalidated_by_human {
            return Err(format!(
                "[lease_invalidated_by_human] 人类刚刚编辑了资源 {rkey}，Agent 软租约已自动失效退让"
            ));
        }
        if cur.holder_id != holder {
            return Err(format!("无权续期他人持有的租约：{rkey}"));
        }
        let ttl = ttl_ms
            .unwrap_or(DEFAULT_LEASE_TTL_MS)
            .clamp(MIN_LEASE_TTL_MS, MAX_LEASE_TTL_MS);
        let expires = now.saturating_add(ttl);
        self.conn
            .execute(
                "UPDATE agent_leases SET expires_at_ms = ?1 WHERE resource_key = ?2 AND holder_id = ?3",
                params![expires, rkey, holder],
            )
            .map_err(|e| format!("renew lease failed: {e}"))?;
        self.get_active_lease(rkey, now)?
            .ok_or_else(|| "failed reloading renewed lease".into())
    }

    pub fn release_lease(&self, resource_key: &str, holder_id: &str) -> Result<bool, String> {
        let n = self
            .conn
            .execute(
                "DELETE FROM agent_leases WHERE resource_key = ?1 AND holder_id = ?2",
                params![resource_key.trim(), holder_id.trim()],
            )
            .map_err(|e| format!("release lease failed: {e}"))?;
        Ok(n > 0)
    }

    /// Human-priority preemption: human edits NEVER block on Agent leases — instead any matching
    /// Agent leases are immediately marked `invalidated_by_human = 1`.
    pub fn invalidate_leases_for_human(&self, resource_keys: &[String]) -> Result<usize, String> {
        let now = crate::now_ms();
        self.purge_expired_leases(now);
        if resource_keys.is_empty() {
            let n = self
                .conn
                .execute(
                    "UPDATE agent_leases
                     SET invalidated_by_human = 1, invalidated_at_ms = ?1
                     WHERE invalidated_by_human = 0 AND expires_at_ms > ?1",
                    params![now],
                )
                .map_err(|e| format!("invalidate leases failed: {e}"))?;
            return Ok(n);
        }
        let mut total = 0usize;
        for key in resource_keys {
            let n = self
                .conn
                .execute(
                    "UPDATE agent_leases
                     SET invalidated_by_human = 1, invalidated_at_ms = ?1
                     WHERE resource_key = ?2 AND invalidated_by_human = 0",
                    params![now, key.trim()],
                )
                .map_err(|e| format!("invalidate lease {key} failed: {e}"))?;
            total += n;
        }
        Ok(total)
    }

    pub fn list_active_leases(&self) -> Result<Vec<AgentLeaseRecord>, String> {
        let now = crate::now_ms();
        self.purge_expired_leases(now);
        let mut stmt = self
            .conn
            .prepare(
                "SELECT resource_key, holder_id, agent_label, reason,
                        acquired_at_ms, expires_at_ms, invalidated_by_human
                 FROM agent_leases
                 WHERE expires_at_ms > ?1
                 ORDER BY acquired_at_ms DESC",
            )
            .map_err(|e| format!("prepare list_leases failed: {e}"))?;
        let rows = stmt
            .query_map(params![now], |r| map_lease_row(r, now))
            .map_err(|e| format!("query list_leases failed: {e}"))?;
        Ok(rows.flatten().collect())
    }

    fn get_active_lease(
        &self,
        resource_key: &str,
        now: i64,
    ) -> Result<Option<AgentLeaseRecord>, String> {
        self.conn
            .query_row(
                "SELECT resource_key, holder_id, agent_label, reason,
                        acquired_at_ms, expires_at_ms, invalidated_by_human
                 FROM agent_leases WHERE resource_key = ?1 AND expires_at_ms > ?2",
                params![resource_key, now],
                |r| map_lease_row(r, now),
            )
            .optional()
            .map_err(|e| format!("query active lease failed: {e}"))
    }
}

fn map_lease_row(r: &rusqlite::Row<'_>, now: i64) -> rusqlite::Result<AgentLeaseRecord> {
    let expires: i64 = r.get(5)?;
    Ok(AgentLeaseRecord {
        resource_key: r.get(0)?,
        holder_id: r.get(1)?,
        agent_label: r.get(2)?,
        reason: r.get(3)?,
        acquired_at_ms: r.get(4)?,
        expires_at_ms: expires,
        remaining_ms: expires.saturating_sub(now).max(0),
        invalidated_by_human: r.get::<_, i64>(6)? != 0,
    })
}

fn map_proposal_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<AgentProposalRecord> {
    let ops_raw: String = r.get(9)?;
    let affected_raw: String = r.get(10)?;
    let ops: Vec<ProposalOp> = serde_json::from_str(&ops_raw).unwrap_or_default();
    let affected: Vec<String> = serde_json::from_str(&affected_raw).unwrap_or_default();
    let contact_sheet_ids: Vec<String> = affected.iter().take(16).cloned().collect();
    Ok(AgentProposalRecord {
        id: r.get(0)?,
        library_id: r.get(1)?,
        agent_label: r.get(2)?,
        session_id: r.get(3)?,
        cap_jti: r.get(4)?,
        status: r.get(5)?,
        summary: r.get(6)?,
        rationale: r.get(7)?,
        base_rev: r.get::<_, i64>(8)?.max(0) as u64,
        ops,
        affected_asset_ids: affected,
        contact_sheet_ids,
        feedback: r.get(11)?,
        undo_seq: r.get(12)?,
        created_at_ms: r.get(13)?,
        updated_at_ms: r.get(14)?,
        resolved_at_ms: r.get(15)?,
    })
}

fn triage_text(t: u8) -> &'static str {
    match t {
        1 => "pick",
        2 => "reject",
        _ => "none",
    }
}

fn parse_triage_val(v: &Value) -> Option<u8> {
    if let Some(i) = v.as_i64() {
        return Some(i.clamp(0, 2) as u8);
    }
    if let Some(s) = v.as_str() {
        return match s.trim().to_ascii_lowercase().as_str() {
            "pick" | "picked" | "1" | "true" => Some(1),
            "reject" | "rejected" | "2" | "false" => Some(2),
            "none" | "0" => Some(0),
            _ => None,
        };
    }
    None
}

fn parse_str_array(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()))
            .map(str::to_string)
            .collect(),
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_string()],
        _ => Vec::new(),
    }
}

/// Build a validated, NO_MCP-checked `ProposalOp` with Before/After `ProposalDiffItem` snapshots
/// for `item_update` / `item_batch_update`.
pub fn build_item_update_proposal_op(
    lib: &Library,
    op_index: usize,
    args: &Map<String, Value>,
) -> Result<ProposalOp, String> {
    let mut flat = args.clone();
    if let Some(patch_obj) = args.get("patch").and_then(Value::as_object) {
        for (k, v) in patch_obj {
            flat.entry(k.clone()).or_insert_with(|| v.clone());
        }
    }
    guard_item_update_folder_params(lib, &flat)?;

    let mut ids: Vec<String> = Vec::new();
    for key in ["id", "iid"] {
        if let Some(s) = flat.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
            if !ids.contains(&s.to_string()) {
                ids.push(s.to_string());
            }
        }
    }
    for s in parse_str_array(flat.get("ids")) {
        if !ids.contains(&s) {
            ids.push(s);
        }
    }
    if ids.is_empty() {
        return Err("item_update 提案缺少 id / iid / ids".into());
    }

    let mut recs: Vec<&ItemRecord> = Vec::with_capacity(ids.len());
    for iid in &ids {
        let (_, rec) = check_visible_item(lib, iid)?;
        recs.push(rec);
    }

    let new_name = flat
        .get("name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let new_star = flat.get("star").and_then(Value::as_i64).map(|s| s.clamp(0, 5));
    let new_triage = flat.get("triage").and_then(parse_triage_val);
    let tags_replace = flat.get("tags").and_then(Value::as_array).map(|_| parse_str_array(flat.get("tags")));
    let tags_add = parse_str_array(flat.get("tags_add").or_else(|| flat.get("addTags")));
    let tags_remove: HashSet<String> = parse_str_array(flat.get("tags_remove").or_else(|| flat.get("removeTags")))
        .into_iter()
        .map(|s| s.to_lowercase())
        .collect();
    let folders_replace = flat
        .get("folders")
        .and_then(Value::as_array)
        .map(|_| parse_str_array(flat.get("folders")));
    let folders_add = parse_str_array(flat.get("folders_add").or_else(|| flat.get("addFolders")));
    let folders_remove: HashSet<String> = parse_str_array(
        flat.get("folders_remove")
            .or_else(|| flat.get("removeFolders")),
    )
    .into_iter()
    .collect();

    let mut diff_items = Vec::with_capacity(recs.len().min(MAX_DIFF_PREVIEW_ITEMS));
    for rec in recs.iter().take(MAX_DIFF_PREVIEW_ITEMS) {
        let before = DiffSnapshot {
            name: rec.name.clone(),
            star: rec.star.unwrap_or(0),
            triage: rec.triage,
            tags: rec.tags.clone(),
            folders: rec.folders.clone(),
        };
        let mut after = before.clone();
        let mut changes = Vec::new();
        if let Some(ref nn) = new_name {
            if nn != &before.name {
                after.name = nn.clone();
                changes.push(format!("name: {} -> {nn}", before.name));
            }
        }
        if let Some(ns) = new_star {
            if ns != before.star {
                after.star = ns;
                changes.push(format!("star: {} -> {ns}", before.star));
            }
        }
        if let Some(nt) = new_triage {
            if nt != before.triage {
                after.triage = nt;
                changes.push(format!(
                    "triage: {} -> {}",
                    triage_text(before.triage),
                    triage_text(nt)
                ));
            }
        }
        if let Some(ref tr) = tags_replace {
            after.tags = tr.clone();
            if after.tags != before.tags {
                changes.push(format!("tags: [{}]", tr.join(", ")));
            }
        } else {
            if !tags_remove.is_empty() {
                after.tags.retain(|t| {
                    let keep = !tags_remove.contains(&t.to_lowercase());
                    if !keep {
                        changes.push(format!("-tag:{t}"));
                    }
                    keep
                });
            }
            for t in &tags_add {
                if !after.tags.iter().any(|x| x.eq_ignore_ascii_case(t)) {
                    after.tags.push(t.clone());
                    changes.push(format!("+tag:{t}"));
                }
            }
        }
        if let Some(ref fr) = folders_replace {
            after.folders = fr.clone();
            if after.folders != before.folders {
                changes.push(format!("folders: [{}]", fr.join(", ")));
            }
        } else {
            if !folders_remove.is_empty() {
                after.folders.retain(|f| {
                    let keep = !folders_remove.contains(f);
                    if !keep {
                        changes.push(format!("-folder:{f}"));
                    }
                    keep
                });
            }
            for f in &folders_add {
                if !after.folders.contains(f) {
                    after.folders.push(f.clone());
                    changes.push(format!("+folder:{f}"));
                }
            }
        }
        if flat.contains_key("annotation") {
            changes.push("update annotation".to_string());
        }
        if flat.contains_key("url") {
            changes.push("update url".to_string());
        }
        if let Some(del) = flat
            .get("is_deleted")
            .or_else(|| flat.get("isDeleted"))
            .and_then(Value::as_bool)
        {
            if del != rec.is_deleted {
                changes.push(if del { "move to trash".into() } else { "restore".into() });
            }
        }
        diff_items.push(ProposalDiffItem {
            id: rec.id.clone(),
            name: rec.name.clone(),
            ext: rec.ext.to_string(),
            before,
            after,
            changes,
        });
    }

    let mut clean_params = Map::new();
    clean_params.insert("ids".into(), json!(ids));
    for key in [
        "name",
        "star",
        "triage",
        "annotation",
        "url",
        "is_deleted",
        "isDeleted",
        "tags",
        "tags_add",
        "tags_remove",
        "addTags",
        "removeTags",
        "folders",
        "folders_add",
        "folders_remove",
        "addFolders",
        "removeFolders",
    ] {
        if let Some(v) = flat.get(key) {
            clean_params.insert(key.to_string(), v.clone());
        }
    }

    let mut summary_parts = Vec::new();
    if !tags_add.is_empty() {
        summary_parts.push(format!("+标签[{}]", tags_add.join(",")));
    }
    if !tags_remove.is_empty() {
        summary_parts.push(format!("-标签({})", tags_remove.len()));
    }
    if tags_replace.is_some() {
        summary_parts.push("替换标签".into());
    }
    if !folders_add.is_empty() || folders_replace.is_some() {
        summary_parts.push("归类文件夹".into());
    }
    if let Some(s) = new_star {
        summary_parts.push(format!("评分★{s}"));
    }
    if let Some(t) = new_triage {
        summary_parts.push(format!("审片:{}", triage_text(t)));
    }
    if let Some(ref nn) = new_name {
        summary_parts.push(format!("改名为 {nn}"));
    }
    let summary = if summary_parts.is_empty() {
        format!("更新 {} 条资产元数据", ids.len())
    } else {
        format!("对 {} 条资产执行：{}", ids.len(), summary_parts.join(" · "))
    };

    Ok(ProposalOp {
        op_id: format!("op_{op_index}"),
        kind: "item_update".to_string(),
        summary,
        asset_ids: ids,
        params: Value::Object(clean_params),
        diff_items,
    })
}

/// Build a generic workflow `ProposalOp` (moodboard / stack / folder_create) with NO_MCP validation.
pub fn build_workflow_proposal_op(
    lib: &Library,
    op_index: usize,
    kind: &str,
    args: &Map<String, Value>,
) -> Result<ProposalOp, String> {
    let mut asset_ids = Vec::new();
    for key in ["item_ids", "ids", "add_item_ids", "addItemIds", "add_ids", "addIds"] {
        for id in parse_str_array(args.get(key)) {
            let (_, rec) = check_visible_item(lib, &id)?;
            if !asset_ids.contains(&rec.id) {
                asset_ids.push(rec.id.clone());
            }
        }
    }
    if let Some(nodes) = args
        .get("nodes")
        .or_else(|| args.get("add_nodes"))
        .or_else(|| args.get("addNodes"))
        .and_then(Value::as_array)
    {
        for n in nodes {
            if let Some(iid) = n
                .get("item_id")
                .or_else(|| n.get("itemId"))
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
            {
                let (_, rec) = check_visible_item(lib, iid)?;
                if !asset_ids.contains(&rec.id) {
                    asset_ids.push(rec.id.clone());
                }
            }
        }
    }

    let mut clean_params = args.clone();
    clean_params.remove("dry_run");
    clean_params.remove("if_match_rev");
    clean_params.remove("ifMatchRev");

    let name = clean_params
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("");
    let summary = match kind {
        "moodboard_create" => format!("新建情绪板「{name}」（{} 项素材）", asset_ids.len()),
        "moodboard_update" => format!("更新情绪板（涉及 {} 项素材）", asset_ids.len()),
        "stack_create" => format!("新建叠放组「{name}」（{} 项素材）", asset_ids.len()),
        "stack_update" => format!("更新叠放组（涉及 {} 项素材）", asset_ids.len()),
        "stack_dissolve" => "解散叠放组".to_string(),
        "folder_create" => format!("新建文件夹「{name}」"),
        other => format!("执行工作流提案：{other}"),
    };

    Ok(ProposalOp {
        op_id: format!("op_{op_index}"),
        kind: kind.to_string(),
        summary,
        asset_ids,
        params: Value::Object(clean_params),
        diff_items: Vec::new(),
    })
}

fn apply_single_proposal_op(
    store: &mut Store,
    lib: &Library,
    op: &ProposalOp,
    touched_assets: &mut HashSet<String>,
    touched_folders: &mut HashSet<String>,
) -> Result<Value, String> {
    let params = op.params.as_object().cloned().unwrap_or_default();
    match op.kind.as_str() {
        "item_update" | "item_batch_update" => {
            guard_item_update_folder_params(lib, &params)?;
            let ids = parse_str_array(params.get("ids"));
            if ids.is_empty() {
                return Err(format!("op {} 缺少 ids", op.op_id));
            }
            let new_name = params
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let new_star = params.get("star").and_then(Value::as_i64).map(|s| s.clamp(0, 5));
            let new_triage = params.get("triage").and_then(parse_triage_val).map(|v| v as i64);
            let new_annotation = params.get("annotation").map(|v| {
                if v.is_null() {
                    String::new()
                } else {
                    v.as_str().unwrap_or("").to_string()
                }
            });
            let new_url = params.get("url").map(|v| {
                if v.is_null() {
                    String::new()
                } else {
                    v.as_str().unwrap_or("").to_string()
                }
            });
            let new_deleted = params
                .get("is_deleted")
                .or_else(|| params.get("isDeleted"))
                .and_then(Value::as_bool);
            let tags_replace = params
                .get("tags")
                .and_then(Value::as_array)
                .map(|_| parse_str_array(params.get("tags")));
            let tags_add = parse_str_array(params.get("tags_add").or_else(|| params.get("addTags")));
            let tags_remove: HashSet<String> = parse_str_array(
                params.get("tags_remove").or_else(|| params.get("removeTags")),
            )
            .into_iter()
            .map(|s| s.to_lowercase())
            .collect();
            let folders_replace = params
                .get("folders")
                .and_then(Value::as_array)
                .map(|_| parse_str_array(params.get("folders")));
            let folders_add = parse_str_array(
                params.get("folders_add").or_else(|| params.get("addFolders")),
            );
            let folders_remove: HashSet<String> = parse_str_array(
                params
                    .get("folders_remove")
                    .or_else(|| params.get("removeFolders")),
            )
            .into_iter()
            .collect();

            let mut patches: Vec<AssetPatch> = Vec::with_capacity(ids.len());
            for iid in &ids {
                let (_, rec) = check_visible_item(lib, iid)?;
                let eff_tags = if let Some(ref tr) = tags_replace {
                    Some(tr.clone())
                } else if !tags_add.is_empty() || !tags_remove.is_empty() {
                    let mut cur = rec.tags.clone();
                    if !tags_remove.is_empty() {
                        cur.retain(|t| !tags_remove.contains(&t.to_lowercase()));
                    }
                    for t in &tags_add {
                        if !cur.iter().any(|x| x.eq_ignore_ascii_case(t)) {
                            cur.push(t.clone());
                        }
                    }
                    Some(cur)
                } else {
                    None
                };

                let eff_folders = if let Some(ref fr) = folders_replace {
                    Some(fr.clone())
                } else if !folders_add.is_empty() || !folders_remove.is_empty() {
                    let mut cur = rec.folders.clone();
                    if !folders_remove.is_empty() {
                        cur.retain(|f| !folders_remove.contains(f));
                    }
                    for f in &folders_add {
                        if !cur.contains(f) {
                            cur.push(f.clone());
                        }
                    }
                    Some(cur)
                } else {
                    None
                };

                let deleted_at = new_deleted.map(|d| if d { Some(crate::now_ms()) } else { None });
                patches.push(AssetPatch {
                    asset_id: rec.id.clone(),
                    name: new_name.clone(),
                    star: new_star,
                    triage: new_triage,
                    is_deleted: new_deleted,
                    deleted_at_ms: deleted_at,
                    is_missing: None,
                    url: new_url.clone(),
                    annotation: new_annotation.clone(),
                    ai_privacy: None,
                    folder_ids: eff_folders,
                    tags: eff_tags,
                    shadow_tags: None,
                });
            }

            let rep = store
                .update_assets_batch(&patches, &op.summary)
                .map_err(|e| format!("apply item_update failed: {e}"))?;
            for id in rep.touched_asset_ids {
                touched_assets.insert(id);
            }
            for fid in rep.touched_folder_ids {
                touched_folders.insert(fid);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "updated": patches.len()}))
        }
        "moodboard_create" => {
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Agent Moodboard");
            let board_id = crate::gen_workflow_id("mb");
            let mut nodes_out: Vec<Value> = Vec::new();
            if let Some(raw_nodes) = params.get("nodes").and_then(Value::as_array) {
                for (i, n) in raw_nodes.iter().enumerate() {
                    let item_id = n.get("item_id").or_else(|| n.get("itemId")).and_then(Value::as_str);
                    if let Some(iid) = item_id {
                        check_visible_item(lib, iid)?;
                    }
                    nodes_out.push(json!({
                        "id": format!("node_{i}"),
                        "kind": n.get("kind").and_then(Value::as_str).unwrap_or("asset"),
                        "assetId": item_id,
                        "x": n.get("x").and_then(Value::as_f64).unwrap_or((i % 4) as f64 * 260.0),
                        "y": n.get("y").and_then(Value::as_f64).unwrap_or((i / 4) as f64 * 260.0),
                        "w": n.get("w").and_then(Value::as_f64).unwrap_or(220.0),
                        "h": n.get("h").and_then(Value::as_f64).unwrap_or(220.0),
                        "zIndex": i as i64,
                        "note": n.get("note").and_then(Value::as_str).unwrap_or(""),
                    }));
                }
            } else {
                let item_ids = parse_str_array(params.get("item_ids"));
                for (i, iid) in item_ids.iter().enumerate() {
                    check_visible_item(lib, iid)?;
                    nodes_out.push(json!({
                        "id": format!("node_{i}"),
                        "kind": "asset",
                        "assetId": iid,
                        "x": (i % 4) as f64 * 260.0,
                        "y": (i / 4) as f64 * 260.0,
                        "w": 220.0,
                        "h": 220.0,
                        "zIndex": i as i64,
                        "note": "",
                    }));
                }
            }
            let payload = json!({
                "id": board_id,
                "name": name,
                "nodes": nodes_out,
                "canvasState": params.get("canvas_state").or_else(|| params.get("canvasState")).cloned().unwrap_or_else(|| json!({})),
            });
            let (rep, extra) = store
                .workflow_mutate_with_result_json("moodboard.upsert", &payload.to_string())
                .map_err(|e| format!("apply moodboard_create failed: {e}"))?;
            for id in rep.touched_asset_ids {
                touched_assets.insert(id);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "boardId": board_id, "result": extra}))
        }
        "moodboard_update" => {
            let payload = Value::Object(params);
            let (rep, extra) = store
                .workflow_mutate_with_result_json("moodboard.upsert", &payload.to_string())
                .map_err(|e| format!("apply moodboard_update failed: {e}"))?;
            for id in rep.touched_asset_ids {
                touched_assets.insert(id);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "result": extra}))
        }
        "stack_create" | "stack_update" => {
            let ids = parse_str_array(params.get("ids"));
            if ids.len() < 2 {
                return Err("stack 提案至少需要 2 条资产".into());
            }
            for iid in &ids {
                check_visible_item(lib, iid)?;
            }
            let stack_id = params
                .get("id")
                .or_else(|| params.get("stack_id"))
                .and_then(Value::as_str)
                .map(str::to_string)
                .unwrap_or_else(|| crate::gen_workflow_id("stk"));
            let lead_id = params
                .get("lead_id")
                .or_else(|| params.get("leadId"))
                .and_then(Value::as_str)
                .unwrap_or(ids[0].as_str());
            let name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let payload = json!({
                "id": stack_id,
                "name": name,
                "leadAssetId": lead_id,
                "assetIds": ids,
            });
            let (rep, extra) = store
                .workflow_mutate_with_result_json("stack.upsert", &payload.to_string())
                .map_err(|e| format!("apply stack op failed: {e}"))?;
            for id in rep.touched_asset_ids {
                touched_assets.insert(id);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "stackId": stack_id, "result": extra}))
        }
        "stack_dissolve" => {
            let stack_id = params
                .get("id")
                .or_else(|| params.get("stack_id"))
                .and_then(Value::as_str)
                .ok_or_else(|| "stack_dissolve 提案缺少 stack_id".to_string())?;
            let (rep, extra) = store
                .workflow_mutate_with_result_json("stack.delete", &json!({"id": stack_id}).to_string())
                .map_err(|e| format!("apply stack_dissolve failed: {e}"))?;
            for id in rep.touched_asset_ids {
                touched_assets.insert(id);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "stackId": stack_id, "result": extra}))
        }
        "folder_create" => {
            if lib.mode == LibraryMode::InPlace {
                return Err("原位目录树只读，拒绝 folder_create 提案".into());
            }
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "folder_create 提案缺少 name".to_string())?;
            let parent_id = params
                .get("parent_id")
                .or_else(|| params.get("parentId"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            if let Some(ref pid) = parent_id {
                if !lib.is_folder_mcp_visible(pid) {
                    return Err(format!("目标父目录不可见：{pid}"));
                }
            }
            let fid = crate::gen_workflow_id("fld");
            let rep = store
                .create_folders_batch(
                    &[FolderCreate {
                        id: fid.clone(),
                        parent_id,
                        name: name.to_string(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".to_string(),
                        fs_rel_dir: None,
                        sort_order: 0,
                        order_by: "GLOBAL".to_string(),
                        sort_increase: true,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: false,
                        blueprint_json: None,
                        extra_json: None,
                    }],
                    &format!("新建文件夹「{name}」"),
                )
                .map_err(|e| format!("apply folder_create failed: {e}"))?;
            for f in rep.touched_folder_ids {
                touched_folders.insert(f);
            }
            Ok(json!({"opId": op.op_id, "kind": op.kind, "folderId": fid}))
        }
        other => {
            let action_name = params
                .get("action")
                .and_then(Value::as_str)
                .unwrap_or(other);
            if is_mcp_restricted_action(action_name) {
                return Err(format!("安全拒绝：提案包含受限管理动作 {action_name}"));
            }
            Err(format!("暂不支持在原子事务中自动执行的提案类型：{other}"))
        }
    }
}

/// Atomically approve a pending proposal (all ops or a selected `op_ids` subset), execute every
/// operation against `Store`, and coalesce ALL generated `undo_log` rows into **ONE SINGLE atomic
/// `undo_log` entry** so a single `⌘Z` (`Store::undo()`) reverts the entire approved proposal!
pub fn approve_proposal_on_store(
    sandbox: &AgentSandbox,
    store: &mut Store,
    lib: &Library,
    proposal_id: &str,
    selected_op_ids: Option<&[String]>,
    feedback: Option<&str>,
) -> Result<ProposalApprovalOutcome, String> {
    let prop = sandbox
        .get_proposal(proposal_id)?
        .ok_or_else(|| format!("提案不存在：{proposal_id}"))?;
    if prop.status != "pending" {
        return Err(format!(
            "提案 {} 当前状态为 {}，仅 pending 提案可批准",
            prop.id, prop.status
        ));
    }

    let ops_to_run: Vec<&ProposalOp> = match selected_op_ids {
        Some(ids) => {
            let set: HashSet<&str> = ids.iter().map(String::as_str).collect();
            let selected: Vec<_> = prop.ops.iter()
                .filter(|o| set.contains(o.op_id.as_str())).collect();
            if set.len() != selected.len() || set.len() != ids.len() {
                return Err("审批范围已变化，请重新核对提案".into());
            }
            selected
        }
        None => prop.ops.iter().collect(),
    };
    if ops_to_run.is_empty() {
        return Err("没有匹配到可执行的提案操作（opIds 为空或无效）".into());
    }
    // Check all selected previews before the first write. A changed target needs a new review.
    for op in &ops_to_run {
        if matches!(op.kind.as_str(), "item_update" | "item_batch_update") {
            if parse_str_array(op.params.get("ids")) != op.asset_ids {
                return Err("审批素材范围与提案不一致".into());
            }
            for diff in &op.diff_items {
                let (_, rec) = check_visible_item(lib, &diff.id)?;
                let prior = &diff.before;
                if rec.name != prior.name || rec.star.unwrap_or(0) != prior.star
                    || rec.triage != prior.triage || rec.tags != prior.tags || rec.folders != prior.folders
                {
                    return Err(format!("素材 {} 已变化，请重新生成提案", diff.id));
                }
            }
        }
    }

    let base_cursor = store
        .history_state()
        .map_err(|e| format!("read history_state failed: {e}"))?
        .cursor;

    let mut touched_assets = HashSet::new();
    let mut touched_folders = HashSet::new();
    let mut results = Vec::with_capacity(ops_to_run.len());

    for op in &ops_to_run {
        match apply_single_proposal_op(store, lib, op, &mut touched_assets, &mut touched_folders) {
            Ok(v) => results.push(v),
            Err(err) => {
                // Full transactional rollback of any already-executed ops in this proposal!
                while let Ok(h) = store.history_state() {
                    if h.cursor <= base_cursor {
                        break;
                    }
                    if store.undo().is_err() {
                        break;
                    }
                }
                let _ = store
                    .conn()
                    .execute("DELETE FROM undo_log WHERE seq > ?1", params![base_cursor]);
                return Err(format!("批准提案失败并已回滚：{err}"));
            }
        }
    }

    // Coalesce all intermediate `undo_log` rows (seq > base_cursor) into ONE single atomic entry!
    let mut rows: Vec<(i64, Vec<UndoOp>, Vec<UndoOp>)> = Vec::new();
    {
        let mut stmt = store
            .conn()
            .prepare(
                "SELECT seq, undo_ops_json, redo_ops_json
                 FROM undo_log WHERE seq > ?1 ORDER BY seq ASC",
            )
            .map_err(|e| format!("read intermediate undo_log failed: {e}"))?;
        let iter = stmt
            .query_map(params![base_cursor], |r| {
                let seq: i64 = r.get(0)?;
                let u_raw: String = r.get(1)?;
                let r_raw: String = r.get(2)?;
                Ok((seq, u_raw, r_raw))
            })
            .map_err(|e| format!("query intermediate undo_log failed: {e}"))?;
        for item in iter {
            let (seq, u_raw, r_raw) = item.map_err(|e| format!("decode undo_log row: {e}"))?;
            let u_ops: Vec<UndoOp> = serde_json::from_str(&u_raw).unwrap_or_default();
            let r_ops: Vec<UndoOp> = serde_json::from_str(&r_raw).unwrap_or_default();
            rows.push((seq, u_ops, r_ops));
        }
    }

    let mut combined_undo: Vec<UndoOp> = Vec::new();
    for (_, u_ops, _) in rows.iter().rev() {
        combined_undo.extend(u_ops.iter().cloned());
    }
    let mut combined_redo: Vec<UndoOp> = Vec::new();
    for (_, _, r_ops) in &rows {
        combined_redo.extend(r_ops.iter().cloned());
    }

    // Remove intermediate rows and reset cursor to base_cursor, then commit one unified entry.
    store
        .conn()
        .execute("DELETE FROM undo_log WHERE seq > ?1", params![base_cursor])
        .map_err(|e| format!("prune intermediate undo_log failed: {e}"))?;
    store
        .conn()
        .execute(
            "INSERT INTO library_meta (key, value) VALUES ('undo_cursor', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![base_cursor.to_string()],
        )
        .map_err(|e| format!("reset undo_cursor before coalesce failed: {e}"))?;

    let mut touched_a_vec: Vec<String> = touched_assets.into_iter().collect();
    touched_a_vec.sort();
    let mut touched_f_vec: Vec<String> = touched_folders.into_iter().collect();
    touched_f_vec.sort();

    let label = format!("批准 Agent 提案：{}", prop.summary);
    let rep = store
        .commit_custom_undo_entry(
            "agent_proposal.approve",
            &label,
            &combined_undo,
            &combined_redo,
            touched_a_vec.clone(),
            touched_f_vec.clone(),
        )
        .map_err(|e| format!("commit unified proposal undo entry failed: {e}"))?;

    sandbox.mark_proposal_approved(&prop.id, rep.seq, feedback)?;

    Ok(ProposalApprovalOutcome {
        proposal_id: prop.id,
        applied_ops: ops_to_run.len(),
        undo_seq: rep.seq,
        touched_asset_ids: touched_a_vec,
        touched_folder_ids: touched_f_vec,
        history: rep.history,
        results,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_store::{AssetRow, AssetUpsert};

    fn tmp_dir(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!("trove_sandbox_{tag}_{}_{ns}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn sandbox_proposal_approve_single_atomic_undo_redo_and_human_priority_leases() {
        let base = tmp_dir("e2e");
        let lib_dir = base.join("Studio.trovelib");
        let state_dir = base.join("state");
        fs::create_dir_all(&state_dir).unwrap();

        let mut store = Store::create_managed(&lib_dir, "Studio").unwrap();
        for (aid, name) in [("A1", "Poster One"), ("A2", "Poster Two")] {
            let rel = trove_store::managed_media_rel_path(aid, name, "png");
            let abs = lib_dir.join("media").join(&rel);
            fs::create_dir_all(abs.parent().unwrap()).unwrap();
            fs::write(&abs, b"\x89PNG\r\n\x1a\n").unwrap();
            store
                .upsert_assets_batch(
                    &[AssetUpsert {
                        asset: AssetRow {
                            id: aid.into(),
                            root_id: "managed".into(),
                            rel_path: rel,
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: None,
                            name: name.into(),
                            ext: "png".into(),
                            mime: Some("image/png".into()),
                            width: Some(100.0),
                            height: Some(100.0),
                            size_bytes: 8,
                            duration_sec: None,
                            btime_ms: 1000,
                            mtime_ms: 1000,
                            file_mtime_ns: 0,
                            star: 1,
                            triage: 0,
                            is_deleted: false,
                            deleted_at_ms: None,
                            is_missing: false,
                            url: String::new(),
                            annotation: String::new(),
                            dominant_rgb: None,
                            palettes_json: None,
                            thumb_rel_path: None,
                            thumb_max_dim: 0,
                            ai_privacy: 0,
                            extra_json: None,
                        },
                        folder_ids: vec![],
                        tags: vec!["raw".into()],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    }],
                    "seed",
                )
                .unwrap();
        }
        drop(store);

        let lib = Library::open_auto(&lib_dir, Some(&state_dir), None).unwrap();
        let lib_id = resolve_sandbox_library_id(&lib, &state_dir);
        let sandbox = AgentSandbox::open(&state_dir, &lib_id).unwrap();

        // 1. Verify sandbox SQLite lives STRICTLY under STATE_DIR/agent-sandbox/ (0 pollution in .trovelib)
        assert!(sandbox.db_path().starts_with(state_dir.join(AGENT_SANDBOX_DIRNAME)));
        assert!(!lib_dir.join("agent-sandbox").exists());

        // 2. Stage a 2-op proposal (batch tag+star+rename + moodboard_create)
        let op0 = build_item_update_proposal_op(
            &lib,
            0,
            json!({
                "ids": ["A1", "A2"],
                "tags_add": ["editorial", "hero"],
                "star": 5,
                "triage": "pick"
            })
            .as_object()
            .unwrap(),
        )
        .unwrap();
        assert_eq!(op0.diff_items.len(), 2);
        assert!(op0.diff_items[0].changes.iter().any(|c| c == "+tag:editorial"));

        let op1 = build_workflow_proposal_op(
            &lib,
            1,
            "moodboard_create",
            json!({"name": "Campaign Board", "item_ids": ["A1", "A2"]})
                .as_object()
                .unwrap(),
        )
        .unwrap();

        let original = sandbox.create_proposal(
            "test", "test", "test", "independent changes", "", lib.rev, vec![op0.clone()],
        ).unwrap();
        let split = sandbox.split_proposal(&lib, &original.id, "op_0").unwrap();
        assert_eq!(split.ops.len(), 2);
        assert_eq!(split.ops[0].params["ids"], json!(["A1"]));
        assert_eq!(split.ops[1].params["ids"], json!(["A2"]));
        let archived = sandbox.get_proposal(&original.id).unwrap().unwrap();
        assert_eq!(archived.status, "cancelled");
        assert_eq!(archived.ops[0].asset_ids.len(), 2);
        sandbox.cancel_proposal(&split.id, None).unwrap();

        let prop = sandbox
            .create_proposal(
                "Claude Code",
                "sess_1",
                "cap_1",
                "Organize Campaign",
                "Matched palette & lighting",
                1,
                vec![op0, op1],
            )
            .unwrap();
        assert_eq!(prop.status, "pending");
        assert_eq!(sandbox.pending_count().unwrap(), 1);

        // Main library is untouched before approval!
        let mut store = Store::open_managed(&lib_dir).unwrap();
        assert_eq!(
            store.load_asset_aggregate_by_id("A1").unwrap().unwrap().asset.star,
            1
        );
        let undo_count_before: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM undo_log", [], |r| r.get(0))
            .unwrap();

        assert!(sandbox.split_proposal(&lib, &prop.id, "op_0").is_err());
        assert!(approve_proposal_on_store(&sandbox, &mut store, &lib, &prop.id, Some(&[]), None).is_err());
        let stale = ["op_0".to_string(), "gone".to_string()];
        assert!(approve_proposal_on_store(&sandbox, &mut store, &lib, &prop.id, Some(&stale), None).is_err());

        // 3. Approve proposal -> applies BOTH ops and synthesizes EXACTLY ONE undo_log row!
        let outcome =
            approve_proposal_on_store(&sandbox, &mut store, &lib, &prop.id, None, Some("LGTM"))
                .unwrap();
        assert_eq!(outcome.applied_ops, 2);
        let undo_count_after: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM undo_log", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            undo_count_after,
            undo_count_before + 1,
            "multi-op proposal approval MUST coalesce into exactly 1 atomic undo_log entry"
        );
        let a1_after = store.load_asset_aggregate_by_id("A1").unwrap().unwrap();
        assert_eq!(a1_after.asset.star, 5);
        assert!(a1_after.tags.contains(&"editorial".to_string()));
        let mb_count: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM moodboards", [], |r| r.get(0))
            .unwrap();
        assert_eq!(mb_count, 1);

        // 4. ONE single Cmd+Z (`store.undo()`) reverts BOTH ops cleanly!
        let undone = store.undo().unwrap();
        assert!(undone.performed);
        let a1_reverted = store.load_asset_aggregate_by_id("A1").unwrap().unwrap();
        assert_eq!(a1_reverted.asset.star, 1);
        assert!(!a1_reverted.tags.contains(&"editorial".to_string()));
        let mb_after_undo: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM moodboards", [], |r| r.get(0))
            .unwrap();
        assert_eq!(mb_after_undo, 0, "single undo must also revert moodboard_create");

        // 5. ONE single Shift+Cmd+Z (`store.redo()`) reapplies BOTH ops!
        let redone = store.redo().unwrap();
        assert!(redone.performed);
        assert_eq!(
            store.load_asset_aggregate_by_id("A1").unwrap().unwrap().asset.star,
            5
        );
        let mb_after_redo: i64 = store
            .conn()
            .query_row("SELECT COUNT(*) FROM moodboards", [], |r| r.get(0))
            .unwrap();
        assert_eq!(mb_after_redo, 1);

        // 6. 120s human-priority advisory leases
        let lease_a = sandbox
            .acquire_lease("folder:F1", "agent_a", "Claude A", "Triaging", None)
            .unwrap();
        assert!(lease_a.remaining_ms > 100_000);
        // Competing Agent B is politely rejected
        assert!(sandbox
            .acquire_lease("folder:F1", "agent_b", "Claude B", "Tagging", None)
            .is_err());
        // Human edit immediately invalidates Agent A's lease without blocking human!
        assert_eq!(
            sandbox
                .invalidate_leases_for_human(&["folder:F1".to_string()])
                .unwrap(),
            1
        );
        // Agent A renewal notices human preemption
        assert!(sandbox.renew_lease("folder:F1", "agent_a", None).is_err());

        let _ = fs::remove_dir_all(&base);
    }
}
