//
//  DictationCorrection.swift
//  HamsterKeyboard
//
//  Stage-1 M3: fixed-replacement correction table applied to
//  dictation results before insertion. Neither engine recognizes
//  identifier-style proper nouns reliably (M1 comparison,
//  2026-12-28, fei's recordings): SpeechTranscriber keeps the
//  Latin shape but garbles it, TinyASR transliterates into
//  Chinese. These entries are the exact errors observed in M1;
//  add new ones here as they show up in real use.
//
//  Matching is case-insensitive substring replacement, applied
//  in table order. Entries marked "unconditional" can in
//  principle hit legitimate text (e.g. the English word
//  "Register"); they are kept unconditional for now because
//  fei's dictation is technical Chinese where the intended
//  term is far more likely. Tighten with context if a false
//  hit ever bites.
//

import Foundation

public enum DictationCorrection {
  /// (heard, intended). Order matters: longer/more specific
  /// patterns first so a short pattern cannot eat part of a
  /// longer one.
  public static let table: [(String, String)] = [
    ("詹姆斯特尔", "Hamster"),
    ("SStor", "SideStore"),
    // fei device test 2026-12-28: SpeechTranscriber (same as
    // Apple built-in dictation) hears "SideStore" as these.
    ("Sad Store", "SideStore"),
    ("Set Store", "SideStore"),
    ("Sat Store", "SideStore"),
    // unconditional: TinyASR heard "Dance" for SideStore in M1;
    // SpeechTranscriber produced "SStor" (above).
    ("Dance", "SideStore"),
    ("materboat", "tg-monitor-bot"),
    ("Begister", "digest"),
    // unconditional: heard for "digest" in M1; legitimate
    // English "register" in dictation would be rewritten.
    ("Register", "digest"),
    ("TVE voice", "dev-voice"),
    ("Michos reler", "macOS runner"),
  ]

  public static func apply(_ text: String) -> String {
    var result = text
    for (heard, intended) in table {
      result = result.replacingOccurrences(
        of: heard, with: intended, options: .caseInsensitive)
    }
    return result
  }
}
