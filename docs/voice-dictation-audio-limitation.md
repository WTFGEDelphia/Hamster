# 语音听写音频限制：音乐暂停后不自动恢复

状态：已接受（fei 裁决，2026-12-28）。后续跟踪社区优化与苹果官方解决方案。

## 现象

仓键盘听写时，正在播放的音乐（洛雪音乐、Apple 音乐，蓝牙耳机）被暂停；
听写结束后音乐不自动恢复，需手动点播放。Apple 自带听写则把音乐压低
（duck）继续播放，结束后音量自动回升——第三方键盘借麦路径做不到。

## 根因

键盘扩展无直接麦克风权限，录音靠隐藏 WKWebView 的 getUserMedia 借麦。
打断音乐的是 WebKit 自有的 audio session：`.playAndRecord` + `.videoChat`、
无 `.mixWithOthers`，且结束时不带 `.notifyOthersOnDeactivation` 停用；
没有 API 可以配置 WebKit 的 session（Hex PR #2151 核实）。

Apple 官方文档：`notifyOthersOnDeactivation` 只让「被你的 session 打断」的
会话恢复。打断方是 WebKit 而非键盘，键盘发恢复通知系统不认，音乐不恢复。
duckOthers 同理：键盘 session 的 duck 作用不到 WebKit 的打断上。

## 实测证据（fei 真机，2026-12-28，蓝牙耳机）

两轮策略均证伪，诊断标记显示通知确实发出、音乐仍不恢复：

1. non-mixable 暂停 + 夺回 + notify 恢复（OpenWhispr PR #3589 机制）：
   状态条 `恢复:已通知 try=1(other=Y,rel=Y)`，洛雪/Apple 音乐均不恢复。
2. duckOthers 压低音量：状态条 `duck:已释放 try=1(other=Y,rel=Y)`，
   音乐仍暂停不恢复。

## 社区与官方现状

- Hex（anomalyco/hex，同为 WKWebView 借麦）issue #3610 仍 open：
  Apple Music 听写后保持暂停，其恢复脉冲真机无效。
  https://github.com/anomalyco/hex/issues/3610
- Hex PR #2151 / #3505：WebKit session 形态与恢复脉冲的实现与局限。
  https://github.com/anomalyco/hex/pull/2151
  https://github.com/anomalyco/hex/pull/3505
- Hex workaround「Keep mic warm」：主 App 后台保活 playAndRecord 会话，
  音乐可继续播，代价是空间音频降级、橙色麦克风指示常亮。
- OpenWhispr：蓝牙路由时跳主 App 后台录音，不走键盘借麦。
- Apple 文档 notifyOthersOnDeactivation：
  https://developer.apple.com/documentation/avfaudio/avaudiosession/setactiveoptions/notifyothersondeactivation

## 当前处理

接受限制。代码不假装暂停/duck/恢复：录音器不激活原生 audio session，
只保留中断时已录部分识别、通话中拦截、路由变化明示。
主 App 语音听写页已注明该限制。

## 后续路径

1. 跟踪 Hex #3610 与 WebKit/Apple 是否开放 session 配置 API 或修复恢复语义。
2. 若限制不可接受，备选第 2 档：主 App 后台保活原生录音（AVAudioEngine +
   duckOthers），像 Apple 听写那样压低音乐；工程量大，另行决策。
