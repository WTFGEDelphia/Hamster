//
//  DictationRecorder.swift
//  HamsterKeyboard
//
//  Stage-1 M2: in-keyboard dictation recording chain.
//  Stage-1 M4: audio-conflict recovery (design doc section 3,
//  mechanism from OpenWhispr PR #3589).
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
//  Audio-conflict recovery (M4): opening the mic from WebKit
//  interrupts whatever music/video is playing and WebKit never
//  tells it to resume; WebKit also interrupts the keyboard's own
//  AVAudioSession, and deactivating an interrupted session sends
//  no resume notification (nor does opening and ending a fresh
//  session). The working order is:
//    1. Before opening the mic, the keyboard activates its own
//       non-mixable session, which pauses other audio in a way
//       that is resumable via .notifyOthersOnDeactivation.
//    2. Record via WebKit (which interrupts the keyboard
//       session; that expected interruption is ignored, see
//       handleInterruption).
//    3. On stop, wait for the page to report "released" (tracks
//       stopped, AudioContext closed), wait a further 0.5 s,
//       re-activate the keyboard session to reclaim it, then
//       deactivate with .notifyOthersOnDeactivation so the
//       paused app resumes.
//  The pause-settle delay only runs when other audio was
//  playing at start (or a resume is still owed); otherwise
//  recording starts immediately. The reclaim+notify ending,
//  however, ALWAYS waits reclaimDelay after stop and retries
//  on failure: device testing (2026-12-28, Bluetooth earbuds,
//  two music apps) showed music staying paused, and the code
//  had three silent failure points -- reclaim setActive(true)
//  throwing was swallowed with no retry, the no-debt path
//  notified immediately while WebKit's session was still
//  tearing down (notification swallowed), and 0.5 s was not
//  enough for Bluetooth HFP teardown. The outcome is reported
//  via onResumeDiagnostic and shown on the status strip.
//  Cost when audio is playing: recording starts ~0.25 s later
//  and the other app resumes ~1 s after stop. An app that
//  ignores the resume notification stays paused; that is the
//  accepted default.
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
    /// Mic not live yet (pausing other audio / opening the mic).
    case preparing(pausedOtherAudio: Bool)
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
  /// Outcome of the resume sequence after a recording stops
  /// (notified / reclaim failed after retries), for the status
  /// strip. Diagnostic for the M4 music-resume device tests.
  public var onResumeDiagnostic: ((String) -> Void)?
  public private(set) var isRecording = false

  /// Hard cap per dictation; reaching it stops and keeps the audio.
  public var maxDuration: TimeInterval = 60

  /// Pause-settle wait before opening the mic when other audio
  /// was playing, so the other app has actually paused (and is
  /// resumable) before WebKit takes over.
  private static let pauseSettleDelay: TimeInterval = 0.25
  /// Wait after WebKit reports released before reclaiming the
  /// keyboard session and notifying others to resume.
  private static let reclaimDelay: TimeInterval = 1.0
  /// Reclaim retries: WebKit's session (especially Bluetooth
  /// HFP teardown) may still own audio when the first reclaim
  /// attempt runs; setActive(true) then throws. Retry instead
  /// of silently keeping the debt forever.
  private static let reclaimMaxAttempts = 4
  private static let reclaimRetryDelay: TimeInterval = 0.7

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
  /// Other audio was playing when this recording started (or a
  /// resume was still owed), so the full pause/resume sequence
  /// applies to this recording.
  private var hadOtherAudio = false
  /// Other audio was paused by us and has not yet been told to
  /// resume. Survives across recordings: if a new recording
  /// starts before the pending resume fires, the debt carries
  /// over to that recording's stop.
  private var resumeOwed = false
  /// A real interruption (call/alarm/Siri/media reset) or a
  /// spontaneous track end cut this recording short.
  private var interrupted = false
  /// The expected interruption WebKit causes to the keyboard
  /// session when it opens the mic has been seen and ignored.
  private var webKitInterruptionConsumed = false
  private var webKitReleased = false
  private var startWorkItem: DispatchWorkItem?
  private var releaseWorkItem: DispatchWorkItem?
  /// Bumped on every start; a scheduled resume from an older
  /// recording must never fire into a newer one.
  private var generation = 0
  private var reclaimAttempts = 0
  /// Error from activating the keyboard session at start, if
  /// any (previously swallowed by try?). Included in the
  /// resume diagnostic: if activation failed, the pause was
  /// WebKit's doing, not ours.
  private var startSessionError: String?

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
    startWorkItem?.cancel()
    releaseWorkItem?.cancel()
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

    generation += 1
    // A pending resume from the previous recording is superseded
    // by this recording; the debt itself carries over below.
    releaseWorkItem?.cancel()
    releaseWorkItem = nil
    pcm = Data()
    sawStarted = false
    startedReceivedAt = nil
    stopping = false
    interrupted = false
    webKitInterruptionConsumed = false
    webKitReleased = false
    startedAt = Date()
    isRecording = true

    let session = AVAudioSession.sharedInstance()
    // isOtherAudioPlaying must be read before activating our
    // session (activation pauses the other app). A still-owed
    // resume counts as other audio: it is paused, so the flag
    // alone would read false and the debt would be forgotten.
    hadOtherAudio = session.isOtherAudioPlaying || resumeOwed
    // Non-mixable session: no .mixWithOthers (would let the
    // other app keep playing under the recording) and no
    // .duckOthers (ducking is not pausing). Activating it pauses
    // other audio resumably; WebKit opening the mic afterwards
    // interrupts this session, which the stop sequence reclaims.
    // Category is .playAndRecord, not .record: a record-only
    // session has no output route, so reclaiming it under
    // Bluetooth earbuds reroutes audio and the resume
    // notification can be lost in the route change; playAndRecord
    // with Bluetooth options keeps the route stable. (Our
    // session is a pause/resume handle only; the mic itself is
    // WebKit's.)
    startSessionError = nil
    do {
      try Self.configureSession(session)
      try session.setActive(true)
    } catch {
      startSessionError = Self.errorCode(error)
    }
    if hadOtherAudio {
      resumeOwed = true
    }

    onStateChange?(.preparing(pausedOtherAudio: hadOtherAudio))
    startTickTimer()
    if hadOtherAudio {
      // Let the other app actually pause before WebKit opens
      // the mic and interrupts our session.
      let gen = generation
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.isRecording, self.generation == gen else { return }
        self.startWorkItem = nil
        self.openMicrophone()
      }
      startWorkItem = work
      DispatchQueue.main.asyncAfter(
        deadline: .now() + Self.pauseSettleDelay, execute: work)
    } else {
      openMicrophone()
    }
  }

  public func stop() {
    guard isRecording, !stopping else { return }
    if startWorkItem != nil {
      // Stopped during the pause-settle wait, before the mic
      // ever opened: nothing recorded, just give the other app
      // its resume notification and go idle.
      startWorkItem?.cancel()
      startWorkItem = nil
      teardownCapture()
      scheduleResumeNotification()
      if interrupted {
        onStateChange?(.blocked("录音被中断，未录到内容"))
      } else {
        onStateChange?(.idle)
      }
      return
    }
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
    startWorkItem?.cancel()
    startWorkItem = nil
    teardownCapture()
    // Even though the recording is dropped, other audio we
    // paused is still owed its resume notification. The web
    // view is already removed; the delayed reclaim gives WebKit
    // time to release its session first. Best effort: the
    // extension may be suspended after dismissal.
    scheduleResumeNotification()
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
        self.onStateChange?(.preparing(pausedOtherAudio: self.hadOtherAudio))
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
      // WebKit's session is letting go. This is the signal the
      // resume sequence waits for (posted before "stopped").
      webKitReleased = true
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
      scheduleResumeNotification()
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
      // WebKit opening the mic interrupts the keyboard's own
      // session; that expected interruption arrives before the
      // page reports started, or just after. Ignore exactly one
      // such early interruption. A later one is real (call,
      // alarm, Siri). Trade-off: a real interruption inside the
      // first second is mistaken for WebKit's; the track-ended
      // path in the page still finalizes the partial recording.
      if !webKitInterruptionConsumed && webView != nil {
        let early: Bool
        if let startedReceivedAt {
          early = Date().timeIntervalSince(startedReceivedAt) < 1.0
        } else {
          early = true
        }
        if early {
          webKitInterruptionConsumed = true
          return
        }
      }
      interrupted = true
      // Safe-stop: the page still answers stopRec (or the
      // fallback timer finalizes), and the partial recording is
      // transcribed. The resume notification will fail to
      // reclaim the session while a call owns it; the debt is
      // kept for the next recording instead of resuming music
      // over the call.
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
    scheduleResumeNotification()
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
    startWorkItem?.cancel()
    startWorkItem = nil
    teardownCapture()
    // Other audio paused for a recording that never happened is
    // still owed its resume.
    scheduleResumeNotification()
    onStateChange?(.failed(message))
  }

  /// Stop capture machinery. Does not touch the audio session;
  /// that is scheduleResumeNotification's job, because the
  /// correct ending depends on whether other audio is owed a
  /// resume and whether WebKit has released yet.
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

  /// End the keyboard audio session, notifying other apps to
  /// resume if we paused them.
  ///
  /// Callers invoke this on the released signal, on finish, on
  /// cancel and on fail; the first invocation schedules, later
  /// ones are no-ops while a resume is pending. After
  /// reclaimDelay the interrupted session is reclaimed by
  /// re-activating it and deactivated with
  /// .notifyOthersOnDeactivation, retrying on failure.
  /// Deactivating while still interrupted would send no
  /// notification at all.
  private func scheduleResumeNotification() {
    // A stale "released" from a previous web view must never
    // touch the session while a new recording is running:
    // reactivating the keyboard session mid-recording could
    // interrupt WebKit's mic. Legitimate callers either have
    // stopping set (released signal) or have already torn down
    // capture (finish / cancel / fail / pending-start stop).
    if isRecording && !stopping { return }
    guard releaseWorkItem == nil else { return }
    // Always wait reclaimDelay, even with no resume debt:
    // isOtherAudioPlaying can read false in the extension
    // while music is in fact playing (and then paused by
    // WebKit), and notifying immediately -- while WebKit's
    // session is still tearing down -- gets the notification
    // swallowed. The delay costs nothing when nobody is
    // waiting: transcription proceeds in parallel.
    reclaimAttempts = 0
    let gen = generation
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.releaseWorkItem = nil
      // A newer recording superseded this resume; its own stop
      // will pay the debt (start() carried it over).
      guard self.generation == gen, !self.isRecording else { return }
      self.attemptReclaim(generation: gen)
    }
    releaseWorkItem = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.reclaimDelay, execute: work)
  }

  private func attemptReclaim(generation gen: Int) {
    let session = AVAudioSession.sharedInstance()
    reclaimAttempts += 1
    do {
      try Self.configureSession(session)
      // Reclaim the session WebKit interrupted. If this throws
      // (WebKit/Bluetooth teardown still owns audio, or a call
      // does), do not deactivate with notify: from an
      // interrupted session that notification is never
      // delivered. Retry a few times instead of silently
      // keeping the debt (the original M4 bug: music stayed
      // paused with no trace).
      try session.setActive(true)
      try session.setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      if reclaimAttempts < Self.reclaimMaxAttempts {
        let work = DispatchWorkItem { [weak self] in
          guard let self else { return }
          self.releaseWorkItem = nil
          guard self.generation == gen, !self.isRecording else { return }
          self.attemptReclaim(generation: gen)
        }
        releaseWorkItem = work
        DispatchQueue.main.asyncAfter(
          deadline: .now() + Self.reclaimRetryDelay, execute: work)
      } else {
        onResumeDiagnostic?(
          "恢复:夺回失败x\(reclaimAttempts):\(Self.errorCode(error))"
            + diagnosticSuffix())
      }
      return
    }
    resumeOwed = false
    let suffix = diagnosticSuffix()
    hadOtherAudio = false
    onResumeDiagnostic?(
      "恢复:已通知 try=\(reclaimAttempts)" + suffix)
  }

  private func diagnosticSuffix() -> String {
    var parts = ["other=\(hadOtherAudio ? "Y" : "N")",
                 "rel=\(webKitReleased ? "Y" : "N")"]
    if let startSessionError {
      parts.append("startErr=\(startSessionError)")
    }
    return "(" + parts.joined(separator: ",") + ")"
  }

  private static func errorCode(_ error: Error) -> String {
    let ns = error as NSError
    return "\(ns.domain):\(ns.code)"
  }

  /// Pause/resume handle session configuration, shared by
  /// start (pause others) and reclaim (notify resume) so both
  /// ends present the same category/route to the system.
  private static func configureSession(_ session: AVAudioSession) throws {
    var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
    if #available(iOS 17.0, *) {
      options.insert(.allowBluetoothHFP)
      options.insert(.allowBluetoothA2DP)
    } else {
      options.insert(.allowBluetooth)
      options.insert(.allowBluetoothA2DP)
    }
    try session.setCategory(.playAndRecord, mode: .default, options: options)
  }

  /// Capture page: getUserMedia -> ScriptProcessor -> linear
  /// downsample to 16 kHz -> PCM16 base64 chunks to native.
  /// ScriptProcessorNode is deprecated but dependable in WKWebView;
  /// AudioWorklet would need a module the inline page cannot load
  /// as simply.
  ///
  /// Stop protocol (M4): cleanup stops the tracks, closes the
  /// AudioContext, then posts "released" followed by "stopped".
  /// Native waits for "released" before reclaiming its audio
  /// session. A track ending on its own, or the context entering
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
