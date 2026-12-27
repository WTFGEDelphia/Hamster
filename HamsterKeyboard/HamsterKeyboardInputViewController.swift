//
//  KeyboardInputViewController.swift
//  HamsterKeyboard
//
//  Created by morse on 11/1/2023.
//
//  Stage-0 probe (dev-voice): keyboard memory limit, App Group
//  shared-container read/write under SideStore signing, and
//  WKWebView getUserMedia microphone capture. Results are shown
//  in a probe bar at the top of the keyboard; tapping the bar
//  runs the microphone test. Probe code is temporary and will
//  be replaced by the real dictation UI in stage 2.
//

import Darwin
import HamsterKeyboardKit
import HamsterKit
import UIKit
import WebKit

public class HamsterKeyboardInputViewController: KeyboardInputViewController,
  WKScriptMessageHandler, WKUIDelegate
{
  private let probeLabel = UILabel()
  private var webView: WKWebView?

  override public func viewDidLoad() {
    super.viewDidLoad()
    probeLabel.font = .systemFont(ofSize: 11)
    probeLabel.numberOfLines = 3
    probeLabel.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.9)
    probeLabel.textColor = .black
    probeLabel.isUserInteractionEnabled = true
    probeLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(probeLabel)
    NSLayoutConstraint.activate([
      probeLabel.topAnchor.constraint(equalTo: view.topAnchor),
      probeLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      probeLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      probeLabel.heightAnchor.constraint(equalToConstant: 44),
    ])
    // UILabel gesture recognizers do not reliably receive taps in
    // the keyboard view hierarchy; overlay a transparent button.
    let tapButton = UIButton(type: .custom)
    tapButton.backgroundColor = .clear
    tapButton.translatesAutoresizingMaskIntoConstraints = false
    tapButton.addTarget(self, action: #selector(runMicProbe), for: .touchUpInside)
    view.addSubview(tapButton)
    NSLayoutConstraint.activate([
      tapButton.topAnchor.constraint(equalTo: probeLabel.topAnchor),
      tapButton.leadingAnchor.constraint(equalTo: probeLabel.leadingAnchor),
      tapButton.trailingAnchor.constraint(equalTo: probeLabel.trailingAnchor),
      tapButton.bottomAnchor.constraint(equalTo: probeLabel.bottomAnchor),
    ])
    view.bringSubviewToFront(tapButton)
    refreshProbe(mic: "auto mic test in 2s, speak now")
    // Probe bar sits outside the keyboard view's touchable area,
    // so run the mic test automatically instead of relying on taps.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      self?.runMicProbe()
    }
  }

  private func refreshProbe(mic: String) {
    let availMB = Double(os_proc_available_memory()) / 1_048_576
    var group = "group:?"
    if let dir = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: HamsterConstants.appGroupName)
    {
      let probeFile = dir.appendingPathComponent("stage0-probe.txt")
      let fromApp = (try? String(contentsOf: probeFile, encoding: .utf8)) ?? "no-app-write"
      let kbFile = dir.appendingPathComponent("stage0-probe-kb.txt")
      let kbWrite =
        (try? "kb \(Date())".write(to: kbFile, atomically: true, encoding: .utf8)) != nil
      group = "group:OK app=[\(fromApp)] kbWrite=\(kbWrite)"
    } else {
      group = "group:NIL container"
    }
    probeLabel.text = String(
      format: "avail %.0fMB fullAccess=%@\n%@\nmic: %@", availMB,
      hasFullAccess ? "Y" : "N", group, mic)
  }

  @objc private func runMicProbe() {
    refreshProbe(mic: "starting…")
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.userContentController.add(self, name: "probe")
    let wv = WKWebView(frame: CGRect(x: 0, y: 44, width: 2, height: 2), configuration: config)
    wv.uiDelegate = self
    view.addSubview(wv)  // must stay in window or WebKit throttles it
    webView = wv
    let html = """
      <script>
      navigator.mediaDevices.getUserMedia({audio:true}).then(s=>{
        const ctx=new AudioContext(); const src=ctx.createMediaStreamSource(s);
        const an=ctx.createAnalyser(); src.connect(an);
        const buf=new Uint8Array(an.fftSize); let peak=0, n=0;
        const t=setInterval(()=>{ an.getByteTimeDomainData(buf);
          buf.forEach(v=>{peak=Math.max(peak,Math.abs(v-128))});
          if(++n>=100){ clearInterval(t); s.getTracks().forEach(x=>x.stop());
            webkit.messageHandlers.probe.postMessage('OK peak='+peak+' rate='+ctx.sampleRate); }
        },100);
      }).catch(e=>webkit.messageHandlers.probe.postMessage('ERR '+e.name+' '+e.message));
      </script>
      """
    wv.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
      guard let self, self.webView != nil else { return }
      self.refreshProbe(mic: "ERR timeout no JS callback")
      self.webView?.removeFromSuperview()
      self.webView = nil
    }
  }

  public func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    refreshProbe(mic: "\(message.body)")
    webView?.removeFromSuperview()
    webView = nil
  }

  public func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping (WKPermissionDecision) -> Void
  ) {
    decisionHandler(.grant)
  }
}
