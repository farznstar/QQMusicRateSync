# QQMusicRateSync — QQ 音乐（macOS）动态采样率同步

一个常驻菜单栏的伴生应用：**QQ 音乐播什么采样率，系统输出设备就切到什么采样率**。
思路与 Apple Music 的 LosslessSwitcher 相同，只是把「采样率从哪来」换成了 QQ 音乐自己的解码输出日志。

> QQ 音乐 Mac 没有官方插件 SDK，所以「插件」只能做成外部伴生 App（和 LosslessSwitcher 对 Apple Music 的做法一样）。

---

## 1. 为什么 QQ 音乐 Mac 不自己切

实测 QQ 音乐 11.11.1（macOS 27.2）：

- 它自己解码（FLAC/加密缓存 → PCM），再交给 **AudioToolbox 的 AudioQueue** 输出。AudioQueue 的格式 = **曲目的源格式**（例如 `2 ch, 192000 Hz, lpcm 24-bit`）。
- 但 **CoreAudio 输出设备（HAL）的 nominal sample rate 始终是系统当前值**（实测一直停在 44100 Hz）。设备采样率 ≠ 源采样率时，coreaudiod 在中间做采样率转换（SRC）。
- 它虽然有 hog（独占）模式的代码路径，但**不会按曲目动态改设备采样率**。

对比其他软件的做法：

| 软件 | 采样率怎么对上 | 谁改设备采样率 |
|---|---|---|
| foobar2000 (macOS) | 自带 CoreAudio 输出，解码前就知道源格式 | 播放器自己，逐曲设置 |
| Audirvana | 同样自带输出，独占/hog + 整数模式 | 播放器自己，逐曲设置 |
| Apple Music | 播放器不切，只把格式写进系统日志 / Now Playing | 第三方 LosslessSwitcher 解析日志后设置 |
| **QQ 音乐 + 本插件** | 播放器不切；插件解析 QQ 音乐进程的 CoreAudio 日志 | 插件设置设备 `kAudioDevicePropertyNominalSampleRate` |

---

## 2. 工作原理

### 2.1 采样率从哪来（关键）

QQ 音乐进程往 macOS 统一日志里写了 AudioToolbox 的调试信息。播放任意曲目时，`log stream` 可以抓到：

```
QQMusic[...] [com.apple.coreaudio:AQ]    AudioQueueObject: New output; format  2 ch, 192000 Hz, lpcm (0x00000004) 24-bit little-endian signed integer (passthrough? no)
QQMusic[...] [com.apple.coreaudio:AQ]    AudioQueueObject: New output; format  2 ch,  44100 Hz, Int16, interleaved (passthrough? no)
QQMusic[...] [com.apple.coreaudio:aqme]  aqmeio@0x..., device 102 (AppleUSBAudioEngine:HURRICANE:HURRICANE AUDIO:1130000:1), AudioDeviceStart (err 0)
```

- 第 1 行：**曲目的真实解码格式**（采样率、位深、声道、编码）。**有两种写法**（v1.0.1 起都解析）：
  - 无损路径（FLAC 等）：`lpcm (0x00000004) 24-bit ...`
  - 有损/16-bit 路径（MP3/AAC 等，QQ 音乐日常歌单里最常见）：`Int16, interleaved`（没有 `(0x...)` 也没有 `-bit`，位深从编码名尾数取）
- 第 2 行：QQ 音乐这次实际用的输出设备（`device <AudioDeviceID>` + UID）。

插件只订阅这两条：

```
process == "QQMusic" AND subsystem == "com.apple.coreaudio"
AND (eventMessage CONTAINS "New output; format" OR eventMessage CONTAINS "AudioDeviceStart")
```

- 主通道：子进程 `/usr/bin/log stream --style compact --info --debug --predicate ...`（实时，毫秒级）。
- 备用通道：日志流起不来/退出时，自动切到 `OSLogStore` 轮询（同一进程），并每 5 秒尝试恢复日志流。
- 启动时如果 QQ 音乐**已经在播**：先用 `OSLogStore` 回扫最近 300 秒，取最近一条格式 + 设备直接同步（免等下一首）。

### 2.2 怎么切、什么时候恢复

1. 收到 `New output; format` → 解析出源采样率 R、位深 B。
2. 目标设备 = 日志里 `AudioDeviceStart` 报的设备（还没收到时先用系统默认输出）；检查它的
   `kAudioDevicePropertyAvailableNominalSampleRates`：
   - 支持 R → 设 R；
   - 不支持（如蓝牙只到 48k）→ 就近取最接近的可用值并提示。
3. 调 `AudioObjectSetPropertyData(kAudioDevicePropertyNominalSampleRate)`。CoreAudio 这次切换是**异步**的，代码会轮询回读（最长 2 秒）确认真的生效，而不是看返回码就完事。
4. **时序优势**：日志顺序是 `New output`（早）→ `AudioDeviceStart`（晚 10–15ms）。所以在 QQ 的 AudioQueue 真正连上设备**之前**插件就把设备速率改好了——新曲开始这一下基本无感、不打断。
5. **停止检测**：轮询 CoreAudio「进程对象」`kAudioProcessPropertyIsRunningOutput`（`com.tencent.QQMusicMac`），无需任何权限。停止输出超过 4 秒（防抖，避开切歌瞬间的 0.5–0.7 秒 AudioQueue 重建空窗）→ 若开启「停止后恢复」，把设备**恢复成改动前的采样率**。
6. 退出应用（菜单退出 / `kill` / Ctrl-C 都接管了信号）时也会恢复原采样率，不会把系统留在 192k。
7. 自动切换开关关闭时：只检测、菜单显示源格式，不碰设备。

### 2.3 为什么「共享模式 + 设备速率对齐」就够了

设备 nominal rate 设成 R 后，QQ 的 AudioQueue（格式 R / 24-bit 整数）→ HAL 直通，中间那层 `from 192000 Hz to 44100 Hz` 的转换消失；只剩同采样率的 24-bit int → Float32 打包转换（实例日志：`from 2 ch, 192000 Hz, lpcm 24-bit to 2 ch, 192000 Hz, Float32`，采样率没变，不是 SRC）。
**不需要**去抢 hog（独占）。而且实测见 §4.1：hog 反而会让外部切换失效。

---

## 3. 实测记录（本机：MacBook Air M4 / macOS 27.2.1 / 设备 HURRICANE AUDIO @ USB）

测试音为 20 秒 440 Hz 24-bit FLAC（44.1k / 48k / 96k / 192k），用 `open -a QQMusic xxx.flac` 让 QQ 音乐播放，同时用独立进程每 100ms 轮询 `kAudioDevicePropertyNominalSampleRate` 与 QQ 的 `IsRunningOutput`。

| 场景 | 应用日志（秒级时间戳） | 设备轮询结果 | 结论 |
|---|---|---|---|
| 44.1k 设备播 96k 曲目 | `23:33:47.363 输出格式 96000 Hz/24-bit` → `47.424 切换 44.1k→96k` | `47.334 rate=44100` → `48.085 rate=96000, qqOut=1` | ✅ 自动升到 96k |
| 播 192k 曲目 | `23:34:01.833 输出格式 192000 Hz` → `01.897 切换 96k→192k` | `01.768 rate=96000` → `02.568 rate=192000` | ✅ 自动升到 192k |
| 播 44.1k 曲目 | `23:34:16.393 输出格式 44100 Hz` → `16.454 切换 192k→44.1k` | `16.324 rate=192000` → `17.123 rate=44100` | ✅ 自动回落 44.1k |
| 播 192k 时退出 QQ 音乐 | `47.743 停止输出` → `52.204 恢复 192k→44.1k` （4.5s） | `48.680 rate=192000` → `52.874 rate=44100` | ✅ 停止后自动恢复 |
| 正在播 192k 时强杀应用 | `恢复 192k→44.1k ok=true` | `43.071 rate=44100` | ✅ 退出也会恢复 |
| 播放中途才启动插件 | `11.223 输出格式 192000` → `11.276 切换 44.1k→192k` | `13.487 rate=192000` | ✅ 启动回扫生效 |
| 关自动切换后播 96k | `26.210 输出格式 96000 Hz`（无切换行） | 保持 `rate=44100` | ✅ 只检测不动设备 |
| 再打开自动切换并重启插件 | `31.900 切换 44.1k→96k` | `33.506 rate=96000` | ✅ 恢复工作 |

补充观察：

- 切歌时（上一首还在播 → 打开下一首）QQ 会先销毁旧 AudioQueue（`qqOut` 掉 0 约 0.6–0.7s），再建新的；新曲的 `New output` 日志一出来插件立刻设速率，**新曲在正确速率下启动**。
- 若设备速率是"中途"被外部改掉的（例如应用启动补扫时曲目已在播），QQ 的 AudioQueue 会重建一次，约 0.5–0.7 秒静音后继续——这是 CoreAudio 设备切换的固有代价，和 LosslessSwitcher 一样。

---

## 4. 已知限制（都是实测结论，不粉饰）

### 4.1 QQ 音乐自带「独占输出」(hog) 开着时，本插件无法生效
独立实验（自己写进程占住 hog，再让另一进程设采样率）：

- hog 持有期间，`kAudioDevicePropertyHogMode` 对**非持有者**读出来总是 `-1`（macOS 27 行为）；
- 非持有者调 `AudioObjectSetPropertyData(NominalSampleRate)` 返回 `0`（成功），自己回读、甚至读 `kAudioDevicePropertyStreamFormat` 都显示新值——**但 hog 持有者看到的采样率始终是旧值，释放 hog 后也没变**。即被 HAL 静默忽略了。

**所以：请把 QQ 音乐设置里的「独占输出 / hog」关掉，让本插件管采样率。** 共享模式下设备速率对齐后没有采样率转换，音质上和独占等价（只剩系统混音器的浮点求和；系统音量仍有效）。
（QQ 自带独占模式到底做什么、是否会给每个曲目设一次速率，未在其 UI 上实测，上述只是机制层面的结论。）

### 4.2 在线流媒体曲目：路径相同但未用真实账号实测
本地文件 100% 走通。QQ 音乐的在线曲目同样是「自己解密/解码 → AudioQueue」，理论上同样会打印 `New output; format`（测过同一会话里在线曲目暂停时切成本地文件，日志无异常），但**流媒体播放的切换结果需要你播一首歌确认**：播放时看菜单栏是否出现 `96k`/`48k` 之类的文字，或看日志 `~/Library/Logs/QQMusicRateSync/QQMusicRateSync.log` 是否出现 `QQ 输出格式: ...`。

### 4.3 其他
- **蓝牙/只支持 44.1/48k 的设备**：源是 96k 时会就近 clamp（菜单里会显示提示）。这类设备本来也不该硬设。
- **DSD/DoP**：未测试。
- **权限**：不需要「辅助功能」，不需要管理员；只要求当前用户能运行 `/usr/bin/log`（标准用户即可）。备用通道 `OSLogStore` 要求管理员权限（当前用户就是 admin）。
- **资源**：插件只在收到日志行时做一次解析 + 一次属性读写；轮询只有 0.4s 一次的进程对象检查（没有日志行时接近零开销）。

---

## 5. 安装与使用

1. 获取应用：克隆本仓库后在项目目录运行 `./build.sh`（见 §6），生成 `dist/QQMusicRateSync.app`；或到 [Releases](https://github.com/farznstar/QQMusicRateSync/releases) 下载 `QQMusicRateSync-v1.0.1.zip` 解压。
2. 把 `QQMusicRateSync.app` 拖进「应用程序」文件夹，双击打开（ad-hoc 签名；若被 Gatekeeper 拦，右键 → 打开）。
3. 菜单栏出现波形图标；QQ 音乐播放时变成当前源采样率文字（如 `96k`、`192k`）。
4. 点图标可看：
   - 播放状态、源格式（采样率/位深/声道）
   - 输出设备名称与当前采样率
   - 上次切换记录、提示（clamp/失败原因）
   - 开关：**自动切换采样率**、**QQ 停止播放后恢复原采样率**
   - 打开日志文件、退出
5. 开机自启：系统设置 → 通用 → 登录项 → 添加 QQMusicRateSync。
6. 卸载：退出应用 → 删掉 app；偏好与日志在 `~/Library/Preferences/com.yashin.QQMusicRateSync.plist`、`~/Library/Logs/QQMusicRateSync/`（可删）。

---

## 6. 源码结构

```
QQMusicRateSync/
├── build.sh                 # swiftc 直编，arm64 + x86_64 通用二进制，ad-hoc 签名
├── Sources/
│   ├── main.swift           # NSApplication 入口 + SIGTERM/SIGINT 优雅退出
│   ├── AppDelegate.swift    # 状态栏图标 / 菜单 / 开关
│   ├── AudioController.swift# 状态机：日志事件 → 设采样率 / 停止恢复 / 退出恢复
│   ├── AudioUtil.swift      # CoreAudio 封装（设备、支持速率、进程对象运行状态）
│   ├── LogParser.swift      # 从日志行解析格式与设备
│   ├── LogWatcher.swift     # log stream 子进程 + OSLogStore 备用轮询 + 启动回扫
│   └── AppLog.swift         # ~/Library/Logs/QQMusicRateSync/QQMusicRateSync.log
└── dist/QQMusicRateSync.app # 成品（通用二进制）
```

重新构建：`cd QQMusicRateSync && ./build.sh`（只需命令行工具，不需要 Xcode 工程）。

偏好键（`defaults read com.yashin.QQMusicRateSync`）：`autoSwitch`（默认 true）、`restoreOnStop`（默认 true）。

---

## 7. 排障

| 现象 | 检查 |
|---|---|
| 菜单栏只有波形、没变 `96k` | QQ 真的在出声吗？（暂停/停止时不会切）；`~/Library/Logs/QQMusicRateSync/QQMusicRateSync.log` 里有没有 `QQ 输出格式` |
| 有「QQ 输出格式」但没有「切换采样率」 | 设备当前已等于源采样率；或自动切换被关了；或提示里写了 clamp/失败原因 |
| 日志里有「日志流已启动」但一直没内容 | 用 `log show --last 1m --info --debug --predicate 'process == "QQMusic"' \| grep "New output"` 确认系统还在写这些日志（QQ 升级改掉调试输出的话需要更新解析规则） |
| 切了但听感/设备不对 | 看菜单里的设备名与速率是否是你想控制的那个（QQ 输出设备以 `AudioDeviceStart` 日志为准，否则用系统默认输出） |
| 怀疑被独占 | 退出 QQ 音乐里的「独占输出/hog」设置再试（见 §4.1） |
| 中途切歌后采样率不变 | 先确认是 v1.0.1 及以上（v1.0.0 的解析正则只认 `lpcm (0x...) N-bit`，有损曲目的 `Int16, interleaved` 会被丢掉）；再看日志里切歌时间点有没有 `QQ 输出格式: … Int16` |

---

## 8. 更新记录

- **v1.0.1**（2026-12-17）
  - 修复：**中途切歌时采样率不跟随新歌变化**。根因是日志解析正则要求 `codec (0xXXXX) N-bit` 这种无损写法；QQ 音乐播放有损/16-bit 曲目时输出的是 `New output; format  2 ch,  44100 Hz, Int16, interleaved`（无十六进制、无 `-bit`），解析直接返回 nil 被静默丢弃。于是切到 Int16 曲目时插件收不到源格式，设备停在上一首的速率；而随后到达的 `AudioDeviceStart` 还会拿上一首残留的 `desiredRate` 去设一次（实测出现过 44.1k 曲目被设成 96k）。
  - 修复：正则同时接受 `lpcm (0x...) N-bit` 与 `Int16, interleaved` 两类写法；位深从编码名尾部数字兜底（Int16→16、Float32→32）；读不出位深时界面显示 `PCM`。
  - 验证（`.probe/tones/lossy_*.m4a` AAC 测试文件，Int16 路径；全部**中途切歌**）：44.1k→48k→44.1k；96k FLAC→44.1k Int16→192k FLAC；停止后 4s 恢复 44.1k。
- **v1.0.0** 初版：无损路径（FLAC 24-bit lpcm）各场景通过。
