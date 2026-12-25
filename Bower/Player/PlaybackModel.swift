import Foundation
import Observation

/// What is playing and what plays next. The queue is the list a video was
/// started from, so browsing other lists in the sidebar does not interrupt
/// playback — the same model as Music.
@Observable
final class PlaybackModel {
    let player: PlaybackPlayer

    private(set) var current: Video?
    private(set) var queue: [Video] = [] {
        didSet { cachedOrder = nil }
    }
    private(set) var queueContext: LibrarySelection?
    /// Counts the times a list was started, telling one queue from the next.
    @ObservationIgnored private(set) var queueGeneration = 0
    /// While a video from outside the queue plays (see `playDetour`), the
    /// videos that led to it: the queue's, then any others from outside it.
    private var detourPath: [Video] = []
    var isOnDetour: Bool { !detourPath.isEmpty }

    var shuffle = false {
        didSet { if shuffle != oldValue { rebuildShuffleOrder() } }
    }
    var loopMode: LoopMode = .off

    private(set) var descriptionText = ""
    private(set) var isLoadingDescription = false

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let positions = PlaybackPositions()
    @ObservationIgnored private let descriptions = DescriptionCache()
    @ObservationIgnored private var shuffledIDs: [String] = [] {
        didSet { cachedOrder = nil }
    }
    /// `order`, kept because views ask `canGoNext` on every redraw.
    @ObservationIgnored private var cachedOrder: [Video]?
    @ObservationIgnored private var lastPositionSave = Date.distantPast
    @ObservationIgnored private var inspectTask: Task<Void, Never>?

    init(store: LibraryStore, downloads: DownloadManager) {
        self.store = store
        player = PlaybackPlayer(downloads: downloads)
        player.onEnded = { [weak self] in self?.videoEnded() }
        player.onStartedPlaying = { [weak self] in self?.startedPlaying() }
        player.onProgress = { [weak self] time, duration in self?.progress(time: time, duration: duration) }
        player.onSourceChanged = { [weak self] in
            guard let self, let current else { return }
            inspect(current.id, autoplay: player.isPlaying)
        }
    }

    // MARK: Starting playback

    /// Plays `video`, making `list` the queue.
    func play(_ video: Video, from list: [Video], context: LibrarySelection, autoplay: Bool = true) {
        let contextChanged = queueContext != context
        queue = list
        queueContext = context
        queueGeneration += 1
        if shuffle && (contextChanged || !shuffledIDs.contains(video.id)) {
            current = video
            rebuildShuffleOrder()
        }
        start(video, autoplay: autoplay)
    }

    /// Plays a video that isn't part of the queue, such as a related one,
    /// without losing the place in it: Next carries on after the video that
    /// was playing, and Previous returns to it, one detour at a time.
    func playDetour(_ video: Video) {
        var path: [Video] = []
        if let current, !queue.contains(where: { $0.id == video.id }) {
            path = detourPath + [current]
            // One already on the way here is a step back, not a further one.
            if let index = path.firstIndex(where: { $0.id == video.id }) { path.removeSubrange(index...) }
        }
        start(video, autoplay: true, detourPath: path)
    }

    /// Keeps the queue in step when the library behind it changes.
    func libraryChanged(_ list: [Video], context: LibrarySelection) {
        guard queueContext == context else { return }
        queue = list
        if shuffle {
            let ids = Set(list.map(\.id))
            var kept = shuffledIDs.filter { ids.contains($0) }
            let placed = Set(kept)
            kept.append(contentsOf: list.map(\.id).filter { !placed.contains($0) }.shuffled())
            shuffledIDs = kept
        }
    }

    private func start(_ video: Video, autoplay: Bool, detourPath: [Video] = []) {
        let resume = positions.position(for: video.id)
        current = video
        self.detourPath = detourPath
        player.load(videoID: video.id, startAt: resume, autoplay: autoplay)
        inspect(video.id, autoplay: autoplay)
    }

    /// One `player` request both checks for members-only videos and fetches
    /// the description. The embed shows its own "Members-only content" screen
    /// and reports no error, so YouTube is asked directly; such a video leaves
    /// the library and playback moves on.
    private func inspect(_ videoID: String, autoplay: Bool) {
        inspectTask?.cancel()
        let cached = descriptions.cached(videoID)
        descriptionText = cached ?? ""
        let isLocal = player.isLocal
        isLoadingDescription = cached == nil && !isLocal
        if isLocal && cached != nil { return }
        inspectTask = Task {
            let client = InnerTubeClient.shared
            let info = await client.playerInfo(videoID: videoID)
            guard !Task.isCancelled, current?.id == videoID else { return }
            if !isLocal && info.isMembersOnly {
                let following = nextVideo(wrapping: true)
                store.removeVideo(videoID)
                if let following, following.id != videoID { start(following, autoplay: autoplay) }
                return
            }
            if !isLocal && !info.isEmbeddable {
                player.fallBackToWatchPage(for: videoID)
            }
            guard cached == nil else { return }
            var text = info.description
            if text.isEmpty { text = await client.nextDescription(videoID: videoID) }
            guard !Task.isCancelled, current?.id == videoID else { return }
            descriptions.store(text, for: videoID)
            descriptionText = text
            isLoadingDescription = false
        }
    }

    // MARK: Transport

    var canGoNext: Bool { nextVideo(wrapping: true) != nil }
    var canGoPrevious: Bool { previousVideo() != nil }

    func next() {
        if let video = nextVideo(wrapping: true) { start(video, autoplay: true) }
    }

    func previous() {
        if player.currentTime > 5 {
            player.seek(to: 0)
        } else if let index = detourPath.lastIndex(where: { !skips($0) }), index > 0 {
            start(detourPath[index], autoplay: true, detourPath: Array(detourPath[..<index]))
        } else if let video = previousVideo() {
            start(video, autoplay: true)
        }
    }

    func togglePlayPause() {
        if current == nil, let first = queue.first {
            start(first, autoplay: true)
        } else {
            player.togglePlayPause()
        }
    }

    func seek(to seconds: Double) {
        player.seek(to: seconds)
    }

    private var order: [Video] {
        if let cachedOrder { return cachedOrder }
        let built: [Video]
        if shuffle {
            let byID = Dictionary(queue.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            built = shuffledIDs.compactMap { byID[$0] }
        } else {
            built = queue
        }
        cachedOrder = built
        return built
    }

    private func nextVideo(wrapping: Bool) -> Video? {
        let list = order
        guard !list.isEmpty else { return nil }
        let index = placeInQueue.flatMap { id in list.firstIndex { $0.id == id } } ?? -1
        if let found = list[(index + 1)...].first(where: { !skips($0) }) { return found }
        guard wrapping, loopMode == .all else { return nil }
        return list.first { !skips($0) && $0.id != current?.id }
    }

    private func previousVideo() -> Video? {
        let list = order
        guard let placeInQueue, let index = list.firstIndex(where: { $0.id == placeInQueue }) else { return nil }
        // From a detour, the video it started from is the previous one.
        return list[..<(isOnDetour ? index + 1 : index)].last { !skips($0) }
    }

    /// The queue's video that playback is at, or left for a detour.
    private var placeInQueue: String? { (detourPath.first ?? current)?.id }

    /// Hidden videos are passed over, except when playing the Hidden list.
    private func skips(_ video: Video) -> Bool {
        queueContext != .hidden && store.isSkipped(video.id)
    }

    private func rebuildShuffleOrder() {
        guard shuffle else {
            shuffledIDs = []
            return
        }
        var ids = queue.map(\.id).shuffled()
        if let placeInQueue, let index = ids.firstIndex(of: placeInQueue) {
            ids.remove(at: index)
            ids.insert(placeInQueue, at: 0)
        }
        shuffledIDs = ids
    }

    // MARK: Player events

    private func videoEnded() {
        guard let current else { return }
        positions.clear(current.id)
        if loopMode == .one {
            player.restart()
        } else if let video = nextVideo(wrapping: true) {
            start(video, autoplay: true)
        }
    }

    private func startedPlaying() {
        guard let current, queueContext != .history || isOnDetour else { return }
        store.recordWatch(current)
    }

    private func progress(time: Double, duration: Double) {
        guard let current, Date().timeIntervalSince(lastPositionSave) >= 5 else { return }
        lastPositionSave = Date()
        positions.save(current.id, position: time, duration: duration)
    }

    /// Hiding the playing video moves on to the next one.
    func hide(_ video: Video) {
        store.setSkipped(video.id, true)
        if video.id == current?.id, player.isPlaying { next() }
    }

    func flush() {
        if let current, player.duration > 0 {
            positions.save(current.id, position: player.currentTime, duration: player.duration)
        }
        positions.flush()
        descriptions.flush()
    }
}
