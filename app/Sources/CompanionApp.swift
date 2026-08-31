import AppKit
import CoreGraphics
import Darwin
import ServiceManagement

private enum OverlayMode {
    case none
    case menu
    case more
    case codex
    case waiting
    case health
}

private enum LoginItemState: String, Codable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable
}

private enum LoginItemManager {
    static func status() -> LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) throws -> LoginItemState {
        if enabled {
            switch SMAppService.mainApp.status {
            case .enabled, .requiresApproval:
                break
            case .notRegistered, .notFound:
                try SMAppService.mainApp.register()
            @unknown default:
                try SMAppService.mainApp.register()
            }
        } else if SMAppService.mainApp.status != .notRegistered {
            try SMAppService.mainApp.unregister()
        }
        return status()
    }
}

private final class OverlayCardView: NSVisualEffectView {
    init(frame: NSRect, tint: NSColor) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = tint.withAlphaComponent(0.48).cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct CompanionStatus: Codable, Equatable {
    struct Health: Codable, Equatable {
        let enabled: Bool
        let pending: String?
        let next: String
        let snoozedUntil: Date?
        let pausedUntil: Date?
    }

    struct Pet: Codable, Equatable {
        let size: Int
        let motionEnabled: Bool
        let walkEnabled: Bool
    }

    let schemaVersion: Int
    let appVersion: String
    let processID: Int32
    let ready: Bool
    let link: String
    let codexPhase: String
    let health: Health
    let pet: Pet
    let loginItem: String
    let atlas: String
}

private struct CommandEnvelope: Decodable {
    let schemaVersion: Int?
    let command: String
    let createdAt: TimeInterval
    let expiresAt: TimeInterval?
}

private struct WalkSession {
    let home: NSPoint
    let distance: CGFloat
    let startedAt: TimeInterval
    let duration: TimeInterval
}

private struct ReturnSession {
    let from: NSPoint
    let home: NSPoint
    let startedAt: TimeInterval
    let duration: TimeInterval
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = StateStore()
    private var state: PersistentState
    private lazy var sessionScanner = SessionScanner(cursors: state.cursors)

    private var petPanel: PetPanel!
    private var spriteView: PetSpriteView!
    private var overlayPanel: PetPanel!
    private var overlayMode: OverlayMode = .none
    private var overlayGeneration = 0
    private var deferredWaitingBubble = false

    private var atlasFallback = false
    private var linkAvailable = true
    private var mainTimer: Timer?
    private var lastTickUptime = ProcessInfo.processInfo.systemUptime
    private var lastScanUptime: TimeInterval = 0
    private var lastCommandUptime: TimeInterval = 0
    private var lastSaveUptime: TimeInterval = 0
    private var stateIsDirty = false
    private var lastStatusData: Data?

    private var reactionAnimation: PetAnimationState?
    private var reactionUntil: TimeInterval?
    private var reactionGeneration = 0
    private var presentedReactionGeneration = -1
    private var nextWalkDeadline: TimeInterval?
    private var walkSession: WalkSession?
    private var returnSession: ReturnSession?

    override init() {
        state = store.load()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildPet()
        buildOverlayPanel()
        restorePosition()
        petPanel.orderFrontRegardless()
        migrateLoginItemIfRequested()
        scanSessions()
        refreshPresentation()
        writeStatusIfChanged()

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        mainTimer = timer

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainTimer?.invalidate()
        store.save(state)
        writeStatusIfChanged(force: true, ready: false)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func buildPet() {
        let atlas: SpriteAtlas
        do {
            guard let atlasURL = Bundle.main.url(forResource: "qiuqiu-v2", withExtension: "webp") else {
                throw SpriteAtlasError.missingResource
            }
            atlas = try SpriteAtlas(url: atlasURL)
        } catch {
            atlasFallback = true
            guard let fallbackURL = Bundle.main.url(forResource: "qiuqiu-idle", withExtension: "png"),
                  let fallback = try? SpriteAtlas(staticImageURL: fallbackURL) else {
                fatalError("球球资源不可用：\(error.localizedDescription)")
            }
            atlas = fallback
        }

        let size = petWindowSize()
        petPanel = PetPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        petPanel.isOpaque = false
        petPanel.backgroundColor = .clear
        petPanel.hasShadow = false
        petPanel.level = .floating
        petPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        petPanel.hidesOnDeactivate = false
        petPanel.isReleasedWhenClosed = false

        spriteView = PetSpriteView(frame: NSRect(origin: .zero, size: size), atlas: atlas)
        spriteView.setMotionEnabled(state.motionEnabled)
        spriteView.autoresizingMask = [.width, .height]
        spriteView.onClick = { [weak self] in self?.showPrimaryMenu() }
        spriteView.onDragBegan = { [weak self] in self?.manualDragBegan() }
        spriteView.onDragMoved = { [weak self] in self?.positionOverlay() }
        spriteView.onDragEnded = { [weak self] in self?.manualDragEnded() }
        petPanel.contentView = spriteView
    }

    private func buildOverlayPanel() {
        overlayPanel = PetPanel(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlayPanel.isOpaque = false
        overlayPanel.backgroundColor = .clear
        overlayPanel.hasShadow = true
        overlayPanel.level = .floating
        overlayPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        overlayPanel.hidesOnDeactivate = false
        overlayPanel.isReleasedWhenClosed = false
    }

    private func tick() {
        let uptime = ProcessInfo.processInfo.systemUptime
        let delta = min(max(uptime - lastTickUptime, 0), 3)
        lastTickUptime = uptime

        if CompanionReducer.prune(&state) { markStateDirty() }
        advanceWalk(at: uptime)
        tickHealth(delta: delta)
        updateClickThrough()

        if uptime - lastScanUptime >= 2 {
            lastScanUptime = uptime
            scanSessions()
        }
        if uptime - lastCommandUptime >= 1 {
            lastCommandUptime = uptime
            processCommands()
        }
        if stateIsDirty, uptime - lastSaveUptime >= 2 {
            store.save(state)
            stateIsDirty = false
            lastSaveUptime = uptime
        }
        refreshPresentation()
        writeStatusIfChanged()
        scheduleWalkIfEligible(at: uptime)
    }

    private func markStateDirty() { stateIsDirty = true }

    @objc private func systemWillSleep() {
        cancelWalk(returnHome: true)
        lastTickUptime = ProcessInfo.processInfo.systemUptime
    }

    @objc private func systemDidWake() {
        lastTickUptime = ProcessInfo.processInfo.systemUptime
        nextWalkDeadline = nil
    }

    // MARK: - Overlay

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 13, weight: .medium)
        return button
    }

    private func showPrimaryMenu() {
        cancelWalk(returnHome: true)
        let buttons = [
            makeButton("摸摸", action: #selector(petPet)),
            makeButton("喝水", action: #selector(waterDone)),
            makeButton("站立", action: #selector(standDone)),
            makeButton("更多", action: #selector(showMore))
        ]
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 6
        showOverlay(stack: stack, size: NSSize(width: 286, height: 48), mode: .menu, tint: .systemGray, preferBelow: true)
        scheduleOverlayDismiss(after: 6)
    }

    @objc private func showMore() {
        cancelWalk(returnHome: true)
        let health = makeButton(state.healthEnabled ? "健康提醒：开" : "健康提醒：关", action: #selector(toggleHealth))
        let healthPauseTitle = HealthReminderSchedule.isPaused(until: state.healthPausedUntil)
            ? HealthReminderSchedule.resumeButtonTitle
            : HealthReminderSchedule.pauseButtonTitle
        let healthPause = makeButton(healthPauseTitle, action: #selector(toggleHealthPause))
        healthPause.isEnabled = state.healthEnabled
        let motion = makeButton(state.motionEnabled ? "动作反馈：开" : "动作反馈：关", action: #selector(toggleMotion))
        let walkingTitle = state.motionEnabled && state.walkingEnabled ? "散步：开" : "散步：关"
        let walking = makeButton(walkingTitle, action: #selector(toggleWalking))
        walking.isEnabled = state.motionEnabled
        let loginTitle: String
        switch LoginItemManager.status() {
        case .enabled: loginTitle = "登录启动：开"
        case .requiresApproval: loginTitle = "登录启动：待允许"
        case .disabled: loginTitle = "登录启动：关"
        case .unavailable: loginTitle = "登录启动：不可用"
        }
        let login = makeButton(loginTitle, action: #selector(toggleLoginItem))
        let quit = makeButton("退出球球", action: #selector(quitApp))
        let sizes = NSSegmentedControl(labels: ["110", "140", "170"], trackingMode: .selectOne, target: self, action: #selector(sizeChanged(_:)))
        sizes.selectedSegment = [110, 140, 170].firstIndex(of: state.petSize) ?? 1
        sizes.segmentStyle = .rounded

        let stack = NSStackView(views: [health, healthPause, motion, walking, sizes, login, quit])
        stack.orientation = .vertical
        stack.distribution = .fillEqually
        stack.alignment = .centerX
        stack.spacing = 8
        showOverlay(stack: stack, size: NSSize(width: 218, height: 270), mode: .more, tint: .systemGray, preferBelow: false)
        scheduleOverlayDismiss(after: 6)
    }

    private func showBubble(
        _ text: String,
        tint: NSColor,
        mode: OverlayMode,
        buttons: [(String, Selector)] = [],
        duration: TimeInterval? = nil
    ) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.alignment = .center
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.maximumNumberOfLines = 2
        var views: [NSView] = [label]
        if !buttons.isEmpty {
            let row = NSStackView(views: buttons.map { makeButton($0.0, action: $0.1) })
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            views.append(row)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.spacing = 8
        let height: CGFloat = buttons.isEmpty ? 62 : 98
        showOverlay(stack: stack, size: NSSize(width: 274, height: height), mode: mode, tint: tint, preferBelow: false)
        if let duration { scheduleOverlayDismiss(after: duration) }
    }

    private func showOverlay(
        stack: NSStackView,
        size: NSSize,
        mode: OverlayMode,
        tint: NSColor,
        preferBelow: Bool
    ) {
        if overlayMode == .waiting, mode == .menu || mode == .more {
            deferredWaitingBubble = true
        }
        overlayGeneration += 1
        overlayMode = mode
        stack.translatesAutoresizingMaskIntoConstraints = false
        let card = OverlayCardView(frame: NSRect(origin: .zero, size: size), tint: tint)
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9)
        ])
        overlayPanel.contentView = card
        overlayPanel.setContentSize(size)
        positionOverlay(preferBelow: preferBelow)
        overlayPanel.orderFrontRegardless()
        nextWalkDeadline = nil
    }

    private func scheduleOverlayDismiss(after seconds: TimeInterval) {
        overlayGeneration += 1
        let generation = overlayGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.overlayGeneration == generation else { return }
            self.dismissOverlay(resumePending: true)
        }
    }

    private func dismissOverlay(resumePending: Bool) {
        overlayGeneration += 1
        overlayPanel.orderOut(nil)
        overlayMode = .none
        if resumePending {
            DispatchQueue.main.async { [weak self] in self?.resumeDeferredOverlay() }
        }
    }

    private func resumeDeferredOverlay() {
        if deferredWaitingBubble {
            deferredWaitingBubble = false
            if CompanionReducer.phase(state) == .waiting {
                showWaitingBubble()
                return
            }
        }
        presentPendingHealthIfPossible()
    }

    private func positionOverlay(preferBelow: Bool = false) {
        guard overlayPanel != nil, overlayMode != .none else { return }
        let petFrame = petPanel.frame
        let overlaySize = overlayPanel.frame.size
        let screen = screenContainingMost(of: petFrame) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        var x = petFrame.midX - overlaySize.width / 2
        var y = preferBelow ? petFrame.minY - overlaySize.height - 6 : petFrame.maxY + 8
        if y < visible.minY { y = petFrame.maxY + 8 }
        if y + overlaySize.height > visible.maxY { y = petFrame.minY - overlaySize.height - 6 }
        x = min(max(x, visible.minX), visible.maxX - overlaySize.width)
        y = min(max(y, visible.minY), visible.maxY - overlaySize.height)
        overlayPanel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - User actions

    private func beginReaction(_ animation: PetAnimationState, duration: TimeInterval) {
        reactionAnimation = animation
        reactionUntil = ProcessInfo.processInfo.systemUptime + duration
        reactionGeneration &+= 1
    }

    @objc private func petPet() {
        beginReaction(.waving, duration: 2)
        dismissActionOverlayIfNeeded()
        refreshPresentation()
    }

    @objc private func waterDone() { completeHealth(.water) }
    @objc private func standDone() { completeHealth(.stand) }

    private func completeHealth(_ kind: HealthKind) {
        if let pending = state.healthPendingKind, pending != kind {
            dismissActionOverlayIfNeeded()
            presentPendingHealthIfPossible()
            return
        }
        state.healthPendingKind = nil
        state.healthSnoozeUntil = nil
        state.healthAccumulated = 0
        state.healthNextKind = kind.next
        beginReaction(.jumping, duration: 1.5)
        dismissActionOverlayIfNeeded()
        markStateDirty()
        refreshPresentation()
    }

    @objc private func snoozeHealth() {
        guard HealthReminderSchedule.snoozePending(&state) else { return }
        dismissActionOverlayIfNeeded()
        markStateDirty()
    }

    private func dismissActionOverlayIfNeeded() {
        guard overlayMode == .menu || overlayMode == .health else { return }
        dismissOverlay(resumePending: true)
    }

    @objc private func toggleHealthPause() {
        guard state.healthEnabled else {
            showMore()
            return
        }
        HealthReminderSchedule.toggleLongPause(&state)
        markStateDirty()
        showMore()
    }

    @objc private func toggleHealth() {
        state.healthEnabled.toggle()
        state.healthAccumulated = 0
        state.healthPendingKind = nil
        state.healthSnoozeUntil = nil
        state.healthPausedUntil = nil
        if state.healthEnabled { state.healthNextKind = .water }
        markStateDirty()
        showMore()
    }

    @objc private func toggleWalking() {
        guard state.motionEnabled else { return }
        state.walkingEnabled.toggle()
        if !state.walkingEnabled { cancelWalk(returnHome: true) }
        nextWalkDeadline = nil
        markStateDirty()
        showMore()
    }

    @objc private func toggleMotion() {
        state.motionEnabled.toggle()
        if !state.motionEnabled {
            state.walkingEnabled = false
            cancelWalk(returnHome: false)
            reactionAnimation = nil
            reactionUntil = nil
            savePosition()
        }
        nextWalkDeadline = nil
        markStateDirty()
        refreshPresentation()
        showMore()
    }

    @objc private func sizeChanged(_ sender: NSSegmentedControl) {
        let values = [110, 140, 170]
        guard sender.selectedSegment >= 0, sender.selectedSegment < values.count else { return }
        setPetSize(values[sender.selectedSegment])
        showMore()
    }

    @objc private func toggleLoginItem() {
        do {
            let current = LoginItemManager.status()
            let shouldEnable = current == .disabled || current == .unavailable
            let result = try LoginItemManager.setEnabled(shouldEnable)
            if result == .requiresApproval {
                showBubble("请在系统设置中允许球球登录启动", tint: .systemOrange, mode: .codex, duration: 6)
            } else {
                showMore()
            }
        } catch {
            showBubble("登录启动设置失败", tint: .systemRed, mode: .codex, duration: 5)
        }
    }

    @objc private func openCodex() {
        dismissOverlay(resumePending: true)
        let identifiers = ["com.openai.codex", "com.openai.chat"]
        if let application = NSWorkspace.shared.runningApplications.first(where: {
            guard let identifier = $0.bundleIdentifier else { return false }
            return identifiers.contains(identifier) || ($0.localizedName?.localizedCaseInsensitiveContains("Codex") ?? false)
        }) {
            application.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            return
        }
        for identifier in identifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                return
            }
        }
    }

    @objc private func quitApp() {
        store.save(state)
        NSApp.terminate(nil)
    }

    // MARK: - Codex link

    private func scanSessions() {
        sessionScanner.scan { [weak self] result in
            guard let self else { return }
            self.linkAvailable = result.linkAvailable
            if self.state.cursors != result.cursors {
                self.state.cursors = result.cursors
                self.markStateDirty()
            }
            for event in result.events {
                if let effect = CompanionReducer.handle(event, state: &self.state) {
                    self.applyEventEffect(effect)
                    self.markStateDirty()
                }
            }
        }
    }

    private func applyEventEffect(_ effect: EventEffect) {
        cancelWalk(returnHome: true)
        let phase = CompanionReducer.phase(state)
        let mayPresent = CompanionReducer.shouldPresentAutomatically(effect, phase: phase)
        if phase == .waiting {
            reactionAnimation = nil
            reactionUntil = nil
        }
        if mayPresent, let animation = effect.animation, effect.animationDuration > 0 {
            beginReaction(animation, duration: effect.animationDuration)
        }
        if phase != .waiting {
            deferredWaitingBubble = false
            if overlayMode == .waiting { dismissOverlay(resumePending: true) }
        }
        if phase == .waiting, effect.showsCodexButton {
            if overlayMode == .menu || overlayMode == .more {
                deferredWaitingBubble = true
                return
            }
            if let announcement = effect.announcement {
                showBubble(
                    announcement,
                    tint: .systemOrange,
                    mode: .waiting,
                    buttons: [("打开 Codex", #selector(openCodex))],
                    duration: 8
                )
            } else if overlayMode != .waiting {
                showWaitingBubble()
            }
            return
        }
        guard let announcement = effect.announcement else { return }

        if overlayMode == .menu || overlayMode == .more {
            if phase == .waiting { deferredWaitingBubble = true }
            return
        }
        guard mayPresent else { return }
        if overlayMode != .health {
            let tint: NSColor = announcement == "Codex 开始处理" ? .systemBlue : .systemGreen
            showBubble(announcement, tint: tint, mode: .codex, duration: announcement == "Codex 开始处理" ? 3 : 4)
        }
    }

    private func showWaitingBubble() {
        guard CompanionReducer.phase(state) == .waiting else { return }
        showBubble(
            "Codex 在等你确认",
            tint: .systemOrange,
            mode: .waiting,
            buttons: [("打开 Codex", #selector(openCodex))],
            duration: 8
        )
    }

    // MARK: - Health

    private func tickHealth(delta: TimeInterval) {
        let idleSeconds = systemIdleSeconds()
        let now = Date()
        if HealthReminderSchedule.advance(&state, delta: delta, now: now, idleSeconds: idleSeconds) {
            markStateDirty()
        }
        let presentationSuppressed = HealthReminderSchedule.isPresentationSuppressed(
            state,
            now: now,
            idleSeconds: idleSeconds,
            isQuiet: isQuietHours(now),
            isWaiting: CompanionReducer.phase(state) == .waiting
        )
        if overlayMode == .health,
           presentationSuppressed {
            dismissOverlay(resumePending: false)
        }
        if idleSeconds < HealthReminderSchedule.idleThreshold { presentPendingHealthIfPossible() }
    }

    private func presentPendingHealthIfPossible() {
        let now = Date()
        let idleSeconds = systemIdleSeconds()
        guard HealthReminderSchedule.shouldPresentPending(
                  state,
                  now: now,
                  idleSeconds: idleSeconds,
                  isQuiet: isQuietHours(now),
                  isWaiting: CompanionReducer.phase(state) == .waiting,
                  overlayAvailable: overlayMode == .none
              ),
              let kind = state.healthPendingKind else { return }
        showHealthBubble(kind)
    }

    private func showHealthBubble(_ kind: HealthKind) {
        let text = HealthReminderSchedule.prompt(for: kind)
        let done = HealthReminderSchedule.doneButtonTitle(for: kind)
        let selector = kind == .water ? #selector(waterDone) : #selector(standDone)
        showBubble(
            text,
            tint: .systemOrange,
            mode: .health,
            buttons: [(done, selector), (HealthReminderSchedule.deferButtonTitle, #selector(snoozeHealth))]
        )
    }

    private func isQuietHours(_ date: Date = Date()) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        return hour >= 22 || hour < 9
    }

    private func systemIdleSeconds() -> TimeInterval {
        guard let anyInputEvent = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
    }

    // MARK: - Position and size

    private func petWindowSize() -> NSSize {
        let width = CGFloat(state.petSize)
        return NSSize(width: width, height: ceil(width * 208 / 192))
    }

    private func setPetSize(_ value: Int) {
        guard [110, 140, 170].contains(value), value != state.petSize else { return }
        cancelWalk(returnHome: false)
        let oldFrame = petPanel.frame
        let foot = NSPoint(x: oldFrame.midX, y: oldFrame.minY + oldFrame.height * 0.04)
        state.petSize = value
        let size = petWindowSize()
        var frame = NSRect(
            x: foot.x - size.width / 2,
            y: foot.y - size.height * 0.04,
            width: size.width,
            height: size.height
        )
        frame = constrained(frame, to: screenContainingMost(of: oldFrame)?.visibleFrame ?? NSScreen.main?.visibleFrame)
        petPanel.setFrame(frame, display: true)
        spriteView.frame = NSRect(origin: .zero, size: size)
        savePosition()
        positionOverlay()
        markStateDirty()
    }

    private func restorePosition() {
        let size = petWindowSize()
        let targetScreen: NSScreen?
        if let saved = state.position {
            targetScreen = NSScreen.screens.first { displayID(for: $0) == saved.displayID } ?? NSScreen.main
        } else {
            targetScreen = NSScreen.main
        }
        guard let screen = targetScreen else { return }
        let visible = screen.visibleFrame
        var origin: NSPoint
        if let saved = state.position {
            let footX = visible.minX + CGFloat(saved.xFraction) * visible.width
            let footY = visible.minY + CGFloat(saved.yFraction) * visible.height
            origin = NSPoint(x: footX - size.width / 2, y: footY - size.height * 0.04)
        } else {
            origin = NSPoint(x: visible.maxX - size.width - 36, y: visible.minY + 48)
        }
        let frame = constrained(NSRect(origin: origin, size: size), to: visible)
        petPanel.setFrame(frame, display: false)
    }

    private func savePosition() {
        guard let screen = screenContainingMost(of: petPanel.frame) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let frame = constrained(petPanel.frame, to: visible)
        petPanel.setFrame(frame, display: true)
        let footX = frame.midX
        let footY = frame.minY + frame.height * 0.04
        state.position = SavedPosition(
            displayID: displayID(for: screen),
            xFraction: Double(min(max((footX - visible.minX) / visible.width, 0), 1)),
            yFraction: Double(min(max((footY - visible.minY) / visible.height, 0), 1))
        )
        markStateDirty()
    }

    private func displayID(for screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func screenContainingMost(of frame: NSRect) -> NSScreen? {
        NSScreen.screens.max { first, second in
            intersectionArea(first.visibleFrame, frame) < intersectionArea(second.visibleFrame, frame)
        }
    }

    private func intersectionArea(_ lhs: NSRect, _ rhs: NSRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private func constrained(_ frame: NSRect, to visibleFrame: NSRect?) -> NSRect {
        guard let visibleFrame else { return frame }
        var result = frame
        result.origin.x = min(max(result.origin.x, visibleFrame.minX), visibleFrame.maxX - result.width)
        result.origin.y = min(max(result.origin.y, visibleFrame.minY), visibleFrame.maxY - result.height)
        return result
    }

    private func manualDragBegan() {
        cancelWalk(returnHome: false)
        dismissOverlay(resumePending: false)
        reactionAnimation = nil
        reactionUntil = nil
        nextWalkDeadline = nil
        petPanel.ignoresMouseEvents = false
    }

    private func manualDragEnded() {
        savePosition()
        nextWalkDeadline = nil
        refreshPresentation()
    }

    private func updateClickThrough() {
        guard !spriteView.isManualDragging else {
            petPanel.ignoresMouseEvents = false
            return
        }
        let screenPoint = NSEvent.mouseLocation
        let local = NSPoint(x: screenPoint.x - petPanel.frame.minX, y: screenPoint.y - petPanel.frame.minY)
        petPanel.ignoresMouseEvents = !spriteView.containsSprite(at: local)
    }

    // MARK: - Walking

    private func walkIsBlocked() -> Bool {
        !state.motionEnabled ||
            CompanionReducer.phase(state) != .idle ||
            overlayMode != .none ||
            state.healthPendingKind != nil ||
            reactionAnimation != nil ||
            spriteView.isManualDragging
    }

    private func scheduleWalkIfEligible(at uptime: TimeInterval) {
        guard state.motionEnabled, state.walkingEnabled, walkSession == nil, returnSession == nil, !walkIsBlocked() else {
            nextWalkDeadline = nil
            return
        }
        if nextWalkDeadline == nil { nextWalkDeadline = uptime + Double.random(in: 20 * 60...40 * 60) }
        if let deadline = nextWalkDeadline, uptime >= deadline { startWalk(at: uptime) }
    }

    private func startWalk(at uptime: TimeInterval) {
        guard let screen = screenContainingMost(of: petPanel.frame) else { return }
        let home = petPanel.frame.origin
        let visible = screen.visibleFrame
        let magnitude = CGFloat.random(in: 80...160)
        let preferred = Bool.random() ? magnitude : -magnitude
        func allowedDistance(_ value: CGFloat) -> CGFloat {
            let target = min(max(home.x + value, visible.minX), visible.maxX - petPanel.frame.width)
            return target - home.x
        }
        var distance = allowedDistance(preferred)
        if abs(distance) < 40 { distance = allowedDistance(-preferred) }
        guard abs(distance) >= 40 else {
            nextWalkDeadline = uptime + Double.random(in: 20 * 60...40 * 60)
            return
        }
        walkSession = WalkSession(home: home, distance: distance, startedAt: uptime, duration: Double.random(in: 3...6))
        nextWalkDeadline = nil
    }

    private func advanceWalk(at uptime: TimeInterval) {
        if let returning = returnSession {
            let progress = min(max((uptime - returning.startedAt) / returning.duration, 0), 1)
            let eased = 0.5 - 0.5 * cos(.pi * progress)
            let point = NSPoint(
                x: returning.from.x + (returning.home.x - returning.from.x) * eased,
                y: returning.from.y + (returning.home.y - returning.from.y) * eased
            )
            petPanel.setFrameOrigin(point)
            spriteView.setAnimation(returning.home.x >= returning.from.x ? .runningRight : .runningLeft)
            positionOverlay()
            if progress >= 1 {
                petPanel.setFrameOrigin(returning.home)
                returnSession = nil
            }
            return
        }

        guard let walk = walkSession else { return }
        if walkIsBlocked() {
            cancelWalk(returnHome: true)
            return
        }
        let progress = min(max((uptime - walk.startedAt) / walk.duration, 0), 1)
        let factor = 0.5 - 0.5 * cos(2 * .pi * progress)
        petPanel.setFrameOrigin(NSPoint(x: walk.home.x + walk.distance * factor, y: walk.home.y))
        let movingOutward = progress < 0.5
        let movingRight = movingOutward ? walk.distance > 0 : walk.distance < 0
        spriteView.setAnimation(movingRight ? .runningRight : .runningLeft)
        if progress >= 1 {
            petPanel.setFrameOrigin(walk.home)
            walkSession = nil
            state.lastWalkAt = Date()
            markStateDirty()
        }
    }

    private func cancelWalk(returnHome: Bool) {
        if let walk = walkSession {
            walkSession = nil
            if returnHome, petPanel.frame.origin != walk.home {
                returnSession = ReturnSession(
                    from: petPanel.frame.origin,
                    home: walk.home,
                    startedAt: ProcessInfo.processInfo.systemUptime,
                    duration: 0.3
                )
            }
        } else if !returnHome {
            returnSession = nil
        }
        nextWalkDeadline = nil
    }

    // MARK: - Presentation, commands, status

    private func refreshPresentation() {
        guard !spriteView.isManualDragging, walkSession == nil, returnSession == nil else { return }
        spriteView.setMotionEnabled(state.motionEnabled)
        if overlayMode == .menu || overlayMode == .more {
            spriteView.showNeutral()
            return
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        let reactionActive = reactionUntil.map { uptime < $0 } == true && reactionAnimation != nil
        if !reactionActive {
            reactionAnimation = nil
            reactionUntil = nil
        }
        let presentation = CompanionReducer.presentation(
            phase: CompanionReducer.phase(state),
            reaction: reactionAnimation,
            reactionActive: reactionActive,
            healthVisible: overlayMode == .health,
            motionEnabled: state.motionEnabled
        )
        switch presentation {
        case .still(let animation):
            spriteView.showStill(animation)
        case .animatedOnce(let animation):
            if presentedReactionGeneration != reactionGeneration {
                spriteView.playOnce(animation, restart: true)
                presentedReactionGeneration = reactionGeneration
            } else if spriteView.playbackMode != .once || spriteView.animation != animation {
                // A menu, drag, or walk may interrupt the clip. Keep the feedback pose,
                // but never replay the same reaction generation.
                spriteView.showStill(animation)
            }
        }
    }

    private func processCommands() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: store.commandsURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.pathExtension == "json" {
            defer { try? FileManager.default.removeItem(at: url) }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 4_096,
                  let data = try? Data(contentsOf: url),
                  let envelope = try? JSONDecoder().decode(CommandEnvelope.self, from: data) else { continue }
            let now = Date().timeIntervalSince1970
            guard envelope.createdAt <= now + 5,
                  now - envelope.createdAt <= 60,
                  envelope.expiresAt.map({ now <= $0 }) ?? true else { continue }
            switch envelope.command {
            case "panel": showMore()
            case "health.water": completeHealth(.water)
            case "health.stand": completeHealth(.stand)
            case "health.snooze": snoozeHealth()
            default: continue
            }
        }
    }

    private func writeStatusIfChanged(force: Bool = false, ready: Bool = true) {
        let status = CompanionStatus(
            schemaVersion: qiuqiuSchemaVersion,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.0",
            processID: ProcessInfo.processInfo.processIdentifier,
            ready: ready,
            link: linkAvailable ? "available" : "unavailable",
            codexPhase: CompanionReducer.phase(state).rawValue,
            health: .init(
                enabled: state.healthEnabled,
                pending: state.healthPendingKind?.rawValue,
                next: state.healthNextKind.rawValue,
                snoozedUntil: state.healthSnoozeUntil,
                pausedUntil: HealthReminderSchedule.isPaused(until: state.healthPausedUntil)
                    ? state.healthPausedUntil
                    : nil
            ),
            pet: .init(size: state.petSize, motionEnabled: state.motionEnabled, walkEnabled: state.walkingEnabled),
            loginItem: LoginItemManager.status().rawValue,
            atlas: atlasFallback ? "fallback" : "v2"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(status), force || data != lastStatusData else { return }
        try? data.write(to: store.statusURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.statusURL.path)
        lastStatusData = data
    }

    private func migrateLoginItemIfRequested() {
        let marker = store.directory.appendingPathComponent("migrate-login-item")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        do {
            let result = try LoginItemManager.setEnabled(true)
            if result == .enabled || result == .requiresApproval {
                try? FileManager.default.removeItem(at: marker)
            }
        } catch {
            // Keep the marker so the transactional installer can detect the failed
            // migration and restore the prior LaunchAgent instead of silently
            // leaving login startup disabled.
        }
    }
}
