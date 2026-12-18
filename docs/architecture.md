# Trove 系统架构与代码地图

Trove **`v1.0.0`** 以 **TroveMac Native（旗舰主线 macOS 15.0+ Apple Silicon `arm64`，另保留独立 `x86_64` macOS 13.0+ Legacy Intel 通道 · Swift/Metal ~280k LOC · 0 第三方依赖 · 0 `AnyView` + Rust 11-Crate Workspace ~220k LOC · 360+ 测试 · 78/78 内部 C-ABI v1 · 方案 C 共享 `libtrove_ffi.dylib` + ~33 KiB 纯 C 薄 `trove` CLI）** 为主力架构（发版实测快照见 [docs/benchmark.md](benchmark.md)）。

底层围绕 **五套共享引擎** 构建：**空间图集与作品谱系（Schema v4 `STRICT` 开放枚举 + 共享 Metal 图集 + 分支轨迹 + 反链）**、**感知几何检索（`VecIndex v2` RaBitQ/IVF/DPP/Leiden + Sliced-W2 配色最优传输 + Vision 显著性 + 纯 `vDSP` 音频 MIR）**、**无负担混合搜索（FTS5 `bm25()` + BM25F + 动态 JSON Schema + `< 1 ms` 约束松弛 MUS）**、**开放总线与 AI 沙盒（`0o600` UDS `trove-bus.sock` + CLI 1.0 + 6 位 PIN 扩展 v5 + OCap `propose_only` MCP 3.0 + 4×4 视觉审批）** 与 **校准仪器与长期档案（零常驻 VRAM `MetalScopeEngine` + ColorSync 33³ 软打样 + `CIEDE2000` + 四态密码学 C2PA + APFS HLC 版本链 + RFC 8493 BagIt 逃生舱）**。容器格式规范详见 **[`.trovelib` 开放格式规范 v1](specs/trovelib-format-v1.md)**；Legacy Python + Web + Electron（`src/`）维持**维护冻结态**。

---

## 1. TroveMac Native 全栈架构（v1.0.0）

```mermaid
flowchart TD
    subgraph SWIFT["native/TroveMac/Sources/TroveNative/ (Swift ~280k LOC · 0 AnyView · 100% 系统框架)"]
        APP["App/MainApp.swift (@main · 原地 --mcp · 哨兵恢复舱 · 多窗/菜单栏/NSServices/Spotlight/Boss Key)"]
        VIEWS["Views/ & Views/Stages/ (6 槽顶栏 · 5 组侧栏 · 原生分组 Form 设置 · 14 路舞台 · 全模态同台比稿 · VisualTrails · MacroTerrain · AgentProposalDiffSheet · LaunchRecoveryCapsule)"]
        CORE_S["Core/ (AppState + 解耦子 Store · AtlasCanvasStore · VisualTrailsStore · AudioMIREngine · C2PACryptoVerifier · DemoLibraryGenerator · LaunchSentinel · TroveHaptics · AppleScriptBridge · TroveAppIntents · DragPromiseProvider · CoreSpotlight · TroveUpdateChecker 双公钥)"]
        PHOTOS_S["Photos/ (ApplePhotosBridge · ApplePhotosSyncCoordinator PHPersistentChangeToken 增量同步 · ApplePhotosURI)"]
        RENDER["Render/ (MetalWallHostView V4_ex f64 + ⌥ X-Ray + 视口级 NSAccessibility 代理池 · MetalAtlasHostView · MetalScopeEngine · ColorSyncSoftProofEngine · Woff2FontDecoder · VaultCacheGate · HDR 分片金字塔 + CIEDE2000 · MatroskaWebMDecoder · GlbModelLoader)"]
        AI_S["AI/ (VLMCopilotEngine 动态 Rust JSON Schema · MediaTranscriptionManager · SemanticSearchEngine mmap VecIndex v2 · FaceRecognitionEngine · SmartCullingEngine · Vision 显著性 focal_x/y · AudioIntelligence · LocalVLMHub)"]
        BRIDGE["Bridge/ (TroveLibraryHandle + TroveVecIndexHandle + #75 ABI 握手 + #76 V4_ex 节头与地形 + #77 二进制向量通道 + card_meta_slab bits 0..=10 · TroveIngestBridge · TroveLayoutHandle)"]
        APP --> VIEWS
        VIEWS --> CORE_S
        VIEWS --> PHOTOS_S
        VIEWS --> RENDER
        CORE_S --> BRIDGE
        PHOTOS_S --> BRIDGE
        CORE_S --> AI_S
        RENDER --> BRIDGE
        AI_S --> BRIDGE
        AI_S --> RENDER
    end

    BRIDGE -->|"方案 C 共享 Contents/Frameworks/libtrove_ffi.dylib (78/78 内部 C-ABI v1 · 混合 z/s Fat LTO)"| FFI
    THIN_CLI["Contents/MacOS/trove (~33 KiB 纯 C 薄启动器 · 仅链 8 个系统库 · 3.6 ms 热启动)"] -->|"trove_cli_run (#78)"| FFI

    subgraph RUST["trove-rs/crates/ (Rust 11-crate Workspace · ~220k LOC · 360+ 测试 · v1.0.0)"]
        FFI["trove-ffi (78/78 C-ABI v1 · 退役 4 死槽换入 #75..#78 · 共享 cdylib/staticlib · 四大零槽位控制面)"]
        TINGEST["trove-ingest (uds_bus.rs 0600+LOCAL_PEERCRED trove-bus.sock · http_loopback 6 位 PIN 配对 + /api/v1/similar · 21 站 rules.rs SSoT · 按库隔离 Watch)"]
        TMIG["trove-migrate (bagit.rs RFC 8493 逃生舱 · mount.rs APFS 零占盘投影 · 统一 CLI 1.0 21 子命令 · 64 KiB 流式 .trovepack/.eaglepack)"]
        TSTORE["trove-store (Schema v4 STRICT + 6 新表 + 放宽枚举 + min_reader_schema 前向只读 · tx/ 分模块 · HLC Base32 revisions.rs · XMP 3.0 xmp.rs · compound_reconcile · CAS & 位腐体检)"]
        TCORE["trove-core (opt-level=s · 424B ItemRecord + u32 索引旁表 · vec_rabitq/vec_dpp/vec_cluster · color_ot Sliced-W2 · 4 态 C2PA 硬绑定验签 · FTS5 bm25+BM25F · layout V4_ex 256 桶地形)"]
        TWRITE["trove-write (三模守卫 · 领域动作 · Export 2.0 HDR/动图 + W3C DTCG .tokens.json · 统一 with_locked_writable_store)"]
        TCOND["trove-conditions (opt-level=s · PropDef · schema.rs 动态 JSON Schema · mus.rs <1 ms 最小不可满足核松弛)"]
        TTYPES["trove-types (opt-level=s · 9 变体 8 域 x 4 载体 x 128b Traits/TraitsExt · KNOWN_EXT_TABLE 格式表 · OKLab)"]
        FFI --> TINGEST
        FFI --> TMIG
        FFI --> TSTORE
        FFI --> TCORE
        FFI --> TWRITE
        FFI --> MCP
        TINGEST --> TWRITE
        TINGEST --> TSTORE
        TINGEST --> TCORE
        TMIG --> TSTORE
        TMIG --> TCORE
        TMIG --> TWRITE
        TCORE --> TSTORE
        TCORE --> TCOND
        TCORE --> TTYPES
        TWRITE --> TSTORE
        TWRITE --> TCORE
        TWRITE --> TCOND
        SRV["trove-server (Axum 76 路由 HTTP v2 · 64 KiB FileRangeStream · SSE /api/events · Token & --review-token)"] --> TCORE
        SRV --> TWRITE
        SRV --> TINGEST
        MCP["trove-mcp (MCP 3.0 2025-06-18 · 33 RO / 84 RW · ocap.rs HMAC-SHA256 能力令牌 · sandbox.rs propose_only 沙盒 · mcp3.rs 多会话隔离/真取消/SSE 订阅/进度 · NO_MCP 零泄漏)"] --> TCORE
        MCP --> TWRITE
        MCP --> TSTORE
        MCP --> TMIG
        BENCH["trove-bench (eagle / trovelib --realistic / inplace 20k-500k 压测与 RSS 采集)"] --> TCORE
        BENCH --> TSTORE
        BENCH --> TWRITE
    end

    EXT["Chromium MV3 扩展 v5 (extension/ · 21 站 · ~310 双语键 · 6 位 PIN 配对 · 反向相似查重 · Web Annotation · Canonical URI)"] -->|"127.0.0.1 Loopback 零 CORS + PIN/Token"| TINGEST
    RAY["Raycast 官方扩展 (integrations/raycast/ · 3 命令 · 零 sqlite3 旁路 · execFile)"] -->|"薄 trove --privacy-safe --json + UDS/Loopback"| THIN_CLI

    TSTORE -->|"权威 Schema v4 + 256 桶 media + HLC 版本链 + 白名单 attachments"| TRV[".trovelib 托管包"]
    TSTORE -->|"100% 零目录私有文件污染 · XMP 3.0 可选侧车"| INP["用户本地原位目录 (In-Place)"]
    PHOTOS_S -->|"PHPersistentChangeToken 零拷贝虚拟索引"| AP["Apple Photos 图库"]
    TCORE -->|"兼容读写"| LIB["Eagle .library (Legacy 兼容)"]
    TSTORE -->|"inplace/ · phash/ · watch-state/ · backups/"| STATE["STATE_DIR (库外派生与运行态目录)"]
    CORE_S -->|"thumbcache/ · spotlight/ · semantic/ · facecache/ · models/ · tmp/launch_sentinel"| STATE
    TINGEST -->|"trove-bus.sock (0600) · ingest-runtime.json · watch-rules/"| STATE
    MCP -->|"cap-keys.json (0600) · agent-sandbox/<lib>.sqlite"| STATE
    LEGACY["Legacy Python + Web + Electron (src/ · 维护冻结态)"] -.->|"共享 .library 与 STATE_DIR 约定"| LIB
```

---

## 2. 方案 C 共享内核、内部 C-ABI v1（78/78）与四阶段演化总览

### 2.1 方案 C：`libtrove_ffi.dylib` + 33 KiB 纯 C 薄 `trove` CLI

- **打包结构**：`tools/build_native_mac_app.sh` 默认检测 `trove_cli_run` 符号并自动启用方案 C（可通过 `--shared-ffi-dylib` / `--static-ffi` 显式控制），将 `trove-ffi` 编译为内部签名的 `Contents/Frameworks/libtrove_ffi.dylib`（install name `@rpath/libtrove_ffi.dylib`），由主程序与 `Contents/MacOS/trove` 共享同一份 Rust 内核；
- **纯 C 薄启动器**：`Contents/MacOS/trove` 编译为仅约 **33 KiB** 的薄 C 入口，直接调用 `#78 trove_cli_run(argc, argv)`，仅链接极简系统库与 `@rpath/libtrove_ffi.dylib`，消除约 5 MiB 静态重复体积，同时守住 `< 7 ms` CLI 冷热启动延迟并保持 100% 纯 CLT `swiftc`/`clang` 构建兼容；
- **签名与纯净度**：由内向外依次对 `libtrove_ffi.dylib`、`trove`、`TroveNative` 与外层 `.app` 签名，`Contents/Frameworks/` 仅含 `libtrove_ffi.dylib` 且零非系统库、零验证符号泄漏。

### 2.2 内部 C-ABI v1（精确 78/78 槽位）

`trove-rs/crates/trove-ffi/include/trove_ffi.h` 为私有内部 ABI 唯一真源（构建期字节级同步至 `Sources/CTroveFFI/include/`），所有导出均经 `ffi_guard` 隔离 `panic = "unwind"` 并在失败时写入线程局部 `trove_last_error_json`。v1.0.0 退役了 4 个生产零调用的旧 V3 死槽（`trove_layout_compute_v3`、`trove_layout_compute_rungs_v3`、`trove_layout_free`、`trove_item_caption_utf8`），换入 4 个关键高速通道，维持严格 **78/78** 上限：

| 槽位 | 符号 | v1.0.0 核心职责 |
| :---: | --- | --- |
| **`#75`** | `trove_abi_info` | 启动瞬间返回 `TroveAbiInfo`（`abi_major`/`abi_minor`/`schema_version`/`feature_flags` 及核心结构体字节尺寸），彻底阻断头文件与二进制漂移 |
| **`#76`** | `trove_layout_compute_v4_ex` | 单次调用返回 `TroveCardRectV4` 矩形数组、分组节头 JSON 与最多 256 桶 `TroveTerrainBucketV4` 宏观色相/媒体地形摘要，彻底消灭 TLS 传参隐患 |
| **`#77`** | `trove_vec_transfer_binary` | 零 JSON 二进制通道，支持批量读取、作用域位图检索、图聚类、DPP、私密空间排除和已排序候选融合 |
| **`#78`** | `trove_cli_run` | 方案 C 共享动态库 CLI 入口，承载统一 21 子命令 `trove` 命令行 |

**原生浏览的索引与内存所有权**

- Rust `query_v2_indices` 直接向原生端提供位置序列。默认顺序按创建时间、记录位置排序，改名、打星和调整标签不改变顺序。增删、移入或移出废纸篓、移动记录位置和修改创建时间会使缓存失效。只取数量仍走 `__count_only__`。
- `#76` 将矩形写入调用方的连续缓冲区，Swift 只接收 `written_count` 个已初始化的矩形。多标签、人物等分组可让同一素材出现多次。若 `total_count` 超过容量，先释放旧的矩形和节头，再按所需容量计算。
- `TroveLayoutHandle` 直接二分行式布局的上下边缘。瀑布流中相邻卡片的纵坐标可能回退，每 16 张卡片记录一组前缀最大底边和后缀最小顶边，遍历候选区间时按绘制顺序判断实际相交。256 桶地形摘要仅用于宏观导航。
- 布局和查询位置一一对应时，各缩放层共享查询的反向索引。分组或隐藏素材后单独建立映射。指针缩放保留被命中卡片的位置，避免同一素材跨组时跳到另一张卡片。

同时保留既有的**四大零槽位控制面**：`trove_lib_workflow_{get,mutate}_json`（新增 Schema v4 图谱/轨迹/反链/存证/格式老化雷达与 Agent 提案通道）、`trove_items_card_meta_slab`（bits `0..=10` 稀疏 RAM 摘要）、`trove_vec_{upsert_batch,search_scoped_rrf}`（v2 RaBitQ/IVF/DPP/Leiden/配色 OT）与 `trove_action_run_json`（领域动作 + W3C DTCG 导出）。

<details>
<summary>78 个内部 C-ABI v1 函数完整分层分布（点按展开）</summary>

| 分层 | 函数数 | 所属文件 | 核心职责 |
| --- | :---: | --- | --- |
| **基础核心（M0，已清 4 死槽）** | 35 | `lib.rs`, `query_ffi.rs`, `write_ffi.rs`, `ai_ffi.rs` | 库生命周期、OCR/人物覆盖层、OKLab、`TGEM2` Gemma `u32` BPE 分词、V2 查询（`__count_only__` + BM25F）/分面、视图元、ID Blob、条目路径与详情、写事务/Undo/领域动作、Finder 定位 |
| **内嵌采集、UDS 与流式导入（M1）** | +15 | `ingest_ffi.rs`, `lib.rs` | `TroveIngestRuntime`（自动托管 `trove-bus.sock` + HTTP Loopback + PIN 配对）、`trove_watch_*`、`TroveImportJob` 流式导入、`trove_lib_last_self_write_ms` |
| **`.trovelib` 生命周期与迁移（M2）** | +9 | `store_ffi.rs` | `create_managed`/`probe`/`history_state`/`redo`/`checkpoint` 与 `TroveMigrateJob` 异步迁移 |
| **In-Place 与工作流控制面（M3）** | +4 | `store_ffi.rs` | `trove_lib_open_inplace`、`reconcile_paths_json`、`workflow_{get,mutate}_json`（涵盖 v4 全部图谱/轨迹/反链/存证/提案/同步控制面） |
| **500k V4 布局 / Delta / 诊断 / 向量** | +8 | `layout.rs`, `lib.rs`, `vec_ffi.rs` | `trove_layout_compute_v4`、`delta_since_rev`、`captions_slab`、`last_error_json`、`trove_vec_{open,free,upsert_batch,search_scoped_rrf}` |
| **原地 MCP 3.0 & 语义桥接** | +2 | `mcp_ffi.rs`, `ingest_ffi.rs` | `trove_mcp_run_stdio`、`trove_ingest_set_semantic_bridge` |
| **视口混合卡片 Slab** | +1 | `lib.rs` | `trove_items_card_meta_slab`（bits `0..=10`） |
| **v1.0.0 C-ABI v1 扩展（`#75..#78`）** | +4 | `lib.rs`, `layout.rs`, `vec_ffi.rs`, `store_ffi.rs` | `trove_abi_info`、`trove_layout_compute_v4_ex`、`trove_vec_transfer_binary`、`trove_cli_run` |
| **总计** | **78** | `include/trove_ffi.h` | 构建期由 `tools/build_native_mac_app.sh` 字节级同步至 `Sources/CTroveFFI/include/` |

</details>

---

### 2.3 原生端与 Rust 的职责边界

| 功能 | 原生端 | Rust |
| --- | --- | --- |
| 素材格式 | 首次访问时读取一次 `workflow_get("taxonomy")`，按预览分组选择系统解码器 | `trove-types` 维护扩展名编码、资产域与预览分组。动图归入动态素材，预览仍走图像解码器 |
| 批量重命名 | 使用 Foundation 执行查找替换，显示预览，确认后提交有效的名称对 | `trove-write` 的 `rename.batch` 按输入顺序展开模板、应用大小写并检查文件冲突。`{n}` 与 `{seq}` 均可表示序号。原位库默认只改别名 |
| 筛选与智能文件夹 | 传递已启用的控件值和搜索词条，按当前库解析文件夹名称，提示无法保存的词条 | `trove-conditions` 生成条件组。`trove_query_run_v2` 的 `__compile_conditions__` 和 `__smart_folder__` 可在未开库时使用 |
| 色板与零结果建议 | 复用素材墙的查询范围，展示数量、本地化文案并处理点按 | `__filter_probes__` 共享一次库读取，逐项计数。优先放宽阈值，再按可找回的素材数排序，最多返回五条建议。通用条件诊断沿用 `__mus_relax__` |
| 混合搜索 | 传递两组已排序的素材 UID 和语义相似度，按返回名次取回原始概率与视频时间点 | `#77` 的 `TROVE_VEC_BIN_FUSE_RANKED` 对已排序候选执行校准、合并和去重，不需要打开向量索引。有原始 BM25F 分数时仍由 `VecIndex` 处理 |
| 人物组合与拍摄时间 | 保存模型与人物 ID，执行时从可见人物中解析名称。缺少所选人物时阻止重放 | 查询引擎处理人物组合、人数和拍摄日期。`people_insights` 按素材统计同框人物和本地拍摄日期，跳过已删除和锁定的素材 |
| 语义索引与匹配依据 | 计算当前范围或选区的索引覆盖率，按需补齐。检查器汇总语义、描述和关键帧来源 | `selection` 用 `ai_scope` 排除禁止分析的素材，按 `ai_sources` 返回编码所需路径。单项 `explain` 请求用查询解析器和 BM25F 字段词频解释命中 |
| 文件导出 | 按原任务顺序传入素材 ID 和序号，检查云端状态、可读性和系统格式支持，组织主文件与伴随文件 | `export_plan` 按库修订号分批生成相对目录与文件名。`export_conflicts` 在平台预检后按组检查路径和重名。`export.transform` 复用命名规则并接受非连续序号 |

人物统计、选区读取和导出预检经 `Bridge/TroveLibraryHandle+WorkflowTransport.swift` 的 `readWorkflow` 进入 `trove-ffi/src/store_ffi/workflow_get.rs`。文件导出执行走领域动作接口。面向用户的搜索、模型与导出操作见 [使用参考](reference.md)。

## 3. 五套共享引擎与阶段一至三新增架构

### 3.1 底座加固、Schema v4 与内存治理（阶段一）

- **Schema v4 `STRICT` + 放宽枚举 + 前向只读降级（`trove-store/src/schema.rs`、`tx/` 拆 6 模块）**：原 9,627 行 `tx.rs` 按职责拆分为 `tx/{mod,assets,taxonomy,workflow,graph,sync}.rs`；新增 `moodboard_edges`、`asset_refs`、`visual_trails`、`trail_steps`、`asset_preservation`、`sync_tombstones` 六张严格外键表与 `trg_assets_delete_cleanup_workflow_kv` 删除触发器；`assets` 追加 `traits_ext` 64 位扩展位域；放宽 `asset_payloads`/`asset_text_content`/`asset_links` 硬枚举 `CHECK` 为 `length(col) > 0`；升级前强制 `VACUUM INTO` 热备；打开高版本库时依据 `manifest.json` 与 `library_meta` 的 `min_reader_schema` 自动切入 `PRAGMA query_only = ON` 只读预览。
- **外部编辑无损版本链与 C2PA 真验签**：`ExternalEditWatcher` 打开托管原件前自动落 `pre_edit` APFS CoW 快照（24 位 Crockford Base32 HLC 命名 `<id>__rev_<hlc_b32>__`），回写后刷新主表 `content_sha256`；位腐体检覆盖全表；`trove-core/src/meta_probe/c2pa.rs` 与 `Core/C2PACryptoVerifier.swift` 联合实现流式像素硬绑定哈希 + 系统 `Security`/`CryptoKit` 验签，输出诚实五态（`verified`、`valid_untrusted_root`、`tampered`、`unverified`、`none`）。
- **500k 内存治理与私密空间五路封堵**：`trove-core/src/library/mod.rs` 将 10 张字符串旁表改为紧凑 `u32` 索引表并锁死 `ItemRecord = 424 B`；FeaturePrint 迁入 `mmap VecIndex` 消除 1.54 GiB Swift 堆；`Render/VaultCacheGate.swift` 与 CLI 默认 `--privacy-safe` 封堵 CLI、缩略图、预览、向量质心与 Spotlight 全路径隐私泄漏。
- **`AppState` 拆分、无障碍代理池与崩溃恢复舱**：从 `AppState` 拆出 `SearchDSLStore`、`CloudSyncStore`、`SheetRouterStore`、`ToastHudStore` 等独立子 Store 以隔离高频视图失效；`Render/MetalWallHostView+Accessibility.swift` 提供视口级 `NSAccessibilityElement` 代理池（零渲染开销）；`Core/LaunchSentinel.swift` + `Views/LaunchRecoveryCapsuleView.swift` 在 60 秒连崩两次后第三次启动自动切入安全恢复舱；`Core/LegacyDefaultsMigrator.swift` 迁移历史版本号配置键。

### 3.2 空间图集、感知几何、混合搜索与光学仪器（阶段二）

- **空间图集与谱系（`Render/MetalAtlasHostView.swift`、`Core/AtlasCanvasStore.swift`、`Core/VisualTrailsStore.swift`、`Views/VisualTrailsDrawerView.swift`、`Views/MacroTerrainScrollbarView.swift`）**：情绪板复用主墙 L0/L1/L2 Metal 纹理池，支持 GPU 原位压暗（Dim-in-Place）、`⌥1..⌥9` 空间地标弹簧飞行（`⌃⌥1..9` 保存）、按住 `⌥` 主墙 X-Ray 透视衍生连线/版本/C2PA 与 256 桶色相/媒体宏观微缩滚动轨。
- **感知几何检索（`trove-core/src/{vec_rabitq,vec_dpp,vec_cluster,color_ot}.rs`、`Core/AudioMIREngine.swift`）**：`VecIndex v2` 集成块状 FWHT 正交旋转 + 4-bit RaBitQ FastScan + IVF-1024 倒排（严格隔离私密向量质心）、增量 Cholesky DPP 去重打散、SNN 加权确定性 Leiden 社区聚簇与 128 维 Sliced 2-Wasserstein 配色比例最优传输；Vision 显著性回填 `focal_x`/`focal_y`；纯 `vDSP` 流式测算 48 kHz 音频 Camelot 调性、BPM、响度范围与立体声相位。
- **无负担混合搜索与神经符号约束（`trove-conditions/src/{schema,mus}.rs`、`trove-core/src/query.rs`）**：词法路升级 FTS5 `bm25()` + 纯 Rust BM25F；由 Rust 动态导出条件属性 JSON Schema 供本地 VLM 零幻觉转译；空结果时由 `mus.rs` 在 `< 1 ms` 内求解最小不可满足核并给出松弛建议。
- **校准级光学舞台与 BagIt 逃生舱（`Render/MetalScopeEngine.swift`、`Render/ColorSyncSoftProofEngine.swift`、`Render/Woff2FontDecoder.swift`、`trove-migrate/src/bagit.rs`）**：MSL 2.4 共享计算示波器（`W`/`P`/`E`/`D`，离场即时归零显存）、ColorSync 33³ 3D LUT 实时软打样（`⇧S`）与越界热图、实时像素光学探针（`⇧O`）、`CIEDE2000` 感知色差对比（`⇧D`）、`libcompression` 原生 WOFF2 字体解码，以及符合 RFC 8493 + PREMIS 3.0 的离线 BagIt 逃生舱与格式老化雷达。

### 3.3 开放总线、MCP 3.0 沙盒、界面减法与系统融入（阶段三）

- **双通道本地总线与 6 位 PIN 配对（`trove-ingest/src/uds_bus.rs`、`http_loopback.rs`）**：本机同用户进程走 `0o600` 权限 + `LOCAL_PEERCRED` 同 UID 校验的 `STATE_DIR/trove-bus.sock`（支持 NDJSON 实时事件订阅，512 条历史环缓冲、上限 32 订阅者）；浏览器扩展走 `127.0.0.1` 零 CORS 与 6 位 PIN 码交换令牌（120 秒 TTL、最多 5 次尝试）及 `/api/v1/similar` 反向查重。
- **MCP 3.0 与 OCap 视觉审批（`trove-mcp/src/{mcp3,ocap,sandbox}.rs`、`Views/AgentProposalDiffSheet.swift`）**：升级至 MCP `2025-06-18`（33 RO / 84 RW 工具、5 静态资源 + 11 URI 模板 + 3 Prompts、每会话独立状态、真取消注册表、SSE 通知中心与 `progressToken`）；写操作受 HMAC-SHA256 单调衰减能力令牌约束，默认 `propose_only` 落入 `STATE_DIR/agent-sandbox/<library_id>.sqlite`，由主界面 `AgentProposalDiffSheet` 4×4 接触表一键批准（单条可 `⌘Z` 撤销事务）或驳回。
- **CLI 1.0、XMP 3.0 与 W3C DTCG（`trove-migrate/src/{cli,mount}.rs`、`trove-store/src/xmp.rs`、`trove-write/src/export.rs`）**：统一 CLI 升级至 21 子命令（含 `resolve` 三层 CAS 自愈、`events`、`refs`、`mount` APFS 零占盘项目投影、`completions`、`export --format bagit|dtcg`），支持标准退出码 `0..5` 与 NDJSON 管道；XMP 3.0 补齐 `xmpMM`、`xmpDM:markers`、`mwg-rs:Regions` 与 `iptcExt`；`export.transform` 支持 W3C DTCG `.tokens.json` 导出。
- **界面减法、24 项演示库与 macOS 系统协议（`Core/{DemoLibraryGenerator,TroveHaptics,AppleScriptBridge,TroveAppIntents,DragPromiseProvider}.swift`、`Resources/Trove.sdef`）**：顶栏从 12 控件收束至 6 槽、侧栏从 12 节收束至 5 组、设置页 6 分页迁入原生 `Form.formStyle(.grouped)`；首屏取消 450 ms 双窗碰撞并内置 `< 2 MiB` 24 项演示库；补齐 `Trove.sdef` AppleScript、`AppIntents` 快捷指令、`NSFilePromiseProvider` 全模态拖出、Canonical URI 三层自愈与受控 `x-callback-url` 白名单；Raycast 彻底移除 `sqlite3` 旁路改调薄 `trove` CLI。

---

## 4. AI 可导航代码地图（Codebase Map）

> 注：本节使用数量级标注以消除高频重构带来的文档漂移；发版精确快照见 [docs/benchmark.md](benchmark.md)。

### 第二轮工作数据边界

- 本机工作数据以库句柄解析出的身份为准。工作根目录只允许位于 `STATE_DIR/workspaces/<library_id>`。首次加载把旧的名单、查询、审片及历史放入一次事务，逐条核对记录、成员顺序和审片决定，并拒绝重复的记录 ID。事务成功时才写迁移标识。旧 JSON 保留。读取失败时展示原数据与错误。资源库目录和 Schema v4 保持不变。
- `trove-store/src/work_records.rs` 管理 `work`、`members`、`review_flags`。工作回执摘要和详情可分开读取。项目和审片任务的编辑与删除在事务内校验原修订。重复组重绑也会更新项目修订。审片决定应用到全库前只读取修订头部核对预览。一次导入会为项目、名单、查询、审片和交付链重分配本机 ID。
- `StudioProject` 打包前按本机可见范围和全部私密文件夹过滤。项目只传递工作记录和引用。情绪板成员快照与接收库比较，成员发生变化的板改为固定引用。客户选片网页只携带随机包标识和连续编号。本机保存回传映射，版本链记录交付序号、输入签名和脱敏的失败类别。重试以新版本与本机重试指针一同提交。迁移单独核对历史素材的可见性，不以当前成员截断历史。
- `AIIndexStore` 在模型目录以 `index-task.json` 保存任务意图和检查点。强制重建写入独立代次，验证后以 `active-index` 原子发布。图像索引及人脸扫描共用该流程。视频索引有独立的任务记录，新关键帧采用独立的向量标识，发布清单后再移除旧向量。限定扫描通过 Rust 的 `selection` 按稳定 ID 分页，保持任务顺序并排除已失效或受限制的素材。空集合不回退为全库。可跨重建匹配的手工记录与仅在同一代次有效的撤销日志分开保存。
- `IdleIndexJournal` 将静默队列的待处理 ID 保存在工作库，按窗口区分。提交检查点和手动恢复时都经过 Rust 筛选。当前进程仍在处理的批次不会被另一窗口认领。取消会移除对应记录，切库和关闭会保留进度。
- 收件箱由 Rust 的 `query/filing` 根据可见记录生成分组及依据。最近 4,096 条确认记录参与加权，要求素材仍在相同文件夹。忽略记录单独读取。回放保存的查询时，Swift 会重新解析人物、参考图、模型及向量，失效时停止比较。
- `tools/verify_workflows.sh` 驱动双语工作区和 E2E。可加 `--windows` 进入实际 AppKit 窗口。使用 `--workspace-cycles=10` 还能从不同滚动位置测量工作区切换和内存占用。加 `--profile` 执行三轮 50 万条离屏试验。两者同时开启时，窗口未通过仍会采集规模结果，并在末尾返回非零状态。详见[性能基准](benchmark.md)。

### 按任务定位

Swift 文件名相对 `native/TroveMac/Sources/TroveNative/`，省略 `.swift`。Rust 路径按 crate 的 `src/` 查找。验证列中的套件名用于 `TroveVerify --e2e-suite --suite <套件>`，可加 `--case <名称片段>` 缩小范围。以 `--` 开头的选项直接传给 `TroveVerify`。

| 任务 | Swift 入口 | Rust 规则或实现 | 定向验证 |
| --- | --- | --- | --- |
| 工作记录与迁移 | `Core/WorkRecordDB`、`Core/WorkspaceStorage`、`Core/WorkspaceTasks`。跨窗口共享串行 I/O，按库和请求代次接收结果，项目更新与删除在事务内核对旧修订 | `trove-store/work_records.rs` 用本机独立事务写入。FFI 从库句柄确定目录，入口为 `workspace_records`、`workspace.records` 和 `ordered_delta` | `cargo test -p trove-store work_records`、`--workspace`、`--work-records` |
| 项目、审片与回写 | `Core/StudioProject` 组装引用和导入预览，`ReviewSession` 维护轮次与决定，`ReviewDecisions` 检查差异。窗口入口为 `Views/StudioProjectSheet` | 本地决定按任务和素材分行。确认回写后复用目录的 `triage.set` 批处理与撤销 | `StudioProjectProbe`、`ReviewSessionProbe`、`ContinuousWorkflowProbe` |
| 智能收件箱与重复关系 | `Core/FilingSuggestions`、`Core/DuplicateAdvice` 与对应面板 | `trove-core/query/filing.rs`、`trove-core/dup/`、`trove-store/compound.rs` | `FilingInboxProbe`、`ReferenceWorkflowProbe` |
| 交付、回传与参考图 | `Core/CustomerPackage`、`DeliveryVersion`、`PortableDelivery`、`MoodboardReferences` | `trove-write/export/delivery.rs` 和 `review.html` 管理反馈协议与版本比较，`trove-core/query/board_colors.rs` 读取色板 | `CustomerDeliveryProbe`、`ReferenceWorkflowProbe` |
| 索引恢复与纠错 | `AI/AIIndexStore`、`SemanticImageIndexing`、`SemanticVideoIndexing`、`FaceScan`、`FaceIndexStorage`、`FaceCorrectionLog` | `trove-mcp/semantic.rs` 解析当前索引目录，`trove-core/query/people.rs` 计算人物事件 | `AIRecoveryProbe`、`PeopleWorkflowProbe` |
| 前进、后退与查询重放 | `Core/NavigationHistory` 将查询快照、选区和滚动锚点保存在同一条记录中。`Core/AppState+Navigation` 处理跳转，`Core/SavedQuerySnapshot` 在结果就绪时恢复选区或比较成员 | `trove-core` 的 `query.rs` 提供结果顺序，`library/selection.rs` 读取成员 | `--workspace`、`repetitive_ux`（`s4_search`） |
| 查询取消与零结果恢复 | `Core/QueryLifecycle` 管理窗口内的查询代次、布局、比较和历史提交任务。`Core/AppState+QueryLayout`、`Core/AppState+SemanticSearch` 分别发布普通与语义查询结果。恢复入口在 `Views/ContentEmptyAndWelcomeViews` | 查询执行查 `trove-ffi` 的 `query_ffi.rs` | `--workspace`、`repetitive_ux`（`s4_search`） |
| 人物总览、核对与纠错 | `Core/PeopleWorkspace` 管理选区和浏览位置。`Views/PeopleView`、`Views/PeopleInspector`、`Views/PeopleReviewView` 共用可见人物数据。`AI/FaceRecognitionEngine` 管理索引，`AI/FaceEditing` 处理编辑，`AI/FaceEditHistory` 记录已保存的修改与合并撤销 | `trove-core` 的 `overlays.rs` 更新素材与人物的映射 | `--workspace`、`--visual-matrix --surfaces people` |
| 人物组合、时间线与模型迁移 | `Views/PeopleSearchSheet` → `Core/PeopleQuery`。迁移候选匹配和人工确认分别查 `AI/FaceModelTransfer`、`Views/PeopleTransferSheet` | `trove-core` 的 `query.rs` 解析条件，`query/people.rs` 计算同框与日期分布 | `--workspace`、`cargo test --manifest-path trove-rs/Cargo.toml -p trove-core --lib people_` |
| 筛选与零结果建议 | `Views/FilterGlassBarView+Criteria` 处理菜单，`Core/SearchFilterModels` 描述条件，`Core/FilterScentAndMUSStore` 经 `Bridge/TroveLibraryHandle+Query` 探测结果 | `trove-conditions` 的 `filters.rs` 和 `trove-ffi` 的 `query_ffi.rs` | `v100_s2`（`color_ot`）、`repetitive_ux`（`s4_search`） |
| 固定收件箱和保存查询 | `Core/WorkspaceTasks`、`Core/OrderedItemIDs`、`Core/SavedQuerySnapshot`。视频、字体筛选分别由 `Core/VideoLensState` 和 `Core/FontLensState` 持有 | `trove-core/src/library/selection.rs` 校验版本与隐藏项。每页最多 4,096 项 | `--workspace`、`--repetitive-ux`、`--scale-500k-stress` |
| 后台活动与任务操作 | `Core/AppState+Activity` 合并窗口任务和 `AI/TroveBackgroundScheduler` 的任务并去重。`Views/SidebarStatusAndActivityViews` 的两种侧栏状态共用 `Views/ActivityTaskRow` | 任务聚合在原生端完成 | 调度与取消查 `p1`（`background_out_of_sight`）。在窗口收放侧栏，核对同一任务的进度、详情和可用操作 |
| 写入后的增量刷新 | `Core/AppState+WriteQueue`、`Bridge/FFIJSON`。已提交但刷新失败时只重读当前库，禁止再次提交 | `trove-store/src/read/delta.rs` 在同一读事务取齐数据，`trove-core/src/library/delta.rs` 发布新状态，`trove-write/src/response.rs` 统一错误字段 | `cargo test --manifest-path trove-rs/Cargo.toml -p trove-core -p trove-ffi --lib delta_` |
| 采集队列与素材链接 | `Core/TroveCanonicalURI`、`Core/TroveURLSchemeRouter`，扩展队列在 `extension/offline-queue.js` | HTTP 与原生调用共同使用 `committed_refresh_failed`，扩展和 Raycast 遇到它时停止补发 | `v100_s3`（`canonical_uri`）、`node --test tools/extension.test.mjs tools/raycast.test.mjs`，三端共用 `tools/fixtures/canonical-uri.json` |
| 智能文件夹 | `Views/SmartFolderEditorSheet`、`Core/SmartFolderModels`。从当前筛选保存时查 `Core/AppState+WriteQueue` 与 `Bridge/FFIJSON` | `trove-conditions` 的 `filters/search.rs`、`schema.rs` | `actions`（`smartfolder`）、`v100_s2`（`color_ot`）、`--workspace` |
| 批量改名 | `Views/BatchRenameSheet` → `Core/AppState+BatchOps` → `Bridge/TroveLibraryHandle+Actions` | `trove-write` 的 `actions/preview.rs`、`actions/dispatch.rs` | `actions`（`rename_preview`）、`--workspace` |
| 主墙布局与缩放 | `Render/MetalWallHostView`、`Core/AppState+QueryLayout`、`Bridge/TroveLibraryHandle+Layout` | `trove-ffi` 和 `trove-core` 的 `layout.rs` | `--zoom-branch-audit`、`--workspace` |
| 多选拖放与批量归档 | `Render/MetalWallHostView+Interaction` 区分点按与拖动。`Views/AssetBatchDrag` 将照片墙、列表、声波条带和暂存架的大选区合并为一份有序 ID 清单。`Views/AssetDrop` 校验完整性，归档经 `Core/AppState+WriteQueue` 一次提交 | `trove-write` 的 `store_ops/edits.rs` 处理文件夹归属 | `repetitive_ux`（`s9_multi_item_drag`、`s10_large_drag`） |
| 灯箱与审片 | 灯箱导航、缩略图和舞台路由查 `Views/LightboxOverlayView`、`Views/LightboxFilmstrip`、`Views/Stages/InspectionStageRegistry`。对比和集中审视分别在 `Views/CompareSurveyView` 与 `Views/SurveyOverlayView`，共用 `Core/ReviewSession` | 素材分类查 `trove-types` 的 `taxonomy.rs`，查询顺序查 `trove-core` 的 `query.rs` | `--workspace`、`media`、`repetitive_ux`（`s2_lightbox`） |
| 画板与 PNG/PDF 渲染 | `Views/MoodboardCanvasView`、`Core/MoodboardConnectorStore`、`Bridge/TroveLibraryHandle+Graph`、`Core/MoodboardCanvasExporter` | 画板关系查 `trove-store` 的 `tx/graph.rs` | `p1`（`floating_moodboard`）、`p4_text_web_archive`（`page_excerpt`）、`--workspace` |
| 文件导出预检与重试 | `Views/ExportSheet` 和 `Core/DeliveryManifest` 共用 `Bridge/TroveLibraryHandle+ExportPlan`。执行查 `Core/BackgroundExportController`、`Core/AppState+ApplePhotos` 和 `Bridge/TroveLibraryHandle+Actions` | `trove-write` 的 `export/planning.rs` 负责命名和冲突检查，`export.rs` 负责执行 | `--workspace`、`cargo test --manifest-path trove-rs/Cargo.toml -p trove-write --lib export::tests` |
| 语义索引覆盖率与补齐 | `Views/SemanticScopeView` → `Core/SemanticScope`。候选批次查 `AI/SemanticIndexPlan`，编码与持久化分别查 `AI/SemanticMediaEncoding` 和 `AI/SemanticIndexStorage` | `trove-core` 的 `library/selection.rs` 按页返回允许分析的素材 | `--workspace`、`cargo test --manifest-path trove-rs/Cargo.toml -p trove-core --lib semantic_selection` |
| 匹配依据与视觉配方 | `Core/SemanticScope` 的 `resultEvidence` 解释检查器当前项。`Core/VisualRecipeSessionStore` 和 `Views/VisualRecipePresets` 管理配方与预设 | `trove-core` 的 `query/explanation.rs` 返回关键词命中字段 | `--workspace`、`repetitive_ux`（`s5_inspector`） |
| 向量与混合搜索 | `Core/AppState+SemanticSearch` 协调检索。`AI/SemanticSearchEngine`、`AI/SemanticRanking` 和 `Bridge/TroveVecIndexHandle` 处理向量查询和评分 | `trove-ffi` 的 `vec_ffi.rs` 和 `trove-core` 的 `vec_index.rs`、`vec_fusion.rs` | `v100_s2`（`vec_index`） |

智能中心的模型和设置页分别在 `Views/AIStudioModelsTab`、`Views/AIStudioSettingsTab`。检查器中的智能选片与模型描述查 `Views/InspectorAISections`，标签补全查 `Views/InspectorTagAutocompleteInput`，匹配依据行查 `Views/SemanticScopeView` 的 `SemanticEvidenceRow`。

素材导出的 macOS ImageIO 处理、WebP 编码和设计令牌导出分别在 `trove-write/src/export/` 下的 `macos_imageio_export.rs`、`webp.rs` 和 `dtcg.rs`。查询、向量、原位库和导出的 Rust 单元测试分别在 `query/tests.rs`、`vec_index/tests.rs`、`inplace/tests.rs`、`export/tests.rs`。

### 4.1 TroveMac Native Swift 层（`native/TroveMac/`，生产 ~280k LOC；Verify 探针 ~25k LOC）

| 目录 / 目标 | 规模量级 | 职责与核心文件 |
| --- | :---: | --- |
| `Sources/TroveNative/App/` | ~1.6k LOC | `MainApp.swift`：`#if !TROVE_VERIFY @main`（早截获 `--mcp`）、哨兵启动检查与 `TroveAppDelegate`（多窗、菜单栏、`NSServices`、CoreSpotlight、AppleScript、外部编辑监听、Boss Key） |
| `Sources/TroveNative/Bridge/` | ~5k LOC | `TroveFFIHandles.swift` 管理库句柄、错误与素材访问，`FFIJSON.swift` 负责共享编解码。工作流和图谱的类型化传输统一在 `TroveLibraryHandle+WorkflowTransport.swift`。`TroveLibraryHandle` 的 `+Query`、`+Actions`、`+Sync`、`+Workflow`、`+Graph` 扩展分别封装查询、写入、同步、工作流和图谱。`+Layout` 负责 ABI 信息、V4_ex 与卡片批量元数据，`TroveLayoutHandle.swift` 管理布局结果，`TroveVecIndexHandle.swift` 负责向量通道，`TroveIngestBridge.swift` 负责采集。 |
| `Sources/TroveNative/Core/` | ~65k LOC | `AppState.swift` + 解耦子 Store（`SearchDSLStore`、`CloudSyncStore`、`SheetRouterStore`、`ToastHudStore`）、`AtlasCanvasStore`、`VisualTrailsStore`、`AudioMIREngine`、`C2PACryptoVerifier`、`LaunchSentinel`、`LegacyDefaultsMigrator`、`DemoLibraryGenerator`、`TroveHaptics`、`AppleScriptBridge`、`TroveAppIntents`、`DragPromiseProvider`、`TroveCanonicalURI`（素材链接和锚点）、`TroveURLSchemeRouter`（含 `x-callback-url`）、`TroveUpdateChecker`（双公钥更新验签）、`TroveLaunchAtLoginManager`、`TroveAssetPackHandler`、`TroveCLIInstaller`、`CoreSpotlightIndexer`、`SystemServicesProvider`、`ExternalEditWatcher`、`AssetTaxonomy`（首次访问通过 `workflow_get("taxonomy")` 读取 Rust 的格式、资产域和预览分组，不依赖已打开的库）、`WorkspaceLens`、`PrivacyVaultController`、`ICloud*`、`TrovePaths` 等 |
| `Sources/TroveNative/Photos/` | ~2.6k LOC | `ApplePhotosBridge.swift`、`ApplePhotosSyncCoordinator.swift`（`PHPersistentChangeToken` 零拷贝增量同步）、`ApplePhotosURI.swift` |
| `Sources/TroveNative/AI/` | ~24k LOC | `VLMCopilotEngine.swift`（动态 Rust JSON Schema 转译）、`MediaTranscriptionManager.swift`、`SemanticSearchEngine.swift`（`VecIndex v2` + 二进制通道）、`FaceRecognitionEngine.swift`、`SmartCullingEngine.swift`、`VisionIntelligence.swift`（显著性 `focal_x`/`focal_y`）、`AudioIntelligence.swift`、`LocalVLMHub.swift`、`AIModelManager.swift`、`TroveBackgroundScheduler.swift` 等 |
| `Sources/TroveNative/Render/` | ~42k LOC | `MetalAtlasHostView.swift`、`MetalScopeEngine.swift`、`ColorSyncSoftProofEngine.swift`、`Woff2FontDecoder.swift`、`MetalWallHostView+Accessibility.swift`、`VaultCacheGate.swift`、`MetalWallHostView*.swift`（V4_ex + `⌥` X-Ray）、`MetalMediaStage*.swift`（HDR 分片 + 软打样 + `CIEDE2000` + 光学探针）、`MatroskaWebMDecoder.swift`、`Lightbox3DSceneLoader.swift`、`PersonAvatarCache.swift`、`GlbModelLoader.swift`、`TroveMetalCapabilities.swift`（非 Apple GPU BC7 回退）、`L0AstcAtlasStore.swift`、`L1PageArrayPool.swift`、`SVGSanitizer.swift` 等 |
| `Sources/TroveNative/Views/`（顶层） | ~100k LOC | **0 `AnyView`**：6 槽顶栏 `ContentView.swift`、5 组侧栏 `SidebarView.swift`、原生分组 `TroveSettingsView.swift`、`AgentProposalDiffSheet.swift`、`LaunchRecoveryCapsuleView.swift`、`MacroTerrainScrollbarView.swift`、`VisualTrailsDrawerView.swift`、`FirstRunOnboardingSheet.swift`（单窗无碰撞 + 演示库）、`DSLAssistPopoverView.swift`（分布微柱 + MUS 松弛建议）、`MoodboardCanvasView.swift`（共享 Metal 图集 + `⌥1..9` 地标）、`QuickJumpOverlay.swift`、`ShortcutCheatSheetOverlay.swift`、`ShelfTrayView.swift`、`LightboxOverlayView.swift`、`CompareSurveyView.swift` 等 |
| `Sources/TroveNative/Views/Stages/` | ~38k LOC | 路由 **14** `InspectionStageKind` + `CompareModalityStagesView.swift`（双 LUT 修正着色器 + P3/BT.2390 / 音频 A-B + Camelot / 双字体 / 双 3D + `StageVaultFilter`）、`MotionVideoStageView.swift`、`Spatial3DMaterialStageView.swift`、`LUTGradeStageView.swift`、`AudioStudioStageView.swift`、`FontFamilyStageView.swift` 等 |
| `Resources/` | 双语 JSON、模板与词典 | `Strings/*.json` 按功能分组。导航与活动、人物工作流、语义范围分别查 `navigation_activity.json`、`people_workflow.json`、`semantic_scope.json`。`tools/build_l10n.py` 编译至 `.build/lproj/{en,zh-Hans}.lproj/Localizable.strings`。另有 `Info.plist.template` 和 AppleScript 词典 `Trove.sdef` |
| `Sources/CTroveFFI/` | 3 文件 | `include/trove_ffi.h`（78/78 函数）、`include/module.modulemap`、`shim.c` |
| `MicroTests/` | 轻量单测 | 纯 CLT `swiftc` 毫秒级解耦微单测套件（由 `tools/swift_micro_test.sh` 驱动，零 Xcode / XCTest 依赖） |
| `Verify/`（**仅 `-DTROVE_VERIFY`**） | ~25k LOC | 统一 `E2EProbeUtil.runCase` + `VerifyLoopbackHTTPServer`，覆盖 **21+ 套件 E2E**（含 `V100Stage{1,2,3}Probe.swift`、`V100Stage4HardeningProbe.swift`、`ZoomBranchAuditProbe.swift`、`VisualMatrixProbe.swift`）、500k 压测、Day-0 UI 与 `--mcp`（0 符号进生产包） |

### 4.2 Rust Workspace（`trove-rs/crates/`，**11** Crates · ~220k LOC · 360+ 测试；另含 `trove-rs/fuzz/` 4 libFuzzer target）

> Release 编译策略（`trove-rs/Cargo.toml`）：全仓默认 `opt-level = "z"`, `lto = "fat"`, `codegen-units = 1`, `strip = "symbols"`, `panic = "unwind"`；热路径 Crate（**`trove-types`、`trove-conditions`、`trove-core`**）覆盖为 **`opt-level = "s"`**。

| Crate | 规模量级 | 核心模块与职责 |
| --- | :---: | --- |
| **`trove-types`** (`opt-level="s"`) | ~2.7k LOC | `lib.rs`, `taxonomy.rs`：9 变体 8 域 × 4 载体 × 64b `Traits` + 64b `TraitsExt`、`KNOWN_EXT_TABLE`（编码 0 保留，格式数量由运行时清单给出）、`ext_to_mime`、可执行黑名单、OKLab |
| **`trove-conditions`** (`opt-level="s"`) | ~5.1k LOC | `lib.rs`, `spec.rs`, `validate.rs`, `eval.rs`, **`schema.rs`**（条件属性的动态 JSON Schema）, `filters.rs` 与 `filters/search.rs`（筛选、零结果建议与智能文件夹）、**`mus.rs`**（`< 1 ms` 最小不可满足核约束松弛） |
| **`trove-core`** (`opt-level="s"`) | ~51k LOC | `record.rs`（`424 B` 冻结）、`library`（`u32` 紧凑旁表）、`layout.rs`（V4 / `V4_ex` + 256 桶地形）、**`vec_rabitq.rs`**、**`vec_dpp.rs`**、**`vec_cluster.rs`**、**`color_ot.rs`**（Sliced-W2 配色 OT）、`vec_fusion.rs`（候选排名融合）、`vec_index.rs`（`VecIndex v2` + WAL 自愈）、`meta_probe/c2pa.rs`（四态像素硬绑定验签）+ 14 探测模块、`query.rs`（FTS5 `bm25()` + BM25F + DSL v3 + 双语相对日期 + 条件字段）、`dup.rs`、`imageio.rs`、`net_guard.rs`、`tests/v100_fuzz_corpus_and_invariants.rs` 等 |
| **`trove-store`** | ~50k LOC | `schema.rs`（Schema v4 `STRICT` + 6 新表 + 放宽枚举 + `min_reader_schema` 前向只读）、**`tx/{mod,assets,taxonomy,workflow,graph,sync}.rs`**（图谱/轨迹/反链/存证/格式老化/墓碑/HLC Base32）、`revisions.rs`（APFS CoW HLC 版本链）、**`xmp.rs`**（XMP 2.0/3.0 双向无损读写）、`lib.rs` 及核心子模块、`read.rs`、`read/delta.rs`、`catalog_read.rs`、`text_search.rs`、`undo.rs`（`fs_state='pending'` 崩溃幂等回滚）、`inplace.rs`、`compound.rs`、`compound_reconcile.rs`、`conflict_merge.rs`、`aux_db.rs`、`apple_photos.rs`、`tests/` 集成测试 |
| **`trove-write`** | ~23k LOC | `store_ops.rs`（共享写锁和库检查）、`store_ops/`（素材、标签、目录、导入、改名、回收站、去重与维护等领域操作）、`compound_ops.rs`、`virtual_ops.rs`、`archive_ops.rs`、**`export.rs`**（Export 2.0 16-bit HDR / 动图 + W3C DTCG `.tokens.json`）、`actions/{mod,catalog,preview,dispatch}.rs`（领域动作、批量重命名模板和预览）、`guard.rs`、`atomic.rs`、`journal.rs`、`files.rs`、`tests/v100_crash_and_lock_stress.rs` 等 |
| **`trove-migrate`** | ~23k LOC | **`bagit.rs`**（RFC 8493 BagIt 逃生舱 + PREMIS 3.0 + 离线 HTML + `verify_bagit_package`）、**`mount.rs`**（APFS `clonefile` 零占盘项目投影 + 清单）、**`cli`**（统一 21 子命令 CLI 1.0 + NDJSON + 退出码 `0..5`）、`bin/trove.rs`、`zip_io.rs`、`trovepack.rs`、`eaglepack.rs`、`convert.rs`、`clone_fs.rs`、`state_migrate.rs`、`tests/` 集成测试 |
| **`trove-ingest`** | ~14k LOC | **`uds_bus.rs`**（`0o600` + `LOCAL_PEERCRED` `trove-bus.sock` + NDJSON 事件流）、`http_loopback.rs`（6 位 PIN 配对 + `/api/v1/similar` + 采集与语义桥接）、`rules.rs`（21 站 SSoT 与扩展 1:1 对齐）、`batch_import.rs`、`watch.rs`、`collect.rs`、`ssrf.rs` |
| **`trove-ffi`** | ~19k LOC | `ffi_util.rs`、`lib.rs`（`#75 trove_abi_info` + `#74 card_meta_slab`）、`layout.rs`（`#76 V4_ex`）、`vec_ffi.rs`（`#77` 二进制通道）、`store_ffi`（`#78 trove_cli_run` + v4 控制面）、`ingest_ffi.rs`（UDS/PIN 桥接）、`query_ffi.rs`、`write_ffi.rs`、`ai_ffi.rs`、`mcp_ffi.rs`、`tokenizer.rs`、`contract/ffi_dto_contracts_v1.json`、`tests/{contract_golden,ffi_e2e}.rs` |
| **`trove-server`** | ~5.9k LOC | `main.rs`（**76** 路由 HTTP v2）、`handlers.rs`（64 KiB `FileRangeStream` + Vault/`NO_MCP` 隔离）、`state.rs`、`mime.rs` |
| **`trove-mcp`** | ~25k LOC | **`mcp3.rs`**（MCP 3.0 `2025-06-18`、真取消、SSE Hub、异步 `progressToken`、v1.0 全部工具）、**`ocap.rs`**（HMAC-SHA256 单调衰减能力令牌）、**`sandbox.rs`**（库外 `agent-sandbox` `propose_only` 提案与租约）、`schema.rs`（**33 RO / 84 RW** + `--toolset`）、`resources.rs`（5 静态 + 11 模板 + 3 Prompts + `completion/complete`）、`roots.rs`、`contact_sheet.rs`（DPP 16 图选优）、`privacy.rs`、`tools_read.rs`、`tools_write.rs`、`http_transport.rs`（每会话独立状态）、`cli.rs`、`semantic*.rs`、`thumb.rs`、`tests/mcp_e2e.rs` |
| **`trove-bench`** | ~1.1k LOC | `main.rs`：`--format eagle|trovelib|inplace`、`--realistic`、20k–500k 与 RSS 采集 |

---

## 5. `Verify/` 端到端与 500k 探针矩阵（仅 `-DTROVE_VERIFY`，~25k LOC）

| 入口 / 套件 | 实现文件 | 核心验证内容 |
| --- | --- | --- |
| `--mcp`（原地 MCP 3.0 stdio） | `main.swift` | 早期截获 `--mcp` 调用 `trove_mcp_run_stdio`，与生产包 `--mcp` 共用引擎 |
| `--e2e-suite --suite all\|core\|fast\|assets\|<name>` | `VerifyHooks.swift` 驱动全领域探针：既有 17 套件（`storage`、`import`、`clipboard`、`ingest`、`watch`、`p01`、`actions`、`media`、`v08`、`p1`、`icloud`、`v09_base`、`p1_visual_font`、`p2_motion_audio`、`p3_spatial_tools`、`p4_text_web_archive`、`v095`）+ **v1.0.0 回归**：**`v100_s1`**（`V100Stage1Probe.swift`：全舞台 Metal PSO 非空、Schema v4 与前向只读、C-ABI `#75..#77`、外部编辑 `pre_edit` + SHA-256 刷新、C2PA 篡改壳检出、CLI 私密零泄漏）、**`v100_s2`**（`V100Stage2Probe.swift`：`VecIndex v2` RaBitQ/DPP/私密隔离、配色 OT 与 MUS、图谱/轨迹/反链/格式老化、BagIt 往返验真、Metal 图集与示波 VRAM 预算、音频 MIR/WOFF2/C2PA 密码学验签）、**`v100_s3`**（`V100Stage3Probe.swift`：UDS 总线与 6 位 PIN 配对、OCap 提案审批与 `⌘Z` 撤销、CLI 1.0 `resolve`/`refs`/`mount` 与隐私、XMP 3.0 与 DTCG 导出、24 项演示库与 Canonical URI、`.sdef`/触觉/Raycast 零 `sqlite3`）、**`v100_s4`**（`V100Stage4HardeningProbe.swift`：Matroska/WebM EBML、GLB/glTF、SVGSanitizer、Woff2FontDecoder 与 C2PACryptoVerifier 畸形/压缩炸弹/越界语料抗压）+ **`v100_zoom`**（`ZoomBranchAuditProbe.swift`：真实 Metal 缩放分支与 6 场景防闪烁校验） | 分组别名：**`all`**（全套件）、**`core`**（`storage,actions,v09_base,icloud`）、**`fast`**、**`assets`**；支持 `--case <substr>` 与 `--scenario <ids>` 精确筛选 |
| `--visual-matrix [--out DIR]` | `VisualMatrixProbe.swift` | 浅色与深色原生界面矩阵，覆盖主墙、顶栏搜索居中、侧栏与检查器、设置、视图与排布、右键菜单契约及人物总览、核对与人脸选择。视图与排布使用实际弹出框，核对四个分页、四种布局及网格适应控件的显示范围。 |
| `--workspace [--out DIR]` | `WorkspaceProbe.swift`、`VisualMatrixProbe.swift` | 隔离样本覆盖工作区与画布、导航、语义范围、人物、审片、整理、交付、维护、缩略图与剪辑。指定输出目录时，另渲染不同宽度的工作栏、快速跳转、筛选、侧栏、单选和多选检查器等。语言可用 `-trove.l10n.languagePreference zh-Hans` 或 `en` 切换。 |
| `--repetitive-ux [--out PATH]` | `RepetitiveUXProbe.swift` | 连续操作覆盖收件箱、灯箱、快速跳转、搜索往返、检查器编辑、快捷键、跨文件夹暂存和撤销重做。单项可用 `--e2e-suite --suite repetitive_ux --case s4_search` 等方式运行。 |
| `--scale-500k-stress [--items 500000] [--out PATH]` | `Scale500kStressProbe.swift` | 真实 500,000 条 Schema v4 `.trovelib` 混排压测：V4_ex `f64` 精度与地形、`count_only_ms`、O(Δ) `rebindDelta`、`captions_slab`、`card_meta_slab`、50k × 768 维 `VecIndex v2`、分页 GPU 显存与 120 Hz 离屏渲染 |
| `--live-ui-test --day0` / `<lib>` | `LiveUITest.swift` | 无库启动验证欢迎页、库管理器和空闲通知。指定素材库时检查实际窗口的侧栏宽度、搜索框位置、筛选栏与画布位移，分别记录收放侧栏和检查器的帧间隔、滚动及缩放表现。打开视图与排布，切换各页并核对选中项和控件边界，另捕获快速跳转浮层。 |

`tools/verify_workflows.sh` 运行双语工作区与整套 E2E，`tools/report_workflows.py` 汇总为临时报告目录内的 `summary.json`。`--profile` 增加三轮 `WorkRecordScaleProbe` 和 50 万条离屏测试。`--workspace-cycles=N` 使用生成的 PNG 创建独立资源库并驱动真实窗口，采集顶部和深层位置、帧时间、缩略图空白率与物理内存。探针只编入验证目标。复现命令和测量边界见[性能基准](benchmark.md)。

`--workspace` 中，`NavigationProbe.swift` 检查选区恢复、查询重放和过期结果，`SemanticScopeProbe.swift` 检查索引覆盖率、失败项重试计划、配方与匹配依据。`PeopleProbe.swift` 调用 `PeopleWorkflowProbe.swift` 验证纠错、组合查询和跨模型候选匹配。`DeliveryProbe.swift` 调用 `ExportPlanningProbe.swift` 对照非连续序号的预期文件名与实际输出，并检查路径冲突。

---

## 6. 数据安全底线与库外 `STATE_DIR` 完整布局

| 子目录 / 文件（默认 `~/Library/Application Support/Trove/`，支持 `TROVE_STATE_DIR` 覆盖） | 产生方 | 用途与备份策略 |
| --- | --- | --- |
| `inplace/<library_id>/catalog.sqlite`、`inplace/<library_id>/state_attachments/`、`inplace_registry.json` | Rust (`trove-store`) | In-Place 原位模式权威 SQLite 目录、冲突扫描唯一边界、库外附件与重连注册表（零污染用户目录；保留 Time Machine） |
| `backups/` & `backups/conflict-archive/` | Rust (`trove-store`) | Schema 升级前强制 `VACUUM INTO` 热备与云同步冲突化解归档（保留备份） |
| `snapshots/<library_id>/` | Rust (`trove-write`) | 按需热快照及恢复前自动回退热备（保留备份） |
| `cap-keys.json`（`0o600`） | Rust (`trove-mcp/ocap`) | HMAC-SHA256 能力令牌签名密钥与吊销清单（严禁入库；保留备份） |
| `agent-sandbox/<library_id>.sqlite` | Rust (`trove-mcp/sandbox`) | MCP 3.0 `propose_only` AI 代理提案队列与软租约沙盒（库外隔离，绝不触发 iCloud 重传；自动排除 Time Machine） |
| `trove-bus.sock`（`0o600`） | Rust (`trove-ingest/uds_bus`) | 本机同 UID 校验 Unix 域套接字总线与 NDJSON 实时事件流（自动排除 Time Machine） |
| `locks/<library_id>.lock` | Native / Rust (`trove-write`) | 库级跨进程排他 `flock` 写锁（自动排除 Time Machine） |
| `phash/<library_id>.sqlite` & `watch-state/ledger.sqlite` | Rust (`trove-store/src/aux_db.rs`) | SQLite 有界 LRU 64-bit dHash 感知哈希缓存与 Watch 文件夹去重账本 |
| `thumbcache/{native,slow,waveforms,artboards}/` | Native (`Render/` / `Core/`) | 分页 L0 `mmap` 图集（Apple Silicon ASTC 8×8 `TL04`/`TI04`；非 Apple GPU 自动回退 BC7 Mode 6 `TLB4`/`TIB4`）、慢路径缩略图 LRU（512 MiB 上限）、声波峰值与画板缩略图（自动排除 Time Machine） |
| `models/<packId>/`、`runtimes/`、`semantic/<libKey>/{,keyframes/}`、`facecache/<libKey>/vec/`、`vision/<libKey>/` | Native (`AI/`) / Rust (`trove-core`) | CoreML 模型、外置多媒体运行时与主图/关键帧/人脸三路分区纯 Rust `mmap VecIndex v2`（自动排除 Time Machine） |
| `spotlight/<libraryKey>.json` | Native (`CoreSpotlightIndexer`) | CoreSpotlight 增量 FNV-1a 内容指纹状态（Private Vault 零记录；自动排除 Time Machine） |
| `workspaces/<library_id>/` | Rust `work_records` 与 Native `WorkspaceStorage`、`VisualRecipeSessionStore` | `records.sqlite` 保存项目、名单、查询、审片、交付和任务回执。低频设置使用 `layout.json`、`visual-recipes.json`。迁移后保留原 `lists.json`、`queries.json`、`review.json` 和 `history/`。窗口导航历史仅驻留内存 |
| `tmp/launch_sentinel`、`tmp/conflict-stage/`、`logs/` | Native (`LaunchSentinel` / `TroveDiagnostics`) | 60 秒连崩哨兵文件、`NSFileVersion` 冲突暂存与脱敏诊断日志（自动排除 Time Machine） |
| `video-resume/positions.json`、`vault-folders/<library_key>.json`、`moodboard_excerpts/`、`shelf-state/`、`sidebar-state/`、`video-bookmarks/` | Native (`Core/` / `Views/`) | 视频 2k LRU 续播、`EagleLegacy` 专用私密文件夹库外映射与工作区持久状态（保留备份） |
| `extension/`、`watch-rules/`、`ingest-config.json`、`ingest-token.txt`、`ingest-runtime.json`（`0o600`）、`collect-rules.json` | Rust (`trove-ingest`) / Native | 扩展 v5 自动解压目录、按库隔离 Watch 规则、采集与语义桥接发现与 21 站原图规则 |
| `m2-journal/`、`libindex/`、`v7_meta/`、`ocr/`、`library_registry.json`、`library.txt`、`recent-libraries.json` | Native / Rust / Legacy | Legacy 撤销日志、`.rcache` 缓存（`libindex/` 自动排除 Time Machine）、Eagle 兼容状态与库历史 |
