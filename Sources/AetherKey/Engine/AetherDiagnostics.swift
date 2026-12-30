import AppKit
import Carbon
import Darwin
import Foundation
import IOKit
import os
import QuartzCore

/// Inspects macOS Secure Event Input ownership via public IOKit console session metadata so
/// a leaked or background Secure Event Input holder (e.g. Terminal, 1Password, loginwindow)
/// does not break Chinese typing in unrelated foreground applications.
public enum SecureEventInputInspector {
    private struct CacheState {
        var timestamp: TimeInterval = 0
        var ownerPID: pid_t? = nil
    }

    private static let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())

    /// Returns the PID currently holding `kCGSSessionSecureInputPID` in the active console session,
    /// cached briefly to avoid repeated IOKit queries during fast typing.
    public static func secureInputOwnerPID(now: TimeInterval = CACurrentMediaTime()) -> pid_t? {
        if let cached = cacheLock.withLock({ state -> pid_t?? in
            guard state.timestamp > 0, now - state.timestamp < 0.15 else { return nil }
            return state.ownerPID
        }) {
            return cached
        }
        let resolved = queryConsoleSecureInputPID()
        cacheLock.withLock {
            $0.timestamp = now
            $0.ownerPID = resolved
        }
        return resolved
    }

    private static func queryConsoleSecureInputPID() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        guard let unmanaged = IORegistryEntryCreateCFProperty(
            root,
            "IOConsoleUsers" as CFString,
            kCFAllocatorDefault,
            0
        ) else {
            return nil
        }
        guard let users = unmanaged.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }
        for user in users {
            let onConsole = (user["kCGSSessionOnConsoleKey"] as? Bool) ?? true
            guard onConsole else { continue }
            if let num = user["kCGSSessionSecureInputPID"] as? NSNumber {
                let pid = pid_t(num.int32Value)
                if pid > 0 { return pid }
            }
        }
        return nil
    }

    /// Returns true if `pid` equals `ancestorPID` or descends from `ancestorPID` within 4 parent hops
    /// (covering browser WebContent / Chromium Renderer helper processes).
    public static func isProcess(_ pid: pid_t, ownedBy ancestorPID: pid_t) -> Bool {
        guard pid > 0, ancestorPID > 0 else { return false }
        if pid == ancestorPID { return true }
        var current = pid
        for _ in 0..<4 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
            let parent = pid_t(info.pbi_ppid)
            if parent == ancestorPID { return true }
            if parent <= 1 || parent == current { break }
            current = parent
        }
        return false
    }

    /// Pure decision helper suitable for deterministic unit testing.
    public static func isActiveForTargetApp(
        isGlobalSecureEnabled: Bool,
        ownerPID: pid_t?,
        targetAppPID: pid_t?
    ) -> Bool {
        guard isGlobalSecureEnabled else { return false }
        if let ownerPID, let targetAppPID, targetAppPID > 0 {
            return isProcess(ownerPID, ownedBy: targetAppPID)
        }
        return true
    }

    /// Checks whether Secure Event Input is currently held by the frontmost application.
    public static func isActiveForFrontmostApp() -> Bool {
        guard IsSecureEventInputEnabled() else { return false }
        let ownerPID = secureInputOwnerPID()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return isActiveForTargetApp(
            isGlobalSecureEnabled: true,
            ownerPID: ownerPID,
            targetAppPID: frontmostPID
        )
    }
}

/// Generates a 100% privacy-safe local diagnostic report for troubleshooting
/// remote desktop, multi-display, or macOS IMK activation issues.
///
/// Privacy guarantee:
/// - Never includes user-typed text, learned words, clipboard contents, window titles, or user home paths.
public enum AetherDiagnostics {
    private static let knownRemoteDesktopBundleIDs: Set<String> = [
        "com.todesk.mac",
        "com.p5sys.jump.mac.viewer",
        "com.apple.ScreenSharing",
        "com.carriez.flutter_hbb",
        "com.oray.sunlogin.macclient",
        "com.teamviewer.TeamViewer",
        "com.philandro.anydesk",
        "com.realvnc.vncviewer",
        "com.parsec.mac",
        "com.microsoft.rdc.macos"
    ]

    @MainActor
    public static func generateSummary() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? UpdateController.version
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let pid = ProcessInfo.processInfo.processIdentifier
        let settings = AetherSettings.shared
        let coreAvailable = CoreLexiconStore.shared.isAvailable
        let coreCount = CoreLexiconStore.shared.entryCount
        let domainAvailable = DomainLexiconStore.shared.isAvailable
        let learnedWords = UserLexicon.shared.learnedEntryCount
        let learnedBigrams = UserLexicon.shared.learnedBigramCount
        let secureInput = IsSecureEventInputEnabled()
        let secureInputMatchesFrontmost = secureInput && SecureEventInputInspector.isActiveForFrontmostApp()

        let screens = NSScreen.screens
        let screenLines = screens.enumerated().map { idx, scr in
            let vf = scr.visibleFrame
            return "  #\(idx + 1): \(Int(scr.frame.width))x\(Int(scr.frame.height)) visible=(\(Int(vf.origin.x)),\(Int(vf.origin.y)),\(Int(vf.width))x\(Int(vf.height))) scale=\(String(format: "%.1f", scr.backingScaleFactor))"
        }.joined(separator: "\n")

        let runningRemotes = NSWorkspace.shared.runningApplications
            .compactMap(\.bundleIdentifier)
            .filter { knownRemoteDesktopBundleIDs.contains($0) }
            .sorted()

        let lines: [String] = [
            "=== AetherKey 隐私安全诊断摘要 ===",
            "Version: \(version) (Build \(build))",
            "macOS: \(osVersion)",
            "PID: \(pid)",
            "Scheme: \(settings.pinyinScheme.rawValue) | Traditional: \(settings.isTraditionalChineseEnabled) | Fuzzy: \(settings.isFuzzyPinyinEnabled)",
            "CoreLexiconSQLite: \(coreAvailable ? "ready (\(coreCount) entries)" : "fallback")",
            "DomainLexiconSQLite: \(domainAvailable ? "ready (mask=\(settings.enabledDomainLexicons.rawValue))" : "unavailable")",
            "UserLexiconCounts: words=\(learnedWords), bigrams=\(learnedBigrams)",
            "SecureEventInputActive: \(secureInput) (ownerMatchesFrontmost=\(secureInputMatchesFrontmost))",
            "DetectedRemoteDesktopApps: \(runningRemotes.isEmpty ? "none" : runningRemotes.joined(separator: ", "))",
            "Displays (\(screens.count)):",
            screenLines.isEmpty ? "  (none)" : screenLines
        ]
        return lines.joined(separator: "\n")
    }
}
