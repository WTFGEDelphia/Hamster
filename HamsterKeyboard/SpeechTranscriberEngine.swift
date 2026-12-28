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
//  Asset handling (fixed 2026-12-28 after fei's device test):
//  AssetInventory registers assets per bundle. The main app
//  downloading the zh model does NOT make it installed for the
//  keyboard extension (extension still reported status=supported
//  while the main app showed 已下载). So the extension must
//  reserve the locale and run its own installation request on
//  first use; the main-app download only registers the main app.
//  SDK 26.2 swiftinterface shows no extension prohibition on
//  reserve/assetInstallationRequest/downloadAndInstall; whether
//  the system honours them inside an extension is what the next
//  device test verifies. Failures stay loud, never silent.
//

import AVFoundation
import Foundation
import Speech

public enum DictationEngineError: Error, CustomStringConvertible {
  case unsupportedOS
  case assetUnsupported
  case assetDownloadFailed(String)
  case assetDownloadTimeout
  case emptyAudio
  case emptyResult

  public var description: String {
    switch self {
    case .unsupportedOS:
      return "本机 iOS < 26，无 SpeechTranscriber"
    case .assetUnsupported:
      return "本机不支持中文识别资产（status=unsupported）"
    case .assetDownloadFailed(let detail):
      return "中文资产下载失败：\(detail)"
    case .assetDownloadTimeout:
      return "中文资产下载超时（120s），请检查网络后重试听写"
    case .emptyAudio:
      return "录音为空"
    case .emptyResult:
      return "识别结果为空"
    }
  }
}

public final class SpeechTranscriberEngine: DictationEngine {
  /// Progress notes for the status strip (asset download etc.).
  /// Called off the main thread; the receiver hops to main.
  public var onStatus: ((String) -> Void)?

  public init() {}

  public func transcribe(pcm: Data) async throws -> String {
    guard #available(iOS 26.0, *) else {
      throw DictationEngineError.unsupportedOS
    }
    guard pcm.count >= 2 else { throw DictationEngineError.emptyAudio }

    let locale = Locale(identifier: "zh_CN")
    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
    try await ensureAssetInstalled(transcriber: transcriber, locale: locale)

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

  /// Make sure the zh asset is installed for THIS bundle (the
  /// keyboard extension), downloading it here on first use.
  /// Bounded at 120 s with progress on the status strip; the
  /// current recording is transcribed right after a successful
  /// download, not dropped.
  @available(iOS 26.0, *)
  private func ensureAssetInstalled(
    transcriber: SpeechTranscriber, locale: Locale
  ) async throws {
    let status = await AssetInventory.status(forModules: [transcriber])
    if status == .installed { return }
    if status == .unsupported {
      throw DictationEngineError.assetUnsupported
    }

    onStatus?("听写：下载中文资产中…（首次，仅键盘登记）")

    // Reserve first: Apple documents reserve(locale:) as the way
    // to claim one of the limited reserved-locale slots before
    // installing. A reserve failure is noted but not fatal here;
    // the installation request below is the real test.
    var reserveNote = ""
    do {
      _ = try await AssetInventory.reserve(locale: locale)
    } catch {
      reserveNote = "（reserve 失败：\(error)）"
    }

    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          if let request = try await AssetInventory.assetInstallationRequest(
            supporting: [transcriber])
          {
            let progress = request.progress
            let poll = Task { [weak self] in
              while !Task.isCancelled {
                let pct = Int(progress.fractionCompleted * 100)
                self?.onStatus?("听写：下载中文资产中… \(pct)%")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
              }
            }
            defer { poll.cancel() }
            try await request.downloadAndInstall()
          }
          // Request nil (already downloading elsewhere) or done:
          // wait until the inventory actually reports installed.
          while await AssetInventory.status(forModules: [transcriber])
            != .installed
          {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_000_000_000)
          }
        }
        group.addTask {
          try await Task.sleep(nanoseconds: 120_000_000_000)
          throw DictationEngineError.assetDownloadTimeout
        }
        defer { group.cancelAll() }
        try await group.next()
      }
    } catch let error as DictationEngineError {
      throw error
    } catch {
      throw DictationEngineError.assetDownloadFailed("\(error)\(reserveNote)")
    }
    onStatus?("听写：识别中…")
  }
}
