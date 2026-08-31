import Foundation

enum SelfTestRunner {
    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String, errors: inout [String]) {
        if !condition() { errors.append(message) }
    }

    static func run(atlasURL: URL?) -> Int32 {
        var errors: [String] = []
        testMetadataScanner(errors: &errors)
        testReducer(errors: &errors)
        testMigration(errors: &errors)
        testHealthSchedule(errors: &errors)
        testAnimationContract(errors: &errors)

        if let atlasURL {
            do {
                let atlas = try SpriteAtlas(url: atlasURL)
                expect(!atlas.isFallback, "atlas unexpectedly used fallback", errors: &errors)
                testMotionControl(atlas: atlas, errors: &errors)
            } catch {
                errors.append("atlas: \(error.localizedDescription)")
            }
        } else {
            errors.append("atlas path missing")
        }

        if errors.isEmpty {
            print("SELF_TEST_OK parser=structured reducer=v2 health=schedule privacy=metadata-only atlas=8x11")
            return 0
        }
        for error in errors { print("SELF_TEST_FAILED \(error)") }
        return 1
    }

    private static func testMetadataScanner(errors: inout [String]) {
        let started = """
        { "timestamp": "2026-08-06T08:00:01.123Z", "type": "event_msg", "payload": { "type": "task_started", "turn_id": "turn-1", "body": "SECRET" } }
        """
        let event = MetadataScanner.event(from: Data(started.utf8))
        expect(event?.kind == .taskStarted, "task_started not parsed", errors: &errors)
        expect(event?.turnID == "turn-1", "turn_id not parsed", errors: &errors)

        let completeWithBait = """
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"bait: \\"type\\":\\"task_started\\" SECRET"}}
        """
        let baitEvent = MetadataScanner.event(from: Data(completeWithBait.utf8))
        expect(baitEvent?.kind == .taskComplete, "task body spoofed event type", errors: &errors)

        let request = """
        {"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"call-1","turn_id":"turn-1","arguments":"SECRET"}}
        """
        let requestEvent = MetadataScanner.event(from: Data(request.utf8))
        expect(requestEvent?.kind == .inputRequested, "request_user_input not parsed", errors: &errors)
        expect(requestEvent?.callID == "call-1", "call_id not parsed", errors: &errors)
    }

    private static func testReducer(errors: inout [String]) {
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        var state = PersistentState()
        let first = LinkEvent(kind: .taskStarted, at: base, turnID: "t1", callID: nil)
        let firstEffect = CompanionReducer.handle(first, state: &state, now: base)
        expect(firstEffect?.announcement == "Codex 开始处理", "start announcement missing", errors: &errors)
        expect(CompanionReducer.phase(state, now: base) == .working, "start did not enter working", errors: &errors)
        expect(state.healthCycleStarted, "start did not arm health cycle", errors: &errors)

        let second = LinkEvent(kind: .taskStarted, at: base.addingTimeInterval(2), turnID: "t2", callID: nil)
        let secondEffect = CompanionReducer.handle(second, state: &state, now: base.addingTimeInterval(2))
        expect(secondEffect?.announcement == nil, "same-kind announcement was not merged", errors: &errors)
        expect(state.activeTurns.count == 2, "merged presentation incorrectly merged state", errors: &errors)

        let request = LinkEvent(kind: .inputRequested, at: base.addingTimeInterval(3), turnID: "t1", callID: "c1")
        let requestEffect = CompanionReducer.handle(request, state: &state, now: base.addingTimeInterval(3))
        expect(
            requestEffect.map { CompanionReducer.shouldPresentAutomatically($0, phase: .waiting) } == true,
            "waiting announcement did not retain presentation priority",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .waiting,
                reaction: .jumping,
                reactionActive: true,
                healthVisible: true,
                motionEnabled: true
            ) == .still(.waiting),
            "waiting presentation did not remain still or override reaction and health",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .idle,
                reaction: nil,
                reactionActive: false,
                healthVisible: false,
                motionEnabled: true
            ) == .still(.idle),
            "enabled motion made idle presentation loop",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .working,
                reaction: nil,
                reactionActive: false,
                healthVisible: false,
                motionEnabled: true
            ) == .still(.working),
            "enabled motion made working presentation loop",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .idle,
                reaction: nil,
                reactionActive: false,
                healthVisible: true,
                motionEnabled: true
            ) == .still(.review),
            "enabled motion made health presentation loop",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .idle,
                reaction: .waving,
                reactionActive: true,
                healthVisible: false,
                motionEnabled: true
            ) == .animatedOnce(.waving),
            "enabled motion did not allow one-shot reaction",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .idle,
                reaction: .waving,
                reactionActive: true,
                healthVisible: false,
                motionEnabled: false
            ) == .still(.waving),
            "disabled motion animated an active reaction",
            errors: &errors
        )
        expect(
            CompanionReducer.presentation(
                phase: .idle,
                reaction: .waving,
                reactionActive: false,
                healthVisible: false,
                motionEnabled: true
            ) == .still(.idle),
            "expired reaction did not return to still idle",
            errors: &errors
        )
        let secondRequest = LinkEvent(kind: .inputRequested, at: base.addingTimeInterval(3.25), turnID: "t1", callID: "c2")
        let secondRequestEffect = CompanionReducer.handle(secondRequest, state: &state, now: base.addingTimeInterval(3.25))
        expect(secondRequestEffect?.announcement == nil, "same-kind waiting announcement was not merged", errors: &errors)
        expect(secondRequestEffect?.showsCodexButton == true, "merged waiting effect lost Codex action", errors: &errors)
        expect(state.waitingCalls.count == 2, "multiple calls in one turn were incorrectly deduplicated", errors: &errors)
        let completeOther = LinkEvent(kind: .taskComplete, at: base.addingTimeInterval(4), turnID: "t2", callID: nil)
        let completeOtherEffect = CompanionReducer.handle(completeOther, state: &state, now: base.addingTimeInterval(4))
        expect(state.waitingCalls["c1"] != nil, "unrelated completion cleared waiting call", errors: &errors)
        expect(CompanionReducer.phase(state, now: base.addingTimeInterval(4)) == .waiting, "waiting did not win phase priority", errors: &errors)
        expect(
            completeOtherEffect.map { CompanionReducer.shouldPresentAutomatically($0, phase: .waiting) } == false,
            "unrelated completion could cover waiting announcement",
            errors: &errors
        )

        let third = LinkEvent(kind: .taskStarted, at: base.addingTimeInterval(4.5), turnID: "t3", callID: nil)
        let thirdEffect = CompanionReducer.handle(third, state: &state, now: base.addingTimeInterval(4.5))
        expect(
            thirdEffect.map { CompanionReducer.shouldPresentAutomatically($0, phase: .waiting) } == false,
            "unrelated start could cover waiting announcement",
            errors: &errors
        )

        let answered = LinkEvent(kind: .inputAnswered, at: base.addingTimeInterval(5), turnID: "t1", callID: "c1")
        _ = CompanionReducer.handle(answered, state: &state, now: base.addingTimeInterval(5))
        expect(state.waitingCalls["c1"] == nil, "matching input output did not clear its waiting call", errors: &errors)
        expect(state.waitingCalls["c2"] != nil, "one input output cleared a sibling waiting call", errors: &errors)
        let secondAnswer = LinkEvent(kind: .inputAnswered, at: base.addingTimeInterval(5.5), turnID: "t1", callID: "c2")
        _ = CompanionReducer.handle(secondAnswer, state: &state, now: base.addingTimeInterval(5.5))
        expect(state.waitingCalls.isEmpty, "second matching input output did not clear waiting state", errors: &errors)
        CompanionReducer.prune(&state, now: base.addingTimeInterval(9))
        expect(CompanionReducer.phase(state, now: base.addingTimeInterval(9)) == .working, "answer did not return to working after terminal feedback", errors: &errors)

        CompanionReducer.prune(&state, now: base.addingTimeInterval(16 * 60))
        expect(CompanionReducer.phase(state, now: base.addingTimeInterval(16 * 60)) == .idle, "15-minute stale task did not return idle", errors: &errors)

        var staleWaiting = PersistentState()
        staleWaiting.waitingCalls["old"] = WaitingCall(at: base, turnID: nil)
        CompanionReducer.prune(&staleWaiting, now: base.addingTimeInterval(2 * 60 * 60 + 1))
        expect(staleWaiting.waitingCalls.isEmpty, "two-hour waiting call did not expire", errors: &errors)
    }

    private static func testMigration(errors: inout [String]) {
        let fresh = PersistentState()
        expect(!fresh.motionEnabled, "fresh state should default to motion disabled", errors: &errors)
        expect(!fresh.walkingEnabled, "fresh state should default to walking disabled", errors: &errors)

        let legacy = """
        {
          "schemaVersion": 1,
          "proactiveBubbles": false,
          "healthNextKind": "stand",
          "healthAccumulated": 42,
          "waitingCallIDs": ["legacy-call"],
          "lastWorkActivity": "2026-08-06T08:00:00Z",
          "cursors": {"fixture.jsonl":{"offset":12,"inode":34}}
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let migrated = try? decoder.decode(PersistentState.self, from: Data(legacy.utf8)) else {
            errors.append("v1 state did not decode")
            return
        }
        expect(migrated.schemaVersion == 2, "v1 state did not migrate schema", errors: &errors)
        expect(!migrated.healthEnabled, "v1 bubble preference did not migrate", errors: &errors)
        expect(!migrated.motionEnabled, "v1 state should migrate with motion disabled", errors: &errors)
        expect(!migrated.walkingEnabled, "v1 state should migrate with walking disabled", errors: &errors)
        expect(migrated.healthNextKind == .stand, "v1 health kind did not migrate", errors: &errors)
        expect(migrated.waitingCalls.isEmpty, "v1 live waiting state should reset", errors: &errors)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = (try? encoder.encode(migrated)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        expect(!encoded.contains("SECRET"), "state persisted task content", errors: &errors)
        expect(!encoded.contains("completedTasks"), "state persisted removed statistics", errors: &errors)
        expect(encoded.contains("\"motionEnabled\":false"), "state did not persist motion preference", errors: &errors)

        let inconsistentV2 = """
        {"schemaVersion":2,"motionEnabled":false,"walkingEnabled":true}
        """
        let normalized = try? decoder.decode(PersistentState.self, from: Data(inconsistentV2.utf8))
        expect(normalized?.motionEnabled == false, "disabled motion did not decode", errors: &errors)
        expect(normalized?.walkingEnabled == false, "disabled motion did not suppress walking", errors: &errors)

        let preMotionV2 = """
        {"schemaVersion":2,"walkingEnabled":true}
        """
        let upgraded = try? decoder.decode(PersistentState.self, from: Data(preMotionV2.utf8))
        expect(upgraded?.motionEnabled == false, "pre-motion v2 state should default to motion disabled", errors: &errors)
        expect(upgraded?.walkingEnabled == false, "pre-motion v2 walking should be normalized off", errors: &errors)

        let activeV2 = """
        {"schemaVersion":2,"motionEnabled":true,"walkingEnabled":true}
        """
        let active = try? decoder.decode(PersistentState.self, from: Data(activeV2.utf8))
        expect(active?.motionEnabled == true, "enabled motion did not decode", errors: &errors)
        expect(active?.walkingEnabled == true, "enabled walking preference was lost", errors: &errors)

        let pausedV2 = """
        {"schemaVersion":2,"healthPausedUntil":"2033-05-18T03:33:20Z"}
        """
        let paused = try? decoder.decode(PersistentState.self, from: Data(pausedV2.utf8))
        expect(paused?.healthPausedUntil != nil, "health pause deadline did not decode", errors: &errors)
        let encodedPaused = paused.flatMap { try? encoder.encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        expect(encodedPaused.contains("healthPausedUntil"), "health pause deadline did not persist", errors: &errors)
    }

    private static func testHealthSchedule(errors: inout [String]) {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let future = now.addingTimeInterval(60)
        let past = now.addingTimeInterval(-1)
        expect(
            HealthReminderSchedule.prompt(for: .water) == "该喝水了" &&
            HealthReminderSchedule.prompt(for: .stand) == "起来活动一下，顺便看远 20 秒",
            "health reminder copy drifted",
            errors: &errors
        )
        expect(
            HealthReminderSchedule.doneButtonTitle(for: .water) == "喝过了" &&
            HealthReminderSchedule.doneButtonTitle(for: .stand) == "站过了" &&
            HealthReminderSchedule.deferButtonTitle == "延后 10 分钟" &&
            HealthReminderSchedule.pauseButtonTitle == "暂停 1 小时" &&
            HealthReminderSchedule.resumeButtonTitle == "恢复健康提醒",
            "health reminder button copy drifted",
            errors: &errors
        )
        expect(
            HealthReminderSchedule.isPaused(until: future, now: now),
            "future health pause was not active",
            errors: &errors
        )
        expect(
            !HealthReminderSchedule.isPaused(until: past, now: now),
            "expired health pause remained active",
            errors: &errors
        )
        var state = PersistentState()
        state.healthCycleStarted = true
        state.healthAccumulated = 123
        state.healthPendingKind = .water
        state.healthNextKind = .stand
        expect(
            HealthReminderSchedule.snoozePending(&state, now: now),
            "pending health reminder could not snooze",
            errors: &errors
        )
        expect(
            state.healthSnoozeUntil == now.addingTimeInterval(10 * 60),
            "health reminder snooze used the wrong deadline",
            errors: &errors
        )
        HealthReminderSchedule.toggleLongPause(&state, now: now)
        expect(
            state.healthPausedUntil == now.addingTimeInterval(60 * 60),
            "one-hour health pause used the wrong deadline",
            errors: &errors
        )
        expect(
            state.healthAccumulated == 123 && state.healthPendingKind == .water &&
            state.healthNextKind == .stand &&
            state.healthSnoozeUntil == now.addingTimeInterval(10 * 60),
            "health pause changed reminder progress or pending state",
            errors: &errors
        )
        _ = HealthReminderSchedule.advance(&state, delta: 300, now: now.addingTimeInterval(300), idleSeconds: 0)
        expect(state.healthAccumulated == 123, "health pause accumulated active time", errors: &errors)
        HealthReminderSchedule.toggleLongPause(&state, now: now.addingTimeInterval(301))
        expect(state.healthPausedUntil == nil, "active health pause did not resume", errors: &errors)
        expect(
            state.healthSnoozeUntil == now.addingTimeInterval(10 * 60),
            "resuming global health pause cancelled short snooze",
            errors: &errors
        )

        var resuming = PersistentState()
        resuming.healthCycleStarted = true
        resuming.healthAccumulated = 123
        resuming.healthPausedUntil = now.addingTimeInterval(60)
        _ = HealthReminderSchedule.advance(
            &resuming,
            delta: 30,
            now: now.addingTimeInterval(61),
            idleSeconds: 0
        )
        expect(resuming.healthPausedUntil == nil, "expired global health pause was not cleared", errors: &errors)
        expect(resuming.healthAccumulated == 153, "health accumulation did not resume after pause", errors: &errors)

        var dormant = PersistentState()
        dormant.healthAccumulated = 77
        dormant.healthPausedUntil = now.addingTimeInterval(-1)
        dormant.healthSnoozeUntil = now.addingTimeInterval(-1)
        let dormantChanged = HealthReminderSchedule.advance(
            &dormant,
            delta: 30,
            now: now,
            idleSeconds: 0
        )
        expect(dormantChanged, "dormant health deadlines were not cleaned", errors: &errors)
        expect(dormant.healthPausedUntil == nil, "expired pre-cycle pause survived", errors: &errors)
        expect(dormant.healthSnoozeUntil == nil, "expired pre-cycle snooze survived", errors: &errors)
        expect(dormant.healthAccumulated == 77, "pre-cycle cleanup accumulated health time", errors: &errors)
        expect(dormant.healthPendingKind == nil, "pre-cycle cleanup created pending reminder", errors: &errors)

        var dormantFuture = PersistentState()
        dormantFuture.healthAccumulated = 77
        dormantFuture.healthPausedUntil = future
        let dormantFutureChanged = HealthReminderSchedule.advance(
            &dormantFuture,
            delta: 30,
            now: now,
            idleSeconds: 0
        )
        expect(!dormantFutureChanged, "pre-cycle future pause changed state", errors: &errors)
        expect(dormantFuture.healthPausedUntil == future, "pre-cycle future pause was discarded", errors: &errors)
        expect(dormantFuture.healthAccumulated == 77, "pre-cycle future pause accumulated health time", errors: &errors)

        var due = PersistentState()
        due.healthCycleStarted = true
        due.healthAccumulated = HealthReminderSchedule.reminderInterval - 1
        _ = HealthReminderSchedule.advance(&due, delta: 2, now: now, idleSeconds: 0)
        expect(due.healthPendingKind == .water, "health interval did not create pending reminder", errors: &errors)
        expect(due.healthAccumulated == 0, "health interval did not reset accumulated time", errors: &errors)

        var idle = PersistentState()
        idle.healthCycleStarted = true
        _ = HealthReminderSchedule.advance(
            &idle,
            delta: 30,
            now: now,
            idleSeconds: HealthReminderSchedule.idleThreshold
        )
        expect(idle.healthAccumulated == 0, "idle session accumulated health time", errors: &errors)

        var pending = PersistentState()
        pending.healthCycleStarted = true
        pending.healthPendingKind = .stand
        expect(
            HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now,
                idleSeconds: 0,
                isQuiet: false,
                isWaiting: false,
                overlayAvailable: true
            ),
            "eligible health reminder was suppressed",
            errors: &errors
        )
        pending.healthPausedUntil = future
        expect(
            !HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now,
                idleSeconds: 0,
                isQuiet: false,
                isWaiting: false,
                overlayAvailable: true
            ),
            "global health pause did not suppress pending reminder",
            errors: &errors
        )
        pending.healthPausedUntil = nil
        expect(
            !HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now,
                idleSeconds: HealthReminderSchedule.idleThreshold,
                isQuiet: false,
                isWaiting: false,
                overlayAvailable: true
            ) &&
            !HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now,
                idleSeconds: 0,
                isQuiet: true,
                isWaiting: false,
                overlayAvailable: true
            ) &&
            !HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now,
                idleSeconds: 0,
                isQuiet: false,
                isWaiting: true,
                overlayAvailable: true
            ),
            "health presentation gates allowed idle, quiet, or waiting reminder",
            errors: &errors
        )
        pending.healthSnoozeUntil = now.addingTimeInterval(HealthReminderSchedule.shortSnoozeInterval)
        _ = HealthReminderSchedule.advance(
            &pending,
            delta: 0,
            now: now.addingTimeInterval(HealthReminderSchedule.shortSnoozeInterval + 1),
            idleSeconds: 0
        )
        expect(pending.healthSnoozeUntil == nil, "expired short snooze was not cleared", errors: &errors)
        expect(
            HealthReminderSchedule.shouldPresentPending(
                pending,
                now: now.addingTimeInterval(HealthReminderSchedule.shortSnoozeInterval + 1),
                idleSeconds: 0,
                isQuiet: false,
                isWaiting: false,
                overlayAvailable: true
            ),
            "pending health reminder did not return after short snooze",
            errors: &errors
        )
        expect(
            HealthKind.water.next == .stand && HealthKind.stand.next == .water,
            "health reminders stopped alternating",
            errors: &errors
        )
    }

    private static func testMotionControl(atlas: SpriteAtlas, errors: inout [String]) {
        let view = PetSpriteView(frame: NSRect(x: 0, y: 0, width: 140, height: 152), atlas: atlas)
        view.setMotionEnabled(false)
        view.setAnimation(.working)
        expect(!view.motionEnabled, "motion gate did not disable", errors: &errors)
        expect(view.animation == .idle, "disabled motion allowed drag-style animation", errors: &errors)
        expect(view.playbackMode == .still, "disabled motion did not stop playback", errors: &errors)
        expect(view.displayedColumn == 6, "disabled motion did not use neutral idle frame", errors: &errors)
        view.showStill(.waiting)
        expect(view.animation == .waiting, "disabled motion lost static status pose", errors: &errors)
        expect(view.playbackMode == .still, "static status pose remained animated", errors: &errors)
        view.setMotionEnabled(true)
        view.playOnce(.waving)
        expect(view.motionEnabled, "motion gate did not re-enable", errors: &errors)
        expect(view.animation == .waving, "one-shot reaction selected the wrong animation", errors: &errors)
        expect(view.playbackMode == .once, "reaction was not configured as one-shot", errors: &errors)
        view.setAnimation(.runningRight)
        expect(view.animation == .runningRight, "running playback selected the wrong animation", errors: &errors)
        expect(view.playbackMode == .looping, "movement playback did not remain looping", errors: &errors)
    }

    private static func testAnimationContract(errors: inout [String]) {
        for state in PetAnimationState.allCases {
            expect(state.frameDurations.count == state.frameCount, "\(state.rawValue) timing count mismatch", errors: &errors)
        }
        expect(PetAnimationState.idle.frameCount == 6, "neutral frame leaked into idle loop", errors: &errors)
        expect(PetAnimationState.runningRight.row == 1, "right-facing row mismatch", errors: &errors)
        expect(PetAnimationState.runningLeft.row == 2, "left-facing row mismatch", errors: &errors)
    }
}
