# Trove 架构迭代协议契约（Phase 2 – Phase 5）

> 本契约承接 Phase 1 已落地的 `trove_store::volume_guard` 与 `trove_store::storage_provider`，锁定后续在 **Windows 独显主力机 / Docker Worker** 与 **macOS 客户端** 跨端协作的接口边界，防止 AI 辅助迭代时出现契约漂移或返工。

---

## 1. Phase 2 — Storage Provider 扩展适配器规范（NAS SMB / WebDAV / Google Drive）

所有远程冷源均实现 `trove-rs/crates/trove-store/src/storage_provider.rs` 中的 `StorageProvider` Trait，并通过 `StorageProviderRegistry` 注册，**严禁将 SQLite / 向量索引 / 缩略图写入远程卷**（由 `volume_guard::ensure_local_state_dir` 强制兜底）。

### 1.1 `SmbNasProvider` & `WebDavProvider`
- `kind()`: `StorageKind::SmbNas` / `StorageKind::WebDav`
- `capabilities()`:
  - `supports_byte_range = true`
  - `supports_fsevents = false`（绕开 macOS SMB 卷 FSEvents 失效，统一走后台低优先级增量对账）
  - `requires_local_cache = true`
  - `max_concurrent_reads = 2..=4`（防止并发扫盘打满局域网带宽）
- **增量对账策略**：
  1. `list_entries` 按页枚举，收集 `(rel_path, size_bytes, mtime_ns, etag)`；
  2. `diff_since` 先做 `(size_bytes, mtime_ns)` 快速过滤，仅对变更项计算 `quick_fingerprint`（8 KiB 前缀 SHA-1）或比对 `ETag`；
  3. 首次入库即在本地 `STATE_DIR/thumbcache/` 预生成封面图与视频时间轴雪碧图；列表滚动与悬停 100% 命中本地缓存，零网络 I/O；
  4. 播放视频时通过 `read_range` + 本地可配置上限的 LRU 缓存流式拉取。

### 1.2 `GoogleDriveProvider`
- `kind()`: `StorageKind::GoogleDrive`
- `capabilities()`: `supports_change_token = true`, `supports_fsevents = false`, `requires_local_cache = true`
- **增量同步**：使用 Drive API `changes.getStartPageToken` / `changes.list(pageToken)` 映射至 `ReconcileDelta.next_token`；鉴权令牌存于系统钥匙串，不落明文到库内。

---

## 2. Phase 3 — 客户端 ↔ 外置算力机异步推理协议（HTTP/JSON v1）

独立部署的局域网算力 Worker（推荐在 Windows/Linux 独显主机以 Docker 运行，封装 VLM / 多语言高分 Embedding / Rerank，并内置云端 API 降级策略）。

### 2.1 端点列表（默认监听局域网可配置地址，强制 `Authorization: Bearer <token>`）

| 方法与路径 | 用途 |
| --- | --- |
| `GET /v1/health` | 返回 Worker 状态、在线模型列表（`vlm` / `embedding` / `rerank`）、GPU 显存余量与队列深度 |
| `POST /v1/jobs` | 提交异步推理任务（支持批量提交），返回 `job_id` 与初始状态 |
| `GET /v1/jobs/{job_id}` | 轮询任务进度与结果（或配合 `GET /v1/events` SSE 推送） |
| `POST /v1/search/semantic` | 同步/低延迟双阶段检索：接收查询词 → 外置多语言 Embedding 召回 + Rerank 重排 → 返回有序 `(asset_id, score)` |

### 2.2 `POST /v1/jobs` 请求体契约
```json
{
  "jobType": "vlm_schema_tag | taxonomy_classify | embed_batch | video_keyframe_tag",
  "libraryId": "trv_01a260eaf6e97fa3b63e13bf2820ffd4",
  "fallbackPolicy": "local_only | cloud_fallback",
  "items": [
    {
      "assetId": "ASSET_001",
      "mediaType": "image | video",
      "sourceRef": {
        "kind": "nas_path | local_upload | keyframe_base64",
        "uri": "smb://TRIM-012B/U盘/Colar/Colar 18K/1001.jpg",
        "keyframes": []
      }
    }
  ],
  "schema": {
    "schemaId": "jewelry_taxonomy_v1",
    "mode": "closed_set | structured_fields",
    "taxonomy": ["Anel/Inox", "Anel/Luxo", "Colar/18K", "Brinco/Normal"],
    "fields": [
      { "key": "material", "type": "enum", "values": ["18K", "Prata", "Inox", "Banhado", "Luxo"] }
    ]
  }
}
```

### 2.3 任务结果回传契约（`GET /v1/jobs/{job_id}`）
```json
{
  "jobId": "job_20261211_0001",
  "status": "queued | running | completed | partial_failed | failed",
  "providerUsed": "local_vlm | cloud_fallback",
  "results": [
    {
      "assetId": "ASSET_001",
      "ok": true,
      "structuredMeta": {
        "category": "Colar/18K",
        "material": "18K"
      },
      "confidence": 0.93,
      "needsReview": false,
      "embedding": null,
      "error": null
    }
  ]
}
```

---

## 3. Phase 4 — 动态元数据 Schema 引擎（SQLite Schema v4 草案）

严禁硬编码垂直分区（如影音打分或电商商品字段），全部以库级 JSON Schema 存储在本地 SQLite：

```sql
CREATE TABLE IF NOT EXISTS metadata_schemas (
    schema_id       TEXT PRIMARY KEY,
    name            TEXT NOT NULL,
    target_scope    TEXT NOT NULL DEFAULT 'library', -- 'library' | 'folder:<id>'
    version         INTEGER NOT NULL DEFAULT 1,
    definition_json TEXT NOT NULL,                   -- 字段定义、范围、枚举与加权公式
    created_at_ms   INTEGER NOT NULL,
    updated_at_ms   INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS asset_schema_values (
    asset_id        TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    schema_id       TEXT NOT NULL REFERENCES metadata_schemas(schema_id) ON DELETE CASCADE,
    values_json     TEXT NOT NULL,                   -- 结构化字段值
    computed_score  REAL,                            -- 按加权表达式预计算的综合分（可建索引排序）
    confidence      REAL,                            -- AI 置信度（人工修正后置为 1.0）
    needs_review    INTEGER NOT NULL DEFAULT 0,      -- 低置信度待复核标记
    source          TEXT NOT NULL DEFAULT 'manual',  -- 'manual' | 'worker_vlm' | 'taxonomy_nn'
    updated_at_ms   INTEGER NOT NULL,
    PRIMARY KEY (asset_id, schema_id)
) STRICT;

CREATE INDEX IF NOT EXISTS idx_schema_values_score
    ON asset_schema_values(schema_id, computed_score DESC);
CREATE INDEX IF NOT EXISTS idx_schema_values_review
    ON asset_schema_values(schema_id, needs_review) WHERE needs_review = 1;
```

### 字段定义示例（一套引擎同时支持「影音多维评分」与「珠宝商品分类」）
```json
{
  "schemaId": "media_rating_v1",
  "fields": [
    { "key": "story", "label": "剧情", "type": "number", "min": 0, "max": 10, "weight": 0.35 },
    { "key": "visual", "label": "颜值", "type": "number", "min": 0, "max": 10, "weight": 0.40 },
    { "key": "foreplay_ratio", "label": "前戏比例", "type": "slider", "min": 0, "max": 100, "weight": 0.25 },
    { "key": "style", "label": "分类", "type": "enum", "values": ["二次元", "三次元"] },
    { "key": "length_tier", "label": "篇幅", "type": "enum", "values": ["短篇", "长篇"] }
  ],
  "scoreFormula": "0.35 * story + 0.40 * visual + 0.25 * (foreplay_ratio / 10.0)"
}
```

---

## 4. Phase 5 — 受控词表产品自动分类与纠偏闭环

1. **品类树（Taxonomy）+ 基准样图锚点**：每个叶子类目（如 `Anel/Inox`、`Colar/18K`、`Brinco/Normal`）维护 3–5 张人工确认的基准样图向量（存入本地 `VecIndex` 或 Worker 向量库）。
2. **双路校验防标签漂移**：
   - 路 A：VLM 使用 JSON Schema / Structured Output，**强制枚举输出仅限品类树白名单**；
   - 路 B：图像 Embedding 与各品类基准样图做余弦最近邻匹配；
   - 若路 A 与路 B 一致且综合置信度 `>= 0.80` → 自动归档；否则置 `needs_review = 1` 进入待复核队列。
3. **人工纠偏闭环**：用户在客户端修改分类时，写入 `source = 'manual', confidence = 1.0, needs_review = 0`，并将该资产自动沉淀为对应品类的 Few-shot 纠偏锚点，供后续批次增量提升准确率。
