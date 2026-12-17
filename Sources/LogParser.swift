import CoreAudio
import Foundation

/// 从 QQ 音乐进程的系统日志里解析出的两类事件
enum LogEvent {
    /// AudioToolbox 的 AudioQueue 被创建：format N ch, R Hz, codec (0x....) B-bit ...
    case aqFormat(rate: Double, bits: Int, channels: Int, codec: String)
    /// AudioQueue 在某个输出设备上启动：device <id> (<uid>), AudioDeviceStart
    case deviceStart(id: AudioDeviceID, uid: String)
}

enum LogParser {
    // 24-bit / 无损路径（FLAC 等解码为 lpcm）：
    //   New output; format  2 ch,  96000 Hz, lpcm (0x00000004) 24-bit little-endian signed integer (passthrough? no)
    // 16-bit / 有损曲目路径（MP3/AAC 等解码为 Int16，QQ 音乐真实歌单里最常见）：
    //   New output; format  2 ch,  44100 Hz, Int16, interleaved (passthrough? no)
    // 两种格式都没有 FourCC 十六进制或 "-bit" 字段，必须各自可选
    private static let newOutputRegex = try! NSRegularExpression(
        pattern: #"New output; format\s+(\d+)\s+ch,\s*([0-9.]+)\s+Hz,\s*([A-Za-z0-9_]+)(?:\s*\(0x[0-9a-fA-F]+\))?(?:\s*(\d+)-bit)?"#)

    // ..., device 102 (AppleUSBAudioEngine:HURRICANE:HURRICANE AUDIO:1130000:1), AudioDeviceStart (err 0)
    private static let deviceStartRegex = try! NSRegularExpression(
        pattern: #"device\s+(\d+)\s+\(([^)]*)\)\s*,\s*AudioDeviceStart"#)

    static func parse(_ line: String) -> LogEvent? {
        if line.contains("New output; format") {
            let ns = line as NSString
            if let m = newOutputRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let channels = Int(ns.substring(with: m.range(at: 1))) ?? 0
                let rate = Double(ns.substring(with: m.range(at: 2))) ?? 0
                let codec = ns.substring(with: m.range(at: 3))
                var bits = 0
                if m.range(at: 4).location != NSNotFound {
                    bits = Int(ns.substring(with: m.range(at: 4))) ?? 0
                }
                if bits == 0 {
                    // Int16 / Int24 / Float32 这类编码名自带位深
                    let trailing = String(codec.reversed().prefix { $0.isASCII && $0.isNumber }.reversed())
                    bits = Int(trailing) ?? 0
                }
                if rate > 0 { return .aqFormat(rate: rate, bits: bits, channels: channels, codec: codec) }
            }
            return nil
        }
        if line.contains("AudioDeviceStart") {
            let ns = line as NSString
            if let m = deviceStartRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                guard let id = UInt32(ns.substring(with: m.range(at: 1))) else { return nil }
                let uid = ns.substring(with: m.range(at: 2))
                return .deviceStart(id: AudioDeviceID(id), uid: uid)
            }
        }
        return nil
    }

    /// 统一限速/格式化的工具
    static func rateLabel(_ r: Double) -> String {
        if abs(r - r.rounded()) < 0.01 {
            let v = Int(r.rounded())
            if v % 1000 == 0 { return "\(v / 1000)k" }
            // 44100 → 44.1k, 88200 → 88.2k
            let k = Double(v) / 1000.0
            return String(format: "%.1fk", k)
        }
        return String(format: "%.1f", r)
    }

    /// 位深文案；个别格式（如未知 codec）读不出位深时退回 PCM
    static func bitsLabel(_ bits: Int) -> String {
        bits > 0 ? "\(bits)-bit" : "PCM"
    }

    static func rateLabelHz(_ r: Double) -> String {
        if abs(r - r.rounded()) < 0.01 { return "\(Int(r.rounded())) Hz" }
        return String(format: "%.1f Hz", r)
    }
}
