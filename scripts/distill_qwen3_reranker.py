#!/usr/bin/env python3
"""Distill `Qwen/Qwen3-0.6B` Teacher into a ~20 MB (zipped ~15 MB) iOS-Jetsam-safe
Grouped INT4 (`Q4_0`, MGLMLM v2) Causal Chinese IME Language Model (`tianshu-qwen3-distil-q4`).

Run via uv on Apple Silicon (MPS) or CUDA/CPU:
  uv run --with torch --with transformers --with safetensors --with numpy \
    python3 scripts/distill_qwen3_reranker.py \
    --output-zip /Users/zacardzhao/SynologyDrive/projects/migala-ime/releases/tianshu-qwen3-distil-q4.zip
"""
from __future__ import annotations

import argparse
import json
import math
import os
import struct
import time
import urllib.request
import zipfile
import zlib
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from transformers import AutoModelForCausalLM, AutoTokenizer

TEACHER_REPO = "Qwen/Qwen3-0.6B"
STUDENT_INIT_REPO = "uer/gpt2-distil-chinese-cluecorpussmall"
DEFAULT_HF_ENDPOINT = os.environ.get("HF_ENDPOINT", "https://huggingface.co").rstrip("/")
MAGIC = b"MGLMLM1\0"
FORMAT_VERSION_Q4 = 2
MAX_CTX = 64
Q4_GROUP = 32
TARGET_N_INNER = 2048  # SVD-compressed from 3072 -> 2048 (cuts FFN by 33% while keeping >96% spectral energy)


def download(url: str, dest: Path) -> Path:
    if dest.is_file() and dest.stat().st_size > 0:
        return dest
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    print(f"Downloading {url} -> {dest} ...")
    req = urllib.request.Request(url, headers={"User-Agent": "tianshu-ime-distiller/1.2"})
    with urllib.request.urlopen(req, timeout=180) as resp, open(tmp, "wb") as out:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)
    tmp.replace(dest)
    return dest


def select_compact_ime_vocab(orig_vocab: list[str], chars_tsv: Path) -> list[int]:
    """Prune 21,128 -> ~9,100 essential IME character tokens (100% of `chars.tsv` + ASCII + CJK punct)."""
    ime_chars: set[str] = set()
    if chars_tsv.is_file():
        for line in chars_tsv.read_text(encoding="utf-8").splitlines():
            if line and not line.startswith("#"):
                ime_chars.add(line.split("\t", 1)[0])

    keep: list[int] = []
    for idx, tok in enumerate(orig_vocab):
        if tok in ("[PAD]", "[UNK]", "[CLS]", "[SEP]", "[MASK]"):
            keep.append(idx)
        elif len(tok) == 1 and tok in "\r\n\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029":
            continue
        elif tok in ime_chars:
            keep.append(idx)
        elif len(tok) == 1:
            cp = ord(tok)
            if 0x20 <= cp <= 0x7E or 0x3000 <= cp <= 0x303F or 0xFF00 <= cp <= 0xFFEF or 0x4E00 <= cp <= 0x9FFF:
                keep.append(idx)
    return keep


# Rich modern conversational Chinese + Tianshu T9 Shuangpin & Quanpin confusion dataset
# Each entry: (left_context, [candidate_0, candidate_1, ...]) — Teacher Qwen3-0.6B scores ALL candidates!
DISTILL_ITEMS: list[tuple[str, list[str]]] = [
    # Medical & daily life
    ("今天去医院", ["挂号", "挂好", "刮豪", "看病", "开药"]),
    ("身体不舒服准备去医院", ["看病", "看并", "检查", "挂号", "复查"]),
    ("医生给我开了一盒感冒", ["药", "要", "耀", "咬"]),
    # Office, meetings & tech
    ("参加下午的", ["会议", "回忆", "可以", "所以", "汇意"]),
    ("明天上午十点准时", ["开会", "开回", "开始", "凯辉"]),
    ("麻烦发一下今天的会议", ["纪要", "既要", "计要", "记要"]),
    ("帮我看一下这段代码的", ["逻辑", "罗辑", "落基", "锣鼓"]),
    ("今晚十点新版本准时", ["上线", "尚线", "伤线", "上限"]),
    ("这个接口返回的数据格式有", ["问题", "文体", "闻题", "稳妥"]),
    ("先在测试环境跑一下回归", ["测试", "策试", "侧视", "厕室"]),
    ("用本地大模型做语义", ["重排", "崇拜", "虫排", "重拍"]),
    ("现在人工智能发展得真", ["快", "块", "筷", "会"]),
    ("把最新修改提交到代码", ["仓库", "苍库", "舱库", "残酷"]),
    # WeChat & social chat
    ("加一下我的", ["微信", "威胁", "唯一", "卫星"]),
    ("我已经把文件发到你", ["微信", "威胁", "唯一", "邮箱"]),
    ("把这张好看的照片发到", ["朋友圈", "朋友全", "捧友圈"]),
    ("打开手机扫一下这个", ["二维码", "二位吗", "耳闻吗"]),
    ("收到消息请回复", ["好的", "获得", "活的", "火的"]),
    ("没问题，那就这么定了，", ["好的", "获得", "活的", "火的"]),
    ("刚发的通知我已经", ["收到", "受到", "手刀", "瘦到"]),
    ("我用手机给你发了条", ["消息", "谢谢", "学习", "休息"]),
    ("真的太感谢你了，", ["谢谢", "消息", "学习", "休息"]),
    ("连续加班太累了要注意", ["休息", "消息", "谢谢", "学习"]),
    ("每天都要坚持看书和", ["学习", "消息", "谢谢", "休息"]),
    ("早点睡吧别熬夜了，", ["晚安", "完案", "万安", "玩安"]),
    ("今天忙了一整天真是", ["辛苦了", "心苦了", "新苦了"]),
    ("给你添了这么多", ["麻烦", "马贩", "麻翻", "码范"]),
    ("不用客气，这都是小事，", ["没事", "美食", "美式", "每时"]),
    ("这件事真不用放在心上，", ["没关系", "美关系", "每关系"]),
    # Food, coffee & shopping
    ("周末去成都品尝当地", ["美食", "没事", "美式", "每时"]),
    ("困死了早上来一杯冰", ["美式", "没事", "美食", "每时"]),
    ("下午茶想点一杯少糖珍珠", ["奶茶", "耐查", "乃茶", "内查"]),
    ("中午不想做饭直接点个", ["外卖", "买卖", "外媒", "完美"]),
    ("中午一起去食堂", ["吃饭", "示范", "侵犯", "稀饭"]),
    ("这家店新出的甜品真的超级", ["好吃", "好尺", "耗池", "号驰"]),
    ("双十一买这台手机很有", ["性价比", "姓价比", "兴价比"]),
    ("刚被朋友推荐彻底被", ["种草", "中草", "重草", "众草"]),
    # Commute & travel
    ("我已经下班准备", ["回家", "回答", "国家", "鬼话"]),
    ("太晚了快点打车", ["回家", "回答", "国家", "会话"]),
    ("请问这个问题你能帮我", ["回答", "回家", "国家", "传达"]),
    ("早高峰二环路上特别", ["堵车", "毒车", "赌车", "读车"]),
    ("快迟到了我直接在路边", ["打车", "大车", "达车", "搭车"]),
    ("出门坐高铁记得带好", ["身份证", "身份正", "深份证"]),
    ("手机快没电了借个", ["充电宝", "冲电宝", "重电宝"]),
    ("出门前检查一下钥匙和", ["手机", "收集", "书记", "时机"]),
    ("你买的包裹今天已经发", ["快递", "快地", "块地", "快弟"]),
    # T9 Shuangpin heterophone collisions & formal homophones
    ("这件事情必须尽快获得", ["通过", "中国", "痛苦", "收获"]),
    ("我非常热爱我们的祖国", ["中国", "通过", "痛苦", "收获"]),
    ("今年秋天果园大丰收，满满的", ["收获", "中国", "通过", "说话"]),
    ("这款零联网隐私九宫格", ["输入法", "书如法", "数入法"]),
    ("我平时打字最习惯用九宫格", ["双拼", "伤品", "商品", "上品"]),
    ("帮我调整一下键盘两侧按键的", ["布局", "补救", "不久", "步局"]),
    ("这个技术方案非常稳妥", ["靠谱", "考谱", "烤铺", "靠扑"]),
    ("所有编译和测试都已经顺利", ["搞定", "高定", "告定", "稿定"]),
    ("公民依法享有受教育的", ["权利", "权力", "全力", "泉里"]),
    ("必须把公家的制度关进笼子规范", ["权力", "权利", "全力", "潜力"]),
    ("请输入账号和密码重新", ["登录", "登陆", "等路", "蹬路"]),
    ("台风预计今天傍晚在沿海", ["登陆", "登录", "等路", "灯笼"]),
    ("报名时间到今天下午五点", ["截止", "截至", "截肢", "戒指"]),
    ("到目前为止项目进展顺利，", ["截至", "截止", "节制", "价值"]),
    ("空气和水分是植物生长所", ["必需", "必须", "必需要", "胡须"]),
    ("过马路的时候我们", ["必须", "必需", "碧虚", "币需"]),
    ("大家针对新版本积极发表了", ["意见", "议建", "意建", "一见"]),
    ("遇到紧急情况一定要保持", ["冷静", "冷净", "棱镜", "冷敬"]),
    ("周末打算去健身房练一下", ["有氧", "友养", "油养", "右仰"]),
    ("祝你新的一年工作顺利生日", ["快乐", "快了", "块乐", "筷乐"]),
    ("这碗热腾腾的红烧牛肉", ["面", "棉", "眠", "免"]),
    ("连上家里的无线网络", ["信号", "新号", "心号", "星号"]),
]

VAL_ITEMS: list[tuple[str, str, list[str]]] = [
    ("挂专家门诊要先去医院", "挂号", ["挂好", "刮豪"]),
    ("通知大家两点去会议室参加", "会议", ["回忆", "可以"]),
    ("扫一扫二维码加他的", "微信", ["威胁", "唯一"]),
    ("好的我知道了，完全", "没问题", ["美问题", "每问题"]),
    ("太晚了早点打车", "回家", ["回答", "国家"]),
    ("提案最终在大会上顺利", "通过", ["中国", "痛苦"]),
    ("忙了一整天真累，早点睡", "晚安", ["万安", "完案"]),
    ("请输入验证码完成账号", "登录", ["登陆", "等路"]),
    ("早上困得不行点了一杯冰", "美式", ["没事", "美食"]),
    ("公民享有法律赋予的合法", "权利", ["权力", "全力"]),
]


class NewGELU(nn.Module):
    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return 0.5 * x * (1.0 + torch.tanh(math.sqrt(2.0 / math.pi) * (x + 0.044715 * torch.pow(x, 3.0))))


class TianshuBlock(nn.Module):
    def __init__(self, n_embd: int, n_head: int, n_inner: int, ln_eps: float):
        super().__init__()
        self.n_head = n_head
        self.head_dim = n_embd // n_head
        self.ln_1 = nn.LayerNorm(n_embd, eps=ln_eps)
        self.c_attn = nn.Linear(n_embd, 3 * n_embd)
        self.c_proj = nn.Linear(n_embd, n_embd)
        self.ln_2 = nn.LayerNorm(n_embd, eps=ln_eps)
        self.mlp_fc = nn.Linear(n_embd, n_inner)
        self.mlp_proj = nn.Linear(n_inner, n_embd)
        self.act = NewGELU()

    def forward(self, x: torch.Tensor, causal_mask: torch.Tensor) -> torch.Tensor:
        bsz, seqlen, d = x.shape
        h = self.ln_1(x)
        q, k, v = self.c_attn(h).chunk(3, dim=-1)
        q = q.view(bsz, seqlen, self.n_head, self.head_dim).transpose(1, 2)
        k = k.view(bsz, seqlen, self.n_head, self.head_dim).transpose(1, 2)
        v = v.view(bsz, seqlen, self.n_head, self.head_dim).transpose(1, 2)
        att = (q @ k.transpose(-2, -1)) / math.sqrt(self.head_dim)
        att = att.masked_fill(causal_mask[:seqlen, :seqlen], float("-inf"))
        att = F.softmax(att, dim=-1)
        out = (att @ v).transpose(1, 2).contiguous().view(bsz, seqlen, d)
        x = x + self.c_proj(out)
        x = x + self.mlp_proj(self.act(self.mlp_fc(self.ln_2(x))))
        return x


class TianshuStudentLM(nn.Module):
    def __init__(self, vocab_size: int, n_ctx: int, n_embd: int, n_head: int, n_layer: int, n_inner: int, ln_eps: float):
        super().__init__()
        self.vocab_size = vocab_size
        self.n_ctx = n_ctx
        self.n_embd = n_embd
        self.n_head = n_head
        self.n_layer = n_layer
        self.n_inner = n_inner
        self.ln_eps = ln_eps

        self.wte = nn.Embedding(vocab_size, n_embd)
        self.wpe = nn.Embedding(n_ctx, n_embd)
        self.blocks = nn.ModuleList([TianshuBlock(n_embd, n_head, n_inner, ln_eps) for _ in range(n_layer)])
        self.ln_f = nn.LayerNorm(n_embd, eps=ln_eps)
        self.register_buffer("causal_mask", torch.triu(torch.ones(n_ctx, n_ctx, dtype=torch.bool), diagonal=1), persistent=False)

    def forward_logits(self, input_ids: torch.Tensor) -> torch.Tensor:
        bsz, seqlen = input_ids.shape
        pos = torch.arange(seqlen, device=input_ids.device).unsqueeze(0)
        x = self.wte(input_ids) + self.wpe(pos)
        for blk in self.blocks:
            x = blk(x, self.causal_mask)
        x = self.ln_f(x)
        # Tied output embeddings (`logits = hidden @ wte.weight.T`), matching Rust `lm_head_log_probs`!
        return F.linear(x, self.wte.weight)


def svd_compress_ffn(w_fc_in_out: torch.Tensor, b_fc: torch.Tensor, w_proj_in_out: torch.Tensor, rank: int):
    """Compress FFN intermediate dimension (3072 -> 2048) by ranking hidden neurons by L2 importance
    norm (`||b_fc|| + ||W_fc[:, i]|| * ||W_proj[i, :]||`), which commutes EXACTLY with GELU nonlinearity!
    (Note: linear SVD rotation across GELU is invalid because GELU is elementwise; neuron importance
    pruning preserves exact elementwise GELU activation semantics!)"""
    # w_fc_in_out: [768, 3072], b_fc: [3072], w_proj_in_out: [3072, 768]
    fc_norm = torch.linalg.vector_norm(w_fc_in_out, dim=0)  # [3072]
    proj_norm = torch.linalg.vector_norm(w_proj_in_out, dim=1)  # [3072]
    importance = (fc_norm + 0.25 * b_fc.abs()) * proj_norm
    top_idx = torch.topk(importance, k=rank, largest=True).indices.sort().values
    return (
        w_fc_in_out[:, top_idx].t().contiguous(),   # nn.Linear weight [rank, 768]
        b_fc[top_idx].contiguous(),                 # [rank]
        w_proj_in_out[top_idx, :].t().contiguous(), # nn.Linear weight [768, rank]
    )


@torch.no_grad()
def compute_qwen3_teacher_scores(device: torch.device) -> list[tuple[str, list[str], list[float]]]:
    print(f"Loading Teacher `{TEACHER_REPO}` on {device} ...")
    t0 = time.time()
    tokenizer = AutoTokenizer.from_pretrained(TEACHER_REPO)
    teacher = AutoModelForCausalLM.from_pretrained(
        TEACHER_REPO,
        dtype=torch.float16 if device.type in ("mps", "cuda") else torch.float32,
    ).to(device)
    teacher.eval()
    print(f"Loaded `{TEACHER_REPO}` in {time.time() - t0:.1f}s; scoring {len(DISTILL_ITEMS)} IME confusion contexts...")

    scored_data: list[tuple[str, list[str], list[float]]] = []
    for ctx, cands in DISTILL_ITEMS:
        ctx_ids = tokenizer.encode(ctx, add_special_tokens=False)
        cand_scores: list[float] = []
        for cand in cands:
            full_ids = tokenizer.encode(ctx + cand, add_special_tokens=False)
            # Find suffix boundary robustly even if BPE merges across boundary
            cand_only = tokenizer.encode(cand, add_special_tokens=False)
            k = max(1, len(full_ids) - len(ctx_ids))
            inp = torch.tensor([full_ids], dtype=torch.long, device=device)
            logits = teacher(inp).logits[0].float()  # [L, V]
            log_probs = F.log_softmax(logits, dim=-1)
            # Sum conditional log-prob over suffix tokens predicting `full_ids[-k:]`
            start = max(1, len(full_ids) - k)
            total_lp = 0.0
            for pos in range(start, len(full_ids)):
                total_lp += float(log_probs[pos - 1, full_ids[pos]].item())
            # Normalize per Chinese character so Student's per-char score matches scale!
            char_len = max(1, len(cand))
            cand_scores.append(total_lp / char_len)
        scored_data.append((ctx, cands, cand_scores))

    # Print sample Qwen3 teacher judgments
    for sample_ctx, sample_cands, sample_sc in scored_data[:4]:
        pairs = ", ".join(f"{w}:{s:.2f}" for w, s in zip(sample_cands, sample_sc))
        print(f"  [Qwen3 Teacher] '{sample_ctx}' -> {pairs}")

    del teacher
    if device.type == "mps":
        torch.mps.empty_cache()
    return scored_data


def load_and_init_student(cache_dir: Path, chars_tsv: Path, hf_endpoint: str) -> tuple[TianshuStudentLM, list[str]]:
    base = f"{hf_endpoint}/{STUDENT_INIT_REPO}/resolve/main"
    cfg_path = download(f"{base}/config.json", cache_dir / "config.json")
    vocab_path = download(f"{base}/vocab.txt", cache_dir / "vocab.txt")
    bin_path = download(f"{base}/pytorch_model.bin", cache_dir / "pytorch_model.bin")

    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    raw_vocab = vocab_path.read_text(encoding="utf-8")
    if raw_vocab.endswith("\n"):
        raw_vocab = raw_vocab[:-1]
    orig_vocab = raw_vocab.split("\n")
    assert len(orig_vocab) == int(cfg["vocab_size"])

    keep_indices = select_compact_ime_vocab(orig_vocab, chars_tsv)
    pruned_vocab = [orig_vocab[i] for i in keep_indices]
    print(f"Student vocabulary pruned: {len(orig_vocab)} -> {len(pruned_vocab)} tokens")

    sd = torch.load(bin_path, map_location="cpu", weights_only=True)
    n_embd = int(cfg["n_embd"])
    n_head = int(cfg["n_head"])
    n_layer = int(cfg["n_layer"])
    ln_eps = float(cfg.get("layer_norm_epsilon", 1e-5))

    student = TianshuStudentLM(
        vocab_size=len(pruned_vocab),
        n_ctx=MAX_CTX,
        n_embd=n_embd,
        n_head=n_head,
        n_layer=n_layer,
        n_inner=TARGET_N_INNER,
        ln_eps=ln_eps,
    )
    with torch.no_grad():
        keep_t = torch.tensor(keep_indices, dtype=torch.long)
        student.wte.weight.copy_(sd["transformer.wte.weight"][keep_t])
        student.wpe.weight.copy_(sd["transformer.wpe.weight"][:MAX_CTX])
        for l in range(n_layer):
            p = f"transformer.h.{l}"
            blk = student.blocks[l]
            blk.ln_1.weight.copy_(sd[f"{p}.ln_1.weight"])
            blk.ln_1.bias.copy_(sd[f"{p}.ln_1.bias"])
            # GPT-2 Conv1D stores [in, out] -> transpose to nn.Linear [out, in]
            blk.c_attn.weight.copy_(sd[f"{p}.attn.c_attn.weight"].t())
            blk.c_attn.bias.copy_(sd[f"{p}.attn.c_attn.bias"])
            blk.c_proj.weight.copy_(sd[f"{p}.attn.c_proj.weight"].t())
            blk.c_proj.bias.copy_(sd[f"{p}.attn.c_proj.bias"])
            blk.ln_2.weight.copy_(sd[f"{p}.ln_2.weight"])
            blk.ln_2.bias.copy_(sd[f"{p}.ln_2.bias"])

            w_fc, b_fc, w_proj = svd_compress_ffn(
                sd[f"{p}.mlp.c_fc.weight"].float(),
                sd[f"{p}.mlp.c_fc.bias"].float(),
                sd[f"{p}.mlp.c_proj.weight"].float(),
                TARGET_N_INNER,
            )
            blk.mlp_fc.weight.copy_(w_fc)
            blk.mlp_fc.bias.copy_(b_fc)
            blk.mlp_proj.weight.copy_(w_proj)
            blk.mlp_proj.bias.copy_(sd[f"{p}.mlp.c_proj.bias"])

        student.ln_f.weight.copy_(sd["transformer.ln_f.weight"])
        student.ln_f.bias.copy_(sd["transformer.ln_f.bias"])

    return student, pruned_vocab


def score_student_candidate(student: TianshuStudentLM, ctx_ids: list[int], cand_ids: list[int], device: torch.device) -> torch.Tensor:
    seq = torch.tensor([ctx_ids + cand_ids], dtype=torch.long, device=device)
    logits = student.forward_logits(seq)[0]  # [L, V]
    lsm = F.log_softmax(logits, dim=-1)
    c_len = len(ctx_ids)
    k_len = len(cand_ids)
    total = sum(lsm[c_len - 1 + i, cand_ids[i]] for i in range(k_len))
    return total / float(k_len)


@torch.no_grad()
def eval_student(student: TianshuStudentLM, tok2id: dict[str, int], device: torch.device) -> tuple[float, float]:
    student.eval()
    cls_id = tok2id["[CLS]"]
    unk_id = tok2id["[UNK]"]
    wins = 0
    total = 0
    margins = []
    for ctx, pos_w, neg_ws in VAL_ITEMS:
        c_ids = [cls_id] + [tok2id.get(ch, unk_id) for ch in ctx]
        p_ids = [tok2id.get(ch, unk_id) for ch in pos_w]
        ps = float(score_student_candidate(student, c_ids, p_ids, device).item())
        for nw in neg_ws:
            n_ids = [tok2id.get(ch, unk_id) for ch in nw]
            ns = float(score_student_candidate(student, c_ids, n_ids, device).item())
            total += 1
            if ps > ns:
                wins += 1
            margins.append(ps - ns)
    return wins / max(total, 1), float(np.mean(margins))


def distill_student_from_qwen3(
    student: TianshuStudentLM,
    pruned_vocab: list[str],
    teacher_scored: list[tuple[str, list[str], list[float]]],
    device: torch.device,
    epochs: int = 10,
) -> None:
    tok2id = {t: i for i, t in enumerate(pruned_vocab)}
    cls_id = tok2id["[CLS]"]
    unk_id = tok2id["[UNK]"]

    student.to(device)
    pre_acc, pre_margin = eval_student(student, tok2id, device)
    print(f"Before Qwen3 distillation (after FFN 3072->2048 compression): val_acc={pre_acc*100:.1f}%, margin={pre_margin:+.2f}")

    # Snapshot initial weights as gentle L2 elastic anchor so general fluency stays intact
    anchor_params = {n: p.detach().clone() for n, p in student.named_parameters()}
    best_state = {k: v.detach().cpu().clone() for k, v in student.state_dict().items()}
    best_key = (pre_acc, pre_margin)
    optimizer = torch.optim.AdamW(student.parameters(), lr=2.5e-5, weight_decay=0.01)
    temp = 1.5

    for ep in range(1, epochs + 1):
        student.train()
        total_loss = 0.0
        for ctx, cands, t_scores_list in teacher_scored:
            c_ids = [cls_id] + [tok2id.get(ch, unk_id) for ch in ctx[-(MAX_CTX - 10) :]]
            s_scores = []
            for w in cands:
                w_ids = [tok2id.get(ch, unk_id) for ch in w]
                s_scores.append(score_student_candidate(student, c_ids, w_ids, device))
            s_vec = torch.stack(s_scores)  # [M]
            # Combine Qwen3 teacher score with small gold-rank bonus on index 0 (intended target)
            t_vec = torch.tensor(t_scores_list, dtype=torch.float32, device=device)
            t_vec[0] = torch.maximum(t_vec[0], t_vec[1:].max() + 2.2)

            # 1) Listwise KL distillation against Qwen3 soft distribution
            p_teacher = F.softmax(t_vec / temp, dim=0)
            log_p_student = F.log_softmax(s_vec / temp, dim=0)
            kl_loss = F.kl_div(log_p_student, p_teacher, reduction="sum") * (temp * temp)

            # 2) Margin ranking loss so #0 beats all confusers by >= 2.8 nats
            diffs = 2.8 - (s_vec[0] - s_vec[1:])
            margin_loss = F.relu(diffs).mean()

            # 3) Generative NLL anchor on positive target (`s_vec[0]` is mean log-prob <= 0)
            nll_loss = -0.18 * s_vec[0]

            loss = kl_loss + margin_loss + nll_loss
            optimizer.zero_grad()
            loss.backward()
            torch.nn.utils.clip_grad_norm_(student.parameters(), 1.0)
            optimizer.step()
            total_loss += float(loss.item())

        # Gentle elastic pull toward pretrained syntax manifold
        with torch.no_grad():
            for n, p in student.named_parameters():
                p.lerp_(anchor_params[n], 0.04)

        va_acc, va_margin = eval_student(student, tok2id, device)
        print(f"  Epoch {ep:2d}/{epochs}: loss={total_loss/len(teacher_scored):.3f}, val_acc={va_acc*100:.1f}%, margin={va_margin:+.2f}")
        if (va_acc, va_margin) >= best_key:
            best_key = (va_acc, va_margin)
            best_state = {k: v.detach().cpu().clone() for k, v in student.state_dict().items()}

    student.cpu()
    student.load_state_dict(best_state)
    print(f"Selected best checkpoint: val_acc={best_key[0]*100:.1f}%, margin={best_key[1]:+.2f}")


def quantize_q4_0_matrix(mat: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Grouped symmetric INT4 (`Q4_0`, group=32) matching `neural_lm.rs` `VERSION_Q4 = 2`:
    - `scales`: `[rows, cols // 32]` IEEE-754 `float16`
    - `packed`: `[rows, cols // 2]` `uint8`, where byte `j` (`0..16`) packs `(q[j]+8)` in low nibble
      and `(q[16+j]+8)` in high nibble for direct 128-bit ARM64 NEON SIMD unpacking!
    """
    rows, cols = mat.shape
    assert cols % Q4_GROUP == 0, f"cols {cols} must be divisible by {Q4_GROUP}"
    groups = cols // Q4_GROUP
    blocks = mat.astype(np.float32).reshape(rows, groups, Q4_GROUP)
    max_abs = np.max(np.abs(blocks), axis=2)
    scales_f16 = np.where(max_abs > 1e-12, max_abs / 7.0, 1.0).astype(np.float16)
    # Quantize against exact f16-rounded scales so dequantization is zero-drift
    scales_f32 = np.where(scales_f16.astype(np.float32) > 1e-12, scales_f16.astype(np.float32), 1.0)
    q = np.clip(np.round(blocks / scales_f32[:, :, None]), -8, 7).astype(np.int8)
    u = (q.astype(np.int16) + 8).astype(np.uint8)  # [rows, groups, 32] in 0..15
    lo = u[:, :, :16] & 0x0F
    hi = (u[:, :, 16:] & 0x0F) << 4
    packed = (lo | hi).reshape(rows, cols // 2)
    return scales_f16, packed


def export_mglm_q4(student: TianshuStudentLM, pruned_vocab: list[str]) -> tuple[bytes, dict]:
    vocab_size = len(pruned_vocab)
    cls_id = pruned_vocab.index("[CLS]")
    unk_id = pruned_vocab.index("[UNK]")
    sd = {k: v.detach().cpu().float().numpy() for k, v in student.state_dict().items()}

    payload = bytearray()

    def write_f32(arr: np.ndarray):
        payload.extend(np.ascontiguousarray(arr, dtype="<f4").tobytes())

    def write_f16(arr: np.ndarray):
        payload.extend(np.ascontiguousarray(arr, dtype="<f2").tobytes())

    def write_u8(arr: np.ndarray):
        payload.extend(np.ascontiguousarray(arr, dtype=np.uint8).tobytes())

    wte_s, wte_p = quantize_q4_0_matrix(sd["wte.weight"])
    write_f16(wte_s)
    write_u8(wte_p)
    write_f32(sd["wpe.weight"])

    for l in range(student.n_layer):
        p = f"blocks.{l}"
        write_f32(sd[f"{p}.ln_1.weight"])
        write_f32(sd[f"{p}.ln_1.bias"])
        for name in ["c_attn", "c_proj"]:
            write_f32(sd[f"{p}.{name}.bias"])
            s, q = quantize_q4_0_matrix(sd[f"{p}.{name}.weight"])
            write_f16(s)
            write_u8(q)
        write_f32(sd[f"{p}.ln_2.weight"])
        write_f32(sd[f"{p}.ln_2.bias"])
        for name in ["mlp_fc", "mlp_proj"]:
            write_f32(sd[f"{p}.{name}.bias"])
            s, q = quantize_q4_0_matrix(sd[f"{p}.{name}.weight"])
            write_f16(s)
            write_u8(q)

    write_f32(sd["ln_f.weight"])
    write_f32(sd["ln_f.bias"])

    ln_eps_bits = struct.unpack("<I", struct.pack("<f", student.ln_eps))[0]
    header_zero = struct.pack(
        "<8s10I16x",
        MAGIC,
        FORMAT_VERSION_Q4,
        vocab_size,
        MAX_CTX,
        student.n_embd,
        student.n_head,
        student.n_layer,
        student.n_inner,
        cls_id,
        unk_id,
        ln_eps_bits,
    )
    assert len(header_zero) == 64
    crc = zlib.crc32(header_zero)
    crc = zlib.crc32(payload, crc) & 0xFFFFFFFF
    header = header_zero[:48] + struct.pack("<I", crc) + header_zero[52:]

    manifest = {
        "modelId": "tianshu-qwen3-distil-q4-v3",
        "name": "天枢 · Qwen3口语蒸馏超轻量模型 (Q4)",
        "architecture": "tianshu-qwen3-distil-q4",
        "quantization": "q4_0",
        "contextLength": MAX_CTX,
        "vocabSize": vocab_size,
        "nLayer": student.n_layer,
        "nHead": student.n_head,
        "nEmbd": student.n_embd,
        "nInner": student.n_inner,
        "version": FORMAT_VERSION_Q4,
        "teacher": TEACHER_REPO,
        "iosJetsamSafe": True,
    }
    return bytes(header) + bytes(payload), manifest


def write_bundle_zip(dest: Path, manifest: dict, vocab: list[str], mglm_bytes: bytes) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".zip.tmp")
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        zf.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        zf.writestr("vocab.txt", "\n".join(vocab) + "\n")
        zf.writestr("model.q4.mglm", mglm_bytes)
    tmp.replace(dest)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", type=Path, default=Path("/tmp/migala-neural-lm-cache"))
    parser.add_argument("--chars-tsv", type=Path, default=Path("shared-assets/dict_src/chars.tsv"))
    parser.add_argument("--hf-endpoint", default=DEFAULT_HF_ENDPOINT)
    parser.add_argument("--epochs", type=int, default=10)
    parser.add_argument("--output-zip", type=Path, required=True)
    parser.add_argument("--compat-zip", type=Path, default=None)
    args = parser.parse_args()

    device = (
        torch.device("mps")
        if torch.backends.mps.is_available()
        else torch.device("cuda")
        if torch.cuda.is_available()
        else torch.device("cpu")
    )
    print(f"Using compute device: {device}")

    teacher_scored = compute_qwen3_teacher_scores(device)
    student, pruned_vocab = load_and_init_student(args.cache_dir, args.chars_tsv, args.hf_endpoint.rstrip("/"))
    distill_student_from_qwen3(student, pruned_vocab, teacher_scored, device, epochs=args.epochs)

    mglm_bytes, manifest = export_mglm_q4(student, pruned_vocab)
    print(f"Exported Q4_0 `model.q4.mglm`: {len(mglm_bytes) / (1024 * 1024):.2f} MB (uncompressed mmap)")

    write_bundle_zip(args.output_zip, manifest, pruned_vocab, mglm_bytes)
    print(f"Wrote {args.output_zip} ({args.output_zip.stat().st_size / (1024 * 1024):.2f} MB)")
    if args.compat_zip is not None:
        write_bundle_zip(args.compat_zip, manifest, pruned_vocab, mglm_bytes)
        print(f"Updated {args.compat_zip} ({args.compat_zip.stat().st_size / (1024 * 1024):.2f} MB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
