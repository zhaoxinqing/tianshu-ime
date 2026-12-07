# 复现说明：天枢连续文本评测 v1

## 直接用数据（离线、不装 Python NLP 依赖）

从本机有 `5cd3527` 的仓库运行 `bash /绝对路径/attachments/reproduce.sh /绝对路径/tianshu-ime`。需要 Python 3、Rust 和本地已缓存的 Cargo 依赖（首次无缓存可预先 `cargo fetch --locked`），不需要 Java/Xcode/模型。脚本只在 `mktemp -d /tmp/tianshu-context.*` 的 `git archive` 副本里注入诊断钩子、编译 Rust 并生成输出，绝不改工作树/字典。正式评估从 `5cd3527` 加载 `sys_dict.bin`（SHA-256 `d073ec22bf9c4777059804b876394026e6737d5ffc01d4ddc0615851ec882459`）；`f6cfc5c` iOS 仅做源码调用核对。`raw/*.tsv` 是逐位置/逐学习轮原始产物，`raw/summary.txt` 为汇总。取得 `attachments/data/` 整个目录下的 `context-*` 文件即可原样置于 `crates/accuracy-bench/data/`，但本步未落库/提交；这不是构建资产，不进 APK/IPA。

未来提案的冷启门禁（参考数直接取已交付批次，不在本次重跑该榜）：正常工作树里 `cargo run --locked --release -p accuracy-bench -- --frequency-only --json /tmp/tianshu-cold.json`，再 `python3 /path/attachments/check_cold_gate.py /tmp/tianshu-cold.json`。应固定当前 `wordfreq-zh.tsv` 的哈希，并照常跑旧 673 句与分步选择、学习、隐私和回退测试；冷榜只作回归，不参与上线调参。候选人可进一步检查二字/三字、原榜逐词回退清单和长尾切片，防止宏观结果掩盖交互劣化。

## 确定性重新生成文本与切分

```sh
python3 -m venv /tmp/tianshu-corpus-venv
/tmp/tianshu-corpus-venv/bin/pip install jieba==0.42.1 pypinyin==0.55.0 opencc-python-reimplemented==0.1.7
/tmp/tianshu-corpus-venv/bin/python /path/attachments/prepare_corpus.py /path/tianshu-ime /path/attachments/data/context-documents.tsv /tmp/tianshu-regenerated
diff -qr -x '*.md' -x context-SHA256SUMS /path/attachments/data /tmp/tianshu-regenerated/data
```

`context-documents.tsv` 保留已选中的原始逐句导出，未改原文，并带作者和创建/修改日期。也可对源档案（[下载目录](https://downloads.tatoeba.org/exports/per_language/cmn/)、`cmn_sentences_detailed.tsv.bz2` 2026-12-05 06:29 UTC，固定 SHA 在 `context-LICENSE.md` 和脚本中）运行同一命令，把第二个参数换成 `.bz2`；不应使用下周浮动 URL 下的新文件替代老版。直接重跑指标无需依赖第三方站点。数据许可和排除项见 [context-LICENSE.md](data/context-LICENSE.md)。

1. 仅普通话 `cmn` 的公开连续贡献文本，创建日期明确且 **2024-01-01+**，作者不为空、含完整句标记与 12–80 个汉字，汉字占比 ≥80%；不按引擎召回、词频或正确率挑样本。采用 NFC/OpenCC `t2s`，去掉非汉字后对完整文章精确去重（保留源序第一项），每作者最多 160 条：按 `SHA256(UTF8('tianshu-context-v1|sample|'+ID))` 字节序选前 160 条。
2. 源条目（句子或多句段落）按 ID 升序；对规范化汉字串共享连续 12 字的文档做连通分组，`cluster` 用组内最小句 ID。`SHA256(UTF8('tianshu-context-v1|split|'+cluster))` 前 8 字节按大端无符号解析，`%5` 为 0/1 进观察集，其余验收集（预期 40:60；无 PRNG/随机种子，固定盐）。整篇以及同组案例只入一边，不随机切 token。`context-manifest.tsv` 列出每个实际条目、分区、组、作者、原文链接，`context-observation.tsv` 和 `context-holdout.tsv` 本身分开。已对冻结的原句重新生成并逐字节对比。数据划分之后允许共有自然高频词/搭配；未宣称作者隔离、跨领域、覆盖所有共享少于 12 字的近重复，或独立于未知的系统词典/神经权重训练数据。
3. 每段连续汉字用默认 Jieba 词典（HMM 关闭）分词；按整连续汉字段 pypinyin 的上下文结果对齐切词，声调省略、`v→ü`，每个字一音，无法编码不假造读音（本面板最终无此项）。`ctx_full` 是目标位前的同文档原前缀（没有拼接词表或取后文），`ctx2` 是当前连续汉字段的前两词，`prev` 前一词。标点等中断相邻转移，`ctx_full` 仍保留标点。所有分词是参考提交边界，不是假装真实键击日志/用户必逐词提交。`position` 对应简化规范化文本中的零基 Unicode 码点偏移，`sentence_start` 根据句终符启发判断；只有前缀长度为零才等于实验的空编辑器，而不是所有句首。

## 原始结果字段与对照

- `sp/qp.tsv` 的 `rank` 指当前完整前缀、逐键真引擎（无模型/无学习）；`cold` 同词同码净空；`prev_only/ctx2_rank` 是自然的一/二词文本输入；`exact_prev_rank` 忽略字符串恢复，使用分词和读音定位的词 ID，模拟理想提交边界而不假造存在的边；`no_seen_rank` 在同一程序中只关闭所有已见 Bigram 边，保留 resolver 和未知惩罚/上下文。该消融也会关掉目标词内部的已见转移。0=目标不可完整上屏，不是 0 名；Top-k 排名按原候选列表位置（含可见前缀/单字竞争），只有耗尽输入的字面正确目标才记命中。全拼容许产品本就存在的自动纠正/简拼边；主指标不强要求候选显示读音和标注完全一致。
- `text_edge/true_edge/actual_edge` 分别为相邻文字边、加标注读音边、实际恢复的前驱 ID→标注目标 ID 的字典边（**有边不等于 Viterbi 走了它**）；`pred` 是没输入目标任意按键时 Stage-1 `predict_next(None, 10)`，两模式本应相同，`boundary_pred` 强制参考前驱。两套指标必须分开。
- `slice/no_cap` 为连续可评分切片长度（不足 2 为 0）；`pool8/pool12` 是目标在同跨度/跨跨度的完整纯汉候选池位置，命中时分别用 `<=8` / `<=12`；名称是上限实验所用容量，原始值可超过上限。`pool` 是按原候选列表顺序取最多 32 个完整纯汉候选。`eligible_prefixes` 是输入目标时各次实际按键快照满足移动端切片条件的次数，与只看最终码的位置分开。相关上限不等于模型准确率、也不保证中间击键体验。
- 个人学习的 `feedback` 用观察集中出现次数前 100 个 2–3 字 (词,读音)，按次数降序/词+读音字典序定列表，共享一个模拟账号；每轮按观察集顺序每词选首个上下文，从产品 deferred API 点击目标，目标为所显示首位用 Default，否则 Correction，只有可选才模拟确认，再运行学习。留出同类账号词频样本只读不学习，眼前所有上下文为原文本；因样本固定，不是任意词三次显选的成功率。`forced_mispoints` 是低层每词每轮强加 +8 的**压力对照**，不是用户正常反馈也不保证上界。`aged` 把第 8 轮的所有落库时间戳统一回拨指定天数；读写时钟固定为 Unix 1796601600，8 轮无间隔，不冒充实测跨日。`coexist` 两词为观察词表中合计最常见的重码桶前两词，各放一个真实左文，交替约 40 次，两个全程同时评；仅无上下文的默认/改选决定更新。`freq` 是记录证据，不是分数（`aged` 行的该列无含义）。
- `summarize.py` 的非神经小探针只数观察集 `(前词文字,码)→目标`，前词分别用真实分词边界和末尾恢复（对照同观察集的码-only）；支持度 ≥2 且份额 ≥2/3 才允许将前 8 个完整汉语候选之一置顶。阈值固定，没有用留出挑参数；是同领域小样本离线重排，不是产品 Viterbi 路径的量产测量。给定制造的提交边界不等于真实主机可见的边界。95% 区间用 3,000 次按文档簇成对 bootstrap（固定种子 20261207）；极少事件下仅供读数，不能夸大统计把握。
