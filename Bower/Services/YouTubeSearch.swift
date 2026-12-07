import Foundation
import Observation

/// What the Search page searches: videos already in the library, or YouTube
/// itself for videos to watch or channels and playlists to follow.
enum SearchScope: String, CaseIterable, Identifiable {
    case library, videos, channels, playlists
    var id: Self { self }

    var title: String {
        switch self {
        case .library: "Library"
        case .videos: "Videos"
        case .channels: "Channels"
        case .playlists: "Playlists"
        }
    }

    var prompt: String {
        switch self {
        case .library: "Search videos in your library"
        case .videos: "Search YouTube, or paste a video link"
        case .channels: "Search YouTube for channels"
        case .playlists: "Search YouTube for playlists"
        }
    }

    var sourceKind: SourceKind? {
        switch self {
        case .library, .videos: nil
        case .channels: .channel
        case .playlists: .playlist
        }
    }
}

/// The Search page: the library, or YouTube's videos, channels and
/// playlists, kept for the session only. Results are never stored in the
/// library; playing one adds it to History like any other video.
@Observable
final class YouTubeSearch {
    /// What the search field shows, shared by every scope.
    var query = ""
    var scope: SearchScope = .library

    // Channels and playlists. Searching is a network round trip, so like
    // videos it runs on Return rather than on every keystroke.
    private(set) var sources: [SourceSearchResult] = []
    /// The kind and query `sources` answer (see `sourcesKey(_:_:)`), or nil
    /// before a search.
    private(set) var sourcesKey: String?
    private(set) var isSearchingSources = false
    private(set) var sourcesError: String?
    @ObservationIgnored private var sourcesTask: Task<Void, Never>?

    static func sourcesKey(_ kind: SourceKind, _ query: String) -> String {
        "\(kind.rawValue):\(query.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Searches YouTube for channels or playlists called `text`. A newer
    /// search supersedes one still running.
    func searchSources(_ text: String, kind: SourceKind) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let key = Self.sourcesKey(kind, text)
        sourcesTask?.cancel()
        isSearchingSources = true
        sourcesError = nil
        sourcesTask = Task {
            let outcome: Result<[SourceSearchResult], Error>
            do {
                outcome = .success(try await InnerTubeClient.shared.searchSources(text, kind: kind))
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success(let found):
                sources = found
            case .failure(let error):
                sources = []
                sourcesError = error.localizedDescription
            }
            sourcesKey = key
            isSearchingSources = false
        }
    }

    /// The search `results` answer.
    private(set) var searchedQuery = ""
    private(set) var results: [Video] = []
    private(set) var isSearching = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var canLoadMore = false

    /// Called after `results` change; `appended` is true when a further
    /// page was added to the same search.
    @ObservationIgnored var onResultsChanged: ((_ appended: Bool) -> Void)?
    @ObservationIgnored private var continuation: String?
    @ObservationIgnored private var generation = 0

    /// Searches YouTube for `text`. A link to a single video skips the
    /// search: that video becomes the only result and is returned, so the
    /// caller can play it straight away.
    @discardableResult
    func search(_ text: String) async -> Video? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        query = text
        generation += 1
        let current = generation
        isSearching = true
        isLoadingMore = false
        error = nil

        let client = InnerTubeClient.shared
        var direct: Video?
        let outcome: Result<InnerTubeParser.Page, Error>
        do {
            if case .video(let id) = YouTubeURL.classify(text) {
                let details = try await client.video(id: id)
                direct = details.video
                outcome = .success(InnerTubeParser.Page(videos: [details.video]))
            } else {
                outcome = .success(try await client.searchVideos(text))
            }
        } catch {
            outcome = .failure(error)
        }
        guard current == generation else { return nil }

        searchedQuery = text
        isSearching = false
        switch outcome {
        case .success(let page):
            results = page.videos
            continuation = page.continuation
        case .failure(let failure):
            results = []
            continuation = nil
            error = failure.localizedDescription
        }
        canLoadMore = continuation != nil
        onResultsChanged?(false)
        return direct
    }

    /// Appends the next page of results, if there is one.
    func loadMore() {
        guard let token = continuation, !isSearching, !isLoadingMore else { return }
        isLoadingMore = true
        let current = generation
        let query = searchedQuery
        Task {
            let page = try? await InnerTubeClient.shared.searchVideos(query, continuation: token)
            guard current == generation else { return }
            isLoadingMore = false
            guard let page else { return }
            let known = Set(results.map(\.id))
            let fresh = page.videos.filter { !known.contains($0.id) }
            continuation = fresh.isEmpty ? nil : page.continuation
            canLoadMore = continuation != nil
            guard !fresh.isEmpty else { return }
            results.append(contentsOf: fresh)
            onResultsChanged?(true)
        }
    }
}
