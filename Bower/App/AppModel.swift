import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum ActiveSheet: String, Identifiable {
    case add, cookie
    var id: String { rawValue }
}

/// Where a channel or playlist was opened from, for Back to return to.
final class NavigationOrigin {
    let selection: LibrarySelection
    let isPlayerVisible: Bool
    /// `PlaybackModel.queueGeneration` at the time.
    let queueGeneration: Int
    /// Where Back led from there in turn, when that was a library list.
    let previous: NavigationOrigin?

    init(selection: LibrarySelection, isPlayerVisible: Bool, queueGeneration: Int, previous: NavigationOrigin?) {
        self.selection = selection
        self.isPlayerVisible = isPlayerVisible
        self.queueGeneration = queueGeneration
        self.previous = previous
    }
}

/// A channel or playlist opened on top of the YouTube page's search.
struct PreviewPage {
    let preview: SourcePreview
    /// Nil when Back just uncovers what is below on the YouTube page.
    var origin: NavigationOrigin?
}

@Observable
final class AppModel {
    let store: LibraryStore
    let playback: PlaybackModel
    let library: LibraryService
    let downloads: DownloadManager
    let youtube = YouTubeSearch()

    /// Channels and playlists opened on top of the YouTube page's search,
    /// most recent last; empty shows the search itself.
    private(set) var youtubePath: [PreviewPage] = []
    /// Where the library list on show was opened from, when that was by
    /// following a link to it.
    private var libraryOrigin: NavigationOrigin?
    /// Set while following a link or going back, which keep the origins.
    @ObservationIgnored private var isNavigating = false
    /// Sources being added from a preview, for their buttons' progress.
    private(set) var addingRefs: Set<SourceRef> = []

    @ObservationIgnored private var keepPlayerVisibleOnSelectionChange = false

    var selection: LibrarySelection? = .latest {
        didSet {
            guard selection != oldValue else { return }
            // Picking another list starts afresh: Back no longer leads to
            // where things were opened from before.
            if !isNavigating {
                libraryOrigin = nil
                for index in youtubePath.indices { youtubePath[index].origin = nil }
            }
            reloadDisplayed()
            if !keepPlayerVisibleOnSelectionChange {
                isPlayerVisible = false
            }
            filter = ""
        }
    }

    /// Narrows the visible list (grid and video list alike).
    var filter = "" {
        didSet { if filter != oldValue { applyFilter() } }
    }

    private(set) var filteredVideos: [Video] = []

    /// Lowercased title + source per displayed video, built on first use of
    /// the filter so typing doesn't redo it for every video on each key.
    @ObservationIgnored private var haystacks: [String]?

    /// The main area shows either the selected list as a grid of videos or,
    /// once a video is picked, the player with an optional video list.
    var isPlayerVisible = false

    /// The selected list as shown: without hidden videos, except in Hidden
    /// itself and Downloads.
    private(set) var displayedVideos: [Video] = []

    /// The selected list with hidden videos left in, used as the play queue so
    /// hiding a video doesn't shift playback's place in it. Playback skips
    /// hidden videos on its own.
    @ObservationIgnored private var queueVideos: [Video] = []

    var showVideoList: Bool = UserDefaults.standard.object(forKey: "showVideoList") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showVideoList, forKey: "showVideoList") }
    }

    var activeSheet: ActiveSheet?
    /// Set to have the Search page put the cursor in its field once shown.
    var wantsSearchFocus = false
    var alertMessage: String?
    private(set) var sidebarRevealToken = 0

    init() {
        let store = LibraryStore()
        let downloads = DownloadManager()
        self.store = store
        self.downloads = downloads
        playback = PlaybackModel(store: store, downloads: downloads)
        library = LibraryService(store: store)
        reloadDisplayed()
        youtube.onResultsChanged = { [weak self] appended in self?.youtubeResultsChanged(appended: appended) }
        Task { await CookieStore.shared.syncToWebKit(clearExisting: false) }
    }

    var displayedTitle: String {
        if selection == .youtube, let preview = currentPreview, !preview.title.isEmpty { return preview.title }
        return selection.map { store.title(for: $0) } ?? "Bower"
    }

    func reloadDisplayed() {
        queueVideos = selection.map { videos(for: $0) } ?? []
        displayedVideos = selection?.excludesHidden == true
            ? queueVideos.filter { !store.isSkipped($0.id) }
            : queueVideos
        haystacks = nil
        applyFilter()
    }

    private func videos(for selection: LibrarySelection) -> [Video] {
        if selection == .youtube { return currentPreview?.videos ?? youtube.results }
        guard selection == .downloads else { return store.videos(for: selection) }
        var seen: Set<String> = []
        return downloads.items.compactMap { item in
            seen.insert(item.videoID).inserted ? item.video : nil
        }
    }

    /// Keep Downloads in the normal player queue and video-list inspector.
    func downloadsChanged() {
        playback.player.refreshDownloadSource()
        if selection == .downloads { reloadDisplayed() }
        if playback.queueContext == .downloads {
            playback.libraryChanged(videos(for: .downloads), context: .downloads)
        }
    }

    private func applyFilter() {
        let terms = filter.lowercased().split(separator: " ")
        guard !terms.isEmpty else {
            filteredVideos = displayedVideos
            return
        }
        let haystacks = haystacks ?? displayedVideos.map { "\($0.title) \($0.sourceTitle ?? "")".lowercased() }
        self.haystacks = haystacks
        filteredVideos = zip(displayedVideos, haystacks).compactMap { video, haystack in
            terms.allSatisfy { haystack.contains($0) } ? video : nil
        }
    }

    /// Sources' videos changed underneath: rebuild what is shown and the queue.
    func libraryChanged() {
        reloadDisplayed()
        if let selection, store.isMissing(selection) {
            self.selection = .latest
            return
        }
        // YouTube results don't come from the library, and the page may show
        // a newer search than the one playing.
        if let context = playback.queueContext, context != .youtube {
            let list = context == selection ? queueVideos : videos(for: context)
            playback.libraryChanged(list, context: context)
        }
    }

    /// Bookmarks, history or hidden videos changed. Hiding a video changes
    /// what every list shows, but only these lists' queues.
    func userDataChanged() {
        reloadDisplayed()
        let dependent: Set<LibrarySelection> = [.bookmarks, .history, .hidden]
        if let context = playback.queueContext, dependent.contains(context) {
            let list = context == selection ? queueVideos : videos(for: context)
            playback.libraryChanged(list, context: context)
        }
    }

    // MARK: YouTube

    /// Shows the YouTube page and searches it for `text`. A link to a single
    /// video plays that video.
    func searchYouTube(_ text: String) {
        selection = .youtube
        isPlayerVisible = false
        if !youtubePath.isEmpty {
            youtubePath = []
            reloadDisplayed()
        }
        Task {
            guard let video = await youtube.search(text), selection == .youtube else { return }
            play(video)
        }
    }

    /// Shows the Search page itself (not a channel or playlist opened from
    /// it) with the cursor in its field (⌘K).
    func showSearch() {
        selection = .youtube
        isPlayerVisible = false
        if !youtubePath.isEmpty {
            youtubePath = []
            reloadDisplayed()
        }
        wantsSearchFocus = true
    }

    /// The channel or playlist the YouTube page shows, if any.
    var currentPreview: SourcePreview? { youtubePath.last?.preview }

    /// Opens a channel or playlist: the library's own list when it's there,
    /// otherwise a preview on the YouTube page to look through before adding.
    /// Either way Back returns to where it was opened from.
    func openSource(_ ref: SourceRef, seed: SourceSearchResult? = nil) {
        let isInLibrary = store.source(ref) != nil
        let target: LibrarySelection = isInLibrary ? LibrarySelection(ref) : .youtube
        // Already there.
        if !isPlayerVisible, selection == target, isInLibrary || currentPreview?.ref == ref { return }

        let origin = selection.map {
            NavigationOrigin(selection: $0, isPlayerVisible: isPlayerVisible,
                             queueGeneration: playback.queueGeneration, previous: libraryOrigin)
        }
        navigate(to: target)
        isPlayerVisible = false
        guard !isInLibrary else {
            libraryOrigin = origin
            return
        }
        libraryOrigin = nil
        let preview: SourcePreview
        if let currentPreview, currentPreview.ref == ref {
            preview = currentPreview
        } else {
            preview = SourcePreview(ref: ref, seed: seed)
            preview.onVideosChanged = { [weak self, weak preview] appended in
                guard let self, let preview else { return }
                previewVideosChanged(preview, appended: appended)
            }
        }
        youtubePath.append(PreviewPage(preview: preview, origin: origin))
        reloadDisplayed()
        preview.loadIfNeeded()
    }

    private func navigate(to selection: LibrarySelection) {
        isNavigating = true
        self.selection = selection
        isNavigating = false
    }

    /// Where Back leads from the list on show, if it was opened from
    /// somewhere that still exists.
    private var backOrigin: NavigationOrigin? {
        let origin = selection == .youtube ? youtubePath.last?.origin : libraryOrigin
        return origin.flatMap { store.isMissing($0.selection) ? nil : $0 }
    }

    /// Whether going back to `origin` shows the player: not once something
    /// else was played, which would be a different video than the one left.
    private func returnsToPlayer(_ origin: NavigationOrigin) -> Bool {
        origin.isPlayerVisible && origin.queueGeneration == playback.queueGeneration
    }

    var canGoBack: Bool { backOrigin != nil || (selection == .youtube && !youtubePath.isEmpty) }

    /// Goes back from a channel or playlist to where it was opened from, or
    /// failing that towards the YouTube page's search.
    func goBack() {
        guard canGoBack else { return }
        let origin = backOrigin
        if selection == .youtube { youtubePath.removeLast() }
        if let origin {
            navigate(to: origin.selection)
            libraryOrigin = origin.previous
        }
        reloadDisplayed()
        if let origin, returnsToPlayer(origin) { isPlayerVisible = true }
    }

    /// What Back leads to, by name.
    var backTitle: String {
        if let origin = backOrigin {
            if returnsToPlayer(origin), let video = playback.current { return video.title }
            if origin.selection != .youtube { return store.title(for: origin.selection) }
        }
        // The page below on the YouTube page, or the one a library list was
        // opened from.
        let below = selection == .youtube ? youtubePath.dropLast().last : youtubePath.last
        return below?.preview.title.nilIfEmpty ?? "Search"
    }

    /// Adds a previewed channel or playlist to the library and stays on the
    /// page, which then shows it as added.
    func addSource(_ ref: SourceRef) {
        guard store.source(ref) == nil, !addingRefs.contains(ref) else { return }
        addingRefs.insert(ref)
        Task {
            do {
                _ = try await library.add(ref)
            } catch {
                alertMessage = error.localizedDescription
            }
            addingRefs.remove(ref)
        }
    }

    private func previewVideosChanged(_ preview: SourcePreview, appended: Bool) {
        guard preview === currentPreview else { return }
        if selection == .youtube { reloadDisplayed() }
        if appended, playback.queueContext == .youtube,
           let first = playback.queue.first, first.id == preview.videos.first?.id {
            playback.libraryChanged(preview.videos, context: .youtube)
        }
    }

    /// A new search changes the page but not what is playing: the queue stays
    /// the results it was started from. Only a further page of the same
    /// results extends it.
    private func youtubeResultsChanged(appended: Bool) {
        if selection == .youtube { reloadDisplayed() }
        if appended, playback.queueContext == .youtube,
           let first = playback.queue.first, first.id == youtube.results.first?.id {
            playback.libraryChanged(youtube.results, context: .youtube)
        }
    }

    func play(_ video: Video) {
        guard let selection else { return }
        playback.play(video, from: queueVideos, context: selection)
        presentPlayer()
    }

    /// Plays the visible list from the top (or from a random video when
    /// shuffling).
    func playAll() {
        let playable = displayedVideos
        guard let first = playback.shuffle ? playable.randomElement() : playable.first else { return }
        play(first)
    }

    // MARK: Related videos

    /// Whether related videos are shown under the player, for whichever video
    /// is playing, until they are put away again.
    private(set) var showsRelated = false
    private(set) var related: RelatedVideos?
    /// What was found for videos played since the row was opened, so going
    /// back to one shows the same videos again.
    @ObservationIgnored private var relatedByID: [String: RelatedVideos] = [:]

    /// Shows videos related to the one playing under the player, or puts them
    /// away again.
    func toggleRelated() {
        guard playback.current != nil else { return }
        if isPlayerVisible, showsRelated {
            closeRelated()
            return
        }
        if !isPlayerVisible { showPlayer() }
        showsRelated = true
        updateRelated()
    }

    func closeRelated() {
        showsRelated = false
        related = nil
        relatedByID = [:]
    }

    /// Keeps the related videos those of the playing video. Nothing is
    /// fetched while the player is out of sight.
    func updateRelated() {
        guard showsRelated, isPlayerVisible, let video = playback.current else { return }
        if related?.seed.id != video.id {
            let found = relatedByID[video.id] ?? RelatedVideos(seed: video)
            relatedByID[video.id] = found
            related = found
        }
        related?.loadIfNeeded()
    }

    /// Plays a related video, leaving the list and the place in it alone.
    func playRelated(_ video: Video) {
        guard video.id != playback.current?.id else { return }
        playback.playDetour(video)
    }

    func showPlayer() {
        guard playback.current != nil else { return }
        if let context = playback.queueContext, context != selection {
            selection = context
        }
        presentPlayer()
    }

    /// Shows `selection` with one of its videos cued, as when picking a
    /// search result. A hidden video is shown in Hidden, the one list that
    /// has it.
    func reveal(_ videoID: String, in selection: LibrarySelection) {
        let target: LibrarySelection = selection.excludesHidden && store.isSkipped(videoID) ? .hidden : selection
        self.selection = target
        if let video = queueVideos.first(where: { $0.id == videoID }) {
            playback.play(video, from: queueVideos, context: target, autoplay: false)
            presentPlayer()
        }
    }

    var playingSourceRef: SourceRef? {
        guard let current = playback.current else { return nil }
        // A detour didn't come from the queue's channel or playlist.
        return store.sourceRef(for: current, context: playback.isOnDetour ? nil : playback.queueContext)
    }

    func revealPlayingSourceInSidebar() {
        guard let ref = playingSourceRef else { return }
        keepPlayerVisibleOnSelectionChange = true
        selection = LibrarySelection(ref)
        keepPlayerVisibleOnSelectionChange = false
        sidebarRevealToken += 1
    }

    private func presentPlayer() {
        if !isPlayerVisible { showVideoList = false }
        isPlayerVisible = true
    }

    func deleteSource(_ ref: SourceRef) {
        store.remove(ref)
    }

    func removeDownload(_ id: String) {
        do {
            try downloads.remove(ids: [id], trashFiles: true)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: Import / export

    func exportLibrary() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [OPML.contentType]
        panel.nameFieldStringValue = "bower-export.opml"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.exportOPML().write(to: url, options: .atomic)
        } catch {
            alertMessage = "Couldn't export the library: \(error.localizedDescription)"
        }
    }

    func importLibrary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [OPML.contentType, .xml, .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let added = try store.importData(Data(contentsOf: url))
            // OPML carries no videos, so fetch them for what was just added.
            library.refresh(added)
            alertMessage = added.count == 1 ? "Imported 1 playlist or channel." : "Imported \(added.count) playlists and channels."
        } catch {
            alertMessage = "That file isn't an OPML file or a Bower export."
        }
    }

    func flush() {
        playback.flush()
        store.flush()
        downloads.flush()
    }
}

extension LibraryStore {
    func isMissing(_ selection: LibrarySelection) -> Bool {
        switch selection {
        case .latest, .bookmarks, .history, .hidden, .downloads, .youtube: false
        case .folder(let id): folder(id) == nil
        case .playlist, .channel: selection.sourceRef.map { source($0) == nil } ?? true
        }
    }
}
