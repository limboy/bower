import Foundation
import Observation

/// A channel or playlist that isn't in the library, opened from the YouTube
/// page to see what it has before deciding to add it. Nothing here is
/// stored.
@Observable
final class SourcePreview {
    enum Tab: String, CaseIterable, Identifiable {
        case videos, playlists
        var id: Self { self }
        var title: String { self == .videos ? "Videos" : "Playlists" }
    }

    let ref: SourceRef
    private(set) var title: String
    private(set) var subtitle: String
    private(set) var thumbnail: String?
    /// A playlist's owner, to open their channel.
    private(set) var ownerID: String?
    private(set) var ownerName: String?

    var tab: Tab = .videos {
        didSet { if tab == .playlists { loadPlaylists() } }
    }

    private(set) var videos: [Video] = []
    private(set) var playlists: [SourceSearchResult] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var isLoadingPlaylists = false
    private(set) var playlistsError: String?

    /// Called after `videos` change; `appended` is true for a further page.
    @ObservationIgnored var onVideosChanged: ((_ appended: Bool) -> Void)?
    @ObservationIgnored private var videosContinuation: String?
    @ObservationIgnored private var playlistsContinuation: String?
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var didLoadPlaylists = false

    /// `seed` is what a search result or a channel's playlist list already
    /// said about it, shown until the page itself arrives.
    init(ref: SourceRef, seed: SourceSearchResult? = nil) {
        self.ref = ref
        title = seed?.title ?? ""
        subtitle = seed?.subtitle ?? ""
        thumbnail = seed?.thumbnail
    }

    var watchURL: URL { Source.browserURL(kind: ref.type, id: ref.id) }

    func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        isLoading = true
        error = nil
        Task {
            do {
                let client = InnerTubeClient.shared
                let page = ref.type == .channel
                    ? try await client.channelPreview(id: ref.id)
                    : try await client.playlistPreview(id: ref.id)
                let header = page.header
                if !header.title.isEmpty { title = header.title }
                if !header.subtitle.isEmpty { subtitle = header.subtitle }
                thumbnail = header.thumbnail ?? thumbnail
                ownerID = header.ownerID
                ownerName = header.ownerName
                videos = page.videos.videos
                videosContinuation = page.videos.continuation
            } catch {
                self.error = error.localizedDescription
                didLoad = false
            }
            isLoading = false
            onVideosChanged?(false)
        }
    }

    func loadMoreVideos() {
        guard let token = videosContinuation, !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        Task {
            let page = try? await InnerTubeClient.shared.moreVideos(continuation: token)
            isLoadingMore = false
            guard let page else { return }
            let known = Set(videos.map(\.id))
            let fresh = page.videos.filter { !known.contains($0.id) }
            videosContinuation = fresh.isEmpty ? nil : page.continuation
            guard !fresh.isEmpty else { return }
            videos.append(contentsOf: fresh)
            onVideosChanged?(true)
        }
    }

    private func loadPlaylists() {
        guard ref.type == .channel, !didLoadPlaylists else { return }
        didLoadPlaylists = true
        isLoadingPlaylists = true
        playlistsError = nil
        Task {
            do {
                let page = try await InnerTubeClient.shared.channelPlaylists(id: ref.id)
                playlists = page.results
                playlistsContinuation = page.continuation
            } catch {
                playlistsError = error.localizedDescription
                didLoadPlaylists = false
            }
            isLoadingPlaylists = false
        }
    }

    func loadMorePlaylists() {
        guard let token = playlistsContinuation, !isLoadingPlaylists, !isLoadingMore else { return }
        isLoadingMore = true
        Task {
            let page = try? await InnerTubeClient.shared.channelPlaylists(id: ref.id, continuation: token)
            isLoadingMore = false
            guard let page else { return }
            let known = Set(playlists.map(\.id))
            let fresh = page.results.filter { !known.contains($0.id) }
            playlistsContinuation = fresh.isEmpty ? nil : page.continuation
            playlists.append(contentsOf: fresh)
        }
    }
}
