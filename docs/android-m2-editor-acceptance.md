# Android M2 跨应用编辑验收

## 提交契约

- API 34 起，普通编辑器提供有效的绝对折叠光标且有界上下文与预编辑起点一致时，输入法派发一次 `replaceText(p, p, text, 1, null)`。标准 `BaseInputConnection` 在应用端移除组合样式并插入文字，把两个端点分别裁到当时文末以内。选区、可见的正文漂移、已观测到的 UTF-16 代理对内部位置或不可用的读回会阻止提交。仅能提供相对上下文或分开的光标两侧读回时，需有已知折叠光标、匹配预编辑起点且没有已报告的活动组合范围，才派发一次标准 `commitText`。该路径同样受执行时应用改变选区或组合范围的影响。选区挡住未上屏候选时，收拢选区后可以再次点选。已上屏前段的尾候选只可在原光标位置重试。 [Android 14 Binder 接收端](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/RemoteInputConnectionImpl.java) · [Android 14 BaseInputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/BaseInputConnection.java)
- 应用可在派发与执行之间改文。标准实现可能用旧位置插入、裁到新文末，或在此期间出现在旧位置的 UTF-16 代理对中间插入。`InputConnection` 的接口默认实现依次结束组合、设置选区和提交，并忽略前两步的结果。若偏移失效或应用仍处于选择模式，默认实现可能替换应用的选区。远程 IME 无法查询接收端是否覆盖默认实现，也无法要求应用按某个正文版本写入。沙盒的协作编辑器在应用执行时核验连接、焦点、折叠光标和 UTF-16 边界，使用与普通编辑器相同的空范围公开调用。 [Android 15 BaseInputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-15.0.0_r1/core/java/android/view/inputmethod/BaseInputConnection.java) · [Android 15 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-15.0.0_r1/core/java/android/view/inputmethod/InputConnection.java)
- API 26–33 使用一次标准 `commitText(text, 1)`。允许有已知折叠光标的常规旧版输入，使用连接提供的有界上下文检查漂移。旧版没有绝对读回时，可使用选区回调和光标两侧的文字。已上报的活动组合范围、观测到的活动选区或状态变化会阻止提交。`commitText` 按执行时的范围编辑，应用新建或没有上报的组合范围仍可能被它替换。 [Android 8 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-8.0.0_r1/core/java/android/view/inputmethod/InputConnection.java) · [Android 11 分发](https://android.googlesource.com/platform/frameworks/base/+/android-11.0.0_r1/core/java/com/android/internal/view/IInputConnectionWrapper.java)
- 键盘持有未确认的预编辑。派发回执表示请求已发送。只有同一有效会话的有界读回与预期插入相符时才学习。选区或状态挡住提交时保留候选。已经派发但结果无法确认时提示检查正文，清除该次预编辑以免重复插入。无读回、过滤拒绝或截断时跳过学习。英文、数字和可映射的 ASCII 符号使用标准按键事件，显式退格保持原行为。非 ASCII 直输和 M3 听写共用 Unicode 上屏路径，敏感字段跳过该路径。

## 跨应用设备验收

1. 用 `adb devices -l` 选定本项目测试目标。记录 `adb shell getprop ro.build.version.sdk`、`adb shell getprop ro.product.cpu.abi` 和 `adb shell getconf PAGE_SIZE`。分别验证 API 30 和 34 或 35，并在可用时覆盖 API 26 下限、两种 ABI 和 16 KiB 设备。
2. 在 `platforms/android` 运行 `./gradlew :app:assembleDebug`，用 `adb install -r app/build/outputs/apk/debug/app-debug.apk` 安装。通过系统设置启用米旮旯并切换到它。
3. 把下列 Activity 放入单独的测试 App，使用包名 `org.zacard.migala.probe`，声明 `ProbeActivity` 为可启动 Activity。用 SDK 35 编译后安装。保留 `CHECKED = false` 和 `RACE = ""`，直接使用标准 `EditText` 的连接。输入 `8146`，正文在候选出现时仍为 `abcdefgh`，以此检查设备 JNI 装载和键盘内预编辑。点“中国”，或依次点“中”和“国”，两种操作都应得到 `abcde中国fgh`。复位后只按 `8`，检查预编辑右侧显示 `t/zh/sh`，左栏单列 `8` 并分别显示 `t`、`zh`、`sh`。轻点底排空格时插入空格、清除未上屏编码。横滑空格只移动光标。
4. 选中 `de` 后输入 `8146` 并点“中国”，预期候选和正文保留，键盘提示收拢选区。点“更新选中文字”，正文变为 `abcXYfgh`。收拢选区到 5 后再点原候选，预期 `abcXY中国fgh`。在编码后移动光标或切到另一文本框，再检查上一字段的正文和候选。启用 `LengthFilter(9)` 后点“中国”，预期 `abcde中fgh`，键盘提示未完整上屏。
5. 每轮复位，输入 `8146` 后点击“延时添加组合范围”。依次测试 `[1,3)`、`[5,6)`、`[4,6)`，可修改示例中 `setComposingRegion` 的参数。API 34+ 标准框预期 `abcde中国fgh`。API 30 收到组合范围回调时保留候选，点“结束组合范围”后原候选可重试。如果平台未报告该范围，记录 `commitText` 实际编辑的位置。建议也在 Compose、WebView 和项目常用应用上记录各自的读回及编辑行为。
6. 用 `CHECKED = true` 在 API 34+ 比较协作编辑器。将 `RACE` 改为 `selection`、`shortened` 或 `surrogate`，协作编辑器在执行时拒绝插入，保留应用的新正文。设为 `same-caret` 时预期 `abcXY中国fgh`。设 `CHECKED = false` 且 `RACE` 非空，可在请求交给标准连接前注入应用变更。`shortened` 时标准实现裁到新文末，`surrogate` 时可在新形成的代理对内部插入。宿主回归单独验证这些公开接口边界和 SQLite 无新增，并复现接口默认实现的选区覆盖。
7. 在 API 30 再连续上屏两次“中国”。观察应用结束组合后的候选能否继续输入。仓库的 `ProductionLegacyCommitTest` 另用确定顺序覆盖迟到的 `5→7` 活动通知、`7→9` 结束通知，以及迟到的结束通知与同位置新组合交错的情况。选区与组合回调都没有文档版本，旧系统也无法识别相同坐标的所有过期通知。

```java
package org.zacard.migala.probe;

import android.app.Activity;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputFilter;
import android.text.Selection;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.TextAttribute;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;

public final class ProbeActivity extends Activity {
    private static final boolean CHECKED = false;
    private static final String RACE = "";
    private InputConnection connection;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        EditText editor = new EditText(this) {
            @Override public InputConnection onCreateInputConnection(EditorInfo info) {
                connection = super.onCreateInputConnection(info);
                if ((CHECKED || !RACE.isEmpty()) && Build.VERSION.SDK_INT >= 34 && connection != null) {
                    if (CHECKED) {
                        if (info.extras == null) info.extras = new Bundle();
                        info.extras.putBoolean("org.zacard.migalaime.checked_insertion.v1", true);
                    }
                    connection = new ProbeConnection(connection, this);
                }
                return connection;
            }
        };
        editor.setText("abcdefgh");
        editor.setSelection(5);
        // editor.setFilters(new InputFilter[] { new InputFilter.LengthFilter(9) });
        Button arm = new Button(this);
        arm.setText("延时添加组合范围");
        Handler main = new Handler(Looper.getMainLooper());
        arm.setOnClickListener(v -> main.postDelayed(() -> {
            if (editor.hasFocus() && connection != null) connection.setComposingRegion(1, 3);
        }, 2000));
        Button finish = new Button(this);
        finish.setText("结束组合范围");
        finish.setOnClickListener(v -> {
            if (connection != null) connection.finishComposingText();
        });
        Button update = new Button(this);
        update.setText("更新选中文字");
        update.setOnClickListener(v -> {
            editor.getText().replace(3, 5, "XY");
            editor.setSelection(3, 5);
        });
        Button reset = new Button(this);
        reset.setText("复位");
        reset.setOnClickListener(v -> {
            editor.setText("abcdefgh");
            editor.requestFocus();
            editor.setSelection(5);
        });
        page.addView(editor);
        EditText second = new EditText(this);
        second.setText("next");
        page.addView(second);
        page.addView(arm);
        page.addView(finish);
        page.addView(update);
        page.addView(reset);
        setContentView(page);
        editor.requestFocus();
    }

    @android.annotation.TargetApi(34)
    private final class ProbeConnection extends InputConnectionWrapper {
        private final EditText editor;

        ProbeConnection(InputConnection input, EditText editor) {
            super(input, false);
            this.editor = editor;
        }

        @Override public boolean replaceText(int start, int end, CharSequence text,
                int cursor, TextAttribute attributes) {
            if (start != end || cursor != 1 || !beginBatchEdit()) return false;
            try {
                switch (RACE) {
                    case "selection": editor.setSelection(3, 5); break;
                    case "shortened": editor.setText("abc"); editor.setSelection(1, 3); break;
                    case "surrogate": editor.setText("abcd😀fgh"); editor.setSelection(5); break;
                    case "same-caret": editor.setText("abcXYfgh"); editor.setSelection(5); break;
                }
                if (!CHECKED) return super.replaceText(start, end, text, cursor, attributes);
                Editable content = editor.getText();
                if (!canInsert(content, start)) return false;
                BaseInputConnection.removeComposingSpans(content);
                if (!canInsert(content, start)) return false;
                content.insert(start, text);
                return true;
            } finally {
                endBatchEdit();
            }
        }

        private boolean canInsert(Editable content, int p) {
            return connection == this && editor.hasFocus() && editor.getText() == content
                    && p >= 0 && p <= content.length()
                    && Selection.getSelectionStart(content) == p && Selection.getSelectionEnd(content) == p
                    && !(p > 0 && p < content.length()
                         && Character.isSurrogatePair(content.charAt(p - 1), content.charAt(p)));
        }

        @Override public void closeConnection() {
            if (connection == this) connection = null;
            super.closeConnection();
        }
    }
}
```
