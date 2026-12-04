import Foundation

#if canImport(WebKit) && canImport(UIKit) && os(iOS)
import AVFoundation
import UIKit
import WebKit

/// Hermetically network-locked in-keyboard PCM capture bridge (`WKWebView` `getUserMedia` -> `WebKit.GPU`).
///
/// Why this exists on iOS:
/// iOS's `audiomxd` blocks direct `AVAudioEngine` recording inside `com.apple.keyboard-service` extensions,
/// while keeping `HostApp` warm in the background causes iOS to display a persistent yellow/orange microphone
/// indicator on the Dynamic Island. By delegating microphone capture on-demand to WebKit's media process
/// (`getUserMedia`) ONLY during the few seconds the user is actively speaking:
/// 1. When idle/typing, zero audio tracks exist -> **Dynamic Island yellow/orange dot is 100% OFF**.
/// 2. When user taps `🎤` or holds `空格`, microphone opens in ~120 ms without jumping out of the chat app.
/// 3. When user finishes/releases, final 150 ms audio tail flushes and tracks close immediately -> dot turns OFF.
///
/// Strict Zero-Network Isolation (verified by `scripts/verify_ios_zero_network.py`):
/// - Ephemeral `WKWebsiteDataStore.nonPersistent()` (zero cookies/cache/storage)
/// - `WKContentRuleList` engine-level block-all rule (`"url-filter": ".*"`, `"type": "block"`)
/// - `WKNavigationDelegate` `.cancel` policy rejecting every navigation except inline `about:blank` / local origin
@MainActor
final class KeyboardWebAudioCapture: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Event {
        case loaded
        case started(sampleRate: Double)
        case samples([Int16], rmsPeak: Int)
        case stopped
        case failed(String)
        case processTerminated
    }

    private static let localOriginURL = URL(string: "https://keyboard.tianshu.local/")!
    private static let blockAllRulesJSON = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#

    var onEvent: ((Event) -> Void)?

    private let webView: WKWebView
    private var isPageLoaded = false
    private var isContentRuleReady = false
    private var captureRun: UUID?
    private var pendingStart: UUID?

    init(host: UIView) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: config)
        self.webView = wv
        super.init()

        config.userContentController.add(WeakScriptProxy(self), name: "tianshu")
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isUserInteractionEnabled = false
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.alpha = 0.015
        host.addSubview(wv)

        installOfflineRuleListAndLoadPage()
    }

    private func installOfflineRuleListAndLoadPage() {
        guard let store = WKContentRuleListStore.default() else {
            return
        }
        store.compileContentRuleList(
            forIdentifier: "org.zacard.migalaime.offline-lock",
            encodedContentRuleList: Self.blockAllRulesJSON
        ) { [weak self] ruleList, _ in
            Task { @MainActor in
                guard let self else { return }
                guard let ruleList else { return }
                self.webView.configuration.userContentController.add(ruleList)
                self.isContentRuleReady = true
                self.webView.loadHTMLString(Self.inlineCaptureHTML, baseURL: Self.localOriginURL)
            }
        }
    }

    func attach(to host: UIView) {
        if webView.superview !== host {
            host.addSubview(webView)
        }
    }

    func detach() {
        pendingStart = nil
        captureRun = nil
        onEvent = nil
        webView.removeFromSuperview()
    }

    func start(runID: UUID) {
        captureRun = runID
        guard isPageLoaded && isContentRuleReady else {
            pendingStart = runID
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.pendingStart == runID else { return }
                self.pendingStart = nil
                self.onEvent?(.failed("Capture page unavailable"))
            }
            return
        }
        webView.evaluateJavaScript("tianshuStart('\(runID.uuidString)')", completionHandler: nil)
    }

    func stop(immediate: Bool = false) {
        pendingStart = nil
        if immediate { captureRun = nil }
        guard isPageLoaded else { return }
        webView.evaluateJavaScript("tianshuStop(\(immediate ? "true" : "false"))", completionHandler: nil)
    }

    func tearDown() {
        onEvent = nil
        pendingStart = nil
        captureRun = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "tianshu")
        webView.removeFromSuperview()
    }

    // MARK: - WKNavigationDelegate (Hard Zero-Network Navigation Guard)

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url {
            let absStr = url.absoluteString
            if absStr == "about:blank" || url == Self.localOriginURL {
                decisionHandler(.allow)
                return
            }
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isPageLoaded = true
        onEvent?(.loaded)
        if let pendingStart {
            self.pendingStart = nil
            start(runID: pendingStart)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isPageLoaded = false
        pendingStart = nil
        captureRun = nil
        onEvent?(.processTerminated)
    }

    // MARK: - WKUIDelegate (Auto-Grant Microphone to Inline Page Once HostApp Authorized)

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        if type == .microphone && origin.host == "keyboard.tianshu.local" {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    // MARK: - WKScriptMessageHandler (16 kHz Int16 PCM Stream)

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
              let kind = body["type"] as? String,
              let captureRun, body["run"] as? String == captureRun.uuidString else { return }

        switch kind {
        case "started":
            let rate = (body["rate"] as? Double) ?? 16_000
            onEvent?(.started(sampleRate: rate))

        case "pcm16":
            guard let b64 = body["data"] as? String,
                  let data = Data(base64Encoded: b64),
                  data.count >= 2 else { return }
            let sampleCount = data.count / 2
            var samples = [Int16](repeating: 0, count: sampleCount)
            _ = samples.withUnsafeMutableBytes { dst in
                data.copyBytes(to: dst)
            }
            let peakNorm = Float((body["peak"] as? Double) ?? 0)
            let rmsLevel = Int(min(max(peakNorm * 18_000.0, 0), 12_000))
            onEvent?(.samples(samples, rmsPeak: rmsLevel))

        case "stopped":
            onEvent?(.stopped)

        case "error":
            let msg = (body["message"] as? String) ?? "unknown"
            onEvent?(.failed(msg))

        default:
            break
        }
    }

    // MARK: - Inline 100% Local Audio Capture + 16 kHz Anti-Aliased Downsampler

    private static let inlineCaptureHTML = """
    <!doctype html><meta charset="utf-8"><script>
    const TARGET_RATE = 16000;
    let ctx = null, stream = null, source = null, node = null;
    let running = false, generation = 0, healTimer = null, run = null;
    let flushed = null, stopping = null, resamplePos = 0;

    const post = (m) => {
      try { webkit.messageHandlers.tianshu.postMessage(m); } catch (_) {}
    };
    const releaseAll = (s, c) => {
      if (s) { try { s.getTracks().forEach((t) => t.stop()); } catch (_) {} }
      if (c) { try { c.close().catch(() => {}); } catch (_) {} }
    };

    function heal() {
      if (!running || !ctx) return;
      if (ctx.state !== "running" && ctx.state !== "closed") {
        ctx.resume().catch(() => {});
      }
    }

    async function tianshuStart(runID) {
      const myGen = ++generation;
      while (stopping) await stopping;
      if (myGen !== generation || running) return;
      running = true;
      run = runID;
      const stale = () => myGen !== generation || !running;
      let s = null, c = null;
      try {
        const audioConstraints = {
          channelCount: 1,
          echoCancellation: false,
          noiseSuppression: true,
          autoGainControl: true
        };
        s = await navigator.mediaDevices.getUserMedia({ audio: audioConstraints });
        if (stale()) return releaseAll(s, null);

        const AC = window.AudioContext || window.webkitAudioContext;
        c = new AC();
        await c.resume();
        if (stale()) return releaseAll(s, c);

        stream = s;
        ctx = c;
        resamplePos = 0;
        const srcRate = c.sampleRate || 48000;
        const step = srcRate / TARGET_RATE;

        source = c.createMediaStreamSource(stream);
        node = c.createScriptProcessor(4096, 1, 1);
        node.onaudioprocess = (ev) => {
          if (!running && !flushed) return;
          const input = ev.inputBuffer.getChannelData(0);
          const inLen = input.length;
          if (inLen === 0) {
            if (flushed) flushed();
            return;
          }
          let peak = 0;
          const out = [];
          if (Math.abs(srcRate - TARGET_RATE) < 1) {
            for (let i = 0; i < inLen; i++) {
              const v = Math.max(-1, Math.min(1, input[i]));
              const av = Math.abs(v);
              if (av > peak) peak = av;
              out.push(v < 0 ? (v * 0x8000) | 0 : (v * 0x7fff) | 0);
            }
          } else if (step >= 1) {
            const halfSpan = Math.max(1, Math.round(step / 2));
            let pos = resamplePos;
            while ((pos | 0) < inLen) {
              const center = pos | 0;
              const lo = Math.max(0, center - halfSpan + 1);
              const hi = Math.min(inLen - 1, center + halfSpan);
              let sum = 0, cnt = 0;
              for (let k = lo; k <= hi; k++) { sum += input[k]; cnt++; }
              const avg = cnt > 0 ? sum / cnt : input[center];
              const v = Math.max(-1, Math.min(1, avg));
              const av = Math.abs(v);
              if (av > peak) peak = av;
              out.push(v < 0 ? (v * 0x8000) | 0 : (v * 0x7fff) | 0);
              pos += step;
            }
            resamplePos = Math.max(0, pos - inLen);
          } else {
            let pos = resamplePos;
            while ((pos | 0) < inLen) {
              const i0 = pos | 0;
              const i1 = Math.min(inLen - 1, i0 + 1);
              const frac = pos - i0;
              const v = Math.max(-1, Math.min(1, input[i0] * (1 - frac) + input[i1] * frac));
              const av = Math.abs(v);
              if (av > peak) peak = av;
              out.push(v < 0 ? (v * 0x8000) | 0 : (v * 0x7fff) | 0);
              pos += step;
            }
            resamplePos = Math.max(0, pos - inLen);
          }

          if (out.length > 0) {
            const pcm = new Int16Array(out);
            const bytes = new Uint8Array(pcm.buffer);
            let bin = "";
            for (let i = 0; i < bytes.length; i += 0x4000) {
              bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x4000));
            }
            post({ type: "pcm16", run: runID, data: btoa(bin), peak });
          }
          if (flushed) flushed();
        };
        source.connect(node);
        node.connect(c.destination);
        healTimer = setInterval(heal, 250);
        post({ type: "started", run: runID, rate: TARGET_RATE });
      } catch (err) {
        if (stale()) return releaseAll(s, c);
        running = false;
        if (s !== stream) releaseAll(s, c);
        post({ type: "error", run: runID, message: (err && (err.name + ": " + err.message)) || String(err) });
      }
    }

    async function tianshuStop(immediate) {
      generation++;
      if (stopping) {
        if (immediate && flushed) flushed();
        return stopping;
      }
      const stopRun = run;
      const wasRunning = running;
      running = false;
      if (healTimer) { clearInterval(healTimer); healTimer = null; }
      if (flushed) flushed();
      let done = () => {};
      stopping = new Promise((r) => (done = r));
      if (!immediate && wasRunning && node && ctx && ctx.state === "running") {
        await new Promise((resolve) => {
          const timer = setTimeout(() => { if (flushed) flushed(); }, 180);
          flushed = () => { clearTimeout(timer); flushed = null; resolve(); };
        });
      }
      try { if (node) node.disconnect(); if (source) source.disconnect(); } catch (_) {}
      if (stream) { try { stream.getTracks().forEach((t) => t.stop()); } catch (_) {} }
      if (ctx) { try { await ctx.close(); } catch (_) {} }
      ctx = stream = source = node = null;
      resamplePos = 0;
      run = null;
      if (stopRun) post({ type: "stopped", run: stopRun });
      stopping = null;
      done();
    }
    </script>
    """
}

private final class WeakScriptProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
#endif
