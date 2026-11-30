use migala_core::{
    dictionary::{write_dict, DictEntry},
    SyllableId,
};
use std::{env, fs, path::PathBuf};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args_os().collect();
    if args.len() < 3 {
        eprintln!("usage: dict-builder <source.tsv> <output.sys_dict.bin>");
        return Ok(());
    }
    let source = PathBuf::from(&args[1]);
    let output = PathBuf::from(&args[2]);
    let mut entries = Vec::new();
    for line in fs::read_to_string(source)?.lines() {
        let fields: Vec<_> = line.split('\t').collect();
        if fields.len() < 3 || fields[0].starts_with('#') {
            continue;
        }
        let syllables = fields[1]
            .split_whitespace()
            .map(|s| SyllableId::parse(s).ok_or_else(|| format!("unknown syllable {s}")))
            .collect::<Result<Vec<_>, _>>()?;
        entries.push(DictEntry {
            word: fields[0].to_string(),
            syllables,
            frequency: fields[2].parse()?,
        });
    }
    write_dict(output, &entries, &[])?;
    println!(
        "entries={} syllables={} coverage=custom-source",
        entries.len(),
        entries.iter().map(|e| e.syllables.len()).sum::<usize>()
    );
    Ok(())
}
