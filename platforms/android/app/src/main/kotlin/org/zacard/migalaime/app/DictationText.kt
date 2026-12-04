package org.zacard.migalaime.app

private const val SENTENCE_ENDINGS = ".!?。！？．｡…‼⁇⁈⁉﹒﹗﹖"
private val abbreviationAtEnd = Regex(
    """(?i)(?<![a-z0-9_.])(?:(?:[a-z]\.)+[a-z]|mr|mrs|ms|dr|prof|sr|jr|st|vs|etc|inc|ltd|corp|co|ph\.d)\.$""",
)
private val startsWithEnglishOrNumber = Regex("""^[('"“‘\[]*[a-zA-Z0-9]""")
private val endsWithEnglishOrNumber = Regex("""[a-zA-Z0-9][.,:;!?…'"’”)\]]*$""")

internal fun dictationCommitText(value: String, previousSegment: String): String {
    val stem = value.trimEnd { it.isWhitespace() || it in SENTENCE_ENDINGS }
    if (stem.isEmpty()) return ""

    // A period directly after an abbreviation belongs to the word, even before a run of terminators.
    val text = if (value.getOrNull(stem.length) == '.' && abbreviationAtEnd.containsMatchIn("$stem.")) {
        "$stem."
    } else {
        stem
    }.trimStart()
    // The previous Android dictation separator was ". ". Keep English words apart across VAD segments.
    return if (endsWithEnglishOrNumber.containsMatchIn(previousSegment) && startsWithEnglishOrNumber.containsMatchIn(text)) {
        " $text"
    } else {
        text
    }
}
