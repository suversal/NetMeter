import AppKit
import CoreGraphics
import Foundation
import IOKit

/// A3 无人值守（用户空闲/系统休眠）状态检测器
/// 兼容 macOS 屏幕共享（Screen Sharing / 无头 Mac mini 物理显示器休眠但远程键鼠活跃）：
/// 只要最近 HID 输入间隔 secondsIdle() < 阈值，一律判定为「有人值守（非空闲）」，杜绝屏幕共享下误记无人值守上传。
final class IdleDetector: @unchecked Sendable {
    static let shared = IdleDetector()

    private let lock = NSLock()
    private var isSystemSleeping = false
    private var cliOverrideSeconds: Int? = nil

    private init() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--debug-idle-seconds"),
           idx + 1 < args.count,
           let val = Int(args[idx + 1]), val > 0 {
            cliOverrideSeconds = val
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setSystemSleeping(true)
        }
        wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setSystemSleeping(false)
        }
    }

    private func setSystemSleeping(_ val: Bool) {
        lock.lock()
        isSystemSleeping = val
        lock.unlock()
    }

    /// 同时读取 CoreGraphics 会话事件与 IOHIDSystem HIDIdleTime，取较小值以完整覆盖本地键鼠与远程屏幕共享输入
    func secondsIdle() -> TimeInterval {
        let cgSec = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
        let ioSec = Self.ioHIDIdleSeconds()
        if let ioSec, ioSec >= 0 {
            if cgSec.isFinite && cgSec >= 0 {
                return min(cgSec, ioSec)
            }
            return ioSec
        }
        return (cgSec.isFinite && cgSec >= 0) ? cgSec : 0
    }

    private static func ioHIDIdleSeconds() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let num = prop as? NSNumber {
            return TimeInterval(num.uint64Value) / 1_000_000_000.0
        }
        return nil
    }

    func isUserIdle(thresholdSeconds: Int) -> Bool {
        lock.lock()
        let sleeping = isSystemSleeping
        let overrideSec = cliOverrideSeconds
        lock.unlock()

        let effectiveThreshold = TimeInterval(max(3, overrideSec ?? thresholdSeconds))
        let idleSec = secondsIdle()

        // 核心准则（修复 V2）：只要最近 HID 输入未达阈值（包括通过屏幕共享远程操作），绝不判定为空闲
        if idleSec < effectiveThreshold {
            if sleeping && idleSec >= 5 {
                return true
            }
            return false
        }
        return true
    }
}
