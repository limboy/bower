import AppKit
import SwiftUI

/// A channel or playlist that isn't in the library, shown on the YouTube
/// page: its videos (and a channel's playlists) to look through, and a
/// button to add it.
struct SourcePreviewView: View {
    @Environment(AppModel.self) private var app
    let preview: SourcePreview

    var body: some View {
        @Bindable var preview = preview
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, preview.ref.type == .channel ? 10 : 6)

            if preview.ref.type == .channel {
                Picker("Show", selection: $preview.tab) {
                    ForEach(SourcePreview.Tab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
            }

            Group {
                if preview.tab == .playlists && preview.ref.type == .channel {
                    playlistsContent
                } else {
                    videosContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.background)
        .navigationSubtitle(subtitle)
    }

    // MARK: Header

    private var header: some View {
        let isChannel = preview.ref.type == .channel
        return HStack(alignment: .center, spacing: 16) {
            // A channel's avatar; a playlist's cover would only repeat its
            // first video, right below.
            if isChannel {
                RemoteImage(url: preview.thumbnail, maxPixelSize: 160) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 72, height: 72)
                .background(.quaternary.opacity(0.5))
                .clipShape(Circle())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(preview.title.isEmpty ? " " : preview.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                byline
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            AddSourceButton(ref: preview.ref)
                .controlSize(.large)
            Button {
                NSWorkspace.shared.open(preview.watchURL)
            } label: {
                Label("Open in YouTube", systemImage: "safari")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help("Open in YouTube")
        }
    }

    /// A playlist's owner links to their channel.
    @ViewBuilder
    private var byline: some View {
        if let ownerID = preview.ownerID, let owner = preview.ownerName, preview.subtitle.hasPrefix(owner) {
            HStack(spacing: 0) {
                OwnerLink(name: owner) {
                    app.openSource(SourceRef(type: .channel, id: ownerID))
                }
                Text(preview.subtitle.dropFirst(owner.count))
            }
        } else {
            Text(preview.subtitle)
        }
    }

    // MARK: Lists

    @ViewBuilder
    private var videosContent: some View {
        let videos = app.displayedVideos
        if preview.isLoading && videos.isEmpty {
            ProgressView()
        } else if let error = preview.error {
            ContentUnavailableView("Couldn't Load", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if videos.isEmpty {
            ContentUnavailableView("No Videos", systemImage: "play.slash")
        } else {
            VideoGrid(onNearEnd: { preview.loadMoreVideos() }) {
                ForEach(videos) { video in
                    VideoCard(video: video, showsSource: preview.ref.type == .playlist) {
                        VideoContextMenu(video: video)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var playlistsContent: some View {
        if preview.isLoadingPlaylists && preview.playlists.isEmpty {
            ProgressView()
        } else if let error = preview.playlistsError {
            ContentUnavailableView("Couldn't Load Playlists", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if preview.playlists.isEmpty {
            ContentUnavailableView("No Playlists", systemImage: "list.and.film")
        } else {
            VideoGrid(onNearEnd: { preview.loadMorePlaylists() }) {
                ForEach(preview.playlists) { playlist in
                    PlaylistCard(playlist: playlist)
                }
            }
        }
    }

    private var subtitle: String {
        if preview.isLoadingMore { return "Loading more…" }
        if preview.tab == .playlists && preview.ref.type == .channel {
            let count = preview.playlists.count
            return count == 0 ? "" : "\(count) \(count == 1 ? "playlist" : "playlists")"
        }
        let count = app.displayedVideos.count
        return count == 0 ? "" : "\(count) \(count == 1 ? "video" : "videos")"
    }
}

/// Add to Library, or where it already is.
struct AddSourceButton: View {
    @Environment(AppModel.self) private var app
    let ref: SourceRef

    var body: some View {
        if app.store.source(ref) != nil {
            Button {
                app.openSource(ref)
            } label: {
                Label("In Library", systemImage: "checkmark")
            }
            .buttonStyle(.bordered)
            .help("Show in your library")
        } else if app.addingRefs.contains(ref) {
            Button {} label: {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Adding…")
                }
            }
            .buttonStyle(.bordered)
            .disabled(true)
        } else {
            Button {
                app.addSource(ref)
            } label: {
                Label("Add to Library", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .help(ref.type == .channel ? "Follow this channel in Bower" : "Follow this playlist in Bower")
        }
    }
}

/// A channel name that underlines on hover and opens the channel.
struct OwnerLink: View {
    let name: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(name)
                .foregroundStyle(isHovering ? .primary : .secondary)
                .underline(isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("Show \(name)")
    }
}

/// A playlist on a channel's Playlists tab.
private struct PlaylistCard: View {
    @Environment(AppModel.self) private var app
    let playlist: SourceSearchResult
    @State private var isHovering = false

    var body: some View {
        let inLibrary = app.store.source(playlist.ref) != nil
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    RemoteImage(url: playlist.thumbnail) {
                        Color.secondary.opacity(0.15)
                            .overlay { Image(systemName: "list.and.film").font(.largeTitle).foregroundStyle(.secondary) }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if inLibrary {
                        Label("In Library", systemImage: "checkmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.78), in: Capsule())
                            .padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(isHovering ? 0.22 : 0.08), radius: isHovering ? 10 : 4, y: isHovering ? 5 : 2)
                .scaleEffect(isHovering ? 1.015 : 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.title)
                    .font(.headline)
                    .lineLimit(1)
                if !playlist.subtitle.isEmpty {
                    Text(playlist.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) { isHovering = hovering }
        }
        .onTapGesture { app.openSource(playlist.ref, seed: playlist) }
        .contextMenu {
            Button("Open") { app.openSource(playlist.ref, seed: playlist) }
            if !inLibrary {
                Button("Add to Library") { app.addSource(playlist.ref) }
            }
            Divider()
            Button("Open in YouTube") { NSWorkspace.shared.open(Source.browserURL(kind: .playlist, id: playlist.id)) }
        }
        .help(playlist.title)
    }
}
