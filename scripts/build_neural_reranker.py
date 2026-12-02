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


# Curated conversational Chinese + Migala3 T9 Shuangpin heterophone/homophone confusion sets:
# (left_context, target_word, [same-code / homophone confusers])
MIGALA3_TRAIN_CONTRASTIVE: list[tuple[str, str, list[str]]] = [
    ("今天去医院", "挂号", ["挂好", "刮豪", "寡好"]),
    ("身体不舒服去医院", "看病", ["看并", "砍病", "堪病"]),
    ("参加下午的", "会议", ["回忆", "可以", "所以"]),
    ("明天早上要", "开会", ["开回", "凯辉", "慨悔"]),
    ("加一下我的", "微信", ["威胁", "唯一", "卫星"]),
    ("我已经把文件发到你", "微信", ["威胁", "唯一", "卫星"]),
    ("收到消息请回复", "好的", ["获得", "活的", "火的"]),
    ("没问题，那就这么定了，", "好的", ["获得", "活的", "火的"]),
    ("我已经下班准备", "回家", ["回答", "国家", "鬼话"]),
    ("太晚了早点", "回家", ["回答", "国家", "会话"]),
    ("请问这个问题你能", "回答", ["回家", "国家", "传达"]),
    ("这件事情必须", "通过", ["中国", "痛苦", "收获"]),
    ("我非常热爱", "中国", ["通过", "痛苦", "收获"]),
    ("今年秋天果园大丰收，满满的", "收获", ["中国", "通过", "说话"]),
    ("中午一起去食堂", "吃饭", ["示范", "侵犯", "稀饭"]),
    ("肚子饿了想点个", "外卖", ["买卖", "外媒", "完美"]),
    ("下午茶想喝一杯冰", "奶茶", ["耐查", "乃茶", "内查"]),
    ("早点休息吧，", "晚安", ["完案", "万安", "玩安"]),
    ("你今天真是", "辛苦", ["心苦", "新苦", "信苦"]),
    ("给你添了这么多", "麻烦", ["马贩", "麻翻", "码范"]),
    ("刚发的邮件我已经", "收到", ["受到", "手刀", "瘦到"]),
    ("打开手机扫一下这个", "二维码", ["二位吗", "耳闻吗"]),
    ("这款九宫格", "输入法", ["书如法", "数入法"]),
    ("习惯用九宫格打", "双拼", ["伤品", "商品", "上品"]),
    ("帮我看一下这个页面的", "布局", ["补救", "不久", "步局"]),
    ("手机没电了找个", "充电器", ["冲电器", "重电器"]),
    ("路上有点", "堵车", ["毒车", "赌车", "读车"]),
    ("出门记得带好", "手机", ["收集", "书记", "时机"]),
    ("我用手机给你发了条", "消息", ["谢谢", "学习", "休息"]),
    ("真的太感谢了，", "谢谢", ["消息", "学习", "休息"]),
    ("工作累了要注意", "休息", ["消息", "谢谢", "学习"]),
    ("每天坚持读书和", "学习", ["消息", "谢谢", "休息"]),
    ("这件事其实", "没关系", ["美关系", "每关系"]),
    ("不用客气，这都是小事，", "没事", ["美食", "美式", "每时"]),
    ("周末去成都品尝当地", "美食", ["没事", "美式", "每时"]),
    ("早上来一杯冰", "美式", ["没事", "美食", "每时"]),
    ("把这张照片发到", "朋友圈", ["朋友全", "捧友圈"]),
    ("我马上叫一辆车，正在", "打车", ["大车", "达车", "搭车"]),
    ("这个方案非常", "靠谱", ["考谱", "烤铺", "靠扑"]),
    ("所有测试都已经顺利", "搞定", ["高定", "告定", "稿定"]),
]

MIGALA3_VAL_CONTRASTIVE: list[tuple[str, str, list[str]]] = [
    ("挂专家号要先去医院", "挂号", ["挂好", "刮豪"]),
    ("通知大家两点准时去会议室参加", "会议", ["回忆", "可以"]),
    ("扫一扫添加他的", "微信", ["威胁", "唯一"]),
    ("好的我知道了，", "没问题", ["美问题", "每问题"]),
    ("太晚了快点打车", "回家", ["回答", "国家"]),
    ("法案最终在大会上获得", "通过", ["中国", "痛苦"]),
    ("忙了一整天真累，早点睡吧", "晚安", ["万安", "完案"]),
    ("谢谢你的帮忙，太感谢了", "不客气", ["捕客气", "步客气"]),
]


def _ln_forward(x: np.ndarray, w: np.ndarray, b: np.ndarray, eps: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    mean = x.mean(axis=-1, keepdims=True)
    diff = x - mean
    var = (diff * diff).mean(axis=-1, keepdims=True)
    inv_std = 1.0 / np.sqrt(var + eps)
    x_hat = diff * inv_std
    return x_hat * w + b, x_hat, inv_std


def _gelu_new(x: np.ndarray) -> np.ndarray:
    return 0.5 * x * (1.0 + np.tanh(np.sqrt(2.0 / np.pi) * (x + 0.044715 * x * x * x)))


def finetune_migala3_conversational(
    config: dict,
    tensors: dict[str, np.ndarray],
    pruned_vocab: list[str],
    keep_indices: list[int],
) -> None:
    """Contrastive margin + cross-entropy adaptation of the top Transformer block
    projection & final LayerNorm on conversational Mandarin + Migala3 confusion sets."""
    n_layer = int(config["n_layer"])
    n_head = int(config["n_head"])
    n_embd = int(config["n_embd"])
    head_dim = n_embd // n_head
    ln_eps = float(config.get("layer_norm_epsilon", 1e-5))

    tok2id = {t: i for i, t in enumerate(pruned_vocab)}
    cls_id = tok2id["[CLS]"]
    unk_id = tok2id["[UNK]"]
    wte = tensors["transformer.wte.weight"][keep_indices, :].astype(np.float32)  # [V, D]
    wpe = tensors["transformer.wpe.weight"][:MAX_CTX, :].astype(np.float32)

    last_l = n_layer - 1
    p_last = f"transformer.h.{last_l}"

    def forward_to_last_mlp(ids: list[int]) -> tuple[np.ndarray, np.ndarray]:
        """Run exact FP32 forward up to layer (n_layer-1) post-attention residual `x_attn`
        and MLP GELU activations `m_act` right before `mlp.c_proj`."""
        n = len(ids)
        x = wte[ids] + wpe[:n]
        mask = np.triu(np.ones((n, n), dtype=bool), 1)
        for l in range(n_layer):
            p = f"transformer.h.{l}"
            h1, _, _ = _ln_forward(x, tensors[f"{p}.ln_1.weight"], tensors[f"{p}.ln_1.bias"], ln_eps)
            qkv = h1 @ tensors[f"{p}.attn.c_attn.weight"] + tensors[f"{p}.attn.c_attn.bias"]
            q, k, v = np.split(qkv, 3, axis=-1)
            q = q.reshape(n, n_head, head_dim).transpose(1, 0, 2)
            k = k.reshape(n, n_head, head_dim).transpose(1, 0, 2)
            v = v.reshape(n, n_head, head_dim).transpose(1, 0, 2)
            att = (q @ k.transpose(0, 2, 1)) / np.sqrt(float(head_dim))
            att = np.where(mask, -1e9, att)
            att = np.exp(att - att.max(axis=-1, keepdims=True))
            att /= att.sum(axis=-1, keepdims=True)
            out = (att @ v).transpose(1, 0, 2).reshape(n, n_embd)
            x = x + (out @ tensors[f"{p}.attn.c_proj.weight"] + tensors[f"{p}.attn.c_proj.bias"])
            h2, _, _ = _ln_forward(x, tensors[f"{p}.ln_2.weight"], tensors[f"{p}.ln_2.bias"], ln_eps)
            m_act = _gelu_new(h2 @ tensors[f"{p}.mlp.c_fc.weight"] + tensors[f"{p}.mlp.c_fc.bias"])
            if l == last_l:
                return x.astype(np.float32), m_act.astype(np.float32)
            x = x + (m_act @ tensors[f"{p}.mlp.c_proj.weight"] + tensors[f"{p}.mlp.c_proj.bias"])
        raise RuntimeError("unreachable")

    def prep_dataset(items: list[tuple[str, str, list[str]]]):
        prepared = []
        for ctx, pos_word, neg_words in items:
            c_ids = [cls_id] + [tok2id.get(ch, unk_id) for ch in ctx]
            p_ids = [tok2id.get(ch, unk_id) for ch in pos_word]
            pos_cache = (*forward_to_last_mlp(c_ids + p_ids), len(c_ids), p_ids)
            neg_caches = []
            for nw in neg_words:
                n_ids = [tok2id.get(ch, unk_id) for ch in nw]
                neg_caches.append((*forward_to_last_mlp(c_ids + n_ids), len(c_ids), n_ids))
            prepared.append((pos_cache, neg_caches))
        return prepared

    print("Caching activations for Migala3 conversational contrastive adaptation...")
    train_data = prep_dataset(MIGALA3_TRAIN_CONTRASTIVE)
    val_data = prep_dataset(MIGALA3_VAL_CONTRASTIVE)

    w_proj0 = tensors[f"{p_last}.mlp.c_proj.weight"].astype(np.float32).copy()  # [3072, 768]
    b_proj0 = tensors[f"{p_last}.mlp.c_proj.bias"].astype(np.float32).copy()
    w_ln0 = tensors["transformer.ln_f.weight"].astype(np.float32).copy()
    b_ln0 = tensors["transformer.ln_f.bias"].astype(np.float32).copy()

    w_proj = w_proj0.copy()
    b_proj = b_proj0.copy()
    w_ln = w_ln0.copy()
    b_ln = b_ln0.copy()

    def seq_score_and_grad(x_attn: np.ndarray, m_act: np.ndarray, ctx_len: int, cand_ids: list[int], grad_scale: float):
        """Compute average log P(cand | ctx) and optionally accumulate gradients."""
        k_len = len(cand_ids)
        idx_slice = slice(ctx_len - 1, ctx_len - 1 + k_len)
        x_sub = x_attn[idx_slice]  # [K, D]
        m_sub = m_act[idx_slice]  # [K, 3072]
        h = x_sub + (m_sub @ w_proj + b_proj)  # [K, D]
        y, x_hat, inv_std = _ln_forward(h, w_ln, b_ln, ln_eps)
        logits = y @ wte.T  # [K, V]
        logits_shift = logits - logits.max(axis=-1, keepdims=True)
        exp_l = np.exp(logits_shift)
        probs = exp_l / exp_l.sum(axis=-1, keepdims=True)
        lsm = logits_shift - np.log(exp_l.sum(axis=-1, keepdims=True))
        avg_lp = float(sum(lsm[i, cid] for i, cid in enumerate(cand_ids))) / k_len
        if grad_scale == 0.0:
            return avg_lp, None
        # d(avg_lp)/d(logits)[i] = (one_hot(cid) - probs[i]) / K
        # For minimization loss L, dL/d(logits) = grad_scale * d(avg_lp)/d(logits)
        d_logits = -probs * (grad_scale / k_len)
        for i, cid in enumerate(cand_ids):
            d_logits[i, cid] += grad_scale / k_len
        d_y = d_logits @ wte  # [K, D]
        dw_ln = (d_y * x_hat).sum(axis=0)
        db_ln = d_y.sum(axis=0)
        dx_hat = d_y * w_ln
        # Backprop through LayerNorm
        d_h = inv_std * (
            dx_hat
            - dx_hat.mean(axis=-1, keepdims=True)
            - x_hat * (dx_hat * x_hat).mean(axis=-1, keepdims=True)
        )
        dw_proj = m_sub.T @ d_h
        db_proj = d_h.sum(axis=0)
        return avg_lp, (dw_proj, db_proj, dw_ln, db_ln)

    def evaluate(dataset) -> tuple[float, float]:
        wins = 0
        total = 0
        margins = []
        for pos_item, neg_items in dataset:
            ps, _ = seq_score_and_grad(*pos_item, 0.0)
            for ni in neg_items:
                ns, _ = seq_score_and_grad(*ni, 0.0)
                total += 1
                if ps > ns:
                    wins += 1
                margins.append(ps - ns)
        return wins / max(total, 1), float(np.mean(margins))

    pre_tr_acc, pre_tr_margin = evaluate(train_data)
    pre_va_acc, pre_va_margin = evaluate(val_data)
    print(
        f"  Before adaptation: train_acc={pre_tr_acc*100:.1f}% (margin={pre_tr_margin:+.2f}), "
        f"val_acc={pre_va_acc*100:.1f}% (margin={pre_va_margin:+.2f})"
    )

    # AdamW with strong L2 anchor to pretrained checkpoint to preserve general fluency
    params = [w_proj, b_proj, w_ln, b_ln]
    anchors = [w_proj0, b_proj0, w_ln0, b_ln0]
    m_state = [np.zeros_like(p) for p in params]
    v_state = [np.zeros_like(p) for p in params]
    lr = 1.5e-4
    anchor_reg = 2.5e-2
    margin_target = 3.2

    for epoch in range(1, 25):
        grads = [np.zeros_like(p) for p in params]
        for pos_item, neg_items in train_data:
            ps, _ = seq_score_and_grad(*pos_item, 0.0)
            # Small NLL anchor on positive conversational target
            _, g_ce = seq_score_and_grad(*pos_item, -0.15)
            for gi in range(4):
                grads[gi] += g_ce[gi]
            for ni in neg_items:
                ns, _ = seq_score_and_grad(*ni, 0.0)
                if ps - ns < margin_target:
                    # Margin loss = margin_target - (ps - ns) -> dL/dps = -1, dL/dns = +1
                    _, gp = seq_score_and_grad(*pos_item, -1.0 / len(neg_items))
                    _, gn = seq_score_and_grad(*ni, +1.0 / len(neg_items))
                    for gi in range(4):
                        grads[gi] += gp[gi] + gn[gi]

        scale = 1.0 / len(train_data)
        for i in range(4):
            g = grads[i] * scale + anchor_reg * (params[i] - anchors[i])
            m_state[i] = 0.9 * m_state[i] + 0.1 * g
            v_state[i] = 0.999 * v_state[i] + 0.001 * (g * g)
            m_hat = m_state[i] / (1.0 - 0.9**epoch)
            v_hat = v_state[i] / (1.0 - 0.999**epoch)
            params[i] -= lr * m_hat / (np.sqrt(v_hat) + 1e-8)

    post_tr_acc, post_tr_margin = evaluate(train_data)
    post_va_acc, post_va_margin = evaluate(val_data)
    print(
        f"  After adaptation:  train_acc={post_tr_acc*100:.1f}% (margin={post_tr_margin:+.2f}), "
        f"val_acc={post_va_acc*100:.1f}% (margin={post_va_margin:+.2f})"
    )

    tensors[f"{p_last}.mlp.c_proj.weight"] = w_proj
    tensors[f"{p_last}.mlp.c_proj.bias"] = b_proj
    tensors["transformer.ln_f.weight"] = w_ln
    tensors["transformer.ln_f.bias"] = b_ln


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
        "modelId": "migala3-gpt2-zh-int8-v2",
        "name": "中文语义重排 · 米旮旯双拼增强版 (INT8)",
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
    pruned_preview = [orig_vocab[i] for i in keep_indices]
    finetune_migala3_conversational(config, tensors, pruned_preview, keep_indices)
    print(f"Loaded & adapted {len(tensors)} tensors; quantizing to INT8 MGLM...")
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
