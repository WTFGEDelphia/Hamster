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
//  Also hosts the user-editable dictation correction table
//  (fei request 2026-12-28): multiple misheard forms map to one
//  correct word, unlimited rules, stored in the App Group
//  container via DictationCorrectionStore (shared file).
//

import AVFoundation
import Speech
import UIKit

final class DictationSettingsViewController: UIViewController {
  private let statusLabel = UILabel()
  private let downloadButton = UIButton(type: .system)
  private let correctionsButton = UIButton(type: .system)
  private let fallbackLabel = UILabel()
  private let copyModelButton = UIButton(type: .system)
  private let forceFallbackSwitch = UISwitch()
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
    correctionsButton.setTitle("听写纠正表", for: .normal)
    correctionsButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
    correctionsButton.addTarget(
      self, action: #selector(openCorrections), for: .touchUpInside)
    fallbackLabel.numberOfLines = 0
    fallbackLabel.font = .systemFont(ofSize: 15)
    copyModelButton.setTitle("复制备引擎模型到共享容器", for: .normal)
    copyModelButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
    copyModelButton.addTarget(
      self, action: #selector(copyFallbackModel), for: .touchUpInside)
    forceFallbackSwitch.isOn = DictationSettings.forceFallbackEngine
    forceFallbackSwitch.addTarget(
      self, action: #selector(forceFallbackChanged), for: .valueChanged)
    let forceLabel = UILabel()
    forceLabel.text = "强制使用备引擎（TinyASR）"
    forceLabel.font = .systemFont(ofSize: 15)
    let forceRow = UIStackView(arrangedSubviews: [forceLabel, forceFallbackSwitch])
    forceRow.axis = .horizontal
    forceRow.spacing = 12
    guideLabel.numberOfLines = 0
    guideLabel.font = .systemFont(ofSize: 14)
    guideLabel.textColor = .secondaryLabel
    guideLabel.text = """
      使用方法：
      1. 系统设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 仓，并开启「允许完全访问」。
      2. 在任意输入框切换到仓键盘，点工具栏麦克风键开始录音，再点一次停止，识别结果自动填入。
      3. 中文识别资产按 App 与键盘扩展分别登记：本页的下载只登记主 App，键盘首次听写时会自动下载自己的一份（状态条显示进度，需联网一次，之后离线可用）。
      4. 听写纠正表：把多个错误听写映射到一个正确单词，保存后键盘下次听写立即生效，可无限添加。
      5. 已知限制：听写会暂停正在播放的音乐，结束后需手动恢复（系统限制，键盘无法唤醒被 WebKit 暂停的播放）。
      6. 备引擎 TinyASR：主引擎识别失败时自动切换重跑同一段录音；模型随主 App 分发，打开本页会自动复制到共享容器供键盘读取。「强制使用备引擎」打开后跳过主引擎，用于验证备引擎路径。
      """

    let stack = UIStackView(
      arrangedSubviews: [
        statusLabel, downloadButton, correctionsButton,
        fallbackLabel, copyModelButton, forceRow, guideLabel,
      ])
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
    // M3.5: opening this page ensures the fallback model is in
    // the App Group container for the keyboard extension.
    let copyResult = DictationSettings.copyFallbackModelFromBundle()
    refreshFallbackStatus(note: copyResult)
  }

  private func refreshFallbackStatus(note: String? = nil) {
    let ready = DictationSettings.fallbackModelReady
    var text = "备引擎 TinyASR 模型：\(ready ? "已就绪" : "未就绪")"
    if let note { text += "\n\(note)" }
    fallbackLabel.text = text
  }

  @objc private func copyFallbackModel() {
    let result = DictationSettings.copyFallbackModelFromBundle()
    refreshFallbackStatus(note: result)
  }

  @objc private func forceFallbackChanged() {
    DictationSettings.forceFallbackEngine = forceFallbackSwitch.isOn
  }

  @objc private func close() { dismiss(animated: true) }

  @objc private func openCorrections() {
    let list = DictationCorrectionListViewController()
    if let nav = navigationController {
      nav.pushViewController(list, animated: true)
    } else {
      let nav = UINavigationController(rootViewController: list)
      present(nav, animated: true)
    }
  }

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

// MARK: - Correction rule list

final class DictationCorrectionListViewController: UITableViewController {
  private var rules: [DictationCorrectionRule] = []

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "听写纠正表"
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .add, target: self, action: #selector(addRule))
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "rule")
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    rules = DictationCorrectionStore.load()
    tableView.reloadData()
  }

  @objc private func addRule() {
    let editor = DictationCorrectionEditViewController(rule: nil) { [weak self] newRule in
      guard let self, let newRule else { return }
      self.rules.append(newRule)
      self.persist()
    }
    navigationController?.pushViewController(editor, animated: true)
  }

  private func persist() {
    do {
      try DictationCorrectionStore.save(rules)
    } catch {
      let alert = UIAlertController(
        title: "保存失败", message: "\(error)", preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "好", style: .default))
      present(alert, animated: true)
    }
    tableView.reloadData()
  }

  override func tableView(
    _ tableView: UITableView, numberOfRowsInSection section: Int
  ) -> Int {
    rules.count
  }

  override func tableView(
    _ tableView: UITableView, cellForRowAt indexPath: IndexPath
  ) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(
      withIdentifier: "rule", for: indexPath)
    let rule = rules[indexPath.row]
    var config = cell.defaultContentConfiguration()
    config.text = rule.correct
    config.secondaryText = rule.wrongs.joined(separator: "、")
    config.secondaryTextProperties.numberOfLines = 0
    cell.contentConfiguration = config
    cell.accessoryType = .disclosureIndicator
    return cell
  }

  override func tableView(
    _ tableView: UITableView, didSelectRowAt indexPath: IndexPath
  ) {
    tableView.deselectRow(at: indexPath, animated: true)
    let index = indexPath.row
    let editor = DictationCorrectionEditViewController(rule: rules[index]) {
      [weak self] edited in
      guard let self else { return }
      if let edited {
        self.rules[index] = edited
      } else {
        self.rules.remove(at: index)
      }
      self.persist()
    }
    navigationController?.pushViewController(editor, animated: true)
  }

  override func tableView(
    _ tableView: UITableView,
    commit editingStyle: UITableViewCell.EditingStyle,
    forRowAt indexPath: IndexPath
  ) {
    guard editingStyle == .delete else { return }
    rules.remove(at: indexPath.row)
    persist()
  }
}

// MARK: - Correction rule editor

/// Edit one rule: correct word + one wrong form per line.
/// Completion receives the edited rule, or nil for delete.
final class DictationCorrectionEditViewController: UIViewController {
  private let correctField = UITextField()
  private let wrongsView = UITextView()
  private let isNew: Bool
  private let completion: (DictationCorrectionRule?) -> Void

  init(
    rule: DictationCorrectionRule?,
    completion: @escaping (DictationCorrectionRule?) -> Void
  ) {
    self.isNew = rule == nil
    self.completion = completion
    super.init(nibName: nil, bundle: nil)
    correctField.text = rule?.correct
    wrongsView.text = rule?.wrongs.joined(separator: "\n")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = isNew ? "新增规则" : "编辑规则"
    view.backgroundColor = .systemBackground
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .save, target: self, action: #selector(save))

    let correctLabel = UILabel()
    correctLabel.text = "正确单词"
    correctLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    correctField.placeholder = "如 SideStore"
    correctField.borderStyle = .roundedRect
    correctField.autocorrectionType = .no
    correctField.autocapitalizationType = .none

    let wrongsLabel = UILabel()
    wrongsLabel.text = "错误听写（每行一个，可多个）"
    wrongsLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    wrongsView.font = .systemFont(ofSize: 16)
    wrongsView.autocorrectionType = .no
    wrongsView.autocapitalizationType = .none
    wrongsView.layer.borderWidth = 0.5
    wrongsView.layer.borderColor = UIColor.separator.cgColor
    wrongsView.layer.cornerRadius = 8
    wrongsView.heightAnchor.constraint(equalToConstant: 160).isActive = true

    let deleteButton = UIButton(type: .system)
    deleteButton.setTitle("删除这条规则", for: .normal)
    deleteButton.setTitleColor(.systemRed, for: .normal)
    deleteButton.isHidden = isNew
    deleteButton.addTarget(self, action: #selector(deleteRule), for: .touchUpInside)

    let stack = UIStackView(arrangedSubviews: [
      correctLabel, correctField, wrongsLabel, wrongsView, deleteButton,
    ])
    stack.axis = .vertical
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
    ])
  }

  @objc private func save() {
    let correct = (correctField.text ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let wrongs = wrongsView.text
      .split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard !correct.isEmpty, !wrongs.isEmpty else {
      let alert = UIAlertController(
        title: "不完整",
        message: "正确单词和至少一个错误听写都要填。",
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "好", style: .default))
      present(alert, animated: true)
      return
    }
    completion(DictationCorrectionRule(correct: correct, wrongs: wrongs))
    navigationController?.popViewController(animated: true)
  }

  @objc private func deleteRule() {
    completion(nil)
    navigationController?.popViewController(animated: true)
  }
}
