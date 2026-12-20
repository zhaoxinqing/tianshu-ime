use std::{
    collections::HashMap,
    fs::File,
    path::Path,
    sync::{Mutex, MutexGuard},
};

use memmap2::Mmap;

use crate::{invalid, Candidate, ContextualReranker, Result};

const MAGIC: &[u8; 8] = b"MGLMLM1\0";
const VERSION_INT8: u32 = 1;
const VERSION_Q4: u32 = 2;
const Q4_GROUP_SIZE: usize = 32;
const HEADER_LEN: usize = 64;
const DEFAULT_LAMBDA: f32 = 1.6;
pub const MAX_RERANK_CANDIDATES: usize = 24;

pub(crate) fn ranking_slots(candidates: &[Candidate], units: usize, partial: bool) -> Vec<usize> {
    let mut eligible = candidates.iter().enumerate().filter(|(_, item)| {
        !item.pinned
            && item.segment.consumed_units == units
            && item.consumed_syllables > 0
            && item.text.chars().all(crate::predict::is_cjk_ideograph)
            && item.text.chars().count() == item.consumed_syllables
    });
    let Some((first, anchor)) = eligible.next() else {
        return Vec::new();
    };
    let span = anchor.consumed_syllables;
    let pool: Vec<_> = std::iter::once((first, anchor))
        .chain(eligible.filter(|(_, item)| item.consumed_syllables == span))
        .take(64)
        .collect();
    let diverse = pool.iter().any(|(_, item)| item.pinyin != anchor.pinyin);
    let limit = match span {
        _ if partial => 6,
        1 => MAX_RERANK_CANDIDATES,
        2 if diverse => MAX_RERANK_CANDIDATES,
        2 => 16,
        _ => (24 / (span - 1)).clamp(2, 12),
    };
    let mut slots: Vec<usize> = pool
        .iter()
        .take(limit.min(5))
        .map(|&(index, _)| index)
        .collect();
    let mut readings: Vec<&str> = slots
        .iter()
        .map(|&index| candidates[index].pinyin.as_str())
        .collect();
    for &(index, item) in &pool {
        if slots.len() >= limit {
            break;
        }
        if (item.user_boosted || !readings.contains(&item.pinyin.as_str()))
            && !slots.contains(&index)
        {
            slots.push(index);
            readings.push(&item.pinyin);
        }
    }
    for (index, _) in pool {
        if slots.len() >= limit {
            break;
        }
        if !slots.contains(&index) {
            slots.push(index);
        }
    }
    slots.sort_unstable();
    slots
}

pub fn competing_slice(spans: impl IntoIterator<Item = Option<usize>>) -> Option<(usize, usize)> {
    let mut items = spans.into_iter().enumerate();
    let (start, first) = items.find(|(_, span)| span.is_some())?;
    let count = 1 + items
        .take(MAX_RERANK_CANDIDATES - 1)
        .take_while(|(_, span)| *span == first)
        .count();
    (count >= 2).then_some((start, start + count))
}

pub fn rank_scores(rows: &[(&str, &str, f32, bool, f32)], lambda: f32) -> Vec<(usize, f32)> {
    rank_in_context(rows, lambda, "")
}

pub fn rank_in_context(
    rows: &[(&str, &str, f32, bool, f32)],
    lambda: f32,
    context: &str,
) -> Vec<(usize, f32)> {
    if rows.len() < 2 {
        return rows.iter().map(|row| (0, row.2)).collect();
    }
    let mut scores = rows.iter().map(|row| row.4).collect::<Vec<_>>();
    scores.sort_by(|left, right| right.total_cmp(left));
    // Model scores are means per character. A decisive final syllable in a
    // long composition is diluted by the common prefix.
    let span = rows
        .iter()
        .map(|row| row.0.chars().count())
        .min()
        .unwrap()
        .clamp(1, 8) as f32;
    let recent = context
        .rsplit(['。', '！', '？', '\n', '!', '?'])
        .next()
        .unwrap_or("");
    let contextual = recent
        .chars()
        .rev()
        .take(12)
        .any(crate::predict::is_cjk_ideograph);
    // Short standalone inputs have no reliable context to override frequency.
    let contextual_span = contextual && span >= 2.0 || span >= 4.0;
    let gap = (scores[0] - scores[1]) * if contextual_span { span } else { 1.0 };
    let scale = if contextual_span { 1.5 } else { 2.0 };
    let confidence = (gap / scale).clamp(0.0, 1.0) * ((scores[0] + 10.0) / 5.0).clamp(0.0, 1.0);
    let context_weight = if contextual {
        1.0
    } else if contextual_span {
        (0.35 + (span - 2.0) * 0.16).min(1.0)
    } else {
        0.35
    };
    // With no linguistic context an isolated-character LM only supplies a
    // second unigram prior. Preserve the decoder's common-character and reading
    // diversity slots. Explicit pairwise comparisons still use the scorer.
    if !contextual && rows.len() >= 6 && rows.iter().all(|row| row.0.chars().count() == 1 && !row.3)
    {
        return rows
            .iter()
            .enumerate()
            .map(|(index, row)| (index, row.2))
            .collect();
    }
    let mut readings = Vec::with_capacity(rows.len());
    for &(_, reading, _, _, _) in rows {
        if !reading.is_empty() && !readings.contains(&reading) {
            readings.push(reading);
        }
    }
    let entropy = match readings.len() {
        0 | 1 => 1.0,
        2 => 1.1,
        _ => 1.25,
    };
    let mut ranked: Vec<_> = rows
        .iter()
        .enumerate()
        .map(|(index, &(text, _, base, personal, neural))| {
            let length = text.chars().count().clamp(1, 8) as f32;
            let evidence = if contextual_span {
                length
            } else {
                length.powf(0.65)
            };
            let weight = lambda * entropy * evidence * (0.1 + 0.9 * confidence) * context_weight;
            let loyalty = if personal && text.chars().count() >= 2 && recent.contains(text) {
                2.5
            } else if personal {
                1.4
            } else {
                0.0
            };
            let penalty =
                (weight * (scores[0] - neural)).clamp(0.0, if personal { 4.0 } else { 8.0 });
            (index, base + loyalty - penalty)
        })
        .collect();
    ranked.sort_by(|left, right| right.1.total_cmp(&left.1).then(left.0.cmp(&right.0)));
    if ranked[0].0 != 0 && !rows[ranked[0].0].3 {
        let incumbent = ranked.iter().position(|row| row.0 == 0).unwrap();
        let margin = ranked[0].1 - ranked[incumbent].1;
        if gap < 0.25 || margin < (if rows[0].3 { 0.9 } else { 0.35 }) {
            ranked[..=incumbent].rotate_right(1);
        }
    }
    ranked
}
const MAX_CONTEXT_CHARS: usize = 24;

#[derive(Debug, Clone, Copy)]
struct ModelConfig {
    version: u32,
    vocab_size: usize,
    n_ctx: usize,
    n_embd: usize,
    n_head: usize,
    n_layer: usize,
    n_inner: usize,
    cls_id: usize,
    unk_id: usize,
    ln_eps: f32,
}

#[derive(Debug, Clone, Copy)]
struct MatrixOffsets {
    bias: usize,
    scales: usize,
    weights: usize,
    rows: usize,
    cols: usize,
}

#[derive(Debug, Clone, Copy)]
struct LayerOffsets {
    ln1_w: usize,
    ln1_b: usize,
    c_attn: MatrixOffsets,
    c_proj: MatrixOffsets,
    ln2_w: usize,
    ln2_b: usize,
    mlp_fc: MatrixOffsets,
    mlp_proj: MatrixOffsets,
}

#[derive(Debug)]
struct Layout {
    wte_scales: usize,
    wte_q: usize,
    wpe: usize,
    layers: Vec<LayerOffsets>,
    ln_f_w: usize,
    ln_f_b: usize,
}

#[derive(Clone)]
struct KvCache {
    n_ctx: usize,
    n_embd: usize,
    len: usize,
    k: Vec<f32>,
    v: Vec<f32>,
}

impl KvCache {
    fn new(cfg: ModelConfig) -> Self {
        let cap = cfg.n_layer * cfg.n_ctx * cfg.n_embd;
        Self {
            n_ctx: cfg.n_ctx,
            n_embd: cfg.n_embd,
            len: 0,
            k: vec![0.0; cap],
            v: vec![0.0; cap],
        }
    }

    fn key_slice(&self, layer: usize, pos: usize) -> &[f32] {
        let start = (layer * self.n_ctx + pos) * self.n_embd;
        &self.k[start..start + self.n_embd]
    }

    fn val_slice(&self, layer: usize, pos: usize) -> &[f32] {
        let start = (layer * self.n_ctx + pos) * self.n_embd;
        &self.v[start..start + self.n_embd]
    }

    fn key_mut(&mut self, layer: usize, pos: usize) -> &mut [f32] {
        let start = (layer * self.n_ctx + pos) * self.n_embd;
        &mut self.k[start..start + self.n_embd]
    }

    fn val_mut(&mut self, layer: usize, pos: usize) -> &mut [f32] {
        let start = (layer * self.n_ctx + pos) * self.n_embd;
        &mut self.v[start..start + self.n_embd]
    }
}

struct CachedContext {
    tokens: Vec<usize>,
    kv: KvCache,
    last_log_probs: Vec<f32>,
}

/// Zero-copy `mmap`-backed INT8 quantized Causal GPT-2 Language Model scorer.
/// Shared across Android and future iOS extensions (`< 6 MB` heap RAM).
pub struct NeuralLm {
    mmap: Mmap,
    cfg: ModelConfig,
    layout: Layout,
    char_to_id: HashMap<char, usize>,
    cjk_tokens: Vec<(usize, char)>,
    cache: Mutex<CachedContext>,
    lambda: f32,
}

impl NeuralLm {
    /// Open an immutable unpacked model directory containing `vocab.txt` and `model.int8.mglm`.
    ///
    /// # Safety
    /// The caller must guarantee `model.int8.mglm` is not modified or truncated while mapped.
    pub unsafe fn open(model_dir: impl AsRef<Path>) -> Result<Self> {
        let dir = model_dir.as_ref();
        let vocab_text = std::fs::read_to_string(dir.join("vocab.txt"))?;
        let mut char_to_id = HashMap::new();
        let mut cjk_tokens = Vec::with_capacity(8192);
        let mut vocab_count = 0usize;
        for (idx, line) in vocab_text.lines().enumerate() {
            vocab_count = idx + 1;
            let mut chars = line.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                char_to_id.entry(ch).or_insert(idx);
                if crate::predict::is_cjk_ideograph(ch) {
                    cjk_tokens.push((idx, ch));
                }
            }
        }
        let model_file = if dir.join("model.q4.mglm").is_file() {
            dir.join("model.q4.mglm")
        } else {
            dir.join("model.int8.mglm")
        };
        let file = File::open(model_file)?;
        let mmap = unsafe { Mmap::map(&file)? };
        let (cfg, layout) = validate(&mmap, vocab_count)?;
        let cache = CachedContext {
            tokens: Vec::new(),
            kv: KvCache::new(cfg),
            last_log_probs: Vec::new(),
        };
        Ok(Self {
            mmap,
            cfg,
            layout,
            char_to_id,
            cjk_tokens,
            cache: Mutex::new(cache),
            lambda: DEFAULT_LAMBDA,
        })
    }

    pub fn with_lambda(mut self, lambda: f32) -> Self {
        self.lambda = lambda;
        self
    }

    pub fn vocab_size(&self) -> usize {
        self.cfg.vocab_size
    }

    /// Run a real 1-sentence warmup forward pass to verify model integrity on import.
    pub fn self_test(&self) -> Result<()> {
        let scores = self.score_candidates("今天去医院", &["挂号", "刮豪"]);
        if scores.len() != 2 || scores.iter().any(|s| !s.is_finite()) {
            return Err(invalid("neural LM self-test produced non-finite scores"));
        }
        Ok(())
    }

    pub fn tokenize(&self, text: &str) -> Vec<usize> {
        text.chars()
            .map(|ch| {
                self.char_to_id
                    .get(&ch)
                    .or_else(|| self.char_to_id.get(&ch.to_ascii_lowercase()))
                    .copied()
                    .unwrap_or(self.cfg.unk_id)
            })
            .collect()
    }

    fn cached_context(&self, context: &str) -> MutexGuard<'_, CachedContext> {
        let ctx_chars: String = context
            .chars()
            .rev()
            .take(MAX_CONTEXT_CHARS)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        let mut ctx_tokens = Vec::with_capacity(1 + ctx_chars.chars().count());
        ctx_tokens.push(self.cfg.cls_id);
        ctx_tokens.extend(self.tokenize(&ctx_chars));
        if ctx_tokens.len() >= self.cfg.n_ctx.saturating_sub(8) {
            let keep = self.cfg.n_ctx.saturating_sub(10);
            let tail = ctx_tokens[ctx_tokens.len() - keep..].to_vec();
            ctx_tokens.clear();
            ctx_tokens.push(self.cfg.cls_id);
            ctx_tokens.extend(tail);
        }

        let mut guard = self
            .cache
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        if guard.tokens != ctx_tokens || guard.last_log_probs.is_empty() {
            let common = guard
                .tokens
                .iter()
                .zip(&ctx_tokens)
                .take_while(|(a, b)| a == b)
                .count();
            // On backspace, the prefix KV is still valid but its final logits weren't saved.
            let start_pos = common.min(ctx_tokens.len() - 1);
            guard.kv.len = start_pos;
            let mut hidden = vec![0.0f32; self.cfg.n_embd];
            for (offset, &tok) in ctx_tokens[start_pos..].iter().enumerate() {
                let pos = start_pos + offset;
                self.forward_token(tok, pos, &mut guard.kv, &mut hidden);
            }
            guard.last_log_probs = self.lm_head_log_probs(&hidden);
            guard.tokens = ctx_tokens;
        }
        guard
    }

    /// Compute length-normalized conditional log-likelihood `1/|C| * log P(C | context)`
    /// for each candidate using incremental KV caching and shared prefix deduplication.
    pub fn score_candidates(&self, context: &str, candidates: &[&str]) -> Vec<f32> {
        if candidates.is_empty() {
            return Vec::new();
        }
        let guard = self.cached_context(context);
        let ctx_len = guard.tokens.len();
        let base_log_probs = &guard.last_log_probs;
        let tokenized: Vec<Vec<usize>> = candidates.iter().map(|c| self.tokenize(c)).collect();

        let mut order: Vec<_> = (0..candidates.len()).collect();
        order.sort_unstable_by_key(|&index| &tokenized[index]);
        let mut work_kv = guard.kv.clone();
        let mut hidden = vec![0.0f32; self.cfg.n_embd];
        let mut scores = vec![-20.0; candidates.len()];
        let mut previous: &[usize] = &[];
        let mut prefix_probs = Vec::new();
        for index in order {
            let toks = &tokenized[index];
            if toks.is_empty() {
                continue;
            }
            let shared = previous
                .iter()
                .zip(toks)
                .take_while(|(left, right)| left == right)
                .count();
            prefix_probs.truncate(shared);
            previous = toks;
            let mut total_lp = base_log_probs[toks[0]];
            let length = toks.len().min(self.cfg.n_ctx + 1 - ctx_len);
            for step in 0..length - 1 {
                if step == prefix_probs.len() {
                    work_kv.len = ctx_len + step;
                    self.forward_token(toks[step], ctx_len + step, &mut work_kv, &mut hidden);
                    prefix_probs.push(self.lm_head_log_probs(&hidden));
                }
                total_lp += prefix_probs[step][toks[step + 1]];
            }
            scores[index] = total_lp / length as f32;
        }

        scores
    }

    /// Generate & rerank post-commit next-word predictions using the causal GPT-2 model:
    /// 1) Samples Top-K CJK starter characters directly from `P(c_1 | context)` + strong 2-char
    ///    neural continuations (`P(c_2 | context, c_1) > ~0.24`), e.g. `"这碗牛肉"` -> `"面"` / `"挂"` -> `"挂号"`.
    /// 2) Merges with Stage-1 lexical/bigram `seeds` and reranks the combined pool by conditional
    ///    log-likelihood + lexical rank prior.
    ///
    /// Returns `(predictions, ai_promoted_first)`.
    pub fn predict_next(&self, context: &str, seeds: &[&str], limit: usize) -> (Vec<String>, bool) {
        if limit == 0 {
            return (Vec::new(), false);
        }
        let Some(last_ch) = context.chars().last() else {
            return (
                seeds.iter().take(limit).map(|&s| s.to_owned()).collect(),
                false,
            );
        };
        if !crate::predict::is_cjk_ideograph(last_ch) {
            return (
                seeds.iter().take(limit).map(|&s| s.to_owned()).collect(),
                false,
            );
        }

        let mut neural_generated: Vec<String> = Vec::with_capacity(6);
        {
            // Access logits under the same lock that selects their context.
            let guard = self.cached_context(context);
            if guard.tokens.len() < self.cfg.n_ctx.saturating_sub(2) {
                // Find top-4 CJK next characters from `guard.last_log_probs`
                let mut top4: [(usize, char, f32); 4] = [(0, '\0', f32::NEG_INFINITY); 4];
                for &(tok_id, ch) in &self.cjk_tokens {
                    if ch == last_ch {
                        continue;
                    }
                    let lp = guard.last_log_probs[tok_id];
                    if lp > top4[3].2 {
                        let mut pos = 3;
                        while pos > 0 && lp > top4[pos - 1].2 {
                            top4[pos] = top4[pos - 1];
                            pos -= 1;
                        }
                        top4[pos] = (tok_id, ch, lp);
                    }
                }

                // Expand top-2 starter characters by 1 greedy step if a strong 2-char word forms
                let ctx_len = guard.tokens.len();
                let mut work_kv = guard.kv.clone();
                let mut hidden = vec![0.0f32; self.cfg.n_embd];
                for &(tok_1, ch_1, lp_1) in top4.iter().take(2) {
                    if ch_1 == '\0' || lp_1 < -4.8 {
                        continue;
                    }
                    work_kv.len = ctx_len;
                    self.forward_token(tok_1, ctx_len, &mut work_kv, &mut hidden);
                    let lp2 = self.lm_head_log_probs(&hidden);
                    let mut best2 = ('\0', f32::NEG_INFINITY);
                    for &(tok_2, ch_2) in &self.cjk_tokens {
                        if lp2[tok_2] > best2.1 {
                            best2 = (ch_2, lp2[tok_2]);
                        }
                    }
                    if best2.0 != '\0' && best2.1 > -1.45 {
                        neural_generated.push(format!("{ch_1}{}", best2.0));
                    }
                }
                for &(_, ch_1, lp_1) in top4.iter().take(3) {
                    if ch_1 != '\0' && lp_1 > -2.3 {
                        neural_generated.push(ch_1.to_string());
                    }
                }
            }
        }

        let mut pool: Vec<(String, f32)> = Vec::with_capacity(14);
        for (idx, &seed) in seeds.iter().take(10).enumerate() {
            if !seed.is_empty() && !pool.iter().any(|(w, _)| w == seed) {
                // Mild lexical prior so curated collocations stay grounded unless LM strongly prefers another
                let prior = -0.22 * (idx as f32);
                pool.push((seed.to_owned(), prior));
            }
        }
        for gen in neural_generated {
            if !context.ends_with(&gen) && !pool.iter().any(|(w, _)| w == &gen) && pool.len() < 14 {
                // Multi-char generated word gets slightly stronger prior than bare single char
                let prior = if gen.chars().count() >= 2 {
                    -0.35
                } else {
                    -0.75
                };
                pool.push((gen, prior));
            }
        }

        if pool.len() < 2 {
            let out: Vec<String> = pool.into_iter().map(|(w, _)| w).take(limit).collect();
            return (out, false);
        }

        let refs: Vec<&str> = pool.iter().map(|(w, _)| w.as_str()).collect();
        let lm_scores = self.score_candidates(context, &refs);
        let has_words = refs.iter().any(|word| word.chars().count() > 1);
        let mut scored: Vec<(usize, f32)> = pool
            .iter()
            .enumerate()
            .filter_map(|(index, (word, prior))| {
                let score = lm_scores[index];
                let single = word.chars().count() == 1;
                if single && has_words {
                    let fragment = refs
                        .iter()
                        .any(|longer| *longer != word && longer.starts_with(word));
                    if fragment || score < -3.5 {
                        return None;
                    }
                }
                let penalty = if single && has_words { 1.25 } else { 0.0 };
                Some((index, prior + 1.35 * score - penalty))
            })
            .collect();
        scored.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

        let original_first = seeds.first().copied();
        let mut out: Vec<String> = Vec::with_capacity(limit);
        for (idx, _) in scored {
            if out.len() >= limit {
                break;
            }
            out.push(pool[idx].0.clone());
        }
        // A short context can leave just a handful of high-confidence words.
        // Keep independent lexical continuations available in the unused slots.
        for &seed in seeds.iter().take(10) {
            if out.len() >= limit {
                break;
            }
            if !seed.is_empty()
                && !out
                    .iter()
                    .any(|word| word == seed || word.starts_with(seed))
            {
                out.push(seed.to_owned());
            }
        }
        for &seed in seeds.iter().skip(10) {
            if out.len() >= limit {
                break;
            }
            if (!has_words || seed.chars().count() > 1) && !out.iter().any(|w| w == seed) {
                out.push(seed.to_owned());
            }
        }
        let promoted = out
            .first()
            .is_some_and(|top| Some(top.as_str()) != original_first);
        (out, promoted)
    }

    /// Rerank a full candidate slice in-place: only reorders the top competing non-pinned
    /// candidates that share the same `consumed_syllables` span as the top unpinned candidate.
    pub fn rerank_candidates(&self, committed_context: &str, candidates: &mut [Candidate]) {
        let Some((start, end)) = competing_slice(
            candidates
                .iter()
                .map(|item| (!item.pinned).then_some(item.consumed_syllables)),
        ) else {
            return;
        };
        let slice = &mut candidates[start..end];
        let texts: Vec<&str> = slice.iter().map(|c| c.text.as_str()).collect();
        let neural_scores = self.score_candidates(committed_context, &texts);

        let rows: Vec<_> = slice
            .iter()
            .zip(neural_scores)
            .map(|(item, score)| {
                (
                    item.text.as_str(),
                    item.pinyin.as_str(),
                    item.score,
                    item.user_boosted,
                    score,
                )
            })
            .collect();
        let combined = rank_in_context(&rows, self.lambda, committed_context);

        let original: Vec<Candidate> = slice.to_vec();
        for (dst, (src_idx, new_score)) in combined.into_iter().enumerate() {
            let mut item = original[src_idx].clone();
            item.score = new_score;
            slice[dst] = item;
        }
    }

    fn forward_token(&self, token_id: usize, pos: usize, kv: &mut KvCache, out_hidden: &mut [f32]) {
        let d = self.cfg.n_embd;
        let n_head = self.cfg.n_head;
        let head_dim = d / n_head;
        let inner = self.cfg.n_inner;

        // Embedding: wte[token_id] (Q4_0 or INT8 dequantized) + wpe[pos] (FP32)
        let wpe_base = self.layout.wpe + pos * d * 4;
        if self.cfg.version == VERSION_Q4 {
            let groups = d / Q4_GROUP_SIZE;
            let bytes = &self.mmap[..];
            let scale_row_off = self.layout.wte_scales + token_id * groups * 2;
            let q_row_off = self.layout.wte_q + token_id * (d / 2);
            for g in 0..groups {
                let ws = f16_to_f32(u16_at(bytes, scale_row_off + g * 2));
                let p_off = q_row_off + g * 16;
                let base = g * Q4_GROUP_SIZE;
                for j in 0..16 {
                    let b = bytes[p_off + j];
                    let w0 = ((i32::from(b & 0x0F) - 8) as f32) * ws;
                    let w1 = ((i32::from(b >> 4) - 8) as f32) * ws;
                    out_hidden[base + j] = w0 + f32_at(bytes, wpe_base + (base + j) * 4);
                    out_hidden[base + 16 + j] = w1 + f32_at(bytes, wpe_base + (base + 16 + j) * 4);
                }
            }
        } else {
            let wte_scale = self.read_f32(self.layout.wte_scales + token_id * 4);
            let wte_row = self.read_i8_slice(self.layout.wte_q + token_id * d, d);
            for i in 0..d {
                out_hidden[i] = (wte_row[i] as f32) * wte_scale + self.read_f32(wpe_base + i * 4);
            }
        }

        let mut norm_buf = vec![0.0f32; d];
        let mut qkv = vec![0.0f32; 3 * d];
        let mut attn_out = vec![0.0f32; d];
        let mut proj_buf = vec![0.0f32; d];
        let mut mlp_hidden = vec![0.0f32; inner];
        let mut att_scores = vec![0.0f32; pos + 1];
        let inv_sqrt_dk = 1.0 / (head_dim as f32).sqrt();

        for (layer_idx, layer) in self.layout.layers.iter().enumerate() {
            // 1. Pre-LN 1
            self.layer_norm(out_hidden, layer.ln1_w, layer.ln1_b, &mut norm_buf);
            // 2. QKV projection
            self.matvec_q8(&norm_buf, layer.c_attn, &mut qkv);
            let q = &qkv[..d];
            kv.key_mut(layer_idx, pos).copy_from_slice(&qkv[d..2 * d]);
            kv.val_mut(layer_idx, pos)
                .copy_from_slice(&qkv[2 * d..3 * d]);

            // 3. Causal multi-head self-attention over 0..=pos
            attn_out.fill(0.0);
            for h in 0..n_head {
                let h_off = h * head_dim;
                let qh = &q[h_off..h_off + head_dim];
                let mut max_s = f32::NEG_INFINITY;
                for (t, score_slot) in att_scores.iter_mut().enumerate().take(pos + 1) {
                    let kh = &kv.key_slice(layer_idx, t)[h_off..h_off + head_dim];
                    let mut dot = 0.0f32;
                    for i in 0..head_dim {
                        dot += qh[i] * kh[i];
                    }
                    let s = dot * inv_sqrt_dk;
                    *score_slot = s;
                    if s > max_s {
                        max_s = s;
                    }
                }
                let mut sum_exp = 0.0f32;
                for s in &mut att_scores[..=pos] {
                    *s = (*s - max_s).exp();
                    sum_exp += *s;
                }
                let inv_sum = 1.0 / sum_exp;
                let out_h = &mut attn_out[h_off..h_off + head_dim];
                for (t, &score) in att_scores.iter().enumerate().take(pos + 1) {
                    let w = score * inv_sum;
                    let vh = &kv.val_slice(layer_idx, t)[h_off..h_off + head_dim];
                    for i in 0..head_dim {
                        out_h[i] += w * vh[i];
                    }
                }
            }

            // 4. Attention output projection + residual
            self.matvec_q8(&attn_out, layer.c_proj, &mut proj_buf);
            for i in 0..d {
                out_hidden[i] += proj_buf[i];
            }

            // 5. Pre-LN 2 + MLP (c_fc -> gelu_new -> c_proj) + residual
            self.layer_norm(out_hidden, layer.ln2_w, layer.ln2_b, &mut norm_buf);
            self.matvec_q8(&norm_buf, layer.mlp_fc, &mut mlp_hidden);
            for v in &mut mlp_hidden {
                *v = gelu_new(*v);
            }
            self.matvec_q8(&mlp_hidden, layer.mlp_proj, &mut proj_buf);
            for i in 0..d {
                out_hidden[i] += proj_buf[i];
            }
        }

        // Final layer norm
        self.layer_norm(
            out_hidden,
            self.layout.ln_f_w,
            self.layout.ln_f_b,
            &mut norm_buf,
        );
        out_hidden.copy_from_slice(&norm_buf);
        kv.len = pos + 1;
    }

    fn lm_head_log_probs(&self, hidden: &[f32]) -> Vec<f32> {
        let vocab = self.cfg.vocab_size;
        let d = self.cfg.n_embd;
        let (xq, x_scale) = quantize_vec_i8(hidden);
        let mut logits = vec![0.0f32; vocab];
        let scales_off = self.layout.wte_scales;
        let bytes = &self.mmap[..];

        if self.cfg.version == VERSION_Q4 {
            let groups = d / Q4_GROUP_SIZE;
            let row_q_bytes = d / 2;
            let row_s_bytes = groups * 2;
            let w_base = self.layout.wte_q;
            let threads = 4usize.min(vocab / 256).max(1);
            let chunk_rows = vocab.div_ceil(threads);
            std::thread::scope(|s| {
                for (t_idx, out_chunk) in logits.chunks_mut(chunk_rows).enumerate() {
                    let row_start = t_idx * chunk_rows;
                    let xq_ref = xq.as_slice();
                    s.spawn(move || {
                        for (local_r, slot) in out_chunk.iter_mut().enumerate() {
                            let r = row_start + local_r;
                            let w_packed =
                                &bytes[w_base + r * row_q_bytes..w_base + (r + 1) * row_q_bytes];
                            let w_scales = &bytes
                                [scales_off + r * row_s_bytes..scales_off + (r + 1) * row_s_bytes];
                            *slot = dot_q4_row(w_packed, w_scales, xq_ref) * x_scale;
                        }
                    });
                }
            });
        } else {
            let weights = self.read_i8_slice(self.layout.wte_q, vocab * d);
            let threads = 4usize.min(vocab / 256).max(1);
            let chunk_rows = vocab.div_ceil(threads);
            std::thread::scope(|s| {
                for (t_idx, out_chunk) in logits.chunks_mut(chunk_rows).enumerate() {
                    let row_start = t_idx * chunk_rows;
                    let xq_ref = xq.as_slice();
                    s.spawn(move || {
                        for (local_r, slot) in out_chunk.iter_mut().enumerate() {
                            let r = row_start + local_r;
                            let w_row = &weights[r * d..(r + 1) * d];
                            let w_scale = f32_at(bytes, scales_off + r * 4);
                            *slot = (dot_i8(w_row, xq_ref) as f32) * (w_scale * x_scale);
                        }
                    });
                }
            });
        }

        let max_v = logits.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        let sum_exp: f32 = logits.iter().map(|&v| (v - max_v).exp()).sum();
        let lse = max_v + sum_exp.ln();
        for v in &mut logits {
            *v -= lse;
        }
        logits
    }

    fn layer_norm(&self, x: &[f32], w_off: usize, b_off: usize, out: &mut [f32]) {
        let n = x.len() as f32;
        let mean = x.iter().sum::<f32>() / n;
        let var = x.iter().map(|&v| (v - mean) * (v - mean)).sum::<f32>() / n;
        let inv_std = 1.0 / (var + self.cfg.ln_eps).sqrt();
        let bytes = &self.mmap[..];
        for (i, &v) in x.iter().enumerate() {
            let w = f32_at(bytes, w_off + i * 4);
            let b = f32_at(bytes, b_off + i * 4);
            out[i] = (v - mean) * inv_std * w + b;
        }
    }

    fn matvec_q8(&self, x: &[f32], mat: MatrixOffsets, out: &mut [f32]) {
        let (xq, x_scale) = quantize_vec_i8(x);
        let cols = mat.cols;
        let rows = mat.rows;
        let bytes = &self.mmap[..];

        if self.cfg.version == VERSION_Q4 {
            let groups = cols / Q4_GROUP_SIZE;
            let row_q_bytes = cols / 2;
            let row_s_bytes = groups * 2;
            let w_base = mat.weights;
            let s_base = mat.scales;
            let threads = if rows * cols >= 2_000_000 { 4 } else { 1 };
            if threads == 1 {
                for (r, slot) in out.iter_mut().enumerate().take(rows) {
                    let w_packed = &bytes[w_base + r * row_q_bytes..w_base + (r + 1) * row_q_bytes];
                    let w_scales = &bytes[s_base + r * row_s_bytes..s_base + (r + 1) * row_s_bytes];
                    let bias = f32_at(bytes, mat.bias + r * 4);
                    *slot = dot_q4_row(w_packed, w_scales, &xq) * x_scale + bias;
                }
                return;
            }
            let chunk_rows = rows.div_ceil(threads);
            std::thread::scope(|s| {
                for (t_idx, out_chunk) in out.chunks_mut(chunk_rows).enumerate() {
                    let row_start = t_idx * chunk_rows;
                    let xq_ref = xq.as_slice();
                    s.spawn(move || {
                        for (local_r, slot) in out_chunk.iter_mut().enumerate() {
                            let r = row_start + local_r;
                            let w_packed =
                                &bytes[w_base + r * row_q_bytes..w_base + (r + 1) * row_q_bytes];
                            let w_scales =
                                &bytes[s_base + r * row_s_bytes..s_base + (r + 1) * row_s_bytes];
                            let bias = f32_at(bytes, mat.bias + r * 4);
                            *slot = dot_q4_row(w_packed, w_scales, xq_ref) * x_scale + bias;
                        }
                    });
                }
            });
            return;
        }

        let weights = self.read_i8_slice(mat.weights, rows * cols);

        // Only fan out across worker threads for large matrices where compute dominates
        // OS thread-spawn overhead (especially on mobile Android ARM64 cores).
        let threads = if rows * cols >= 2_000_000 { 4 } else { 1 };
        if threads == 1 {
            for (r, slot) in out.iter_mut().enumerate().take(rows) {
                let w_row = &weights[r * cols..(r + 1) * cols];
                let w_scale = f32_at(bytes, mat.scales + r * 4);
                let bias = f32_at(bytes, mat.bias + r * 4);
                *slot = (dot_i8(w_row, &xq) as f32) * (w_scale * x_scale) + bias;
            }
            return;
        }

        let chunk_rows = rows.div_ceil(threads);
        std::thread::scope(|s| {
            for (t_idx, out_chunk) in out.chunks_mut(chunk_rows).enumerate() {
                let row_start = t_idx * chunk_rows;
                let xq_ref = xq.as_slice();
                s.spawn(move || {
                    for (local_r, slot) in out_chunk.iter_mut().enumerate() {
                        let r = row_start + local_r;
                        let w_row = &weights[r * cols..(r + 1) * cols];
                        let w_scale = f32_at(bytes, mat.scales + r * 4);
                        let bias = f32_at(bytes, mat.bias + r * 4);
                        *slot = (dot_i8(w_row, xq_ref) as f32) * (w_scale * x_scale) + bias;
                    }
                });
            }
        });
    }

    #[inline]
    fn read_f32(&self, offset: usize) -> f32 {
        f32_at(&self.mmap, offset)
    }

    #[inline]
    fn read_i8_slice(&self, offset: usize, len: usize) -> &[i8] {
        let bytes = &self.mmap[offset..offset + len];
        // SAFETY: `i8` has alignment 1 and identical layout to `u8`.
        unsafe { std::slice::from_raw_parts(bytes.as_ptr().cast::<i8>(), len) }
    }
}

impl ContextualReranker for NeuralLm {
    fn rerank(&self, committed_context: &str, top_candidates: &mut [Candidate]) {
        self.rerank_candidates(committed_context, top_candidates);
    }
}

#[inline]
fn gelu_new(x: f32) -> f32 {
    const SQRT_2_OVER_PI: f32 = 0.797_884_6;
    0.5 * x * (1.0 + (SQRT_2_OVER_PI * (x + 0.044_715 * x * x * x)).tanh())
}

#[inline]
fn quantize_vec_i8(x: &[f32]) -> (Vec<i8>, f32) {
    let max_abs = x.iter().fold(0.0f32, |m, &v| m.max(v.abs()));
    if max_abs <= 1e-12 {
        return (vec![0i8; x.len()], 1.0);
    }
    let scale = max_abs / 127.0;
    let inv = 127.0 / max_abs;
    let q = x
        .iter()
        .map(|&v| (v * inv).round().clamp(-127.0, 127.0) as i8)
        .collect();
    (q, scale)
}

#[inline]
fn dot_i8(a: &[i8], b: &[i8]) -> i32 {
    debug_assert_eq!(a.len(), b.len());
    #[cfg(target_arch = "aarch64")]
    {
        // Baseline ARM64 NEON (available on 100% of arm64-v8a Android and Apple Silicon).
        // Computes 16 i8*i8 -> i32 multiply-accumulates per iteration without overflow.
        unsafe {
            use std::arch::aarch64::{
                vaddq_s32, vaddvq_s32, vdupq_n_s32, vget_high_s8, vget_low_s8, vld1q_s8, vmull_s8,
                vpadalq_s16,
            };
            let mut sum0 = vdupq_n_s32(0);
            let mut sum1 = vdupq_n_s32(0);
            let n32 = a.len() & !31;
            let mut i = 0;
            while i < n32 {
                let va0 = vld1q_s8(a.as_ptr().add(i));
                let vb0 = vld1q_s8(b.as_ptr().add(i));
                let va1 = vld1q_s8(a.as_ptr().add(i + 16));
                let vb1 = vld1q_s8(b.as_ptr().add(i + 16));
                sum0 = vpadalq_s16(sum0, vmull_s8(vget_low_s8(va0), vget_low_s8(vb0)));
                sum1 = vpadalq_s16(sum1, vmull_s8(vget_high_s8(va0), vget_high_s8(vb0)));
                sum0 = vpadalq_s16(sum0, vmull_s8(vget_low_s8(va1), vget_low_s8(vb1)));
                sum1 = vpadalq_s16(sum1, vmull_s8(vget_high_s8(va1), vget_high_s8(vb1)));
                i += 32;
            }
            let n16 = a.len() & !15;
            while i < n16 {
                let va = vld1q_s8(a.as_ptr().add(i));
                let vb = vld1q_s8(b.as_ptr().add(i));
                sum0 = vpadalq_s16(sum0, vmull_s8(vget_low_s8(va), vget_low_s8(vb)));
                sum1 = vpadalq_s16(sum1, vmull_s8(vget_high_s8(va), vget_high_s8(vb)));
                i += 16;
            }
            let mut total = vaddvq_s32(vaddq_s32(sum0, sum1));
            while i < a.len() {
                total += i32::from(*a.get_unchecked(i)) * i32::from(*b.get_unchecked(i));
                i += 1;
            }
            total
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut acc0 = 0i32;
        let mut acc1 = 0i32;
        let mut acc2 = 0i32;
        let mut acc3 = 0i32;
        let a_chunks = a.chunks_exact(16);
        let b_chunks = b.chunks_exact(16);
        let a_rem = a_chunks.remainder();
        let b_rem = b_chunks.remainder();
        for (ac, bc) in a_chunks.zip(b_chunks) {
            acc0 += i32::from(ac[0]) * i32::from(bc[0])
                + i32::from(ac[1]) * i32::from(bc[1])
                + i32::from(ac[2]) * i32::from(bc[2])
                + i32::from(ac[3]) * i32::from(bc[3]);
            acc1 += i32::from(ac[4]) * i32::from(bc[4])
                + i32::from(ac[5]) * i32::from(bc[5])
                + i32::from(ac[6]) * i32::from(bc[6])
                + i32::from(ac[7]) * i32::from(bc[7]);
            acc2 += i32::from(ac[8]) * i32::from(bc[8])
                + i32::from(ac[9]) * i32::from(bc[9])
                + i32::from(ac[10]) * i32::from(bc[10])
                + i32::from(ac[11]) * i32::from(bc[11]);
            acc3 += i32::from(ac[12]) * i32::from(bc[12])
                + i32::from(ac[13]) * i32::from(bc[13])
                + i32::from(ac[14]) * i32::from(bc[14])
                + i32::from(ac[15]) * i32::from(bc[15]);
        }
        let mut total = acc0 + acc1 + acc2 + acc3;
        for (&x, &y) in a_rem.iter().zip(b_rem.iter()) {
            total += i32::from(x) * i32::from(y);
        }
        total
    }
}

#[inline]
fn u16_at(bytes: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([bytes[i], bytes[i + 1]])
}

#[inline]
fn f16_to_f32(bits: u16) -> f32 {
    let sign = u32::from(bits & 0x8000) << 16;
    let exp = u32::from((bits >> 10) & 0x1F);
    let mant = u32::from(bits & 0x03FF);
    let f_bits = if exp == 0 {
        if mant == 0 {
            sign
        } else {
            // Subnormal f16 -> normalized f32
            let mut m = mant;
            let mut e = 127u32 - 14;
            while (m & 0x0400) == 0 {
                m <<= 1;
                e -= 1;
            }
            sign | (e << 23) | ((m & 0x03FF) << 13)
        }
    } else if exp == 31 {
        sign | 0x7F80_0000 | (mant << 13)
    } else {
        sign | ((exp + (127 - 15)) << 23) | (mant << 13)
    };
    f32::from_bits(f_bits)
}

#[inline]
fn dot_q4_row(w_packed: &[u8], w_scales: &[u8], xq: &[i8]) -> f32 {
    let groups = xq.len() / Q4_GROUP_SIZE;
    let mut acc = 0.0f32;
    #[cfg(target_arch = "aarch64")]
    unsafe {
        use std::arch::aarch64::{
            vaddq_s32, vaddvq_s32, vandq_u8, vdupq_n_s8, vdupq_n_u8, vget_high_s8, vget_low_s8,
            vld1q_s8, vld1q_u8, vmull_s8, vpaddlq_s16, vreinterpretq_s8_u8, vshrq_n_u8, vsubq_s8,
        };
        let mask_low = vdupq_n_u8(0x0F);
        let bias8 = vdupq_n_s8(8);
        for g in 0..groups {
            let vp = vld1q_u8(w_packed.as_ptr().add(g * 16));
            let w_lo = vsubq_s8(vreinterpretq_s8_u8(vandq_u8(vp, mask_low)), bias8);
            let w_hi = vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(vp, 4)), bias8);
            let x_lo = vld1q_s8(xq.as_ptr().add(g * 32));
            let x_hi = vld1q_s8(xq.as_ptr().add(g * 32 + 16));
            let p0 = vmull_s8(vget_low_s8(w_lo), vget_low_s8(x_lo));
            let p1 = vmull_s8(vget_high_s8(w_lo), vget_high_s8(x_lo));
            let p2 = vmull_s8(vget_low_s8(w_hi), vget_low_s8(x_hi));
            let p3 = vmull_s8(vget_high_s8(w_hi), vget_high_s8(x_hi));
            let sum32 = vaddq_s32(
                vaddq_s32(vpaddlq_s16(p0), vpaddlq_s16(p1)),
                vaddq_s32(vpaddlq_s16(p2), vpaddlq_s16(p3)),
            );
            let block_dot = vaddvq_s32(sum32);
            let ws = f16_to_f32(u16_at(w_scales, g * 2));
            acc += (block_dot as f32) * ws;
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        for g in 0..groups {
            let p = &w_packed[g * 16..g * 16 + 16];
            let xb = &xq[g * 32..g * 32 + 32];
            let mut block_dot = 0i32;
            for j in 0..16 {
                let b = p[j];
                let w0 = i32::from(b & 0x0F) - 8;
                let w1 = i32::from(b >> 4) - 8;
                block_dot += w0 * i32::from(xb[j]) + w1 * i32::from(xb[16 + j]);
            }
            let ws = f16_to_f32(u16_at(w_scales, g * 2));
            acc += (block_dot as f32) * ws;
        }
    }
    acc
}

#[inline]
fn u32_at(bytes: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(bytes[i..i + 4].try_into().expect("4 bytes"))
}

#[inline]
fn f32_at(bytes: &[u8], i: usize) -> f32 {
    f32::from_le_bytes(bytes[i..i + 4].try_into().expect("4 bytes"))
}

fn validate(bytes: &[u8], vocab_lines: usize) -> Result<(ModelConfig, Layout)> {
    if bytes.len() < HEADER_LEN || &bytes[..8] != MAGIC {
        return Err(invalid("invalid neural LM header"));
    }
    let version = u32_at(bytes, 8);
    if version != VERSION_INT8 && version != VERSION_Q4 {
        return Err(invalid("unsupported neural LM version"));
    }
    let cfg = ModelConfig {
        version,
        vocab_size: u32_at(bytes, 12) as usize,
        n_ctx: u32_at(bytes, 16) as usize,
        n_embd: u32_at(bytes, 20) as usize,
        n_head: u32_at(bytes, 24) as usize,
        n_layer: u32_at(bytes, 28) as usize,
        n_inner: u32_at(bytes, 32) as usize,
        cls_id: u32_at(bytes, 36) as usize,
        unk_id: u32_at(bytes, 40) as usize,
        ln_eps: f32::from_bits(u32_at(bytes, 44)),
    };
    if cfg.vocab_size == 0
        || cfg.vocab_size != vocab_lines
        || cfg.n_ctx == 0
        || cfg.n_embd == 0
        || cfg.n_head == 0
        || cfg.n_embd % cfg.n_head != 0
        || cfg.n_layer == 0
        || cfg.n_inner == 0
        || (version == VERSION_Q4
            && (cfg.n_embd % Q4_GROUP_SIZE != 0 || cfg.n_inner % Q4_GROUP_SIZE != 0))
        || cfg.cls_id >= cfg.vocab_size
        || cfg.unk_id >= cfg.vocab_size
        || !cfg.ln_eps.is_finite()
        || cfg.ln_eps <= 0.0
    {
        return Err(invalid("invalid neural LM dimensions or vocab mismatch"));
    }

    let expected_crc = u32_at(bytes, 48);
    let mut hasher = crc32fast::Hasher::new();
    hasher.update(&bytes[..48]);
    hasher.update(&[0u8; 4]);
    hasher.update(&bytes[52..]);
    if hasher.finalize() != expected_crc {
        return Err(invalid("neural LM CRC-32 checksum mismatch"));
    }

    let mut cursor = HEADER_LEN;
    let take = |cursor: &mut usize, count: usize| -> Result<usize> {
        let start = *cursor;
        *cursor = cursor
            .checked_add(count)
            .ok_or_else(|| invalid("neural LM size overflow"))?;
        Ok(start)
    };
    let take_mat = |cursor: &mut usize, rows: usize, cols: usize| -> Result<MatrixOffsets> {
        let bias = take(cursor, rows * 4)?;
        let (scales, weights) = if version == VERSION_Q4 {
            let s = take(cursor, rows * (cols / Q4_GROUP_SIZE) * 2)?;
            let w = take(cursor, rows * (cols / 2))?;
            (s, w)
        } else {
            let s = take(cursor, rows * 4)?;
            let w = take(cursor, rows * cols)?;
            (s, w)
        };
        Ok(MatrixOffsets {
            bias,
            scales,
            weights,
            rows,
            cols,
        })
    };

    let d = cfg.n_embd;
    let (wte_scales, wte_q) = if version == VERSION_Q4 {
        let s = take(&mut cursor, cfg.vocab_size * (d / Q4_GROUP_SIZE) * 2)?;
        let w = take(&mut cursor, cfg.vocab_size * (d / 2))?;
        (s, w)
    } else {
        let s = take(&mut cursor, cfg.vocab_size * 4)?;
        let w = take(&mut cursor, cfg.vocab_size * d)?;
        (s, w)
    };
    let wpe = take(&mut cursor, cfg.n_ctx * d * 4)?;

    let mut layers = Vec::with_capacity(cfg.n_layer);
    for _ in 0..cfg.n_layer {
        let ln1_w = take(&mut cursor, d * 4)?;
        let ln1_b = take(&mut cursor, d * 4)?;
        let c_attn = take_mat(&mut cursor, 3 * d, d)?;
        let c_proj = take_mat(&mut cursor, d, d)?;
        let ln2_w = take(&mut cursor, d * 4)?;
        let ln2_b = take(&mut cursor, d * 4)?;
        let mlp_fc = take_mat(&mut cursor, cfg.n_inner, d)?;
        let mlp_proj = take_mat(&mut cursor, d, cfg.n_inner)?;
        layers.push(LayerOffsets {
            ln1_w,
            ln1_b,
            c_attn,
            c_proj,
            ln2_w,
            ln2_b,
            mlp_fc,
            mlp_proj,
        });
    }
    let ln_f_w = take(&mut cursor, d * 4)?;
    let ln_f_b = take(&mut cursor, d * 4)?;
    if cursor != bytes.len() {
        return Err(invalid(format!(
            "neural LM byte length mismatch: expected {cursor}, got {}",
            bytes.len()
        )));
    }

    Ok((
        cfg,
        Layout {
            wte_scales,
            wte_q,
            wpe,
            layers,
            ln_f_w,
            ln_f_b,
        },
    ))
}
