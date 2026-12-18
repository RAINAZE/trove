# `.trovelib` 开放格式规范 v1

> 版本：v1.0.0（Schema v4） · 生效日期：2026-12-08 · 协议：MIT

这份规范定义 Trove 1.0 的原生资源库容器 `.trovelib`、原位目录挂载约定、库外状态边界与脱机归档格式。

软件会迭代，系统会更替，但创作者的作品应当始终掌握在自己手里。`.trovelib` 只用透明文件夹、标准 JSON、原生 SQLite 与通用 SHA-256 校验构建。哪怕未来不再安装 Trove，你依然能用访达、命令行和浏览器读回全部原件与笔记。

---

## 1. 设计原则

- **结构透明**。`.trovelib` 本质上是一个普通文件夹包，原图与原片保持原本格式，不加私有封装，也不做专有加密锁定。
- **数据与缓存分离**。包内只放值得长期保存的权威数据。缩略图、向量索引、锁文件与临时提案全部留在库外 `STATE_DIR`，避免拖慢云盘同步。
- **只增不破，向前优雅降级**。所有新表采用 SQLite `STRICT` 强类型与外键级联。开放字段交由应用写层校验，让旧版客户端在安全范围内仍能只读打开新库。
- **随时可整库迁出**。内置符合 RFC 8493 标准的 BagIt 归档导出，提供不依赖任何专属软件的长期保存方案。

---

## 2. `.trovelib` 目录结构与白名单

一个合法的 `.trovelib` 托管包根目录只允许包含以下五类条目。

```text
MyLibrary.trovelib/
├── manifest.json                         # 容器头：格式版本、读取下限、能力表与库标识
├── catalog.sqlite                        # 权威元数据与关系目录（SQLite Schema v4 STRICT）
├── media/                                # 原件、复合伴生文件与 APFS CoW 版本链
│   └── <shard2>/                         # 256 桶均匀分片（00 到 ff，取 SHA-1(asset_id)[0]）
│       ├── <asset_id>__<stem>.<ext>      # 主媒体原件
│       └── <asset_id>__rev_<hlc_b32>__<stem>.<ext>
├── attachments/                          # 随库同步的轻量附件与预留扩展目录
│   ├── previews/                         # 自定义封面与手动预览图
│   ├── sync-leases/                      # 多机协作软租约
│   ├── web_archives/                     # 高保真离线网页归档
│   ├── oplog/                            # 预留：后续版本单写者因果日志
│   ├── vault/                            # 预留：后续版本加密容器
│   └── parity/                           # 预留：后续版本纠删校验块
└── .stignore                             # Syncthing 与网盘同步忽略规则
```

### 2.1 分桶与命名规则

- **256 桶防目录膨胀**。主媒体与历史版本按资产 `id` 的 SHA-1 首字节落入 `media/00/` 至 `media/ff/`，保证 50 万条素材规模下单目录文件数依然均衡。
- **附件子目录白名单**。`attachments/` 识别 `previews`、`sync-leases`、`web_archives`、`oplog`、`vault`、`parity` 六个子目录。后三项在 v1.0.0 即已纳入白名单，体检工具不会把后续版本写入的日志、加密卷或校验文件误判为孤儿垃圾。
- **同步忽略文件**。新建 `.trovelib` 时自动生成 `.stignore`，排除 `*.sqlite-shm`、`*.sqlite-wal`、`*.sqlite-journal`、`*.tmp`、`.*.tmp-*` 与 `.DS_Store`。

### 2.2 SQLite 连接参数契约

任何读写 `catalog.sqlite` 的工具，在打开连接后须立即执行以下设置。

```sql
-- 默认本地高性能模式（WAL）
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA fullfsync = OFF;
PRAGMA checkpoint_fullfsync = OFF;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
```

若资源库位于 iCloud Drive、Syncthing 或其他网盘同步目录并开启了 Sync-Safe 模式，须先截断日志再切回单文件模式。

```sql
PRAGMA wal_checkpoint(TRUNCATE);
PRAGMA journal_mode = DELETE;
PRAGMA synchronous = NORMAL;
PRAGMA fullfsync = OFF;
PRAGMA checkpoint_fullfsync = OFF;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
```

当检测到云盘同步冲突副本或进入前向兼容只读态时，连接强制附加 `PRAGMA query_only = ON;`。

---

## 3. `manifest.json` 与前向只读降级

根目录下的 `manifest.json` 使用 UTF-8 编码，描述资源库的身份、版本与能力边界。

```json
{
  "format_version": 4,
  "min_reader_schema": 4,
  "capabilities": [
    "schema_v4",
    "open_enums",
    "sync_tombstones",
    "revisions_hlc",
    "attachments_reserved_v1"
  ],
  "library_id": "trv_0193f2a4-8c1e-7a9b-b210-6e4f9c2a1088",
  "mode": "managed",
  "name": "Studio Archive",
  "created_at_ms": 1765123200000,
  "app_version": "1.0.0"
}
```

### 3.1 字段定义

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `format_version` | 整数 | 当前容器格式版本，Trove 1.0 固定写入 `4`。 |
| `min_reader_schema` | 可选整数 | 允许只读打开此库的最低客户端 Schema 版本。 |
| `capabilities` | 字符串数组 | 当前库已启用的结构特性标签，供客户端协商能力。 |
| `library_id` | 字符串 | 创建时生成的不可变全局标识，格式为 `trv_<uuidv7>`，用于绑定库外缓存与锁。 |
| `mode` | 字符串 | 托管包固定为 `managed`。 |
| `name` | 字符串 | 资源库显示名称。 |
| `created_at_ms` | 整数 | 创建时间，Unix 毫秒时间戳。 |
| `app_version` | 字符串 | 最近写入或创建该清单的客户端版本号。 |

### 3.2 升级前热备与前向只读规则

1. **老库升级必先热备**。当客户端打开 `user_version` 为 `1`、`2` 或 `3` 的历史库时，先执行 `VACUUM INTO` 在库外 `STATE_DIR/backups/` 生成完整快照，校验备份文件非空后，才在单个 `BEGIN IMMEDIATE` 事务中升至 Schema v4。
2. **高版本库自动只读降级**。当客户端遇到 `PRAGMA user_version > 4` 的新库时，同时读取 `manifest.json` 中的 `min_reader_schema` 与 `library_meta` 表中的同名键，取二者较大值作为有效下限。如果 `library_meta` 记录的 `schema_version` 小于数据库实际 `user_version`，说明表内下限已过时，客户端须忽略它并按严格保护处理。
3. **判定结果**。若有效 `min_reader_schema <= 4`，客户端自动切入 `PRAGMA query_only = ON` 只读预览态，开放浏览与检索并禁用写入。若无合法下限或下限高于 `4`，客户端必须拒绝打开并提示升级，绝不静默改写未知结构。

---

## 4. Schema v4 `STRICT` 表结构与放宽枚举

`catalog.sqlite` 在 v1.0.0 中设定 `PRAGMA user_version = 4`。所有核心表与扩展表均启用 SQLite `STRICT` 严格类型约束，并开启外键级联。

### 4.1 资产主表与三维分类

`assets` 表保存每条素材的身份、物理位置、内容摘要与正交分类。

- **身份与物理定位**：`id`、`root_id`、`rel_path`、`fs_dev`、`fs_ino`、`file_mtime_ns`，联合约束 `UNIQUE(root_id, rel_path)`。
- **双级内容寻址哈希**：`content_prefix_sha1` 保存 20 字节前缀摘要，`content_sha256` 保存 32 字节全文摘要，支撑零重哈希精确查重与静默位腐检测。
- **正交三维分类**：`domain` 对应 8 大资产域，`representation` 区分原子、复合、虚拟与引用四种载体。`subtype` 与 `card_grammar` 描述子类型和版式，`traits` 与 `traits_ext` 共同提供 128 位能力特征。
- **视觉与媒体属性**：`width`、`height`、`size_bytes`、`duration_sec`、`focal_x`、`focal_y`、`dominant_rgb`、`palettes_json`、`color_profile`、`rotation_deg`。

### 4.2 Schema v4 新增表结构

Schema v4 在既有 v1 至 v3 表基础上新增六张带严格外键的表。它们覆盖图集连线、跨模态摘录与外链、分支轨迹、档案存证与同步墓碑。

```sql
-- 1. 情绪板连线（随库同步，取代旧版单机 JSON）
CREATE TABLE IF NOT EXISTS moodboard_edges (
    id              TEXT PRIMARY KEY,
    board_id        TEXT NOT NULL REFERENCES moodboards(id) ON DELETE CASCADE,
    from_node_id    TEXT NOT NULL REFERENCES moodboard_nodes(id) ON DELETE CASCADE,
    to_node_id      TEXT NOT NULL REFERENCES moodboard_nodes(id) ON DELETE CASCADE,
    relation_kind   TEXT NOT NULL DEFAULT 'related' CHECK (length(relation_kind) > 0),
    label           TEXT NOT NULL DEFAULT '',
    color_hex       TEXT NOT NULL DEFAULT '#38BDF8',
    sync_asset_link INTEGER NOT NULL DEFAULT 1,
    updated_at_ms   INTEGER NOT NULL
) STRICT;

-- 2. 统一资产引用（局部摘录与外部工程反链）
CREATE TABLE IF NOT EXISTS asset_refs (
    id             TEXT PRIMARY KEY,
    asset_id       TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    ref_kind       TEXT NOT NULL CHECK (length(ref_kind) > 0),
    target_uri     TEXT NOT NULL,
    title          TEXT NOT NULL DEFAULT '',
    anchor_json    TEXT,
    note           TEXT NOT NULL DEFAULT '',
    verified_at_ms INTEGER NOT NULL DEFAULT 0,
    updated_at_ms  INTEGER NOT NULL
) STRICT;

-- 3. 可分支视觉轨迹
CREATE TABLE IF NOT EXISTS visual_trails (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    description   TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE IF NOT EXISTS trail_steps (
    id             TEXT PRIMARY KEY,
    trail_id       TEXT NOT NULL REFERENCES visual_trails(id) ON DELETE CASCADE,
    parent_step_id TEXT REFERENCES trail_steps(id) ON DELETE SET NULL,
    asset_id       TEXT REFERENCES assets(id) ON DELETE CASCADE,
    ref_id         TEXT REFERENCES asset_refs(id) ON DELETE SET NULL,
    anchor_uri     TEXT NOT NULL DEFAULT '',
    note           TEXT NOT NULL DEFAULT '',
    sort_order     INTEGER NOT NULL DEFAULT 0,
    created_at_ms  INTEGER NOT NULL
) STRICT;

-- 4. 档案固定性与 C2PA 存证状态
CREATE TABLE IF NOT EXISTS asset_preservation (
    asset_id            TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    member_id           TEXT NOT NULL DEFAULT '',
    preservation_tier   INTEGER NOT NULL DEFAULT 0,
    last_scrub_at_ms    INTEGER NOT NULL DEFAULT 0,
    last_scrub_status   TEXT NOT NULL DEFAULT 'pending' CHECK (length(last_scrub_status) > 0),
    parity_rel_path     TEXT,
    parity_redundancy   INTEGER NOT NULL DEFAULT 0,
    c2pa_trust_status   TEXT NOT NULL DEFAULT 'none' CHECK (length(c2pa_trust_status) > 0),
    c2pa_verified_at_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (asset_id, member_id)
) STRICT;

-- 5. 结构化实体与删边墓碑
CREATE TABLE IF NOT EXISTS sync_tombstones (
    entity_type TEXT NOT NULL,
    entity_id   TEXT NOT NULL,
    edge_key    TEXT NOT NULL DEFAULT '',
    hlc         TEXT NOT NULL,
    PRIMARY KEY (entity_type, entity_id, edge_key)
) STRICT;
```

同时新增删除触发器 `trg_assets_delete_cleanup_workflow_kv`，删除资产时自动清理 `workflow_kv` 中以该资产为键的 `watch_stats`、`video_bookmarks` 与 `font_activated` 记录，避免孤儿键堆积。

### 4.3 放宽枚举与按需 FTS5 原则

- **放宽数据库层硬枚举**。`asset_payloads.payload_kind`、`asset_text_content.source_kind`、`asset_links.link_kind` 以及 v4 新表的类型列，均不再在 SQLite `CHECK` 中写死枚举清单，统一改为 `CHECK (length(col) > 0)`。具体取值合法性由应用写层把关。未来增加新的载荷、引用或溯源状态时，不必重建旧表。
- **按需创建全文索引**。少于 50,000 条资产的库默认不创建 `fts_assets` 虚表，避免写放大与体积膨胀。满 50,000 条后按需建立 `trigram` 索引。少于 3 个字符的短词始终回退内存与冷文本检索，保证单双字中文零漏检。
- **约束 `workflow_kv` 用途**。`workflow_kv` 仅存轻量工作区偏好、书签与私密目录标记。高频易失的 AI 提案与代理租约必须留在库外沙盒，不进 `catalog.sqlite`。

---

## 5. APFS CoW 版本链规范

托管包把每个历史版本作为一条 `role = 'revision'`、`is_primary = 0` 的记录存入 `asset_members`，不单独建表，也不增加主墙查询负担。

### 5.1 无冲突 HLC 文件命名

自 v1.0.0 起，新建版本文件统一采用以下相对路径。

```text
media/<shard2>/<asset_id>__rev_<hlc_b32>__<stem>.<ext>
```

其中 `<hlc_b32>` 是 24 位定宽、字典序严格单调的 Crockford Base32 混合逻辑时钟编码，由三段拼接而成。

| 段位 | 位数与编码长度 | 含义 |
| --- | --- | --- |
| 物理时间 | 48 位 / 10 字符 | Unix 毫秒时间戳。 |
| 逻辑计数 | 16 位 / 4 字符 | 同一毫秒内的单调递增值。 |
| 节点标识 | 48 位 / 10 字符 | 生成该版本的设备或实例标识。 |

这种编码对大小写不敏感的 APFS 文件系统安全，多台 Mac 同时离线创建版本也不会撞名。读取器同时向下兼容历史格式 `<shard2>/<asset_id>__rev<N>__<stem>.<ext>`。

### 5.2 写入、外部编辑与还原约定

- **零占盘克隆优先**。在 APFS 卷上调用 `clonefile(2)` 生成写时复制快照，新增块占用接近零。跨卷或非 APFS 卷自动回退 64 KiB 恒定内存流式复制。
- **外部编辑留底与哈希刷新**。从外部编辑器打开托管原件前，系统自动留存来源为 `pre_edit` 的版本快照。保存回写后立刻重算并刷新主表 `content_sha256`，确保初版可回滚且后续位腐体检不会误报。
- **可撤销还原**。还原任意历史版本前，默认先留存一条 `pre_restore` 快照。随后通过临时克隆加原子 `rename(2)` 交换原件，并在 `undo_log` 中写入完整回退记录。
- **原位模式禁写**。In-Place 原位库与只读冲突态强制拒绝创建、还原或删除版本链，绝不向用户本地文件夹写入额外文件。

---

## 6. In-Place 原位零污染约定

直接挂载本地文件夹时，Trove 把用户目录视为只读主权边界，遵守四条约束。

1. **目录内零私有文件**。不写入数据库、不生成 `.trove` 配置、不落盘缩略图或隐藏缓存。权威 `catalog.sqlite`、库外附件与注册表全部存放在 `STATE_DIR/inplace/<library_id>/` 下。
2. **移动改名保留身份**。扫描对账以文件系统 `(fs_dev, fs_ino)` 结合 8 KiB 前缀 SHA-1 识别同一文件。你在访达里重命名或跨子目录移动作品，评分、标签、注释与关联依然跟着走。
3. **克制的删改保护**。按下 `⌘⌫` 默认只从索引隐藏，不碰磁盘文件。物理移至废纸篓需要二次确认，只调用系统废纸篓接口，卷不支持时直接报错中止，绝不降级为永久删除。重命名默认仅改库内别名，物理目录树维持只读。
4. **冲突扫描严守库外**。云盘冲突检查只扫描 `STATE_DIR/inplace/<library_id>/`。用户目录里原有的冲突文件不会误锁整个库，冲突化解也绝不触碰原盘作品。只有在用户显式选择 `xmp_mode = "readwrite"` 时，才按 Adobe 与 IPTC 标准原子读写同行 `.xmp` 侧车文件。

---

## 7. 库外 `STATE_DIR` 边界

库外派生目录默认位于 `~/Library/Application Support/Trove/`，可通过环境变量 `TROVE_STATE_DIR` 重定向。所有与具体资源库相关的文件均按不可变 `library_id` 分目录存放。

| 分类 | 子目录或文件 | 用途说明 | Time Machine |
| --- | --- | --- | :---: |
| **权威与恢复状态** | `inplace/<library_id>/`、`inplace_registry.json` | 原位库目录、附件与卷注册表 | 保留 |
| **热备与快照** | `backups/`、`snapshots/<library_id>/` | Schema 升级前 `VACUUM INTO` 热备与手动快照 | 保留 |
| **隐私与规则** | `vault-folders/`、`watch-rules/`、`cap-keys.json` | 旧库私密映射、监视规则与 `0o600` 能力密钥 | 保留 |
| **本地通信与沙盒** | `trove-bus.sock`、`agent-sandbox/<library_id>.sqlite`、`ingest-runtime.json` | 同用户 `0o600` UDS 总线、AI 提案沙盒与本地发现 | 排除 |
| **跨进程写锁** | `locks/<library_id>.lock` | 主程序、CLI 与 MCP 共用的排他 `flock` 文件锁 | 排除 |
| **视觉与检索缓存** | `thumbcache/`、`semantic/`、`facecache/`、`phash/`、`spotlight/` | ASTC 分页图集、`mmap` 向量索引、感知哈希与 Spotlight 状态 | 排除 |
| **模型与诊断** | `models/`、`tmp/launch_sentinel`、`logs/`、`extension/` | 端侧 CoreML 模型、启动哨兵、日志与扩展解压包 | 排除 |

任何标为排除的目录在删除后均可自动重建，不会造成用户元数据丢失。

---

## 8. RFC 8493 BagIt 脱机逃生舱规范

执行 `trove export --format bagit` 或 MCP `export_bagit` 时，Trove 会把整个资源库导出为一个完全自包含、符合 RFC 8493 v1.0 标准的归档目录。

```text
Archive-2026-12-08.bagit/
├── bagit.txt                        # BagIt-Version: 1.0 + UTF-8 声明
├── bag-info.txt                     # 归档摘要、Payload-Oxum 与 Trove-Merkle-Root
├── manifest-sha256.txt              # data/ 下全部载荷文件的 SHA-256 清单
├── tagmanifest-sha256.txt           # 顶层标签与清单文件的 SHA-256 校验值
└── data/
    ├── media/<人类可读目录>/...      # 按原始目录树摆放的媒体原件与伴生文件
    ├── revisions/<asset_id>/...     # 完整的历史版本链文件
    ├── catalog-export.jsonl         # 无损流式元数据（每行一条 JSON 记录）
    ├── premis-events.jsonl          # PREMIS 3.0 固定性与溯源事件账本
    └── index.html                   # 零外链单文件离线画廊，浏览器直接打开
```

### 8.1 元数据、验真与隐私保证

- **完整无损的 JSONL 清单**。`data/catalog-export.jsonl` 以流式逐行导出 `library`、`folder`、`asset`、`tag`、`asset_link`、`moodboard`、`moodboard_edge`、`asset_ref`、`visual_trail` 与 `preservation` 十类记录，保留注释、评分、AI 提示词、OCR、转写字幕与 C2PA 摘要。
- **标准标签与默克尔根**。`bag-info.txt` 写入 `Source-Organization`、`Bagging-Date`、`External-Identifier`、`Payload-Oxum` 以及按字典序清单算出的 `Trove-Merkle-Root`，单行校验值即可验证整包完整性。
- **真正脱离网络与软件**。`data/index.html` 内联全部样式与脚本，不包含任何外部 `http://` 或 `https://` 链接，双击即可在任意浏览器中离线检索与翻阅。
- **默认隔离私密空间**。导出默认跳过全部私密文件夹、子目录与受控资产，做到零字节与零元数据写入。只有在命令行显式传入 `--include-vault` 时，才会纳入私密内容。
- **独立核验**。任意兼容 RFC 8493 的归档工具，或直接在包根目录运行 `shasum -a 256 -c manifest-sha256.txt`，都可在没有 Trove 的环境下完成全量校验。
