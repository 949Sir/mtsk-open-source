import Foundation
import Testing
@testable import mtsk

/// 自适应预取窗口：按最近成功合成耗时动态调预取段数/音频缓冲。
/// 覆盖状态清单：冷启动、快引擎收缩、慢引擎扩窗、上限封顶、异常样本、失败/缓存命中不记样本、
/// profile 隔离、协调器实际发起的预取数量。
@Suite("TTS adaptive prefetch window", .serialized)
struct PrefetchWindowAdaptiveTests {

    private actor SynthesisGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var activeWaiters = 0

        var waitingCount: Int { activeWaiters }

        func wait() async {
            if isOpen { return }
            activeWaiters += 1
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
            }
            activeWaiters -= 1
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: TimeInterval

        init(_ initial: TimeInterval = 0) {
            now = initial
        }

        func read() -> TimeInterval {
            lock.withLock { now }
        }

        func advance(_ delta: TimeInterval) {
            lock.withLock { now += delta }
        }
    }

    private static let opaqueAudioBytes = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])

    private func makeSegments(count: Int, duration: TimeInterval = 2.5) -> [SpeechSegment] {
        (0..<count).map { idx in
            SpeechSegment(
                id: "seg-\(idx)",
                chapterID: "ch",
                sourceParagraphIndex: idx,
                sourceUTF16Range: NSRange(location: idx * 2, length: 1),
                text: "字",
                estimatedDuration: duration
            )
        }
    }

    private func makeProfile(voice: String = "voice-a") -> TTSProviderProfile {
        var profile = TTSProviderProfile.defaultOpenAI
        profile.name = "自适应预取测试语音"
        profile.voice = voice
        return profile
    }

    private func makeCoordinator(
        cache: TTSAudioCache,
        clock: ManualClock,
        targetBufferDuration: TimeInterval = 30,
        providerFactory: @escaping @Sendable (TTSProviderProfile) -> any TTSProvider = { profile in
            TTSProviderFactory.makeProvider(for: profile, environment: .current)
        }
    ) -> ReadAloudCoordinator {
        ReadAloudCoordinator(
            cache: cache,
            officialGateway: OfficialReaderSpeechGateway(
                loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                send: { _ in throw URLError(.badURL) }
            ),
            targetBufferDuration: targetBufferDuration,
            durationInspector: { _ in nil },
            providerFactory: providerFactory,
            officialServiceConfiguredProvider: { false },
            synthesisClock: { clock.read() }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ description: String,
        condition: @escaping @Sendable () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("等待超时：\(description)")
    }

    // MARK: - 纯策略边界

    @Test func coldStartUsesSixSegmentsUntilEnoughSamples() {
        let policy = PrefetchWindowPolicy()
        let segments = makeSegments(count: 20, duration: 2.5)

        #expect(policy.recommendedSegmentCount(recentLatencies: [], segments: segments, targetBufferDuration: 30) == 6)
        #expect(policy.recommendedSegmentCount(recentLatencies: [9.0], segments: segments, targetBufferDuration: 30) == 6)
        #expect(policy.recommendedSegmentCount(recentLatencies: [0.1, 0.1], segments: segments, targetBufferDuration: 30) < 6)
        #expect(policy.recommendedSegmentCount(recentLatencies: [0.1, 0.1], segments: [], targetBufferDuration: 30) == 0)
        #expect(policy.recommendedSegmentCount(recentLatencies: [], segments: makeSegments(count: 2), targetBufferDuration: 30) == 2)
    }

    @Test func fastEngineWindowShrinksToMinimumBufferCoverage() {
        let policy = PrefetchWindowPolicy()
        let segments = makeSegments(count: 20, duration: 2.5)

        // 0.2s 合成延迟 → 缓冲取 8s 下限：2.5s/段累计到 8s 需 4 段，低于原固定 6 段。
        let decision = policy.decision(
            recentLatencies: [0.2, 0.3, 0.25],
            segments: segments,
            targetBufferDuration: 30
        )
        #expect(decision.segmentCount == 4)
        #expect(decision.sampleCount == 3)
        #expect(decision.bufferDuration == 8)
        #expect(decision.medianLatency == 0.25)
    }

    @Test func slowEngineWindowExpandsToCoverSynthLatency() {
        let policy = PrefetchWindowPolicy()
        let segments = makeSegments(count: 30, duration: 2.5)

        // 6s 合成耗时 → 3*6+4 = 22s 目标缓冲 → 2.5s/段需 9 段，明显多于原固定 6 段。
        let decision = policy.decision(
            recentLatencies: [6.0, 6.5, 5.8],
            segments: segments,
            targetBufferDuration: 90
        )
        #expect(decision.segmentCount == 9)
        #expect(decision.bufferDuration == 22)
        #expect(decision.segmentCount > policy.coldStartSegmentCount)

        // 8s 级慢引擎进一步扩到 12 段。
        let verySlow = policy.decision(
            recentLatencies: [8.0, 8.2, 7.8],
            segments: segments,
            targetBufferDuration: 90
        )
        #expect(verySlow.segmentCount == 12)
        #expect(verySlow.bufferDuration == 28)
    }

    @Test func extremeLatencyIsCappedAtTwentySegmentsAndTargetBuffer() {
        let policy = PrefetchWindowPolicy()
        let shortSegments = makeSegments(count: 40, duration: 1.0)

        // 20s 合成耗时 → 64s 缓冲，但段数硬封顶 20，且不超过 targetBufferDuration。
        let cappedByCount = policy.decision(
            recentLatencies: [20.0, 20.0, 20.0],
            segments: shortSegments,
            targetBufferDuration: 90
        )
        #expect(cappedByCount.segmentCount == 20)
        #expect(cappedByCount.bufferDuration == 64)

        let cappedByTarget = policy.decision(
            recentLatencies: [20.0, 20.0, 20.0],
            segments: shortSegments,
            targetBufferDuration: 30
        )
        #expect(cappedByTarget.segmentCount == 20)
        #expect(cappedByTarget.bufferDuration == 30)
    }

    @Test func mergedLongSegmentsKeepAtLeastTwoSegmentWindow() {
        let policy = PrefetchWindowPolicy()
        let longSegments = makeSegments(count: 10, duration: 30)

        let decision = policy.decision(
            recentLatencies: [0.3, 0.3],
            segments: longSegments,
            targetBufferDuration: 90
        )
        #expect(decision.segmentCount == 2)
        #expect(decision.bufferDuration == 8)
    }

    @Test func medianResistsSingleOutlierAndIgnoresInvalidSamples() {
        let policy = PrefetchWindowPolicy()
        let segments = makeSegments(count: 20, duration: 2.5)

        // 最新一条异常大值不应主导窗口（中位数仍约 0.3s）。
        let robust = policy.decision(
            recentLatencies: [0.3, 0.3, 0.3, 0.3, 0.3, 30.0],
            segments: segments,
            targetBufferDuration: 30
        )
        #expect(robust.segmentCount == 4)
        #expect(robust.medianLatency == 0.3)

        // 负值/NaN 不计入可用样本，只剩 1 条有效样本时仍按冷启动处理。
        let invalidFiltered = policy.decision(
            recentLatencies: [-1, .nan, 9.0],
            segments: segments,
            targetBufferDuration: 30
        )
        #expect(invalidFiltered.segmentCount == 6)
        #expect(invalidFiltered.sampleCount == 1)
    }

    // MARK: - 协调器样本记录与隔离

    @Test func coordinatorRecordsOnlySuccessfulUncachedSynthesesPerProfile() async throws {
        let temporaryCache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer { temporaryCache.cleanup() }
        let clock = ManualClock()
        let provider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            if request.text.contains("失败") {
                throw TTSServiceError.synthesisFailed("fixture failure")
            }
            if request.text.contains("慢") {
                clock.advance(6)
            } else if request.text.contains("快") {
                clock.advance(0.2)
            }
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let coordinator = makeCoordinator(cache: temporaryCache.cache, clock: clock)
        let profileA = makeProfile(voice: "voice-a")
        var profileB = makeProfile(voice: "voice-b")
        profileB.id = UUID()
        var profileC = TTSProviderProfile.defaultOpenAI
        profileC.id = UUID()

        // 慢引擎 profile A：两次成功合成记录 6s 样本。
        for suffix in ["一", "二"] {
            let segment = SpeechSegment(
                id: "slow-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "慢\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profileA, provider: provider, sessionGeneration: 1
            )
        }
        let slowSamples = await coordinator.debugSynthesisLatencySamples(for: profileA.id)
        #expect(slowSamples.count == 2)
        #expect(slowSamples.allSatisfy { abs($0 - 6) < 1e-9 })

        // 快引擎 profile B：样本与 A 隔离，窗口收缩到 4 段。
        for suffix in ["一", "二"] {
            let segment = SpeechSegment(
                id: "fast-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "快\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profileB, provider: provider, sessionGeneration: 2
            )
        }
        let fastSamples = await coordinator.debugSynthesisLatencySamples(for: profileB.id)
        #expect(fastSamples.count == 2)
        #expect(fastSamples.allSatisfy { abs($0 - 0.2) < 1e-9 })

        let segments = makeSegments(count: 20, duration: 2.5)
        let slowDecision = await coordinator.prefetchWindowDecision(for: segments, profile: profileA)
        let fastDecision = await coordinator.prefetchWindowDecision(for: segments, profile: profileB)
        #expect(slowDecision.segmentCount == 9)
        #expect(fastDecision.segmentCount == 4)

        // 失败不记录样本：profile C 仍走冷启动窗口 6。
        let failingSegment = SpeechSegment(
            id: "fail", chapterID: "ch", sourceParagraphIndex: 0,
            sourceUTF16Range: NSRange(location: 0, length: 4), text: "失败句。"
        )
        do {
            _ = try await coordinator.loadPlayableAudio(
                for: failingSegment, profile: profileC, provider: provider, sessionGeneration: 3
            )
            Issue.record("失败合成应抛出错误")
        } catch {
            // expected
        }
        #expect(await coordinator.debugSynthesisLatencySamples(for: profileC.id).isEmpty)
        let coldDecision = await coordinator.prefetchWindowDecision(for: segments, profile: profileC)
        #expect(coldDecision.segmentCount == 6)

        // 缓存命中不调用 Provider、也不记录样本。
        let cachedSegment = SpeechSegment(
            id: "cached", chapterID: "ch", sourceParagraphIndex: 0,
            sourceUTF16Range: NSRange(location: 0, length: 3), text: "缓存句。"
        )
        let cachedPlan = ReadAloudCoordinator.synthesisPlan(
            for: cachedSegment,
            profile: profileC,
            provider: provider
        )
        _ = try temporaryCache.cache.store(
            data: Self.opaqueAudioBytes,
            format: cachedPlan.request.format,
            for: cachedPlan.cacheKey
        )
        let beforeHit = provider.synthesisCount
        _ = try await coordinator.loadPlayableAudio(
            for: cachedSegment, profile: profileC, provider: provider, sessionGeneration: 4
        )
        #expect(provider.synthesisCount == beforeHit)
        #expect(await coordinator.debugSynthesisLatencySamples(for: profileC.id).isEmpty)
        let afterHitDecision = await coordinator.prefetchWindowDecision(for: segments, profile: profileC)
        #expect(afterHitDecision.segmentCount == 6)
    }

    @Test func coordinatorLaunchesOnlyAdaptiveWindowAndCancelsCleanly() async throws {
        let temporaryCache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer { temporaryCache.cleanup() }
        let clock = ManualClock()
        let sampleProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            clock.advance(6)
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let coordinator = makeCoordinator(cache: temporaryCache.cache, clock: clock)
        let profile = makeProfile()

        // 先建立 2 条 6s 慢引擎样本（targetBufferDuration 30 → 9 段窗口）。
        for suffix in ["一", "二"] {
            let segment = SpeechSegment(
                id: "warm-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "预热\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profile, provider: sampleProvider, sessionGeneration: 1
            )
        }

        let gate = SynthesisGate()
        let prefetchProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            await gate.wait()
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let segments = (0..<15).map { idx in
            SpeechSegment(
                id: "prefetch-\(idx)", chapterID: "ch", sourceParagraphIndex: idx,
                sourceUTF16Range: NSRange(location: idx * 3, length: 2),
                text: "句\(idx)。",
                estimatedDuration: 2.5
            )
        }
        await coordinator.schedulePrefetch(
            segments: segments,
            from: -1,
            profile: profile,
            provider: prefetchProvider,
            sessionGeneration: 2
        )
        await waitUntil("自适应窗口 9 段全部进入 Provider") {
            prefetchProvider.synthesisCount == 9
        }
        #expect(await coordinator.debugPrefetchCount() == 9)
        #expect(prefetchProvider.synthesisCount == 9)

        let handles = await coordinator.debugPrefetchCompletionHandles()
        #expect(handles.count == 9)
        await gate.open()
        for handle in handles {
            await handle.waitForCompletion()
        }
        #expect(await coordinator.debugPrefetchCount() == 0)
    }

    @Test func multiRoleScheduleUsesSlowestResolvedProfileWindow() async throws {
        let temporaryCache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer { temporaryCache.cleanup() }
        let clock = ManualClock()
        let sampleProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            if request.text.contains("快") {
                clock.advance(0.2)
            } else if request.text.contains("慢") {
                clock.advance(8)
            }
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let coordinator = makeCoordinator(cache: temporaryCache.cache, clock: clock)
        var profileFast = makeProfile(voice: "voice-fast")
        profileFast.id = UUID()
        var profileSlow = makeProfile(voice: "voice-slow")
        profileSlow.id = UUID()

        // 同一协调器（同一会话）内：A 角色快（0.2s 两条样本），B 角色慢（8s 两条样本）。
        for (prefix, profile) in [("快", profileFast), ("慢", profileSlow)] {
            for suffix in ["一", "二"] {
                let segment = SpeechSegment(
                    id: "\(prefix)-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                    sourceUTF16Range: NSRange(location: 0, length: 2), text: "\(prefix)\(suffix)。"
                )
                _ = try await coordinator.loadPlayableAudio(
                    for: segment, profile: profile, provider: sampleProvider, sessionGeneration: 1
                )
            }
        }

        // 下一批 12 段全是 B 角色（慢引擎，2.5s/段）：应按 B 的 28s 缓冲扩到 12 段，
        // 而不是沿用默认 A profile 的 8s 缓冲只调度 4 段。
        let gate = SynthesisGate()
        let prefetchProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            await gate.wait()
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let segments = (0..<12).map { idx in
            SpeechSegment(
                id: "roleB-\(idx)", chapterID: "ch", sourceParagraphIndex: idx,
                sourceUTF16Range: NSRange(location: idx * 3, length: 2),
                text: "多\(idx)。",
                estimatedDuration: 2.5
            )
        }
        let resolvedProfiles = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, profileSlow) })
        let resolvedProviders: [String: any TTSProvider] = Dictionary(
            uniqueKeysWithValues: segments.map { ($0.id, prefetchProvider as any TTSProvider) }
        )
        await coordinator.schedulePrefetch(
            segments: segments,
            from: -1,
            profile: profileFast,
            provider: prefetchProvider,
            sessionGeneration: 2,
            resolvedProfiles: resolvedProfiles,
            resolvedProviders: resolvedProviders
        )
        await waitUntil("混合角色实际 schedule 应按慢角色 B 拉起 12 段请求") {
            prefetchProvider.synthesisCount == 12
        }
        #expect(await coordinator.debugPrefetchCount() == 12)
        #expect(prefetchProvider.synthesisCount == 12)
        let handles = await coordinator.debugPrefetchCompletionHandles()
        await gate.open()
        for handle in handles {
            await handle.waitForCompletion()
        }
    }

    @Test func prefetchPlanFreezesPlannedSegmentsForPinningAndScheduling() async throws {
        let temporaryCache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer { temporaryCache.cleanup() }
        let clock = ManualClock()
        let coordinator = makeCoordinator(cache: temporaryCache.cache, clock: clock)
        let profile = makeProfile(voice: "voice-plan")

        // 快引擎样本：缓冲 8s。
        let fastProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            clock.advance(0.2)
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        for suffix in ["一", "二"] {
            let segment = SpeechSegment(
                id: "fast-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "快\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profile, provider: fastProvider, sessionGeneration: 1
            )
        }

        // 两个各 12s 的长段：策略下限 2 段，但第一段已超过 8s 缓冲，实际计划只含第一段（钉子与调度共用）。
        let longSegments = (0..<2).map { idx in
            SpeechSegment(
                id: "long-\(idx)", chapterID: "ch", sourceParagraphIndex: idx,
                sourceUTF16Range: NSRange(location: idx * 2, length: 2),
                text: "长段\(idx)。",
                estimatedDuration: 12
            )
        }
        let frozenPlan = await coordinator.makePrefetchPlan(for: longSegments, profile: profile)
        #expect(frozenPlan.decision.segmentCount == 2)
        #expect(frozenPlan.segments.map(\.id) == ["long-0"])

        // 之后样本变成慢引擎（8s），新计划会变成 2 段；旧冻结计划仍只调度原 1 段，不重新计算。
        let slowProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            clock.advance(8)
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        for suffix in ["三", "四"] {
            let segment = SpeechSegment(
                id: "slow-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "慢\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profile, provider: slowProvider, sessionGeneration: 2
            )
        }
        let recomputedPlan = await coordinator.makePrefetchPlan(for: longSegments, profile: profile)
        #expect(recomputedPlan.segments.count == 2)

        let gate = SynthesisGate()
        let planProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            await gate.wait()
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        await coordinator.schedulePrefetch(
            plan: frozenPlan,
            profile: profile,
            provider: planProvider,
            sessionGeneration: 3
        )
        await waitUntil("冻结计划只启动原定的 1 段") {
            planProvider.synthesisCount == 1
        }
        #expect(planProvider.synthesisCount == 1)
        #expect(await coordinator.debugPrefetchCount() == 1)
        let handles = await coordinator.debugPrefetchCompletionHandles()
        await gate.open()
        for handle in handles {
            await handle.waitForCompletion()
        }
    }

    @Test func mixedKnownFastAndUnknownProfilePlanKeepsColdStartCoverage() async throws {
        let temporaryCache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer { temporaryCache.cleanup() }
        let clock = ManualClock()
        let coordinator = makeCoordinator(cache: temporaryCache.cache, clock: clock)
        var profileFast = makeProfile(voice: "voice-fast")
        profileFast.id = UUID()
        var profileUnknown = makeProfile(voice: "voice-unknown")
        profileUnknown.id = UUID()

        let fastProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            clock.advance(0.2)
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        for suffix in ["一", "二"] {
            let segment = SpeechSegment(
                id: "known-\(suffix)", chapterID: "ch", sourceParagraphIndex: 0,
                sourceUTF16Range: NSRange(location: 0, length: 2), text: "快\(suffix)。"
            )
            _ = try await coordinator.loadPlayableAudio(
                for: segment, profile: profileFast, provider: fastProvider, sessionGeneration: 1
            )
        }

        // A 快引擎已有 0.2s 样本，B 无样本且交替出现；冷启动覆盖 6 段（2.5s×6=15s），
        // decision 与真实 makePrefetchPlan/schedule 都必须保留 6 段，不能被 8s 快缓冲截成 4 段。
        let segments = (0..<12).map { idx in
            SpeechSegment(
                id: "mix-\(idx)", chapterID: "ch", sourceParagraphIndex: idx,
                sourceUTF16Range: NSRange(location: idx * 3, length: 2),
                text: "混\(idx)。",
                estimatedDuration: 2.5
            )
        }
        let resolvedProfiles = Dictionary(uniqueKeysWithValues: segments.enumerated().map { idx, segment in
            (segment.id, idx % 2 == 0 ? profileFast : profileUnknown)
        })
        let plan = await coordinator.makePrefetchPlan(
            for: segments,
            profile: profileFast,
            resolvedProfiles: resolvedProfiles
        )
        #expect(plan.decision.segmentCount == 6)
        #expect(plan.decision.bufferDuration == 15)
        #expect(plan.segments.count == 6)

        let gate = SynthesisGate()
        let prefetchProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            await gate.wait()
            return .audio(TTSAudioArtifact(audioData: Self.opaqueAudioBytes, format: request.format))
        })
        let resolvedProviders: [String: any TTSProvider] = Dictionary(
            uniqueKeysWithValues: segments.map { ($0.id, prefetchProvider as any TTSProvider) }
        )
        await coordinator.schedulePrefetch(
            plan: plan,
            profile: profileFast,
            provider: prefetchProvider,
            sessionGeneration: 2,
            resolvedProfiles: resolvedProfiles,
            resolvedProviders: resolvedProviders
        )
        await waitUntil("混合未知 profile 的真实调度保留冷启动 6 段") {
            prefetchProvider.synthesisCount == 6
        }
        #expect(await coordinator.debugPrefetchCount() == 6)
        #expect(prefetchProvider.synthesisCount == 6)
        let handles = await coordinator.debugPrefetchCompletionHandles()
        await gate.open()
        for handle in handles {
            await handle.waitForCompletion()
        }
    }
}
