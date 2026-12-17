import Foundation

/// 极简文件日志：写入 ~/Library/Logs/QQMusicRateSync/QQMusicRateSync.log
final class AppLog {
    static let shared = AppLog()

    let fileURL: URL
    private let queue = DispatchQueue(label: "qqratesync.log")
    private let df: DateFormatter

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/QQMusicRateSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("QQMusicRateSync.log")
        df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

        // 超过 2 MB 轮转一次
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
            let old = dir.appendingPathComponent("QQMusicRateSync.old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: fileURL, to: old)
        }
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
    }

    func log(_ msg: String) {
        let line = "[\(df.string(from: Date()))] \(msg)\n"
        queue.async {
            if let h = try? FileHandle(forWritingTo: self.fileURL) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
            }
        }
    }
}
