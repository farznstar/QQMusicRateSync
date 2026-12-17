import CoreAudio
import Foundation

/// CoreAudio 薄封装：只读/写本项目需要的属性
enum AudioUtil {

    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func getUInt32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let st = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v)
        return st == noErr ? v : nil
    }

    static func getCFString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cf)
        if st == noErr, let s = cf { return s.takeRetainedValue() as String }
        return nil
    }

    // MARK: - 设备

    static func defaultOutputDevice() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &dev)
        return st == noErr ? dev : 0
    }

    static func deviceExists(_ dev: AudioDeviceID) -> Bool {
        guard dev != 0 else { return false }
        return (getUInt32(dev, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    static func deviceName(_ dev: AudioDeviceID) -> String {
        getCFString(dev, kAudioObjectPropertyName) ?? "设备 \(dev)"
    }

    static func nominalRate(_ dev: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let st = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &rate)
        return st == noErr ? rate : nil
    }

    static func supportedRanges(_ dev: AudioDeviceID) -> [AudioValueRange] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let n = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: n)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ranges) == noErr else { return [] }
        return ranges
    }

    /// 设备支持则原样返回；否则返回最接近的可用采样率（把连续区间按 clamp 处理）
    static func nearestSupportedRate(_ dev: AudioDeviceID, _ rate: Double) -> Double? {
        let ranges = supportedRanges(dev)
        if ranges.isEmpty { return nil }
        for r in ranges where rate >= r.mMinimum - 0.5 && rate <= r.mMaximum + 0.5 {
            return rate
        }
        var best: Double?
        for r in ranges {
            let cand = min(max(rate, r.mMinimum), r.mMaximum)
            if best == nil || abs(cand - rate) < abs(best! - rate) { best = cand }
        }
        return best
    }

    /// 设置设备标称采样率；CoreAudio 的切换是异步的，这里轮询回读确认（最长 2 秒）
    static func setNominalRate(_ dev: AudioDeviceID, _ rate: Double) -> Bool {
        var r = rate
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
        if st != noErr { return false }
        for _ in 0..<40 {
            usleep(50_000)
            if let cur = nominalRate(dev), abs(cur - rate) < 0.5 { return true }
        }
        return false
    }

    // MARK: - QQ 音乐是否正在输出音频

    static let qqBundleID = "com.tencent.QQMusicMac"

    /// 通过 CoreAudio 的「进程对象」判断 QQ 音乐此刻是否正在向某个设备输出音频（无需任何权限）
    static func isQQMusicPlayingOutput() -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let n = Int(size) / MemoryLayout<AudioObjectID>.size
        var objs = [AudioObjectID](repeating: 0, count: n)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &objs) == noErr else { return false }
        var playing = false
        for o in objs {
            guard let bundle = getCFString(o, kAudioProcessPropertyBundleID), bundle == qqBundleID else { continue }
            if (getUInt32(o, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0 { playing = true }
        }
        return playing
    }
}
