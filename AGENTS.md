# Trove 开发规则

> 本文件仅保留仓库**核心工程原则、数据安全底线、SSoT 入口与按需验证方式**（当前版本 **`v1.0.0`**）。
> 开放容器格式见 [docs/specs/trovelib-format-v1.md](docs/specs/trovelib-format-v1.md)，架构与代码地图见 [docs/architecture.md](docs/architecture.md)，外部契约/CLI/快捷键见 [docs/reference.md](docs/reference.md)，性能基线见 [docs/benchmark.md](docs/benchmark.md)。

## 1. 开发原则与工程约定

优先写简单、直接、可读的代码。信任内部已有契约，同一步操作只在第一次产生副作用前判断一次。异步返回时只处理仍属于当前库的结果。写入成功后再更新操作记录，失败时明确报告原因。不要为假想的旧版本、未来需求或不会出现的状态增加兼容层、兜底分支或重复检查。

业务规则、格式解析、查询和批量计算优先由 Rust 实现，供原生端、CLI、MCP 和 HTTP 复用。Swift 负责界面、交互状态和 Apple 平台服务。跨语言调用优先复用现有批量接口，避免按素材循环请求或在 Swift 中手写第二套规则。

涉及素材和隐私时沿用下文的数据保护约定。界面根据当前只读原因展示状态，存储层在实际写入时处理跨进程占用和冲突。

- **按任务组织代码**：从 [架构文档的任务导航](docs/architecture.md#按任务定位) 找到功能入口、规则来源和定向验证。新增代码优先放在对应领域，让专用类型和私有辅助方法跟随使用方，避免把无关功能追加到 `AppState`、`LibraryModels` 或公共桥接文件。文件名应说明职责，避免 `Part1`、`Helpers2` 等编号。
- **按职责拆分**：文件约 2,000 行时留意独立职责，超过 3,000 行优先评估自然边界。行数仅作提示，保留需要共同维护的状态与生命周期。大型 Rust 单元测试优先放在同名模块目录的 `tests.rs`，由父模块声明 `#[cfg(test)] mod tests;`。
- **主路径 vs 冻结态**：活跃交付 `native/TroveMac/`（旗舰主线专注 **macOS 15.0+ Apple Silicon `arm64`**，保留独立 `x86_64` macOS 13.0+ Legacy Intel 构建通道：`--legacy-intel` → `dist/x86_64/TroveNative.app`、`appcast-x86_64.json`）、`trove-rs/`（Rust 11-Crate 全栈引擎 / CLI 1.0 / MCP 3.0 / HTTP v2 / UDS 总线）、`extension/`（MV3 扩展 v5）与 `integrations/raycast/`（零 `sqlite3` 旁路）；`src/`（Legacy Python/Web/Electron）维护冻结，仅修安全/回归缺陷，**严禁合入新特性**。
- **依赖与系统直链**：
  - **Swift**：100% 零第三方依赖，仅链 `/System/Library/Frameworks/*`、`/usr/lib/*`（`-lsqlite3 -liconv -lcompression`）与方案 C 应用内签名的 `Contents/Frameworks/libtrove_ffi.dylib`（或回退静态 `libtrove_ffi.a`）；伴生 `Contents/MacOS/trove` 为 ~33 KiB 纯 C 薄启动器（调 `#78 trove_cli_run`）；应用包 **100% 零 Python 运行时依赖**。
  - **Rust**：macOS 默认直链系统 `/usr/lib/libsqlite3`；所有 SQLite 连接必须显式设置 `journal_mode=WAL; synchronous=NORMAL; fullfsync=OFF; checkpoint_fullfsync=OFF; busy_timeout=5000; foreign_keys=ON;`（Sync-Safe 模式用 `journal_mode=DELETE`；云冲突或前向只读态启用 `query_only=ON`）。
  - **Legacy / 工具 / 扩展**：`src/` 与 `tools/*.py` 仅用 Python ≥ 3.10 标准库；`extension/` 与 Legacy Web 仅用原生 ES/CSS（无构建器/框架）；`integrations/raycast/` 仅允许 `@raycast/api` 与 Node 内置模块。
- **生产/验证隔离与纯 CLT 兼容**：
  - `native/TroveMac/Sources/TroveNative/` 严禁混入测试/压测代码；探针统一放 `native/TroveMac/Verify/`（仅 `-DTROVE_VERIFY` 编入 `TroveVerify`），生产二进制、`libtrove_ffi.dylib` 与伴生 `trove` 均必须含 `0` 验证符号。
  - **Swift 禁用项与工艺红线**：严禁 `@Observable` 宏（用 `@ViewState`、`ObservableObject` + `@Published`）、`.xcstrings`（唯一源文放 `Resources/Strings/*.json`，构建期经 `tools/build_l10n.py` 编译至 `.build/lproj/{en,zh-Hans}.lproj/Localizable.strings`）与 `AnyView`（严格 `0`），确保无 Xcode 的纯 CLT `swiftc` 可编译；只读提示统一走动态 `appState.readOnlyReasonMessage`（静态 `readOnlyGuardMessage` 调用严格为 `0`）；生产 Swift 与本地化源文严禁硬编码 `TroveNative.app`（统一面向 `Trove.app`），`zh-Hans` 严禁残留「点击」（统一「点按」）。
- **内部 C-ABI v1 契约**：唯一真源 `trove-rs/crates/trove-ffi/include/{trove_ffi.h,module.modulemap}`（严格锁定 `78/78` 个 `extern "C"` 函数，含 `#75 trove_abi_info`、`#76 trove_layout_compute_v4_ex`、`#77 trove_vec_transfer_binary`、`#78 trove_cli_run`，由 `tools/build_native_mac_app.sh` 同步至 `CTroveFFI`）；所有导出必须经 `ffi_guard` 隔离 panic、串行化写操作并在失败时写线程局部 `trove_last_error_json`。
- **包体与 500k 热路径红线**：应用包保持零第三方依赖、`Contents/Frameworks/` 仅允许 `libtrove_ffi.dylib` 且 `0` 验证符号（默认 `25.0 MiB` 软预警线、不阻断）；热路径性能只升不降，严禁破坏不变量——V4 / `V4_ex` `f64` 相机相对布局与 256 桶地形、O(Δ) `<1 ms` `rebindDelta`、`captions_slab`、`card_meta_slab` bits `0..=10`、`#77` 二进制向量通道、`sort == "__count_only__"` 零分配快路径、大库 FTS5 `bm25()` + `ocr_text` 不短路且 `<3` 字符走 Rust 子串兜底、Display P3 分页 L0 ASTC（`<= 512 MiB`；非 Apple GPU 自动回退 BC7 Mode 6 `TLB4`/`TIB4`）/ L1 / 懒编译 HDR L2 与离场归零的 `MetalScopeEngine`。
- **本地服务与代理安全**：本机同用户进程走 `0o600` + `LOCAL_PEERCRED` 校验的 `STATE_DIR/trove-bus.sock`；内嵌采集、`trove-server`、`trove-mcp --http` 默认仅绑 `127.0.0.1`，强制 `Host` 白名单（缺 `Host` 直拒）、`Origin`/`Sec-Fetch-Site` 校验、零 CORS 头，支持 6 位 PIN 配对、常量时间 `X-Trove-Token` / 只读 `--review-token` 及 MCP 3.0 OCap `propose_only` 沙盒治理。

## 2. 保护用户数据三条铁律

1. **写前守卫、锁与冲突保护**：
   - **`EagleLegacy`（`.library`）**：写前经 `ensure_writable` 校验库结构并探测 Eagle `41595` API 与 macOS `libproc` vnode 句柄，确认 Eagle 打开同一库即拒写。
   - **`.trovelib` / `In-Place`**：跳过 Eagle 探测，走 `STATE_DIR/locks/<library_id>.lock` 排他 `flock` + SQLite WAL/Sync-Safe；Schema v1/v2/v3 升级至 v4 前强制库外 `VACUUM INTO` 热备；遇到高版本库按 `min_reader_schema` 自动切入 `PRAGMA query_only=ON` 前向只读预览；命中云同步冲突副本（`*sync-conflict*`、`*conflicted copy*`、`*.sqlite-conflict*`）立即只读保护（`hasSyncConflict=true`、`isWritable=false`），绝不静默覆盖；原位目录离线/只读时自动只读预览。
2. **路径边界与 In-Place 删改红线**：
   - 库内写操作必须过规范化（`realpath` + macOS NFC/NFD）路径越界检查（`in_lib` / `path_is_inside`）；`.eaglepack` / `.trovepack` 对 zip-slip 与 symlink 逃逸 fail-closed 拒收。
   - **In-Place 删改铁律**：`⌘⌫` 默认弹窗确认——主选项仅索引隐藏（`is_deleted=1`，不动磁盘、重扫保留、可还原/`⌘Z` 撤销），支持用户显式勾选「不再提示（默认仅从 Trove 索引隐藏）」并在「设置 → 通用」重新开启；物理删除路径（「移至 macOS 系统废纸篓…」）始终强制弹窗确认且仅调 `FileManager.default.trashItem`，卷不支持废纸篓即报错中止，**严禁降级 `removeItem`/`unlink`**；重命名默认仅改 alias（`rename_disk=false`）；物理目录树只读（禁 `folder.{delete,rename,move}`、`trash.empty` 及虚映射）；APFS 版本链对 In-Place 强制拒写。
3. **库外派生（`STATE_DIR`）与零污染**：
   - **`.trovelib`**：包内仅许 `manifest.json`、`catalog.sqlite`、`media/<shard2>/`、`attachments/`（含白名单 `previews`/`sync-leases`/`web_archives`/`oplog`/`vault`/`parity`）、`.stignore`；一切缓存/索引/模型/向量/锁/热备/快照/日志/能力密钥/`agent-sandbox`/`trove-bus.sock`/`launch_sentinel` 放库外 `STATE_DIR`（默认 `~/Library/Application Support/Trove/`，Swift 经 `TrovePaths` 读取，支持 `TROVE_STATE_DIR` 覆盖），按不可变 `library_id` 绑定。
   - **`In-Place` 与 `.library`**：**100% 零私有文件污染**（仅用户在原位库显式开启 `xmp_mode="readwrite"` 时原子读写同行 Adobe `.xmp`）。

## 3. 单一事实源（SSoT）

严禁手抄平行副本，改动时直接维护对应唯一事实源：

| 关注点 | 唯一事实源 | 同步 / 自省方式 |
| --- | --- | --- |
| **版本号** | `trove-rs/Cargo.toml`（`1.0.0`） | `python3 -X utf8 tools/sync_version.py [--check]`（同步 7 处目标） |
| **C-ABI 契约** | `trove-rs/crates/trove-ffi/include/{trove_ffi.h,module.modulemap}` | `tools/build_native_mac_app.sh` 同步至 `CTroveFFI` |
| **类型 / 条件 / 动作 / 站点规则** | `trove-types/src/{lib,taxonomy}.rs` → `workflow_get("taxonomy")` → `Core/AssetTaxonomy.swift`、`trove-conditions/src/{spec,schema}.rs`、`trove-write/src/actions/catalog.rs`、`trove-ingest/src/rules.rs` ↔ `extension/sites/*.js` | 运行期自省 `/api/{capabilities,actions,conditions/fields}` 与对应单测 |
| **双语本地化** | `native/TroveMac/Resources/Strings/*.json`（按功能分组，经 `tools/build_l10n.py` 编译至 `.build/lproj/{en,zh-Hans}.lproj/Localizable.strings`）& `extension/_locales/{en,zh_CN}/messages.json` | `python3 -X utf8 tools/build_l10n.py --check` |

## 4. 构建与按需验证

根据实际改动选择验证方式。功能测试关注可观察的结果，耗时留给基准测试。字段和动作以唯一来源为准，避免按固定数量、源码字串或单次耗时判定成败。日常开发不设固定门禁。

- **日常 Swift/UI 迭代首选增量构建**：需要编译/启动真机 App 验证 Swift/UI 改动时，默认用 `--dev-app`（产出独立 `dist/TroveNative-Dev.app`，热增量约 **7–12 秒**；仅改 Rust 动态库时 Swift 仅 ~1.3 秒重链）。完整正式打包（不带 `--dev-app`）会触发全量 WMO `-Osize` 编译，仅在正式打包验收或发版时使用。

```bash
# 按需选择
cargo test --manifest-path trove-rs/Cargo.toml -p <crate> [test_filter]   # 改 Rust：跑受影响 crate / 单测
./tools/build_native_mac_app.sh --dev-app --skip-rust                     # 纯改 Swift/UI：极速增量出 dist/TroveNative-Dev.app
./tools/build_native_mac_app.sh --dev-app --dev-ffi                       # 同时改 Rust + Swift：增量 FFI + 增量 Dev App
./tools/build_native_mac_app.sh --skip-rust --verify-only --fast-verify   # 按需编 TroveVerify 跑定向 E2E/探针
python3 -X utf8 tools/build_l10n.py --check                               # 改本地化：校验双语键与占位符
python3 -X utf8 tools/sync_version.py --check                             # 改版本号：校验多处同步
python3 -X utf8 tools/check_metal_shaders.py                              # 改 Metal Shader：编译预检
./tools/swift_micro_test.sh                                               # 按需跑纯 Swift 微单测
node --test tools/extension.test.mjs                                       # 扩展本地化、配对与采集
node --test tools/raycast.test.mjs                                         # Raycast 搜索调用
```

> 视觉/样式/交互改动可按需跑 `TroveVerify --visual-matrix` 或 `TroveVerify --zoom-branch-audit --scenario <id>`；改动存储、索引、查询、写入、FFI、布局或渲染热路径时，按需跑 `trove-bench` 与 `TroveVerify --scale-500k-stress`（命令见 [docs/benchmark.md](docs/benchmark.md)；其余探针选项见 `TroveVerify --help` 或 [docs/reference.md](docs/reference.md)）。

## 5. 环境与工具注意事项

- **禁止全仓根 glob**：排除 `work/`、`dist/`、`trove-rs/target/`、`native/TroveMac/.build/`、`src/electron-shell/node_modules/`；搜索限定在 `native/TroveMac/{Sources,Verify}/`、`trove-rs/crates/`、`src/`、`tools/`、`docs/`、`extension/`、`integrations/`。
- **CLT Swift 构建**：无完整 Xcode 主机勿跑 `swift build`（易缺 `BuildServerProtocol.framework`），统一用 `./tools/build_native_mac_app.sh`（直调 `swiftc`，默认启用方案 C 共享 `libtrove_ffi.dylib`，无 `xcrun metal` 自动回退）。
- **Node**：JS 检查与执行用系统 `node`，勿用 Electron 二进制。
- **只读归档**：严禁修改 `docs/ref/` 与 `docs/反编译报告/`。
