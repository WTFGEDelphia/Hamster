//
//  DictationSettings.swift
//  Shared by Hamster (main app) and HamsterKeyboard (extension):
//  this file is in both targets' Sources.
//
//  Stage-1 M3.5: TinyASR fallback engine plumbing shared between
//  the two processes. The zh model + Silero VAD ship inside the
//  main app bundle; the main app copies them into the App Group
//  container (dictation settings page open / copy button), the
//  keyboard extension reads them from there. The force-fallback
//  switch (for on-device verification of the TinyASR path) is a
//  small JSON in the same container.
//

import Foundation

public enum DictationSettings {
  public static let settingsFileName = "dictation-settings.json"
  public static let modelFileName = "tinyasr-zh.tzf"
  public static let vadFileName = "silero_vad.onnx"

  private struct Payload: Codable {
    var forceFallbackEngine: Bool
  }

  public static var forceFallbackEngine: Bool {
    get {
      guard let url = DictationCorrectionStore.containerURL?
        .appendingPathComponent(settingsFileName),
        let data = try? Data(contentsOf: url),
        let payload = try? JSONDecoder().decode(Payload.self, from: data)
      else { return false }
      return payload.forceFallbackEngine
    }
    set {
      guard let url = DictationCorrectionStore.containerURL?
        .appendingPathComponent(settingsFileName)
      else { return }
      let data = try? JSONEncoder().encode(
        Payload(forceFallbackEngine: newValue))
      try? data?.write(to: url, options: [.atomic])
    }
  }

  public static var modelURL: URL? {
    DictationCorrectionStore.containerURL?
      .appendingPathComponent(modelFileName)
  }

  public static var vadURL: URL? {
    DictationCorrectionStore.containerURL?
      .appendingPathComponent(vadFileName)
  }

  /// Both model files present in the App Group container with
  /// plausible sizes (zh tzf ~49.8 MB, vad ~2 MB).
  public static var fallbackModelReady: Bool {
    func size(_ url: URL?) -> Int64 {
      guard let url,
        let attrs = try? FileManager.default.attributesOfItem(
          atPath: url.path),
        let n = attrs[.size] as? NSNumber
      else { return 0 }
      return n.int64Value
    }
    return size(modelURL) > 40_000_000 && size(vadURL) > 1_000_000
  }

  /// Copy model + VAD from the main app bundle into the App
  /// Group container. Main-app side only (the extension bundle
  /// does not carry the model). Returns a status line for UI.
  @discardableResult
  public static func copyFallbackModelFromBundle() -> String {
    guard let container = DictationCorrectionStore.containerURL else {
      return "App Group 容器不可用"
    }
    let fm = FileManager.default
    for name in [modelFileName, vadFileName] {
      let dst = container.appendingPathComponent(name)
      let base = (name as NSString).deletingPathExtension
      let ext = (name as NSString).pathExtension
      guard let src = Bundle.main.url(forResource: base, withExtension: ext)
      else {
        return "主 App 内缺少 \(name)"
      }
      // Skip when an identical-size copy already exists.
      let srcSize = (try? fm.attributesOfItem(atPath: src.path))?[.size]
        as? NSNumber
      let dstSize = (try? fm.attributesOfItem(atPath: dst.path))?[.size]
        as? NSNumber
      if let srcSize, let dstSize, srcSize == dstSize { continue }
      do {
        if fm.fileExists(atPath: dst.path) {
          try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
      } catch {
        return "复制 \(name) 失败：\(error.localizedDescription)"
      }
    }
    return fallbackModelReady ? "备引擎模型已就绪" : "备引擎模型复制后仍未就绪"
  }
}
