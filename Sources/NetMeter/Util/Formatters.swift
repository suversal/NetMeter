import Foundation
import SwiftUI
import AppKit

enum Fmt {
    /// 十进制单位（1 GB = 10^9 B），与运营商计费口径一致
    static func bytes(_ b: Double) -> String {
        let safe = max(0, b)
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = safe
        var i = 0
        while v >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        if i == 0 {
            return "\(Int(v)) B"
        }
        if v < 10 {
            return String(format: "%.2f %@", v, units[i])
        } else if v < 100 {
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

    /// 菜单栏紧凑固定格式（避免宽度跳动），如 "1.2 MB/s"、"340 KB/s"、"0 B/s"
    static func menuRate(_ bytesPerSec: Double) -> String {
        let safe = max(0, bytesPerSec)
        if safe < 100 {
            return "\(Int(safe)) B/s"
        }
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var v = safe
        var i = 0
        while v >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        if i == 0 {
            return "\(Int(v)) B/s"
        }
        if v < 10 {
            return String(format: "%.1f %@", v, units[i])
        } else {
            return String(format: "%.0f %@", v, units[i])
        }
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

    /// 与昨日同时段对比涨跌幅文本（昨日无数据时返回灰色「昨日无数据」，避免橙色误读为告警）
    static func deltaPercentText(today: UInt64, yesterday: UInt64) -> (text: String, isUp: Bool?) {
        if yesterday == 0 {
            return ("昨日无数据", nil)
        }
        let diff = (Double(today) - Double(yesterday)) / Double(yesterday) * 100.0
        if abs(diff) < 0.5 {
            return ("持平 0%", nil)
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

    /// 计算当前计费周期起止时间（startDay: 1...28）
    static func billingCycleRange(now: Date = Date(), startDay: Int) -> (start: Date, end: Date) {
        let day = min(max(startDay, 1), 28)
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        let curDay = comps.day ?? 1
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0

        var cycleStart = cal.date(from: comps) ?? cal.startOfDay(for: now)
        if curDay < day {
            cycleStart = cal.date(byAdding: .month, value: -1, to: cycleStart) ?? cycleStart
        }
        let cycleEnd = cal.date(byAdding: .month, value: 1, to: cycleStart) ?? now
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
