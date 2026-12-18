# Trove 采集 v5（Chromium MV3 浏览器扩展）

将网页上的图片、**MSE `<video>` 当前帧高清截帧与时间戳书签**、Canvas/SVG、区域/可见区与**滚屏全页长截图**、**Reader Clean Markdown 纯净摘录**、**高保真防 404 离线网页归档**（内联关键 CSS `background-image` 与安全 `@font-face`）、**页面色板**、**选中文本/代码/Prompt 摘录**与书签直接收入本机 Trove 资源库。内置 **21 个高频创作站点声明式高画质适配**、Canvas 创作应用自动豁免、单站点禁用开关、注释透传、库标签自动补全、预查重角标与离线重试队列。基于 Chromium Manifest V3，全原生 ES/CSS、零构建器、零第三方依赖，并随 `Trove.app` 内置打包为 `TroveExtension.zip`。

---

## 前置要求

1. **推荐（零 Python）**：直接打开 **`Trove.app`**——内置 Rust 本地采集服务默认监听 `http://127.0.0.1:8770`（冲突自动顺延 `8771..=8779`，多窗口单端口协调），采集入库后画布即时增量刷新。
2. **兼容模式**：完整兼容独立 **`trove-server`**（Rust）及 Legacy Python HTTP 服务；扩展探活时自动扫描 **`8770..=8779`** 全量端口并优先连接 `Trove`，弹窗自动显示引擎徽标、版本号及能力降级提示。

---

## 在 macOS 浏览器中安装

### 方式 A：应用内一键解压安装（推荐）
1. 在 `Trove.app` 打开 **设置 → 采集与监控**，点按「配对说明…」→「打开浏览器扩展目录」（应用自动将包内 `Contents/Resources/TroveExtension.zip` 解压至 `STATE_DIR/extension/`，默认 `~/Library/Application Support/Trove/extension/`）。
2. 在 Chrome（`chrome://extensions`）、Arc（`arc://extensions`）、Edge（`edge://extensions`）或 Brave 中开启右上角 **开发者模式**。
3. 点按 **加载已解压的扩展程序**，选择已解压的 `extension/` 目录即可。

### 方式 B：从源码仓库直接加载（开发调试）
1. 打开 `chrome://extensions` 并开启 **开发者模式**。
2. 点按 **加载已解压的扩展程序**，选择本仓库的 `extension/` 目录。

> 修改扩展代码后，在扩展管理页点按 **刷新（↻）** 即可生效；可按需使用系统 `node --check extension/*.js extension/sites/*.js` 快速做语法检查。

---

## 模块架构与核心功能

扩展共 33 个原生 `.js` 文件（零构建、零第三方框架），采用共享底座：

- **共享底座与后台**：`shared.js`（内容脚本与 `popup.html` 共用主机禁用名单、Canvas 应用豁免正则、标签解析与自动补全）、`util.js`（声明式站点适配器工厂 **`T.defineSiteAdapter(spec)`**、MSE `<video>` 截帧与时间戳深链引擎及通用矩形框选遮罩 **`T.startRectOverlay(opts)`**）、`background.js`（Service Worker，统一 **`dispatchWithOfflineFallback`** 调度 URL/上传/虚拟资产三路采集、节流 `captureVisibleTab`、安全字体拉取）、`offline-queue.js`（串行化离线队列写入，按素材库重试并保留失败记录）。
- **10 个核心内容脚本**：`shared.js`、`util.js`、`drag.js`、`batch.js`、`select.js`、`capture.js`、`archive.js`、`reader.js`、`palette.js`、`content.js`；
- **21 个薄声明式站点适配器（`sites/*.js`）**：全部基于 `T.defineSiteAdapter` 实现按站精准注入与热重连。

| 功能 | 操作方式与端点 |
| --- | --- |
| **指针拖拽入库（含 Canvas 豁免与单站开关）** | 在任意网站按住图片、视频（含 `blob:` MSE 截帧）、Canvas、SVG 或瀑布流卡片拖动 `> 8px` → 拖入浮层文件夹松手；自动豁免 Figma/Excalidraw 等交互式 `<canvas>` 应用，并可在弹窗一键切换当前站点启用/禁用 |
| **滚屏全页长截图（`capture.js`）** | 弹窗「滚屏长图」按钮或右键「滚屏全页长截图」——自动对 `position: fixed/sticky` 头部防重影处理、按 Chrome 配额节流分段 `captureVisibleTab`、`OffscreenCanvas`/`<canvas>` 拼接（设高度/像素安全上限防 OOM，按 `Esc` 可随时取消）并经 `POST /api/collect/upload` 入库 |
| **MSE `<video>` 高清截帧 + 时间戳书签（`util.js`）** | 弹窗「视频截帧」按钮、右键「截取视频当前帧 + 时间戳书签」或直接拖拽视频——支持 Bilibili / YouTube / X / 小红书 / Vimeo 等 `blob:` MSE 视频；优先 `<canvas>` 抽取原生分辨率帧，跨域受限自动回退 `captureVisibleTab` 按 `getBoundingClientRect()` 精确裁切，同时提取 `currentTime`、`duration`、标题与 `?t=`/`#t=` 深链，连同结构化时间戳备注入库 |
| **Reader Clean Markdown 网页摘录（`reader.js`）** | 弹窗「纯净摘录」按钮或右键「纯净正文摘录（Reader Markdown）」——智能识别主正文并剥离导航/广告噪声，输出含标题、来源 URL、作者、发布日期、围栏代码块、引用与表格的清晰 Markdown，经 `POST /api/collect/asset` 直入 Trove FTS5/AI 检索 |
| **高保真防 404 离线网页归档（`archive.js`）** | 弹窗「离线归档」按钮或右键菜单——内联样式表、页面图片/画布、**关键 CSS `background-image: url(...)`（单图 `<= 600 KiB` / 总 `<= 2 MiB`）与安全魔数校验 `@font-face`（单字体 `<= 350 KiB` / 总 `<= 1.5 MiB`）**，严格 12 MiB 硬预算并剥离全部脚本安全入库 |
| **区域选框截图（`capture.js`）** | 快捷键 **`Alt+Shift+A`** / 右键「区域截图入库…」 / 弹窗按钮（经 `T.startRectOverlay` 框选，自动隐藏选框并经 `POST /api/collect/upload` 入库） |
| **可见区域截图** | 右键「可见区域截图入库」 / 弹窗按钮（保留 manifest 4 命令上限，可在 `chrome://extensions/shortcuts` 自定义快捷键） |
| **页面色板提取（`palette.js`）** | 弹窗「提取色板」按钮——提取页面主色（6 色聚类 + `:root` `cssVariables`）经 `POST /api/collect/asset` 存为轻量虚拟色板资产 |
| **选中文本 / 代码 / Prompt 摘录** | 网页选中文本后右键采集——经 `POST /api/collect/asset` 存为轻量虚拟资产，自动识别代码语言与 `{{var}}` 模板变量并接入 FTS5 全文检索 |
| **收藏当前页书签** | 快捷键 **`Alt+Shift+D`** / 右键「收藏当前页书签」 / 弹窗按钮（经 `POST /api/collect/asset` 保存预览图、网址、摘要与注释） |
| **整页 / 矩形框选批量采集（`batch.js` + `select.js`）** | 快捷键 **`Alt+Shift+B`** 或右键「框选批量下载…」→ 缩略图网格勾选 + 预查重（`POST /api/collect/check`）金色角标 + 一键取消已入库 |
| **离线重试队列（`BoundedStorageQueue`）** | 离线采集保存在 `chrome.storage.local`。弹窗区分待同步和失败项，可逐条检查、修改标签和目标文件夹、重试或移除。恢复连接后只向原素材库自动补发。若素材已保存但刷新失败，队列会显示提醒并停止重试该项。队列容量不足时会明确提示，保留已排队内容。 |

---

## 内置 21 创作站点高画质适配（`extension/sites/`）

| 站点 | 适配器 | 高画质提取策略 |
| --- | --- | --- |
| **小红书 / RedNote** | [sites/xiaohongshu.js](sites/xiaohongshu.js) | 卡片识别 + `标题_作者` + 服务端无水印原图规则 |
| **Pinterest** | [sites/pinterest.js](sites/pinterest.js) | Pin/Board 卡片识别 + 服务端 `originals` 还原 |
| **X / Twitter** | [sites/twitter.js](sites/twitter.js) | `pbs.twimg.com/media` 自动升格 `name=orig` + `@handle` 标题与推文直链 |
| **Pixiv** | [sites/pixiv.js](sites/pixiv.js) | 详情原图链接 / 去除裁切路径 + `Referer` 与防盗链 Blob 兜底 |
| **ArtStation** | [sites/artstation.js](sites/artstation.js) | `smaller_square/small/medium` → `/large/`（保留已有 `/4k/`） |
| **Dribbble** | [sites/dribbble.js](sites/dribbble.js) | 去除 `?resize`/`compress` 参数获取原分辨率设计稿 |
| **Behance** | [sites/behance.js](sites/behance.js) | `project_modules/{disp,max_1200,1400}` → `/fs/` 原画 |
| **花瓣 Huaban** | [sites/huaban.js](sites/huaban.js) | 剥离 `_fw240/_fw480/_fw658/_sq236` 缩略后缀还原原图 |
| **微博 Weibo** | [sites/weibo.js](sites/weibo.js) | `sinaimg.cn/{orj360,mw690,bmiddle}` → `/large/` + 防盗链兜底 |
| **B站 Bilibili** | [sites/bilibili.js](sites/bilibili.js) | 剥离 `hdslb.com` 末尾 `@...w_...h.webp` 后缀 + MSE 视频截帧与 `?p=&t=` 深链 |
| **Instagram** | [sites/instagram.js](sites/instagram.js) | 穿透透明遮罩层提取最大 `srcset` + 登录态 Blob 兜底 |
| **Midjourney** | [sites/midjourney.js](sites/midjourney.js) | `0_x_384_N.webp` → `0_x.png` 无损原图 + 自动抓取 Prompt 文本 |
| **Civitai** | [sites/civitai.js](sites/civitai.js) | `width=...` → `/original=true/` 保留完整 AI 生成参数元数据 |
| **Unsplash** | [sites/unsplash.js](sites/unsplash.js) | 移除宽/高裁切约束提取 `q=100` 全分辨率原片 |
| **Cosmos** | [sites/cosmos.js](sites/cosmos.js) | 去除 `cdn.cosmos.so` 宽度/压缩参数提取原分辨率参考图与源链接 |
| **Are.na** | [sites/arena.js](sites/arena.js) | CloudFront `thumb/display` → `large` / `original` + 频道与 Block 元信息 |
| **站酷 Zcool** | [sites/zcool.js](sites/zcool.js) | 剥离 `img.zcool.cn` 末尾 `@...` 与 `x-oss-process` 还原设计原图 |
| **YouTube** | [sites/youtube.js](sites/youtube.js) | `maxresdefault` 高清封面 + MSE 视频当前帧与 `?v=&t=` 时间戳深链 |
| **Vimeo** | [sites/vimeo.js](sites/vimeo.js) | 1080p 封面升格 + MSE 视频当前帧与 `#t=Ns` 时间戳深链 |
| **Sketchfab** | [sites/sketchfab.js](sites/sketchfab.js) | 3D 模型高分 `srcset` / 详情页 `og:image` 预览 + 3D 源链接与结构化备注 |
| **Poly Haven** | [sites/polyhaven.js](sites/polyhaven.js) | `asset_img/thumbs` → `primary` 原图预览 + HDRI/贴图/3D CC0 源链接 |

自定义站点规则可通过 `<STATE_DIR>/collect-rules.json` 热加载覆盖。

---

## 端口、体积限制与安全边界

- **本地回环与鉴权**：严格绑定 `127.0.0.1`（自动发现 **`8770..=8779`**），支持可选常量时间 `X-Trove-Token` 配对码认证、零 CORS 策略与 `chrome-extension://` 扩展来源校验（普通网页跨站请求严格返回 `403`）。
- **Private Vault 隐私零泄漏**：当 Trove 私密空间处于锁定态时，`/api/library`、`/api/folders`、`/api/tags` 与 `/api/collect/check` 全部 fail-closed 过滤私密目录与私密素材。
- **分级请求体上限与魔数校验**：常规接口 **`<= 4 MiB`**；`POST /api/collect/asset` **`<= 6 MiB`**（支持 4 MiB Retina 预览 + `<= 512 KiB` Markdown/摘录正文）；`POST /api/collect/upload` **`<= 24 MiB` HTTP 请求体**（对应 **`<= 16 MiB`** 解码后原始媒体、滚屏长图或清洗后 `web_archive` HTML），并强制魔数与可执行文件黑名单校验。
