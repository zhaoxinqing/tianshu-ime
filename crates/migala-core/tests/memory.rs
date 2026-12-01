use std::{
    alloc::{GlobalAlloc, Layout, System},
    sync::atomic::{AtomicUsize, Ordering::Relaxed},
};

use migala_core::{
    dictionary::{write_dict, DictEntry, StaticDictionary},
    syllables, SyllableId,
};

struct Meter;
static ALLOCATED: AtomicUsize = AtomicUsize::new(0);

#[global_allocator]
static ALLOCATOR: Meter = Meter;

unsafe impl GlobalAlloc for Meter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            ALLOCATED.fetch_add(layout.size(), Relaxed);
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) };
    }
}

#[test]
fn mapping_a_large_dictionary_does_not_allocate_per_entry() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("large.bin");
    let syllable = SyllableId::parse("shi").unwrap();
    let entries: Vec<_> = (0..200_000)
        .map(|i| DictEntry {
            word: format!("试词{i:06}"),
            syllables: vec![syllable],
            frequency: u16::MAX,
        })
        .collect();
    write_dict(&path, &entries, &[]).unwrap();
    drop(entries);
    assert_eq!(syllables().len(), 413);
    let before = ALLOCATED.load(Relaxed);
    let dictionary = unsafe { StaticDictionary::open(&path).unwrap() };
    let matches = dictionary.exact(&[syllable]).count();
    let allocated = ALLOCATED.load(Relaxed) - before;
    println!("{} mapped entries, {} mapped bytes, {allocated} Rust heap bytes allocated while opening and querying", dictionary.len(), dictionary.mapped_len());
    assert_eq!(matches, 200_000);
    assert!(
        allocated < 64 * 1024,
        "mapping allocated {allocated} heap bytes"
    );
}
