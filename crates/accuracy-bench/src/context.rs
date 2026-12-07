//! Paired token replay; holdout is never an input to table generation.
use super::{encode_keys, BucketStats, EvalCase};
use migala_core::{
    dictionary::StaticDictionary, Candidate, InputMode, MigalaEngine, ShuangpinSchemeLoader,
    SyllableId, UserDict,
};
use serde::Serialize;
use std::{fs, path::Path};

const TOP: [usize; 3] = [1, 3, 5];
const MODES: [(InputMode, &str); 2] = [
    (InputMode::T9Shuangpin, "t9_shuangpin"),
    (InputMode::T9Quanpin, "t9_quanpin"),
];

struct ContextCase<'a> {
    doc: &'a str,
    cluster: &'a str,
    prev: &'a str,
    eval: EvalCase,
}

fn cases(source: &str) -> impl Iterator<Item = ContextCase<'_>> {
    source.lines().enumerate().filter_map(|(i, line)| {
        if line.is_empty() || line.starts_with('#') {
            return None;
        }
        let cols: Vec<_> = line.split('\t').collect();
        assert_eq!(cols.len(), 10, "context line {}", i + 1);
        let syllables: Vec<_> = cols[9]
            .split_whitespace()
            .map(|s| SyllableId::parse(s).unwrap_or_else(|| panic!("invalid syllable {s:?}")))
            .collect();
        assert_eq!(syllables.len(), cols[8].chars().count());
        Some(ContextCase {
            doc: cols[0],
            cluster: cols[1],
            prev: cols[4],
            eval: EvalCase {
                dimension: String::new(),
                context: cols[7].to_owned(),
                expected: cols[8].to_owned(),
                syllables,
            },
        })
    })
}

fn engine(dict: &Path, mode: InputMode) -> MigalaEngine {
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(dict).expect("open sys_dict.bin") },
        UserDict::in_memory().unwrap(),
    );
    engine.set_mode(mode);
    engine
}

fn replay(engine: &mut MigalaEngine, context: &str, keys: &str) {
    engine.clear();
    engine.set_context(context);
    for key in keys.chars() {
        engine.input_key_deferred(key).unwrap();
    }
}

fn rank(candidates: &[Candidate], word: &str, units: usize) -> usize {
    candidates
        .iter()
        .position(|c| c.consumed_input_units() == units && c.text == word)
        .map_or(usize::MAX, |i| i + 1)
}

#[derive(Default, Serialize)]
struct Counts {
    hits: [usize; 3],
    wins: [usize; 3],
    harms: [usize; 3],
}

impl Counts {
    fn add(&mut self, baseline: usize, current: usize) {
        for (i, k) in TOP.into_iter().enumerate() {
            let old = baseline <= k;
            let new = current <= k;
            self.hits[i] += usize::from(new);
            self.wins[i] += usize::from(!old && new);
            self.harms[i] += usize::from(old && !new);
        }
    }

    fn print(&self, label: &str, n: usize) {
        print!("  {label:<36}");
        for (i, k) in TOP.into_iter().enumerate() {
            let net = self.wins[i] as f64 - self.harms[i] as f64;
            print!(
                " Top-{k} {:6.2}% (+{}/-{}, {:+.2}pp)",
                BucketStats::pct(self.hits[i], n),
                self.wins[i],
                self.harms[i],
                if n == 0 { 0.0 } else { 100.0 * net / n as f64 }
            );
        }
        println!();
    }
}

#[derive(Default, Serialize)]
struct Pair {
    n: usize,
    empty: Counts,
    context: Counts,
}

impl Pair {
    fn add(&mut self, empty: usize, context: usize) {
        self.n += 1;
        self.empty.add(empty, empty);
        self.context.add(empty, context);
    }

    fn print(&self, label: &str) {
        println!("{label}, n={}", self.n);
        self.empty.print("empty", self.n);
        self.context.print("real prefix vs empty", self.n);
    }
}

#[derive(Default, Serialize)]
pub(super) struct Report {
    mode: &'static str,
    adjacent: Pair,
    adjacent_two_three: Pair,
    boundary: Pair,
}

pub(super) fn run(dict: &Path) -> Vec<Report> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("data/context-holdout.tsv");
    let source = fs::read_to_string(&path).expect("read frozen holdout");
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    println!("\n=== Context holdout: same target and keys, paired empty and real left prefix ===");
    MODES
        .into_iter()
        .map(|(mode, name)| {
            println!("\n{name}");
            let mut report = Report {
                mode: name,
                ..Report::default()
            };
            let mut engine = engine(dict, mode);
            for case in cases(&source) {
                let keys = encode_keys(&case.eval, mode, &scheme);
                let rank_now = |engine: &MigalaEngine| {
                    rank(
                        engine.snapshot().candidates,
                        &case.eval.expected,
                        keys.len(),
                    )
                };
                replay(&mut engine, "", &keys);
                let empty = rank_now(&engine);
                replay(&mut engine, &case.eval.context, &keys);
                let context = rank_now(&engine);
                if case.prev.is_empty() {
                    report.boundary.add(empty, context);
                } else {
                    report.adjacent.add(empty, context);
                    if matches!(case.eval.syllables.len(), 2 | 3) {
                        report.adjacent_two_three.add(empty, context);
                    }
                }
            }
            report.adjacent.print("adjacent, all lengths");
            report
                .adjacent_two_three
                .print("adjacent, two/three characters");
            report.boundary.print("BOS / non-Han boundary");
            report
        })
        .collect()
}

pub(super) fn data_path(name: &str) -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("data")
        .join(name)
}

/// Check splits independently of the evaluator. The generator only opens observation.
pub(super) fn check_splits() {
    use std::collections::BTreeSet;
    let obs = fs::read_to_string(data_path("context-observation.tsv")).unwrap();
    let hold = fs::read_to_string(data_path("context-holdout.tsv")).unwrap();
    let docs = |src: &str| {
        let mut clusters = BTreeSet::new();
        let mut doc_ids = BTreeSet::new();
        for c in cases(src) {
            doc_ids.insert(c.doc.to_owned());
            clusters.insert(c.cluster.to_owned());
        }
        (doc_ids, clusters)
    };
    let (obs_docs, obs_clusters) = docs(&obs);
    let (hold_docs, hold_clusters) = docs(&hold);
    assert_eq!((obs_docs.len(), hold_docs.len()), (400, 558));
    assert_eq!((cases(&obs).count(), cases(&hold).count()), (4483, 6068));
    assert!(obs_docs.is_disjoint(&hold_docs));
    assert!(obs_clusters.is_disjoint(&hold_clusters));
}

#[test]
fn frozen_splits_are_disjoint() {
    check_splits();
}
