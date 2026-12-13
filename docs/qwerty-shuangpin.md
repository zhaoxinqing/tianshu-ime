# 中文全键双拼

Android：天枢输入法 → 中文输入方式与手感 → 当前模式 → 全键双拼或 14 键对应方案。iOS：天枢输入法 → 输入与外观 → 中文输入模式 → 全键双拼或 14 键对应方案。键盘空闲时轻点工具栏输入模式图标，依次切换九宫格双拼、九宫格全拼、26 键全拼、全键双拼、14 键全拼、14 键双拼。首次从全拼循环进入时用小鹤，之后记住上次选的方案。原设置和九宫格自定义 JSON 不迁移、不覆盖。

### 14 键试用

布局为 `QW ER TY UI OP` / `AS DF GH JK L` / `ZX CV BN M`，微软与搜狗使用 `L;`。轻点一组同时考虑两种读音；在同一键上左滑选左字母、右滑选右字母，例如 `BN` 右滑、`UI` 右滑可精确输入 `ni`。点左侧拼音锁定读音，双拼完成一对后展开候选可按首笔筛选。英文面板仍为普通 26 键。

| 模式 | 轻点顺序 | 选词 |
| --- | --- | --- |
| 14 键全拼 | BN UI GH AS OP | 你好 |
| 小鹤双拼 | BN UI GH CV | 你好 |
| 自然码 | BN UI GH JK | 你好 |
| 微软 / 搜狗 | M L; TY M | 明天 |
| 智能 ABC | M TY TY QW | 明天 |
| 拼音加加 | M QW TY JK | 明天 |

模式号 12 是 14 键全拼，13–18 对应原 3–8 的六套双拼。每次轻点传组首的大写字母，精确滑动传小写字母或分号。Rust 从同一套 26 键方案派生分组音节和键帽，继续使用本地词典、上下文与可选离线重排。双拼键帽助记开关由 14 / 26 键共用。

每字两键，连打后点候选或空格确认，也可以先点首字再选余下部分。键帽上 `零` 是无声母音节的首键，`zh/ch/sh` 标注特殊声母；同键多个韵母可上下分列。首键后仅在可接续键上显示实际韵母，不合法的组合不追加。输入完整音节后左侧「分词」可插入边界；退格按键撤销。空闲或待输韵母时点左侧「助记」即切换提示，也可在同一设置区切换「全键双拼助记」，不改变方案。想输入英文或分号标点请切换「中 / 英」或「符」。

| 模式号 / 方案 | zh / ch / sh | 爱、昂、儿 | 女、略、学 | 中国 | 明天 |
| --- | --- | --- | --- | --- | --- |
| 3 小鹤双拼 | v i u | ai ah er | nv lt xt | vsgo | mktm |
| 4 自然码 | v i u | ai ah er | nv lt xt | vsgo | mytm |
| 5 微软双拼 | v i u | ol oh or | ny lv xt | vsgo | m;tm |
| 6 搜狗双拼 | v i u | ol oh or | ny lt xt | vsgo | m;tm |
| 7 智能 ABC | a e v | ol oh or | nv lm xm | asgo | mytw |
| 8 拼音加加 | v u i | as ag eq | nv lx xx | vygo | mqtj |

微软和搜狗的第二排有独立 `;` 键，对应 `ing`。两者选用经典分号版，不是 Y 代分号版。`ü` 对应表中的 `v` 韵母（微软和搜狗为 Y 键，其他为 V）；`j/q/x/y + u` 同时接受 U 和本方案的 ü 键。`lo` 存在 `lo/luo` 重码，均保留供词典排序。智能 ABC 的 `ei` 是 `chi`，零声母 `ei` 用 `oq`。拼音加加 `er` 为 `en`，`eq` 为 `er`，另兼容 O 起始的零声母编码。

## 码表与版本

对应 [离线定义](../shared-assets/schemes/qwerty-shuangpin.json) 的数组顺序固定为模式号 3–8；0–2 为旧模式。`zero` 和可选 `zero_alias` 顺序为 `a ai an ang ao e ei en eng er o ou`。Rust 编译时内嵌，按 [词典音节](../shared-assets/schemes/mandarin-syllables.txt) 生成编码索引与提示。键盘经 JNI / C ABI 缓存同源提示：空前缀为静态键帽（换行分隔特殊声母与韵母），非空前缀为可接续键，不需要联网或另行下载。

对照固定提交的公开方案表，非厂商客户端特定年度或移动端变体：

- [BlueSky-07/Shuang 5a5e71e](https://github.com/BlueSky-07/Shuang/tree/5a5e71e1ebeab2894f40121d680b9942e30609bb/keyboard/scheme)：依次对照 `xiaohe.js`、`ziranma.js`、`weiruan.js`、`sougou.js`、`zhinengabc.js`、`pinyinjiajia.js` 的三排键和零声母表。微软 `üe=V`、`ue=T` 与搜狗 `üe/ue=T` 按此区分。
- [Fcitx libime 53df6a2 键位](https://github.com/fcitx/libime/blob/53df6a248793f9a00c1769e658630de313f3e419/src/libime/pinyin/shuangpindata.h) 和 [零声母处理](https://github.com/fcitx/libime/blob/53df6a248793f9a00c1769e658630de313f3e419/src/libime/pinyin/shuangpinprofile.cpp)：核对 Xiaohe、Ziranma、MS、ABC、PinyinJiajia。智能 ABC 的 `üe` 采用该表和 Rime 的 M，而非前述练习图的 V，避免 `lü/lüe` 重码；拼音加加 `üe` 用 X。自然码与小鹤只采用上表自然零声母，不混入其他实现的扩展码。
- [Rime double-pinyin 01a1328](https://github.com/rime/rime-double-pinyin/tree/01a13287cbd27819be1c34fa1ddc1b3643d5001b)：核对 `double_pinyin{,_flypy,_mspy,_abc,_pyjj}.schema.yaml` 的拼写运算，参考 `jqxy` 的 U/ü 兼容处理；微软不额外混用两种 `üe` 键，拼音加加兼容 `o` 起始。

独立参考样例与全音节、冲突、删键、分段及模式测试：`cargo test --release --locked -p migala-core --test qwerty`。内核仍使用现有词典、模糊音、候选与学习通道，不将原始双拼码写为用户词典读音。
