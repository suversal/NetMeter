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

    @inline(__always)
    private static func formatOneDecimal(_ value: Double, unit: String) -> String {
        let scaled = Int((value * 10.0).rounded())
        return "\(scaled / 10).\(scaled % 10) \(unit)"
    }

    @inline(__always)
    private static func formatTwoDecimals(_ value: Double, unit: String) -> String {
        let scaled = Int((value * 100.0).rounded())
        let frac = scaled % 100
        return frac < 10 ? "\(scaled / 100).0\(frac) \(unit)" : "\(scaled / 100).\(frac) \(unit)"
    }

    /// 升序 RatePoint 数组按时间阈值二分切片（O(log N) 替代全量 filter 扫描）
    static func sliceRateHistory(_ history: [RatePoint], since cutoff: Date) -> [RatePoint] {
        guard !history.isEmpty else { return [] }
        if history[0].date >= cutoff { return history }
        if history[history.count - 1].date < cutoff { return [] }
        var lo = 0
        var hi = history.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if history[mid].date < cutoff {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return Array(history[lo...])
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
                return kb < 9.95 ? formatOneDecimal(kb, unit: "Kbps") : "\(Int(kb.rounded())) Kbps"
            } else if bits < 999_500_000 {
                let mb = bits / 1_000_000.0
                return mb < 9.95 ? formatOneDecimal(mb, unit: "Mbps") : "\(Int(mb.rounded())) Mbps"
            } else {
                return formatTwoDecimals(bits / 1_000_000_000.0, unit: "Gbps")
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
            return formatOneDecimal(v, unit: units[i])
        } else {
            return "\(Int(v.rounded())) \(units[i])"
        }
    }

    /// 统一主/副双单位速率文案（确保 MB/s 与 Mbps 全局切换时主副单位互为补充、绝不重复显示两遍 Mbps）
    static func primaryAndSecondaryRate(
        _ bytesPerSec: Double,
        unit: BandwidthUnitFormat = Fmt.activeBandwidthUnit
    ) -> (primary: String, secondary: String) {
        if unit == .bitsPerSec {
            return (menuRate(bytesPerSec, unit: .bitsPerSec), rate(bytesPerSec, useBits: false))
        } else {
            return (menuRate(bytesPerSec, unit: .bytesPerSec), mbps(bytesPerSec))
        }
    }

    private static let ipv4TokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![0-9A-Fa-f:])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![0-9])"#
    )
    private static let ipv6EmbeddedRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:\[[0-9A-Fa-f:.%]+\](?::\d{1,5})?(?:/\d{1,3})?)|(?:(?:(?<![0-9A-Za-z])[0-9A-Fa-f]{1,4}:|::)[0-9A-Fa-f:.%]*(?:/\d{1,3})?)"#
    )
    private static let macTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![0-9A-Fa-f:])([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2}):([0-9A-Fa-f]{1,2})(?![0-9A-Fa-f:])"#
    )

    private static func maskStandaloneIPv6Token(_ token: String) -> String? {
        guard token.contains(":") else { return nil }
        var prefixPart = ""
        var suffixPart = ""
        var core = token

        // 支持 [2001:db8::1]:443
        if core.hasPrefix("["), let closeIdx = core.firstIndex(of: "]") {
            prefixPart = "["
            suffixPart = String(core[closeIdx...])
            core = String(core[core.index(after: core.startIndex)..<closeIdx])
        } else if let slashIdx = core.firstIndex(of: "/") {
            // 支持 240e::/48 或 2001:db8::1/64
            suffixPart = String(core[slashIdx...])
            core = String(core[..<slashIdx])
        }

        var zonePart = ""
        if let pctIdx = core.firstIndex(of: "%") {
            zonePart = String(core[pctIdx...])
            core = String(core[..<pctIdx])
        }

        // 处理 ::ffff:114.221.35.88 映射地址
        if core.lowercased().hasPrefix("::ffff:"), core.contains(".") {
            let v4Part = String(core.dropFirst("::ffff:".count))
            let maskedV4 = maskIP(v4Part, masked: true)
            return "\(prefixPart)::ffff:\(maskedV4)\(zonePart)\(suffixPart)"
        }

        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, core, &addr6) == 1 else { return nil }

        let parts = core.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        let maskedCore: String
        if parts.isEmpty {
            maskedCore = "::"
        } else if parts.count == 1 {
            maskedCore = core.hasPrefix("::") ? "::••••:\(parts[0])" : "\(parts[0]):••••"
        } else {
            maskedCore = "\(parts[0]):••••:\(parts[parts.count - 1])"
        }
        return "\(prefixPart)\(maskedCore)\(zonePart)\(suffixPart)"
    }

    /// IP 隐私打码辅助（支持独立 IPv4/IPv6、2001:: 压缩段、::ffff: 映射地址、/24 与 /48 网段、端口后缀及内嵌复合文本）
    static func maskIP(_ ip: String, masked: Bool) -> String {
        guard masked else { return ip }
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "—" else { return ip }

        // 先尝试整串 IPv6（含 CIDR / 端口 / 压缩零段如 2001::、240e::/48）
        if !trimmed.contains(" "), let maskedV6 = maskStandaloneIPv6Token(trimmed) {
            return maskedV6
        }

        var working = ip

        // 1. 先扫描并替换任意位置内嵌的合法 IPv6 片段（支持 =、全角冒号/标点、括号、引号、[] 端口、%zone、/48、::ffff: 映射地址）
        if working.contains(":"), let v6Regex = ipv6EmbeddedRegex {
            let ns = working as NSString
            let matches = v6Regex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: working)
                for m in matches.reversed() {
                    let rawCandidate = ns.substring(with: m.range)
                    if let mv6 = maskStandaloneIPv6Token(rawCandidate) {
                        mutable.replaceCharacters(in: m.range, with: mv6)
                    } else {
                        // 剥离句末英文句点或多余冒号重试（例如 "IPv6: 2001:db8::1."）
                        var coreEnd = rawCandidate.endIndex
                        while coreEnd > rawCandidate.startIndex {
                            let prev = rawCandidate.index(before: coreEnd)
                            let ch = rawCandidate[prev]
                            if ch == "." || (ch == ":" && !rawCandidate[..<coreEnd].hasSuffix("::")) {
                                coreEnd = prev
                            } else {
                                break
                            }
                        }
                        if coreEnd < rawCandidate.endIndex && coreEnd > rawCandidate.startIndex {
                            let stripped = String(rawCandidate[..<coreEnd])
                            let tail = String(rawCandidate[coreEnd...])
                            if let mv6 = maskStandaloneIPv6Token(stripped) {
                                mutable.replaceCharacters(in: m.range, with: "\(mv6)\(tail)")
                            }
                        }
                    }
                }
                working = mutable as String
            }
        }

        // 2. 替换复合文本中的全部合法 IPv4 片段（自动保留 /24、:port、国旗前缀与上下文文案）
        if let regex = ipv4TokenRegex {
            let ns = working as NSString
            let matches = regex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: working)
                for m in matches.reversed() where m.numberOfRanges == 5 {
                    let o1 = ns.substring(with: m.range(at: 1))
                    let o2 = ns.substring(with: m.range(at: 2))
                    let o3 = ns.substring(with: m.range(at: 3))
                    let o4 = ns.substring(with: m.range(at: 4))
                    if UInt8(o1) != nil, UInt8(o2) != nil, UInt8(o3) != nil, UInt8(o4) != nil {
                        mutable.replaceCharacters(in: m.range, with: "\(o1).•••.•••.\(o4)")
                    }
                }
                working = mutable as String
            }
        }

        return maskMAC(working, masked: true)
    }

    /// MAC 地址隐私打码辅助（如 "72:22:6D:0D:AF:5B" -> "72:22:••:••:AF:5B"，同时支持复合文本内嵌 MAC）
    static func maskMAC(_ mac: String, masked: Bool) -> String {
        guard masked else { return mac }
        let trimmed = mac.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        if parts.count == 6, parts.allSatisfy({ $0.count <= 2 && $0.allSatisfy(\.isHexDigit) }) {
            return "\(parts[0]):\(parts[1]):••:••:\(parts[4]):\(parts[5])"
        }
        if let regex = macTokenRegex {
            let ns = mac as NSString
            let matches = regex.matches(in: mac, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: mac)
                for m in matches.reversed() where m.numberOfRanges == 7 {
                    let p1 = ns.substring(with: m.range(at: 1))
                    let p2 = ns.substring(with: m.range(at: 2))
                    let p5 = ns.substring(with: m.range(at: 5))
                    let p6 = ns.substring(with: m.range(at: 6))
                    mutable.replaceCharacters(in: m.range, with: "\(p1):\(p2):••:••:\(p5):\(p6)")
                }
                return mutable as String
            }
        }
        return mac
    }

    /// Wi‑Fi SSID 隐私打码辅助（如 "HomeWiFi_5G" -> "Ho•••5G"）
    static func maskSSID(_ ssid: String, masked: Bool, preservePlaceholders: Bool = true) -> String {
        guard masked, !ssid.isEmpty else { return ssid }
        let trimmed = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        // 导出时即使名称恰好包含“未连接”等界面占位文案，也按真实 SSID 处理。
        if preservePlaceholders && (trimmed.isEmpty || trimmed == "—" || trimmed == "Wi-Fi"
            || trimmed == "Wi‑Fi" || trimmed.contains("未连接")) {
            return ssid
        }
        if trimmed.count <= 2 { return "•••" }
        return "\(trimmed.prefix(1))•••\(trimmed.suffix(1))"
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
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let monthKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM"
        return f
    }()

    static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "M月d日"
        return f
    }()

    static let fullDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f
    }()

    static let timeHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "HH:mm"
        return f
    }()

    static let timeHMSFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static let monthDayHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static let shortStartTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    /// 紧凑最近活跃时间：今日显示「今天 HH:mm」，昨日显示「昨天 HH:mm」，更早显示「MM-dd HH:mm」，兼顾可读性与固定列宽零截断
    static func compactRecentTime(_ timestamp: Int, now: Date = Date()) -> String {
        guard timestamp > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let cal = Calendar.autoupdatingCurrent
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

    /// 从当地日界线按实际经过的秒数取整，和小时图使用同一起点，保留回拨的两个同名小时。
    static func startOfHour(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Int {
        let start = startOfDay(date, calendar: calendar)
        let elapsed = Int(date.timeIntervalSince1970 - Double(start))
        return start + (elapsed / 3600) * 3600
    }

    static func startOfDay(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Int {
        Int(calendar.startOfDay(for: date).timeIntervalSince1970)
    }

    static func endOfDay(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Int {
        let next = calendar.dateInterval(of: .day, for: date)?.end ?? date.addingTimeInterval(86400)
        return Int(next.timeIntervalSince1970)
    }

    /// 从给定的小时边界开始。按当地日历查询时每天重新对齐，兼容只拨动半小时的夏令时。
    static func hourStarts(from start: Int, to end: Int, calendar: Calendar = .autoupdatingCurrent) -> [Int] {
        let date = Date(timeIntervalSince1970: TimeInterval(start))
        guard start == startOfDay(date, calendar: calendar) else {
            return Array(stride(from: start, to: end, by: 3600))
        }
        var result: [Int] = []
        var cursor = start
        while cursor < end {
            let dayEnd = endOfDay(Date(timeIntervalSince1970: TimeInterval(cursor)), calendar: calendar)
            let limit = dayEnd > cursor ? min(end, dayEnd) : end
            result.append(contentsOf: stride(from: cursor, to: limit, by: 3600))
            cursor = limit
        }
        return result
    }

    /// 枚举当日全部真实物理小时桶（平日在 24 个，夏令时春进 23 个、秋退 25 个且重复小时自动标注 `01:00+`）
    static func hoursInDay(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> [(hourTs: Int, label: String)] {
        let dayStart = startOfDay(date, calendar: calendar)
        let dayEnd = endOfDay(date, calendar: calendar)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = calendar.timeZone
        fmt.dateFormat = "HH:mm"

        var seenLabels = Set<String>()
        var out: [(Int, String)] = []
        for cur in hourStarts(from: dayStart, to: dayEnd, calendar: calendar) {
            let rawLabel = fmt.string(from: Date(timeIntervalSince1970: TimeInterval(cur)))
            let finalLabel = seenLabels.insert(rawLabel).inserted ? rawLabel : "\(rawLabel)+"
            out.append((cur, finalLabel))
        }
        return out
    }

    /// 计算当前计费周期起止时间（支持 1...31 日，自动兼容平闰年 2 月 28/29 日及大小月月末对齐）
    static func billingCycleRange(now: Date = Date(), startDay: Int, calendar: Calendar = .autoupdatingCurrent) -> (start: Date, end: Date) {
        let requestedDay = min(max(startDay, 1), 31)
        let cal = calendar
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

    static func startOfMonth(_ date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> (start: Date, end: Date) {
        let cal = calendar
        let comps = cal.dateComponents([.year, .month], from: date)
        let start = cal.date(from: comps) ?? cal.startOfDay(for: date)
        let end = cal.date(byAdding: .month, value: 1, to: start) ?? date
        return (start, end)
    }
}
