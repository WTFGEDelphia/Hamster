//
//  M1CompareViewController.swift
//  Hamster
//
//  TEMPORARY (M1 engine comparison, dev-voice): batch-transcribe
//  user-picked audio files with Apple SpeechTranscriber (zh_CN) on
//  device and export filename -> text + elapsed seconds as JSON.
//  Delete after the main engine is decided.
//

import AVFoundation
import Speech
import UIKit
import UniformTypeIdentifiers

final class M1CompareViewController: UIViewController, UIDocumentPickerDelegate {
  private let logView = UITextView()
  private var results: [[String: Any]] = []

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "M1 引擎对照"
    view.backgroundColor = .systemBackground
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .done, target: self, action: #selector(close))

    let pick = UIButton(type: .system)
    pick.setTitle("选择音频文件（可多选）", for: .normal)
    pick.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
    pick.addTarget(self, action: #selector(pickFiles), for: .touchUpInside)
    let copy = UIButton(type: .system)
    copy.setTitle("复制 JSON 结果", for: .normal)
    copy.addTarget(self, action: #selector(copyJSON), for: .touchUpInside)
    let share = UIButton(type: .system)
    share.setTitle("分享 JSON 结果", for: .normal)
    share.addTarget(self, action: #selector(shareJSON), for: .touchUpInside)

    let stack = UIStackView(arrangedSubviews: [pick, copy, share])
    stack.axis = .vertical
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    logView.isEditable = false
    logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    logView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    view.addSubview(logView)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      logView.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 12),
      logView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
      logView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
      logView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
    ])
    log("M1 SpeechTranscriber 对照页。先把样本文件存到「文件」App，再点选择。")
    SFSpeechRecognizer.requestAuthorization { [weak self] status in
      DispatchQueue.main.async { self?.log("语音识别权限: \(status.rawValue)") }
    }
  }

  @objc private func close() { dismiss(animated: true) }

  @objc private func pickFiles() {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio], asCopy: true)
    picker.allowsMultipleSelection = true
    picker.delegate = self
    present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let sorted = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    log("选中 \(sorted.count) 个文件，开始转写…")
    Task { await transcribeAll(sorted) }
  }

  private func transcribeAll(_ urls: [URL]) async {
    guard #available(iOS 26.0, *) else {
      log("ERR 本机 iOS < 26，无 SpeechTranscriber")
      return
    }
    results = []
    for url in urls {
      let name = url.lastPathComponent
      let start = Date()
      // Hold security-scoped access for the whole transcription and
      // feed SpeechAnalyzer a local temp copy: picker URLs (and
      // iCloud placeholders) can fail ExtAudioFileOpenURL otherwise
      // (6 of 24 files on device, avfaudio 2003334207).
      let accessed = url.startAccessingSecurityScopedResource()
      defer { if accessed { url.stopAccessingSecurityScopedResource() } }
      do {
        let local = try await prepareLocalCopy(url)
        defer { try? FileManager.default.removeItem(at: local) }
        let text = try await transcribe(local)
        let elapsed = Date().timeIntervalSince(start)
        results.append(["file": name, "text": text, "seconds": elapsed])
        log("\(name) [\(String(format: "%.2f", elapsed))s] \(text)")
      } catch {
        let elapsed = Date().timeIntervalSince(start)
        results.append(["file": name, "text": "", "seconds": elapsed, "error": "\(error)"])
        log("\(name) ERR \(error)")
      }
    }
    log("全部完成 \(results.count) 条。点「复制 JSON 结果」发给 Kevin。")
  }

  /// Copy a picked file into the temp directory, downloading it
  /// first if it is an iCloud placeholder. Throws with the reason
  /// logged when the copy cannot be made.
  private func prepareLocalCopy(_ url: URL) async throws -> URL {
    let fm = FileManager.default
    let values = try? url.resourceValues(forKeys: [
      .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ])
    if values?.isUbiquitousItem == true,
      values?.ubiquitousItemDownloadingStatus != .current
    {
      log("\(url.lastPathComponent) 是 iCloud 占位文件，下载中…")
      do {
        try fm.startDownloadingUbiquitousItem(at: url)
      } catch {
        log("\(url.lastPathComponent) iCloud 下载启动失败: \(error)")
        throw error
      }
      // Wait up to 60s for the download to land.
      for _ in 0..<120 {
        let status = (try? url.resourceValues(
          forKeys: [.ubiquitousItemDownloadingStatusKey]))?
          .ubiquitousItemDownloadingStatus
        if status == .current { break }
        try await Task.sleep(nanoseconds: 500_000_000)
      }
      let status = (try? url.resourceValues(
        forKeys: [.ubiquitousItemDownloadingStatusKey]))?
        .ubiquitousItemDownloadingStatus
      if status != .current {
        log("\(url.lastPathComponent) iCloud 下载未完成（status=\(String(describing: status))），仍尝试复制")
      }
    }
    let dest = fm.temporaryDirectory.appendingPathComponent(
      "m1compare-\(UUID().uuidString)-\(url.lastPathComponent)")
    do {
      try fm.copyItem(at: url, to: dest)
    } catch {
      log("\(url.lastPathComponent) 复制到临时目录失败: \(error)")
      throw error
    }
    let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
    if size == 0 {
      log("\(url.lastPathComponent) 复制后大小为 0，文件可能未下载完整")
    }
    return dest
  }

  @available(iOS 26.0, *)
  private func transcribe(_ url: URL) async throws -> String {
    let locale = Locale(identifier: "zh_CN")
    let supported = await SpeechTranscriber.supportedLocales
    guard supported.contains(where: { $0.identifier(.bcp47).hasPrefix("zh") }) else {
      throw NSError(domain: "M1", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "supportedLocales 无 zh: \(supported.map { $0.identifier })"])
    }
    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
    let status = await AssetInventory.status(forModules: [transcriber])
    log("资产状态: \(status)")
    if status != .installed {
      if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        log("下载资产中…")
        try await request.downloadAndInstall()
        log("资产下载完成")
      }
    }
    let file = try AVAudioFile(forReading: url)
    let analyzer = try await SpeechAnalyzer(
      inputAudioFile: file, modules: [transcriber], finishAfterFile: true)
    _ = analyzer
    var text = ""
    for try await result in transcriber.results {
      if result.isFinal {
        text += String(result.text.characters)
      }
    }
    return text
  }

  private func jsonString() -> String {
    guard let data = try? JSONSerialization.data(
      withJSONObject: results, options: [.prettyPrinted, .sortedKeys]),
      let s = String(data: data, encoding: .utf8) else { return "[]" }
    return s
  }

  @objc private func copyJSON() {
    UIPasteboard.general.string = jsonString()
    log("JSON 已复制（\(results.count) 条）")
  }

  @objc private func shareJSON() {
    let vc = UIActivityViewController(activityItems: [jsonString()], applicationActivities: nil)
    present(vc, animated: true)
  }

  private func log(_ line: String) {
    DispatchQueue.main.async {
      self.logView.text += line + "\n"
      let bottom = NSRange(location: max(0, self.logView.text.count - 1), length: 1)
      self.logView.scrollRangeToVisible(bottom)
    }
  }
}
