//! Phase 2 Task #5 — Local high-speed thumbnail/sprite pre-cache & bounded LRU Byte-Range
//! stream cache for remote cold sources (NAS SMB/WebDAV & Google Drive).
//!
//! Guarantees:
//! - Strictly guarded by [`crate::ensure_local_state_dir`] so cache files NEVER land on SMB/NFS
//!   or cloud-synced volumes.
//! - List scrolling and timeline hover previews read 100% from local disk (`thumbs/` & `sprites/`).
//! - Video playback streams fixed-size chunks on demand through a capacity-bounded LRU cache.

use crate::storage_provider::{ByteRange, StorageProvider};
use crate::{ensure_local_state_dir, sha256_bytes, StoreResult};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

/// Configurable parameters for the local remote-media cache.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteCacheConfig {
    /// Local high-speed `STATE_DIR` root (rejected if on SMB/NFS/cloud).
    pub state_dir: PathBuf,
    /// Maximum byte budget for the video/media byte-range LRU chunk cache.
    pub max_stream_cache_bytes: u64,
    /// Chunk granularity for aligned byte-range caching (default 1 MiB).
    pub chunk_size_bytes: u64,
}

impl RemoteCacheConfig {
    pub fn with_defaults(state_dir: PathBuf) -> Self {
        Self {
            state_dir,
            max_stream_cache_bytes: 2 * 1024 * 1024 * 1024, // 2 GiB
            chunk_size_bytes: 1024 * 1024,                  // 1 MiB
        }
    }
}

#[derive(Debug, Clone)]
struct ChunkMeta {
    path: PathBuf,
    size_bytes: u64,
    last_access_ns: u128,
}

#[derive(Debug, Default)]
struct LruState {
    entries: HashMap<String, ChunkMeta>,
    total_bytes: u64,
    hits: u64,
    misses: u64,
    evictions: u64,
}

/// Snapshot of cache performance and disk utilization.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteCacheStats {
    pub cached_chunks: usize,
    pub total_bytes: u64,
    pub max_bytes: u64,
    pub hits: u64,
    pub misses: u64,
    pub evictions: u64,
}

/// Local high-speed cache manager for remote cold sources.
pub struct LocalMediaCacheManager {
    thumbs_dir: PathBuf,
    sprites_dir: PathBuf,
    chunks_dir: PathBuf,
    max_stream_cache_bytes: u64,
    chunk_size_bytes: u64,
    lru: Mutex<LruState>,
}

impl LocalMediaCacheManager {
    pub fn new(config: RemoteCacheConfig) -> StoreResult<Self> {
        ensure_local_state_dir(&config.state_dir)?;
        let base = config.state_dir.join("remote-cache");
        let thumbs_dir = base.join("thumbs");
        let sprites_dir = base.join("sprites");
        let chunks_dir = base.join("stream-lru");
        fs::create_dir_all(&thumbs_dir)?;
        fs::create_dir_all(&sprites_dir)?;
        fs::create_dir_all(&chunks_dir)?;

        let mut lru = LruState::default();
        if let Ok(rd) = fs::read_dir(&chunks_dir) {
            for ent in rd.flatten() {
                let p = ent.path();
                if let Ok(meta) = ent.metadata() {
                    if meta.is_file() {
                        let key = ent.file_name().to_string_lossy().into_owned();
                        let sz = meta.len();
                        lru.total_bytes += sz;
                        lru.entries.insert(
                            key,
                            ChunkMeta {
                                path: p,
                                size_bytes: sz,
                                last_access_ns: now_ns(),
                            },
                        );
                    }
                }
            }
        }

        Ok(Self {
            thumbs_dir,
            sprites_dir,
            chunks_dir,
            max_stream_cache_bytes: config.max_stream_cache_bytes.max(4096),
            chunk_size_bytes: config.chunk_size_bytes.max(1024),
            lru: Mutex::new(lru),
        })
    }

    fn asset_key(provider_id: &str, rel_path: &str, version_tag: &str) -> String {
        let raw = format!("{provider_id}\0{rel_path}\0{version_tag}");
        let h = sha256_bytes(raw.as_bytes());
        hex_prefix(&h, 16)
    }

    /// Local disk path for a pre-generated poster/thumbnail (zero network I/O on scroll).
    pub fn thumbnail_path(&self, provider_id: &str, rel_path: &str, version_tag: &str) -> PathBuf {
        let key = Self::asset_key(provider_id, rel_path, version_tag);
        self.thumbs_dir.join(format!("{key}.jpg"))
    }

    /// Local disk path for a pre-generated video timeline sprite sheet (zero network I/O on hover).
    pub fn sprite_sheet_path(
        &self,
        provider_id: &str,
        rel_path: &str,
        version_tag: &str,
    ) -> PathBuf {
        let key = Self::asset_key(provider_id, rel_path, version_tag);
        self.sprites_dir.join(format!("{key}_sprite.jpg"))
    }

    /// Atomically persist a pre-generated thumbnail to local disk.
    pub fn store_thumbnail(
        &self,
        provider_id: &str,
        rel_path: &str,
        version_tag: &str,
        jpeg_bytes: &[u8],
    ) -> StoreResult<PathBuf> {
        let dst = self.thumbnail_path(provider_id, rel_path, version_tag);
        atomic_write(&dst, jpeg_bytes)?;
        Ok(dst)
    }

    /// Atomically persist a pre-generated video hover sprite sheet to local disk.
    pub fn store_sprite_sheet(
        &self,
        provider_id: &str,
        rel_path: &str,
        version_tag: &str,
        jpeg_bytes: &[u8],
    ) -> StoreResult<PathBuf> {
        let dst = self.sprite_sheet_path(provider_id, rel_path, version_tag);
        atomic_write(&dst, jpeg_bytes)?;
        Ok(dst)
    }

    /// Read an arbitrary byte range from `provider`, transparently caching aligned chunks on
    /// local high-speed storage with strict LRU eviction under `max_stream_cache_bytes`.
    pub fn read_cached_range(
        &self,
        provider: &dyn StorageProvider,
        rel_path: &str,
        version_tag: &str,
        range: ByteRange,
    ) -> StoreResult<Vec<u8>> {
        if range.length == 0 {
            return Ok(Vec::new());
        }
        let first_chunk = range.offset / self.chunk_size_bytes;
        let last_byte = range.offset.saturating_add(range.length - 1);
        let last_chunk = last_byte / self.chunk_size_bytes;

        let mut out = Vec::with_capacity(range.length as usize);
        for chunk_idx in first_chunk..=last_chunk {
            let chunk_bytes = self.load_or_fetch_chunk(provider, rel_path, version_tag, chunk_idx)?;
            if chunk_bytes.is_empty() {
                break;
            }
            let chunk_start = chunk_idx * self.chunk_size_bytes;
            let slice_start = range.offset.saturating_sub(chunk_start) as usize;
            let wanted_end = (range.offset + range.length).saturating_sub(chunk_start) as usize;
            if slice_start >= chunk_bytes.len() {
                break;
            }
            let slice_end = wanted_end.min(chunk_bytes.len());
            out.extend_from_slice(&chunk_bytes[slice_start..slice_end]);
            if (chunk_bytes.len() as u64) < self.chunk_size_bytes {
                break;
            }
        }
        Ok(out)
    }

    fn load_or_fetch_chunk(
        &self,
        provider: &dyn StorageProvider,
        rel_path: &str,
        version_tag: &str,
        chunk_idx: u64,
    ) -> StoreResult<Vec<u8>> {
        let key = format!(
            "{}_{chunk_idx}.bin",
            Self::asset_key(provider.provider_id(), rel_path, version_tag)
        );
        let chunk_path = self.chunks_dir.join(&key);

        if let Ok(mut guard) = self.lru.lock() {
            if let Some(meta) = guard.entries.get_mut(&key) {
                if let Ok(bytes) = fs::read(&meta.path) {
                    meta.last_access_ns = now_ns();
                    guard.hits += 1;
                    return Ok(bytes);
                }
            }
            guard.misses += 1;
        }

        let offset = chunk_idx * self.chunk_size_bytes;
        let fetched = provider.read_range(
            rel_path,
            ByteRange {
                offset,
                length: self.chunk_size_bytes,
            },
        )?;
        if fetched.bytes.is_empty() {
            return Ok(Vec::new());
        }
        atomic_write(&chunk_path, &fetched.bytes)?;

        if let Ok(mut guard) = self.lru.lock() {
            let sz = fetched.bytes.len() as u64;
            if let Some(prev) = guard.entries.insert(
                key,
                ChunkMeta {
                    path: chunk_path,
                    size_bytes: sz,
                    last_access_ns: now_ns(),
                },
            ) {
                guard.total_bytes = guard.total_bytes.saturating_sub(prev.size_bytes);
            }
            guard.total_bytes += sz;
            self.evict_locked(&mut guard);
        }

        Ok(fetched.bytes)
    }

    fn evict_locked(&self, guard: &mut LruState) {
        while guard.total_bytes > self.max_stream_cache_bytes && !guard.entries.is_empty() {
            let oldest_key = guard
                .entries
                .iter()
                .min_by_key(|(_, v)| v.last_access_ns)
                .map(|(k, _)| k.clone());
            let Some(k) = oldest_key else {
                break;
            };
            if let Some(removed) = guard.entries.remove(&k) {
                let _ = fs::remove_file(&removed.path);
                guard.total_bytes = guard.total_bytes.saturating_sub(removed.size_bytes);
                guard.evictions += 1;
            }
        }
    }

    pub fn stats(&self) -> RemoteCacheStats {
        let guard = self.lru.lock().unwrap();
        RemoteCacheStats {
            cached_chunks: guard.entries.len(),
            total_bytes: guard.total_bytes,
            max_bytes: self.max_stream_cache_bytes,
            hits: guard.hits,
            misses: guard.misses,
            evictions: guard.evictions,
        }
    }
}

fn atomic_write(dst: &Path, data: &[u8]) -> StoreResult<()> {
    let tmp = dst.with_extension("tmp");
    fs::write(&tmp, data)?;
    fs::rename(&tmp, dst)?;
    Ok(())
}

fn now_ns() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

fn hex_prefix(bytes: &[u8], n: usize) -> String {
    let mut out = String::with_capacity(n * 2);
    for &b in bytes.iter().take(n) {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::storage_provider::LocalFsProvider;

    #[test]
    fn lru_stream_cache_hits_and_evicts_under_budget() {
        let base = std::env::temp_dir().join(format!("trove_rcache_{}", rand::random::<u32>()));
        let src_dir = base.join("remote_src");
        let state_dir = base.join("local_state");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();

        // 6 KiB payload with 2 KiB chunks, budget = 4 KiB (fits 2 chunks, 3rd triggers eviction)
        let mut payload = vec![0u8; 6144];
        for (i, b) in payload.iter_mut().enumerate() {
            *b = (i % 251) as u8;
        }
        fs::write(src_dir.join("movie.mp4"), &payload).unwrap();

        let provider = LocalFsProvider::new("nas-1", &src_dir, true).unwrap();
        let cache = LocalMediaCacheManager::new(RemoteCacheConfig {
            state_dir: state_dir.clone(),
            max_stream_cache_bytes: 4096,
            chunk_size_bytes: 2048,
        })
        .unwrap();

        // Thumbnail + sprite pre-cache
        let tp = cache
            .store_thumbnail("nas-1", "movie.mp4", "v1", b"jpg-thumb")
            .unwrap();
        let sp = cache
            .store_sprite_sheet("nas-1", "movie.mp4", "v1", b"jpg-sprite")
            .unwrap();
        assert_eq!(fs::read(tp).unwrap(), b"jpg-thumb");
        assert_eq!(fs::read(sp).unwrap(), b"jpg-sprite");

        // Chunk 0 miss -> then hit
        let a = cache
            .read_cached_range(&provider, "movie.mp4", "v1", ByteRange { offset: 100, length: 500 })
            .unwrap();
        assert_eq!(a, &payload[100..600]);
        let b = cache
            .read_cached_range(&provider, "movie.mp4", "v1", ByteRange { offset: 200, length: 300 })
            .unwrap();
        assert_eq!(b, &payload[200..500]);
        assert_eq!(cache.stats().hits, 1);
        assert_eq!(cache.stats().misses, 1);

        // Read chunks 1 and 2 -> exceeds 4 KiB budget -> evicts oldest chunk
        let c = cache
            .read_cached_range(&provider, "movie.mp4", "v1", ByteRange { offset: 2048, length: 4096 })
            .unwrap();
        assert_eq!(c, &payload[2048..6144]);
        let st = cache.stats();
        assert!(st.total_bytes <= 4096, "expected <= 4096, got {}", st.total_bytes);
        assert!(st.evictions >= 1, "expected LRU eviction, got {st:?}");

        let _ = fs::remove_dir_all(&base);
    }
}
