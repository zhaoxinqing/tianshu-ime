use migala_core::*;
#[test]
fn scheme_specials() {
    let s = ShuangpinSchemeLoader::builtin().unwrap();
    for (sp, digs) in [
        ("xiong", [9, 6]),
        ("guang", [4, 4]),
        ("xiang", [9, 2]),
        ("ju", [5, 0]),
        ("que", [7, 3]),
        ("nüe", [6, 3]),
        ("lüe", [5, 3]),
        ("a", [2, 2]),
        ("yi", [9, 4]),
        ("wu", [9, 0]),
        ("yu", [9, 0]),
    ] {
        let id = SyllableId::parse(sp).unwrap();
        assert_eq!(s.encode(id).digits(), digs, "{sp}");
    }
}
#[test]
fn state_routes() {
    let mut s = InputSession::new();
    assert_eq!(s.input_key('0'), KeyAction::Space);
    assert_eq!(s.input_key('1'), KeyAction::DirectPunctuation);
    s.input_key('9');
    assert_eq!(s.position(), Position::OddPos);
    s.input_key('6');
    assert_eq!(s.position(), Position::EvenPos);
    assert_eq!(s.input_key('0'), KeyAction::Commit);
}
#[test]
fn user_roundtrip() {
    let d = UserDict::in_memory().unwrap();
    d.learn("中国", "zhong guo", 3).unwrap();
    d.set_pinned("中国", true).unwrap();
    let t = d.export_tsv().unwrap();
    let d2 = UserDict::in_memory().unwrap();
    d2.import_tsv(&t).unwrap();
    assert_eq!(d.all().unwrap(), d2.all().unwrap());
}
