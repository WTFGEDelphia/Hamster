//
//  DictationRecorder.swift
//  HamsterKeyboard
//
//  Stage-1 M2: in-keyboard dictation recording chain.
//  Stage-1 M4: audio-conflict handling.
//
//  Keyboard extensions have no direct microphone access, so audio
//  is captured by a hidden WKWebView via getUserMedia (verified on
//  device in stage 0) and streamed back to native code as 16 kHz
//  mono PCM16 chunks. This file is the single isolation layer for
//  that workaround: if a future iOS release blocks it, only this
//  module needs replacing.
//
//  Recognition sits behind the DictationEngine protocol
//  (M3: SpeechTranscriberEngine, picked in the M1 comparison).
//
//  Known limitation (accepted by fei 2026-12-28, full record in
//  docs/voice-dictation-audio-limitation.md): dictation pauses
//  music playing in other apps and it does not auto-resume.
//  WebKit's getUserMedia session (.playAndRecord/.videoChat, no
//  .mixWithOthers) is what interrupts the music; no API
//  configures it, and it deactivates without
//  .notifyOthersOnDeactivation. Per Apple docs that option only
//  resumes sessions interrupted by your own session, so the
//  keyboard cannot resume what WebKit paused. Two device rounds
//  (Bluetooth earbuds, two music apps) falsified both the
//  pause+notify scheme (OpenWhispr PR #3589) and duckOthers:
//  notification sent, music stayed paused. Same open issue in
//  the community: anomalyco/hex#3610. Therefore this recorder
//  deliberately never activates a native audio session and
//  does not pretend to pause/duck/resume other audio; it only
//  keeps the captured audio on interruption, blocks dictation
//  during calls, and reports route changes. Revisit if Apple
//  exposes WebKit session configuration or the community finds
//  a fix; tier-2 main-app native recording is the fallback.
//
import AVFoundation
import CallKit
import Foundation
import UIKit
import WebKit

/// Recognition engine interface (PCM in, text out).
/// Whole-utterance transcription only; no streaming partials.
public protocol DictationEngine {
  func transcribe(pcm: Data) async throws -> String
}

public struct DictationRecording {
  /// 16 kHz mono PCM16 (little-endian) samples.
  public let pcm: Data
  public let sampleRate: Int
  public let duration: TimeInterval
  /// RMS amplitude in 0...1 (full scale). Silence is near 0,
  /// normal speech is clearly above it.
  public let rms: Double
  /// User-facing note to keep on the status strip through
  /// transcription, e.g. recording was interrupted and only the
  /// captured part was transcribed. Nil for a clean recording.
  public let notice: String?
}

public final class DictationRecorder: NSObject, WKScriptMessageHandler, WKUIDelegate {
  public enum State {
    case idle
    /// Mic not live yet (opening the mic).
    case preparing
    case recording(elapsed: TimeInterval)
    case finished(DictationRecording)
    /// Recording was not started (or captured nothing) for a
    /// reason the user should see verbatim, e.g. a call is in
    /// progress. Not an error.
    case blocked(String)
    case failed(String)
  }

  public var onStateChange: ((State) -> Void)?
  /// Transient mid-recording notes (audio route changes). The
  /// host shows them briefly without stopping the recording.
  public var onNotice: ((String) -> Void)?
  public private(set) var isRecording = false

  /// Hard cap per dictation; reaching it stops and keeps the audio.
  public var maxDuration: TimeInterval = 60


  private weak var hostView: UIView?
  private var webView: WKWebView?
  private var pcm = Data()
  private var startedAt: Date?
  private var heartbeatTimer: Timer?
  private var tickTimer: Timer?
  private var startTimeoutTimer: Timer?
  private var stopFallbackTimer: Timer?
  private var sawStarted = false
  private var startedReceivedAt: Date?
  private var stopping = false

  // M4 audio-conflict state.
  /// A real interruption (call/alarm/Siri/media reset) or a
  /// spontaneous track end cut this recording short.
  private var interrupted = false

  /// Created lazily on first mic tap so keyboard appearance is
  /// not delayed by CallKit's initial call-state retrieval.
  /// CXCallObserver is not marked extension-unavailable in the
  /// SDK headers; whether it reports calls inside a keyboard
  /// extension is a device-verification item (M4 acceptance).
  private lazy var callObserver = CXCallObserver()

  public init(hostView: UIView) {
    self.hostView = hostView
    super.init()
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(handleInterruption(_:)),
      name: AVAudioSession.interruptionNotification, object: nil)
    center.addObserver(
      self, selector: #selector(handleRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification, object: nil)
    center.addObserver(
      self, selector: #selector(handleMediaServicesReset(_:)),
      name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - Control

  public func start() {
    guard !isRecording, hostView != nil else { return }

    // A call owns the microphone; do not even touch the audio
    // session. No tier-2 jump exists yet, so say so plainly
    // instead of pretending to degrade.
    if callObserver.calls.contains(where: { !$0.hasEnded }) {
      onStateChange?(.blocked("通话中无法听写"))
      return
    }

    pcm = Data()
    sawStarted = false
    startedReceivedAt = nil
    stopping = false
    interrupted = false
    startedAt = Date()
    isRecording = true

    // Deliberately no native audio-session activation: it
    // cannot pause/duck/resume other audio usefully here
    // (see header / docs/voice-dictation-audio-limitation.md).
    onStateChange?(.preparing)
    startTickTimer()
    openMicrophone()
  }

  public func stop() {
    guard isRecording, !stopping else { return }
    stopping = true
    webView?.evaluateJavaScript("window.stopRec && window.stopRec()")
    // If the page never confirms, finalize with what we have.
    stopFallbackTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
      self?.finishRecording()
    }
  }

  /// Stop immediately and drop the recording (keyboard dismissed).
  public func cancel() {
    guard isRecording else { return }
    teardownCapture()
    onStateChange?(.idle)
  }

  // MARK: - Capture setup

  private func openMicrophone() {
    guard isRecording, let hostView else { return }
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.userContentController.add(self, name: "dictation")
    let wv = WKWebView(frame: CGRect(x: 0, y: 44, width: 2, height: 2), configuration: config)
    wv.uiDelegate = self
    wv.isUserInteractionEnabled = false
    hostView.addSubview(wv)  // must stay in window or WebKit throttles it
    webView = wv
    wv.loadHTMLString(Self.captureHTML, baseURL: URL(string: "https://localhost/"))

    // Heartbeat: the page closes the microphone itself if pings
    // stop (keyboard dismissed / native side gone).
    heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      self?.webView?.evaluateJavaScript("window.ping && window.ping()")
    }
    startTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
      guard let self, self.isRecording, !self.sawStarted else { return }
      self.fail("timeout waiting for microphone")
    }
  }

  private func startTickTimer() {
    tickTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      guard let self, let startedAt = self.startedAt else { return }
      let elapsed = Date().timeIntervalSince(startedAt)
      if self.sawStarted {
        self.onStateChange?(.recording(elapsed: elapsed))
      } else {
        self.onStateChange?(.preparing)
      }
      if elapsed >= self.maxDuration {
        self.stop()
      }
    }
  }

  // MARK: - WKScriptMessageHandler

  public func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard let body = message.body as? [String: Any],
      let type = body["type"] as? String
    else { return }
    switch type {
    case "started":
      guard isRecording else { return }
      sawStarted = true
      startedReceivedAt = Date()
      startTimeoutTimer?.invalidate()
    case "pcm":
      guard isRecording else { return }
      if let b64 = body["data"] as? String, let chunk = Data(base64Encoded: b64) {
        pcm.append(chunk)
      }
    case "released":
      // Tracks stopped and AudioContext closed in the page:
      // WebKit's session is letting go (posted before
      // "stopped").
      if isRecording && !stopping {
        // The page stopped on its own (heartbeat / track ended)
        // without a native stop: arm the fallback so the
        // recording still finalizes if "stopped" is lost.
        stopping = true
        stopFallbackTimer = Timer.scheduledTimer(
          withTimeInterval: 2, repeats: false
        ) { [weak self] _ in
          self?.finishRecording()
        }
      }
    case "stopped":
      let reason = body["reason"] as? String ?? ""
      if reason == "track-ended" || reason == "ctx-interrupted" {
        // The mic died under us (interruption / route loss)
        // rather than a user stop; keep and transcribe the
        // partial recording, with a note. If the user had
        // already tapped stop, the track ending is our own
        // cleanup, not an interruption.
        if !stopping || interrupted {
          interrupted = true
        }
      }
      finishRecording()
    case "error":
      fail(body["message"] as? String ?? "microphone error")
    default:
      break
    }
  }

  // MARK: - WKUIDelegate

  public func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping (WKPermissionDecision) -> Void
  ) {
    decisionHandler(.grant)
  }

  // MARK: - Interruptions and route changes

  @objc private func handleInterruption(_ notification: Notification) {
    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: raw)
    else { return }
    switch type {
    case .began:
      guard isRecording, !stopping else { return }
      // No native session is ever activated, so WebKit
      // opening the mic cannot interrupt a keyboard session.
      // Any interruption notification that arrives is real
      // (call, alarm, Siri). With no active session the
      // system may not post these to us at all; the page's
      // track-ended / ctx-interrupted path still finalizes
      // the partial recording in that case.
      interrupted = true
      stop()
    case .ended:
      // Never reopen the mic automatically after an
      // interruption; the user taps again when ready.
      break
    @unknown default:
      break
    }
  }

  @objc private func handleMediaServicesReset(_ notification: Notification) {
    guard isRecording, !stopping else { return }
    interrupted = true
    stop()
  }

  @objc private func handleRouteChange(_ notification: Notification) {
    guard isRecording, sawStarted else { return }
    guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
      let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
    else { return }
    // Category/override changes are caused by our own session
    // activation and WebKit's mic opening; only device arrivals
    // and removals are worth showing. The borrowed mic follows
    // the system route (Bluetooth HFP included), so there is no
    // recorder-side rerouting or degradation to do.
    let note: String
    switch reason {
    case .newDeviceAvailable:
      note = "音频路由变化（新设备），录音继续"
    case .oldDeviceUnavailable:
      note = "耳机/蓝牙已断开，录音继续"
    case .noSuitableRouteForCategory:
      note = "音频路由异常，录音可能无声"
    default:
      return
    }
    // Route settling while the mic opens (e.g. Bluetooth HFP
    // engaging) is expected, not news; only report changes
    // after the recording is established.
    if let startedReceivedAt, Date().timeIntervalSince(startedReceivedAt) < 1.0 {
      return
    }
    onNotice?(note)
  }

  // MARK: - Internals

  private func finishRecording() {
    guard isRecording else { return }
    let data = pcm
    let wasInterrupted = interrupted
    teardownCapture()
    if wasInterrupted && data.isEmpty {
      onStateChange?(.blocked("录音被中断，未录到内容"))
      return
    }
    let sampleCount = data.count / 2
    let duration = Double(sampleCount) / 16_000
    var sumSquares = 0.0
    data.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for sample in samples {
        let v = Double(sample) / 32_768
        sumSquares += v * v
      }
    }
    let rms = sampleCount > 0 ? sqrt(sumSquares / Double(sampleCount)) : 0
    onStateChange?(
      .finished(
        DictationRecording(
          pcm: data, sampleRate: 16_000, duration: duration, rms: rms,
          notice: wasInterrupted ? "录音被中断，已识别已录部分" : nil)))
  }

  private func fail(_ message: String) {
    guard isRecording else { return }
    teardownCapture()
    onStateChange?(.failed(message))
  }

  /// Stop capture machinery. The native audio session is
  /// never touched (see header).
  private func teardownCapture() {
    isRecording = false
    stopping = false
    heartbeatTimer?.invalidate()
    tickTimer?.invalidate()
    startTimeoutTimer?.invalidate()
    stopFallbackTimer?.invalidate()
    heartbeatTimer = nil
    tickTimer = nil
    startTimeoutTimer = nil
    stopFallbackTimer = nil
    webView?.stopLoading()
    webView?.removeFromSuperview()
    webView = nil
  }


  /// Capture page: getUserMedia -> ScriptProcessor -> linear
  /// downsample to 16 kHz -> PCM16 base64 chunks to native.
  /// ScriptProcessorNode is deprecated but dependable in WKWebView;
  /// AudioWorklet would need a module the inline page cannot load
  /// as simply.
  ///
  /// Stop protocol (M4): cleanup stops the tracks, closes the
  /// AudioContext, then posts "released" followed by "stopped".
  /// A track
  /// ending on its own, or the context entering
  /// the iOS "interrupted" state, also runs cleanup so the
  /// partial recording is finalized instead of hanging.
  private static let captureHTML = """
    <script>
    (function() {
      var lastPing = Date.now();
      var stream = null, ctx = null, stopped = false;
      window.ping = function() { lastPing = Date.now(); };
      function post(obj) { webkit.messageHandlers.dictation.postMessage(obj); }
      function cleanup(reason) {
        if (stopped) return;
        stopped = true;
        try { if (stream) stream.getTracks().forEach(function(t) { t.stop(); }); } catch (e) {}
        var done = function() {
          post({type: 'released', reason: reason});
          post({type: 'stopped', reason: reason});
        };
        var closed = null;
        try { if (ctx) closed = ctx.close(); } catch (e) {}
        if (closed && closed.then) {
          var called = false;
          var timer = setTimeout(function() {
            if (!called) { called = true; done(); }
          }, 1000);
          var settle = function() {
            if (!called) { called = true; clearTimeout(timer); done(); }
          };
          closed.then(settle, settle);
        } else {
          done();
        }
      }
      window.stopRec = function() { cleanup('user'); };
      setInterval(function() {
        if (Date.now() - lastPing > 3000) cleanup('heartbeat');
      }, 500);
      navigator.mediaDevices.getUserMedia({audio: true}).then(function(s) {
        if (stopped) {
          // Stop was requested while the mic was opening: do not
          // leak a live track, and tell native WebKit released.
          try { s.getTracks().forEach(function(t) { t.stop(); }); } catch (e) {}
          post({type: 'released', reason: 'late-stream'});
          return;
        }
        stream = s;
        s.getTracks().forEach(function(t) {
          t.onended = function() { cleanup('track-ended'); };
        });
        ctx = new AudioContext();
        ctx.onstatechange = function() {
          if (ctx.state === 'interrupted') cleanup('ctx-interrupted');
        };
        var src = ctx.createMediaStreamSource(s);
        var proc = ctx.createScriptProcessor(4096, 1, 1);
        var ratio = ctx.sampleRate / 16000;
        var carry = [];
        proc.onaudioprocess = function(e) {
          if (stopped) return;
          var input = e.inputBuffer.getChannelData(0);
          var buf = carry.concat(Array.prototype.slice.call(input));
          var outLen = Math.floor(buf.length / ratio);
          var pcm = new Int16Array(outLen);
          for (var i = 0; i < outLen; i++) {
            var v = buf[Math.floor(i * ratio)];
            v = Math.max(-1, Math.min(1, v));
            pcm[i] = v < 0 ? v * 32768 : v * 32767;
          }
          carry = buf.slice(Math.floor(outLen * ratio));
          var bytes = new Uint8Array(pcm.buffer);
          var bin = '';
          for (var j = 0; j < bytes.length; j += 8192) {
            bin += String.fromCharCode.apply(null, bytes.subarray(j, j + 8192));
          }
          post({type: 'pcm', data: btoa(bin)});
        };
        src.connect(proc);
        proc.connect(ctx.destination);
        post({type: 'started', rate: ctx.sampleRate});
      }).catch(function(e) {
        if (stopped) {
          post({type: 'released', reason: 'late-error'});
        } else {
          post({type: 'error', message: e.name + ' ' + e.message});
        }
      });
    })();
    </script>
    """
}
