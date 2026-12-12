# Trove LAN GPU Inference Worker (`worker/`)

面向 Windows / Linux 独显主机的独立异步推理服务（仅依赖 Python ≥ 3.10 标准库，支持 Docker 一键部署），承接 Trove 客户端外置卸载的：

- **VLM 结构化打标**（动态 Schema Prompt 编排 + 人工纠偏 Few-Shot 闭环）
- **受控词表产品自动分类**（Closed-set Taxonomy 白名单 + 3–5 张样图向量最近邻双路校验 + 低置信度 `needsReview` 路由）
- **视频智能抽帧去重**（`ffmpeg` 镜头切换抽帧 + 64-bit dHash 去重 + 最大帧数上限控制）
- **中文双阶段语义检索**（外置多语言高分 Embedding 召回 + Rerank 重排）
- **云端 API 自动降级**（本机 GPU 离线或超时时按策略自动切换云端 OpenAI/Gemini/DashScope 兼容接口）

## 快速启动

### 方式一：Docker Compose（推荐，Windows / Linux 通用）
```bash
cd worker
docker compose up -d --build
```

### 方式二：本机直接运行（无需 `pip install`）
```bash
TROVE_WORKER_TOKEN=my-secret \
TROVE_LOCAL_VLM_URL=http://127.0.0.1:11434/v1 \
TROVE_LOCAL_VLM_MODEL=qwen2.5vl:7b \
python3 -m worker.server
```

## 运行测试
```bash
python3 -m unittest worker/test_worker.py -v
```
