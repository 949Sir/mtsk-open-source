import Foundation
import Testing
@testable import mtsk

/// 连续合成扩展到单人听书与语音包/所有非系统文件型 Provider。
/// 覆盖状态清单：单人合并、断句/引号/空行边界、段长与 Cue 上限、语音包能力、会话合并后的偏移定位。
@Suite("TTS continuous synthesis for single voice and voice packs", .serialized)
struct SpeechContinuousSynthesisTests {

    private struct FixtureFailure: Error {}

    private func makeProfile(voice: String = "voice-a") -> TTSProviderProfile {
        var profile = TTSProviderProfile.defaultOpenAI
        profile.name = "连续合成测试语音"
        profile.voice = voice
        return profile
    }

    private func makeSingleConfig(profile: TTSProviderProfile) -> SpeechRoleConfiguration {
        var config = SpeechRoleConfiguration()
        config.listeningMode = .single
        config.singleProfileID = profile.id
        config.singleVoice = profile.voice
        return config
    }

    private func makeBaseSegments(text: String, profile: TTSProviderProfile) -> (SpeechRoleConfiguration, [SpeechSegment]) {
        let config = makeSingleConfig(profile: profile)
        let base = config.playbackSegments(
            text: text,
            chapterID: "ch",
            sourceID: "src",
            segmentChapterID: "0",
            profiles: [profile, .defaultSystem],
            fallback: profile
        )
        return (config, base)
    }

    private func plan(
        base: [SpeechSegment],
        text: String,
        config: SpeechRoleConfiguration,
        profile: TTSProviderProfile,
        flag: SpeechDirectorFeatureFlag.Configuration,
        policy: SpeechSynthesisPlanner.Policy = .init()
    ) -> [SpeechSegment] {
        SpeechSynthesisPlanner.planSegments(
            base,
            chapterText: text,
            roleConfiguration: config,
            profiles: [profile, .defaultSystem],
            fallback: profile,
            featureFlag: flag,
            capabilityResolver: { _ in
                TTSProviderCapabilities(supportsContinuousSynthesis: true, maxInputLength: 1_000)
            },
            policy: policy
        )
    }

    private func manualSegments(_ sentences: [String]) -> (String, [SpeechSegment]) {
        let text = sentences.joined()
        let ns = text as NSString
        var location = 0
        var segments: [SpeechSegment] = []
        for (idx, sentence) in sentences.enumerated() {
            let range = NSRange(location: location, length: (sentence as NSString).length)
            location += range.length
            segments.append(SpeechSegment(
                id: "manual_\(idx)",
                chapterID: "ch",
                sourceParagraphIndex: 0,
                sourceUTF16Range: range,
                text: ns.substring(with: range)
            ))
        }
        return (text, segments)
    }

    // MARK: - 单人连续合并

    @Test func singleVoiceMergesShortSentencesWithoutRelyingOnSingleVoiceFlag() {
        let profile = makeProfile()
        let text = "风停了。雨也停了。窗外的灯一盏盏亮起来。她放下书，听见远处有人轻轻敲门。门外没有人。只有脚步声慢慢远了。"
        let (config, base) = makeBaseSegments(text: text, profile: profile)
        #expect(base.count == 6)

        // allowSingleVoice=false、allowsMultipleRoles=false 也必须对单人听书生效。
        let flag = SpeechDirectorFeatureFlag.Configuration(
            isEnabled: false,
            allowSingleVoice: false,
            enableContinuousSynthesis: true,
            sanitizeMiMoAudioTagBrackets: false,
            useAdaptiveDirector: false
        )
        let planned = plan(
            base: base,
            text: text,
            config: config,
            profile: profile,
            flag: flag
        )

        #expect(planned.count == 2)
        #expect(planned.count < base.count)
        #expect(planned.flatMap(\.cues).count == base.flatMap(\.cues).count)
        #expect(planned.flatMap(\.cues).map(\.id) == base.flatMap(\.cues).map(\.id))
        let ns = text as NSString
        for segment in planned {
            #expect(segment.text == ns.substring(with: segment.sourceUTF16Range))
            #expect(segment.text.count <= 220)
            #expect(segment.cues.count <= 4)
            #expect(segment.cues.allSatisfy { $0.segmentID == segment.id })
            #expect(segment.cues.allSatisfy {
                ns.substring(with: $0.sourceUTF16Range) == $0.text
            })
            let cueRanges = segment.cues.map(\.sourceUTF16Range)
            #expect(zip(cueRanges, cueRanges.dropFirst()).allSatisfy { pair in
                NSMaxRange(pair.0) <= pair.1.location
            })
            #expect(segment.cues.allSatisfy {
                $0.sourceUTF16Range.location >= segment.sourceUTF16Range.location
                    && NSMaxRange($0.sourceUTF16Range) <= NSMaxRange(segment.sourceUTF16Range)
            })
        }
        #expect(planned.map(\.text).allSatisfy { $0.hasSuffix("。") })
    }

    @Test func disabledFlagKeepsPerSentenceSegmentsUnchanged() {
        let profile = makeProfile()
        let text = "第一句。第二句。第三句。"
        let (config, base) = makeBaseSegments(text: text, profile: profile)
        let flag = SpeechDirectorFeatureFlag.Configuration(enableContinuousSynthesis: false)
        let planned = plan(
            base: base,
            text: text,
            config: config,
            profile: profile,
            flag: flag
        )
        #expect(planned.map(\.id) == base.map(\.id))
        #expect(planned.map(\.text) == base.map(\.text))
    }

    @Test func singleVoicePreservesBlankLinesAndDialogueTurnBoundaries() {
        let profile = makeProfile()
        let flag = SpeechDirectorFeatureFlag.Configuration(enableContinuousSynthesis: true)

        // 空行场景分隔不合并。
        let blankLineText = "第一段短句。\n\n第二段短句。"
        let blankLine = makeBaseSegments(text: blankLineText, profile: profile)
        let plannedBlank = plan(
            base: blankLine.1,
            text: blankLineText,
            config: blankLine.0,
            profile: profile,
            flag: flag
        )
        #expect(plannedBlank.map(\.text) == ["第一段短句。", "第二段短句。"])

        // 单换行对话轮次不合并（前句以右引号结尾 / 后句以左引号开头）。
        let dialogueText = "“你来了。”\n他点点头。"
        let dialogue = makeBaseSegments(text: dialogueText, profile: profile)
        let plannedDialogue = plan(
            base: dialogue.1,
            text: dialogueText,
            config: dialogue.0,
            profile: profile,
            flag: flag
        )
        #expect(plannedDialogue.map(\.text) == ["“你来了。”", "他点点头。"])

        // 单换行普通叙述允许合并，且保留原文换行子串。
        let narrationText = "夜色渐深。\n远处传来钟声。"
        let narration = makeBaseSegments(text: narrationText, profile: profile)
        let plannedNarration = plan(
            base: narration.1,
            text: narrationText,
            config: narration.0,
            profile: profile,
            flag: flag
        )
        #expect(plannedNarration.count == 1)
        #expect(plannedNarration.first?.text == narrationText)
    }

    @Test func mergedLengthAndCueCapsHoldForLongSingleVoiceRuns() {
        let profile = makeProfile()
        let sentence = String(repeating: "灯", count: 40) + "。"
        let sentences = Array(repeating: sentence, count: 6)
        let (text, base) = manualSegments(sentences)
        let config = makeSingleConfig(profile: profile)
        let flag = SpeechDirectorFeatureFlag.Configuration(enableContinuousSynthesis: true)
        let planned = plan(base: base, text: text, config: config, profile: profile, flag: flag)

        #expect(planned.count == 2)
        for segment in planned {
            #expect(segment.cues.count <= 4)
            #expect(segment.text.count <= 220)
            #expect(segment.text == (text as NSString).substring(with: segment.sourceUTF16Range))
            #expect(segment.cues.allSatisfy { $0.segmentID == segment.id })
        }

        // 单段超过 220 字素上限时不得合并成超长段。
        let longA = String(repeating: "夜", count: 129) + "。"
        let longB = String(repeating: "风", count: 129) + "。"
        let (longText, longBase) = manualSegments([longA, longB])
        let plannedLong = plan(base: longBase, text: longText, config: config, profile: profile, flag: flag)
        #expect(plannedLong.count == 2)
        #expect(plannedLong.map(\.text) == [longA, longB])
    }

    @Test func systemVoiceIsNeverMerged() {
        var systemProfile = TTSProviderProfile.defaultSystem
        systemProfile.id = UUID()
        let text = "第一句。第二句。"
        let base = manualSegments(["第一句。", "第二句。"]).1
        let config = makeSingleConfig(profile: systemProfile)
        let flag = SpeechDirectorFeatureFlag.Configuration(enableContinuousSynthesis: true)
        let planned = SpeechSynthesisPlanner.planSegments(
            base,
            chapterText: text,
            roleConfiguration: config,
            profiles: [systemProfile],
            fallback: systemProfile,
            featureFlag: flag,
            capabilityResolver: { _ in TTSProviderCapabilities(supportsContinuousSynthesis: true) }
        )
        #expect(planned.map(\.id) == base.map(\.id))
        #expect(planned.count == base.count)
    }

    // MARK: - 通道能力

    @Test func allNonSystemProvidersDeclareContinuousSynthesis() {
        for kind in TTSProviderKind.allCases {
            let model = kind == .mimo ? TTSProviderProfile.defaultMiMo.model : "test-model"
            let profile = TTSProviderProfile(name: "能力-\(kind.rawValue)", kind: kind, model: model, voice: "v")
            let provider = TTSProviderFactory.makeProvider(for: profile, environment: .current)
            #expect(
                provider.capabilities.supportsContinuousSynthesis == (kind != .system),
                "kind=\(kind.rawValue)"
            )
        }
    }

    @Test func configuredHttpAndOfflineVoicePacksDeclareContinuousSynthesis() {
        let rule = LegadoHTTPTTSRule(
            id: 9001,
            name: "HTTP 语音包",
            url: "https://example.com/tts",
            contentType: "audio/mpeg"
        )
        let httpProfile = TTSProviderProfile(
            name: "HTTP 语音包",
            kind: .httpTTS,
            endpoint: "https://example.com/tts",
            voice: "v",
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: rule)
        )
        let httpProvider = TTSProviderFactory.makeProvider(for: httpProfile, environment: .current)
        #expect(httpProvider.capabilities.supportsContinuousSynthesis)

        let pack = OfflineVoicePackDescriptor(
            packID: "offline-test",
            directoryName: "offline-test",
            engine: .vitsPiper,
            modelRelativePath: "model.onnx",
            tokensRelativePath: "tokens.txt"
        )
        let localProfile = TTSProviderProfile(
            name: "本地离线语音包",
            kind: .localModel,
            voice: "0",
            voicePackConfig: TTSVoicePackConfig(origin: .localOfflineModel, offlinePack: pack)
        )
        let localProvider = LocalModelTTSProvider(profile: localProfile)
        #expect(localProvider.capabilities.supportsContinuousSynthesis)
    }

    // MARK: - 会话集成

    @MainActor
    @Test func singleVoiceVoicePackSessionMergesAndKeepsCueOffsets() async throws {
        let sentences = [
            "第一句很短。",
            "第二句也不长。",
            "第三句接着来。",
            "第四句继续。",
            "第五句来了。",
            "第六句收尾。"
        ]
        let text = sentences.joined()
        let rule = LegadoHTTPTTSRule(
            id: 9002,
            name: "会话 HTTP 语音包",
            url: "https://example.com/tts",
            contentType: "audio/mpeg"
        )
        var profile = TTSProviderProfile(
            name: "会话 HTTP 语音包",
            kind: .httpTTS,
            endpoint: "https://example.com/tts",
            voice: "voice-a",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav),
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: rule)
        )
        profile.id = UUID()
        let provider = ControlledTTSProvider(
            id: profile.id.uuidString,
            kind: .httpTTS,
            capabilities: TTSProviderCapabilities(supportsContinuousSynthesis: true, maxInputLength: 1_000),
            responder: { request in
                .audio(TTSAudioArtifact(
                    audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2),
                    format: .wav,
                    duration: 0.2
                ))
            }
        )

        guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-single-merge") else {
            throw FixtureFailure()
        }
        let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
        defer {
            cache.cleanup()
            temp.cleanup()
        }
        let roleStore = SpeechRoleStore(defaults: temp.defaults)
        let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
        let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
        let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
        let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
        consentStore.grant(for: profile)
        let controller = RecordingPlaybackController()
        let chapter = ReadAloudChapter(
            index: 0,
            title: "合并测试章",
            text: text,
            sourceID: "single-merge-source",
            chapterID: "single-merge-ch0",
            chapterURL: "single-merge://chapter/0"
        )
        let source = ControlledChapterSource(chapters: [chapter])
        let session = ReadAloudSessionStore(
            playbackController: controller,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
            roleStore: roleStore,
            officialGateway: OfficialReaderSpeechGateway(
                loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                send: { _ in throw URLError(.badURL) }
            ),
            audioCache: cache.cache,
            quotaStore: quota,
            premiumGateProvider: { gate },
            directorFeatureFlagProvider: {
                SpeechDirectorFeatureFlag.Configuration(enableContinuousSynthesis: true)
            },
            providerFactory: { _ in provider },
            officialServiceConfiguredProvider: { false },
            profilesProvider: { [profile, .defaultSystem] },
            secureStore: credentials,
            consentStore: consentStore
        )
        session.startFromSource(
            context: TTSRefactorFixtures.BookA.context,
            source: source,
            startChapterIndex: 0,
            initialTitle: chapter.title,
            initialText: text,
            startUTF16Offset: nil,
            voiceProfile: profile,
            singleVoiceOnly: true
        )

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && session.phase != .playing {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(session.phase == .playing)
        #expect(session.segments.count == 2)
        #expect(session.segments.flatMap(\.cues).count == 6)
        #expect(session.segments.allSatisfy { $0.cues.count <= 4 && $0.text.count <= 220 })
        let expectedPlan = ReadAloudCoordinator.synthesisPlan(
            for: session.segments[0],
            profile: profile,
            provider: provider
        )
        #expect(expectedPlan.request.text == session.segments[0].text)
        #expect(Set(provider.requests.map(\.text)) == Set(session.segments.map(\.text)))
        #expect(session.segments[0].text.contains("第一句很短。"))
        #expect(session.segments[0].text.contains("第二句也不长。"))

        let fifthOffset = (text as NSString).range(of: "第五句来了。").location
        let located = try #require(session.locateSegmentIndex(forUTF16Offset: fifthOffset))
        #expect(located == 1)
        #expect(session.segments[located].text.contains("第五句来了。"))
        #expect(session.segments[located].cues.contains { $0.text == "第五句来了。" })
    }
}
