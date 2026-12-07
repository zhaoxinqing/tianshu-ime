use super::{encode_keys, BucketStats, EvalCase};
use migala_core::{
    code_bucket::CodeBucketMode, dictionary::StaticDictionary, Candidate, CandidateKind, InputMode,
    MigalaEngine, ShuangpinSchemeLoader, SyllableId, UserDict,
};
use serde::Serialize;
use std::{collections::HashMap, fs, path::Path};

const WIDTHS_DP: [u32; 4] = [320, 360, 390, 414];
const TOP: [usize; 5] = [1, 3, 5, 8, 10];

#[derive(Serialize)]
pub(super) struct FrequencyReport {
    mode: &'static str,
    label: &'static str,
    metrics: FrequencyStats,
    two_chars: FrequencyStats,
    three_chars: FrequencyStats,
}

#[derive(Default, Serialize)]
struct FrequencyStats {
    total: usize,
    top1: usize,
    top3: usize,
    top5: usize,
    top8: usize,
    top10: usize,
    rank_over_10: usize,
    absent: usize,
    android_estimates: Vec<AndroidEstimate>,
}

#[derive(Default, Serialize)]
struct AndroidEstimate {
    width_dp: u32,
    strip: usize,
    expanded: usize,
    one_handed_strip: usize,
    one_handed_expanded: usize,
}

impl FrequencyStats {
    fn add(&mut self, rank: Option<usize>, geometry: &[AndroidEstimate]) {
        self.total += 1;
        if let Some(rank) = rank {
            for (limit, count) in TOP.into_iter().zip([
                &mut self.top1,
                &mut self.top3,
                &mut self.top5,
                &mut self.top8,
                &mut self.top10,
            ]) {
                *count += usize::from(rank <= limit);
            }
            self.rank_over_10 += usize::from(rank > 10);
        } else {
            self.absent += 1;
        }
        if self.android_estimates.is_empty() {
            self.android_estimates = WIDTHS_DP
                .map(|width_dp| AndroidEstimate {
                    width_dp,
                    ..Default::default()
                })
                .into();
        }
        for (total, row) in self.android_estimates.iter_mut().zip(geometry) {
            total.strip += row.strip;
            total.expanded += row.expanded;
            total.one_handed_strip += row.one_handed_strip;
            total.one_handed_expanded += row.one_handed_expanded;
        }
    }

    fn print(&self, label: &str) {
        let pct = |n| BucketStats::pct(n, self.total);
        println!("  {label:<7} N={:<4}  Top-1 {:>6.2}%  Top-3 {:>6.2}%  Top-5 {:>6.2}%  Top-8 {:>6.2}%  Top-10 {:>6.2}%  >10 {:>6.2}%  absent {:>6.2}%",
            self.total, pct(self.top1), pct(self.top3), pct(self.top5), pct(self.top8), pct(self.top10), pct(self.rank_over_10), pct(self.absent));
    }
}

fn load(path: &Path) -> Vec<EvalCase> {
    let source = fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let mut seen = std::collections::HashSet::new();
    let mut last_frequency = f64::INFINITY;
    source
        .lines()
        .enumerate()
        .filter_map(|(line_no, line)| {
            if line.trim().is_empty() || line.starts_with('#') {
                return None;
            }
            let cols: Vec<_> = line.split('\t').collect();
            let at = format!("{}:{}", path.display(), line_no + 1);
            assert_eq!(cols.len(), 3, "{at}: expected word, pinyin, frequency");
            let syllables: Vec<_> = cols[1]
                .split_whitespace()
                .map(|s| {
                    SyllableId::parse(s).unwrap_or_else(|| panic!("{at}: invalid syllable {s:?}"))
                })
                .collect();
            assert!(
                matches!(syllables.len(), 2 | 3) && cols[0].chars().count() == syllables.len(),
                "{at}: expected 2–3 characters with one syllable each"
            );
            assert!(seen.insert(cols[0]), "{at}: duplicate word {:?}", cols[0]);
            let frequency: f64 = cols[2].parse().expect("invalid frequency");
            assert!(
                frequency.is_finite() && frequency > 0.0 && frequency <= last_frequency,
                "{at}: expected descending positive frequencies"
            );
            last_frequency = frequency;
            Some(EvalCase {
                dimension: String::new(),
                context: String::new(),
                expected: cols[0].to_owned(),
                syllables,
            })
        })
        .collect()
}

#[derive(Clone, Copy)]
struct StripGeometry {
    expand_dp: f32,
    padding_dp: f32,
    min_dp: f32,
}

const LEGACY_STRIP: StripGeometry = StripGeometry {
    expand_dp: 42.0,
    padding_dp: 24.0,
    min_dp: 46.0,
};
const SHUANGPIN_STRIP: StripGeometry = StripGeometry {
    expand_dp: 48.0,
    padding_dp: 14.0,
    min_dp: 48.0,
};

// Approximate 18 dp CJK glyphs and an unscrolled grid: 15.8% left rail, nominal 76 dp
// columns and five full 42 dp rows. Count full hitboxes only; no AI marker.
fn visible_prefixes(lengths: &[usize], width_dp: f32, geometry: StripGeometry) -> (usize, usize) {
    let usable = width_dp - geometry.expand_dp;
    let mut right = 0.0;
    let strip = lengths
        .iter()
        .take_while(|&&len| {
            right += (18.0 * len as f32 + geometry.padding_dp).clamp(geometry.min_dp, usable);
            right <= usable
        })
        .count();
    let grid_width = width_dp * 0.842;
    let columns = (grid_width / 76.0).floor() as usize;
    let cell_width = grid_width / columns as f32;
    let mut row = 0;
    let mut occupied = 0;
    let expanded = lengths
        .iter()
        .take_while(|&&len| {
            let span = ((18.0 * len as f32 + 13.0) / cell_width).ceil() as usize;
            let span = span.clamp(1, columns);
            if occupied + span > columns {
                row += 1;
                occupied = 0;
            }
            occupied += span;
            row < 5
        })
        .count();
    (strip, expanded)
}

fn android_estimates(
    rank: Option<usize>,
    candidates: &[Candidate],
    geometry: StripGeometry,
) -> [AndroidEstimate; 4] {
    let lengths: Vec<_> = rank.map_or_else(Vec::new, |rank| {
        candidates
            .iter()
            .take(rank)
            .map(|c| c.text.chars().count())
            .collect()
    });
    WIDTHS_DP.map(|width_dp| {
        let mut estimate = AndroidEstimate {
            width_dp,
            ..Default::default()
        };
        if let Some(rank) = rank {
            let (strip, expanded) = visible_prefixes(&lengths, width_dp as f32, geometry);
            let (one_strip, one_expanded) =
                visible_prefixes(&lengths, width_dp as f32 * 0.82, geometry);
            estimate.strip = usize::from(rank <= strip);
            estimate.expanded = usize::from(rank <= expanded);
            estimate.one_handed_strip = usize::from(rank <= one_strip);
            estimate.one_handed_expanded = usize::from(rank <= one_expanded);
        }
        estimate
    })
}

pub(super) fn run(
    path: &Path,
    dict_path: &Path,
    ranks_out: Option<&Path>,
    legacy_android: bool,
) -> Vec<FrequencyReport> {
    use std::io::Write;
    let cases = load(path);
    assert!(!cases.is_empty(), "frequency list is empty");
    let mut ranks = ranks_out
        .map(|path| std::io::BufWriter::new(fs::File::create(path).expect("create rank TSV")));
    if let Some(out) = &mut ranks {
        writeln!(out, "mode\tword\tkeys\trank\ttop5").unwrap();
    }
    println!("=== Primary: independent high-frequency 2–3-character words (no context, equal word weights) ===");
    println!("  Source: {}", path.display());
    let mut reports = Vec::new();
    for (mode, id, label) in [
        (InputMode::T9Shuangpin, "t9_shuangpin", "T9Shuangpin"),
        (InputMode::T9Quanpin, "t9_quanpin", "T9Quanpin"),
    ] {
        let scheme = ShuangpinSchemeLoader::builtin().expect("load scheme");
        let mut engine = MigalaEngine::new(
            ShuangpinSchemeLoader::builtin().unwrap(),
            unsafe { StaticDictionary::open(dict_path).expect("open sys_dict.bin") },
            UserDict::in_memory().unwrap(),
        );
        engine.set_mode(mode);
        // Keep the real product path enabled; empty context must bypass it.
        engine
            .set_code_bucket_mode(CodeBucketMode::PriorAndPrevious)
            .unwrap();
        let mut cache = HashMap::<String, Vec<Candidate>>::new();
        let mut report = FrequencyReport {
            mode: id,
            label,
            metrics: FrequencyStats::default(),
            two_chars: FrequencyStats::default(),
            three_chars: FrequencyStats::default(),
        };
        let geometry = if mode == InputMode::T9Shuangpin && !legacy_android {
            SHUANGPIN_STRIP
        } else {
            LEGACY_STRIP
        };
        for case in &cases {
            let keys = encode_keys(case, mode, &scheme);
            let candidates = cache.entry(keys.clone()).or_insert_with(|| {
                engine.clear();
                engine.clear_context();
                for key in keys.chars() {
                    engine.input_key(key).unwrap();
                }
                engine.snapshot().candidates.to_vec()
            });
            // Use the real list position, but never credit a partial-selection match.
            let rank = candidates
                .iter()
                .position(|c| {
                    c.text == case.expected
                        && matches!(c.kind, CandidateKind::Word | CandidateKind::WholeSentence)
                })
                .map(|i| i + 1);
            if let Some(out) = &mut ranks {
                let top5 = candidates
                    .iter()
                    .take(5)
                    .map(|c| c.text.as_str())
                    .collect::<Vec<_>>()
                    .join("|");
                writeln!(
                    out,
                    "{id}\t{}\t{keys}\t{}\t{top5}",
                    case.expected,
                    rank.unwrap_or(0)
                )
                .unwrap();
            }
            let estimates = android_estimates(rank, candidates, geometry);
            report.metrics.add(rank, &estimates);
            if case.syllables.len() == 2 {
                report.two_chars.add(rank, &estimates);
            } else {
                report.three_chars.add(rank, &estimates);
            }
        }
        println!("\n{label}");
        report.metrics.print("all");
        report.two_chars.print("2 chars");
        report.three_chars.print("3 chars");
        println!("  Android geometry estimate (complete hitbox, no scrolling; default CJK size and keyboard height; expanded requires one tap on ∨):");
        for est in &report.metrics.android_estimates {
            let pct = |n| BucketStats::pct(n, report.metrics.total);
            println!("    {:>3} dp: strip {:.2}% / expanded {:.2}% | one-handed strip {:.2}% / expanded {:.2}%",
                est.width_dp, pct(est.strip), pct(est.expanded), pct(est.one_handed_strip), pct(est.one_handed_expanded));
        }
        reports.push(report);
    }
    if let Some(mut out) = ranks {
        out.flush().expect("write rank TSV");
    }
    reports
}

pub(super) fn assert_cold_gate(reports: &[FrequencyReport]) {
    for (report, expected) in reports
        .iter()
        .zip([[2238, 3696, 4306, 4648], [3582, 4541, 4723, 4752]])
    {
        let m = &report.metrics;
        assert_eq!(m.total, 5000, "cold gate: {}", report.mode);
        assert_eq!(
            [m.top1, m.top3, m.top5, m.top8],
            expected,
            "cold gate: {}",
            report.mode
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shipped_frequency_panel_is_complete_and_independent_of_engine() {
        let cases = load(&Path::new(env!("CARGO_MANIFEST_DIR")).join("data/wordfreq-zh.tsv"));
        assert_eq!(cases.len(), 5000);
        assert_eq!(
            cases.iter().filter(|c| c.syllables.len() == 2).count(),
            4696
        );
    }

    #[test]
    fn strip_does_not_count_clipped_words_and_grid_exposes_first_eight() {
        assert_eq!(visible_prefixes(&[2; 20], 360.0, LEGACY_STRIP), (5, 15));
        assert_eq!(visible_prefixes(&[2; 20], 360.0, SHUANGPIN_STRIP), (6, 15));
        assert_eq!(
            visible_prefixes(&[3; 20], 320.0 * 0.82, SHUANGPIN_STRIP),
            (3, 10)
        );
    }
}
