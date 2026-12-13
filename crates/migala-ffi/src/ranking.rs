use super::*;
use migala_core::neural_lm::{competing_slice, rank_in_context, MAX_RERANK_CANDIDATES};

type Rows = Vec<(String, String, f32, bool, f32)>;

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum Request {
    Spans(Vec<i32>),
    Scores(f32, Rows),
    Contextual(f32, Rows, String),
}

pub(super) fn rank(json: &str) -> Result<String> {
    match serde_json::from_str(json)? {
        Request::Spans(spans) => Ok(serde_json::to_string(&competing_slice(
            spans.into_iter().map(|span| usize::try_from(span).ok()),
        ))?),
        Request::Scores(lambda, items) => fuse(lambda, items, ""),
        Request::Contextual(lambda, items, context) => fuse(lambda, items, &context),
    }
}

fn fuse(lambda: f32, items: Rows, context: &str) -> Result<String> {
    if items.len() > MAX_RERANK_CANDIDATES {
        return Err(invalid("oversized ranking slice"));
    }
    let rows: Vec<_> = items
        .iter()
        .map(|(text, reading, score, personal, neural)| {
            (text.as_str(), reading.as_str(), *score, *personal, *neural)
        })
        .collect();
    Ok(serde_json::to_string(&rank_in_context(
        &rows, lambda, context,
    ))?)
}

#[no_mangle]
pub unsafe extern "C" fn migala_rank_json(request: *const c_char) -> *mut c_char {
    owned_string(guarded(|| rank(unsafe { text(request)? })))
}

#[test]
fn parity() {
    assert_eq!(rank(r#"{"spans":[-1,2,2,1]}"#).unwrap(), "[1,3]");
    assert_eq!(rank(r#"{"spans":[-1,2,1]}"#).unwrap(), "null");
    let result =
        rank(r#"{"scores":[1.6,[["回忆","hui yi",0,false,0],["会议","hui yi",0,true,0]]]}"#)
            .unwrap();
    assert_eq!(result, "[[1,1.4],[0,0.0]]");
}
