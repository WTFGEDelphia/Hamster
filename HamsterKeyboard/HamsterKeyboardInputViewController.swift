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
  private var transcribeTask: Task<Void, Never>?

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
      showIdleStatus()
    case .recording(let elapsed):
      setMicRecording(true)
      statusLabel.text = String(
        format: "听写：录音中 %.1fs 点麦克风停止 avail %.0fMB",
        elapsed, availMB())
    case .finished(let recording):
      setMicRecording(false)
      transcribe(recording)
    case .failed(let message):
      setMicRecording(false)
      statusLabel.text = "听写：ERR \(message)"
    }
  }

  private func transcribe(_ recording: DictationRecording) {
    statusLabel.text = "听写：识别中…"
    let engine = self.engine
    // Asset download progress (first use in the extension) and
    // other engine notes land on the status strip.
    engine.onStatus = { [weak self] note in
      DispatchQueue.main.async { self?.statusLabel.text = note }
    }
    transcribeTask = Task { [weak self] in
      let start = Date()
      do {
        let raw = try await engine.transcribe(pcm: recording.pcm)
        let text = DictationCorrection.apply(raw)
        let elapsed = Date().timeIntervalSince(start)
        await MainActor.run {
          guard let self, !Task.isCancelled else { return }
          self.insertDictation(text)
          self.statusLabel.text = String(
            format: "听写：done %d字 %.2fs avail %.0fMB",
            text.count, elapsed, self.availMB())
          self.transcribeTask = nil
        }
      } catch {
        await MainActor.run {
          guard let self, !Task.isCancelled else { return }
          // Fail loudly, insert nothing.
          self.statusLabel.text = "听写：ERR \(error)"
          self.transcribeTask = nil
        }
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
