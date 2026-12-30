import AppKit
import SwiftUI
import QuartzCore

/// Observable state model powering CandidatePanel UI.
public final class CandidateState: ObservableObject, @unchecked Sendable {
    @Published public var inputString: String = ""
    @Published public var displayPinyin: String = ""
    @Published public var mode: InputMode = .chinese
    @Published public var viewMode: CandidateViewMode = .paging
    @Published public var candidates: [Candidate] = []
    @Published public var selectedIndex: Int = 0
    @Published public var currentPage: Int = 1
    @Published public var totalPages: Int = 1
    @Published public var isVisible: Bool = false
    @Published public var viewportWidth: CGFloat? = nil
    @Published public var isTraditional: Bool = false {
        didSet { if !isSyncingFromSettings { hasManualTraditionalOverride = true } }
    }
    @Published public var layoutOrientation: CandidateLayoutOrientation = .horizontal {
        didSet { if !isSyncingFromSettings { hasManualLayoutOverride = true } }
    }
    @Published public var fontSize: CGFloat = 15 {
        didSet { if !isSyncingFromSettings { hasManualFontSizeOverride = true } }
    }

    private var isSyncingFromSettings = false
    private var hasManualTraditionalOverride = false
    private var hasManualLayoutOverride = false
    private var hasManualFontSizeOverride = false

    public var onCandidateAction: ((Int, CandidateAction) -> Void)?
    public var isCandidatePinned: ((Int) -> Bool)?
    public var onSelectCandidate: ((Int) -> Void)?
    public var onToggleViewMode: (() -> Void)?
    public var onPageDelta: ((Int) -> Void)?

    public init() {}

    fileprivate func syncFromSettings(_ settings: AetherSettings = .shared) {
        isSyncingFromSettings = true
        defer { isSyncingFromSettings = false }
        if !hasManualTraditionalOverride && isTraditional != settings.isTraditionalChineseEnabled {
            isTraditional = settings.isTraditionalChineseEnabled
        }
        if !hasManualLayoutOverride && layoutOrientation != settings.candidateLayoutOrientation {
            layoutOrientation = settings.candidateLayoutOrientation
        }
        if !hasManualFontSizeOverride && fontSize != settings.candidateFontSize {
            fontSize = settings.candidateFontSize
        }
    }
}

/// Keep the view mounted so measuring the next frame never sees an empty transition.
public struct CandidatePanelRootView: View {
    @ObservedObject public var state: CandidateState

    public init(state: CandidateState) { self.state = state }

    public var body: some View {
        CandidateListView(
            inputString: state.inputString,
            displayPinyin: state.displayPinyin,
            mode: state.mode,
            viewMode: state.viewMode,
            candidates: state.candidates,
            selectedIndex: state.selectedIndex,
            currentPage: state.currentPage,
            totalPages: state.totalPages,
            onSelectCandidate: state.onSelectCandidate,
            onToggleViewMode: state.onToggleViewMode,
            onPageDelta: state.onPageDelta,
            onCandidateAction: state.onCandidateAction,
            isCandidatePinned: state.isCandidatePinned,
            viewportWidth: state.viewportWidth,
            isTraditional: state.isTraditional,
            layoutOrientation: state.layoutOrientation,
            fontSize: state.fontSize
        )
        .transaction { $0.animation = nil }
    }
}

/// IMK hosts may return denormal placeholder rectangles or (0, 0) placeholders instead of an actual caret.
enum CandidateCaretGeometry {
    static func isUsable(_ rect: NSRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.width.isFinite && rect.height.isFinite
            && !(rect.origin.x == 0 && rect.origin.y == 0)
            && abs(rect.origin.x) < 100_000 && abs(rect.origin.y) < 100_000
            && rect.width >= 0 && rect.width < 10_000
            && rect.height >= 1 && rect.height <= 512
    }

    static func normalizedCaretRect(_ rect: NSRect, defaultHeight: CGFloat = 20) -> NSRect? {
        if isUsable(rect) {
            return rect
        }
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.width.isFinite,
              rect.height.isFinite,
              !(rect.origin.x == 0 && rect.origin.y == 0),
              abs(rect.origin.x) >= 1 || abs(rect.origin.y) >= 1,
              abs(rect.origin.x) < 100_000 && abs(rect.origin.y) < 100_000,
              rect.width >= 0 && rect.width < 10_000,
              rect.height >= 0 && rect.height < 1 else {
            return nil
        }
        return NSRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: max(1, defaultHeight))
    }

    static func effectiveWindowLevel(for clientWindowLevel: CGWindowLevel?, elevatedOverlay: Bool = false) -> NSWindow.Level {
        let baseLevel = NSWindow.Level.popUpMenu.rawValue
        let maxLevel = Int(CGWindowLevelForKey(.maximumWindow)) - 1
        if let clientWindowLevel, Int(clientWindowLevel) >= baseLevel {
            return NSWindow.Level(rawValue: min(maxLevel, Int(clientWindowLevel) + 1))
        }
        if elevatedOverlay {
            return NSWindow.Level(rawValue: min(maxLevel, baseLevel + 1))
        }
        return .popUpMenu
    }
}

/// Anchor to the composition start on the current line; only re-anchor on line wraps or screen changes.
struct CandidatePanelPlacement {
    private(set) var anchor: NSRect?
    private(set) var isAbove: Bool?

    mutating func reset() {
        anchor = nil
        isAbove = nil
    }

    mutating func frame(caret: NSRect, size: NSSize, screen: NSRect) -> NSRect {
        if let previous = anchor {
            let lineChanged = abs(caret.minY - previous.minY) >= max(12, previous.height * 0.6)
            let screenChanged = !screen.insetBy(dx: -32, dy: -32).contains(previous.origin)
            if lineChanged || screenChanged {
                anchor = caret
                isAbove = nil
            }
        } else {
            anchor = caret
        }
        let anchorCaret = anchor ?? caret
        let margin: CGFloat = 8
        let gap: CGFloat = 7
        let width = min(size.width, max(1, screen.width - margin * 2))
        let height = min(size.height, max(1, screen.height - margin * 2))
        if isAbove == nil {
            // Reserve room for two rows at the start, avoiding a side flip on expansion.
            let reservedHeight = max(height, 119)
            let spaceBelow = anchorCaret.minY - screen.minY - gap - margin
            let spaceAbove = screen.maxY - anchorCaret.maxY - gap - margin
            isAbove = spaceBelow < reservedHeight && spaceAbove > spaceBelow
        }
        let y = isAbove == true ? anchorCaret.maxY + gap : anchorCaret.minY - height - gap
        let minX = screen.minX + margin
        let maxX = max(minX, screen.maxX - width - margin)
        let minY = screen.minY + margin
        let maxY = max(minY, screen.maxY - height - margin)
        return NSRect(
            x: min(max(anchorCaret.minX, minX), maxX),
            y: min(max(y, minY), maxY),
            width: width, height: height
        )
    }
}

/// High-performance floating candidate panel conforming to system IME non-activating guidelines.
public final class CandidatePanel: NSPanel, @unchecked Sendable {
    public let state = CandidateState()
    private var hostingView: NSHostingView<CandidatePanelRootView>!
    private var placement = CandidatePanelPlacement()
    private var sessionMinWidth: CGFloat = 0
    private var lastMeasuredViewMode: CandidateViewMode? = nil
    private var lastMeasuredOrientation: CandidateLayoutOrientation? = nil
    private var lastMeasuredFontSize: CGFloat? = nil
    private var presentationGeneration = 0
    private var fadeTimer: Timer?
    private var fadeCompletion: (() -> Void)?

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        state.syncFromSettings()
        setupPanel()
    }

    public override var canBecomeKey: Bool {
        return false
    }

    public override var canBecomeMain: Bool {
        return false
    }
    
    private func setupPanel() {
        self.isFloatingPanel = true
        self.level = .popUpMenu
        self.isMovableByWindowBackground = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.animationBehavior = .none
        self.hidesOnDeactivate = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        
        let root = CandidatePanelRootView(state: state)
        self.hostingView = NSHostingView(rootView: root)
        self.hostingView.wantsLayer = true
        self.hostingView.layer?.drawsAsynchronously = true
        self.contentView = hostingView
    }

    static func targetScreen(for caretRect: NSRect) -> NSScreen? {
        let probe = NSRect(
            x: caretRect.origin.x,
            y: caretRect.origin.y,
            width: max(1, caretRect.width),
            height: max(1, caretRect.height)
        )
        if let containing = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).intersects(probe) }) {
            return containing
        }
        if !NSScreen.screens.isEmpty {
            return NSScreen.screens.min(by: { lhs, rhs in
                squaredDistance(from: caretRect.origin, to: lhs.frame) < squaredDistance(from: caretRect.origin, to: rhs.frame)
            })
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private static func squaredDistance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = point.x < rect.minX ? rect.minX - point.x : (point.x > rect.maxX ? point.x - rect.maxX : 0)
        let dy = point.y < rect.minY ? rect.minY - point.y : (point.y > rect.maxY ? point.y - rect.maxY : 0)
        return dx * dx + dy * dy
    }

    /// Resets the locked line anchor and width floor (e.g. after partial prefix commit).
    public func resetAnchor() {
        placement.reset()
        sessionMinWidth = 0
        lastMeasuredViewMode = nil
        lastMeasuredOrientation = nil
        lastMeasuredFontSize = nil
    }

    /// Measure the mounted content synchronously, then place it without a window resize animation.
    public func updatePosition(caretRect: NSRect) {
        let caretRect = CandidateCaretGeometry.normalizedCaretRect(caretRect) ?? caretRect
        let targetScreen = Self.targetScreen(for: caretRect)
        let screen = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        if lastMeasuredViewMode != state.viewMode
            || lastMeasuredOrientation != state.layoutOrientation
            || lastMeasuredFontSize != state.fontSize {
            sessionMinWidth = 0
            lastMeasuredViewMode = state.viewMode
            lastMeasuredOrientation = state.layoutOrientation
            lastMeasuredFontSize = state.fontSize
        }
        let maximum = max(1, min(640, screen.width - 26))
        // Fit the actual candidate content, keeping width monotonic within the same composition layout & font size.
        let measuredWidth = CandidatePanelMetrics.contentWidth(
            candidates: state.candidates, viewMode: state.viewMode,
            pinyin: state.displayPinyin.isEmpty ? state.inputString : state.displayPinyin,
            mode: state.mode, currentPage: state.currentPage, totalPages: state.totalPages,
            maximum: maximum,
            layoutOrientation: state.layoutOrientation,
            fontSize: state.fontSize
        )
        let width = min(maximum, max(sessionMinWidth, measuredWidth))
        sessionMinWidth = width
        if state.viewportWidth != width { state.viewportWidth = width }
        hostingView.layoutSubtreeIfNeeded()
        let size = NSSize(
            width: width + CandidatePanelMetrics.outerPadding * 2,
            height: CandidatePanelMetrics.height(
                for: state.viewMode,
                orientation: state.layoutOrientation,
                candidateCount: state.candidates.count,
                fontSize: state.fontSize
            )
        )
        let target = placement.frame(caret: caretRect, size: size, screen: screen)
        if frame != target { setFrame(target, display: true, animate: false) }
        CandidateGeometryDiagnostics.record([
            "stage": "panel", "caret": NSStringFromRect(caretRect),
            "frame": NSStringFromRect(target), "screen": NSStringFromRect(screen)
        ])
    }

    /// Fade only on a new presentation; typing and page changes update in place.
    public func show(caretRect: NSRect, clientWindowLevel: CGWindowLevel? = nil, elevatedOverlay: Bool = false) {
        state.syncFromSettings()
        StatusHUDHolder.hideIfCreated()
        let desiredLevel = CandidateCaretGeometry.effectiveWindowLevel(for: clientWindowLevel, elevatedOverlay: elevatedOverlay)
        let levelChanged = self.level != desiredLevel
        if levelChanged { self.level = desiredLevel }
        let normalizedCaret = CandidateCaretGeometry.normalizedCaretRect(caretRect) ?? caretRect
        let wasVisible = state.isVisible
        state.isVisible = true
        updatePosition(caretRect: normalizedCaret)
        if wasVisible {
            if levelChanged || !isVisible || fadeTimer != nil {
                fadeTimer?.invalidate()
                fadeTimer = nil
                fadeCompletion = nil
                presentationGeneration += 1
                alphaValue = 1
                orderFrontRegardless()
            }
            return
        }
        let immediate = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSApp.modalWindow != nil
        // Continue from the current opacity if a new composition interrupts dismissal.
        if !isVisible { alphaValue = immediate ? 1 : 0 }
        orderFrontRegardless()
        fade(to: 1, duration: immediate ? 0 : 0.13)
    }

    public func dismiss() {
        let wasStateVisible = state.isVisible
        guard wasStateVisible || isVisible else { return }
        state.isVisible = false
        resetAnchor()
        let immediate = !wasStateVisible
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || NSApp.modalWindow != nil
        fade(to: 0, duration: immediate ? 0 : 0.08) { [weak self] in
            guard let self, !self.state.isVisible else { return }
            self.orderOut(nil)
            self.alphaValue = 1
        }
    }

    // Explicitly cancel the previous fade and schedule on RunLoop.main (.common modes)
    // so dismissal still completes even when DispatchQueue.main is nested inside a modal alert.
    private func fade(to target: CGFloat, duration: TimeInterval, completion: (() -> Void)? = nil) {
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeCompletion = completion
        presentationGeneration += 1
        guard duration > 0 else {
            alphaValue = target
            fadeCompletion = nil
            completion?()
            return
        }
        let generation = presentationGeneration
        let initialAlpha = alphaValue
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self else {
                t.invalidate()
                return
            }
            let shouldInvalidate = MainActor.assumeIsolated { () -> Bool in
                guard self.presentationGeneration == generation else {
                    return true
                }
                let progress = min(1, (CACurrentMediaTime() - start) / duration)
                let eased = 1 - pow(1 - progress, 3)
                self.alphaValue = initialAlpha + (target - initialAlpha) * eased
                if progress >= 1 {
                    self.fadeTimer = nil
                    let completion = self.fadeCompletion
                    self.fadeCompletion = nil
                    completion?()
                    return true
                }
                return false
            }
            if shouldInvalidate {
                t.invalidate()
            }
        }
        fadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        // Dual-channel deadline safeguard: if DispatchQueue.main is flooded and delays
        // CFRunLoop timer servicing, complete the fade deterministically once elapsed.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.016) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == generation, self.fadeTimer != nil else { return }
                self.fadeTimer?.invalidate()
                self.fadeTimer = nil
                self.alphaValue = target
                let completion = self.fadeCompletion
                self.fadeCompletion = nil
                completion?()
            }
        }
    }
}

/// Observable state backing the lightweight mode/punctuation switch HUD capsule.
@MainActor
public final class StatusHUDState: ObservableObject {
    @Published public var badge: String = "中"
    @Published public var title: String = "中文输入"
    @Published public var isAccent: Bool = true
    @Published public var showCount: Int = 0

    public init() {}
}

@MainActor
public enum StatusHUDHolder {
    private static var _shared: StatusHUDPanel?

    public static var shared: StatusHUDPanel {
        if let existing = _shared { return existing }
        let panel = StatusHUDPanel()
        _shared = panel
        return panel
    }

    public static func hideIfCreated() {
        _shared?.hideImmediately()
    }
}

struct StatusHUDView: View {
    @ObservedObject var state: StatusHUDState

    var body: some View {
        LiquidGlassContainer(cornerRadius: 10) {
            HStack(spacing: 6) {
                Text(state.badge)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(state.isAccent ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 22, minHeight: 20)
                    .background(
                        (state.isAccent ? Color.accentColor : Color.primary).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                Text(state.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .fixedSize()
        }
        .fixedSize()
        .transaction { $0.animation = nil }
    }
}

/// Non-activating floating status capsule shown briefly beside the caret on mode/punctuation switches.
public final class StatusHUDPanel: NSPanel, @unchecked Sendable {
    public let state = StatusHUDState()
    private var hostingView: NSHostingView<StatusHUDView>!
    private var generation = 0
    private var hideTimer: Timer?
    private var fadeTimer: Timer?
    private var fadeCompletion: (() -> Void)?

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 110, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        setupPanel()
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    private func setupPanel() {
        isFloatingPanel = true
        level = .popUpMenu
        ignoresMouseEvents = true
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let root = StatusHUDView(state: state)
        hostingView = NSHostingView(rootView: root)
        hostingView.wantsLayer = true
        hostingView.layer?.drawsAsynchronously = true
        contentView = hostingView
    }

    public func show(badge: String, title: String, isAccent: Bool = true, anchorRect: NSRect?, clientWindowLevel: CGWindowLevel? = nil, elevatedOverlay: Bool = false) {
        hideTimer?.invalidate()
        hideTimer = nil
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeCompletion = nil
        generation += 1
        let currentGeneration = generation

        let desiredLevel = CandidateCaretGeometry.effectiveWindowLevel(for: clientWindowLevel, elevatedOverlay: elevatedOverlay)
        if self.level != desiredLevel { self.level = desiredLevel }

        state.badge = badge
        state.title = title
        state.isAccent = isAccent
        state.showCount += 1

        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let mouse = NSEvent.mouseLocation
        let caret = anchorRect.flatMap { CandidateCaretGeometry.normalizedCaretRect($0) }
            ?? NSRect(x: mouse.x, y: mouse.y, width: 0, height: 22)
        let screen = CandidatePanel.targetScreen(for: caret)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let margin: CGFloat = 8
        let gap: CGFloat = 7
        let showAbove = (caret.minY - screen.minY - gap - margin) < size.height
            && (screen.maxY - caret.maxY - gap - margin) > (caret.minY - screen.minY - gap - margin)
        let rawY = showAbove ? caret.maxY + gap : caret.minY - size.height - gap
        let minX = screen.minX + margin
        let maxX = max(minX, screen.maxX - size.width - margin)
        let minY = screen.minY + margin
        let maxY = max(minY, screen.maxY - size.height - margin)
        let frameRect = NSRect(
            x: min(max(caret.minX, minX), maxX),
            y: min(max(rawY, minY), maxY),
            width: size.width,
            height: size.height
        )
        if frame != frameRect { setFrame(frameRect, display: true, animate: false) }

        let immediate = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSApp.modalWindow != nil
        if !isVisible { alphaValue = immediate ? 1 : 0 }
        orderFrontRegardless()
        fade(to: 1, duration: immediate ? 0 : 0.09, generation: currentGeneration)

        let timer = Timer(timeInterval: 0.65, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == currentGeneration else { return }
                self.hideTimer = nil
                let dur = (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSApp.modalWindow != nil) ? 0 : 0.15
                self.fade(to: 0, duration: dur, generation: currentGeneration) { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.orderOut(nil)
                    self.alphaValue = 1
                }
            }
        }
        hideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    public func hideImmediately() {
        hideTimer?.invalidate()
        hideTimer = nil
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeCompletion = nil
        generation += 1
        if isVisible {
            orderOut(nil)
            alphaValue = 1
        }
    }

    private func fade(to target: CGFloat, duration: TimeInterval, generation expectedGen: Int, completion: (() -> Void)? = nil) {
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeCompletion = completion
        guard duration > 0 else {
            alphaValue = target
            fadeCompletion = nil
            completion?()
            return
        }
        let initialAlpha = alphaValue
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self else {
                t.invalidate()
                return
            }
            let shouldInvalidate = MainActor.assumeIsolated { () -> Bool in
                guard self.generation == expectedGen else {
                    return true
                }
                let progress = min(1, (CACurrentMediaTime() - start) / duration)
                let eased = 1 - pow(1 - progress, 3)
                self.alphaValue = initialAlpha + (target - initialAlpha) * eased
                if progress >= 1 {
                    self.fadeTimer = nil
                    let completion = self.fadeCompletion
                    self.fadeCompletion = nil
                    completion?()
                    return true
                }
                return false
            }
            if shouldInvalidate {
                t.invalidate()
            }
        }
        fadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.016) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == expectedGen, self.fadeTimer != nil else { return }
                self.fadeTimer?.invalidate()
                self.fadeTimer = nil
                self.alphaValue = target
                let completion = self.fadeCompletion
                self.fadeCompletion = nil
                completion?()
            }
        }
    }
}

/// Opt-in, bounded coordinate-only tracing for diagnosing host input-client differences.
/// No input strings, candidate text, document contents, or window titles are recorded.
enum CandidateGeometryDiagnostics {
    private static let writeQueue = DispatchQueue(label: "com.aethernative.AetherKey.geometry-log", qos: .utility)

    static var enabled: Bool {
        NSClassFromString("XCTestCase") == nil
            && ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil
            && UserDefaults.standard.string(forKey: "AetherKeyGeometryLog") != nil
    }

    static func validatedLogURL(for rawPath: String) -> URL? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path),
           let attrs = try? fm.attributesOfItem(atPath: url.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return nil
        }
        let allowedRoots = [
            fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path,
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/AetherKey", isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath().path
        ]
        let resolvedParent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard allowedRoots.contains(where: { resolvedParent == $0 || resolvedParent.hasPrefix($0 + "/") }) else {
            return nil
        }
        return url
    }

    static func record(_ values: [String: String]) {
        guard enabled,
              let rawPath = UserDefaults.standard.string(forKey: "AetherKeyGeometryLog"),
              let url = validatedLogURL(for: rawPath) else { return }
        var payload = values
        payload["time"] = String(Date().timeIntervalSince1970)
        writeQueue.async {
            guard var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
            data.append(10)
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: url.path) {
                    fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                let size = try file.seekToEnd()
                if size > 131072 { try file.truncate(atOffset: 0); try file.seek(toOffset: 0) }
                try file.write(contentsOf: data)
            } catch { /* Diagnostics must never interrupt text input. */ }
        }
    }
}
