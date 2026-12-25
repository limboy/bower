import Foundation
import Observation

/// Videos YouTube relates to one the user asked for more of ("More Like
/// This"). They are only ever fetched on request, and nothing here is stored.
@Observable
final class RelatedVideos {
    /// The video the others are related to.
    let seed: Video

    private(set) var videos: [Video] = []
    private(set) var isLoading = false
    private(set) var error: String?

    @ObservationIgnored private var continuation: String?
    @ObservationIgnored private var isLoadingMore = false

    init(seed: Video) {
        self.seed = seed
    }

    private func contains(_ videoID: String) -> Bool {
        seed.id == videoID || videos.contains { $0.id == videoID }
    }

    func loadIfNeeded() {
        guard videos.isEmpty, !isLoading else { return }
        isLoading = true
        error = nil
        Task {
            do {
                let page = try await InnerTubeClient.shared.relatedVideos(to: seed.id)
                videos = page.videos.filter { $0.id != seed.id }
                continuation = page.continuation
                if videos.isEmpty { error = "YouTube has no related videos for this one." }
            } catch {
                self.error = error.localizedDescription
            }
            isLoading = false
        }
    }

    func loadMore() {
        guard let token = continuation, !isLoading, !isLoadingMore else { return }
        isLoadingMore = true
        Task {
            let page = try? await InnerTubeClient.shared.relatedVideos(to: seed.id, continuation: token)
            isLoadingMore = false
            guard let page else { return }
            let fresh = page.videos.filter { !contains($0.id) }
            continuation = fresh.isEmpty ? nil : page.continuation
            videos.append(contentsOf: fresh)
        }
    }
}
