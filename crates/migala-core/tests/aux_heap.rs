use migala_core::{dictionary::StaticDictionary, MigalaEngine, ShuangpinSchemeLoader, UserDict};
use std::{
    alloc::{GlobalAlloc, Layout, System},
    sync::atomic::{AtomicUsize, Ordering::Relaxed},
};
struct Meter;
static LIVE: AtomicUsize = AtomicUsize::new(0);
#[global_allocator]
static ALLOCATOR: Meter = Meter;
unsafe impl GlobalAlloc for Meter {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            LIVE.fetch_add(layout.size(), Relaxed);
        }
        ptr
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE.fetch_sub(layout.size(), Relaxed);
        unsafe { System.dealloc(ptr, layout) };
    }
}
#[test]
fn auxiliary_index_live_heap() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../shared-assets/dicts/sys_dict.bin");
    let dictionary = unsafe { StaticDictionary::open(path).unwrap() };
    let scheme = ShuangpinSchemeLoader::builtin().unwrap();
    let user = UserDict::in_memory().unwrap();
    let before = LIVE.load(Relaxed);
    let engine = MigalaEngine::new(scheme, dictionary, user);
    let delta = LIVE.load(Relaxed) - before;
    println!("engine live heap delta {delta} bytes");
    assert!(delta < 9 * 1024 * 1024);
    drop(engine);
}
