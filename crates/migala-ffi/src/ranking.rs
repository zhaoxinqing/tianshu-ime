use super::*;
use migala_core::neural_lm::{competing_slice, rank_scores};

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum Request {
    Spans(Vec<i32>),
    Scores(f32, Vec<(String, String, f32, bool, f32)>),
}

pub(super) fn rank(json: &str) -> Result<String> {
    match serde_json::from_str(json)? {
        Request::Spans(spans) => Ok(serde_json::to_string(&competing_slice(
            spans.into_iter().map(|span| usize::try_from(span).ok()),
        ))?),
        Request::Scores(lambda, items) => {
            if items.len() > 8 {
                return Err(invalid("oversized ranking slice"));
            }
            let rows: Vec<_> = items
                .iter()
                .map(|(text, reading, score, personal, neural)| {
                    (text.as_str(), reading.as_str(), *score, *personal, *neural)
                })
                .collect();
            Ok(serde_json::to_string(&rank_scores(&rows, lambda))?)
        }
    }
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
