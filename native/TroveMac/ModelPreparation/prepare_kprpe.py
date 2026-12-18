# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["coremltools==9.0", "torch==2.7.0", "numpy==2.2.6", "safetensors==0.8.0", "easydict==1.15"]
# ///
"""One-time, external conversion of CVLFace ViT Base KP-RPE WebFace4M.
Run with uv run --python 3.12. No Python component ships in Trove.
Consult the AdaFace and WebFace4M terms before use.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import coremltools as ct
from easydict import EasyDict
import numpy as np
from safetensors.torch import load_file
import torch

REV = "6530d73fb0af4d1d8287f31d559780c648ebd22a"
BASE = f"https://huggingface.co/minchul/cvlface_adaface_vit_base_kprpe_webface4m/resolve/{REV}"
STATE = Path(os.environ.get("TROVE_STATE_DIR", Path.home() / "Library/Application Support/Trove"))
PACK = STATE / "models/adaface-vit-kprpe-webface4m"
# Minimal upstream inference code only. Never load pickled weights, training
# scripts, the Hugging Face remote wrapper, or the optional CUDA installer.
SOURCES = {
    "config.json": "ca22195f34a1cdfec939543ca621b18aea42dab62373bd7be504bd9854576f4f",
    "models/vit_kprpe/vit.py": "43d32e885efdf071ac84965548b6ae05abd60960d21d25ea9bf36f467d0aef65",
    "models/vit_kprpe/rpe_options.py": "89b237db33d51039a4ffa005ff5e3e30a76b20c1c135af39b7c62a1cd9fa0ace",
    "models/vit_kprpe/RPE/__init__.py": "d10b8a67955ec765dc9c98f0b265317389a591d58653896cba8b98c3b38a20be",
    "models/vit_kprpe/RPE/KPRPE/dist.py": "90776a2f2b6a77608229b456a81271fccff93df8aa7566750aea25ff72dab4b6",
    "models/vit_kprpe/RPE/KPRPE/kprpe_shared.py": "30d374482c3921c6a90abcad4ea964a394b8a91de51283401f90fecf52361ce4",
    "models/vit_kprpe/RPE/KPRPE/relative_keypoints.py": "02f77f9ee001c4cea2e071d430e70ce5f9e7617c54258162a34a92b7f070bcf2",
}


def fetch(root, file, sha):
    path = root / file
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_file():
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() == sha:
                return path
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        partial = Path(tmp.name)
    try:
        subprocess.run(["/usr/bin/curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--retry", "3", f"{BASE}/{file}", "-o", str(partial)], check=True)
        with partial.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != sha:
                raise ValueError(f"SHA-256 mismatch: {file}")
        partial.replace(path)
    finally:
        partial.unlink(missing_ok=True)
    return path


def export(stage):
    for file, digest in SOURCES.items():
        fetch(stage, file, digest)
    weights = fetch(PACK / "raw", "model.safetensors",
                    "3c6d37ea874c2f38ffc9a7f0e9247efc994c3fb5c12d044759ac294e19d127f7")
    base = stage / "models/vit_kprpe"
    # Use upstream's pure tensor fallback. The optional extension is CUDA-only.
    rpe = base / "RPE/__init__.py"
    rpe.write_text("from .KPRPE import kprpe_shared\n\ndef build_rpe" +
                   rpe.read_text().split("def build_rpe", 1)[1])
    vit = base / "vit.py"
    vit.write_text(vit.read_text().replace(
        "from timm.models.layers import DropPath, to_2tuple, trunc_normal_",
        "from torch.nn.init import trunc_normal_\nfrom torch.nn.modules.utils import _pair as to_2tuple"))
    sys.path.insert(0, str(base.parent))
    from vit_kprpe.vit import VisionTransformerWithKPRPE
    config = json.loads((stage / "config.json").read_text())["conf"]
    net = VisionTransformerWithKPRPE(
        img_size=112, patch_size=8, num_classes=512, embed_dim=512, depth=24, mlp_ratio=3,
        num_heads=16, norm_layer="ln", mask_ratio=0, drop_path_rate=0,
        rpe_config=EasyDict(config["rpe_config"])).eval()
    net.load_state_dict({k.removeprefix("model.net."): v for k, v in load_file(weights).items()})
    torch.manual_seed(17)
    image = torch.rand(1, 3, 112, 112) * 2 - 1
    points = torch.tensor([[[.33, .46], [.66, .46], [.5, .64], [.37, .82], [.63, .82]]])
    with torch.no_grad():
        net(image, points)  # precompute the immutable 14x14 relative-position buckets
        traced = torch.jit.trace(net, (image, points), check_trace=False)
        converted = ct.convert(
            traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS15,
            inputs=[ct.TensorType(name="face", shape=image.shape, dtype=np.float32),
                    ct.TensorType(name="keypoints", shape=points.shape, dtype=np.float32)],
            outputs=[ct.TensorType(name="embedding", dtype=np.float32)])
        results = []
        for kp in (points, points + .045):
            ref = net(image, kp).numpy().ravel()
            out = converted.predict({"face": image.numpy(), "keypoints": kp.numpy()})["embedding"].ravel()
            cos = np.dot(out, ref) / (np.linalg.norm(out) * np.linalg.norm(ref))
            print(f"Core ML vs torch cosine {cos:.6f}")
            if out.shape != (512,) or not cos > .995:
                raise ValueError("KP-RPE conversion failed parity check")
            results.append(out)
        if np.allclose(*results):
            raise ValueError("Keypoint input was lost in conversion")
        compiled = PACK / "compiled/face.mlmodelc"
        compiled.parent.mkdir(exist_ok=True)
        shutil.copytree(converted.get_compiled_model_path(), stage / "face.mlmodelc")
        (stage / "face.mlmodelc").rename(compiled)
        print(compiled)


if __name__ == "__main__":
    PACK.mkdir(parents=True, exist_ok=True)
    if (PACK / "compiled/face.mlmodelc").exists():
        sys.exit("Already installed. Remove the model from Trove before reinstalling.")
    with tempfile.TemporaryDirectory(dir=PACK) as work:
        export(Path(work))
