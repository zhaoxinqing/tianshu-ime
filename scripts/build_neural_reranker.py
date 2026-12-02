#!/usr/bin/env python3
"""Download and convert uer/gpt2-distil-chinese-cluecorpussmall into a compact
INT8 mmap-ready Migala Neural LM bundle (text-reranker-zh-int8.zip).

Requires only Python 3.10+ and NumPy (no PyTorch installation required: reads
PyTorch zip checkpoints directly).
"""
from __future__ import annotations

import argparse
import io
import json
import os
import pickle
import struct
import sys
import urllib.request
import zipfile
import zlib
from pathlib import Path

import numpy as np

MODEL_REPO = "uer/gpt2-distil-chinese-cluecorpussmall"
DEFAULT_HF_ENDPOINT = os.environ.get("HF_ENDPOINT", "https://huggingface.co").rstrip("/")
MAGIC = b"MGLMLM1\0"
FORMAT_VERSION = 1
MAX_CTX = 64


class _StorageRef:
    def __init__(self, key: str, dtype: np.dtype, size: int):
        self.key = key
        self.dtype = dtype
        self.size = size


def _rebuild_tensor_v2(storage: _StorageRef, offset: int, shape: tuple[int, ...], stride: tuple[int, ...], *_args):
    return (storage, offset, shape, stride)


class _TorchUnpickler(pickle.Unpickler):
    def persistent_load(self, pid):
        # ('storage', storage_type_class, key, location, size)
        _, storage_cls, key, _loc, size = pid
        name = storage_cls.__name__
        dtype = {
            "FloatStorage": np.dtype("<f4"),
            "HalfStorage": np.dtype("<f2"),
            "LongStorage": np.dtype("<i8"),
            "IntStorage": np.dtype("<i4"),
            "ByteStorage": np.dtype("<u1"),
        }[name]
        return _StorageRef(key, dtype, size)

    def find_class(self, module: str, name: str):
        if module == "torch._utils" and name == "_rebuild_tensor_v2":
            return _rebuild_tensor_v2
        if module == "torch":
            return type(name, (), {})
        if module == "collections" and name == "OrderedDict":
            from collections import OrderedDict
            return OrderedDict
        return super().find_class(module, name)


def load_pytorch_state_dict(bin_path: Path) -> dict[str, np.ndarray]:
    with zipfile.ZipFile(bin_path, "r") as zf:
        pkl_name = next(n for n in zf.namelist() if n.endswith("/data.pkl") or n == "data.pkl")
        prefix = pkl_name.rsplit("/", 1)[0] if "/" in pkl_name else ""
        raw_dict = _TorchUnpickler(io.BytesIO(zf.read(pkl_name))).load()
        tensors: dict[str, np.ndarray] = {}
        storage_cache: dict[str, bytes] = {}
        for k, v in raw_dict.items():
            if not isinstance(v, tuple) or len(v) != 4:
                continue
            storage, offset, shape, stride = v
            data_path = f"{prefix}/data/{storage.key}" if prefix else f"data/{storage.key}"
            if data_path not in storage_cache:
                storage_cache[data_path] = zf.read(data_path)
            buf = storage_cache[data_path]
            arr = np.frombuffer(buf, dtype=storage.dtype)
            numel = int(np.prod(shape)) if shape else 1
            sub = arr[offset : offset + numel].reshape(shape)
            tensors[k] = sub.astype(np.float32, copy=True)
        return tensors


def download(url: str, dest: Path) -> Path:
    if dest.is_file() and dest.stat().st_size > 0:
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    print(f"Downloading {url} -> {dest} ...")
    req = urllib.request.Request(url, headers={"User-Agent": "migala-ime-builder/1.1"})
    with urllib.request.urlopen(req, timeout=120) as resp, open(tmp, "wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        done = 0
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)
            done += len(chunk)
            if total > 0 and (done == total or done % (20 * 1024 * 1024) < 1024 * 1024):
                print(f"  {done / (1024 * 1024):.1f} / {total / (1024 * 1024):.1f} MB")
    tmp.replace(dest)
    return dest


def select_pruned_vocab(orig_vocab: list[str], chars_tsv: Path) -> list[int]:
    """Keep special tokens, all characters present in Migala's chars.tsv, plus
    single-character CJK/ASCII/punctuation tokens from the original GPT-2 vocab."""
    migala_chars: set[str] = set()
    if chars_tsv.is_file():
        for line in chars_tsv.read_text(encoding="utf-8").splitlines():
            if line and not line.startswith("#"):
                migala_chars.add(line.split("\t", 1)[0])

    keep: list[int] = []
    for idx, tok in enumerate(orig_vocab):
        if tok in ("[PAD]", "[UNK]", "[CLS]", "[SEP]", "[MASK]"):
            keep.append(idx)
        elif len(tok) == 1 and tok in "\r\n\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029":
            continue
        elif tok in migala_chars:
            keep.append(idx)
        elif len(tok) == 1:
            cp = ord(tok)
            if 0x20 <= cp <= 0x7E or 0x3000 <= cp <= 0x303F or 0xFF00 <= cp <= 0xFFEF or 0x4E00 <= cp <= 0x9FFF:
                keep.append(idx)
    return keep


def quantize_rows_int8(mat: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Per-row symmetric INT8 quantization: mat [R, C] -> (scales [R] f32, q [R, C] i8)."""
    assert mat.ndim == 2
    max_abs = np.max(np.abs(mat), axis=1).astype(np.float32)
    scales = np.where(max_abs > 1e-12, max_abs / 127.0, 1.0).astype(np.float32)
    q = np.clip(np.round(mat / scales[:, None]), -127, 127).astype(np.int8)
    return scales, q


def build_mglm(
    config: dict,
    tensors: dict[str, np.ndarray],
    orig_vocab: list[str],
    keep_indices: list[int],
) -> tuple[bytes, list[str], dict]:
    n_layer = int(config["n_layer"])
    n_head = int(config["n_head"])
    n_embd = int(config["n_embd"])
    n_inner = int(config.get("n_inner") or (4 * n_embd))
    ln_eps = float(config.get("layer_norm_epsilon", 1e-5))

    pruned_vocab = [orig_vocab[i] for i in keep_indices]
    vocab_size = len(pruned_vocab)
    cls_id = pruned_vocab.index("[CLS]")
    unk_id = pruned_vocab.index("[UNK]")

    wte_full = tensors["transformer.wte.weight"]  # [21128, 768]
    wte = wte_full[keep_indices, :]  # [vocab_size, 768]
    wpe = tensors["transformer.wpe.weight"][:MAX_CTX, :].astype(np.float32)  # [64, 768]

    payload = bytearray()

    def write_f32(arr: np.ndarray):
        payload.extend(np.ascontiguousarray(arr, dtype="<f4").tobytes())

    def write_i8(arr: np.ndarray):
        payload.extend(np.ascontiguousarray(arr, dtype="i1").tobytes())

    wte_scales, wte_q = quantize_rows_int8(wte)
    write_f32(wte_scales)
    write_i8(wte_q)
    write_f32(wpe)

    for layer in range(n_layer):
        p = f"transformer.h.{layer}"
        write_f32(tensors[f"{p}.ln_1.weight"])
        write_f32(tensors[f"{p}.ln_1.bias"])

        # HF GPT2 Conv1D weights are [in_features, out_features] -> transpose to [out, in] row-major!
        for name in ["attn.c_attn", "attn.c_proj"]:
            write_f32(tensors[f"{p}.{name}.bias"])
            w_t = tensors[f"{p}.{name}.weight"].T  # [out, in]
            s, q = quantize_rows_int8(w_t)
            write_f32(s)
            write_i8(q)

        write_f32(tensors[f"{p}.ln_2.weight"])
        write_f32(tensors[f"{p}.ln_2.bias"])

        for name in ["mlp.c_fc", "mlp.c_proj"]:
            write_f32(tensors[f"{p}.{name}.bias"])
            w_t = tensors[f"{p}.{name}.weight"].T  # [out, in]
            s, q = quantize_rows_int8(w_t)
            write_f32(s)
            write_i8(q)

    write_f32(tensors["transformer.ln_f.weight"])
    write_f32(tensors["transformer.ln_f.bias"])

    ln_eps_bits = struct.unpack("<I", struct.pack("<f", ln_eps))[0]
    header_zero = struct.pack(
        "<8s10I16x",
        MAGIC,
        FORMAT_VERSION,
        vocab_size,
        MAX_CTX,
        n_embd,
        n_head,
        n_layer,
        n_inner,
        cls_id,
        unk_id,
        ln_eps_bits,
    )
    # Place crc32 at bytes [48..52]
    assert len(header_zero) == 64
    crc = zlib.crc32(header_zero)
    crc = zlib.crc32(payload, crc) & 0xFFFFFFFF
    header = header_zero[:48] + struct.pack("<I", crc) + header_zero[52:]

    manifest = {
        "modelId": "uer-gpt2-distil-zh-int8-v1",
        "name": "中文语义重排 (GPT2-Distil INT8)",
        "architecture": "gpt2-causal-int8",
        "quantization": "int8",
        "contextLength": MAX_CTX,
        "vocabSize": vocab_size,
        "nLayer": n_layer,
        "nHead": n_head,
        "nEmbd": n_embd,
        "version": FORMAT_VERSION,
        "source": MODEL_REPO,
    }
    return bytes(header) + bytes(payload), pruned_vocab, manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path, default=Path("/tmp/migala-neural-lm-cache"))
    parser.add_argument("--chars-tsv", type=Path, default=Path("shared-assets/dict_src/chars.tsv"))
    parser.add_argument("--hf-base", default=f"{DEFAULT_HF_ENDPOINT}/{MODEL_REPO}/resolve/main")
    parser.add_argument("--output-zip", type=Path, required=True)
    args = parser.parse_args()

    hf_base = args.hf_base.rstrip("/")
    cfg_path = download(f"{hf_base}/config.json", args.cache_dir / "config.json")
    vocab_path = download(f"{hf_base}/vocab.txt", args.cache_dir / "vocab.txt")
    bin_path = download(f"{hf_base}/pytorch_model.bin", args.cache_dir / "pytorch_model.bin")

    config = json.loads(cfg_path.read_text(encoding="utf-8"))
    # Split strictly on '\n' (NOT str.splitlines(), which breaks on BERT's \u2028 token and shifts all CJK IDs!).
    raw_vocab = vocab_path.read_text(encoding="utf-8")
    if raw_vocab.endswith("\n"):
        raw_vocab = raw_vocab[:-1]
    orig_vocab = raw_vocab.split("\n")
    expected_vocab = int(config["vocab_size"])
    if len(orig_vocab) != expected_vocab:
        raise ValueError(f"vocab.txt line count {len(orig_vocab)} != config vocab_size {expected_vocab}")
    keep_indices = select_pruned_vocab(orig_vocab, args.chars_tsv)
    print(f"Pruned vocab: {len(orig_vocab)} -> {len(keep_indices)} tokens")

    print("Loading FP32 checkpoint tensors...")
    tensors = load_pytorch_state_dict(bin_path)
    print(f"Loaded {len(tensors)} tensors; quantizing to INT8 MGLM...")
    mglm_bytes, pruned_vocab, manifest = build_mglm(config, tensors, orig_vocab, keep_indices)
    print(f"Built model.int8.mglm: {len(mglm_bytes) / (1024 * 1024):.2f} MB")

    args.output_zip.parent.mkdir(parents=True, exist_ok=True)
    tmp_zip = args.output_zip.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        zf.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        zf.writestr("vocab.txt", "\n".join(pruned_vocab) + "\n")
        zf.writestr("model.int8.mglm", mglm_bytes)
    tmp_zip.replace(args.output_zip)
    print(f"Wrote {args.output_zip} ({args.output_zip.stat().st_size / (1024 * 1024):.2f} MB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
