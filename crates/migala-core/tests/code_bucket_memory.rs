use std::{
    alloc::{GlobalAlloc, Layout, System},
    hint::black_box,
    path::Path,
    sync::atomic::{AtomicUsize, Ordering::Relaxed},
};

use migala_core::{
    code_bucket::{code_bucket_table_bytes, CodeBucketMode},
    dictionary::StaticDictionary,
    MigalaEngine, ShuangpinSchemeLoader, UserDict,
};

struct Meter;
static ALLOCATIONS: AtomicUsize = AtomicUsize::new(0);

#[global_allocator]
static ALLOCATOR: Meter = Meter;

unsafe impl GlobalAlloc for Meter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        ALLOCATIONS.fetch_add(1, Relaxed);
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}

// Kept in a single-test binary so other tests cannot perturb the allocator counter.
#[test]
fn active_lookup_and_promotion_allocate_nothing() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared-assets/dicts/sys_dict.bin");
    let mut engine = MigalaEngine::new(
        ShuangpinSchemeLoader::builtin().unwrap(),
        unsafe { StaticDictionary::open(path).unwrap() },
        UserDict::in_memory().unwrap(),
    );
    // A known ambiguous bucket with a shipped prior; do not measure a no-op gate.
    engine.set_context("我");
    for c in "9495".chars() {
        engine.input_key_deferred(c).unwrap();
    }
    let original = engine.snapshot().candidates.to_vec();
    engine.clear();
    engine
        .set_code_bucket_mode(CodeBucketMode::PriorAndPrevious)
        .unwrap();
    engine.set_context("我");
    for c in "9495".chars() {
        engine.input_key_deferred(c).unwrap();
    }
    let mut actual = original.clone();
    let before = ALLOCATIONS.load(Relaxed);
    engine.probe_code_bucket(black_box(&mut actual));
    let additional = ALLOCATIONS.load(Relaxed) - before;
    assert_ne!(original, actual, "fixture must really rerank a candidate");
    assert_eq!(actual, engine.snapshot().candidates);
    assert_eq!(additional, 0);
    println!(
        "{} embedded table bytes, {additional} added heap allocations",
        code_bucket_table_bytes()
    );
}
