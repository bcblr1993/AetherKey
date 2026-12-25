import AppKit

/// Broad host application category used to drive IMK compatibility policies across diverse toolkits.
public enum HostCategory: String, Sendable, Equatable, CaseIterable {
    case standardCocoa
    case officeSuite
    case spreadsheet
    case terminal
    case codeEditor
    case javaIDE
    case browserOrElectron
    case systemOverlay
    case remoteDesktopOrVM
    case customToolkitOrUnknown
}

/// Compatibility capability profile describing how AetherKey interacts with a host application's IMK text client.
public struct HostCompatibilityProfile: Sendable, Equatable {
    public let category: HostCategory
    public let avoidsSurroundingTextQueries: Bool
    public let allowsSyntheticAutoPairEvents: Bool
    public let prefersZeroRangeCaretFallback: Bool
    public let usesElevatedOverlayWindowLevel: Bool

    public init(
        category: HostCategory,
        avoidsSurroundingTextQueries: Bool,
        allowsSyntheticAutoPairEvents: Bool,
        prefersZeroRangeCaretFallback: Bool,
        usesElevatedOverlayWindowLevel: Bool
    ) {
        self.category = category
        self.avoidsSurroundingTextQueries = avoidsSurroundingTextQueries
        self.allowsSyntheticAutoPairEvents = allowsSyntheticAutoPairEvents
        self.prefersZeroRangeCaretFallback = prefersZeroRangeCaretFallback
        self.usesElevatedOverlayWindowLevel = usesElevatedOverlayWindowLevel
    }
}

/// Scene perception engine for automatically adapting input behavior based on host applications.
public final class ContextDetector: Sendable {
    public static let shared = ContextDetector()

    /// Dedicated terminal emulators where input favors raw English and synthetic events are unsafe.
    private let terminalOnlyBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.Warp-Stable",
        "co.zeit.hyper",
        "org.tabby",
        "com.neovide.neovide",
        "com.raphaelamorim.rio"
    ]

    /// Native and Electron-based code editors where auto-English defaults apply while surrounding text queries remain safe.
    private let codeEditorBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed",
        "com.apple.dt.Xcode",
        "com.sublimetext.4",
        "com.exafunction.windsurf",
        "com.google.antigravity"
    ]

    /// Legacy combined set of known terminal emulator and code editor bundle IDs for `isTerminalApp` compatibility.
    /// Note: JetBrains / Java IDEs are intentionally excluded from this set.
    private var terminalBundleIDs: Set<String> {
        terminalOnlyBundleIDs.union(codeEditorBundleIDs)
    }

    private let spreadsheetBundleIDs: Set<String> = [
        "com.microsoft.Excel",
        "com.apple.iWork.Numbers"
    ]

    private let officeSuiteBundleIDs: Set<String> = [
        "com.microsoft.Word",
        "com.microsoft.Powerpoint",
        "com.microsoft.PowerPoint",
        "com.microsoft.Outlook",
        "com.microsoft.onenote.mac",
        "com.kingsoft.wpsoffice.mac"
    ]

    private let systemOverlayBundleIDs: Set<String> = [
        "com.apple.Spotlight",
        "com.raycast.macos",
        "com.runningwithcocoa.Alfred",
        "at.obdev.LaunchBar"
    ]

    private let remoteDesktopExactBundleIDs: Set<String> = [
        "com.apple.ScreenSharing",
        "com.microsoft.rdc.macos",
        "com.microsoft.rdc.osx.beta",
        "com.vmware.fusion",
        "com.utmapp.UTM",
        "com.carriez.flutter_hbb",
        "com.p5sys.jump.mac.viewer",
        "com.todesk.mac"
    ]

    private let remoteDesktopBundlePrefixes: [String] = [
        "com.parallels.desktop.",
        "com.realvnc.",
        "com.anydesk.",
        "com.teamviewer.",
        "com.rustdesk.",
        "com.todesk.",
        "com.oray.sunlogin.",
        "tv.parsec.",
        "com.citrix.",
        "com.jumpdesktop."
    ]

    /// Browser bundle IDs (allow synthetic auto-pair events)
    private let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.brave.Browser",
        "company.thebrowser.Browser", // Arc
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera"
    ]

    /// Electron, IM, and web-canvas collaboration hosts (suppress synthetic auto-pair events)
    private let electronAndIMBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",
        "com.tencent.WeWorkMac",
        "com.tencent.qq",
        "com.electron.lark",
        "com.bytedance.lark",
        "com.alibaba.DingTalkMac",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "notion.id",
        "md.obsidian",
        "com.figma.Desktop",
        "ru.keepcoder.Telegram",
        "com.linear"
    ]

    private let standardCocoaBundleIDs: Set<String> = [
        "com.apple.Notes",
        "com.apple.TextEdit",
        "com.apple.mail",
        "com.apple.MobileSMS",
        "com.apple.iWork.Pages",
        "com.apple.iWork.Keynote",
        "com.apple.finder",
        "com.apple.Preview"
    ]

    /// Resolves the compatibility profile for a given host bundle identifier.
    public func compatibilityProfile(for bundleIdentifier: String?) -> HostCompatibilityProfile {
        guard let bundleId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleId.isEmpty else {
            return HostCompatibilityProfile(
                category: .customToolkitOrUnknown,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: true,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if spreadsheetBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .spreadsheet,
                avoidsSurroundingTextQueries: true,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if officeSuiteBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .officeSuite,
                avoidsSurroundingTextQueries: true,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if terminalOnlyBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .terminal,
                avoidsSurroundingTextQueries: true,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if codeEditorBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .codeEditor,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if bundleId.hasPrefix("com.jetbrains.") || bundleId == "com.google.android.studio" {
            return HostCompatibilityProfile(
                category: .javaIDE,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if systemOverlayBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .systemOverlay,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: true
            )
        }

        if remoteDesktopExactBundleIDs.contains(bundleId)
            || remoteDesktopBundlePrefixes.contains(where: { bundleId.hasPrefix($0) }) {
            return HostCompatibilityProfile(
                category: .remoteDesktopOrVM,
                avoidsSurroundingTextQueries: true,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if browserBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .browserOrElectron,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: true,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if electronAndIMBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .browserOrElectron,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: false,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        if standardCocoaBundleIDs.contains(bundleId) {
            return HostCompatibilityProfile(
                category: .standardCocoa,
                avoidsSurroundingTextQueries: false,
                allowsSyntheticAutoPairEvents: true,
                prefersZeroRangeCaretFallback: true,
                usesElevatedOverlayWindowLevel: false
            )
        }

        return HostCompatibilityProfile(
            category: .customToolkitOrUnknown,
            avoidsSurroundingTextQueries: false,
            allowsSyntheticAutoPairEvents: true,
            prefersZeroRangeCaretFallback: true,
            usesElevatedOverlayWindowLevel: false
        )
    }

    /// Returns whether the host application's IMK text client is known to misbehave,
    /// drop cell edit sessions, or stall when queried via `selectedRange()` / `attributedSubstring(from:)`.
    public func avoidsSurroundingTextQueries(bundleIdentifier: String?) -> Bool {
        compatibilityProfile(for: bundleIdentifier).avoidsSurroundingTextQueries
    }

    /// Returns whether the target application is a terminal or code editor environment.
    public func isTerminalApp(bundleIdentifier: String?) -> Bool {
        guard let bundleId = bundleIdentifier else { return false }
        return terminalBundleIDs.contains(bundleId)
    }

    /// Checks whether the current context should default to English pass-through.
    public func shouldDefaultToEnglish(bundleIdentifier: String?) -> Bool {
        if let bundleId = bundleIdentifier {
            if terminalBundleIDs.contains(bundleId) {
                return true
            }
        }

        if let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            if terminalBundleIDs.contains(frontmost) {
                return true
            }
        }
        return false
    }

    /// Resolves default input mode: user custom rule > terminal/editor auto-English > Chinese.
    public func resolvedDefaultMode(for bundleIdentifier: String?, settings: AetherSettings = .shared) -> InputMode {
        if let bundleId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleId.isEmpty {
            if let custom = settings.appDefaultMode(for: bundleId) {
                switch custom {
                case .english: return .english
                case .chinese: return .chinese
                }
            }
            if settings.isAutoEnglishInTerminalEnabled && isTerminalApp(bundleIdentifier: bundleId) {
                return .english
            }
        }
        return .chinese
    }
}
