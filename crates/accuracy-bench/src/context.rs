//! Paired token replay; holdout is never an input to table generation.
use super::{encode_keys, percentile, BucketStats, EvalCase};
use migala_core::{
    code_bucket::{self, CodeBucketMode, Row},
    dictionary::StaticDictionary,
    Candidate, InputMode, MigalaEngine, ShuangpinSchemeLoader, SyllableId, UserDict,
};
use serde::Serialize;
use std::{collections::BTreeMap, fs, path::Path, time::Instant};

const TOP: [usize; 3] = [1, 3, 5];
const MODES: [(InputMode, &str); 2] = [
    (InputMode::T9Shuangpin, "t9_shuangpin"),
    (InputMode::T9Quanpin, "t9_quanpin"),
];

struct ContextCase<'a> {
    #[cfg(test)]
    doc: &'a str,
    #[cfg(test)]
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
            #[cfg(test)]
            doc: cols[0],
            #[cfg(test)]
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

#[derive(Default)]
struct Bucket {
    total: u32,
    votes: BTreeMap<u32, u32>,
}

impl Bucket {
    fn add(&mut self, target: Option<u32>) {
        self.total += 1; // Absent/ineligible targets still count against confidence.
        if let Some(id) = target {
            *self.votes.entry(id).or_default() += 1;
        }
    }
}

pub(super) fn generate(dict_path: &Path, output: &Path) {
    let source =
        fs::read_to_string(data_path("context-observation.tsv")).expect("read observation only");
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let dict = unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") };
    let mut counts: BTreeMap<(u64, Option<u32>), Bucket> = BTreeMap::new();
    for (mode, _) in MODES {
        let mut engine = engine(dict_path, mode);
        for case in cases(&source).filter(|case| !case.prev.is_empty()) {
            let keys = encode_keys(&case.eval, mode, &scheme);
            let Some(code) = code_bucket::packed_code(mode, keys.bytes().map(|b| b - b'0')) else {
                continue;
            };
            replay(&mut engine, &case.eval.context, &keys);
            let (prev, candidate) = engine.code_bucket_observation(&case.eval.expected);
            if let Some(prev_id) = prev {
                counts.entry((code, None)).or_default().add(candidate);
                counts
                    .entry((code, Some(prev_id)))
                    .or_default()
                    .add(candidate);
            }
        }
    }
    let mut rows: Vec<_> = counts
        .into_iter()
        .filter_map(|((code, previous), bucket)| {
            let (candidate, support) = bucket
                .votes
                .into_iter()
                .find(|&(_, n)| code_bucket::qualified(n, bucket.total))?;
            Some(Row {
                code,
                previous,
                candidate,
                support,
                total: bucket.total,
            })
        })
        .collect();
    // Deterministic capacity policy for larger future observation panels.
    rows.sort_unstable_by_key(|r| {
        (
            std::cmp::Reverse(r.support),
            r.previous.is_some(),
            r.code,
            r.previous,
        )
    });
    rows.truncate(code_bucket::MAX_ROWS);
    let conditional = rows.iter().filter(|r| r.previous.is_some()).count();
    let bytes = code_bucket::encode_table(&dict, &scheme, &mut rows);
    fs::write(output, &bytes).expect("write generated code-bucket table");
    println!(
        "Observation only: {} priors + {conditional} conditional rows, {} bytes",
        rows.len() - conditional,
        bytes.len()
    );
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
    empty_calibrated: Counts,
    prior: Counts,
    calibrated: Counts,
    previous_increment: Counts,
}

impl Pair {
    fn add(&mut self, empty: usize, context: usize, prior: usize, calibrated: usize) {
        self.n += 1;
        self.empty.add(empty, empty);
        self.context.add(empty, context);
        self.empty_calibrated.add(empty, empty);
        self.prior.add(context, prior);
        self.calibrated.add(context, calibrated);
        self.previous_increment.add(prior, calibrated);
    }

    fn print(&self, label: &str) {
        println!("{label}, n={}", self.n);
        self.empty.print("empty", self.n);
        self.empty_calibrated.print("empty, enabled vs off", self.n);
        self.context.print("real prefix vs empty", self.n);
        self.prior
            .print("prior only vs real-prefix baseline", self.n);
        self.calibrated
            .print("prior+previous vs real-prefix base", self.n);
        self.previous_increment
            .print("previous increment vs prior only", self.n);
    }
}

#[derive(Default, Serialize)]
pub(super) struct Report {
    mode: &'static str,
    adjacent: Pair,
    adjacent_two_three: Pair,
    boundary: Pair,
    p95_incremental_us: f64,
    timing_samples: usize,
    exact_empty_snapshots: usize,
    exact_boundary_snapshots: usize,
    table_bytes: usize,
}

pub(super) fn run(dict: &Path) -> Vec<Report> {
    let source = fs::read_to_string(data_path("context-holdout.tsv")).expect("read frozen holdout");
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    println!("\n=== Context holdout: paired token replays; changes relative to the comparison named below ===");
    let table_bytes = code_bucket::code_bucket_table_bytes();
    println!("Read-only table: {table_bytes} bytes, no additional mmap or heap table");
    MODES.into_iter().map(|(mode, name)| {
        println!("\n{name}");
        let mut report = Report { mode: name, table_bytes, ..Report::default() };
        let mut plain = engine(dict, mode);
        let mut prior = engine(dict, mode);
        let mut calibrated = engine(dict, mode);
        prior.set_code_bucket_mode(CodeBucketMode::PriorOnly).unwrap();
        calibrated.set_code_bucket_mode(CodeBucketMode::PriorAndPrevious).unwrap();
        let mut samples = Vec::new();
        for case in cases(&source) {
            let keys = encode_keys(&case.eval, mode, &scheme);
            let rank_now = |c: &[Candidate]| rank(c, &case.eval.expected, keys.len());
            let exact = |plain: &MigalaEngine, enabled: &MigalaEngine| {
                let left = plain.snapshot();
                let right = enabled.snapshot();
                assert_eq!(left.candidates, right.candidates);
                assert_eq!(left.pinyin_candidates, right.pinyin_candidates);
                assert_eq!(left.preedit, right.preedit);
            };
            plain.clear();
            calibrated.clear();
            plain.clear_context();
            calibrated.clear_context();
            for key in keys.chars() {
                plain.input_key_deferred(key).unwrap();
                calibrated.input_key_deferred(key).unwrap();
                exact(&plain, &calibrated);
                report.exact_empty_snapshots += 1;
            }
            let empty = rank_now(plain.snapshot().candidates);
            replay(&mut plain, &case.eval.context, &keys);
            replay(&mut prior, &case.eval.context, &keys);
            replay(&mut calibrated, &case.eval.context, &keys);
            let base = plain.snapshot();
            let p = prior.snapshot();
            let c = calibrated.snapshot();
            assert_eq!(base.pinyin_candidates, c.pinyin_candidates);
            assert_eq!(base.candidates.len(), c.candidates.len());
            assert!(base.candidates.iter().all(|candidate| c.candidates.contains(candidate)));
            let ranks = [rank_now(base.candidates), rank_now(p.candidates), rank_now(c.candidates)];
            if case.prev.is_empty() {
                exact(&plain, &calibrated);
                report.exact_boundary_snapshots += 1;
                report.boundary.add(empty, ranks[0], ranks[1], ranks[2]);
            } else {
                // A separate scratch copy (outside the measured interval) exercises
                // the exact runtime pass on the original order, not an already promoted list.
                let mut probe = base.candidates.to_vec();
                let start = Instant::now();
                calibrated.probe_code_bucket(std::hint::black_box(&mut probe));
                let us = start.elapsed().as_secs_f64() * 1e6;
                assert_eq!(probe, c.candidates);
                samples.push(us);
                report.adjacent.add(empty, ranks[0], ranks[1], ranks[2]);
                if matches!(case.eval.syllables.len(), 2 | 3) {
                    report.adjacent_two_three.add(empty, ranks[0], ranks[1], ranks[2]);
                }
            }
        }
        report.timing_samples = samples.len();
        report.p95_incremental_us = percentile(&mut samples, 0.95);
        println!("Exact empty snapshots: {}; exact BOS/boundary lists: {}; added pass P95: {:.3} µs ({} final key lists)",
            report.exact_empty_snapshots, report.exact_boundary_snapshots, report.p95_incremental_us, report.timing_samples);
        report.adjacent.print("adjacent, all lengths");
        report.adjacent_two_three.print("adjacent, two/three characters");
        report.boundary.print("BOS / non-Han boundary");
        report
    }).collect()
}

pub(super) fn data_path(name: &str) -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("data")
        .join(name)
}

/// Check splits independently of the evaluator. The generator only opens observation.
#[cfg(test)]
fn check_splits() {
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
