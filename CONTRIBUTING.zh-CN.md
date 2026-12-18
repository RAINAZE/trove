# 参与贡献

[English](CONTRIBUTING.md) · **简体中文**

欢迎参与 Trove 的开发与改进。无论是修复一处细节、补充站点采集适配，还是优化 50 万级画布的帧率，都欢迎提交 Pull Request。

---

## 活跃目录

| 目录 | 范围 |
| --- | --- |
| `native/TroveMac/` | macOS 原生客户端（`arm64` macOS 15+ 与 `x86_64` macOS 13+），Swift + Metal，纯命令行工具可编译 |
| `trove-rs/` | Rust 11-crate 引擎、内置 `trove` CLI、HTTP 服务、MCP 服务与 C-ABI 桥接层 |
| `extension/` | Chromium Manifest V3 浏览器采集扩展 v5，原生 ES/CSS，无需打包器（21 站适配） |
| `integrations/raycast/` | 官方 Raycast 扩展（3 条命令，基于内置 `trove` CLI 与 `trove://`） |
| `tools/` | 构建、双架构发行、契约校验与定向测试脚本 |
| `src/` | 早期 Python / Web / Electron 版本，**已进入维护冻结态**，仅接受安全与回归修复 |

---

## 本地环境

- macOS 15 及以上（Apple Silicon `arm64`），或 macOS 13 及以上（Intel `x86_64`）
- Xcode Command Line Tools，执行 `xcode-select --install` 即可，无需完整 Xcode
- Rust stable 工具链（在 Apple Silicon 上交叉构建 Intel 版时需执行 `rustup target add x86_64-apple-darwin`）
- Python 3.10 及以上，仅用标准库
- Node.js 20 及以上，用于检查扩展语法

---

## 构建与校验

请根据改动范围选择验证命令。

```bash
python3 -X utf8 tools/sync_version.py --check
python3 -X utf8 tools/build_l10n.py --check
node --test tools/extension.test.mjs tools/raycast.test.mjs
cargo test --locked --manifest-path trove-rs/Cargo.toml --workspace
./tools/build_native_mac_app.sh --dev-app --dev-ffi
./tools/build_native_mac_app.sh --legacy-intel
```

> 在未安装完整 Xcode 的机器上，请勿运行 `swift build`，统一使用 `./tools/build_native_mac_app.sh`。

---

## 不可触碰的几条底线

动笔前建议通读 [AGENTS.md](AGENTS.md)。以下是评审时重点核对的原则：

1. **保持零第三方 Swift 依赖**：`TroveNative.app` 只链接 Apple 系统框架、系统 `/usr/lib/*` 与 `libtrove_ffi.dylib`，不引入 Python 运行时。
2. **兼容纯命令行工具构建**：Swift 源码不使用 `@Observable` 宏，改用 `ObservableObject`、`@Published` 或 `@ViewState`。本地化不使用 `.xcstrings`，新增文案须在 `en.lproj` 与 `zh-Hans.lproj` 保持 1:1 键对齐。
3. **测试与生产严格分离**：验证与压测代码统一放在 `native/TroveMac/Verify/`，生产包内验证符号必须为 0。
4. **C-ABI 单一事实源**：接口声明统一维护在 `trove-rs/crates/trove-ffi/include/`，构建脚本会自动同步到 Swift 侧，无需手动复制。
5. **守住用户数据安全**：
   - 发现云同步冲突时立即切为只读保护，绝不静默覆盖。
   - 原位目录删除文件只调用 `FileManager.default.trashItem`，不支持废纸篓时报错中止，绝不回退为 `removeItem` 或 `unlink`。
   - 缓存、索引、锁与模型文件统一落在库外 `STATE_DIR`，不在原位目录或 `.library` 中写入私有文件。

---

## 提交 Pull Request

1. Fork 本仓库，从 `main` 切出独立分支。
2. 保持单次变更主题单一；涉及界面文案或公开行为时，同步更新中英文 `Resources/Strings/*.json` 与相关文档。
3. 记录本次改动涉及的验证结果。
4. 按 PR 模板写明改动背景与本地验证结果，提交审核。
