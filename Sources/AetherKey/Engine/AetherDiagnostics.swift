import AppKit
import Carbon
import Foundation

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
            "SecureEventInputActive: \(secureInput)",
            "DetectedRemoteDesktopApps: \(runningRemotes.isEmpty ? "none" : runningRemotes.joined(separator: ", "))",
            "Displays (\(screens.count)):",
            screenLines.isEmpty ? "  (none)" : screenLines
        ]
        return lines.joined(separator: "\n")
    }
}
