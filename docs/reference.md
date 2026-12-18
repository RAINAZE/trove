# Trove 接口、契约与使用参考

本文档记录 Trove **`v1.0.0`** 跨栈**外部契约、78/78 内部 C-ABI v1、方案 C 共享 `libtrove_ffi.dylib`、Rust Actions、双通道本地总线（UDS `trove-bus.sock` + Loopback HTTP 6 位 PIN 配对）与 `trove-server` v2（76 路由）、MCP 3.0（`2025-06-18` · 33 只读 / 84 全量工具 + OCap `propose_only` 沙盒）、Canonical Asset URI 与 `x-callback-url`、`Trove.sdef` AppleScript 与 `AppIntents`、查询 DSL v3 与条件属性（含动态 JSON Schema 与 MUS 松弛）、CLI 1.0（21 子命令含 `resolve`/`events`/`refs`/`mount`/`completions`/`export --format bagit|dtcg`）以及完整快捷键速查**。容器格式详见 **[`.trovelib` 开放格式规范 v1](specs/trovelib-format-v1.md)**。所有动态清单均以代码文件或运行期自省接口为唯一真源。

---

## 1. 代码单一事实源与运行期自省入口

| 契约类型 | 代码唯一真源 | 运行期 / CLI 自省方式 |
| --- | --- | --- |
| **版本号与 `SERVER_ID`** | `trove-rs/Cargo.toml`（主源 `1.0.0`）& `src/eagle_version.py` | `python3 -X utf8 tools/sync_version.py --check`（共 **7** 处目标同步） |
| **正交三维全资产分类（184 扩展名）** | `trove-rs/crates/trove-types/src/{taxonomy,lib}.rs` ↔ `Core/{AssetTaxonomy,LibraryModels}.swift` | `summary_json["extTable"]` / `workflow_get_json("taxonomy")` |
| **内部 C-ABI v1（78/78 函数）** | `trove-rs/crates/trove-ffi/include/trove_ffi.h` | `trove_abi_info()` 启动握手；字节级同步至 `Sources/CTroveFFI/include/trove_ffi.h` |
| **双通道本地总线（UDS + Loopback HTTP）** | `trove-rs/crates/trove-ingest/src/{uds_bus,http_loopback}.rs` | `STATE_DIR/trove-bus.sock`（`0o600`）& `GET http://127.0.0.1:8770/api/health` |
| **HTTP v2 路由（Rust 76 条）** | `trove-rs/crates/trove-server/src/main.rs` | `GET http://127.0.0.1:8770/api/capabilities` |
| **领域动作（Rust / Legacy）** | `trove-rs/crates/trove-write/src/actions/catalog.rs` ↔ `src/eagle_action_registry.py` | `GET /api/actions`、MCP `actions` 工具、`trove action --list` |
| **条件属性、动态 Schema 与 MUS** | `trove-rs/crates/trove-conditions/src/{spec,schema,mus}.rs` | `GET /api/conditions/fields` / `workflow_get_json("conditions_schema")` |
| **双语本地化（~6.8k + ~310 键 1:1）** | `native/TroveMac/Resources/Strings/*.json`（12 域模块，经 `tools/build_l10n.py` 编译至 `.build/lproj/{en,zh-Hans}.lproj/Localizable.strings`）& `extension/_locales/{en,zh_CN}/messages.json` | `python3 -X utf8 tools/build_l10n.py --check` 校验双语键 1:1 对齐与格式化占位符 |
| **扩展 v5（21 站）& Raycast（3 命令）** | `extension/sites/*.js` ↔ `trove-ingest/src/rules.rs` & `integrations/raycast/package.json` | `extension/` 零构建原生 JS 与 Raycast 轻量依赖 |
| **系统脚本与快捷指令** | `native/TroveMac/Resources/Trove.sdef` & `Core/{AppleScriptBridge,TroveAppIntents}.swift` | 脚本编辑器打开 `Trove.app` 词典 / Shortcuts 搜索 Trove 动作 |

---

## 2. 内部 C-ABI v1（78/78 槽位）与方案 C 共享内核

完整函数签名与内存所有权以 `trove-rs/crates/trove-ffi/include/trove_ffi.h` 为准；Swift 侧由 `native/TroveMac/Sources/TroveNative/Bridge/{TroveFFIHandles,TroveIngestBridge,TroveLayoutHandle}.swift` 封装。所有 C 入口均经 `ffi_guard` 隔离 `panic = "unwind"` 并在失败时写入线程局部 `trove_last_error_json`，返回 `char *` 须调用 `trove_string_free`。方案 C 下主程序与约 33 KiB 的纯 C 薄启动器 `Contents/MacOS/trove` 共享应用内签名的 `Contents/Frameworks/libtrove_ffi.dylib`。

| 功能分组 | 数量 | 核心导出符号与 v1.0.0 数据契约 |
| --- | :---: | --- |
| **库生命周期、覆盖层、写竞态与 ABI 握手** | 13 | `trove_lib_open` / `free` / `rev` / `cache_hit` / `item_count` / `is_writable` / `reload` / `summary_json` / `last_self_write_ms`、`set_ocr_json`、`replace_people_json`、`oklab_similar_json`、**`#75 trove_abi_info`**（启动核对版本/特性/结构体字节尺寸） |
| **`.trovelib` 生命周期、真 Redo 与异步迁移** | 9 | `create_managed_json`、`probe_json`、`trove_redo_json`、`history_state_json`、`checkpoint`、`trove_migrate_eagle_start`、`trove_migrate_{poll_json,cancel,free}` |
| **In-Place 原位与零槽位工作流控制面** | 4 | `trove_lib_open_inplace`、`reconcile_paths_json`、**`trove_lib_workflow_{get,mutate}_json`**（承载 Schema v4 图集连线/反链/轨迹/存证/格式老化雷达、`agent_proposals`、iCloud `sync_*`、网络卷自省与配置 `storage_mount_status` / `storage.set_net_profile` / `inplace.scan_network_changes`、Apple Photos 同步、APFS HLC `revision.{create,restore,delete}`、批量画质/VLM/转写/关键帧/AIGC 血缘/C2PA 详情、工作区预设、动态条件 Schema 与 MUS 松弛） |
| **内嵌采集、UDS 总线、Watch 与流式导入** | 15 | `trove_ingest_runtime_{create,free}`、`bind_library`、`http_{start,stop,set_token}`、`{status,collect}_json`、`set_semantic_bridge`、`trove_watch_{configure_json,scan_now}`、`trove_import_{start_json,cancel,status_json,job_free}` |
| **原地 MCP 3.0 与方案 C 薄 CLI 入口** | 2 | `trove_mcp_run_stdio`（MCP 3.0 原地入口）、**`#78 trove_cli_run`**（方案 C 33 KiB 纯 C 薄启动器直调） |
| **Gemma BPE 分词器** | 3 | `trove_gemma_tok_{load,encode,free}`（`TGEM2` `u32` 驻留符号表） |
| **查询与分面统计** | 7 | `trove_query_run_v2`（`__count_only__` 零分配快路径 + FTS5 `bm25()`/BM25F + 条件属性 + 双语相对日期）/ `free` / `total` / `total_bytes` / `item_idx` / `pos_for_item`、`facets_json` |
| **视图元与 V4 / V4_ex 批量布局** | 3 | `set_view_meta_json`、`trove_layout_compute_v4`（72 B `f64` Y）、**`#76 trove_layout_compute_v4_ex`**（一次返回矩形、无 TLS 分组节头 JSON 与 256 桶 `TroveTerrainBucketV4` 地形摘要） |
| **批量 ID、Delta、标题、#74 混合卡片 Slab 与诊断** | 12 | `all_item_ids_blob` / `id_blob_free`、`trove_item_{media_info,thumb_path,original_path,id,brief_json,detail_json}`、`delta_since_rev`、`captions_slab`、**`trove_items_card_meta_slab`**（bits `0..=10` 稀疏 RAM）、`trove_last_error_json` |
| **纯 Rust `mmap VecIndex v2` 与零拷贝二进制通道** | 5 | `trove_vec_{open,free,upsert_batch,search_scoped_rrf}`（RaBitQ/IVF/DPP/Leiden/配色 OT/配方检索）、**`#77 trove_vec_transfer_binary`**（`GET_F32_BATCH` 与 `SEARCH_SCOPED_BITMAP` 62.5 KiB 作用域位图） |
| **写事务、撤销与 领域动作** | 5 | `trove_item_update_json`、`trove_undo_json`、`trove_action_run_json`（直通 Rust Actions + `dry_run` + W3C DTCG）、`trove_reveal_item`、`trove_string_free` |

### 2.1 网络卷感知与零槽位存储控制面（`workflow_get` / `workflow_mutate`）

在严格锁定 `78/78` C-ABI 槽位与 `Schema v4` 不变的前提下，通过现有工作流入口暴露 SMB / NFS / AFP / WebDAV / macFUSE 卷识别、`.trovelib` 网络卷防损护栏与原位目录轮询：

- **`workflow_get("storage_mount_status")`**：返回 `{ mountKind: "local" | "network" | "cloud_sync" | "offline", isNetworkMount, fsType, volumeIdentity, mountPoint, serverDisplay, networkMountReadonly, netProfile: "auto" | "on" | "off", pollingFallback, pollIntervalSecs }`。`volumeIdentity`（`netvol:<fs_type>:<sha256_hex16>`）与 `serverDisplay` 均先剥离 `user[:pass]@` 凭据段，永不回传或落盘凭据；原位 `sync_status` DTO 保持字节级向后兼容。
- **`workflow_mutate("storage.set_net_profile", { "profile": "auto" | "on" | "off" })`**：持久化 `library_meta['net_profile']`；对 Managed `.trovelib` 设置 `on` 会立即切入只读保护态（`networkMountReadonly = true` + `PRAGMA query_only = ON`），真实网络卷上的 `.trovelib` 始终强制只读（`create_managed_with_options` 拒建，`open_managed` 跳过迁移并以只读/回退 `?immutable=1` 打开）。
- **`workflow_mutate("inplace.scan_network_changes", {})`**（位于写守卫前只读免检分支）：扫描原位根目录子目录 `mtime` 并与库外 `STATE_DIR/inplace/<library_id>/net_dir_mtimes.json` 对比（原位目录零写入），返回 `{ changedPaths, fullScan, scannedDirs, offline }` 供上层按需触发增量对账。

---

## 3. 双通道本地总线（UDS + Loopback HTTP）与 `trove-server` v2

### 3.1 本地 Unix 域套接字总线（`STATE_DIR/trove-bus.sock`）

本机同用户进程（`trove` CLI、Raycast、MCP、DCC 脚本）优先直连 `STATE_DIR/trove-bus.sock`：

- **安全模型**：严格 POSIX `0o600` 权限；每个连接强制执行 macOS `LOCAL_PEERCRED`（附带 `LOCAL_PEERPID`）同有效 UID 校验，天然免疫浏览器跨站请求与 DNS 重绑定；上限 32 并发连接与 32 实时订阅者；单行载荷上限 1 MiB；全接口强制过滤 Private Vault 与 `NO_MCP`。
- **NDJSON 请求指令（单行 JSON 请求 → 单行或多行 JSON 响应）**：
  - `ping` / `health` / `library` / `tags`：毫秒级状态与当前库摘要查询；
  - `semantic_search` / `similar`：本地 ANE 语义检索与向量/配色相似检索；
  - `pair_issue` / `pair_revoke`：为浏览器扩展签发或吊销 6 位 PIN 配对码；
  - `publish` / `events` / `subscribe`：基于 512 条有界环缓冲（`UdsEventBus`）的实时事件广播与增量订阅（`schemaVersion=1`，支持 `since` 序号或 `rev` 过滤及 `follow: true` 长流）。

### 3.2 内嵌 Loopback HTTP 服务（`127.0.0.1:8770..=8779`）与 6 位 PIN 配对

服务于 Chromium MV3 扩展 v5（21 站），固定 8 线程工作池、零 CORS、`Host` 白名单、`OriginPolicy::LOOPBACK_WITH_EXTENSIONS` 与常量时间 `X-Trove-Token`：

| 端点 | 认证 | 说明与契约 |
| --- | :---: | --- |
| `GET /api/health` | 公开（按 Token 脱敏） | 返回引擎版本、能力表、配对状态与当前绑定库摘要 |
| `POST /api/pair/request`（别名 `/api/v1/pair/request`） | 同源扩展 / 本机 | 触发应用内生成 6 位一次性 PIN 配对码（TTL **120 秒**、上限 **5 次**尝试） |
| `GET /api/pair/status`（别名 `/api/v1/pair/status`） | 同源扩展 / 本机 | 查询当前 PIN 有效状态与剩余尝试次数 |
| `POST /api/pair/exchange`（别名 `/api/v1/pair/exchange`） | 6 位 PIN | 用 6 位 PIN 交换持久 `X-Trove-Token`，交换后一次性 PIN 立即失效 |
| `GET /api/library` · `/api/folders` · `/api/tags` | 需 Token | 返回当前库摘要、目录树与标签统计（过滤锁定私密空间） |
| `POST /api/collect` · `/api/collect/check` | 需 Token | URL 批量采集（21 站原图规则 + IP 钉扎防 SSRF）与预查重 |
| `POST /api/collect/upload` · `/api/collect/asset` | 需 Token | 二进制/滚屏长图/MSE 截帧/离线网页归档与轻量虚拟资产（含 W3C Web Annotation）入库 |
| `POST /api/ai/semantic-search` | 需 Token | 当前本地语义模型桥接（WeMM / SigLIP 2）（Rust 二次 `mcp_context=true` 隐私过滤） |
| `POST /api/v1/similar` | 需 Token | 采集前反向相似查重（按图像指纹/颜色/语义向量返回相近资产，零私密泄漏） |

### 3.3 独立 `trove-server` v2（76 路由）

注册 **76 条**路由，支持 `.trovelib` / In-Place（`--inplace`）/ `.library`，`/file/{id}` 走 64 KiB 恒定内存异步 `FileRangeStream`，`GET /api/events` 提供 SSE 推送，支持 `--token` 与只读 `--review-token`。

---

## 4. 领域动作、MCP 3.0 与 OCap 提案审批

### 4.1 领域动作注册表（Rust · `trove-write/src/actions/catalog.rs`）

- **核心与组织管理（18）**：`folder.{create,rename,delete,move,sort,set_order_by,set_privacy,list}`、`smartfolder.{create,update,delete}`、`tag.{set,rename,merge,delete,list}`、`taggroup.{create,update,delete}`
- **条目编辑与导入（6）**：`item.{update,batch_update}`、`import.{files,tree}`、`rename.{item,batch}`（In-Place 默认 `rename_disk=false`）
- **虚拟资产、复合包、关联与归档透视（12）**：`virtual.{create,update,materialize}`、`compound.{group,dissolve,set_primary,edit_members,reconcile}`、`asset.{set_traits,link}`、`archive.{list,extract_entry}`
- **回收站与真撤销/重做（7）**：`trash.{move,restore,remove_catalog,empty,list}`、`undo`、`redo`
- **查询、查重与导出（4）**：`condition.filter`、`dup.{find,merge}`（O(1) CAS SHA-256 + 64-bit dHash）、`export.transform`（支持 `original | jpeg | png(APNG) | webp | heic | heic10 | avif | heics | dtcg`；**`dtcg`** 按 W3C DTCG 规范导出色板、渐变、缓动曲线与排版为 `.tokens.json`）
- **维护、快照、XMP 3.0 与冲突化解（10）**：`missing.relink`、`snapshot.{create,list,restore}`、`library.{health_check,compact}`（`verify_sha256: true` 位腐体检覆盖主表与成员/版本子表）、`xmp.sync`（**XMP 3.0**：补齐 `xmpMM:DocumentID`/`DerivedFrom`、`xmpDM:markers`、`mwg-rs:Regions` 与 `iptcExt:DigitalSourceType` C2PA 双向映射，原子保留未知命名空间）、`conflict.{inspect,resolve}`

### 4.2 MCP 3.0（`2025-06-18`）与 OCap `propose_only` 沙盒

- **双传输与多会话隔离**：`Trove.app/Contents/MacOS/TroveNative --mcp` 或独立 `trove-mcp` / `trove mcp`，协商 `2025-06-18` / `2025-03-26` / `2024-11-05`；Streamable HTTP（`--http 127.0.0.1:<port>`）按 `Mcp-Session-Id` 为每个客户端维护完全独立的会话状态，多会话切库互不串库；支持真正可取消的 `CancellationRegistry`、SSE `resources/subscribe` 通知中心（上限 16 条活跃流）与异步 `progressToken`。
- **OCap 能力令牌与 `propose_only` 默认治理**：
  - 令牌格式 `trove_cap_v1.<payload>.<hmac_sha256>`，签名密钥与吊销列表存于库外 `STATE_DIR/cap-keys.json`（`0o600`）；
  - 严格单调衰减（`attenuate_claims`）：派生子令牌只能收窄 `libs`/`folders`/`ops`/`denyOps`/`allowedRoots`/`maxItemsPerTx`/`expMs` 与写权限等级（`read_only < propose_only < direct_write`），永不可提权；
  - 默认 `writeMode = "propose_only"`：代理全部写请求自动写入库外 `STATE_DIR/agent-sandbox/<library_id>.sqlite`，经主界面 `AgentProposalDiffSheet` 4×4 视觉对比板审批；批准后合为单条可 `⌘Z` 撤销的原子事务；若人类正编辑同批素材或持有软租约，代理自动退让；
  - 能力令牌永远无法绕过 `NO_MCP` 或 Private Vault（`EffectiveScope = Cap ∩ Visible`），且继续严格封堵 15 项受限管理动作。
- **`--toolset core|curate|full` 分级与 33 RO / 84 RW 工具矩阵**：
  - **`core`**（**13 RO / 18 RW**）：日常检索、切库、看图、联系表、提案查询与受控交付，最低上下文占用；
  - **`curate`**（**32 RO / 56 RW**）：增补配方检索、聚簇图谱、反链、血缘、视觉轨迹、提案与软租约、审片/情绪板/叠放/标签/撤销；
  - **`full`**（默认，**33 RO / 84 RW**）：
    - **只读与分析工具（33）**：在既有 23 项基础上新增 **`recipe_search`**（正交 QR 零空间 + 多模态配方 + DPP）、**`cluster_graph`**（SNN + 确定性加权 Leiden）、**`asset_refs`**（反链与局部摘录）、**`asset_lineage_graph`**（1..3 跳双向血缘）、**`trails_query`**（分支视觉轨迹）、**`proposal_list`**、**`proposal_get`**、**`lease_list`**、**`job_status`**、**`job_cancel`**；`item_contact_sheet` 默认启用 DPP 16 图代表选优，`item_get` 附带四态 C2PA、版本链与 `canonicalUri`；
    - **写与提案工具（+51）**：`item_update` + 34 个派生 Action + 7 个原生工作流工具 + 3 个宿主白名单工具（`export_to_root`、`import_from_root`、`collect_url`）+ **`export_bagit`**（导出 RFC 8493 BagIt 至白名单目录，默认排除私密空间）+ **`proposal_create`** / **`proposal_cancel`** + **`lease_acquire`** / **`lease_renew`** / **`lease_release`**。
- **Resources / Templates / Prompts**：
  - **5 项静态资源**：`trove://library/summary`、`trove://moodboards`、`trove://prompts`、**`trove://proposals`**、**`trove://trails`**；
  - **11 项 URI 模板**：`trove://item/{id}/{thumb,workflow_json,payload,members,transcript,text,bookmarks,c2pa,revisions,links,refs}`；
  - **3 项 Prompts**：`curate_review`、`aigc_audit`、`organize_inbox` + `completion/complete`。

---

## 5. Canonical Asset URI、`Trove.sdef`、`AppIntents` 与系统集成

- **Canonical Asset URI v1.0**：
  ```text
  trove://a/<library_id>/<asset_id>[?sha256=<hex16>&rev=<N>&t=<start[,end]>&xywh=<[percent:]x,y,w,h>&page=<P>]
  ```
  - **三层 CAS 自愈解析**：第 1 层按当前库 `<asset_id>` 命中；第 2 层经 `STATE_DIR` 注册表自动定位并打开 `<library_id>`；第 3 层若 ID 失效则按 `sha256` 前缀全库定位，并支持自动跳帧（`t`）、局部裁切高亮（`xywh`）与文档页码定位（`page`）。
- **其他 `trove://` 深度链接与 `x-callback-url`**：保留 `item`、`search`、`collect`、`clip`、`capture`、`scope`、`open`、`settings` 路由，并新增受控 **`trove://x-callback-url/<action>?...&x-success=<url>&x-error=<url>`**（严格校验 `x-success`/`x-error` 回调 scheme 白名单，防止开放重定向；私密资产 fail-closed 拦截）。
- **AppleScript 词典（`Resources/Trove.sdef` + `Core/AppleScriptBridge.swift`）**：
  - `Standard Suite` 暴露 `active library name/path/id`、`asset count`、`selected asset ids`、`selected canonical uris`、`privacy shield active` 与只读 `assets` 集合；
  - `Trove Suite` 提供 `asset` 只读对象（含 `canonical uri`、`sha256`、`file path`、`tags`、`rating`）与 6 条受控命令：**`search assets`**、**`query assets json`**、**`reveal asset`**、**`canonical uri`**、**`collect url`**、**`clip text`**，严格过滤 Private Vault 与 `NO_MCP`。
- **`AppIntents` 与全模态文件拖出**：`Core/TroveAppIntents.swift` 提供 macOS 15+ 快捷指令原生动作（搜索资产、按链接打开、快速采集）；`Core/DragPromiseProvider.swift` 通过 `NSFilePromiseProvider` 与 `NSUserActivity` 支持托管/原位/云端惰性物化/虚拟/Apple Photos 全模态向外部软件拖出。
- **4 条 `NSServices`、CoreSpotlight 与双公钥 Appcast v2**：`NSServices` 维持 4 条采集服务；CoreSpotlight 严格隔离 Private Vault；`TroveUpdateChecker` 支持双公钥反向验签与规范化 `trove-appcast-v2` 载荷防降级校验（`arm64` 走 `appcast.json`，Legacy Intel 走 `appcast-x86_64.json`）。

---

## 6. 查询 DSL v3、混合检索、动态 Schema 与 MUS

- **词法与语义统一混合检索**：词法路升级为真实 FTS5 `bm25()` 与纯 Rust BM25F，结合 `VecIndex v2`（RaBitQ 4-bit + IVF-1024 + DPP）与 128 维 Sliced-W2 配色比例最优传输；`sort == "__count_only__"` 保持 `< 0.02 ms` 零分配分布微柱计数。
- **动态 JSON Schema 与 `< 1 ms` MUS 松弛**：`trove-conditions/src/schema.rs` 由 Rust 中的 `PropDef` 动态生成严格 JSON Schema 约束本地 VLM 输出；组合条件命中为零时，`trove-conditions/src/mus.rs` 在 `< 1 ms` 内定位最小不可满足核并给出松弛阈值建议。
- **DSL v3 字段前缀与双语相对日期**：支持显式 `OR`、`(...)`、`-(...)`、双语相对日期（`今天`/`昨天`/`最近7天`/`last7d`）与完整条件属性（含 `aesthetic`、`sharp`、`blur`、`vlm:`、`style:`、`lighting:`、`mood:`、`revs`、`link:`、`c2pa:` 四态信任查询）。

### 6.1 本地语义与人物模型

从「智能中心 → 本地模型」选择下载或切换模型。应用包不附带权重。模型在本机的 `STATE_DIR/models/`，独立的 WeMM 推理程序在 `STATE_DIR/runtimes/wemm-v1/`，推理时无需网络。Apple 芯片版构建会在应用旁生成可选的 `Trove-Model-Setup` 文件夹。单独移动应用后，如需准备新模型，也请保留这个文件夹。

| 用途 | 模型与下载量 | 选择建议 |
| --- | --- | --- |
| 图文检索 | [WeMM-Embedding-4B](https://huggingface.co/tencent/WeMM-Embedding-4B-GGUF) 约 5.94 GB | 2560 维，适合复杂描述。安装推理程序后，16 GB 及以上内存的 Mac 优先推荐 |
| 图文检索 | [WeMM-Embedding-2B](https://huggingface.co/tencent/WeMM-Embedding-2B-GGUF) 约 3.18 GB | 2048 维，适合内存较小的 Mac |
| 图文检索 | SigLIP 2 Base | 768 维，无需额外准备，适合优先考虑建库速度和磁盘占用的用户 |
| 人物识别 | [AdaFace ViT Base KP-RPE WebFace4M](https://huggingface.co/minchul/cvlface_adaface_vit_base_kprpe_webface4m) 约 460 MB | 512 维，同时使用对齐图像与五点坐标。仅供获授权的用途，商业使用需另行确认许可 |
| 人物识别 | AuraFace | 默认推荐，可直接在应用中安装 |

WeMM 和 KP-RPE 需要 Apple 芯片和 macOS 15 及以上。点按「安装说明 → 显示准备工具」可在访达中定位脚本。

- WeMM 使用命令行开发工具和 CMake。运行 `Prepare-WeMM.command` 从固定版本的上游源码编译本地程序。回到应用点按「检查安装」，再选一个版本下载。两个版本使用各自的 Q4_K_M 语言权重及 F16 视觉权重。
- 升级 WeMM 推理程序时，暂停索引并退出 Trove，重新运行新版 `Prepare-WeMM.command`，再打开 Trove 继续补齐。使用同一模型时可复用现有权重和索引。
- 普通语义索引会在视频时长的 15%、45%、75% 处提取最多 3 帧。WeMM 在内存中缓存最近 16 个单帧输入的摘要与向量，遇到完全相同的帧时复用向量，计算平均值时仍计入每个采样点。
- WeMM 默认按最长边 768 像素分析。在「智能中心 → 画面语义搜图 → …」选择「快速补齐图片」，可为本次待分析图片和 RAW 使用最长边 384 像素的输入，原文件不变。小字和细小物体可能较难搜到。普通增量更新保留已建索引的精度。点按「更新并恢复标准精度」可重算快速索引并补齐新增内容，已有的标准精度结果继续复用。视频关键帧、三维多视图与人物识别不受此选项影响。
- KP-RPE 使用独立的 [uv](https://docs.astral.sh/uv/) 环境。请先核对 [AdaFace 许可](https://github.com/mk-minchul/AdaFace#license) 和训练数据条款。运行 `Prepare-AdaFace.command` 后确认下载，在本机转换为 Core ML。回到应用点按「检查安装」和「切换使用」。日常推理无需 Python。
- 新模型需要自己的索引。在智能中心建立语义索引或重新扫描人物。WeMM 两个版本与 SigLIP 2 的索引分别保存，KP-RPE 与旧人脸索引也分开。切换不会将旧向量、分组和姓名自动迁移到新模型。切回旧模型可以再次读取原有索引。索引和权重都保存在资源库外。

### 6.2 查看搜索依据、补齐索引和复用视觉配方

- 选中一条搜索结果，在检查器查看「匹配依据」。关键词检索可显示名称或文件名、标签、文件夹、备注、识别文字等匹配字段。混合检索还会显示参与该结果的画面语义、AI 描述或视频关键帧。单独的局部检索与配方检索分别标为「图片局部」和「视觉配方」。
- 先打开目标文件夹、按素材类型筛选，或选中一批素材。在「智能中心 → 画面语义搜图」展开「索引覆盖率」，选择「当前范围」或「仅所选」。语义查询按排序前符合当前范围和筛选条件的素材统计，已删除、禁止 AI 分析及私密空间中的素材不参与统计。文件变化后，已有索引可能需要更新。
- 「补齐当前范围」只处理待补齐的素材，保留其他范围的索引。点按「查看待补齐与失败项」可检查本次会话中的失败原因，逐项重试或重试全部未完成项。切换库或模型后重新检查覆盖率。
- 在视觉配方中添加正向和负向参考图、调整权重和叠加词。点按配方栏或视觉配方面板中的书签按钮，命名后保存。再点按已存配方可载入编辑，确认后执行合成检索。若参考素材已删除或受到保护，当前配方会保留。配方记录仅保存引用和检索参数，位于库外 `STATE_DIR/workspaces/<library_id>/visual-recipes.json`。

---

## 7. CLI 1.0、构建发行与按需验证速查

日常推送和 PR 由 `.github/workflows/changes.yml` 按路径选取任务。纯文档变更跳过构建，扩展和 Raycast 分别运行各自的 Node 测试。原生应用走开发构建，Rust 默认测试改到的 crate，工作区依赖变化时覆盖整个工作区。夜间或手动触发 `.github/workflows/ci.yml` 运行双架构全套测试和 DMG 演练。正式发布仍由 `release.yml` 核对版本、产物和签名。

验证开发包的本地化资源时，将 `TROVE_VERIFY_APP` 指向本轮生成的应用包。未指定时使用当前架构的正式包。

```text
# 1. 统一 `trove` CLI 1.0（单包内置于 Trove.app/Contents/MacOS/trove，~33 KiB 薄启动器，21 项子命令）
#    全局约束：默认强制 --privacy-safe（拒绝禁用私密隔离）；JSON 统一输出 schemaVersion=1
#    标准退出码：0=成功 | 1=运行/I/O 错误 | 2=用法错误 | 3=冲突/锁/目标已存在 | 4=隐私拒访 | 5=云端未下载(SF_DATALESS)
trove --version
trove list        [LIB] [--folders | --tags] [--format table|json|ndjson|ids|paths|uris|null]
trove search      [LIB] [QUERY] [--folder ID] [--tag TAG] [--ext EXT] [--sort btime_desc] [--limit N] [--format ...]
trove info        [LIB] [TARGET_ID] [--ids ID,...|-] [--json]
trove semantic    [LIB] <QUERY> [--negative NEG] [--limit N] [--format ...]
trove resolve     <URI_OR_ID> [--lib LIB] [--format table|json|path|uri|openassetio] [--json]
trove events      [--since SEQ] [--follow] [--limit N] [--lib LIB] [--json]
trove refs        list [ASSET_ID] [--uri URI] [--ids CSV|-] | add <ASSET_ID> --uri <URI> [--kind K] [--title T] [--note N] | remove <REF_ID>
trove mount       <FOLDER_OR_QUERY> <DEST_DIR> [--ids CSV|-] [--mode clonefile|hardlink|symlink|copy] [--lib LIB] [--json]
trove completions <zsh|bash|fish>
trove collect     [LIB] <URL...> [--bookmark] [--title T] [--folder ID] [--tags T1,T2] [--json]
trove action      [LIB] --list | <ACTION_NAME> [--params JSON] [--apply] [--json]
trove open        [TARGET] [--item ID | --folder ID | --search Q] [--reveal] [--dry-run]
trove import      [LIB] <PATH...> [--folder ID] [--tags T1,T2] [--move] [--json]
trove export      [LIB] --out <DIR> [--format original|jpeg|png|webp|heic|heic10|avif|heics|dtcg|dir|eagle|bagit]
                  [--ids ID,...|- | --folder ID | --tag TAG | --q QUERY | --all]
                  [--max-size PX] [--quality 1..100] [--preserve-folders] [--strip-metadata] [--color-profile preserve|srgb|p3]
                  [--include-vault] [--no-revisions] [--org NAME] [--mode clonefile|hardlink|copy] [--dry-run] [--json]
trove migrate     --from <Old.library | InPlaceDir | Pack.eaglepack> --to <New.trovelib> [--mode clonefile|hardlink|copy] [--verify-sha256] [--dry-run] [--json]
trove pack        --from <Lib.trovelib> --to <Out.trovepack> [--ids ID,... | --folder ID | --tag TAG] [--include-deleted] [--json]
trove unpack      --from <In.trovepack> [--to <Out.trovelib> [--merge] | --inspect] [--json]
trove health      [LIB] [--verify-sha256] [--state-dir DIR] [--json]
trove compact     [LIB] [--state-dir DIR] [--json]
trove mcp         [...转发至 trove-mcp]
trove serve       [...转发至 trove-server]

# 2. 原生应用构建（默认启用方案 C 共享 libtrove_ffi.dylib + 薄 CLI）、原地 MCP 3.0 与发行
./tools/build_native_mac_app.sh [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--skip-rust] [--skip-sign] [--shared-ffi-dylib | --static-ffi] [--legacy-intel]
./dist/TroveNative.app/Contents/MacOS/TroveNative --mcp [--lib <LIB>] [--toolset core|curate|full] [--allow-write] [--allow-root <DIR>] [--http 127.0.0.1:8775]
./tools/release_mac_dmg.sh [--dry-run | --adhoc] [--skip-build] [--dmg-style auto|styled|headless] [--arch arm64|x86_64]

# 3. TroveVerify 独立验证/E2E/500k 压测工具（21+ 套件 E2E）
TroveVerify --e2e-suite [--suite all|core|fast|assets|storage|import|clipboard|ingest|watch|p01|actions|media|v08|p1|icloud|v09_base|p1_visual_font|p2_motion_audio|p3_spatial_tools|p4_text_web_archive|v095|v100_s1|v100_s2|v100_s3|v100_s4|v100_zoom] [--case SUBSTR] [--scenario IDS] [--out PATH]
TroveVerify --workspace [--out DIR]
tools/verify_workflows.sh [--windows] [--profile]  # 仅生成合成素材。--windows 会显示并激活验证窗口
TroveVerify --visual-matrix [--out DIR]
TroveVerify --local-models [--face-only]  # 已安装的真实模型，使用合成输入
TroveVerify --local-models --install-staged-wemm  # 校验并安装 raw/ 中的 4B 权重，再运行测试
TroveVerify --scale-500k-stress [--items 500000] [--profile-wall] [--out PATH]
TroveVerify --live-ui-test --day0 [OUT_DIR] | <lib> [OUT_DIR]

# 4. 模块化 L10n、版本同步与独立构建/测试工具
python3 -X utf8 tools/build_l10n.py [--check] [--out DIR]
python3 -X utf8 tools/sync_version.py [--check]
python3 -X utf8 tools/check_metal_shaders.py
./tools/swift_micro_test.sh
```

---

## 8. 快捷键参考

### 8.1 TroveMac Native（真源：`App/MainApp.swift`、`Views/ContentView.swift`、`Views/ShortcutCheatSheetOverlay.swift`、`Render/MetalScopeEngine.swift`、`Render/MetalMediaStageView.swift` & `Views/MoodboardCanvasView.swift`）

| 分类 | 快捷键 | 动作 |
| --- | --- | --- |
| **库与窗口** | `⌘N` / `⇧⌘N` / `⌥⌘N` / `⌘O` / `⇧⌘O` / `⌥⌘O` / `⌘⇧I` / `⌘⇧R` / `⇧⌘E` | 新建 `.trovelib` / 新建独立窗口 / 新建文件夹或虚拟合集 / 打开资源库 / 在新窗口打开资源库 / 挂载原位目录 / 导入 / 刷新对账 / 导出（含 BagIt & DTCG） |
| **导航、指令与检索** | `⌘[` / `⌘]` / `⌘F` / `⌘K` / `⌘⇧F` / `⌘⇧S` / `⌥⇧⌘R` / `⌘/` | 后退 / 前进 / 聚焦统一混合搜索与分布提示 / 行动优先指令板 / 筛选栏 / 语义检索 / 重新随机排序 / 语境快捷键指南 |
| **空间图集与主墙透视（v1.0 新增）** | **按住 `⌥`** / **`⌥1`–`⌥9`** / **`⌃⌥1`–`⌃⌥9`** | **主墙 X-Ray 透视（衍生连线、版本链与 C2PA 凭证状态）** / **空间图集平滑飞跃至地标 1–9** / **保存当前图集视口为空间地标 1–9** |
| **光学示波器与校准舞台（v1.0 新增）** | **`W`** / **`P`** / **`E`** / **`D`** / **`⇧S`** / **`⇧O`** / **`⇧D`** | **亮度波形图（Luma Waveform）** / **RGB 分量（Parade）** / **EL Zone 曝光伪色** / **矢量示波器 ↔ CIE 1976 u'v' 切换** / **ColorSync 33³ 实时软打样** / **实时像素光学探针** / **对比舞台切换 `CIEDE2000` ΔE00 感知色差** |
| **快速整理（单键）** | `M` / `T` / `B` / `0`–`5` / `P`（墙面）/ `X` / `U` | 快捷归档（`⌥⏎` 移动） / 快捷批量打标 / Drop-Shelf 暂存架 / 评分 / 墙面 Pick·Reject·清除 |
| **隐私与安全** | `⌘⇧H` / `⌘⇧L` | 老板键隐私遮罩（全局主窗+舞台+悬浮板并静音暂停） / 立即锁定私密空间 |
| **撤销与重做** | `⌘Z` / `⇧⌘Z` | 撤销 / 真重做（含 Agent 提案整批批准单条撤销与情绪板独立撤销栈） |
| **双向剪贴板** | `⌘C` / `⌘V` / `⌥⇧⌘V` / `⌘⌥C` | 多表示复制 / 4 级粘贴入库 / 粘贴为副本 / 复制文件路径 |
| **布局与缩放** | `⌘1`–`⌘4` / `⌘=` / `⌘-` / `⌘0` / 方向键 / `PageUp·Down` / `Home·End` | 瀑布流·网格·等高·列表 / 缩放与重置列宽 / 选中导航（`⇧` 扩选） |
| **面板、工作流与 AI** | `⌘J` / `⌘⌥I` / `⌘⌥A` / `⌘⇧T` / `⌘⇧B` / `⌘⇧D` / `⌘⇧A` / `⌘⇧M` / `⌥⌘P` | 视图弹出框 / 检查器 / 智能中心 / 标签管理 / 批量重命名 / 查重与相似 / 手动规则集 / 情绪板 / 悬浮置顶参考板（`G` 黑白明度 / `H` 镜像） |
| **审图与多模态灯箱舞台** | `Space` / `Enter` / `⌥Space`·`⌘Y` / `⌘G` / `⌘⇧G` / `C` / `N` / `J`·`K`·`L` / `,`·`.` / `I`·`O` / `⌘⇧C` | 内置 14 路灯箱舞台 / 系统 QuickLook / 叠放与拆散 / 全模态同台比稿 / 暗房联系表审片 / 视频变速与逐帧微调 / A-B 循环 / 复制当前帧 |
| **素材操作** | `⌘A` / `⌘⌫` / `⌘⌥R` / `Esc` | 全选 / 删除（In-Place 默认弹安全确认：主选仅索引隐藏且支持勾选不再提示，右键仍保留「移至 macOS 系统废纸篓…」强制确认且绝不降级 `unlink`）/ Finder 显示 / 退出浮层或清空选区 |

#### 按一批素材连续工作

工作栏左侧的标签用于切换浏览、整理、审片与交付。标签旁的菜单提供「项目与审片」和当前工作区的操作。右侧固定放名单、任务记录和「工作区选项」（…）三个图标。将指针停在图标上可查看名称。

空间不足时，操作会收起为图标。如果四个标签也放不下，可点按当前工作区的名称切换。交付中的「导出所选」使用当前选区，旁边的菜单用于导出暂存架或名单。审片有未完成的轮次时，可以直接继续。

在同一批素材和同一视角下切换工作区，图库会沿用当前排布和浏览位置。面板随工作区收放时，瀑布流和网格会按原有列数调整卡片大小，尽量让正在看的素材留在原来的高度。手动缩放仍可调整列数。重新打开库时会恢复上次保存的浏览位置。

每个库分别记忆面板和工作区设置。窗口变窄时会暂时收起检查器，审片与交付还会收起侧栏。放宽窗口会恢复自动收起的面板。「工作区选项」中可开启「加大工作区控件」。

- **在收件箱分轮整理**　默认情况下，已评分、已标记或已归档的素材会离开收件箱。点按「固定本批」可以保留当前结果的成员，再逐项评分、标记、打标签和归档。侧栏数字仍显示实时待处理数。搜索和筛选照常生效。点按「结束固定」或离开收件箱会结束本批。
- **连续选片**　在 `⌘J` →「浏览」→「审片」选择前进方式。先打星再精选或淘汰时选「标记后前进」，按 `4`、`P` 给同一张打四星并精选，随后才前进。只打星时选「评分后前进」，按 `1`–`5` 前进。手动模式下可用 Caps Lock 临时开启评分后前进。清除评分或标记不会主动前进。对比与集中审视中的数字键也遵循评分前进设置，固定参考图不触发前进。收件箱中需要连续处理同一张时，请先固定本批。
- **归档与移动**　主墙按 `M`，输入文件夹名，按回车追加归属，互斥组仍按配置替换。部分素材已在目标中时，提示会区分更新项和无需更改的项。撤销只回退本次的改动。无匹配时可新建顶层文件夹并归档。按 `⌥↩` 从当前文件夹移出并归档。在全部素材等视图中移动会移除其他归属，涉及多个旧文件夹时会列出受影响的文件夹。按 `Esc` 取消，按 `⌘↩` 确认移动。素材墙用 `M` 归档、`.` 重复最近一次归档或打标时作用于整组选区。从多选打开图片灯箱后，这两个键只处理正在看的素材，关闭灯箱后可继续处理原选区。
- **视频时间标记**　视频舞台的 `M` 添加时间标记，`,` / `.` 逐帧移动。新建区间标记时优先使用 `I` / `O` 指定的区间。没有区间时从当前位置向后取最多 3 秒，在片尾则保留最后最多 3 秒。
- **拖放与暂存**　从多选中拖动一项时，该项排在首位，其余项目按画面顺序跟随。大批量拖放时，预览角标显示整批数量，屏幕外的选中项也会一起归档。按一次 `⌘Z` 可撤销这次归档。拖到暂存架的某一项上会把正在移动的项排在它前面。添加、移出、重排或清空后可通过提示撤销。如果暂存架已经有新变化，旧提示会保留当前内容。
- **情绪板**　一次拖入或粘贴多项时按第一次出现的顺序去重。重复的项保留原位置，新加入的项可整批撤销。目标板已删除时，请重新选择画板。
- **叠放封面**　选中多项按 `⌘G` 时，唯一的精选会成为封面。没有精选或有多张精选时，保留当前主选项。

- **快速跳转**　按 `⌘K`。尚未输入时，「全部」和「视图与筛选」按用途分组，已选素材的操作优先，最近用过的普通命令集中显示。输入关键词后按匹配结果导航。分组标题不会占用方向键的选择位置。
- **返回浏览位置**　工具栏的前进、后退和历史菜单会一起恢复浏览范围、搜索词、筛选条件以及结果中仍然可见的选区和主选素材。素材墙按原先的素材定位。前进和后退会跳过已失效的页面。
- **从零结果恢复**　可选择「移除排除条件」或「保留搜索词，清除筛选」，也可清空搜索。后退可以恢复调整前的条件。
- **视图与排布**　按 `⌘J`。「布局」调整排列、分组、间距与卡片信息，网格适应仅在网格布局显示。「排序」分开展示常规排序和观看记录。「浏览」设置预览、审片、动效与外观。「视角与预设」用于切换专业视角和场景。还原浏览设置会保留布局和分组，单独还原布局会保留缩放与浏览偏好。
- **筛选**　按 `⇧⌘F`。窗口变窄时，常用条件收进菜单，高级筛选仍可直接展开。清除筛选会一起移除当前视频或字体视角的筛选条件，保留普通搜索词。展开栏中的清除还会移除搜索框内由高级筛选使用的字段条件。
- **检查器**　按 `⌥⌘I`。编辑单项备注和网址时，同一素材刷新会保留尚未提交的字段，切换选区时提交到原素材。精简模式侧重评分、标记与归档，色彩技术模式把色彩分析放在前面。多选时，上方显示分布与批量编辑区，比较、重命名和导出集中在批量操作中，删除与取消选择单独放在底部。
- **单项文字识别**　检查器会区分隐私禁用、图像不可读和系统识别失败。只有成功扫描后没有文字才提示未检测到文字。失败后可重新识别。

| 想完成的事 | 操作与结果 |
| --- | --- |
| 保留这批素材 | 把选区、暂存架或当前查询结果保存为固定名单。顺序可以调整，重复项只保留首次出现的位置，失效项仍可核对。名单只记录引用。 |
| 复用筛选 | 「本机动态查询」会在当前库重新执行，结果就绪后与上次明确确认的名单比对。切换查询或资源库后，旧查询的比对结果会被丢弃。临时相似结果可保存为固定名单。写入智能文件夹前查看它不支持的条件和成员变化，有损转换需要明确确认。 |
| 分轮审片 | 从候选清单、选区、结果或暂存架建立审片。对比和集中审视按页显示，`[` / `]` 翻页，可固定参考项。第二轮排除淘汰项，第三轮只留精选，可回到上一轮、跳到未标记项或把精选保存为名单。 |
| 减少审片时的手部移动 | 启用单手审片后用 `Q` / `E` 导航，`A` / `S` / `D` 淘汰、清除或精选。在对比中用 `W` 同步、`Tab` 切换焦点。`⇧P` 独选当前项并淘汰其余可见候选，固定参考项不参与。用一次 `⌘Z` 撤销整次决定。 |
| 只改需要的素材 | 多选时检查标签、文件夹的实际成员和评分分布。先查看差异，选择要补齐或移除的成员再提交。规则预览列出命中和待核对项，执行前会复核版本。AI 提案可对相互独立的元数据操作分项审批。 |
| 精调片段 | 在音频舞台用 `I` / `O` 标记起止，或输入时间码。用 `⌥←` / `⌥→` 微调入点，增加 `⇧` 微调出点，每次 10 毫秒。可放大选区、从转写定位并用 WAV 手柄拖出。视频可按区间标记分别导出。 |
| 检查交付 | 预检会显示缺失、云端、锁定、格式、元数据处理和命名问题。可调整或明确选择仅导出可用项。任务记录中可重试未完成项，保留原顺序的编号。联系表重试会生成补充 PDF，保留先前文件。 |
| 整理情绪板与维护库 | 情绪板支持数值调整、对齐、锁定和失效引用检查。可单独恢复忽略的重复组，按原目录和匹配依据检查重连候选，或比较冲突副本的字段。多候选或信息不符时需要手动选择。 |

**文件导出命名与重试**

导出中心按选定顺序显示命名示例。模板可使用 `{name}`、`{id}`、`{date}`、`{camera}`、`{w}`、`{h}` 和 `{seq}`。`{date}` 取拍摄时间，缺失时用文件创建时间，按 UTC 输出 `YYYYMMDD`。两者都没有时填 `00000000`。宽高取原始尺寸的整数部分，序号从 1 开始，至少三位。预检会检查目录、同批重名、已有文件和伴随文件。关闭覆盖后，同名文件会在写出时获得独立后缀。

部分导出和重试沿用原任务顺序。例如第 1、3 项可用时，模板 `{seq}` 会生成 `001.png` 和 `003.png`，第 2 项补齐后再生成 `002.png`。重试会保留先前输出并重新检查目标文件。通过 `export.transform` 只提交部分素材时，可传入与 `ids` 逐项对应的正整数数组 `sequence`，如 `[1, 3]`。省略时按本次请求顺序编号。

任务记录会列出导入、采集、规则、重命名、导出和重连等操作的逐项结果。导入可以单项重试，导出和视频片段可重试未完成项，待核对规则可返回预览。重新打开库时，未结束的条目标记为已中断。已完成记录保留 90 天，需处理的记录保留到手动移除。移除记录会保留素材和已生成的文件。工作区资料存放在库外的 `STATE_DIR/workspaces/<library_id>/`。

#### 项目、多任务审片与客户交付

从侧栏或工作区菜单打开「项目与审片」。输入名称并按回车，点按「添加选区」加入固定成员。勾选名单、动态查询或情绪板可关联其他素材。查询关联使用最近确认的成员。浏览、审片与导出按稳定 ID 去重，当前无权访问的素材会跳过。交付规格栏用于记录项目要求，实际导出参数以导出面板为准。

- **审片任务**　按选区、结果或项目创建任务。任务内的精选、淘汰、清除和撤销只作用于此次审片。普通素材墙上的标记仍作用于资源库。回到「审片任务」可改名、复制、继续、归档或恢复任务。要把结果写回资源库，先退出审片舞台，点按「应用到资源库」，检查当前值和建议值。冲突项默认跳过。确认后可在素材墙用一次 `⌘Z` 撤销整批写入。
- **增量整理**　在「智能收件箱」按批次、来源、日期或色调与构图分组。可勾选整组或部分素材，核对依据，修改文件夹、标签或忽略建议。忽略后素材仍留在收件箱，可恢复原建议。确认后才改动素材归属。运行动态查询后，在该查询的详情中查看新增、移出和当前数量。可只浏览或审阅新增项，也可以追加至已有名单。「确认处理完成」记录这次查询的结果，随后进入的素材会在以后显示。打开、重跑和追加操作均不重设基准。参考图不可见、被禁止索引、已变更或向量不可用时，先恢复参考条件再重跑。另一窗口修改查询或确认结果后，请重新比较。
- **项目迁移**　在项目菜单导出 `.troveproject`，保存到资源库之外。文件包括名单、查询、审片决定、可见素材的引用、情绪板引用和交付版本。请在同一资源库的另一份副本中导入，先看缺失或不可用项与失效查询。导入会建立独立项目，重名时追加副本标识。已解锁的私密空间素材也从项目包中排除。情绪板缺失或成员顺序发生变化时，导入预览会提示数量，并按包中原来的成员保留固定引用。原件、缓存、模型、访问权限和客户回传校验记录留在本机。请保留原设备直到完成在途回传。归档与删除项目均保留原始素材。
- **离线选片**　从交付工作区进入「客户交付」，选择素材、输出位置和水印。交付整个选片目录，保留网页与预览的相对位置。客户可离线打开 `index.html` 比较、收藏、淘汰或备注，再导出选择文件。回传后在原设备导入并检查差异。选中的反馈生成独立审片任务，未确认前不会改变资源库标记。
- **补交**　保留之前的导出版本，选取当前成员后再核对版本差异。补交沿用原有序号，新增素材排在已有序号之后。移出项不会从旧交付目录中删除。文件交付版本独立于普通任务的 90 天清理期。开始文件导出后，未成功的可见素材也会保留原编号和失败类别。重试创建子版本，父版本保留当时的记录。迁移项目后可查阅历史交付素材，已移出的素材不会自动加回名单。
- **恢复中断的分析**　在智能中心和人物扫描入口，「仅索引指定范围」可限定当前项目、名单、文件夹或筛选结果、审片轮次、选区、RAW 或其他图片。「优先索引」会先处理指定素材，再继续其余候选。空范围不会启动全库扫描。暂停后可继续同一范围，或在任务结束后重试失败项。视频有单独的继续和重试入口。在「智能中心 → 设置与存储」开启自动增量后，可手动恢复中断的后台分析。恢复按当前设置执行，原先单独点选的附加分析需要重新指定。重建期间保留原索引。只有新一代数据通过校验后才发布。跨模型匹配需要人工确认，旧的人物条件失效时须先重新绑定。
- **治理重复素材**　在重复检查中查看关系、质量、可节省空间及项目引用。完全重复组可先预览替换后的固定名单及项目成员。重新绑定可撤销，已交付版本、审片与情绪板保留各自的历史引用。RAW 与预览图是配对候选，多候选或受保护项要先核对。
- **情绪板参考图**　从情绪板的参考工具选择整板、分区或选区。预览排列后再应用，可撤销。语义排列需要已有向量。可命名、收起分区、提取局部色板、添加位置批注、使用参考图搜索，或追溯项目交付版本。

本地工作记录位于 `STATE_DIR/workspaces/<library_id>/records.sqlite`。旧名单、查询、审片和历史文件在首次成功迁移后保留备份。两扇窗口同时修改同一项目或同一审片任务时，较晚提交的旧版本会被拒绝并触发刷新。请在刷新后核对最新决定，再重新编辑或预览要应用的标记。不要将单独的 SQLite 文件作为跨设备传输包。


用 `TroveVerify --workspace --out <目录>` 在隔离样本上检查这些流程并生成工作区截图。可追加 `-trove.l10n.languagePreference zh-Hans` 或 `-trove.l10n.languagePreference en` 检查文案。

**原生人物页**

人物搜索框中按回车会选中并定位到当前可见的主选人物或首个结果，随后可用方向键和空格。没有匹配时可以继续输入。在人物总览中，点按选中人物，双击打开该人物的素材。用「素材 / 人脸」切换至全部可见人脸。按住 `⌘` 增减选择，按住 `⇧` 选择连续范围，`⌘A` 全选当前展开的结果。方向键移动选择，空格预览，Return 在总览中重命名、在人脸网格中查看原图。Esc 关闭预览或取消选择。`⌘J` 打开当前网格的视图选项，`⌘-`、`⌘=`、`⌘0` 调整或复位当前网格的缩略图大小。

- **选区操作**　选中人物或人脸时，操作显示在右侧检查器。收起检查器后，操作会移到底栏。点按选中数量旁的关闭按钮可清除选区。
- **查找合影**　选中一位或多位人物，点按「查找合影」。多选可指定全部同框、任意一人或仅保留其中一人并排除其余所选人物。人数按识别到的不同人物计算，可选单人、双人或三人及以上。返回素材墙后可继续筛选，或保存为本机动态查询。组合查询按当前模型中的人物标识保存，改名后仍指向原人物。模型已切换或人物已不可见时，保存的条件会提示失效。
- **拍摄时间与同框人物**　单选一位人物后打开「查找合影」，点按经常同框的人物可查看合影。点按年份或展开后点按日期可查看这段时间的照片。「查看当天全部素材」会取消人物限制。可逐层展开年、月和拍摄事件，给事件命名、拆分、合并，或打开同场全部素材。自动分场按本地日期计算，同日相邻照片间隔超过 90 分钟，或两者都有坐标且相距超过 5 公里时分开。缺少拍摄时间时使用文件创建日期。查询语法也支持 `peoplecount:2`、`peoplecount>=3` 和 `shot:2026-12`。
- **人工核对**　在人脸网格点按问号图标，选中相似度或清晰度低于阈值且未经确认的人脸。可调整选区，再点按「确认归属」、移动、拆分或忽略。人物总览「…」提供编辑记录。在索引版本相符、未扫描且可见的情况下，可依次撤销最近 10 条有变更的人工编辑。重建后会单独核对人工归属，不会将旧行号的撤销记录套到新索引上。
- **迁移人物信息**　两个模型分别扫描同一库后，在人物总览「…」选择「从其他模型迁移人物信息…」。依据同一未改动素材的人脸位置生成一对一候选，核对姓名与匹配到的人工归属后勾选应用。不会替换已有的不同姓名，也不会复制向量或自动合并不明确的匹配。原索引保留。保险库锁定或扫描进行中时不可迁移。切换模型后可逐项检查冲突与未匹配记录，再明确重新绑定受影响的动态查询。

「待核对」按组显示可能属于同一人的人脸。暂时跳过的建议会在下次核对时出现，选择「不是同一人」可忽略该建议。合并时确认保留的人物。

用 `TroveVerify --visual-matrix --surfaces people --out <目录>` 验证合成人物库的窗口布局和选区恢复。需要连同系统工具栏、玻璃材质和素材墙一起截图时，在命令前设置 `TROVE_VERIFY_PEOPLE_WINDOW=1`。该模式会临时显示测试窗口。

### 8.2 Legacy Web UI（维护冻结态，真源：`src/m1-viewer/assets/keys.js`）

| 命令 ID | 说明 | macOS 显示 | Windows / Linux |
| --- | --- | --- | --- |
| `nav.back` / `nav.fwd` | 后退 / 前进 | `⌥←` / `⌥→` | `Alt+←` / `Alt+→` |
| `view.all` .. `missing` | 切换视图（全部/未分类/无标签/最近/随机/回收站/缺失） | `⌘1` / `2` / `3` / `4` / `5` / `7` / `8` | `Ctrl+1` .. `8` |
| `tag.manage` / `people.open` | 标签管理 / 人物页 | `⌘6` / `⌘⇧P` | `Ctrl+6` / `Ctrl+Shift+P` |
| `layout.grid` / `justified` / `masonry` / `list` | 切换 4 种布局 | `⌥1` / `2` / `3` / `4` | `Alt+1` / `2` / `3` / `4` |
| `panel.sidebar` / `panel.inspector` | 折叠侧栏 / 检查器 | `⌘⌥1` / `⌘⌥2` | `Ctrl+Alt+1` / `Ctrl+Alt+2` |
| `search.focus` / `search.quick` | 聚焦搜索 / 快速浮层 | `⌘F` / `⌘J` | `Ctrl+F` / `Ctrl+J` |
| `zoom.in` / `zoom.out` / `zoom.reset` | 放大 / 缩小 / 复位 | `⌘=` / `⌘-` / `⌘0` | `Ctrl+=` / `Ctrl+-` / `Ctrl+0` |
| `viewer.*`（大图内） | 翻页 / 1:1 / 旋转 / 幻灯 / 回收 | `←/→`、`0`/`1`、`R`、`F5`、`⌫/Del` | 同左（`Delete`） |
