import Foundation
import Observation

/// The YouTube page: a search of YouTube's videos, kept for the session
/// only. Results are never stored in the library; playing one adds it to
/// History like any other video.
@Observable
final class YouTubeSearch {
    /// What the search field shows.
    var query = ""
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
