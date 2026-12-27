//
//  KeyboardInputViewController.swift
//  HamsterKeyboard
//
//  Created by morse on 11/1/2023.
//
//  Stage-1 M2 (dev-voice): dictation recording chain. The toolbar
//  microphone key toggles DictationRecorder (hidden WKWebView
//  getUserMedia, 16 kHz PCM16); the status strip shows recording
//  state and, after stopping, duration / RMS / sample rate /
//  available-memory headroom for on-device acceptance. Recognition
//  and text insertion arrive in M3; stage-0 probes are removed.
//

import Darwin
import HamsterKeyboardKit
import UIKit

public class HamsterKeyboardInputViewController: KeyboardInputViewController {
  private let statusLabel = UILabel()
  private var recorder: DictationRecorder?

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
      } else {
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
        format: "dictation: recording %.1fs tap mic to stop avail %.0fMB",
        elapsed, availMB())
    case .finished(let recording):
      setMicRecording(false)
      statusLabel.text = String(
        format: "dictation: done %.1fs rms %.3f rate %d avail %.0fMB",
        recording.duration, recording.rms, recording.sampleRate, availMB())
    case .failed(let message):
      setMicRecording(false)
      statusLabel.text = "dictation: ERR \(message)"
    }
  }

  private func showIdleStatus() {
    statusLabel.text = String(
      format: "dictation: tap mic to record avail %.0fMB fullAccess=%@",
      availMB(), hasFullAccess ? "Y" : "N")
  }

  private func availMB() -> Double {
    Double(os_proc_available_memory()) / 1_048_576
  }
}
