# iOS Phase 5 (M5) integration

Build `migala-ffi` for `aarch64-apple-ios` and for the Apple Silicon simulator `aarch64-apple-ios-sim` using `cargo build --locked --release -p migala-ffi --no-default-features --target <target>`. Package the respective `libmigala_ffi.a` files and `crates/migala-ffi/include/migala_ffi.h` with `xcodebuild -create-xcframework`. Import the C declarations in the Xcode target through the framework module or Swift bridging header.

Enable `group.org.zacard.migalaime` for the host app and `KeyboardExtension`. Install `shared-assets/dicts/sys_dict.bin` into the private App Group container by atomic rename, alongside `migala3.json` and the user SQLite database. Use `.migala-userdict.tsv` for portable backups. The keyboard reads snapshots through the C ABI, inserts `committed_text` once per mutation, and frees each returned string with `migala_string_free`.

The host app owns the shared offline `sherpa-onnx` model files and handles microphone capture and inference. It can send recognition results through an App Group state file and Darwin notifications. M5 also audits the host and extension for external network APIs.
