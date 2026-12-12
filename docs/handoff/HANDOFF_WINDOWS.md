# Trove 全五阶段架构迭代完工与使用/交接手册

> 更新日期：2026-12-11  
> Fork 仓库：<https://github.com/Jasonatafricanow/trove>  
> 开发分支：`feat/phase1-p0-foundation`（基于 `RAINAZE/trove` `v0.9.5` / `48ae83d`）

---

## 1. 全五阶段（14 / 14 项任务）落地总览

| 阶段 | 任务 | 核心文件 | 关键能力 |
| --- | --- | --- | --- |
| **阶段一 (P0)** | #1 人脸头像居中拉伸修复 | `native/TroveMac/Sources/TroveNative/AI/FaceDetectionAligner.swift`<br>`native/TroveMac/Sources/TroveNative/Views/PersonFacesDetailSheet.swift` | 新增 `computePortraitCropRect` 严格 1:1 界内正方形裁切；切换 `kvImageBackgroundColorFill` 消除边界拉丝；`PersonAvatarView` 强制 `.scaledToFill()` + `.clipped()` |
| **阶段一 (P0)** | #2 锁定本地高速索引与缓存目录 | `trove-rs/crates/trove-store/src/volume_guard.rs`<br>`native/TroveMac/Sources/TroveNative/Core/TrovePaths.swift` | Rust + Swift 双端检测 SMB/NFS/WebDAV/UNC 网络卷及 iCloud/CloudStorage 云同步目录，强制拒绝将 `STATE_DIR` 置于非本机高速盘 |
| **阶段一 (P0)** | #3 统一资产源抽象层 | `trove-rs/crates/trove-store/src/storage_provider.rs` | `StorageProvider` Trait + `StorageProviderRegistry` + `LocalFsProvider` + `ICloudDriveProvider`（严格 Download-Storm Gate） |
| **阶段二 (P0)** | #4 & #6 NAS（SMB/WebDAV）与 Google Drive 适配器 | `trove-rs/crates/trove-store/src/remote_providers.rs` | `SmbNasProvider`（离线安全、限流、轮询增量对账）、`WebDavProvider`（`PROPFIND` XML 解析 + ETag + HTTP `Range`）、`GoogleDriveProvider`（Drive v3 `changes.list` Change-Token 增量同步 + `alt=media` Byte-Range） |
| **阶段二 (P0)** | #5 远程缩略图预缓存与 LRU 视频流缓存 | `trove-rs/crates/trove-store/src/remote_cache.rs` | `LocalMediaCacheManager`（本地 `thumbs/` 与 `sprites/` 零网络滚动缓存 + 容量受控的对齐分块 LRU Byte-Range 缓存，受 `ensure_local_state_dir` 强保护） |
| **阶段三 (P1)** | #7 & #9 客户端推理协议与中文双阶段检索 | `trove-rs/crates/trove-store/src/remote_inference.rs`<br>`native/TroveMac/Sources/TroveNative/Core/RemoteWorkerSettings.swift` | `RemoteInferenceClient`（LAN Worker / Cloud API / Disabled 一键切换 + 自动云端降级 + 向量召回与 Rerank 排序消费）与 Swift 配置持久化 |
| **阶段三 (P1)** | #8 独立可部署局域网独显算力 Worker | `worker/server.py`, `worker/backends.py`, `worker/config.py`<br>`worker/Dockerfile`, `worker/docker-compose.yml` | Python ≥ 3.9 零第三方依赖标准库 HTTP 服务，SQLite 持久化异步任务队列（支持断点续算）+ Bearer 鉴权 + 本地 VLM/Embedding/Rerank 与云端降级 |
| **阶段四 (P1)** | #10 & #11 动态元数据 Schema 引擎与内置模板 | `trove-rs/crates/trove-store/src/dynamic_schema.rs` | `metadata_schemas` + `asset_schema_values` STRICT SQLite 引擎、安全零 `eval` 加权公式求值器、闭集校验、索引排序与内置 3 套预设模板（剧情向影音多维评分、商用珠宝受控词表、人物穿搭属性） |
| **阶段五 (P2)** | #12 视频智能抽帧预处理 | `worker/video_keyframes.py` | `ffmpeg` 镜头切换抽帧（含均匀抽帧兜底）+ 64-bit dHash 汉明距离去重 + 严格 `max_frames` 帧数上限 |
| **阶段五 (P2)** | #13 受控词表产品自动分类管线 | `worker/taxonomy.py` | Closed-set Taxonomy 白名单 JSON Prompt + 每类目基准样图向量余弦最近邻双路校验 + 置信度阈值门控（漂移/分歧自动入 `needsReview`） |
| **阶段五 (P2)** | #14 穿搭属性自动打标与人工纠偏闭环 | `worker/correction_loop.py` | 动态 Schema 字段编译为 VLM System Prompt + `POST /v1/feedback/correct` 持久化沉淀 Few-Shot 与视觉锚点，自动注入后续批次推理 |

---

## 2. 验证结果汇总

- **Rust 全仓单元测试（11 Crates）**：**309 / 309 通过（0 失败）**
- **独立 GPU Worker 端到端测试（`worker/test_worker.py`）**：**3 / 3 通过**（覆盖鉴权、健康检查、人工纠偏注入 Few-Shot/锚点、受控词表双路校验与漂移拦截、中文双阶段语义检索、视频关键帧去重与截断）
- **Swift 校验**：所有改动与新增 Swift 文件零报错；`TrovePaths` 真机实测对 `/Volumes/U盘` 准确识别为 `network volume (smbfs)` 并拦截；`computePortraitCropRect` 4 类极端长宽比实测零越界
- **SSoT 与工程红线门禁**：`tools/check_ssot.py --strict --skip-app` 全部 **PASS**（C-ABI `78/78`、本地化 `6488/6488`、`@Observable=0`、`.xcstrings=0`）

---

## 3. Windows 独显主力机快速接手与启动

```powershell
# 1. 拉取完整代码
git clone -b feat/phase1-p0-foundation https://github.com/Jasonatafricanow/trove.git
cd trove

# 2. 一键启动局域网独显算力 Worker（需本机运行 Ollama / vLLM / LM Studio 或配置云端 API Key）
cd worker
docker compose up -d --build
# 或无需 Docker 直接运行（零 pip 依赖）：
# python -m worker.server

# 3. 运行 Worker 与 Rust 测试
python -m unittest worker/test_worker.py -v
cargo test --manifest-path trove-rs/Cargo.toml -p trove-store
```

### 云端 `macos-15` 全包构建
本分支已推送到 `https://github.com/Jasonatafricanow/trove`。在仓库 **Actions** 页面开启 Workflows 后，可直接在 `feat/phase1-p0-foundation` 上手动运行 **Trove CI**（或发起 PR 合并到你自己的 `main`），GitHub 的云端 `macos-15` Runner 会自动完成完整 Swift 6 + Metal + Rust 编译与全量 E2E 测试。
