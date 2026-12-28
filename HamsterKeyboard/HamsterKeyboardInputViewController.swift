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

import AVFoundation
import Darwin
import HamsterKeyboardKit
import Speech
import UIKit

public class HamsterKeyboardInputViewController: KeyboardInputViewController {
  private let statusLabel = UILabel()
  private var recorder: DictationRecorder?

  override public func viewDidLoad() {
    super.viewDidLoad()
    statusLabel.font = .systemFont(ofSize: 11)
    statusLabel.numberOfLines = 2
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
      statusLabel.heightAnchor.constraint(equalToConstant: 30),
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
      let done = String(
        format: "dictation: done %.1fs rms %.3f rate %d avail %.0fMB",
        recording.duration, recording.rms, recording.sampleRate, availMB())
      statusLabel.text = done + "\nST probe running..."
      // TEMPORARY (M1): verify SpeechTranscriber inside the keyboard
      // extension process on the just-recorded PCM. Remove after M1.
      Task { [weak self] in
        let probe = await Self.speechTranscriberProbe(pcm: recording.pcm)
        await MainActor.run { self?.statusLabel.text = done + "\n" + probe }
      }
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

  // TEMPORARY (M1): extension-process SpeechTranscriber probe.
  private static func speechTranscriberProbe(pcm: Data) async -> String {
    guard #available(iOS 26.0, *) else { return "ST: iOS<26" }
    do {
      let locales = await SpeechTranscriber.supportedLocales
      let hasZh = locales.contains { $0.identifier(.bcp47).hasPrefix("zh") }
      let transcriber = SpeechTranscriber(
        locale: Locale(identifier: "zh_CN"), preset: .transcription)
      let status = await AssetInventory.status(forModules: [transcriber])
      var head = "ST zh=\(hasZh ? "Y" : "N") asset=\(status)"
      guard status == .installed else { return head + " (not installed)" }
      guard let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
        let buffer = AVAudioPCMBuffer(
          pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2))
      else { return head + " buffer ERR" }
      buffer.frameLength = AVAudioFrameCount(pcm.count / 2)
      pcm.withUnsafeBytes { raw in
        if let dst = buffer.int16ChannelData?[0], let src = raw.baseAddress {
          memcpy(dst, src, pcm.count)
        }
      }
      let analyzer = SpeechAnalyzer(modules: [transcriber])
      let collect = Task { () -> String in
        var text = ""
        for try await result in transcriber.results where result.isFinal {
          text += String(result.text.characters)
        }
        return text
      }
      let stream = AsyncStream<AnalyzerInput> { cont in
        cont.yield(AnalyzerInput(buffer: buffer))
        cont.finish()
      }
      try await analyzer.start(inputSequence: stream)
      try await analyzer.finalizeAndFinishThroughEndOfInput()
      let text = try await collect.value
      head += " text=\(text.isEmpty ? "(empty)" : text)"
      return head
    } catch {
      return "ST ERR \(error)"
    }
  }

  private func availMB() -> Double {
    Double(os_proc_available_memory()) / 1_048_576
  }
}
