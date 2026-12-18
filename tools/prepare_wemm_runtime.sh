#!/bin/bash
# Build outside the app. No models, llama libraries or build dependencies are bundled.
set -euo pipefail
umask 077
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"
command -v cmake >/dev/null || { echo '请先安装 CMake / Install CMake first: https://cmake.org/download/'; exit 1; }
root="${TROVE_STATE_DIR:-$HOME/Library/Application Support/Trove}/runtimes/wemm-v1"
mkdir -p "$root"
stage=$(mktemp -d "$root/build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cd "$stage"
base=https://huggingface.co/tencent/WeMM-Embedding-4B-GGUF/resolve/a04cabbcab0932a59ea7542a7cba1ac5b215262e/runtime
while read -r hash file; do
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 "$base/$file" -o "$file"
    echo "$hash  $file" | shasum -a 256 -c -
done <<'FILES'
d01c36fafd8a4a8a370c02a5dd07cf43e525a6f1e8403ebfa1b53d2513753678 CMakeLists.txt
c9df45cd71069f8988e3dfab8aba0e9bdc0c7dac283f56e191b93cc68589ebdd native_video.h
89df1a0763d4e798f94de07ea496fc2e4e1e43a4305300a37dc64f929ee9e341 native_worker.cpp
7498fe34735e20a2b7fe2e38d6450e3562e5f6f69b5866e9deaefe1a80f3241a worker.cpp
FILES
# The final <embedding> token has the highest position (sequence 0). LAST selects
# its projected vector without also evaluating the vocabulary head for every row.
# Fit a 768px square frame (24x24 image tokens plus the prompt) in one prefill.
# mtmd already hashes each file before decoding it. Reuse only byte-identical
# frames, retaining their original weight in the caller's three-frame mean.
# Cache 16 hashes and replies per worker, never images, paths or query strings.
# Keep the worker resident, with one independent JSON request/response per line.
sed -i '' -e '/const auto request = json::parse(std::cin);/d' \
    -e 's/int batch = 512;/int batch = 640;/' \
    -e 's/LLAMA_POOLING_TYPE_NONE/LLAMA_POOLING_TYPE_LAST/' \
    -e 's/llama_get_embeddings_ith(ctx, -1)/llama_get_embeddings_seq(ctx, 0)/' \
    -e 's/std::vector<int8_t> out(count, 0);/std::vector<int8_t> out(count, 1);/' \
    -e '/out.back() = offset + count == total;/d' \
    -e '/^#include <algorithm>/a\
#include <deque>
' \
    -e '/const auto \& content = request.at("content");/a\
    static std::deque<std::pair<std::string, json>> recent;\
    std::string frame_hash;
' \
    -e '/image.set_id("image");/i\
            if (content.size() == 1) {\
                if (const auto * id = mtmd_bitmap_get_id(image.ptr.get()); id && *id) {\
                    frame_hash = id;\
                    for (const auto & hit : recent) if (hit.first == frame_hash) return hit.second;\
                }\
            }
' \
    -e '/^    json result{{"dimension"/a\
    if (!frame_hash.empty() && !args.trace) {\
        recent.emplace_back(std::move(frame_hash), result);\
        if (recent.size() > 16) recent.pop_front();\
    }
' \
    -e '/if (request.is_array()) {/,/^        }$/c\
        std::string line;\
        while (std::getline(std::cin, line)) {\
            try {\
                std::cout << embed(json::parse(line), args, vision.get(), ctx.get(), vocab, table, hidden).dump() << std::endl;\
            } catch (const std::exception \&e) {\
                std::cout << json{{"error", e.what()}}.dump() << std::endl;\
            }\
        }
' native_worker.cpp
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF
cmake --build build --target wemm-native-embed --parallel 4
build/bin/wemm-native-embed --help
mv build/bin/wemm-native-embed "$root/wemm-native-embed"
