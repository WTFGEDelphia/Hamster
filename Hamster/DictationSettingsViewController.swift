//
//  DictationSettingsViewController.swift
//  Hamster
//
//  Stage-1 M3 (dev-voice): 语音听写 settings page. Shows asset
//  and permission status and performs the main app's own asset
//  download. NOTE (fei device test 2026-12-28): AssetInventory
//  registers assets per bundle, so this page showing 已下载 does
//  not cover the keyboard extension; the extension reserves and
//  downloads its own registration on first dictation.
//  Replaces the temporary M1 comparison page.
//

import AVFoundation
import Speech
import UIKit

final class DictationSettingsViewController: UIViewController {
  private let statusLabel = UILabel()
  private let downloadButton = UIButton(type: .system)
  private let guideLabel = UILabel()

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "语音听写"
    view.backgroundColor = .systemBackground
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .done, target: self, action: #selector(close))

    statusLabel.numberOfLines = 0
    statusLabel.font = .systemFont(ofSize: 15)
    downloadButton.setTitle("下载中文识别资产", for: .normal)
    downloadButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
    downloadButton.addTarget(self, action: #selector(downloadAsset), for: .touchUpInside)
    guideLabel.numberOfLines = 0
    guideLabel.font = .systemFont(ofSize: 14)
    guideLabel.textColor = .secondaryLabel
    guideLabel.text = """
      使用方法：
      1. 系统设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 仓，并开启「允许完全访问」。
      2. 在任意输入框切换到仓键盘，点工具栏麦克风键开始录音，再点一次停止，识别结果自动填入。
      3. 中文识别资产按 App 与键盘扩展分别登记：本页的下载只登记主 App，键盘首次听写时会自动下载自己的一份（状态条显示进度，需联网一次，之后离线可用）。
      """

    let stack = UIStackView(arrangedSubviews: [statusLabel, downloadButton, guideLabel])
    stack.axis = .vertical
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
    ])
    refreshStatus()
  }

  @objc private func close() { dismiss(animated: true) }

  private func refreshStatus() {
    let permission: String
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized: permission = "已授权"
    case .denied: permission = "已拒绝（请到系统设置开启）"
    case .restricted: permission = "受限"
    case .notDetermined: permission = "未请求"
    @unknown default: permission = "未知"
    }
    statusLabel.text = "语音识别权限：\(permission)\n中文资产：查询中…"
    Task { [weak self] in
      let asset = await Self.assetStatusText()
      await MainActor.run {
        self?.statusLabel.text = "语音识别权限：\(permission)\n中文资产：\(asset)"
      }
    }
  }

  private static func assetStatusText() async -> String {
    guard #available(iOS 26.0, *) else { return "本机 iOS < 26，无 SpeechTranscriber" }
    let transcriber = SpeechTranscriber(
      locale: Locale(identifier: "zh_CN"), preset: .transcription)
    let status = await AssetInventory.status(forModules: [transcriber])
    switch status {
    case .installed: return "已下载，可离线使用"
    case .supported: return "未下载"
    case .downloading: return "下载中…"
    case .unsupported: return "本机不支持"
    @unknown default: return "\(status)"
    }
  }

  @objc private func downloadAsset() {
    downloadButton.isEnabled = false
    downloadButton.setTitle("处理中…", for: .normal)
    SFSpeechRecognizer.requestAuthorization { [weak self] _ in
      Task { await self?.performDownload() }
    }
  }

  private func performDownload() async {
    guard #available(iOS 26.0, *) else {
      await finishDownload(message: "本机 iOS < 26，无 SpeechTranscriber")
      return
    }
    do {
      let transcriber = SpeechTranscriber(
        locale: Locale(identifier: "zh_CN"), preset: .transcription)
      if await AssetInventory.status(forModules: [transcriber]) == .installed {
        await finishDownload(message: nil)
        return
      }
      guard let request = try await AssetInventory.assetInstallationRequest(
        supporting: [transcriber])
      else {
        await finishDownload(message: "系统未返回下载请求（资产可能已就绪）")
        return
      }
      await MainActor.run { self.downloadButton.setTitle("下载中…", for: .normal) }
      try await request.downloadAndInstall()
      await finishDownload(message: nil)
    } catch {
      await finishDownload(message: "下载失败：\(error)")
    }
  }

  private func finishDownload(message: String?) async {
    await MainActor.run {
      self.downloadButton.isEnabled = true
      self.downloadButton.setTitle("下载中文识别资产", for: .normal)
      self.refreshStatus()
      if let message {
        self.statusLabel.text = (self.statusLabel.text ?? "") + "\n\(message)"
      }
    }
  }
}
