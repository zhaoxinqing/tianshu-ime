import Foundation
import MigalaJumpFreeVoice
import MigalaUI
import MigalaCoreKit

func verifyVoiceChecks() {
    let scenarios: [(KeyboardAction, VoiceIpcMode?, VoiceCaptureCommand)] = [
        (.voiceDown, nil, .ignore), (.voice, nil, .start(.dictation)), (.voiceHold, nil, .start(.pushToTalk)),
        (.voice, .dictation, .finish), (.voiceHold, .dictation, .finish), (.voiceRelease, .dictation, .ignore),
        (.voiceHold, .pushToTalk, .ignore), (.voiceRelease, .pushToTalk, .finish)
    ]
    for (action, mode, expected) in scenarios {
        verify(VoiceCaptureCommand.resolve(action, recording: mode, stopping: false, finalizing: false) == expected, "voice routing")
        verify(VoiceCaptureCommand.resolve(action, recording: mode, stopping: true, finalizing: false) == .ignore, "voice stopping")
        verify(VoiceCaptureCommand.resolve(action, recording: nil, stopping: false, finalizing: true) == .ignore, "voice finalizing")
    }
    verify(VoiceCaptureCommand.resolve(.voiceCancel, recording: nil, stopping: false, finalizing: true) == .cancel, "final cancel")
    var readiness = VoiceCaptureReadiness()
    verify(readiness.requestStart() == .wait, "await offline rules")
    verify(readiness.finishInstallation(success: false), "notify queued start about rule failure")
    verify(readiness.requestStart() == .fail && !readiness.pageLoaded(), "failed installation never records")
    readiness = VoiceCaptureReadiness()
    verify(readiness.requestStart() == .wait, "first start")
    readiness.cancelStart()
    readiness.finishInstallation(success: true)
    verify(!readiness.pageLoaded() && readiness.requestStart() == .record, "cancelled start stays cancelled")
    for port in [0, 443, 444] {
        verify(readiness.permitsMicrophone(mainFrame: true, microphone: true, scheme: "https", host: "keyboard.tianshu.local",
                                          port: port) == (port != 444), "microphone port")
    }
    verify(!readiness.permitsMicrophone(mainFrame: false, microphone: true, scheme: "https", host: "keyboard.tianshu.local", port: 0),
           "no microphone in subframes")
    readiness.terminated()
    verify(!readiness.ready && readiness.requestStart() == .wait && readiness.pageLoaded(), "reload resumes pending start")
    let cases = [
        ("今天天汽很好", ["今天天气很好明天见"], "明天见"),
        ("今天好", ["今天好，明天见"], "明天见"),
        ("今天天汽很好", ["今天天气很好，继续"], "继续"),
        ("第一句很长", ["第二句", "第二句话"], "第二句话"),
        ("上一段", ["新", "重新开始说话"], "重新开始说话"),
        ("明天见", ["明天", "明天见"], ""),
        ("开会", ["开会", "开会开会"], "开会"),
        ("我想吃饭", ["我想吃饭。", "我想吃饭。回家"], "回家"),
    ]
    var failed = [String]()
    let run = UUID()
    verify(VoiceCapturePolicy.isSessionActive(recording: run, finalizing: nil), "capturing voice")
    verify(VoiceCapturePolicy.isSessionActive(recording: nil, finalizing: run), "private transition must cancel pending final text")
    verify(!VoiceCapturePolicy.isSessionActive(recording: nil, finalizing: nil), "cancelled voice")
    for (first, updates, tail) in cases {
        var session = DictationTranscript()
        session.update(first)
        verify(session.commit() == first, "Initial segment")
        for text in updates { session.update(text) }
        if session.preview != tail || session.commit() != tail || !session.commit().isEmpty { failed.append(first) }
    }
    var timed = DictationTranscript()
    timed.update("开会", segments: [.init(range: NSRange(location: 0, length: 2), start: 0, duration: 1)])
    verify(timed.commit() == "开会", "first timestamped segment")
    timed.update("开会", segments: [.init(range: NSRange(location: 0, length: 2), start: 2, duration: 1)])
    verify(timed.commit() == "开会", "intentional repetition at a new time")
    timed.update("会议改期了", segments: [.init(range: NSRange(location: 0, length: 2), start: 2, duration: 1),
                                       .init(range: NSRange(location: 2, length: 3), start: 4, duration: 1)])
    verify(timed.commit() == "改期了", "rewritten earlier audio with no textual overlap")
    var reset = DictationTranscript()
    reset.update("上一句话", segments: [.init(range: NSRange(location: 0, length: 4), start: 0, duration: 2)])
    verify(reset.commit() == "上一句话", "first recognition before clock reset")
    reset.update("新的话", segments: [.init(range: NSRange(location: 0, length: 3), start: 0, duration: 2)])
    if reset.commit() != "新的话" { failed.append("fresh transcript with identical duration") }
    var revised = DictationTranscript()
    revised.update("今天天汽很好", segments: [.init(range: NSRange(location: 0, length: 6), start: 0, duration: 2)])
    verify(revised.commit() == "今天天汽很好", "first recognition")
    revised.update("今天天气很好", segments: [.init(range: NSRange(location: 0, length: 6), start: 0, duration: 2)])
    if !revised.commit().isEmpty { failed.append("same audio final correction") }
    if DictationTranscript.finalWait < 1.5 { failed.append("short timeout") }
    for (store, rule, error) in [(false, false, false), (true, false, false), (true, true, true), (true, true, false)] {
        if VoiceCapturePolicy.canLoad(hasStore: store, hasRule: rule, failed: error) != (store && rule && !error) {
            failed.append("rules \(store)/\(rule)/\(error)")
        }
    }
    for url in ["about:blank", "https://keyboard.tianshu.local/"] {
        verify(VoiceCapturePolicy.allowsNavigation(URL(string: url)), "inline navigation")
    }
    for url in ["https://keyboard.tianshu.local.example/", "https://keyboard.tianshu.local@example.org/",
                "https://keyboard.tianshu.local:444/", "http://keyboard.tianshu.local/", "about:blank#other"] {
        if VoiceCapturePolicy.allowsNavigation(URL(string: url)) { failed.append(url) }
    }
    verify(failed.isEmpty, failed.joined(separator: ", "))
    print("  PASS dictation revisions, restarts, final wait and offline capture policy")
}
