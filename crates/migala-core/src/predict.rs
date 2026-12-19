use std::collections::HashSet;

use crate::{acronym::LexiconAux, decoder::UserCache, dictionary::StaticDictionary};

pub(crate) fn is_cjk_ideograph(ch: char) -> bool {
    matches!(
        u32::from(ch),
        0x3007 | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF
            | 0x20000..=0x2A6DF | 0x2A700..=0x2EE5F | 0x2F800..=0x2FA1F | 0x30000..=0x3347F
    )
}

/// Stage-1 fast (< 0.2 ms) post-commit next-word prediction engine shared across Android & iOS:
/// Combines UserDict personal phrase continuations, conversational Mandarin collocations,
/// `StaticDictionary` outgoing bigrams, and multi-char dictionary phrase suffixes.
pub(crate) fn predict_next_words(
    context: &str,
    dictionary: &StaticDictionary,
    aux: &LexiconAux,
    user_cache: &UserCache,
    last_static_id: Option<u32>,
    limit: usize,
) -> Vec<String> {
    if limit == 0 || context.is_empty() {
        return Vec::new();
    }
    // Only trigger predictions immediately after Chinese ideographs (never after punctuation/space/ASCII).
    let Some(last_ch) = context.chars().last() else {
        return Vec::new();
    };
    if !is_cjk_ideograph(last_ch) {
        return Vec::new();
    }

    let tail_chars: Vec<char> = context
        .chars()
        .rev()
        .take_while(|&c| is_cjk_ideograph(c))
        .take(6)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    if tail_chars.is_empty() {
        return Vec::new();
    }

    let tail_str: String = tail_chars.iter().collect();
    let tail_len = tail_chars.len();
    let last_1: String = tail_chars[tail_len - 1..].iter().collect();
    let last_2: Option<String> =
        (tail_len >= 2).then(|| tail_chars[tail_len - 2..].iter().collect());
    let last_3: Option<String> =
        (tail_len >= 3).then(|| tail_chars[tail_len - 3..].iter().collect());

    let exclusions: HashSet<_> = user_cache
        .prediction_exclusions(context)
        .into_iter()
        .collect();
    let mut out = Vec::with_capacity(limit);
    let mut seen = HashSet::with_capacity(limit * 2);
    let mut push = |word: &str| -> usize {
        if out.len() >= limit
            || word.is_empty()
            || user_cache.blocked_text(word)
            || exclusions.contains(&word)
        {
            return out.len();
        }
        // Avoid echoing the exact trailing word just committed (e.g. "中国" -> "中国").
        if word == last_1 || last_2.as_deref() == Some(word) || last_3.as_deref() == Some(word) {
            return out.len();
        }
        if seen.insert(word.to_owned()) {
            out.push(word.to_owned());
        }
        out.len()
    };

    // 1. Personal UserDict phrase continuations (highest loyalty!)
    if !user_cache.is_empty() {
        let mut user_hits: Vec<(bool, i64, i64, &str)> = Vec::new();
        for rows in user_cache.groups.values() {
            for row in rows {
                let uw = &row.0;
                if uw.blocked || (uw.frequency == 0 && !uw.pinned) {
                    continue;
                }
                for (offset, (byte, _)) in tail_str.char_indices().enumerate() {
                    let matched = tail_len - offset;
                    let Some(rest) = uw.word.strip_prefix(&tail_str[byte..]) else {
                        continue;
                    };
                    if rest.is_empty()
                        || (matched == 1 && rest.chars().count() > 3)
                        || !rest.chars().all(is_cjk_ideograph)
                    {
                        continue;
                    }
                    let weight = uw.frequency.saturating_mul((matched * matched) as i64);
                    user_hits.push((uw.pinned, weight, uw.last_used_at, rest));
                    break;
                }
            }
        }
        user_hits.sort_unstable_by(|a, b| {
            b.0.cmp(&a.0)
                .then(b.1.cmp(&a.1))
                .then(b.2.cmp(&a.2))
                .then(a.3.cmp(b.3))
        });
        for (_, _, _, suffix) in user_hits.into_iter().take(3) {
            push(suffix);
        }
    }

    // 2. StaticDictionary outgoing Bigrams (`from -> to`)
    let mut bigram_sources = Vec::with_capacity(3);
    if let Some(id) = last_static_id {
        bigram_sources.push(id);
    }
    if let Some(ref p2) = last_2 {
        if let Some(id) = aux.word_id(dictionary, p2) {
            if !bigram_sources.contains(&id) {
                bigram_sources.push(id);
            }
        }
    }
    if let Some(id) = aux.word_id(dictionary, &last_1) {
        if !bigram_sources.contains(&id) {
            bigram_sources.push(id);
        }
    }
    for src_id in bigram_sources {
        let mut nexts: Vec<(u32, u16)> = dictionary.bigrams_from(src_id).collect();
        nexts.sort_unstable_by_key(|a| std::cmp::Reverse(a.1));
        for (to_id, _) in nexts
            .into_iter()
            .take_while(|pair| pair.1 >= crate::dictionary::quantize_log_probability(0.13))
            .take(6)
        {
            if let Some(entry) = dictionary.entry(to_id as usize) {
                push(entry.word);
            }
        }
    }

    // 3. Curated daily conversational Mandarin collocations (longest suffix match first)
    for &(trigger, followups) in COLLOCATIONS {
        if tail_str.ends_with(trigger) {
            for &w in followups {
                push(w);
            }
        }
    }

    // 4. StaticDictionary multi-character phrase continuations (e.g. "中华" -> "人民共和国", "生日" -> "快乐")
    if tail_len >= 2 {
        let c0 = tail_chars[tail_len - 2];
        let c1 = tail_chars[tail_len - 1];
        let p2 = last_2.as_deref().unwrap_or("");
        for &id in aux.prefix2_ids(c0, c1) {
            if let Some(entry) = dictionary.entry(id as usize) {
                if user_cache.blocked_text(entry.word) {
                    continue;
                }
                if let Some(rest) = entry.word.strip_prefix(p2) {
                    if !rest.is_empty() {
                        push(rest);
                    }
                }
            }
        }
    }
    let c_last = tail_chars[tail_len - 1];
    for &id in aux.prefix1_ids(c_last) {
        if let Some(entry) = dictionary.entry(id as usize) {
            if user_cache.blocked_text(entry.word) {
                continue;
            }
            if let Some(rest) = entry.word.strip_prefix(last_1.as_str()) {
                if !rest.is_empty() {
                    push(rest);
                }
            }
        }
    }

    // 5. Safe conversational particles fallback so prediction strip always feels responsive
    for fallback in ["的", "了", "吗", "呢", "吧", "啊", "和", "也"] {
        if push(fallback) >= limit.min(8) {
            break;
        }
    }

    out.truncate(limit);
    out
}

const COLLOCATIONS: &[(&str, &[&str])] = &[
    (
        "去医院",
        &["挂号", "看病", "检查", "开药", "复查", "看医生"],
    ),
    ("医院", &["挂号", "看病", "检查", "门诊", "急诊", "医生"]),
    ("不好", &["意思", "说", "办", "吃", "看", "用"]),
    (
        "不好意思",
        &["打扰了", "让您久等了", "我来晚了", "麻烦了", "啊"],
    ),
    (
        "谢谢",
        &["大家", "你", "老板", "支持", "理解", "关心", "配合"],
    ),
    (
        "祝你",
        &[
            "生日快乐",
            "新年快乐",
            "一路顺风",
            "工作顺利",
            "万事如意",
            "天天开心",
        ],
    ),
    ("生日", &["快乐", "礼物", "蛋糕", "派对", "愿望"]),
    ("新年", &["快乐", "好", "新气象", "大吉", "祝福"]),
    (
        "周末",
        &["愉快", "快乐", "去哪玩", "休息", "有空吗", "加班"],
    ),
    (
        "今天",
        &["天气", "下午", "晚上", "早上", "去", "真", "很", "有空吗"],
    ),
    (
        "明天",
        &[
            "见",
            "早上",
            "下午",
            "晚上",
            "天气",
            "去",
            "再说",
            "有时间吗",
        ],
    ),
    ("昨天", &["晚上", "下午", "说的", "去的", "已经", "忘了"]),
    (
        "现在",
        &["可以", "在哪", "去", "开始", "怎么样", "忙吗", "出发"],
    ),
    (
        "已经",
        &["收到", "完成", "好了", "到了", "发了", "下班了", "解决了"],
    ),
    (
        "正在",
        &["处理", "路上", "开会", "忙", "加载", "修改", "看"],
    ),
    (
        "可以",
        &["的", "吗", "试试", "看看", "安排", "发我", "理解"],
    ),
    (
        "没有",
        &["问题", "时间", "办法", "收到", "关系", "事", "空"],
    ),
    ("觉得", &["怎么样", "可以", "挺好", "还行", "不错", "有点"]),
    ("喜欢", &["你", "吃", "看", "什么", "这个", "的"]),
    ("需要", &["什么", "帮忙吗", "注意", "多久", "修改", "准备"]),
    ("希望", &["大家", "你", "可以", "能够", "一切顺利"]),
    (
        "大家",
        &["好", "早上好", "辛苦了", "一起", "注意安全", "看看"],
    ),
    (
        "我们",
        &["一起", "去", "现在", "今天", "明天", "可以", "公司"],
    ),
    ("你们", &["好", "在哪", "几点", "去吗", "觉得呢"]),
    ("他们", &["说", "已经", "在", "去", "公司"]),
    (
        "中国",
        &["人", "人民", "经济", "文化", "市场", "移动", "队"],
    ),
    ("中华", &["人民共和国", "民族", "文化", "儿女"]),
    ("人工", &["智能", "客服", "审核", "服务"]),
    ("输入", &["法", "框", "密码", "内容", "方式"]),
    ("工作", &["顺利", "时间", "日", "内容", "汇报", "忙"]),
    ("会议", &["室", "纪要", "时间", "通知", "结束", "开始"]),
    ("参加", &["会议", "活动", "培训", "面试", "考试"]),
    ("下午", &["好", "见", "开会", "茶", "有空吗", "三点"]),
    ("早上", &["好", "见", "吃什么", "八点", "九点"]),
    ("晚上", &["好", "见", "吃什么", "一起", "回家", "休息"]),
    ("问题", &["不大", "解决了", "是", "在哪", "反馈", "处理"]),
    ("方案", &["已经", "确定", "修改", "对比", "可行", "讨论"]),
    ("手机", &["号", "没电了", "号码", "上", "充电", "壳"]),
    ("电脑", &["上", "卡了", "重启", "桌面", "配置"]),
    ("收到", &["了", "谢谢", "马上处理", "请放心", "回复"]),
    ("辛苦", &["了", "大家", "你了", "啦"]),
    ("麻烦", &["你了", "帮我看下", "发一下", "问一下"]),
    ("怎么", &["样", "办", "回事", "说", "弄", "去", "了"]),
    ("什么", &["时候", "意思", "情况", "地方", "东西", "事"]),
    ("为什么", &["不", "会", "没有", "要", "这么"]),
    ("因为", &["所以", "今天", "时间", "这个", "有事"]),
    ("所以", &["我们", "现在", "就", "需要", "说"]),
    ("如果", &["有", "可以", "没有", "需要", "方便的话"]),
    ("虽然", &["但是", "有点", "不多", "很难"]),
    ("但是", &["可以", "我觉得", "还是", "没有", "要注意"]),
    ("我", &["们", "在", "觉得", "想", "去", "已经", "看", "先"]),
    ("你", &["好", "们", "在", "看", "觉得", "怎么", "说", "吃"]),
    ("他", &["们", "说", "在", "已经", "去", "的"]),
    ("她", &["们", "说", "在", "已经", "的"]),
    ("去", &["哪", "吃饭", "医院", "公司", "看看", "吧", "了"]),
    ("看", &["看", "一下", "到了", "病", "起来", "见", "电影"]),
    ("吃", &["饭", "什么", "了吗", "点东西", "火锅", "面"]),
    ("想", &["要", "去", "吃", "看", "问一下", "知道", "你"]),
    ("说", &["得对", "明", "话", "一下", "实话", "吧"]),
    ("在", &["吗", "哪", "家", "公司", "路上", "忙", "一起"]),
    ("有", &["空吗", "时间吗", "没有", "点", "问题", "事"]),
    ("是", &["的", "吗", "不是", "因为", "什么", "我"]),
    ("不", &["好意思", "用", "是", "知道", "行", "可以", "要"]),
    ("很", &["好", "棒", "快", "多", "开心", "重要", "喜欢"]),
    ("好", &["的", "吧", "像", "看", "吃", "久不见", "消息"]),
    ("真", &["的", "棒", "好", "不错", "厉害", "好看"]),
    ("先", &["去", "看", "这样", "吃饭", "忙", "走了"]),
    ("再", &["见", "说", "看看", "试一次", "发一下"]),
];
