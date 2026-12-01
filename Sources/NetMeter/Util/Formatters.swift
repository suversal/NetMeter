import AppKit
import Foundation
import SwiftUI
import os

enum Fmt {
    private static let unitLock = OSAllocatedUnfairLock(initialState: BandwidthUnitFormat.bytesPerSec)

    /// 全局动态带宽单位偏好（线程安全原子锁存储，作用于菜单栏、Popover 峰值/实时速率与进程速率）
    static var activeBandwidthUnit: BandwidthUnitFormat {
        get { unitLock.withLock { $0 } }
        set { unitLock.withLock { $0 = newValue } }
    }

    /// 十进制单位（1 GB = 10^9 B），在 999.5 处平滑升档避免四舍五入产生 "1000 GB"
    static func bytes(_ b: Double) -> String {
        let safe = max(0, b)
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = safe
        var i = 0
        while v >= 999.5 && i < units.count - 1 {
            v /= 1000.0
            i += 1
        }
        if i == 0 {
            return "\(Int(round(v))) B"
        }
        if v < 9.995 {
            return String(format: "%.2f %@", v, units[i])
        } else if v < 99.95 {
            return String(format: "%.1f %@", v, units[i])
        } else {
            return String(format: "%.0f %@", v, units[i])
        }
    }

    static func bytes(_ b: UInt64) -> String {
        bytes(Double(b))
    }

    static func rate(_ bytesPerSec: Double, useBits: Bool = false) -> String {
        if useBits {
            return mbps(bytesPerSec)
        }
        let safe = max(0, bytesPerSec)
        if safe < 1 {
            return "0 B/s"
        }
        return "\(bytes(safe))/s"
    }

    /// 菜单栏与紧凑列表固定格式（自动跟随全局带宽单位 MB/s 或 Mbps，999.5 升档杜绝 "1000 MB/s" 溢出）
    static func menuRate(_ bytesPerSec: Double, unit: BandwidthUnitFormat = Fmt.activeBandwidthUnit) -> String {
        let safe = max(0, bytesPerSec)
        if unit == .bitsPerSec {
            let bits = safe * 8.0
            if bits < 800 {
                return "\(Int(bits)) bps"
            } else if bits < 999_500 {
                let kb = bits / 1_000.0
                return kb < 9.95 ? String(format: "%.1f Kbps", kb) : String(format: "%.0f Kbps", kb)
            } else if bits < 999_500_000 {
                let mb = bits / 1_000_000.0
                return mb < 9.95 ? String(format: "%.1f Mbps", mb) : String(format: "%.0f Mbps", mb)
            } else {
                return String(format: "%.2f Gbps", bits / 1_000_000_000.0)
            }
        }

        if safe < 100 {
            return "\(Int(safe)) B/s"
        }
        let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
        var v = safe
        var i = 0
        while v >= 999.5 && i < units.count - 1 {
            v /= 1000.0
            i += 1
        }
        if i == 0 {
            return "\(Int(v)) B/s"
        }
        if v < 9.95 {
            return String(format: "%.1f %@", v, units[i])
        } else {
            return String(format: "%.0f %@", v, units[i])
        }
    }

    /// IP 隐私打码辅助（如 "114.221.35.88" -> "114.•••.•••.88"，状态文案保持原样）
    static func maskIP(_ ip: String, masked: Bool) -> String {
        guard masked else { return ip }
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let v4Parts = trimmed.split(separator: ".")
        if v4Parts.count == 4, v4Parts.allSatisfy({ UInt8($0) != nil }) {
            return "\(v4Parts[0]).•••.•••.\(v4Parts[3])"
        }
        if trimmed.contains(":") && trimmed.count > 6 {
            let v6Parts = trimmed.split(separator: ":", omittingEmptySubsequences: true)
            if let first = v6Parts.first, let last = v6Parts.last, v6Parts.count >= 2 {
                return "\(first):••••:\(last)"
            }
        }
        return ip
    }

    /// MAC 地址隐私打码辅助（如 "72:22:6D:0D:AF:5B" -> "72:22:••:••:AF:5B"）
    static func maskMAC(_ mac: String, masked: Bool) -> String {
        guard masked else { return mac }
        let parts = mac.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        if parts.count == 6 {
            return "\(parts[0]):\(parts[1]):••:••:\(parts[4]):\(parts[5])"
        }
        return mac
    }

    static func mbps(_ bytesPerSec: Double) -> String {
        let bits = max(0, bytesPerSec) * 8.0
        if bits >= 1_000_000_000 {
            return String(format: "%.2f Gbps", bits / 1_000_000_000)
        } else if bits >= 1_000_000 {
            return String(format: "%.2f Mbps", bits / 1_000_000)
        } else if bits >= 1_000 {
            return String(format: "%.0f Kbps", bits / 1_000)
        } else {
            return String(format: "%.0f bps", bits)
        }
    }

    static func gbString(_ b: UInt64, digits: Int = 3) -> String {
        String(format: "%.\(digits)f", Double(b) / 1_000_000_000.0)
    }

    /// 与昨日同时段对比涨跌幅文本（昨日无数据时返回灰色「暂无昨日对比」，避免橙色误读为告警）
    static func deltaPercentText(today: UInt64, yesterday: UInt64) -> (text: String, isUp: Bool?) {
        if yesterday == 0 {
            return ("暂无昨日对比", nil)
        }
        let diff = (Double(today) - Double(yesterday)) / Double(yesterday) * 100.0
        if abs(diff) < 0.5 {
            return ("持平", nil)
        } else if diff > 0 {
            let capped = min(diff, 999)
            return (String(format: "+%.0f%%", capped), true)
        } else {
            return (String(format: "%.0f%%", diff), false)
        }
    }

    static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let monthKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM"
        return f
    }()

    static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    static let fullDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f
    }()

    static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    static let timeHMSFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static let monthDayHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static let shortStartTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    /// 紧凑最近活跃时间：今日显示「今天 HH:mm」，昨日显示「昨天 HH:mm」，更早显示「MM-dd HH:mm」，兼顾可读性与固定列宽零截断
    static func compactRecentTime(_ timestamp: Int, now: Date = Date()) -> String {
        guard timestamp > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "今天 \(timeHMFormatter.string(from: date))"
        } else if cal.isDateInYesterday(date) {
            return "昨天 \(timeHMFormatter.string(from: date))"
        }
        return shortStartTimeFormatter.string(from: date)
    }

    static func durationText(_ seconds: Int) -> String {
        let s = max(1, seconds)
        if s < 60 {
            return "\(s) 秒"
        } else if s < 3600 {
            let m = s / 60
            let rem = s % 60
            return rem == 0 ? "\(m) 分钟" : "\(m) 分 \(rem) 秒"
        } else {
            let h = s / 3600
            let m = (s % 3600) / 60
            return m == 0 ? "\(h) 小时" : "\(h) 小时 \(m) 分"
        }
    }
}

enum TimeBucket {
    static func startOfMinute(_ date: Date = Date()) -> Int {
        let t = Int(date.timeIntervalSince1970)
        return (t / 60) * 60
    }

    static func startOfHour(_ date: Date = Date()) -> Int {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: date)
        return Int((cal.date(from: comps) ?? date).timeIntervalSince1970)
    }

    static func startOfDay(_ date: Date = Date()) -> Int {
        Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
    }

    static func endOfDay(_ date: Date = Date()) -> Int {
        let start = Calendar.current.startOfDay(for: date)
        let next = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? date
        return Int(next.timeIntervalSince1970)
    }

    /// 计算当前计费周期起止时间（支持 1...31 日，自动兼容平闰年 2 月 28/29 日及大小月月末对齐）
    static func billingCycleRange(now: Date = Date(), startDay: Int) -> (start: Date, end: Date) {
        let requestedDay = min(max(startDay, 1), 31)
        let cal = Calendar.autoupdatingCurrent
        let nowComps = cal.dateComponents([.year, .month, .day], from: now)
        let curDay = nowComps.day ?? 1

        func anchoredDay(in monthDate: Date) -> Date {
            let maxDays = cal.range(of: .day, in: .month, for: monthDate)?.count ?? 28
            var c = cal.dateComponents([.year, .month], from: monthDate)
            c.day = min(requestedDay, maxDays)
            c.hour = 0
            c.minute = 0
            c.second = 0
            return cal.date(from: c) ?? cal.startOfDay(for: monthDate)
        }

        let thisMonthAnchor = anchoredDay(in: now)
        let thisMonthBillingDay = cal.component(.day, from: thisMonthAnchor)
        let cycleStart: Date
        if curDay < thisMonthBillingDay {
            let prevMonth = cal.date(byAdding: .month, value: -1, to: cal.startOfDay(for: now)) ?? now
            cycleStart = anchoredDay(in: prevMonth)
        } else {
            cycleStart = thisMonthAnchor
        }
        let nextMonthRef = cal.date(byAdding: .month, value: 1, to: cycleStart) ?? now
        let cycleEnd = anchoredDay(in: nextMonthRef)
        return (cycleStart, cycleEnd)
    }

    static func startOfMonth(_ date: Date = Date()) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: date)
        let start = cal.date(from: comps) ?? cal.startOfDay(for: date)
        let end = cal.date(byAdding: .month, value: 1, to: start) ?? date
        return (start, end)
    }
}
