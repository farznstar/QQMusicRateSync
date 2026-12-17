import CoreAudio
import Foundation
import OSLog

/// 监听 QQ 音乐进程写入统一日志的 AudioToolbox 记录。
/// 主通道：子进程 `/usr/bin/log stream`（实时、毫秒级）。
/// 备用通道：OSLogStore 轮询（仅当日志流无法启动/退出时启用）。
final class LogWatcher {

    static let predicate = "process == \"QQMusic\" AND subsystem == \"com.apple.coreaudio\" AND (eventMessage CONTAINS \"New output; format\" OR eventMessage CONTAINS \"AudioDeviceStart\")"

    var onEvent: ((LogEvent) -> Void)?
    var onAliveChanged: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "qqratesync.logwatch")
    private var process: Process?
    private var buffer = Data()
    private var stopped = false
    private var monitor: DispatchSourceTimer?
    private var streamAlive = true
    private var lastLaunchAt = Date.distantPast
    private var fallbackLoggedOnce = false
    // 备用通道去重
    private var seenKeys = Set<String>()

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            // 启动瞬间：如果 QQ 音乐已经在播，先从系统日志里补一次最近的状态
            if AudioUtil.isQQMusicPlayingOutput() {
                self.pollOSLogStore(window: 300.0, latestOnly: true)
            }
            self.launchStream()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.monitorTick() }
            t.resume()
            self.monitor = t
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.monitor?.cancel()
            self.monitor = nil
            if let p = self.process, p.isRunning { p.terminate() }
            self.process = nil
        }
    }

    // MARK: - log stream

    private func launchStream() {
        lastLaunchAt = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--info", "--debug", "--predicate", Self.predicate]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            self?.queue.async { self?.ingest(d) }
        }
        p.terminationHandler = { [weak self] proc in
            self?.queue.async {
                guard let self, !self.stopped else { return }
                if self.process === proc { self.process = nil }
                AppLog.shared.log("log stream 退出 (status \(proc.terminationStatus), reason \(proc.terminationReason.rawValue))，改用轮询并在稍后重试")
                self.willChangeAlive(false)
            }
        }
        do {
            try p.run()
            process = p
            buffer.removeAll()
            AppLog.shared.log("日志流已启动 pid=\(p.processIdentifier)")
            willChangeAlive(true)
        } catch {
            AppLog.shared.log("无法启动 log stream: \(error.localizedDescription)")
            willChangeAlive(false)
        }
    }

    private func willChangeAlive(_ alive: Bool) {
        if streamAlive != alive {
            streamAlive = alive
            DispatchQueue.main.async { [weak self] in self?.onAliveChanged?(alive) }
        }
    }

    private func ingest(_ data: Data) {
        buffer.append(data)
        while let idx = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            handle(line: line)
        }
        // 防止无换行的超长垃圾数据堆积
        if buffer.count > 1_000_000 { buffer.removeAll() }
    }

    private func handle(line: String) {
        guard let ev = LogParser.parse(line) else { return }
        onEvent?(ev)
    }

    // MARK: - 看门狗 + 备用通道

    private func monitorTick() {
        guard !stopped else { return }
        if streamAlive {
            // 流健康时不做任何事
            return
        }
        // 尝试重新拉起 log stream（最多每 5 秒一次）
        if process == nil, Date().timeIntervalSince(lastLaunchAt) > 5.0 {
            launchStream()
        }
        pollOSLogStore()
    }

    private func pollOSLogStore(window: TimeInterval = 3.0, latestOnly: Bool = false) {
        do {
            let store = try OSLogStore.local()
            let pos = store.position(date: Date().addingTimeInterval(-window))
            // 用谓词在系统侧过滤，避免扫全量日志（300 秒全量可达几十万条）
            let pred = NSPredicate(format: "process == %@ AND subsystem == %@", "QQMusic", "com.apple.coreaudio")
            let entries = try store.getEntries(at: pos, matching: pred)
            var found: [(Date, String)] = []
            for case let e as OSLogEntryLog in entries {
                guard e.process == "QQMusic", e.subsystem == "com.apple.coreaudio" else { continue }
                let msg = e.composedMessage
                if msg.contains("New output; format") || msg.contains("AudioDeviceStart") {
                    found.append((e.date, msg))
                }
            }
            found.sort { $0.0 < $1.0 }
            var parsed: [(Date, LogEvent)] = []
            for (d, msg) in found {
                let key = "\(d.timeIntervalSince1970)|\(msg.prefix(120))"
                if seenKeys.contains(key) { continue }
                seenKeys.insert(key)
                if let ev = LogParser.parse(msg) { parsed.append((d, ev)) }
            }
            if seenKeys.count > 1000 { seenKeys.removeAll() }

            if latestOnly {
                // 启动补扫：只取最近一条设备与格式，避免把历史曲目逐个回放
                if let d = parsed.last(where: { if case .deviceStart = $0.1 { return true } else { return false } }) {
                    onEvent?(d.1)
                }
                if let f = parsed.last(where: { if case .aqFormat = $0.1 { return true } else { return false } }) {
                    onEvent?(f.1)
                }
            } else {
                for (_, ev) in parsed { onEvent?(ev) }
            }
        } catch {
            if !fallbackLoggedOnce {
                fallbackLoggedOnce = true
                AppLog.shared.log("OSLogStore 轮询不可用: \(error.localizedDescription)")
            }
        }
    }
}
