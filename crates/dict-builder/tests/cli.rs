use std::{fs, path::Path, process::Command};

use migala_core::{dictionary::StaticDictionary, SyllableId};

#[test]
fn offline_build_matches_packaged_dictionary() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets");
    let src = root.join("dict_src");
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sys_dict.bin");
    let outcome = Command::new(env!("CARGO_BIN_EXE_dict-builder"))
        .arg("--chars")
        .arg(src.join("chars.tsv"))
        .arg("--words")
        .arg(src.join("words.tsv"))
        .arg("--bigrams")
        .arg(src.join("bigrams.tsv"))
        .arg("--coverage")
        .arg(src.join("coverage.tsv"))
        .arg("--output")
        .arg(&path)
        .output()
        .unwrap();
    assert!(
        outcome.status.success(),
        "{}",
        String::from_utf8_lossy(&outcome.stderr)
    );
    let stats = String::from_utf8(outcome.stdout).unwrap();
    for expected in ["6763/6763", "8105/8105", "413/413"] {
        assert!(stats.contains(expected));
    }
    assert_eq!(
        fs::read(&path).unwrap(),
        fs::read(root.join("dicts/sys_dict.bin")).unwrap()
    );
    let dict = unsafe { StaticDictionary::open(path).unwrap() };
    let find = |word, pinyin: &[&str]| {
        let ids: Vec<_> = pinyin
            .iter()
            .map(|s| SyllableId::parse(s).unwrap())
            .collect();
        dict.exact(&ids).find(|e| e.word == word).unwrap().id
    };
    assert!(dict
        .bigram(find("你好", &["ni", "hao"]), find("世界", &["shi", "jie"]))
        .is_some());
}

#[test]
fn rejects_missing_and_invalid_args() {
    for args in [
        vec![],
        vec!["--chars"],
        vec!["--bogus", "file"],
        vec!["--chars", "--words"],
    ] {
        let outcome = Command::new(env!("CARGO_BIN_EXE_dict-builder"))
            .args(args)
            .output()
            .unwrap();
        assert!(!outcome.status.success());
    }
}
