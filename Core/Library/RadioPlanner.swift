import Foundation

nonisolated struct RadioSelectionResult: Sendable {
    let songs: [SubsonicSong]
    let engine: String
    let reasonsBySongID: [String: String]
    let averageBPM: Int?

    init(
        songs: [SubsonicSong],
        engine: String,
        reasonsBySongID: [String: String] = [:],
        averageBPM: Int? = nil
    ) {
        self.songs = songs
        self.engine = engine
        self.reasonsBySongID = reasonsBySongID
        self.averageBPM = averageBPM
    }
}

@MainActor
enum RadioPlanner {
    /// Active Tesla-style shadow candidate evaluated silently in the background alongside
    /// production `local-v3`. Set to `nil` to pause all shadow experiments.
    static let defaultShadowPolicy: RadioShadowPolicy? = .artistCooldownV1

    static func choose(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int,
        steerMode: HeartbeatSteerMode = .flow
    ) async -> [SubsonicSong] {
        await chooseWithMetadata(
            from: catalog, seed: seed, recent: recent, avoiding: avoiding,
            behavior: behavior, favorites: favorites, settings: settings, session: session,
            limit: limit, steerMode: steerMode
        ).songs
    }

    static func chooseWithMetadata(
        from catalog: [SubsonicSong], seed: NowPlayingSong?, recent: [NowPlayingSong],
        avoiding: Set<String>, behavior: PlaybackBehaviorStore, favorites: [SubsonicSong],
        settings: AppSettings, session: NavidromeSession, limit: Int,
        steerMode: HeartbeatSteerMode = .flow,
        museStore: MuseFeatureStore = .shared,
        shadowPolicy: RadioShadowPolicy? = RadioPlanner.defaultShadowPolicy,
        analyticsStore: AnalyticsEventStore = .shared
    ) async -> RadioSelectionResult {
        let account = session.activeLibraryIdentifier
        guard !catalog.isEmpty, !account.isEmpty, behavior.activeServerURL == account else {
            return RadioSelectionResult(songs: [], engine: RadioContext.version)
        }
        let configuration = settings.aiRadioAnalysis && !session.isDemoMode ? settings.aiConfiguration : nil
        let cache = RadioTagStore.shared
        cache.activate(account: account, configuration: configuration)

        let rawMuseSnapshot: MuseFeatureSnapshot? = (settings.museAcousticRadioEnabled && !session.isDemoMode)
            ? museStore.currentSnapshot(for: account)
            : nil
        let hasUsableMuse = rawMuseSnapshot.map { snap in
            catalog.contains { snap.trustedFeature(for: $0) != nil }
        } ?? false
        let museSnapshot = hasUsableMuse ? rawMuseSnapshot : nil
        let usedEngine = museSnapshot != nil ? RadioContext.acousticVersion : RadioContext.version
        let sharedSalt: UInt64 = .random(in: .min ... .max)
        let tagsSnapshot = cache.tags()

        let context = RadioContext(
            seed: seed,
            recent: recent,
            avoidIDs: avoiding,
            tags: tagsSnapshot,
            museSnapshot: museSnapshot,
            steerMode: steerMode,
            shadowPolicy: .production,
            salt: sharedSalt
        )
        let timeProfile = behavior.listeningProfile(
            sessions: analyticsStore.archivedListeningSessions
        )
        let behaviorSnapshot = behavior.items
        let mutedSnapshot = behavior.mutedIDs()
        let ranked = try? await PersonalizedRecommendationEngine.recommendInBackground(
            songs: catalog, behavior: behaviorSnapshot, favorites: favorites,
            timeOfDayProfile: timeProfile, excludedSongIDs: mutedSnapshot,
            radio: context, limit: limit
        )
        guard !Task.isCancelled, session.activeLibraryIdentifier == account,
              behavior.activeServerURL == account, let ranked else {
            return RadioSelectionResult(songs: [], engine: usedEngine)
        }
        let muted = behavior.mutedIDs()
        let filteredRanked = ranked.filter { !muted.contains($0.song.id) }
        let selected = filteredRanked.map(\.song)

        let now = Date()
        let behaviorByID = Dictionary(uniqueKeysWithValues: behaviorSnapshot.map { ($0.id, $0) })
        let favoriteIDs = Set(favorites.map(\.id))
        let seedFeature = seed.flatMap { museSnapshot?.trustedFeature(for: $0) }
        var reasonsBySongID: [String: String] = [:]
        var bpmSamples: [Double] = []
        for rec in filteredRanked {
            let feature = museSnapshot?.trustedFeature(for: rec.song)
            if let bpm = feature?.bpm ?? rec.song.bpm.map(Double.init), (30...260).contains(bpm) {
                bpmSamples.append(bpm)
            }
            let sim: Double? = {
                guard let seedFeature, let feature, let museSnapshot else { return nil }
                return museSnapshot.cosineSimilarity(from: seedFeature, to: feature)
            }()
            reasonsBySongID[rec.song.id] = RadioContext.acousticReasonBadge(
                for: rec.song,
                feature: feature,
                calibratedVibes: feature.flatMap { museSnapshot?.calibratedVibes(for: $0) },
                similarity: sim,
                steerMode: steerMode,
                summary: behaviorByID[rec.song.id],
                isFavorite: favoriteIDs.contains(rec.song.id),
                fallbackReason: rec.reason,
                now: now,
                seedFeature: seedFeature
            )
        }
        let avgBPM: Int? = bpmSamples.isEmpty
            ? nil
            : Int((bpmSamples.reduce(0, +) / Double(bpmSamples.count)).rounded())

        // local-v3 uses local AudioMuse embeddings and never consumes RadioTagStore tags;
        // only schedule background DeepSeek tagging as a fallback when AudioMuse is unavailable.
        if museSnapshot == nil, let configuration, !selected.isEmpty {
            cache.schedule(songs: selected, configuration: configuration) { [weak settings, weak session] in
                guard let settings, let session else { return false }
                return session.activeLibraryIdentifier == account && !session.isDemoMode
                    && settings.aiRadioAnalysis && settings.aiConfiguration == configuration
                    && NetworkPathMonitor.shared.isWiFi
            }
        }

        // Fire-and-forget Tesla-style shadow evaluation on a low-priority background thread:
        // uses immutable snapshots and the exact same salt, never mutates the queue or delays playback.
        if let shadowPolicy, shadowPolicy.isEnabled,
           let museSnapshot,
           !session.isDemoMode,
           settings.analyticsAutoReportEnabled,
           !selected.isEmpty {
            let trigger = seed == nil ? "heartbeat_start" : "heartbeat_replenish"
            let prodReasonsCopy = reasonsBySongID
            Task.detached(priority: .background) {
                let record = Self.evaluateShadowOffMain(
                    policy: shadowPolicy,
                    prodEngine: usedEngine,
                    trigger: trigger,
                    catalog: catalog,
                    behaviorItems: behaviorSnapshot,
                    favorites: favorites,
                    timeOfDayProfile: timeProfile,
                    mutedIDs: muted,
                    seed: seed,
                    recent: recent,
                    avoidIDs: avoiding,
                    tags: tagsSnapshot,
                    museSnapshot: museSnapshot,
                    steerMode: steerMode,
                    salt: sharedSalt,
                    limit: limit,
                    prodSongs: selected,
                    prodReasons: prodReasonsCopy,
                    now: now
                )
                await MainActor.run {
                    analyticsStore.recordShadowEvaluation(record)
                }
            }
        }

        return RadioSelectionResult(
            songs: selected,
            engine: usedEngine,
            reasonsBySongID: reasonsBySongID,
            averageBPM: avgBPM
        )
    }

    nonisolated static func evaluateShadowOffMain(
        policy: RadioShadowPolicy,
        prodEngine: String,
        trigger: String,
        catalog: [SubsonicSong],
        behaviorItems: [PlaybackBehaviorSummary],
        favorites: [SubsonicSong],
        timeOfDayProfile: TimeOfDayAffinityProfile?,
        mutedIDs: Set<String>,
        seed: NowPlayingSong?,
        recent: [NowPlayingSong],
        avoidIDs: Set<String>,
        tags: [String: RadioTag],
        museSnapshot: MuseFeatureSnapshot,
        steerMode: HeartbeatSteerMode,
        salt: UInt64,
        limit: Int,
        prodSongs: [SubsonicSong],
        prodReasons: [String: String],
        now: Date = Date()
    ) -> ShadowEvaluationRecord {
        let clock = ContinuousClock()
        let start = clock.now

        let shadowContext = RadioContext(
            seed: seed,
            recent: recent,
            avoidIDs: avoidIDs,
            tags: tags,
            museSnapshot: museSnapshot,
            steerMode: steerMode,
            shadowPolicy: policy,
            salt: salt
        )
        let shadowRanked = PersonalizedRecommendationEngine.recommend(
            songs: catalog,
            behavior: behaviorItems,
            favorites: favorites,
            excludedSongIDs: mutedIDs,
            timeOfDayProfile: timeOfDayProfile,
            radio: shadowContext,
            now: now,
            limit: limit
        )
        let filteredShadow = shadowRanked.filter { !mutedIDs.contains($0.song.id) }
        let shadowSongs = filteredShadow.map(\.song)

        let behaviorByID = Dictionary(uniqueKeysWithValues: behaviorItems.map { ($0.id, $0) })
        let favoriteIDs = Set(favorites.map(\.id))
        let seedFeature = seed.flatMap { museSnapshot.trustedFeature(for: $0) }
        var shadowReasons: [String: String] = [:]
        for rec in filteredShadow {
            let feature = museSnapshot.trustedFeature(for: rec.song)
            let sim = seedFeature.flatMap { sf in
                feature.flatMap { museSnapshot.cosineSimilarity(from: sf, to: $0) }
            }
            shadowReasons[rec.song.id] = RadioContext.acousticReasonBadge(
                for: rec.song,
                feature: feature,
                calibratedVibes: feature.flatMap { museSnapshot.calibratedVibes(for: $0) },
                similarity: sim,
                steerMode: steerMode,
                summary: behaviorByID[rec.song.id],
                isFavorite: favoriteIDs.contains(rec.song.id),
                fallbackReason: rec.reason,
                now: now,
                seedFeature: seedFeature
            )
        }

        let elapsed = clock.now - start
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0

        var windowIDs = Set(recent.suffix(policy.artistCooldownWindow).map(\.id))
        if let seed { windowIDs.insert(seed.id) }

        return RadioShadowEvaluator.buildRecord(
            policy: policy,
            prodEngine: prodEngine,
            steerMode: steerMode,
            trigger: trigger,
            seed: seed,
            sessionWindowSize: windowIDs.count,
            candidateCount: catalog.count,
            prodSongs: prodSongs,
            shadowSongs: shadowSongs,
            prodReasons: prodReasons,
            shadowReasons: shadowReasons,
            museSnapshot: museSnapshot,
            elapsedMs: elapsedMs,
            now: now
        )
    }
}
