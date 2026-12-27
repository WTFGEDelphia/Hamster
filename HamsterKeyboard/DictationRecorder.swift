//
//  DictationRecorder.swift
//  HamsterKeyboard
//
//  Stage-1 M2: in-keyboard dictation recording chain.
//
//  Keyboard extensions have no direct microphone access, so audio
//  is captured by a hidden WKWebView via getUserMedia (verified on
//  device in stage 0) and streamed back to native code as 16 kHz
//  mono PCM16 chunks. This file is the single isolation layer for
//  that workaround: if a future iOS release blocks it, only this
//  module needs replacing.
//
//  M2 scope: recording only. Recognition sits behind the
//  DictationEngine protocol and is wired up in M3 once the engine
//  comparison (M1) picks a winner; nothing is inserted into the
//  document yet.
//

import AVFoundation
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
}

public final class DictationRecorder: NSObject, WKScriptMessageHandler, WKUIDelegate {
  public enum State {
    case idle
    case recording(elapsed: TimeInterval)
    case finished(DictationRecording)
    case failed(String)
  }

  public var onStateChange: ((State) -> Void)?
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
  private var stopping = false

  public init(hostView: UIView) {
    self.hostView = hostView
    super.init()
  }

  // MARK: - Control

  public func start() {
    guard !isRecording, let hostView else { return }
    pcm = Data()
    sawStarted = false
    stopping = false
    startedAt = Date()
    isRecording = true

    // Basic audio session setup only. The full audio-conflict
    // recovery sequence (pause other audio before opening the mic,
    // wait for WebKit release, reclaim the interrupted session,
    // end with .notifyOthersOnDeactivation) is M4 work.
    try? AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement)
    try? AVAudioSession.sharedInstance().setActive(true)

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
    tickTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      guard let self, let startedAt = self.startedAt else { return }
      let elapsed = Date().timeIntervalSince(startedAt)
      self.onStateChange?(.recording(elapsed: elapsed))
      if elapsed >= self.maxDuration {
        self.stop()
      }
    }
    startTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
      guard let self, self.isRecording, !self.sawStarted else { return }
      self.fail("timeout waiting for microphone")
    }
    onStateChange?(.recording(elapsed: 0))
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
    teardown()
    onStateChange?(.idle)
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
      sawStarted = true
      startTimeoutTimer?.invalidate()
    case "pcm":
      if let b64 = body["data"] as? String, let chunk = Data(base64Encoded: b64) {
        pcm.append(chunk)
      }
    case "stopped":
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

  // MARK: - Internals

  private func finishRecording() {
    guard isRecording else { return }
    let data = pcm
    teardown()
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
        DictationRecording(pcm: data, sampleRate: 16_000, duration: duration, rms: rms)))
  }

  private func fail(_ message: String) {
    guard isRecording else { return }
    teardown()
    onStateChange?(.failed(message))
  }

  private func teardown() {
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
    // M4: full audio-conflict recovery sequence goes here.
    try? AVAudioSession.sharedInstance().setActive(
      false, options: .notifyOthersOnDeactivation)
  }

  /// Capture page: getUserMedia -> ScriptProcessor -> linear
  /// downsample to 16 kHz -> PCM16 base64 chunks to native.
  /// ScriptProcessorNode is deprecated but dependable in WKWebView;
  /// AudioWorklet would need a module the inline page cannot load
  /// as simply.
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
        try { if (ctx) ctx.close(); } catch (e) {}
        post({type: 'stopped', reason: reason});
      }
      window.stopRec = function() { cleanup('user'); };
      setInterval(function() {
        if (Date.now() - lastPing > 3000) cleanup('heartbeat');
      }, 500);
      navigator.mediaDevices.getUserMedia({audio: true}).then(function(s) {
        stream = s;
        ctx = new AudioContext();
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
        post({type: 'error', message: e.name + ' ' + e.message});
      });
    })();
    </script>
    """
}
