//
//  KeyboardInputViewController.swift
//  HamsterKeyboard
//
//  Created by morse on 11/1/2023.
//
//  Stage-1 M3 (dev-voice): end-to-end dictation. The toolbar
//  microphone key toggles DictationRecorder (hidden WKWebView
//  getUserMedia, 16 kHz PCM16, M2); on stop the recording goes
//  to SpeechTranscriberEngine (main engine per the M1
//  comparison), the result passes the DictationCorrection
//  proper-noun table, and is inserted via textDocumentProxy.
//  M4: status strip also shows preparing (other audio being
//  paused), blocked (call in progress / interrupted with no
//  audio), transient route-change notes, and keeps an
//  interruption note visible through transcription.
//  The single-line status strip shows ready / recording /
//  transcribing / done / error. avail + fullAccess stay visible
//  during the debug period; drop them for the formal release.
//

import Darwin
import Foundation
import HamsterKeyboardKit
import UIKit

public class HamsterKeyboardInputViewController: KeyboardInputViewController {
  private let statusLabel = UILabel()
  private var recorder: DictationRecorder?
  private let engine = SpeechTranscriberEngine()
  private let fallbackEngine = TinyASREngine()
  private var transcribeTask: Task<Void, Never>?
  /// Transient mid-recording note (route change) shown on the
  /// status strip until it expires; the recorder tick would
  /// otherwise overwrite it within 0.2 s.
  private var transientNotice: String?
  private var transientNoticeUntil: Date?
  /// Resume diagnostic that arrived while transcription was
  /// still running; appended to the done line.
  private var pendingResumeNote: String?

  override public func viewDidLoad() {
    super.viewDidLoad()
    statusLabel.font = .systemFont(ofSize: 11)
    statusLabel.numberOfLines = 1
    statusLabel.textAlignment = .center
    statusLabel.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.85)
    statusLabel.textColor = .black
    statusLabel.isUserInteractionEnabled = false
    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(statusLabel)
    NSLayoutConstraint.activate([
      statusLabel.topAnchor.constraint(equalTo: view.topAnchor),
      statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      statusLabel.heightAnchor.constraint(equalToConstant: 18),
    ])
    showIdleStatus()

    let recorder = DictationRecorder(hostView: view)
    recorder.onStateChange = { [weak self] state in
      self?.handleRecorderState(state)
    }
    recorder.onResumeDiagnostic = { [weak self] note in
      guard let self else { return }
      let current = self.statusLabel.text ?? ""
      if current.contains("done") || current.contains("点麦克风")
        || current.contains("ERR") || current.contains("无法听写") {
        if !current.contains("duck:") {
          self.statusLabel.text = current + " " + note
        }
      } else {
        self.pendingResumeNote = note
      }
    }
    recorder.onNotice = { [weak self] note in
      guard let self else { return }
      self.transientNotice = note
      self.transientNoticeUntil = Date().addingTimeInterval(3)
      self.statusLabel.text = "听写：\(note)"
    }
    self.recorder = recorder
    onMicButtonTap = { [weak self] in
      guard let self, let recorder = self.recorder else { return }
      if recorder.isRecording {
        recorder.stop()
      } else if self.transcribeTask == nil {
        recorder.start()
      }
    }
  }

  override public func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    view.bringSubviewToFront(statusLabel)
  }

  override public func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    recorder?.cancel()
    transcribeTask?.cancel()
    transcribeTask = nil
    setMicRecording(false)
  }

  private func handleRecorderState(_ state: DictationRecorder.State) {
    switch state {
    case .idle:
      setMicRecording(false)
      transientNotice = nil
      showIdleStatus()
    case .preparing(let duckingOtherAudio):
      setMicRecording(true)
      if let note = activeTransientNotice() {
        statusLabel.text = "听写：\(note)"
      } else if duckingOtherAudio {
        statusLabel.text = "听写：已压低其他音频音量，准备录音…"
      } else {
        statusLabel.text = "听写：准备录音…"
      }
    case .recording(let elapsed):
      setMicRecording(true)
      if let note = activeTransientNotice() {
        statusLabel.text = String(
          format: "听写：%@ %.1fs 点麦克风停止", note, elapsed)
      } else {
        statusLabel.text = String(
          format: "听写：录音中 %.1fs 点麦克风停止 avail %.0fMB",
          elapsed, availMB())
      }
    case .finished(let recording):
      setMicRecording(false)
      transientNotice = nil
      transcribe(recording)
    case .blocked(let message):
      setMicRecording(false)
      transientNotice = nil
      statusLabel.text = "听写：\(message)"
    case .failed(let message):
      setMicRecording(false)
      transientNotice = nil
      statusLabel.text = "听写：ERR \(message)"
    }
  }

  private func activeTransientNotice() -> String? {
    guard let transientNotice, let transientNoticeUntil,
      Date() < transientNoticeUntil
    else { return nil }
    return transientNotice
  }

  private func transcribe(_ recording: DictationRecording) {
    if let notice = recording.notice {
      statusLabel.text = "听写：\(notice)，识别中…"
    } else {
      statusLabel.text = "听写：识别中…"
    }
    let engine = self.engine
    // Asset download progress (first use in the extension) and
    // other engine notes land on the status strip.
    engine.onStatus = { [weak self] note in
      DispatchQueue.main.async { self?.statusLabel.text = note }
    }
    let fallbackEngine = self.fallbackEngine
    transcribeTask = Task { [weak self] in
      let start = Date()
      // M3.5: SpeechTranscriber first; on failure automatically
      // rerun the same recording on TinyASR. The main-app
      // force-fallback switch skips the main engine entirely
      // (on-device verification of the fallback path).
      var engineName = "主引擎"
      var raw: String?
      var mainError: Error?
      if DictationSettings.forceFallbackEngine {
        engineName = "备引擎(强制)"
      } else {
        do {
          raw = try await engine.transcribe(pcm: recording.pcm)
        } catch {
          mainError = error
        }
      }
      if raw == nil {
        if mainError != nil {
          await MainActor.run {
            self?.statusLabel.text = "听写：主引擎失败，备引擎识别中…"
          }
          engineName = "备引擎"
        }
        do {
          raw = try await fallbackEngine.transcribe(pcm: recording.pcm)
        } catch {
          let fallbackError = error
          await MainActor.run {
            guard let self, !Task.isCancelled else { return }
            // Fail loudly, insert nothing. Both errors shown
            // when the fallback was reached via main failure.
            if let mainError {
              self.statusLabel.text =
                "听写：ERR 主引擎[\(mainError)] 备引擎[\(fallbackError)]"
            } else {
              self.statusLabel.text = "听写：ERR \(fallbackError)"
            }
            self.transcribeTask = nil
          }
          return
        }
      }
      guard let raw else { return }
      let text = DictationCorrection.apply(raw)
      let elapsed = Date().timeIntervalSince(start)
      await MainActor.run {
        guard let self, !Task.isCancelled else { return }
        self.insertDictation(text)
        let marker = recording.notice == nil ? "" : "（中断已录部分）"
        let resume = self.pendingResumeNote.map { " " + $0 } ?? ""
        self.pendingResumeNote = nil
        self.statusLabel.text = String(
          format: "听写：done %@ %d字 %.2fs avail %.0fMB%@%@",
          engineName, text.count, elapsed, self.availMB(), marker, resume)
        self.transcribeTask = nil
      }
    }
  }

  /// Insert dictated text, first flushing any in-progress Rime
  /// composition so marked text and dictation do not interleave:
  /// clear the marked text (embedded mode), reset the Rime
  /// composition, then insert on the next runloop tick (the same
  /// ordering insertSymbol uses for its commit-then-insert).
  /// The uncommitted composition is dropped, not committed:
  /// dictation replaces it.
  private func insertDictation(_ text: String) {
    if !rimeContext.userInputKey.isEmpty {
      // enableEmbeddedInputMode is internal to HamsterKeyboardKit;
      // clearing marked text unconditionally is a no-op when
      // there is none.
      textDocumentProxy.setMarkedText("", selectedRange: NSMakeRange(0, 0))
      rimeContext.reset()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) { [weak self] in
        self?.textDocumentProxy.insertText(text)
      }
    } else {
      textDocumentProxy.insertText(text)
    }
  }

  private func showIdleStatus() {
    statusLabel.text = String(
      format: "听写：点麦克风开始 avail %.0fMB fullAccess=%@",
      availMB(), hasFullAccess ? "Y" : "N")
  }

  private func availMB() -> Double {
    Double(os_proc_available_memory()) / 1_048_576
  }
}
