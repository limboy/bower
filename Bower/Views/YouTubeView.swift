import SwiftUI

/// A video in the library that matches the Search page's query.
private struct LibraryResult: Identifiable {
    var video: Video
    var selection: LibrarySelection
    var sourceTitle: String
    var icon: String
    /// Lowercased title and source, matched against the query.
    var haystack: String
    var id: String { "\(video.id)-\(sourceTitle)" }
}

/// The Search page (⌘K): videos already in the library, or YouTube's videos
/// to play and channels and playlists to follow, with nothing else of
/// YouTube's around them: no recommendations, Shorts, or comments.
struct YouTubeView: View {
    @Environment(AppModel.self) private var app
    @FocusState private var fieldFocused: Bool

    // Library scope, matched on every keystroke.
    @State private var index: [LibraryResult] = []
    @State private var libraryResults: [LibraryResult] = []
    /// The row Return opens, in the Library, Channels and Playlists scopes.
    @State private var highlighted: String?

    var body: some View {
        if let preview = app.currentPreview {
            SourcePreviewView(preview: preview)
                .id(ObjectIdentifier(preview))
        } else {
            searchPage
        }
    }

    private var youtube: YouTubeSearch { app.youtube }
    private var trimmedQuery: String { youtube.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isBusy: Bool {
        switch youtube.scope {
        case .library: false
        case .videos: youtube.isSearching
        case .channels, .playlists: youtube.isSearchingSources
        }
    }

    private var searchPage: some View {
        @Bindable var youtube = app.youtube
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(youtube.scope.prompt, text: $youtube.query)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .onKeyPress(.downArrow) { moveHighlight(1) }
                    .onKeyPress(.upArrow) { moveHighlight(-1) }
                    .onKeyPress(.tab) { cycleScope(); return .handled }
                if isBusy {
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

            Picker("Search In", selection: $youtube.scope) {
                ForEach(SearchScope.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            .help("Search your library, or YouTube for videos to watch and channels and playlists to follow (Tab switches)")
            .padding(.top, 12)
            .padding(.bottom, 4)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.background)
        .navigationSubtitle(subtitle)
        .onAppear {
            buildIndex()
            if app.wantsSearchFocus || youtube.scope != .videos || youtube.results.isEmpty {
                fieldFocused = true
            }
            app.wantsSearchFocus = false
        }
        .onChange(of: app.wantsSearchFocus) { _, wants in
            guard wants else { return }
            fieldFocused = true
            app.wantsSearchFocus = false
        }
        .onChange(of: youtube.query) {
            if youtube.scope == .library { matchLibrary() }
        }
        .onChange(of: youtube.scope) { scopeChanged() }
        .onChange(of: youtube.sourcesKey) { highlighted = youtube.sources.first?.id }
        .onChange(of: app.store.contentRevision) { buildIndex() }
        .onChange(of: app.store.userRevision) { buildIndex() }
    }

    @ViewBuilder
    private var content: some View {
        switch youtube.scope {
        case .library: libraryContent
        case .videos: videosContent
        case .channels, .playlists: sourcesContent
        }
    }

    // MARK: Library

    @ViewBuilder
    private var libraryContent: some View {
        if trimmedQuery.isEmpty {
            ContentUnavailableView("Search Your Library", systemImage: "magnifyingglass",
                                   description: Text("Find videos by title, channel, or playlist."))
        } else if libraryResults.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
        } else {
            resultList(libraryResults.map(\.id)) { id in
                if let result = libraryResults.first(where: { $0.id == id }) { libraryRow(result) }
            }
        }
    }

    private func libraryRow(_ result: LibraryResult) -> some View {
        HStack(spacing: 10) {
            RemoteImage(url: result.video.thumbnail)
                .frame(width: 72, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(result.video.title)
                    .lineLimit(1)
                Label(result.sourceTitle, systemImage: result.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(result.video.duration)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(6)
        .background(result.id == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { if $0 { highlighted = result.id } }
        .onTapGesture { open(result) }
        .help("Show in your library")
    }

    private func buildIndex() {
        let store = app.store
        var seen = Set<String>()
        var items: [LibraryResult] = []
        for (kind, sources) in [(SourceKind.playlist, store.playlists), (.channel, store.channels)] {
            for source in sources {
                for video in source.items where seen.insert(video.id).inserted {
                    items.append(LibraryResult(video: video, selection: LibrarySelection(SourceRef(type: kind, id: source.id)),
                                               sourceTitle: source.title,
                                               icon: kind == .playlist ? "list.and.film" : "person.crop.circle",
                                               haystack: "\(video.title) \(source.title)".lowercased()))
                }
            }
        }
        for video in store.videos(for: .bookmarks) where seen.insert(video.id).inserted {
            items.append(LibraryResult(video: video, selection: .bookmarks, sourceTitle: "Bookmarks", icon: "bookmark",
                                       haystack: "\(video.title) bookmarks".lowercased()))
        }
        index = items
        if youtube.scope == .library { matchLibrary() }
    }

    private func matchLibrary() {
        let terms = youtube.query.lowercased().split(separator: " ")
        var hits: [LibraryResult] = []
        if !terms.isEmpty {
            for item in index where terms.allSatisfy({ item.haystack.contains($0) }) {
                hits.append(item)
                if hits.count == 60 { break }
            }
        }
        libraryResults = hits
        if !hits.contains(where: { $0.id == highlighted }) { highlighted = hits.first?.id }
    }

    private func open(_ result: LibraryResult) {
        app.reveal(result.video.id, in: result.selection)
    }

    // MARK: Videos

    @ViewBuilder
    private var videosContent: some View {
        let videos = app.displayedVideos
        if youtube.isSearching && videos.isEmpty {
            ProgressView("Searching YouTube…")
        } else if let error = youtube.error {
            ContentUnavailableView("Couldn't Search YouTube", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if youtube.searchedQuery.isEmpty {
            ContentUnavailableView {
                Label("Watch Anything on YouTube", systemImage: "play.rectangle")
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

    // MARK: Channels and playlists

    private var sourcesKey: String? {
        youtube.scope.sourceKind.map { YouTubeSearch.sourcesKey($0, trimmedQuery) }
    }

    /// Whether `youtube.sources` answer what the field and scope ask.
    private var sourcesAreCurrent: Bool {
        !youtube.isSearchingSources && sourcesKey != nil && youtube.sourcesKey == sourcesKey
    }

    @ViewBuilder
    private var sourcesContent: some View {
        let isChannels = youtube.scope == .channels
        if youtube.isSearchingSources {
            ProgressView("Searching YouTube…")
        } else if trimmedQuery.isEmpty || !sourcesAreCurrent {
            ContentUnavailableView {
                Label("Find \(isChannels ? "Channels" : "Playlists") on YouTube",
                      systemImage: isChannels ? "person.crop.circle.badge.plus" : "text.badge.plus")
            } description: {
                Text(trimmedQuery.isEmpty
                     ? "Type a name and press Return. Pick a result to look through it, or Add it straight away."
                     : "Press Return to search YouTube for “\(trimmedQuery)”.")
            }
        } else if let error = youtube.sourcesError {
            ContentUnavailableView("Couldn't Search YouTube", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if youtube.sources.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
        } else {
            resultList(youtube.sources.map(\.id)) { id in
                if let result = youtube.sources.first(where: { $0.id == id }) { sourceRow(result) }
            }
        }
    }

    private func sourceRow(_ result: SourceSearchResult) -> some View {
        let isChannel = result.kind == .channel
        let inLibrary = app.store.source(result.ref) != nil
        return HStack(spacing: 10) {
            RemoteImage(url: result.thumbnail, maxPixelSize: isChannel ? 96 : 160) {
                Image(systemName: isChannel ? "person.crop.circle.fill" : "list.and.film")
                    .foregroundStyle(.secondary)
            }
            .frame(width: isChannel ? 40 : 72, height: 40)
            .clipShape(isChannel ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 4)))
            .frame(width: 72)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                    .lineLimit(1)
                if !result.subtitle.isEmpty {
                    Text(result.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if inLibrary {
                Label("In Library", systemImage: "checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if app.addingRefs.contains(result.ref) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Adding…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Button("Add") { app.addSource(result.ref) }
                    .controlSize(.small)
            }
        }
        .padding(6)
        .background(result.id == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { if $0 { highlighted = result.id } }
        .onTapGesture { app.openSource(result.ref, seed: result) }
        .help(inLibrary ? "Show in your library" : "Look through it before adding")
    }

    private func runSourceSearch() {
        guard let kind = youtube.scope.sourceKind, !trimmedQuery.isEmpty else { return }
        youtube.searchSources(trimmedQuery, kind: kind)
    }

    // MARK: Shared

    private func resultList<Row: View>(_ ids: [String], @ViewBuilder row: @escaping (String) -> Row) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(ids, id: \.self) { id in
                        row(id).id(id)
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 28)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: highlighted) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func submit() {
        switch youtube.scope {
        case .library:
            if let pick = libraryResults.first(where: { $0.id == highlighted }) ?? libraryResults.first { open(pick) }
        case .videos:
            guard !trimmedQuery.isEmpty else { return }
            app.searchYouTube(trimmedQuery)
        case .channels, .playlists:
            if sourcesAreCurrent,
               let pick = youtube.sources.first(where: { $0.id == highlighted }) ?? youtube.sources.first {
                app.openSource(pick.ref, seed: pick)
            } else {
                runSourceSearch()
            }
        }
    }

    /// Switching scope is a deliberate act, so it searches what's typed.
    private func scopeChanged() {
        fieldFocused = true
        highlighted = nil
        switch youtube.scope {
        case .library:
            matchLibrary()
        case .videos:
            if !trimmedQuery.isEmpty, trimmedQuery != youtube.searchedQuery {
                app.searchYouTube(trimmedQuery)
            }
        case .channels, .playlists:
            if sourcesAreCurrent {
                highlighted = youtube.sources.first?.id
            } else {
                runSourceSearch()
            }
        }
    }

    private func cycleScope() {
        let all = SearchScope.allCases
        youtube.scope = all[(all.firstIndex(of: youtube.scope)! + 1) % all.count]
    }

    private func moveHighlight(_ delta: Int) -> KeyPress.Result {
        let ids: [String]
        switch youtube.scope {
        case .library: ids = libraryResults.map(\.id)
        case .channels, .playlists: ids = sourcesAreCurrent ? youtube.sources.map(\.id) : []
        case .videos: return .ignored
        }
        guard !ids.isEmpty else { return .handled }
        let current = ids.firstIndex { $0 == highlighted } ?? -1
        highlighted = ids[min(max(current + delta, 0), ids.count - 1)]
        return .handled
    }

    private var subtitle: String {
        switch youtube.scope {
        case .library:
            let count = libraryResults.count
            guard !trimmedQuery.isEmpty, count > 0 else { return "" }
            return "\(count)\(count == 60 ? "+" : "") \(count == 1 ? "video" : "videos")"
        case .videos:
            if youtube.isLoadingMore { return "Loading more…" }
            let count = app.displayedVideos.count
            guard count > 0 else { return "" }
            return "\(count) \(count == 1 ? "video" : "videos")\(youtube.canLoadMore ? "+" : "")"
        case .channels, .playlists:
            guard sourcesAreCurrent, !youtube.sources.isEmpty else { return "" }
            let count = youtube.sources.count
            let noun = youtube.scope == .channels ? (count == 1 ? "channel" : "channels")
                                                  : (count == 1 ? "playlist" : "playlists")
            return "\(count) \(noun)"
        }
    }
}
