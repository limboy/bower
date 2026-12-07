import AppKit
import SwiftUI

// MARK: - Add

struct AddSourceSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isWorking = false
    @State private var error: String?

    private var kind: YouTubeURL.Kind? { YouTubeURL.classify(text) }

    private var kindLabel: (String, String)? {
        switch kind {
        case .playlist: ("Playlist", "list.and.film")
        case .channel: ("Channel", "person.crop.circle")
        case .video: ("Video — added to Bookmarks", "play.rectangle")
        case .unsupported(let reason): (reason, "exclamationmark.triangle")
        case nil: nil
        }
    }

    private var canAdd: Bool {
        switch kind {
        case .playlist, .channel, .video: !isWorking
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Add from YouTube")
                    .font(.title3.weight(.semibold))
                Text("Paste a link to a playlist, a channel, or a single video.")
                    .foregroundStyle(.secondary)
            }

            // Verbatim: as a LocalizedStringKey the URL would be parsed as a
            // Markdown link and drawn in the link color.
            TextField("URL", text: $text, prompt: Text(verbatim: "https://www.youtube.com/@channel"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .disabled(isWorking)
                .onSubmit { if canAdd { add() } }
                .onChange(of: text) { error = nil }

            HStack(alignment: .firstTextBaseline) {
                Group {
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                    } else if isWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Fetching videos…")
                        }
                        .foregroundStyle(.secondary)
                    } else if let (label, icon) = kindLabel {
                        Label(label, systemImage: icon)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 12)
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isWorking)
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAdd)
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(isWorking)
        .onAppear {
            // Offer a YouTube link that is already on the clipboard.
            if let clip = NSPasteboard.general.string(forType: .string), YouTubeURL.classify(clip) != nil, clip.count < 500 {
                text = clip.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private func add() {
        isWorking = true
        error = nil
        Task {
            do {
                let added = try await app.library.add(text)
                dismiss()
                if let videoID = added.videoID {
                    app.reveal(videoID, in: added.selection)
                } else {
                    app.selection = added.selection
                }
            } catch {
                self.error = error.localizedDescription
            }
            isWorking = false
        }
    }
}

// MARK: - Cookie

struct CookieSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var hasSaved = CookieStore.shared.hasCookie
    @State private var status: Status = .idle

    enum Status: Equatable {
        case idle, busy
        case ok(String)
        case error(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("YouTube Account")
                    .font(.title3.weight(.semibold))
                Text("Signs library requests and the video player in as your account, so YouTube stops treating Bower as a bot. Paste the `cookie` header from a signed-in youtube.com request, or the contents of a cookies.txt export.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextEditor(text: $input)
                .font(.system(.caption, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .frame(height: 120)
                .disabled(status == .busy)
                .overlay(alignment: .topLeading) {
                    if input.isEmpty {
                        Text(hasSaved ? "Paste a new cookie to replace the saved one" : "SID=…; SAPISID=…; …")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(11)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: input) { if status != .busy { status = .idle } }

            HStack(alignment: .firstTextBaseline) {
                statusView
                Spacer()
                if hasSaved {
                    Button("Remove") { remove() }
                        .disabled(status == .busy)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(status == .busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Text("These cookies give full access to your Google account. They are kept in this app's data folder and only ever sent to YouTube. While one is saved, watching here counts towards your account's history and recommendations.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .idle:
            Text(hasSaved ? "A cookie is saved." : "No cookie saved — requests are anonymous.")
                .foregroundStyle(.secondary)
        case .busy:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking with YouTube…").foregroundStyle(.secondary)
            }
        case .ok(let message):
            Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .error(let message):
            Label(message, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
    }

    private func save() {
        let parsed = ParsedCookie(input: input)
        guard !parsed.cookie.isEmpty else {
            status = .error("No cookies found in that text.")
            return
        }
        guard parsed.hasSAPISID else {
            status = .error("Missing SAPISID — copy it from a signed-in youtube.com tab, including secure cookies.")
            return
        }
        status = .busy
        CookieStore.shared.set(parsed.cookie)
        hasSaved = true
        input = ""
        Task {
            await CookieStore.shared.syncToWebKit(clearExisting: true)
            app.playback.player.reload()
            let result = await InnerTubeClient.shared.verifySignedIn()
            if result.signedIn {
                status = .ok(result.accountName.map { "Signed in as \($0)." } ?? "Cookie accepted by YouTube.")
            } else {
                status = .error("Saved, but YouTube didn't accept it\(result.detail.map { " — \($0)" } ?? ""). If it expired, sign in again and re-copy.")
            }
        }
    }

    private func remove() {
        CookieStore.shared.set("")
        hasSaved = false
        input = ""
        status = .ok("Cookie removed. Requests and playback are anonymous again.")
        Task {
            await CookieStore.shared.syncToWebKit(clearExisting: true)
            app.playback.player.reload()
        }
    }
}

// MARK: - Search

private struct SearchResult: Identifiable {
    var video: Video
    var selection: LibrarySelection
    var sourceTitle: String
    var icon: String
    /// Lowercased title and source, matched against the query.
    var haystack: String
    var id: String { "\(video.id)-\(sourceTitle)" }
}

/// What ⌘K searches: videos already in the library, or YouTube itself for
/// videos to watch (shown on the YouTube page) or channels and playlists to
/// follow.
private enum SearchScope: String, CaseIterable, Identifiable {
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
        case .videos: "Search YouTube for videos"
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

/// Searches every video in the library, or YouTube for channels and
/// playlists to add (⌘K).
struct SearchSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var scope: SearchScope = .library
    @State private var query = ""
    @State private var index: [SearchResult] = []
    @State private var results: [SearchResult] = []
    @State private var highlighted: String?
    @FocusState private var fieldFocused: Bool
    @State private var sheetWindow: NSWindow?
    @State private var clickMonitor: Any?

    // YouTube scopes. Searching is a network round trip, so it runs on
    // Return rather than on every keystroke.
    @State private var remoteResults: [SourceSearchResult] = []
    /// The scope and query `remoteResults` answer, or nil before a search.
    @State private var searchedKey: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var isSearching = false
    @State private var remoteError: String?
    @State private var addingID: String?
    @State private var addError: String?

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var currentKey: String { "\(scope.rawValue):\(trimmedQuery)" }

    private func search(_ query: String) -> [SearchResult] {
        let terms = query.lowercased().split(separator: " ")
        guard !terms.isEmpty else { return [] }
        var hits: [SearchResult] = []
        for item in index {
            if terms.allSatisfy({ item.haystack.contains($0) }) {
                hits.append(item)
                if hits.count == 60 { break }
            }
        }
        return hits
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.title3)
                TextField(scope.prompt, text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .onKeyPress(.downArrow) { moveHighlight(1); return .handled }
                    .onKeyPress(.upArrow) { moveHighlight(-1); return .handled }
                    .onKeyPress(.tab) { cycleScope(); return .handled }
                    .onChange(of: query) {
                        if scope == .library {
                            results = search(query)
                            highlighted = results.first?.id
                        }
                        addError = nil
                    }
                Picker("Search In", selection: $scope) {
                    ForEach(SearchScope.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Search your library, or YouTube for videos to watch and channels and playlists to add (Tab switches)")
            }
            .padding(16)

            Divider()
            // One fixed-height area for every state, so the sheet doesn't
            // resize (and flash) as typing switches between them.
            Group {
                switch scope {
                case .library: libraryContent
                case .videos: videosContent
                case .channels, .playlists: remoteContent
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 380)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let addError {
                    Label(addError, systemImage: "exclamationmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.bar)
                }
            }
        }
        .frame(width: 600)
        .background(WindowAccessor { sheetWindow = $0 })
        .onAppear {
            buildIndex()
            fieldFocused = true
            installClickMonitor()
        }
        .onDisappear {
            searchTask?.cancel()
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
        }
        .onChange(of: scope) { scopeChanged() }
        .onExitCommand { dismiss() }
    }

    // MARK: Library

    @ViewBuilder
    private var libraryContent: some View {
        if trimmedQuery.isEmpty {
            ContentUnavailableView("Search Your Library", systemImage: "magnifyingglass",
                                   description: Text("Find videos by title, channel, or playlist."))
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            resultList(results.map(\.id)) { id in
                if let result = results.first(where: { $0.id == id }) { resultRow(result) }
            }
        }
    }

    private func resultRow(_ result: SearchResult) -> some View {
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
    }

    private func buildIndex() {
        let store = app.store
        var seen = Set<String>()
        var items: [SearchResult] = []
        for (kind, sources) in [(SourceKind.playlist, store.playlists), (.channel, store.channels)] {
            for source in sources {
                for video in source.items where seen.insert(video.id).inserted {
                    items.append(SearchResult(video: video, selection: LibrarySelection(SourceRef(type: kind, id: source.id)),
                                              sourceTitle: source.title,
                                              icon: kind == .playlist ? "list.and.film" : "person.crop.circle",
                                              haystack: "\(video.title) \(source.title)".lowercased()))
                }
            }
        }
        for video in store.videos(for: .bookmarks) where seen.insert(video.id).inserted {
            items.append(SearchResult(video: video, selection: .bookmarks, sourceTitle: "Bookmarks", icon: "bookmark",
                                      haystack: "\(video.title) bookmarks".lowercased()))
        }
        index = items
    }

    private func open(_ result: SearchResult) {
        dismiss()
        app.reveal(result.video.id, in: result.selection)
    }

    // MARK: YouTube

    private var videosContent: some View {
        ContentUnavailableView {
            Label("Watch Anything on YouTube", systemImage: "play.rectangle")
        } description: {
            Text(trimmedQuery.isEmpty
                 ? "Type what you're looking for and press Return. Results open on the YouTube page."
                 : "Press Return to search YouTube for “\(trimmedQuery)”.")
        }
    }

    @ViewBuilder
    private var remoteContent: some View {
        let noun = scope == .channels ? "Channels" : "Playlists"
        if isSearching {
            ProgressView("Searching YouTube…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if trimmedQuery.isEmpty || searchedKey != currentKey {
            ContentUnavailableView {
                Label("Find \(noun) on YouTube", systemImage: scope == .channels ? "person.crop.circle.badge.plus" : "text.badge.plus")
            } description: {
                Text(trimmedQuery.isEmpty
                     ? "Type a name and press Return. Pick a result to look through it, or Add it straight away."
                     : "Press Return to search YouTube for “\(trimmedQuery)”.")
            }
        } else if let remoteError {
            ContentUnavailableView("Couldn't Search YouTube", systemImage: "exclamationmark.triangle",
                                   description: Text(remoteError))
        } else if remoteResults.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
        } else {
            resultList(remoteResults.map(\.id)) { id in
                if let result = remoteResults.first(where: { $0.id == id }) { remoteRow(result) }
            }
        }
    }

    private func remoteRow(_ result: SourceSearchResult) -> some View {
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
            } else if addingID == result.id {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Adding…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Button("Add") { add(result) }
                    .controlSize(.small)
                    .disabled(addingID != nil)
            }
        }
        .padding(6)
        .background(result.id == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { if $0 { highlighted = result.id } }
        .onTapGesture { activate(result) }
        .help(inLibrary ? "Show in your library" : "Look through it before adding")
    }

    private func runRemoteSearch() {
        guard let kind = scope.sourceKind, !trimmedQuery.isEmpty else { return }
        let key = currentKey
        let text = trimmedQuery
        searchTask?.cancel()
        isSearching = true
        remoteError = nil
        addError = nil
        searchTask = Task {
            let outcome: Result<[SourceSearchResult], Error>
            do {
                outcome = .success(try await InnerTubeClient.shared.searchSources(text, kind: kind))
            } catch {
                outcome = .failure(error)
            }
            // A newer search, or leaving the scope, supersedes this one.
            guard !Task.isCancelled, key == currentKey else { return }
            switch outcome {
            case .success(let found): remoteResults = found
            case .failure(let error):
                remoteResults = []
                remoteError = error.localizedDescription
            }
            searchedKey = key
            highlighted = remoteResults.first?.id
            isSearching = false
        }
    }

    /// Opens a result: the library's list if it's there, otherwise a preview
    /// on the YouTube page to look through before adding.
    private func activate(_ result: SourceSearchResult) {
        guard addingID == nil else { return }
        dismiss()
        app.openSource(result.ref, seed: result)
    }

    /// Adds a result straight away, then shows it.
    private func add(_ result: SourceSearchResult) {
        guard addingID == nil else { return }
        addingID = result.id
        addError = nil
        Task {
            do {
                let added = try await app.library.add(result.ref)
                dismiss()
                app.selection = added.selection
            } catch {
                addError = error.localizedDescription
            }
            addingID = nil
        }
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
                .padding(8)
            }
            .onChange(of: highlighted) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func submit() {
        switch scope {
        case .library:
            if let pick = results.first(where: { $0.id == highlighted }) ?? results.first { open(pick) }
        case .videos:
            guard !trimmedQuery.isEmpty else { return }
            dismiss()
            app.searchYouTube(trimmedQuery)
        case .channels, .playlists:
            if searchedKey == currentKey, !isSearching,
               let pick = remoteResults.first(where: { $0.id == highlighted }) ?? remoteResults.first {
                activate(pick)
            } else {
                runRemoteSearch()
            }
        }
    }

    private func scopeChanged() {
        searchTask?.cancel()
        isSearching = false
        remoteResults = []
        remoteError = nil
        searchedKey = nil
        addError = nil
        fieldFocused = true
        switch scope {
        case .library:
            results = search(query)
            highlighted = results.first?.id
        case .videos:
            highlighted = nil
        case .channels, .playlists:
            highlighted = nil
            // Switching scope is a deliberate act, so search what's typed.
            runRemoteSearch()
        }
    }

    private func cycleScope() {
        let all = SearchScope.allCases
        scope = all[(all.firstIndex(of: scope)! + 1) % all.count]
    }

    private func moveHighlight(_ delta: Int) {
        let ids = scope == .library ? results.map(\.id) : remoteResults.map(\.id)
        guard !ids.isEmpty else { return }
        let current = ids.firstIndex { $0 == highlighted } ?? -1
        let next = min(max(current + delta, 0), ids.count - 1)
        highlighted = ids[next]
    }

    /// The sheet blocks the window behind it, so clicks there never reach
    /// SwiftUI; catch them here and treat them as a dismiss.
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            guard let sheetWindow, event.window !== sheetWindow,
                  event.window === sheetWindow.sheetParent else { return event }
            dismiss()
            return nil
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("theme") private var theme: Theme = .system
    @AppStorage("alwaysOnTop") private var alwaysOnTop = false

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $theme) {
                    ForEach(Theme.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Keep window on top of other apps", isOn: $alwaysOnTop)
            }

            Section("Downloads") {
                Picker("Default Quality", selection: Binding(
                    get: { app.downloads.preferredQuality },
                    set: { app.downloads.preferredQuality = $0 }
                )) {
                    ForEach(DownloadQuality.allCases) { quality in
                        Text(quality.label).tag(quality)
                    }
                }

                LabeledContent("Save To") {
                    Text(app.downloads.downloadsDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Button("Open Downloads Folder") { app.downloads.openDownloadsFolder() }
            }

            Section("YouTube Account") {
                LabeledContent("Cookie") {
                    Text(CookieStore.shared.hasCookie ? "Saved" : "Not set")
                        .foregroundStyle(.secondary)
                }
                Button("Edit YouTube Account…") { app.activeSheet = .cookie }
            }

            Section("Library") {
                LabeledContent("Sources", value: "\(app.store.playlists.count) playlists, \(app.store.channels.count) channels")
                HStack {
                    Button("Import…") { app.importLibrary() }
                    Button("Export…") { app.exportLibrary() }
                    Spacer()
                    Button("Show Data Folder") { NSWorkspace.shared.open(AppPaths.dataDirectory) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
