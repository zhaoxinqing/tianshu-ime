# Android M2 跨应用编辑验收

## 提交契约

- Android API 26–33 的 `commitText` 优先替换应用正在组合的范围。`finishComposingText` 和 `commitText` 分开发送，批量编辑控制通知时机，应用可以在命令之间改变组合范围。Binder 返回成功可能只是确认派发。[Android 8 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-8.0.0_r1/core/java/android/view/inputmethod/InputConnection.java) · [Android 11 分发](https://android.googlesource.com/platform/frameworks/base/+/android-11.0.0_r1/core/java/com/android/internal/view/IInputConnectionWrapper.java) · [Android 13 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-13.0.0_r1/core/java/android/view/inputmethod/InputConnection.java)
- Android API 34–35 的 `replaceText` 接收明确起止位置。标准 `EditText` 使用 `BaseInputConnection` 的实现，在应用端同一次调用内移除组合样式并替换指定范围。输入法使用有界读回检查选区和正文，提交后核验才学习。应用可以在一次读回和派发之间继续改文，API 未提供基于正文版本的条件替换。自定义编辑器需遵循 `replaceText` 契约。[Android 14 Binder 接收端](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/RemoteInputConnectionImpl.java) · [Android 14 BaseInputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-14.0.0_r1/core/java/android/view/inputmethod/BaseInputConnection.java) · [Android 15 InputConnection](https://android.googlesource.com/platform/frameworks/base/+/android-15.0.0_r1/core/java/android/view/inputmethod/InputConnection.java)

## 在 API 30 和 API 34 或 35 各运行一次

1. 用 `adb devices -l` 选定本项目测试目标。记录 `adb shell getprop ro.build.version.sdk`、`adb shell getprop ro.product.cpu.abi` 和 `adb shell getconf PAGE_SIZE`。在两个 ABI 上分别运行时，使用各自的 Android 目标。
2. 在 `platforms/android` 运行 `./gradlew :app:assembleDebug`，用 `adb install -r app/build/outputs/apk/debug/app-debug.apk` 安装。通过系统设置启用米旮旯并在输入法选择器切换到米旮旯。
3. 把下列 Activity 放入单独的 Android 测试 App，使用包名 `org.zacard.migala.probe`，将 `ProbeActivity` 声明为可启动 Activity。用 SDK 35 编译并安装到同一设备。启动该 App，确认键盘显示。在九宫格输入 `8146`，候选条应出现“中国”，这一步同时验证该设备上的 JNI 装载。
4. 点击“延时添加组合范围”，等约两秒。准备三轮，分别在 Activity 中的 `setComposingRegion` 使用 `[1,3)`、`[5,6)`、`[4,6)`。每轮复位后重新输入 `8146`，添加范围并点选“中国”。API 30 上预期正文为 `abcdef`、光标为 5，键盘保留候选及提示。在 API 34+ 的标准编辑框中预期为 `abcde中国f`。切到英文或数字面板输入 `x7`，核对应用是否接收标准按键事件。
5. 在 API 34+ 用系统选区手势选中 `de`，输入 `8146` 并点“中国”，预期 `abc中国f`。另做一轮，先输入编码再移动光标，核对旧候选取消且正文保持原值。用下方 `LengthFilter(7)` 的备选配置复跑，预期应用最多插入“中”，输入法提示未完整上屏。
6. 记录各设备上的正文、选区、候选是否保留和提示。检查 `adb logcat -d` 中与测试进程相关的 JNI 或 IME 错误，仅使用上述合成文本。宿主测试另外通过临时 SQLite 验证学习增量和派发返回值与应用结果的区分。

```java
package org.zacard.migala.probe;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.InputFilter;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;

public final class ProbeActivity extends Activity {
    private InputConnection connection;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        EditText editor = new EditText(this) {
            @Override public InputConnection onCreateInputConnection(EditorInfo info) {
                connection = super.onCreateInputConnection(info);
                return connection;
            }
        };
        editor.setText("abcdef");
        editor.setSelection(5);
        // For the truncation run, enable the following line.
        // editor.setFilters(new InputFilter[] { new InputFilter.LengthFilter(7) });
        Button arm = new Button(this);
        arm.setText("延时添加组合范围");
        Handler main = new Handler(Looper.getMainLooper());
        arm.setOnClickListener(v -> main.postAtTime(() -> {
            if (editor.hasFocus() && connection != null) {
                connection.setComposingRegion(1, 3);
            }
        }, SystemClock.uptimeMillis() + 2000));
        Button reset = new Button(this);
        reset.setText("复位");
        reset.setOnClickListener(v -> {
            editor.setText("abcdef");
            editor.requestFocus();
            editor.setSelection(5);
        });
        page.addView(editor);
        page.addView(arm);
        page.addView(reset);
        setContentView(page);
        editor.requestFocus();
    }
}
```
