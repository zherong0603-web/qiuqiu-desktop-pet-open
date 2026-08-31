import Foundation

let qiuqiuSupportName = "QiuqiuCompanion"
let qiuqiuSchemaVersion = 2

enum PetAnimationState: String, Codable, CaseIterable {
    case idle
    case runningRight
    case runningLeft
    case waving
    case jumping
    case failed
    case waiting
    case working
    case review

    var row: Int {
        switch self {
        case .idle: return 0
        case .runningRight: return 1
        case .runningLeft: return 2
        case .waving: return 3
        case .jumping: return 4
        case .failed: return 5
        case .waiting: return 6
        case .working: return 7
        case .review: return 8
        }
    }

    var frameCount: Int {
        switch self {
        case .idle: return 6 // Column 6 is the renderer's neutral look cell.
        case .runningRight, .runningLeft, .failed: return 8
        case .waving: return 4
        case .jumping: return 5
        case .waiting, .working, .review: return 6
        }
    }

    var frameDurations: [TimeInterval] {
        switch self {
        case .idle: return [0.28, 0.11, 0.11, 0.14, 0.14, 0.32]
        case .runningRight, .runningLeft: return [0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.22]
        case .waving: return [0.14, 0.14, 0.14, 0.28]
        case .jumping: return [0.14, 0.14, 0.14, 0.14, 0.28]
        case .failed: return [0.14, 0.14, 0.14, 0.14, 0.14, 0.14, 0.14, 0.24]
        case .waiting: return [0.15, 0.15, 0.15, 0.15, 0.15, 0.26]
        case .working: return [0.12, 0.12, 0.12, 0.12, 0.12, 0.22]
        case .review: return [0.15, 0.15, 0.15, 0.15, 0.15, 0.28]
        }
    }
}

enum CompanionPhase: String, Codable {
    case idle
    case working
    case waiting
    case completed
    case aborted
}

enum PetPresentation: Equatable {
    case still(PetAnimationState)
    case animatedOnce(PetAnimationState)
}

enum HealthKind: String, Codable {
    case water
    case stand

    var next: HealthKind { self == .water ? .stand : .water }
}

enum HealthReminderSchedule {
    static let reminderInterval: TimeInterval = 25 * 60
    static let shortSnoozeInterval: TimeInterval = 10 * 60
    static let longPauseInterval: TimeInterval = 60 * 60
    static let idleThreshold: TimeInterval = 15 * 60
    static let deferButtonTitle = "延后 10 分钟"
    static let pauseButtonTitle = "暂停 1 小时"
    static let resumeButtonTitle = "恢复健康提醒"

    static func prompt(for kind: HealthKind) -> String {
        kind == .water ? "该喝水了" : "起来活动一下，顺便看远 20 秒"
    }

    static func doneButtonTitle(for kind: HealthKind) -> String {
        kind == .water ? "喝过了" : "站过了"
    }

    static func isPaused(until: Date?, now: Date = Date()) -> Bool {
        until.map { $0 > now } == true
    }

    @discardableResult
    static func snoozePending(_ state: inout PersistentState, now: Date = Date()) -> Bool {
        guard state.healthPendingKind != nil else { return false }
        state.healthSnoozeUntil = now.addingTimeInterval(shortSnoozeInterval)
        return true
    }

    static func toggleLongPause(_ state: inout PersistentState, now: Date = Date()) {
        state.healthPausedUntil = isPaused(until: state.healthPausedUntil, now: now)
            ? nil
            : now.addingTimeInterval(longPauseInterval)
    }

    static func isPresentationSuppressed(
        _ state: PersistentState,
        now: Date = Date(),
        idleSeconds: TimeInterval,
        isQuiet: Bool,
        isWaiting: Bool
    ) -> Bool {
        !state.healthEnabled ||
            !state.healthCycleStarted ||
            isPaused(until: state.healthPausedUntil, now: now) ||
            idleSeconds >= idleThreshold ||
            isQuiet ||
            isWaiting
    }

    static func shouldPresentPending(
        _ state: PersistentState,
        now: Date = Date(),
        idleSeconds: TimeInterval,
        isQuiet: Bool,
        isWaiting: Bool,
        overlayAvailable: Bool
    ) -> Bool {
        state.healthPendingKind != nil &&
            state.healthSnoozeUntil == nil &&
            overlayAvailable &&
            !isPresentationSuppressed(
                state,
                now: now,
                idleSeconds: idleSeconds,
                isQuiet: isQuiet,
                isWaiting: isWaiting
            )
    }

    @discardableResult
    static func advance(
        _ state: inout PersistentState,
        delta: TimeInterval,
        now: Date = Date(),
        idleSeconds: TimeInterval
    ) -> Bool {
        var changed = false
        if let pausedUntil = state.healthPausedUntil, now >= pausedUntil {
            state.healthPausedUntil = nil
            changed = true
        }
        if let snoozeUntil = state.healthSnoozeUntil, now >= snoozeUntil {
            state.healthSnoozeUntil = nil
            changed = true
        }
        guard state.healthEnabled, state.healthCycleStarted else { return changed }
        if !isPaused(until: state.healthPausedUntil, now: now),
           state.healthPendingKind == nil,
           state.healthSnoozeUntil == nil,
           idleSeconds < idleThreshold {
            let safeDelta = max(0, delta)
            if safeDelta > 0 {
                state.healthAccumulated += safeDelta
                changed = true
            }
            if state.healthAccumulated >= reminderInterval {
                state.healthPendingKind = state.healthNextKind
                state.healthAccumulated = 0
                changed = true
            }
        }
        return changed
    }
}

struct FileCursor: Codable, Equatable {
    var offset: UInt64
    var inode: UInt64
    var discardingOversizedLine: Bool?

    init(offset: UInt64, inode: UInt64, discardingOversizedLine: Bool? = nil) {
        self.offset = offset
        self.inode = inode
        self.discardingOversizedLine = discardingOversizedLine
    }
}

struct SavedPosition: Codable, Equatable {
    var displayID: UInt32
    var xFraction: Double
    var yFraction: Double
}

struct WaitingCall: Codable, Equatable {
    var at: Date
    var turnID: String?
}

enum LinkEventKind: String, Codable {
    case taskStarted
    case inputRequested
    case inputAnswered
    case taskComplete
    case turnAborted
}

struct PersistentState: Codable {
    var schemaVersion = qiuqiuSchemaVersion
    var healthEnabled = true
    var motionEnabled = false
    var walkingEnabled = false
    var petSize = 140
    var position: SavedPosition?

    var healthCycleStarted = false
    var healthAccumulated: TimeInterval = 0
    var healthNextKind: HealthKind = .water
    var healthSnoozeUntil: Date?
    var healthPausedUntil: Date?
    var healthPendingKind: HealthKind?

    var activeTurns: [String: Date] = [:]
    var waitingCalls: [String: WaitingCall] = [:]
    var feedbackPhase: CompanionPhase?
    var feedbackUntil: Date?

    var cursors: [String: FileCursor] = [:]
    var processedKeys: [String] = []
    var lastAnnouncementKind: LinkEventKind?
    var lastAnnouncementAt: Date?
    var lastWalkAt: Date?
    var lastSavedAt = Date()

    init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case healthEnabled, motionEnabled, walkingEnabled, petSize, position
        case healthCycleStarted, healthAccumulated, healthNextKind
        case healthSnoozeUntil, healthPausedUntil, healthPendingKind
        case activeTurns, waitingCalls, waitingCallIDs
        case feedbackPhase, feedbackUntil
        case cursors, processedKeys
        case lastAnnouncementKind, lastAnnouncementAt, lastWalkAt, lastSavedAt
        // v1 compatibility only.
        case proactiveBubbles, lastWorkActivity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sourceSchema = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        schemaVersion = qiuqiuSchemaVersion
        let oldBubbleSetting = try container.decodeIfPresent(Bool.self, forKey: .proactiveBubbles)
        healthEnabled = try container.decodeIfPresent(Bool.self, forKey: .healthEnabled) ?? oldBubbleSetting ?? true
        motionEnabled = try container.decodeIfPresent(Bool.self, forKey: .motionEnabled) ?? false
        walkingEnabled = try container.decodeIfPresent(Bool.self, forKey: .walkingEnabled) ?? false
        if !motionEnabled { walkingEnabled = false }
        let decodedPetSize = try container.decodeIfPresent(Int.self, forKey: .petSize) ?? 140
        petSize = [110, 140, 170].contains(decodedPetSize) ? decodedPetSize : 140
        position = try container.decodeIfPresent(SavedPosition.self, forKey: .position)

        healthCycleStarted = try container.decodeIfPresent(Bool.self, forKey: .healthCycleStarted) ?? false
        healthAccumulated = max(0, try container.decodeIfPresent(TimeInterval.self, forKey: .healthAccumulated) ?? 0)
        if let value = try container.decodeIfPresent(HealthKind.self, forKey: .healthNextKind) {
            healthNextKind = value
        } else if let value = try container.decodeIfPresent(String.self, forKey: .healthNextKind) {
            healthNextKind = HealthKind(rawValue: value) ?? .water
        }
        healthSnoozeUntil = try container.decodeIfPresent(Date.self, forKey: .healthSnoozeUntil)
        healthPausedUntil = try container.decodeIfPresent(Date.self, forKey: .healthPausedUntil)
        if let value = try container.decodeIfPresent(HealthKind.self, forKey: .healthPendingKind) {
            healthPendingKind = value
        } else if let value = try container.decodeIfPresent(String.self, forKey: .healthPendingKind) {
            healthPendingKind = HealthKind(rawValue: value)
        }

        activeTurns = try container.decodeIfPresent([String: Date].self, forKey: .activeTurns) ?? [:]
        waitingCalls = try container.decodeIfPresent([String: WaitingCall].self, forKey: .waitingCalls) ?? [:]
        if waitingCalls.isEmpty,
           let legacyIDs = try container.decodeIfPresent([String].self, forKey: .waitingCallIDs) {
            let legacyDate = try container.decodeIfPresent(Date.self, forKey: .lastWorkActivity) ?? Date()
            waitingCalls = Dictionary(uniqueKeysWithValues: legacyIDs.map { ($0, WaitingCall(at: legacyDate, turnID: nil)) })
        }
        feedbackPhase = try container.decodeIfPresent(CompanionPhase.self, forKey: .feedbackPhase)
        feedbackUntil = try container.decodeIfPresent(Date.self, forKey: .feedbackUntil)

        cursors = try container.decodeIfPresent([String: FileCursor].self, forKey: .cursors) ?? [:]
        processedKeys = try container.decodeIfPresent([String].self, forKey: .processedKeys) ?? []
        lastAnnouncementKind = try container.decodeIfPresent(LinkEventKind.self, forKey: .lastAnnouncementKind)
        lastAnnouncementAt = try container.decodeIfPresent(Date.self, forKey: .lastAnnouncementAt)
        lastWalkAt = try container.decodeIfPresent(Date.self, forKey: .lastWalkAt)
        lastSavedAt = try container.decodeIfPresent(Date.self, forKey: .lastSavedAt) ?? Date()

        if sourceSchema < qiuqiuSchemaVersion {
            // v1 task/focus statistics and live phase are not part of 2.0. Keep the
            // privacy-safe file cursors and health preference for a clean handoff,
            // but do not resurrect stale turns or old command feedback.
            activeTurns = [:]
            waitingCalls = [:]
            feedbackPhase = nil
            feedbackUntil = nil
            healthAccumulated = 0
            let hadLegacyWork = try container.decodeIfPresent(Date.self, forKey: .lastWorkActivity) != nil
            healthCycleStarted = healthPendingKind != nil || hadLegacyWork
            lastAnnouncementKind = nil
            lastAnnouncementAt = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(qiuqiuSchemaVersion, forKey: .schemaVersion)
        try container.encode(healthEnabled, forKey: .healthEnabled)
        try container.encode(motionEnabled, forKey: .motionEnabled)
        try container.encode(walkingEnabled, forKey: .walkingEnabled)
        try container.encode(petSize, forKey: .petSize)
        try container.encodeIfPresent(position, forKey: .position)
        try container.encode(healthCycleStarted, forKey: .healthCycleStarted)
        try container.encode(healthAccumulated, forKey: .healthAccumulated)
        try container.encode(healthNextKind, forKey: .healthNextKind)
        try container.encodeIfPresent(healthSnoozeUntil, forKey: .healthSnoozeUntil)
        try container.encodeIfPresent(healthPausedUntil, forKey: .healthPausedUntil)
        try container.encodeIfPresent(healthPendingKind, forKey: .healthPendingKind)
        try container.encode(activeTurns, forKey: .activeTurns)
        try container.encode(waitingCalls, forKey: .waitingCalls)
        try container.encodeIfPresent(feedbackPhase, forKey: .feedbackPhase)
        try container.encodeIfPresent(feedbackUntil, forKey: .feedbackUntil)
        try container.encode(cursors, forKey: .cursors)
        try container.encode(processedKeys, forKey: .processedKeys)
        try container.encodeIfPresent(lastAnnouncementKind, forKey: .lastAnnouncementKind)
        try container.encodeIfPresent(lastAnnouncementAt, forKey: .lastAnnouncementAt)
        try container.encodeIfPresent(lastWalkAt, forKey: .lastWalkAt)
        try container.encode(lastSavedAt, forKey: .lastSavedAt)
    }
}

final class StateStore {
    let directory: URL
    let stateURL: URL
    let legacyStateURL: URL
    let statusURL: URL
    let commandsURL: URL

    init(baseDirectory: URL? = nil) {
        let environmentBase = ProcessInfo.processInfo.environment["QIUQIU_SUPPORT_BASE"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let base = baseDirectory ?? environmentBase ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = base.appendingPathComponent(qiuqiuSupportName, isDirectory: true)
        stateURL = directory.appendingPathComponent("state-v2.json")
        legacyStateURL = directory.appendingPathComponent("state.json")
        statusURL = directory.appendingPathComponent("status.json")
        commandsURL = directory.appendingPathComponent("Commands", isDirectory: true)
        try? FileManager.default.createDirectory(at: commandsURL, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: commandsURL.path)
    }

    func load() -> PersistentState {
        let sourceURL = FileManager.default.fileExists(atPath: stateURL.path) ? stateURL : legacyStateURL
        guard let data = try? Data(contentsOf: sourceURL) else { return PersistentState() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PersistentState.self, from: data)) ?? PersistentState()
    }

    func save(_ state: PersistentState) {
        var copy = state
        copy.lastSavedAt = Date()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(copy) else { return }
        try? data.write(to: stateURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }
}

struct LinkEvent: Equatable {
    let kind: LinkEventKind
    let at: Date
    let turnID: String?
    let callID: String?
}

enum MetadataScanner {
    private struct SessionLine: Decodable {
        struct Payload: Decodable {
            let type: String?
            let name: String?
            let turnID: String?
            let callID: String?
            let timestamp: String?

            private enum CodingKeys: String, CodingKey {
                case type, name, timestamp
                case turnID = "turn_id"
                case callID = "call_id"
            }
        }

        let type: String?
        let timestamp: String?
        let turnID: String?
        let callID: String?
        let payload: Payload?

        private enum CodingKeys: String, CodingKey {
            case type, timestamp, payload
            case turnID = "turn_id"
            case callID = "call_id"
        }
    }

    private static let fractionalISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let basicISO8601 = ISO8601DateFormatter()

    private static func date(_ value: String?) -> Date {
        guard let value else {
            return Date()
        }
        return fractionalISO8601.date(from: value) ?? basicISO8601.date(from: value) ?? Date()
    }

    static func event(from line: Data) -> LinkEvent? {
        // JSONDecoder only maps the metadata whitelist above. Task text, tool arguments,
        // file contents, and agent replies are unknown fields and are never retained.
        guard let envelope = try? JSONDecoder().decode(SessionLine.self, from: line),
              let payload = envelope.payload else { return nil }
        let at = date(envelope.timestamp ?? payload.timestamp)
        let turnID = payload.turnID ?? envelope.turnID
        let callID = payload.callID ?? envelope.callID

        if envelope.type == "event_msg" {
            switch payload.type {
            case "task_started":
                return LinkEvent(kind: .taskStarted, at: at, turnID: turnID, callID: nil)
            case "task_complete":
                return LinkEvent(kind: .taskComplete, at: at, turnID: turnID, callID: nil)
            case "turn_aborted":
                return LinkEvent(kind: .turnAborted, at: at, turnID: turnID, callID: nil)
            default:
                break
            }
        }
        if payload.type == "function_call", payload.name == "request_user_input" {
            return LinkEvent(kind: .inputRequested, at: at, turnID: turnID, callID: callID)
        }
        if payload.type == "function_call_output" {
            return LinkEvent(kind: .inputAnswered, at: at, turnID: turnID, callID: callID)
        }
        return nil
    }
}

struct EventEffect: Equatable {
    var announcement: String?
    var animation: PetAnimationState?
    var animationDuration: TimeInterval = 0
    var showsCodexButton = false
}

enum CompanionReducer {
    private static let workStaleInterval: TimeInterval = 15 * 60
    private static let waitingStaleInterval: TimeInterval = 2 * 60 * 60
    private static let announcementMergeInterval: TimeInterval = 3

    static func handle(_ event: LinkEvent, state: inout PersistentState, now: Date = Date()) -> EventEffect? {
        let identifier: String
        switch event.kind {
        case .inputRequested, .inputAnswered:
            identifier = event.callID ?? event.turnID ?? "missing"
        case .taskStarted, .taskComplete, .turnAborted:
            identifier = event.turnID ?? event.callID ?? "missing"
        }
        let processedKey = "\(event.kind.rawValue):\(identifier)"
        if state.processedKeys.contains(processedKey) { return nil }
        state.processedKeys.append(processedKey)
        if state.processedKeys.count > 2_000 {
            state.processedKeys.removeFirst(state.processedKeys.count - 2_000)
        }

        let safeEventDate = min(event.at, now.addingTimeInterval(5))
        let age = max(0, now.timeIntervalSince(safeEventDate))
        let isFresh = age <= 5
        var effect = EventEffect()

        switch event.kind {
        case .taskStarted:
            guard let turnID = event.turnID else { return nil }
            state.healthCycleStarted = true
            state.feedbackPhase = nil
            state.feedbackUntil = nil
            if age <= workStaleInterval { state.activeTurns[turnID] = safeEventDate }
            effect.announcement = isFresh ? "Codex 开始处理" : nil
            effect.animation = .working

        case .inputRequested:
            guard let callID = event.callID, age <= waitingStaleInterval else { return nil }
            state.waitingCalls[callID] = WaitingCall(at: safeEventDate, turnID: event.turnID)
            if let turnID = event.turnID, state.activeTurns[turnID] != nil {
                state.activeTurns[turnID] = safeEventDate
            }
            state.feedbackPhase = nil
            state.feedbackUntil = nil
            effect.announcement = isFresh ? "Codex 在等你确认" : nil
            effect.animation = .waiting
            effect.showsCodexButton = true

        case .inputAnswered:
            guard let callID = event.callID else { return nil }
            state.waitingCalls.removeValue(forKey: callID)
            if let turnID = event.turnID, state.activeTurns[turnID] != nil {
                state.activeTurns[turnID] = safeEventDate
            }

        case .taskComplete:
            guard let turnID = event.turnID else { return nil }
            state.activeTurns.removeValue(forKey: turnID)
            state.waitingCalls = state.waitingCalls.filter { $0.value.turnID != turnID }
            if isFresh {
                state.feedbackPhase = .completed
                state.feedbackUntil = now.addingTimeInterval(4)
                effect.announcement = "这一轮完成了"
                effect.animation = .jumping
                effect.animationDuration = 4
            }

        case .turnAborted:
            guard let turnID = event.turnID else { return nil }
            state.activeTurns.removeValue(forKey: turnID)
            state.waitingCalls = state.waitingCalls.filter { $0.value.turnID != turnID }
            if isFresh {
                state.feedbackPhase = .aborted
                state.feedbackUntil = now.addingTimeInterval(4)
                effect.announcement = "这一轮已停止"
                effect.animation = .failed
                effect.animationDuration = 4
            }
        }

        if let announcement = effect.announcement {
            let shouldMerge = state.lastAnnouncementKind == event.kind &&
                (state.lastAnnouncementAt.map { abs(safeEventDate.timeIntervalSince($0)) <= announcementMergeInterval } ?? false)
            if shouldMerge {
                effect.announcement = nil
            } else {
                state.lastAnnouncementKind = event.kind
                state.lastAnnouncementAt = safeEventDate
                effect.announcement = announcement
            }
        }
        return effect
    }

    @discardableResult
    static func prune(_ state: inout PersistentState, now: Date = Date()) -> Bool {
        let activeCount = state.activeTurns.count
        let waitingCount = state.waitingCalls.count
        let feedbackPhase = state.feedbackPhase
        let feedbackUntil = state.feedbackUntil
        let announcementKind = state.lastAnnouncementKind
        let announcementAt = state.lastAnnouncementAt
        state.activeTurns = state.activeTurns.filter { now.timeIntervalSince($0.value) <= workStaleInterval }
        state.waitingCalls = state.waitingCalls.filter { now.timeIntervalSince($0.value.at) <= waitingStaleInterval }
        if let until = state.feedbackUntil, now >= until {
            state.feedbackPhase = nil
            state.feedbackUntil = nil
        }
        if let at = state.lastAnnouncementAt, now.timeIntervalSince(at) > announcementMergeInterval {
            state.lastAnnouncementKind = nil
            state.lastAnnouncementAt = nil
        }
        return activeCount != state.activeTurns.count ||
            waitingCount != state.waitingCalls.count ||
            feedbackPhase != state.feedbackPhase ||
            feedbackUntil != state.feedbackUntil ||
            announcementKind != state.lastAnnouncementKind ||
            announcementAt != state.lastAnnouncementAt
    }

    static func phase(_ state: PersistentState, now: Date = Date()) -> CompanionPhase {
        if state.waitingCalls.contains(where: { now.timeIntervalSince($0.value.at) <= waitingStaleInterval }) {
            return .waiting
        }
        if let feedback = state.feedbackPhase,
           let until = state.feedbackUntil,
           now < until {
            return feedback
        }
        if state.activeTurns.contains(where: { now.timeIntervalSince($0.value) <= workStaleInterval }) {
            return .working
        }
        return .idle
    }

    static func shouldPresentAutomatically(_ effect: EventEffect, phase: CompanionPhase) -> Bool {
        phase != .waiting || effect.showsCodexButton
    }

    static func presentation(
        phase: CompanionPhase,
        reaction: PetAnimationState?,
        reactionActive: Bool,
        healthVisible: Bool,
        motionEnabled: Bool
    ) -> PetPresentation {
        let animation: PetAnimationState
        if phase == .waiting {
            animation = .waiting
        } else if reactionActive, let reaction {
            animation = reaction
        } else if healthVisible {
            animation = .review
        } else {
            switch phase {
            case .working: animation = .working
            case .waiting: animation = .waiting
            case .completed: animation = .jumping
            case .aborted: animation = .failed
            case .idle: animation = .idle
            }
        }

        let mayAnimateReaction = motionEnabled && phase != .waiting && reactionActive && reaction != nil
        return mayAnimateReaction ? .animatedOnce(animation) : .still(animation)
    }
}
