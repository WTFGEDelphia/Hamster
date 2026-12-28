//
//  DictationCorrection.swift
//  Shared by Hamster (main app) and HamsterKeyboard (extension):
//  this file is in both targets' Sources.
//
//  Stage-1 M3+: user-editable correction rules applied to
//  dictation results before insertion (fei request 2026-12-28:
//  multiple misheard forms map to one correct word, unlimited
//  rules). Rules live as JSON in the App Group container
//  (dictation-corrections.json); the main app edits them, the
//  keyboard reads them on every dictation. First run (no file)
//  seeds the preset rules observed in M1 / device tests.
//  Missing or corrupt file falls back to presets, never crashes.
//
//  Matching is case-insensitive substring replacement, longest
//  wrong form first so a short pattern cannot eat part of a
//  longer one. Some preset entries are unconditional and can in
//  principle hit legitimate text (e.g. "Register"); fei can now
//  delete them in the settings UI if they ever bite.
//

import Foundation

public struct DictationCorrectionRule: Codable, Equatable {
  public var correct: String
  public var wrongs: [String]
  public init(correct: String, wrongs: [String]) {
    self.correct = correct
    self.wrongs = wrongs
  }
}

public enum DictationCorrectionStore {
  public static let fileName = "dictation-corrections.json"

  public static let presets: [DictationCorrectionRule] = [
    DictationCorrectionRule(
      correct: "SideStore",
      wrongs: ["SStor", "Dance", "Sad Store", "Set Store", "Sat Store", "Silence"]),
    DictationCorrectionRule(correct: "Hamster", wrongs: ["詹姆斯特尔"]),
    DictationCorrectionRule(correct: "tg-monitor-bot", wrongs: ["materboat"]),
    DictationCorrectionRule(correct: "digest", wrongs: ["Begister", "Register"]),
    DictationCorrectionRule(correct: "dev-voice", wrongs: ["TVE voice"]),
    DictationCorrectionRule(correct: "macOS runner", wrongs: ["Michos reler"]),
  ]

  /// App Group container URL. Sideload re-signing (SideStore)
  /// renames bundle ID and group (group.<bundleID>), and iOS has
  /// no public entitlements API, so probe candidates derived
  /// from the actual bundle ID (same approach as
  /// HamsterConstants.appGroupName, duplicated here so this
  /// file stays self-contained for both targets).
  public static var containerURL: URL? {
    var candidates: [String] = []
    if let bundleID = Bundle.main.bundleIdentifier {
      var variants = [bundleID]
      let parts = bundleID.split(separator: ".").map(String.init)
      if parts.count > 1 {
        variants.append(parts.dropLast().joined(separator: "."))
      }
      if let idx = parts.firstIndex(of: "HamsterKeyboard") {
        var stripped = parts
        stripped.remove(at: idx)
        variants.append(stripped.joined(separator: "."))
        if stripped.count > 1 {
          variants.append(stripped.dropLast().joined(separator: "."))
        }
      }
      candidates += variants.map { "group.\($0)" }
    }
    candidates.append("group.dev.fuxiao.app.Hamster")
    for candidate in candidates {
      if let url = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: candidate)
      {
        return url
      }
    }
    return nil
  }

  public static var fileURL: URL? {
    containerURL?.appendingPathComponent(fileName)
  }

  /// Load rules; seed presets to disk on first run. Any failure
  /// (no container, missing/corrupt file) returns presets.
  public static func load() -> [DictationCorrectionRule] {
    guard let url = fileURL else { return presets }
    if let data = try? Data(contentsOf: url),
      let rules = try? JSONDecoder().decode(
        [DictationCorrectionRule].self, from: data)
    {
      return rules
    }
    // No readable file yet: seed presets (best effort).
    try? save(presets)
    return presets
  }

  public static func save(_ rules: [DictationCorrectionRule]) throws {
    guard let url = fileURL else {
      throw NSError(
        domain: "DictationCorrectionStore", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "App Group 容器不可用"])
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(rules)
    try data.write(to: url, options: [.atomic])
  }
}

public enum DictationCorrection {
  public static func apply(_ text: String) -> String {
    apply(text, rules: DictationCorrectionStore.load())
  }

  public static func apply(
    _ text: String, rules: [DictationCorrectionRule]
  ) -> String {
    // Flatten to (wrong, correct), longest wrong first.
    var pairs: [(String, String)] = []
    for rule in rules {
      let correct = rule.correct.trimmingCharacters(in: .whitespaces)
      guard !correct.isEmpty else { continue }
      for wrong in rule.wrongs {
        let w = wrong.trimmingCharacters(in: .whitespaces)
        if !w.isEmpty { pairs.append((w, correct)) }
      }
    }
    pairs.sort { $0.0.count > $1.0.count }
    var result = text
    for (wrong, correct) in pairs {
      result = result.replacingOccurrences(
        of: wrong, with: correct, options: .caseInsensitive)
    }
    return result
  }
}
