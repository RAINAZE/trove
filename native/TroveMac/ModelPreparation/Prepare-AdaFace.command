#!/bin/bash
set -euo pipefail
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$(dirname "$0")"
echo 'AdaFace ViT KP-RPE WebFace4M · https://huggingface.co/minchul/cvlface_adaface_vit_base_kprpe_webface4m'
echo '授权条款 / Terms: https://github.com/mk-minchul/AdaFace#license'
echo '仅供已获授权的用途。商业使用需另行许可。Commercial use requires a separate license.'
command -v uv >/dev/null || { echo '请先安装 uv / Install uv first: https://docs.astral.sh/uv/'; exit 1; }
read -r -p '下载并在本机转换？ Download and convert locally? [y/N] ' answer
[[ "$answer" == [yY] ]] || exit 0
exec uv run --no-project --python 3.12 prepare_kprpe.py
