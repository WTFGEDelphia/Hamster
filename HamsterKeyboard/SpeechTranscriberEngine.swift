//
//  SpeechTranscriberEngine.swift
//  HamsterKeyboard
//
//  Stage-1 M3: main dictation engine, Apple SpeechTranscriber
//  (zh_CN, on-device). Picked over TinyASR in the M1 comparison on
//  fei's own recordings (CER 22.5% vs 26.1%; TinyASR context
//  biasing narrowed it to 23.2% but did not flip it). TinyASR
//  remains the fallback candidate behind DictationEngine:
//  TODO(M3+): implement TinyASREngine if SpeechTranscriber proves
//  unusable inside the keyboard extension on device.
//
//  Asset handling: the zh model is downloaded by the main app
//  (语音听写 settings page). The extension only reads asset
//  status; if it is not installed, transcription fails loudly
//  with instructions instead of attempting a download here
//  (AssetInventory behaviour inside an extension is unverified).
//

import AVFoundation
import Foundation
import Speech

public enum DictationEngineError: Error, CustomStringConvertible {
  case unsupportedOS
  case assetNotInstalled(String)
  case emptyAudio
  case emptyResult

  public var description: String {
    switch self {
    case .unsupportedOS:
      return "本机 iOS < 26，无 SpeechTranscriber"
    case .assetNotInstalled(let status):
      return "中文资产未下载（status=\(status)），请打开仓主 App 下载"
    case .emptyAudio:
      return "录音为空"
    case .emptyResult:
      return "识别结果为空"
    }
  }
}

public final class SpeechTranscriberEngine: DictationEngine {
  public init() {}

  public func transcribe(pcm: Data) async throws -> String {
    guard #available(iOS 26.0, *) else {
      throw DictationEngineError.unsupportedOS
    }
    guard pcm.count >= 2 else { throw DictationEngineError.emptyAudio }

    let transcriber = SpeechTranscriber(
      locale: Locale(identifier: "zh_CN"), preset: .transcription)
    let status = await AssetInventory.status(forModules: [transcriber])
    guard status == .installed else {
      throw DictationEngineError.assetNotInstalled("\(status)")
    }

    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1,
      interleaved: true),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2))
    else {
      throw DictationEngineError.emptyAudio
    }
    buffer.frameLength = AVAudioFrameCount(pcm.count / 2)
    pcm.withUnsafeBytes { raw in
      if let dst = buffer.int16ChannelData?[0], let src = raw.baseAddress {
        memcpy(dst, src, pcm.count - pcm.count % 2)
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
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw DictationEngineError.emptyResult }
    return text
  }
}
