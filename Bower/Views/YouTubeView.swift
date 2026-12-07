import SwiftUI

/// The YouTube page: search YouTube's videos and play them, with nothing
/// else of YouTube's around them: no recommendations, Shorts, or comments.
struct YouTubeView: View {
    @Environment(AppModel.self) private var app
    @FocusState private var fieldFocused: Bool

    var body: some View {
        if let preview = app.currentPreview {
            SourcePreviewView(preview: preview)
                .id(ObjectIdentifier(preview))
        } else {
            searchPage
        }
    }

    private var searchPage: some View {
        @Bindable var youtube = app.youtube
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search YouTube, or paste a video link", text: $youtube.query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit { app.searchYouTube(youtube.query) }
                if youtube.isSearching {
                    ProgressView().controlSize(.small)
                } else if !youtube.query.isEmpty {
                    Button {
                        youtube.query = ""
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear")
                }
            }
            .font(.title3)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .frame(maxWidth: 640)
            .padding(.horizontal, 28)
            .padding(.top, 16)
            .padding(.bottom, 4)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.background)
        .navigationSubtitle(subtitle)
        .onAppear {
            if youtube.results.isEmpty { fieldFocused = true }
        }
    }

    @ViewBuilder
    private var content: some View {
        let youtube = app.youtube
        let videos = app.displayedVideos
        if youtube.isSearching && videos.isEmpty {
            ProgressView("Searching YouTube…")
        } else if let error = youtube.error {
            ContentUnavailableView("Couldn't Search YouTube", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if youtube.searchedQuery.isEmpty {
            ContentUnavailableView {
                Label("Search YouTube", systemImage: "play.rectangle")
            } description: {
                Text("Find any video and watch it here: no recommendations, no Shorts, no comments. Paste a video link to play it straight away.")
            }
        } else if videos.isEmpty {
            ContentUnavailableView.search(text: youtube.searchedQuery)
        } else {
            VideoGrid(onNearEnd: { youtube.loadMore() }) {
                ForEach(videos) { video in
                    VideoCard(video: video, showsSource: true) {
                        VideoContextMenu(video: video)
                    }
                }
            }
            .opacity(youtube.isSearching ? 0.5 : 1)
        }
    }

    private var subtitle: String {
        let youtube = app.youtube
        if youtube.isLoadingMore { return "Loading more…" }
        let count = app.displayedVideos.count
        guard count > 0 else { return "" }
        return "\(count) \(count == 1 ? "video" : "videos")\(youtube.canLoadMore ? "+" : "")"
    }
}
