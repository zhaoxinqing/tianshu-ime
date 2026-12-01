# Android M2 跨应用编辑验收

## 提交契约

- API 26–33 的 `commitText` 优先替换应用正在组合的范围。批量编辑控制通知时机，应用仍可以在 `finishComposingText` 和 `commitText` 之间改变组合范围。Binder 回执只表明命令已派发。[Android 8 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-8.0.0_r1/core/java/android/view/inputmethod/InputConnection.java) · [Android 11 分发](https://android.googlesource.com/platform/frameworks/base/+/android-11.0.0_r1/core/java/com/android/internal/view/IInputConnectionWrapper.java) · [Android 13 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-13.0.0_r1/core/java/android/view/inputmethod/InputConnection.java)
- API 34–35 的 `BaseInputConnection.replaceText` 把两个端点分别限制在当时文末以内，相等的端点仍为空范围。正文缩短时这可能把插入移动到文末，框架也可能在 UTF-16 代理对中间插入。`InputConnection` 接口的默认实现依次调用 `finishComposingText`、`setSelection` 和 `commitText`。即使前两步失败，它仍会继续提交。`BaseInputConnection.setSelection` 可能忽略越界偏移，也可能在选取模式下保留选区，后续 `commitText` 可能覆盖正文。IME 无法从远程连接判断应用采用哪个实现。[Android 14 Binder 接收端](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/RemoteInputConnectionImpl.java) · [Android 14 BaseInputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/BaseInputConnection.java) · [Android 15 BaseInputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-15.0.0_r1/core/java/android/view/inputmethod/BaseInputConnection.java) · [Android 15 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-15.0.0_r1/core/java/android/view/inputmethod/InputConnection.java)
- API 34 起，编辑器可通过 `EditorInfo.extras` 的布尔值 `org.zacard.migalaime.checked_insertion.v1` 声明支持经校验的插入。声明方须在当前连接的编辑器线程处理 `replaceText(p, p, text, 1, null)`，在变更正文前核实连接和焦点仍有效、选区仍折叠于 `p`、`p` 仍合法且未分开 UTF-16 代理对。结束组合样式后仍须满足这些条件。应用只向空范围插入，条件不满足即拒绝。米旮旯的测试沙盒实现了此契约。API 26–33、普通未接入的 API 34+ 编辑器，以及缺少有效绝对位置读回的连接会保留候选并显示限制提示。
- 复审场景中，应用在已有选区 `[3,5)` 上将 `de` 更新为 `XY`，旧命令仍按 `[3,5)` 替换并错误学习。当前版本在有选区时保留未上屏候选，提示先将选区收拢成光标再点选。已上屏前段的尾候选只可在原光标位置重试，避免把分开插入的文字当成一次整词学习。派发以后应用仍可改文。它若保持同一个有效光标，插入可以发生在更新后的正文中。协议保护已有字符，没有正文版本锁。读回用于核验上屏，候选只有在同一连接上读回匹配时才学习。长度过滤导致的拒绝或截断均不学习。
- 英文、数字和可映射的 ASCII 符号使用标准按键事件，选区的处理取决于系统和应用。显式退格保持原行为。非 ASCII 直输和 M3 听写共用经校验的插入入口，敏感字段禁止走该入口。

## 在 API 30 和 API 34 或 35 各运行一次

1. 用 `adb devices -l` 选定本项目测试目标。记录 `adb shell getprop ro.build.version.sdk`、`adb shell getprop ro.product.cpu.abi` 和 `adb shell getconf PAGE_SIZE`。使用各自的 Android 目标验证两种 ABI。
2. 在 `platforms/android` 运行 `./gradlew :app:assembleDebug`，用 `adb install -r app/build/outputs/apk/debug/app-debug.apk` 安装。通过系统设置启用米旮旯并在输入法选择器切换到米旮旯。
3. 把下列 Activity 放入单独的 Android 测试 App，使用包名 `org.zacard.migala.probe`，将 `ProbeActivity` 声明为可启动 Activity。用 SDK 35 编译并安装到同一设备。打开测试 App，在九宫格输入 `8146`。候选条应出现“中国”，同时验证该设备上的 JNI 装载。
4. 保持 `CHECKED` 为 `true`。按“延时添加组合范围”，等约两秒后点选“中国”。用 `[1,3)`、`[5,6)`、`[4,6)` 各测一轮，每轮复位并清除键盘编码。API 30 保持 `abcdefgh` 与光标 5，保留候选并显示限制提示。API 34+ 预期 `abcde中国fgh`。再把 `CHECKED` 改为 `false` 复跑 API 34+，预期普通编辑器保留正文与候选。切到英文或数字面板，核对 `x7` 和退格是否可以由应用处理。
5. 在 API 34+ 的已接入编辑器选中 `de`，输入 `8146` 并点选“中国”。预期保留 `abcdefgh`、选区 `[3,5)` 和候选，并提示收拢选区。点“更新选中文字”，预期正文为 `abcXYfgh`。把选区收拢到 5，再点原候选，预期 `abcXY中国fgh`。也可更改下面的 `RACE` 常量来模拟派发后、执行前的应用更新。`selection`、`shortened` 和 `surrogate` 三轮应拒绝插入，分别保留 `abcdefgh`、`abc`、`abcd😀fgh`，没有隐藏的 `commitText` 补发。`same-caret` 轮应得到 `abcXY中国fgh`。
6. 启用 `LengthFilter(9)` 后复位并点选“中国”。预期正文为 `abcde中fgh`，提示未完整上屏。记录正文、选区、候选和提示。可用 `adb logcat -d` 查找测试进程的 JNI 或 IME 错误，使用上述合成文本。仓库宿主测试用真实框架 `EditText`、独立派发队列、宿主 JNI 和临时 SQLite 检查无写入、完整插入与部分接受。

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
    private static final boolean CHECKED = true;
    private static final String RACE = "";
    private InputConnection connection;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        EditText editor = new EditText(this) {
            @Override public InputConnection onCreateInputConnection(EditorInfo info) {
                connection = super.onCreateInputConnection(info);
                if (CHECKED && Build.VERSION.SDK_INT >= 34 && connection != null) {
                    if (info.extras == null) info.extras = new Bundle();
                    info.extras.putBoolean("org.zacard.migalaime.checked_insertion.v1", true);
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
        page.addView(arm);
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
