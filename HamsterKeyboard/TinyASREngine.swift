//
//  TinyASREngine.swift
//  HamsterKeyboard
//
//  Stage-1 M3.5: fallback dictation engine, TinyASR
//  (dkaraush/tinyasr @ 39021c5, GPL-3.0, vendored static lib in
//  Vendor/). Runs when SpeechTranscriber fails, or when fei
//  forces it from the main-app settings for verification.
//  M1 comparison: CER 26.1% plain, 23.2% with context biasing
//  (default score), vs SpeechTranscriber 22.5% -- fallback, not
//  main. Context biasing is fed the correction table's correct
//  words as the title source, score 1.3 (the measured sweet
//  spot; higher scores hallucinate hotwords into short clips).
//
//  Model files (zh .tzf + silero_vad.onnx) live in the App
//  Group container, copied there by the main app. The loaded
//  model (~46 MB) stays resident for the extension process
//  lifetime: keyboard processes are short-lived and reloading
//  per dictation would cost seconds each time; the 161 MB
//  headroom measured in stage 0 covers it, and avail stays on
//  the status strip so fei can watch it on device.
//
//  C API is bound via @_silgen_name against Vendor/tinyasr.h
//  signatures; no bridging header needed.
//

import Foundation

// MARK: - tinyasr C API (Vendor/tinyasr.h @ 39021c5)

@_silgen_name("tinyasr_load_file")
private func tinyasr_load_file(
  _ asrPath: UnsafePointer<CChar>, _ vadPath: UnsafePointer<CChar>,
  _ err: UnsafeMutablePointer<CChar>, _ errLen: Int
) -> UnsafeMutableRawPointer?

@_silgen_name("tinyasr_set_threads")
private func tinyasr_set_threads(
  _ models: UnsafeMutableRawPointer?, _ threads: UInt32)

@_silgen_name("tinyasr_file_new")
private func tinyasr_file_new(
  _ models: UnsafeMutableRawPointer?, _ lang: UnsafePointer<CChar>,
  _ beam: UInt32, _ err: UnsafeMutablePointer<CChar>, _ errLen: Int
) -> UnsafeMutableRawPointer?

@_silgen_name("tinyasr_file_set_context")
private func tinyasr_file_set_context(
  _ file: UnsafeMutableRawPointer?, _ title: UnsafePointer<CChar>?,
  _ description: UnsafePointer<CChar>?, _ caption: UnsafePointer<CChar>?,
  _ score: Float)

@_silgen_name("tinyasr_file_push")
private func tinyasr_file_push(
  _ file: UnsafeMutableRawPointer?, _ pcm: UnsafePointer<Float>, _ n: Int)

@_silgen_name("tinyasr_file_finish")
private func tinyasr_file_finish(_ file: UnsafeMutableRawPointer?)

@_silgen_name("tinyasr_file_next")
private func tinyasr_file_next(
  _ file: UnsafeMutableRawPointer?
) -> UnsafePointer<CChar>?

@_silgen_name("tinyasr_file_free")
private func tinyasr_file_free(_ file: UnsafeMutableRawPointer?)

public enum TinyASREngineError: Error, CustomStringConvertible {
  case modelNotReady
  case loadFailed(String)
  case emptyAudio
  case emptyResult

  public var description: String {
    switch self {
    case .modelNotReady:
      return "备引擎模型未就绪，请打开仓主 App「语音听写」复制模型"
    case .loadFailed(let detail):
      return "备引擎模型加载失败：\(detail)"
    case .emptyAudio:
      return "录音为空"
    case .emptyResult:
      return "备引擎识别结果为空"
    }
  }
}

public final class TinyASREngine: DictationEngine {
  /// Loaded models handle, kept for the process lifetime.
  /// Guarded by lock; tinyasr objects are not thread-safe.
  private static var models: UnsafeMutableRawPointer?
  private static let lock = NSLock()

  public init() {}

  public func transcribe(pcm: Data) async throws -> String {
    guard pcm.count >= 2 else { throw TinyASREngineError.emptyAudio }
    // CPU-bound C calls off the cooperative pool's critical
    // path; userInitiated so the perf cores pick it up.
    return try await Task.detached(priority: .userInitiated) {
      try Self.transcribeSync(pcm: pcm)
    }.value
  }

  private static func transcribeSync(pcm: Data) throws -> String {
    lock.lock()
    defer { lock.unlock() }

    let models = try loadModelsLocked()

    var err = [CChar](repeating: 0, count: 512)
    guard let file = tinyasr_file_new(models, "zh", 0, &err, err.count)
    else {
      throw TinyASREngineError.loadFailed(String(cString: err))
    }
    defer { tinyasr_file_free(file) }

    // Context biasing: correction-table correct words as the
    // title source (highest priority), measured default score.
    let title = DictationCorrectionStore.load()
      .map { $0.correct }
      .joined(separator: " ")
    if !title.isEmpty {
      tinyasr_file_set_context(file, title, nil, nil, 1.3)
    }

    var floats = [Float](repeating: 0, count: pcm.count / 2)
    pcm.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for i in 0..<floats.count {
        floats[i] = Float(samples[i]) / 32_768
      }
    }
    floats.withUnsafeBufferPointer { buf in
      if let base = buf.baseAddress {
        tinyasr_file_push(file, base, buf.count)
      }
    }
    tinyasr_file_finish(file)

    var text = ""
    while let jsonPtr = tinyasr_file_next(file) {
      let json = String(cString: jsonPtr)
      guard let data = json.data(using: .utf8),
        let pieces = try? JSONSerialization.jsonObject(with: data)
          as? [[String: Any]]
      else { continue }
      for piece in pieces {
        if let pieceText = piece["text"] as? String {
          text += pieceText
        }
      }
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw TinyASREngineError.emptyResult }
    return trimmed
  }

  private static func loadModelsLocked() throws -> UnsafeMutableRawPointer {
    if let models { return models }
    guard DictationSettings.fallbackModelReady,
      let modelURL = DictationSettings.modelURL,
      let vadURL = DictationSettings.vadURL
    else {
      throw TinyASREngineError.modelNotReady
    }
    var err = [CChar](repeating: 0, count: 512)
    guard
      let loaded = tinyasr_load_file(
        modelURL.path, vadURL.path, &err, err.count)
    else {
      throw TinyASREngineError.loadFailed(String(cString: err))
    }
    // Two threads: file-mode matrix steps split well; more
    // threads mix in little cores and stop helping (header
    // notes). Perf-core count is not worth probing here.
    tinyasr_set_threads(loaded, 2)
    models = loaded
    return loaded
  }
}
