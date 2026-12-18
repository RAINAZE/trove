<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove 应用图标" width="96" height="96" />
</picture>

# Trove

**用一个 Mac 资源库完成整理、选片和交付。**

Trove 由 Swift、Metal 和 Rust 构建。原件可以留在现有目录中，也可以放进开放的 [`.trovelib` 资源库](docs/specs/trovelib-format-v1.md)。

[English](README.md) · **简体中文**

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg)
[![macOS 13+ Intel x86_64](https://img.shields.io/badge/macOS-13%2B%20Intel%20x86__64-374151?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**下载 Apple 芯片版 (v1.0.0)**](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg) · [**下载 Intel x86_64 版 (v1.0.0)**](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg) · [发版说明](https://github.com/RAINAZE/trove/releases/tag/v1.0.0) · [60 fps 演示片](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove 电影级视频灯箱界面" width="100%" />

</div>

---

## 实时运行效果

Metal 与 GLSL 实时着色器、MKV/WebM 硬件解码视频审片，以及五贴图 PBR 材质球检视。全部在 Apple 芯片与 Intel Mac 上原生运行。

<div align="center">
  <img src="docs/media/demo-live.gif" alt="Trove 实时动态演示：Metal 与 GLSL 着色器、电影视频审片与 3D PBR 材质球" width="100%" />
</div>

---

## 界面一览

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-shader.jpg" alt="Metal 与 GLSL 实时着色器沙箱" width="100%" />
      <br />
      <strong>Metal 与 GLSL 实时着色器。</strong>直接在灯箱内以 60 fps 运行 <code>.metal</code> 与 <code>.glsl</code> 着色器，随手调节曝光与查看源码。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-lut.jpg" alt="3D LUT GPU 实时滤镜墙" width="100%" />
      <br />
      <strong>3D LUT 实时滤镜墙与双 LUT 比稿。</strong>在 GPU 上即时预览 <code>.cube</code> 调色滤镜，同屏实时比对两套 LUT，并与参考镜头双向关联。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D 与五贴图 PBR 材质球检视" width="100%" />
      <br />
      <strong>3D、PBR 与 HDRI 舞台。</strong>无需打开重型三维软件，直接查看 GLB 骨骼蒙皮与变形目标、切换五贴图 PBR 通道与 HDRI 环境光。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-design-tokens.jpg" alt="设计令牌、OKLCH 色板与 WCAG 对比度矩阵" width="100%" />
      <br />
      <strong>设计令牌与 OKLCH 色板。</strong>一键复制 CSS 或 SwiftUI 色值、即时校验 WCAG 对比度，也可按 <code>⌥⌘P</code> 唤出无边框置顶参考板。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-inplace.jpg" alt="原位文件夹零污染与 RAW+JPG 配对" width="100%" />
      <br />
      <strong>原位文件夹零污染。</strong>直接挂载本地目录，自动配对 RAW 与 JPG，不写入任何隐藏私有文件，删除严格走系统废纸篓。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-video.jpg" alt="电影级视频模式与 NFO 影片档案" width="100%" />
      <br />
      <strong>独立视频与 HDR 舞台。</strong>支持胶片条带墙扫片、<code>.mkv</code>/<code>.webm</code> VideoToolbox 硬件解码、16-bit HDR 分片金字塔、画面热点批注与 FCPXML/EDL 导出。
    </td>
  </tr>
</table>

---

## Trove 1.0 的工作方式

### 从整理到交付

- **整理一批素材**　固定收件箱中的一批照片，逐张打星、归档。切换到审片时，图库保留选区和浏览位置。
- **独立审片**　同一张照片可以在一个任务里入选，在另一个任务里淘汰。确认后再把决定应用到资源库。
- **收回客户意见**　导出离线选片网页，导入反馈文件后单独审阅。补交时沿用原编号，只导出有变化或曾经失败的项目。

### 找到照片，保留原件

- 在人物页核对可能匹配的人脸，将关键词和语义搜索结合起来。索引中断后可以续建，重建完成前仍能使用旧索引。
- 原位目录默认只改显示名称、从索引隐藏素材。托管库使用 SQLite Schema v4，升级旧目录前会在库外备份数据库。也可连接 Apple 照片或 Eagle 素材库。
- Metal 画布支持 Display P3 与 HDR。可并排比较 LUT、字体、音频和 3D 模型。大库滚动和收放检查器时仍可能出现长帧，详见[性能测试](docs/benchmark.md)。

### 接入常用工具

应用内置 `trove` 命令行工具，可配合 [Raycast](integrations/raycast/) 与 [Chromium 采集扩展 v5](extension/README.md) 使用。MCP 3.0 的 `propose_only` 模式让你先核对修改提案，再决定是否执行。详见[使用说明](docs/reference.md)。

---

## 安装

### 平台与系统支持

| 硬件平台 | 系统要求 | 发行安装包 | 自更新通道 | Metal L0 与 GPU 路径 | 本地 AI 与语音转写 |
| --- | --- | --- | --- | --- | --- |
| **Apple Silicon（`arm64`）** | macOS 15.0 及以上（Sequoia+） | [`Trove-1.0.0-arm64.dmg`](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-arm64.dmg) | `appcast.json` | ASTC 8×8 L0（`TL04`）、统一内存 `.shared` 纹理、Tier-2 Bindless 画布 | CoreML 神经网络引擎、Apple 端侧语音转写、Ollama / LM Studio / `mlx-vlm` |
| **Intel（`x86_64`，2017–2020 款 Mac）** | macOS 13.0 及以上（Ventura+） | [`Trove-1.0.0-x86_64.dmg`](https://github.com/RAINAZE/trove/releases/download/v1.0.0/Trove-1.0.0-x86_64.dmg) | `appcast-x86_64.json` | 纯 Swift BC7 Mode 6 L0（`TLB4`）、`.managed` 显存同步、Tier-1 实例化瀑布流 | CoreML `.all`（AMD 独显 / CPU）、Ollama / LM Studio *（Apple 端侧语音与 `mlx-vlm` 需 Apple 芯片）* |

### 下载 DMG

1. 前往 [Releases（`v1.0.0`）](https://github.com/RAINAZE/trove/releases/tag/v1.0.0) 下载对应机型的镜像：Apple Silicon（macOS 15+）选 `Trove-1.0.0-arm64.dmg`，Intel Mac（macOS 13+）选 `Trove-1.0.0-x86_64.dmg`。
2. 打开 DMG 后，将 `Trove.app` 拖入「应用程序」。
3. 社区版采用临时签名，未经 Apple 公证。请先比对发布页上的 SHA-256 校验值。

### Homebrew Cask

仓库内的 `tools/trove.rb`（同步附于每个 GitHub Release）通过 `on_arm` / `on_intel` 自动匹配架构，并将内置 `trove` CLI 自动链接至 `PATH`：

```bash
curl -fsSLO https://github.com/RAINAZE/trove/releases/download/v1.0.0/trove.rb
brew install --cask ./trove.rb
```

### 从源码构建

请先安装 Xcode Command Line Tools、Rust 和 Python 3.10 或更高版本。

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove

# Apple Silicon（macOS 15+，产出 dist/TroveNative.app）
./tools/build_native_mac_app.sh
open dist/TroveNative.app

# Legacy Intel x86_64（macOS 13+，产出 dist/x86_64/TroveNative.app）
rustup target add x86_64-apple-darwin
./tools/build_native_mac_app.sh --legacy-intel
open dist/x86_64/TroveNative.app
```

---

## 常用命令

| 用途 | 命令 |
| --- | --- |
| 构建 Apple Silicon 应用（`arm64`，macOS 15+） | `./tools/build_native_mac_app.sh` |
| 构建 Legacy Intel 应用（`x86_64`，macOS 13+） | `./tools/build_native_mac_app.sh --legacy-intel` |
| 检查版本与本地化 | `python3 tools/sync_version.py --check` / `python3 tools/build_l10n.py --check` |
| 测试 Rust 工作区 | `cargo test --locked --manifest-path trove-rs/Cargo.toml --workspace` |
| 测试浏览器扩展与 Raycast | `node --test tools/extension.test.mjs tools/raycast.test.mjs` |
| 构建 `trove` CLI 与服务端 | `(cd trove-rs && cargo build --release --workspace)` |
| 打包社区版 DMG | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS 原生客户端源码（`arm64` macOS 15+ 与 `x86_64` macOS 13+），Swift + Metal，零第三方依赖 |
| `native/TroveMac/Resources/` | 英文与简体中文 `Strings/*.json` 本地化资源，双语键 1:1 对齐 |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI 桥接头文件，构建时自动同步 |
| `native/TroveMac/Verify/` | 独立验证、E2E 与 500k 压测探针，不编入生产包 |
| `trove-rs/crates/` | Rust 11-crate 工作区，涵盖存储、索引、查询、写入、CLI、MCP、HTTP 与 FFI |
| `extension/` | Chromium Manifest V3 浏览器采集扩展 v5，原生 ES/CSS，支持 21 站适配 |
| `integrations/raycast/` | 官方 Raycast 扩展（3 条命令，基于内置 `trove` CLI 与 `trove://`） |
| `tools/` | 构建、双架构发版、Homebrew Cask、版本同步与测试脚本 |
| `docs/` | 架构、接口参考、基准测试文档与演示素材 |
| `src/` | 早期 Python / Web / Electron 版本，已冻结，仅维护安全修复 |

---

## 延伸阅读与社区

- [架构与代码地图](docs/architecture.md) · [接口、CLI、MCP 与快捷键参考](docs/reference.md) · [500k 基准测试](docs/benchmark.md)
- [开发规范](AGENTS.md) · [更新日志](CHANGELOG.md) · [参与贡献](CONTRIBUTING.zh-CN.md) · [安全策略](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

本项目基于 [MIT License](LICENSE) 开源。
