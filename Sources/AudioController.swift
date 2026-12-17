import CoreAudio
import Foundation

struct AQInfo {
    var rate: Double
    var bits: Int
    var channels: Int
    var codec: String
}

/// 给 UI 用的只读快照
struct Snapshot {
    var playing = false
    var source: AQInfo?
    var deviceID: AudioDeviceID = 0
    var deviceName = "—"
    var deviceRate: Double = 0
    var appliedRate: Double?
    var lastChangeNote = ""
    var hint = ""
    var streamAlive = true
    var enabled = true
    var restoreOnStop = true
}

/// 核心状态机：日志事件 → 设备采样率
final class AudioController {

    let work = DispatchQueue(label: "qqratesync.audio")

    /// 状态变化时在主线程回调（刷新菜单栏）
    var onChange: (() -> Void)?

    private var snap = Snapshot()

    // 逻辑状态（只在 work 队列访问）
    private var targetDevice: AudioDeviceID = 0      // 日志中 QQ 音乐实际启动 AudioQueue 的设备
    private var deviceUID: String = ""
    private var desiredRate: Double?                 // 当前曲目要求的采样率
    private var originalRate: [AudioDeviceID: Double] = [:]   // 我们首次改动前各设备的采样率
    private var changedDevices = Set<AudioDeviceID>()
    private var pendingRestore = false
    private var stopSince: Date?
    private var timer: DispatchSourceTimer?
    private var lastEventAt = Date.distantPast

    private let stopGrace: TimeInterval = 4.0

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["autoSwitch": true, "restoreOnStop": true])
        snap.enabled = d.bool(forKey: "autoSwitch")
        snap.restoreOnStop = d.bool(forKey: "restoreOnStop")
    }

    func snapshot() -> Snapshot { work.sync { snap } }

    // MARK: - 生命周期

    func start() {
        work.async { [weak self] in
            guard let self else { return }
            self.refreshDeviceInfo()
            self.scheduleTimer()
            self.emit()
        }
        AppLog.shared.log("控制器启动，自动切换=\(snap.enabled)，停止后恢复=\(snap.restoreOnStop)")
    }

    private func scheduleTimer() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 0.4, repeating: 0.4, leeway: .milliseconds(150))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// 退出前把改过的设备恢复原采样率，避免把系统留在 192k
    func shutdown() {
        work.sync {
            self.restoreIfNeeded(force: true)
            self.timer?.cancel()
            self.timer = nil
        }
    }

    // MARK: - 事件入口（任意线程）

    func handle(_ event: LogEvent) {
        work.async { [weak self] in self?.process(event) }
    }

    func setStreamAlive(_ alive: Bool) {
        work.async { [weak self] in
            guard let self, self.snap.streamAlive != alive else { return }
            self.snap.streamAlive = alive
            AppLog.shared.log(alive ? "日志监听已恢复" : "日志监听不可用，等待恢复…")
            self.emit()
        }
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "autoSwitch")
        work.async { [weak self] in
            guard let self else { return }
            self.snap.enabled = on
            AppLog.shared.log("自动切换 -> \(on ? "开" : "关")")
            if !on {
                self.restoreIfNeeded(force: true)
                self.snap.hint = ""
            } else if self.snap.playing, let s = self.snap.source {
                self.applyRate(s.rate, reason: "重新启用")
            }
            self.emit()
        }
    }

    func setRestoreOnStop(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "restoreOnStop")
        work.async { [weak self] in
            guard let self else { return }
            self.snap.restoreOnStop = on
            AppLog.shared.log("停止后恢复 -> \(on ? "开" : "关")")
            self.emit()
        }
    }

    // MARK: - 事件处理（work 队列）

    private func process(_ event: LogEvent) {
        lastEventAt = Date()
        switch event {
        case let .aqFormat(rate, bits, channels, codec):
            let info = AQInfo(rate: rate, bits: bits, channels: channels, codec: codec)
            snap.source = info
            desiredRate = rate
            AppLog.shared.log("QQ 输出格式: \(LogParser.rateLabelHz(rate)) / \(LogParser.bitsLabel(bits)) / \(channels)ch / \(codec)")
            if snap.enabled {
                applyRate(rate, reason: "曲目格式")
            }
        case let .deviceStart(id, uid):
            if id != targetDevice || uid != deviceUID {
                AppLog.shared.log("QQ 音频输出设备: \(id) \(uid)")
            }
            targetDevice = id
            deviceUID = uid
            if snap.enabled, let d = desiredRate {
                applyRate(d, reason: "设备确认")
            }
        }
        refreshDeviceInfo()
        emit()
    }

    private func resolveTargetDevice() -> AudioDeviceID {
        if targetDevice != 0, AudioUtil.deviceExists(targetDevice) { return targetDevice }
        return AudioUtil.defaultOutputDevice()
    }

    private func applyRate(_ rate: Double, reason: String) {
        let dev = resolveTargetDevice()
        guard dev != 0 else {
            snap.hint = "找不到可用的输出设备"
            return
        }
        let cur = AudioUtil.nominalRate(dev) ?? 0
        if abs(cur - rate) < 0.5 {
            snap.appliedRate = cur
            snap.hint = ""
            return
        }
        guard let target = AudioUtil.nearestSupportedRate(dev, rate) else {
            snap.hint = "无法读取设备支持的采样率"
            return
        }
        if originalRate[dev] == nil { originalRate[dev] = cur }
        let ok = AudioUtil.setNominalRate(dev, target)
        if ok {
            changedDevices.insert(dev)
            pendingRestore = true
            snap.appliedRate = target
            if abs(target - rate) >= 0.5 {
                snap.hint = "设备不支持 \(LogParser.rateLabel(rate))，已改用最接近的 \(LogParser.rateLabel(target))"
            } else {
                snap.hint = ""
            }
            let note = "\(timeString())  \(LogParser.rateLabel(cur)) → \(LogParser.rateLabel(target))（\(reason)）"
            snap.lastChangeNote = note
            AppLog.shared.log("切换采样率: 设备 \(dev) \(LogParser.rateLabel(cur)) → \(LogParser.rateLabel(target))（源 \(LogParser.rateLabel(rate))，\(reason)）")
        } else {
            snap.hint = "切换失败：设备可能正被独占（QQ 音乐“独占输出”会阻止外部切换）"
            AppLog.shared.log("切换失败: 设备 \(dev) → \(LogParser.rateLabel(target))")
        }
    }

    private func tick() {
        let playingNow = AudioUtil.isQQMusicPlayingOutput()
        if playingNow != snap.playing {
            snap.playing = playingNow
            AppLog.shared.log(playingNow ? "QQ 音乐开始输出音频" : "QQ 音乐停止输出音频")
            if playingNow {
                stopSince = nil
                // 有些情况下恢复播放不会重新创建 AudioQueue，这里补一次
                if snap.enabled, let d = desiredRate {
                    applyRate(d, reason: "恢复播放")
                }
            } else {
                stopSince = Date()
            }
            refreshDeviceInfo()
            emit()
        } else if !playingNow, pendingRestore, let s = stopSince, Date().timeIntervalSince(s) > stopGrace {
            if snap.restoreOnStop {
                restoreIfNeeded(force: false)
            }
            pendingRestore = false
            stopSince = nil
            refreshDeviceInfo()
            emit()
        }
    }

    /// 把我们改过的设备恢复为原始采样率
    private func restoreIfNeeded(force: Bool) {
        guard !changedDevices.isEmpty else { return }
        for dev in changedDevices {
            guard let orig = originalRate[dev], AudioUtil.deviceExists(dev) else { continue }
            let cur = AudioUtil.nominalRate(dev) ?? orig
            if abs(cur - orig) > 0.5 {
                let ok = AudioUtil.setNominalRate(dev, orig)
                AppLog.shared.log("恢复采样率: 设备 \(dev) \(LogParser.rateLabel(cur)) → \(LogParser.rateLabel(orig)) ok=\(ok)")
                if ok {
                    snap.lastChangeNote = "\(timeString())  \(LogParser.rateLabel(cur)) → \(LogParser.rateLabel(orig))（恢复）"
                }
            }
        }
        changedDevices.removeAll()
        originalRate.removeAll()
        snap.appliedRate = nil
    }

    private func refreshDeviceInfo() {
        let dev = resolveTargetDevice()
        snap.deviceID = dev
        if dev != 0 {
            snap.deviceName = AudioUtil.deviceName(dev)
            snap.deviceRate = AudioUtil.nominalRate(dev) ?? 0
        }
    }

    private func emit() {
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    private func timeString() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
