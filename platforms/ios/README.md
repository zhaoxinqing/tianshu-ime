# iOS Phase 5 (M5) integration

Build `crates/migala-ffi` for `aarch64-apple-ios` as a static `.a` library and expose its C header to the host app and `KeyboardExtension`. Both targets read the shared `sys_dict.bin`, `shared-assets/schemes/migala3.json`, and `.migala-userdict.tsv` from the App Group container `group.org.zacard.migalaime`. The host app owns offline `sherpa-onnx` model files and can hand off recognition results through an App Group state file and Darwin notification. No network framework is linked.
