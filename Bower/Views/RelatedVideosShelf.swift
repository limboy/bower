import SwiftUI

/// A row of videos related to the one being watched, under the player. The
/// video list beside it stays as it is.
struct RelatedVideosShelf: View {
    @Environment(AppModel.self) private var app
    let related: RelatedVideos

    /// Room at the ends for a hovered card's shadow. The row stays short of
    /// the pane's edges: a scroll view that touches one is mirrored, blurred,
    /// behind the video list.
    private let inset: CGFloat = 8

    @State private var position = ScrollPosition(edge: .leading)
    @State private var metrics = Metrics()

    private struct Metrics: Equatable {
        var offset: CGFloat = 0
        var visible: CGFloat = 0
        var content: CGFloat = 0
        var canGoBack: Bool { offset > 1 }
        var canGoForward: Bool { offset + visible < content - 1 }
        var isNearEnd: Bool { visible > 0 && offset + visible * 2 >= content }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            content
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("More Like This")
                .font(.headline)
            Spacer(minLength: 8)
            if !related.videos.isEmpty {
                headerButton("Scroll Back", systemImage: "chevron.left") { page(-1) }
                    .disabled(!metrics.canGoBack)
                headerButton("Scroll Forward", systemImage: "chevron.right") { page(1) }
                    .disabled(!metrics.canGoForward)
            }
            headerButton("Close", systemImage: "xmark") {
                withAnimation(.snappy(duration: 0.25)) { app.closeRelated() }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let error = related.error {
            HStack(spacing: 10) {
                Text(error).foregroundStyle(.secondary)
                Button("Try Again") { related.loadIfNeeded() }
            }
        } else if related.videos.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Finding related videos…").foregroundStyle(.secondary)
            }
            // As tall as the row that replaces it.
            .frame(maxWidth: .infinity, minHeight: 176)
        } else {
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(related.videos.filter { !app.store.isSkipped($0.id) }) { video in
                        VideoCard(video: video, showsSource: true, onPlay: { app.playRelated(video) }) {
                            VideoContextMenu(video: video, onPlay: { app.playRelated(video) })
                        }
                        .frame(width: 210)
                    }
                }
                // Room for a hovered card's shadow.
                .padding(.vertical, 6)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .scrollIndicators(.never)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Metrics.self) { geometry in
                Metrics(offset: geometry.contentOffset.x + geometry.contentInsets.leading,
                        visible: geometry.containerSize.width,
                        content: geometry.contentSize.width + geometry.contentInsets.leading + geometry.contentInsets.trailing)
            } action: { old, new in
                metrics = new
                // Also when a page has arrived but still doesn't fill the row.
                if new.isNearEnd, !old.isNearEnd || old.content != new.content { related.loadMore() }
            }
            .padding(.horizontal, -inset)
        }
    }

    private func page(_ direction: CGFloat) {
        let target = metrics.offset + direction * max(metrics.visible - 2 * inset - 100, 226)
        withAnimation(.snappy) {
            position.scrollTo(x: min(max(target, 0), max(metrics.content - metrics.visible, 0)))
        }
    }

    private func headerButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
    }
}
