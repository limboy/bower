import CryptoKit
import Foundation

nonisolated struct YouTubeError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

nonisolated struct ChannelSnapshot: Sendable {
    var id: String
    var title: String
    var avatarURL: String?
    var videos: [Video]
}

nonisolated struct PlaylistSnapshot: Sendable {
    var id: String
    var title: String
    var videos: [Video]
    var hasMore = false
}

nonisolated struct PlayerInfo: Sendable {
    var isMembersOnly = false
    var isEmbeddable = true
    var description = ""
}

nonisolated struct VideoDetails: Sendable {
    var video: Video
    var description: String
}

/// A channel or playlist found by searching YouTube.
nonisolated struct SourceSearchResult: Identifiable, Sendable {
    var kind: SourceKind
    var id: String
    var title: String
    /// Handle and subscribers for a channel; owner and video count for a playlist.
    var subtitle: String
    var thumbnail: String?
    var ref: SourceRef { SourceRef(type: kind, id: id) }
}

/// What a channel or playlist page says about itself, for previewing one
/// that isn't in the library.
nonisolated struct SourceHeader: Sendable {
    var title: String
    /// Handle, subscribers and video count for a channel; owner and video
    /// count for a playlist.
    var subtitle: String
    var thumbnail: String?
    /// A playlist's owner.
    var ownerID: String?
    var ownerName: String?
}

nonisolated struct SourcePreviewPage: Sendable {
    var header: SourceHeader
    var videos: InnerTubeParser.Page
}

nonisolated struct SourceResultsPage: Sendable {
    var results: [SourceSearchResult]
    var continuation: String?
}

/// A minimal InnerTube (YouTube's internal API) client for the WEB client —
/// just the calls Bower needs.
nonisolated final class InnerTubeClient: Sendable {
    static let shared = InnerTubeClient()

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let origin = "https://www.youtube.com"
    private static let clientVersion = "2.20251001.01.00"

    /// Maximum videos fetched on a source's first sync.
    static let initialVideoCap = 500

    nonisolated enum FetchMode: Sendable {
        /// Reads only the first page (used for download URL queueing and
        /// empty OPML channel quick-refresh).
        case firstPage
        /// First sync: follows continuations up to `initialVideoCap`.
        case initial
        /// Incremental channel refresh: starts at page 1 and keeps paging
        /// only while no video overlaps `existingIDs`, bounded by
        /// `initialVideoCap`.
        case newOnly(existingIDs: Set<String>)
        /// Full reload / initially-capped playlist refresh: pages until every
        /// ID in `existingIDs` is covered (with a floor of `initialVideoCap`)
        /// and trims any older untracked tail beyond the last known video.
        case coverExisting(existingIDs: Set<String>)
        /// Follows every continuation to the end with no cap (playlists that
        /// were not truncated on first sync).
        case all
    }

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        // The Cookie header is set by hand from the stored value; a cookie jar
        // would add or override entries behind our back.
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    // MARK: Requests

    @concurrent
    private func post(_ endpoint: String, body: [String: Any]) async throws -> Any {
        var request = URLRequest(url: URL(string: "\(Self.origin)/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        request.httpMethod = "POST"

        var payload = body
        payload["context"] = [
            "client": [
                "clientName": "WEB",
                "clientVersion": Self.clientVersion,
                // Upload dates only come back as localized relative text, so
                // the language must stay English for them to parse.
                "hl": "en",
                "gl": "US",
            ],
            "user": ["lockedSafetyMode": false],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        applyHeaders(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YouTubeError("YouTube returned HTTP \(http.statusCode) for \(endpoint).")
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func applyHeaders(to request: inout URLRequest) {
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("1", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-Youtube-Client-Version")

        let cookie = CookieStore.shared.cookie
        guard !cookie.isEmpty else { return }
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        // Without a SAPISIDHASH the cookie is sent but the request is still
        // treated as anonymous, which is exactly what the bot check rejects.
        if let sapisid = CookieStore.shared.sapisid {
            let timestamp = Int(Date().timeIntervalSince1970)
            let digest = Insecure.SHA1.hash(data: Data("\(timestamp) \(sapisid) \(Self.origin)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            request.setValue("SAPISIDHASH \(timestamp)_\(digest)", forHTTPHeaderField: "Authorization")
            request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        }
    }

    // MARK: Channels

    @concurrent
    func resolveChannelID(_ url: String) async throws -> String {
        if let direct = YouTubeURL.directChannelID(url) { return direct }
        let json = try await post("navigation/resolve_url", body: ["url": YouTubeURL.cleanedChannelURL(url)])
        guard let id = JSONNode.string(json, "endpoint", "browseEndpoint", "browseId"), id.hasPrefix("UC") else {
            throw YouTubeError("Couldn't find a channel at that URL.")
        }
        return id
    }

    /// The channel's Videos tab, newest first.
    @concurrent
    func channel(id: String, mode: FetchMode) async throws -> ChannelSnapshot {
        let (json, metadata) = try await channelVideosTab(id: id)
        let result = try await Self.paginate(firstPage: InnerTubeParser.page(from: json), mode: mode) { token in
            InnerTubeParser.page(from: try await self.post("browse", body: ["continuation": token]))
        }

        return ChannelSnapshot(
            id: metadata["externalId"] as? String ?? id,
            title: metadata["title"] as? String ?? "",
            avatarURL: Self.avatarURL(metadata),
            videos: result.videos
        )
    }

    /// The first page of a channel's Videos tab, with its metadata.
    private func channelVideosTab(id: String) async throws -> (json: Any, metadata: [String: Any]) {
        // `params` selects the Videos tab.
        let json = try await post("browse", body: ["browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA"])
        guard let metadata = JSONNode.first("channelMetadataRenderer", in: json) as? [String: Any] else {
            if let alert = JSONNode.first("alertRenderer", in: json), let text = JSONNode.text(JSONNode.value(alert, "text")) {
                throw YouTubeError(text)
            }
            throw YouTubeError("This channel isn't available.")
        }
        return (json, metadata)
    }

    /// The smallest avatar that stays sharp in the sidebar; the largest is ~900 px.
    private static func avatarURL(_ metadata: [String: Any]) -> String? {
        let avatars = JSONNode.value(metadata, "avatar", "thumbnails") as? [[String: Any]]
        return (avatars?.first { ($0["width"] as? Int ?? 0) >= 88 } ?? avatars?.last)?["url"] as? String
    }

    // MARK: Playlists

    @concurrent
    func playlist(id: String, mode: FetchMode) async throws -> PlaylistSnapshot {
        let json = try await post("browse", body: ["browseId": "VL\(id)"])

        let title = JSONNode.string(JSONNode.first("playlistMetadataRenderer", in: json), "title")
            ?? JSONNode.text(JSONNode.value(JSONNode.first("pageHeaderRenderer", in: json), "pageTitle"))
        guard let title else {
            if let alert = JSONNode.first("alertRenderer", in: json), let text = JSONNode.text(JSONNode.value(alert, "text")) {
                throw YouTubeError(text)
            }
            throw YouTubeError("This playlist doesn't exist or is private.")
        }

        let result = try await Self.paginate(firstPage: InnerTubeParser.page(from: json), mode: mode) { token in
            InnerTubeParser.page(from: try await self.post("browse", body: ["continuation": token]))
        }

        return PlaylistSnapshot(id: id, title: title, videos: result.videos, hasMore: result.hasMore)
    }

    static func paginate(
        firstPage: InnerTubeParser.Page,
        mode: FetchMode,
        cap: Int = initialVideoCap,
        fetchNext: (String) async throws -> InnerTubeParser.Page
    ) async throws -> (videos: [Video], hasMore: Bool) {
        var page = firstPage
        var seen = Set<String>()
        var videos: [Video] = []

        func accept(_ batch: [Video]) -> [Video] {
            let fresh = batch.filter { seen.insert($0.id).inserted }
            videos.append(contentsOf: fresh)
            return fresh
        }

        var lastBatch = accept(page.videos)

        switch mode {
        case .firstPage:
            return (videos, page.continuation != nil)

        case .initial:
            while videos.count < cap, let token = page.continuation {
                page = try await fetchNext(token)
                lastBatch = accept(page.videos)
                if lastBatch.isEmpty { break }
            }
            let hasMore = videos.count > cap || (page.continuation != nil && !lastBatch.isEmpty)
            return (Array(videos.prefix(cap)), hasMore)

        case .newOnly(let existingIDs):
            if existingIDs.isEmpty {
                return (videos, page.continuation != nil)
            }
            while !lastBatch.contains(where: { existingIDs.contains($0.id) }),
                  videos.count < cap,
                  let token = page.continuation {
                page = try await fetchNext(token)
                lastBatch = accept(page.videos)
                if lastBatch.isEmpty { break }
            }
            return (videos, page.continuation != nil)

        case .coverExisting(let existingIDs):
            var remaining = existingIDs
            for video in lastBatch { remaining.remove(video.id) }
            let floorCount = max(cap, existingIDs.count)

            while let token = page.continuation {
                if remaining.isEmpty && videos.count >= cap { break }
                let batchHadKnown = lastBatch.contains { existingIDs.contains($0.id) }
                if videos.count >= floorCount && !batchHadKnown { break }
                page = try await fetchNext(token)
                lastBatch = accept(page.videos)
                if lastBatch.isEmpty { break }
                for video in lastBatch { remaining.remove(video.id) }
            }

            let keepCount = videos.lastIndex(where: { existingIDs.contains($0.id) })
                .map { max(cap, $0 + 1) } ?? cap
            let trimmed = Array(videos.prefix(keepCount))
            let hasMore = videos.count > trimmed.count || (page.continuation != nil && !lastBatch.isEmpty)
            return (trimmed, hasMore)

        case .all:
            while let token = page.continuation {
                page = try await fetchNext(token)
                lastBatch = accept(page.videos)
                if lastBatch.isEmpty { break }
            }
            return (videos, false)
        }
    }

    // MARK: Search

    /// The first page of YouTube's results for `query`, limited to channels
    /// or playlists. Videos are deliberately left out: Bower plays what you
    /// follow, and search is only for finding things to follow.
    @concurrent
    func searchSources(_ query: String, kind: SourceKind) async throws -> [SourceSearchResult] {
        // `params` is the search filter: type = channel or playlist.
        let params = kind == .channel ? "EgIQAg==" : "EgIQAw=="
        let json = try await post("search", body: ["query": query, "params": params])
        return InnerTubeParser.sourceResults(from: json, kind: kind)
    }

    /// One page of YouTube's video results for `query`, or the page after
    /// `continuation` when given.
    @concurrent
    func searchVideos(_ query: String, continuation: String? = nil) async throws -> InnerTubeParser.Page {
        // `params` is the search filter: type = video (no Shorts shelves,
        // channels or playlists mixed in).
        let body: [String: Any] = if let continuation { ["continuation": continuation] }
            else { ["query": query, "params": "EgIQAQ=="] }
        return InnerTubeParser.videoSearchPage(from: try await post("search", body: body))
    }

    // MARK: Related videos

    /// One page of the videos YouTube lists beside `videoID` on its watch
    /// page, or the page after `continuation` when given.
    @concurrent
    func relatedVideos(to videoID: String, continuation: String? = nil) async throws -> InnerTubeParser.Page {
        let body: [String: Any] = if let continuation { ["continuation": continuation] }
            else { ["videoId": videoID] }
        return InnerTubeParser.relatedPage(from: try await post("next", body: body))
    }

    // MARK: Previews

    /// A channel's header and the first page of its Videos tab.
    @concurrent
    func channelPreview(id: String) async throws -> SourcePreviewPage {
        let (json, metadata) = try await channelVideosTab(id: id)
        let texts = InnerTubeParser.texts(in: JSONNode.value(json, "header") ?? [:])
        let subtitle = [
            texts.first { $0.hasPrefix("@") },
            texts.first { $0.hasSuffix("subscribers") || $0.hasSuffix("subscriber") },
            InnerTubeParser.countText(in: texts),
        ].compactMap { $0 }.joined(separator: " · ")
        let header = SourceHeader(title: metadata["title"] as? String ?? "", subtitle: subtitle,
                                  thumbnail: Self.avatarURL(metadata))
        return SourcePreviewPage(header: header, videos: InnerTubeParser.page(from: json))
    }

    /// One page of a channel's Playlists tab, or the page after `continuation`.
    @concurrent
    func channelPlaylists(id: String, continuation: String? = nil) async throws -> SourceResultsPage {
        // `params` selects the Playlists tab.
        let body: [String: Any] = if let continuation { ["continuation": continuation] }
            else { ["browseId": id, "params": "EglwbGF5bGlzdHPyBgQKAkIA"] }
        let json = try await post("browse", body: body)
        return SourceResultsPage(results: InnerTubeParser.sourceResults(from: json, kind: .playlist),
                                 continuation: InnerTubeParser.firstContinuation(in: json))
    }

    /// A playlist's header and its first page of videos.
    @concurrent
    func playlistPreview(id: String) async throws -> SourcePreviewPage {
        let json = try await post("browse", body: ["browseId": "VL\(id)"])
        let title = JSONNode.string(JSONNode.first("playlistMetadataRenderer", in: json), "title")
            ?? JSONNode.text(JSONNode.value(JSONNode.first("pageHeaderRenderer", in: json), "pageTitle"))
        guard let title else {
            if let alert = JSONNode.first("alertRenderer", in: json), let text = JSONNode.text(JSONNode.value(alert, "text")) {
                throw YouTubeError(text)
            }
            throw YouTubeError("This playlist doesn't exist or is private.")
        }
        let headerNode = JSONNode.value(json, "header") ?? [:]
        let texts = InnerTubeParser.texts(in: headerNode)
        // The newer header says "by Name"; the older one has `ownerText`.
        let owner = texts.first { $0.hasPrefix("by ") }.map { String($0.dropFirst(3)) }
            ?? JSONNode.text(JSONNode.value(headerNode, "playlistHeaderRenderer", "ownerText"))
        let page = InnerTubeParser.page(from: json)
        let header = SourceHeader(
            title: title,
            subtitle: [owner, InnerTubeParser.countText(in: texts)].compactMap { $0 }.joined(separator: " · "),
            thumbnail: page.videos.first?.thumbnail,
            ownerID: InnerTubeParser.channelID(in: headerNode),
            ownerName: owner
        )
        return SourcePreviewPage(header: header, videos: page)
    }

    /// The page of a channel's or playlist's videos after `continuation`.
    @concurrent
    func moreVideos(continuation: String) async throws -> InnerTubeParser.Page {
        InnerTubeParser.page(from: try await post("browse", body: ["continuation": continuation]))
    }

    // MARK: Videos

    @concurrent
    func video(id: String) async throws -> VideoDetails {
        let json = try await post("player", body: ["videoId": id])
        guard let details = JSONNode.value(json, "videoDetails") as? [String: Any],
              let title = details["title"] as? String, !title.isEmpty
        else {
            let status = JSONNode.value(json, "playabilityStatus") as? [String: Any]
            let reason = (status?["reason"] as? String) ?? (status?["status"] as? String)
            throw YouTubeError("Couldn't load video details\(reason.map { " (\($0))" } ?? ""). Please try again.")
        }
        let isLive = details["isLive"] as? Bool ?? false
        let seconds = Int(details["lengthSeconds"] as? String ?? "") ?? 0
        let duration = isLive || seconds == 0 ? "Live" : DurationText.format(seconds: seconds)
        let video = Video(id: id, title: title, thumbnail: InnerTubeParser.thumbnail(for: id), duration: duration,
                          sourceTitle: details["author"] as? String, channelID: details["channelId"] as? String)
        return VideoDetails(video: video, description: details["shortDescription"] as? String ?? "")
    }

    /// What Bower needs when a video starts, from one `player` request:
    /// whether YouTube refuses it because it's for channel members (asked
    /// with the user's cookie, so a member gets `false`; lists already leave
    /// such videos out, but one saved while public can turn members-only
    /// later), and its description. A failed request reports neither.
    @concurrent
    func playerInfo(videoID: String) async -> PlayerInfo {
        guard let json = try? await post("player", body: ["videoId": videoID]) else { return PlayerInfo() }
        var info = PlayerInfo()
        if let status = JSONNode.value(json, "playabilityStatus") as? [String: Any] {
            let state = status["status"] as? String
            if state != "OK" {
                info.isMembersOnly = JSONNode.string(status, "errorScreen", "playerLegacyDesktopYpcOfferRenderer", "offerId") == "sponsors_only_video"
            }
            let playableInEmbed = (status["playableInEmbed"] as? Bool) ?? true
            let hasAgeGate = status["desktopLegacyAgeGateReason"] != nil
            let canAttemptWatchPage = state == "OK" || state == "LOGIN_REQUIRED" || state == "AGE_CHECK_REQUIRED"
            if canAttemptWatchPage && (!playableInEmbed || hasAgeGate) {
                info.isEmbeddable = false
            }
        }
        info.description = JSONNode.string(json, "videoDetails", "shortDescription") ?? ""
        return info
    }

    /// The description from the watch page, for when the player response
    /// carries none.
    @concurrent
    func nextDescription(videoID: String) async -> String {
        guard let json = try? await post("next", body: ["videoId": videoID]) else { return "" }
        return JSONNode.text(JSONNode.first("attributedDescription", in: json)) ?? ""
    }

    // MARK: Account

    /// Confirms YouTube treats requests as signed in, returning the account
    /// name when it can be read.
    @concurrent
    func verifySignedIn() async -> (signedIn: Bool, accountName: String?, detail: String?) {
        var detail: String?
        do {
            let json = try await post("account/account_menu", body: [:])
            let name = JSONNode.text(JSONNode.value(
                JSONNode.first("activeAccountHeaderRenderer", in: json), "accountName"))
            if let name, !name.isEmpty { return (true, name, nil) }
        } catch {
            detail = error.localizedDescription
        }

        // A plain page load reflects the cookie alone, separating an expired
        // cookie from a request-signing problem.
        var request = URLRequest(url: URL(string: "https://www.youtube.com/")!)
        applyHeaders(to: &request)
        if let (data, _) = try? await session.data(for: request),
           let html = String(data: data, encoding: .utf8),
           html.range(of: #""LOGGED_IN"\s*:\s*true"#, options: .regularExpression) != nil {
            return (true, nil, nil)
        }
        return (false, nil, detail ?? "YouTube answered as if signed out")
    }

    @concurrent
    func downloadData(from url: URL) async throws -> (Data, String?) {
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw YouTubeError("Download failed")
        }
        return (data, http.value(forHTTPHeaderField: "Content-Type"))
    }
}
