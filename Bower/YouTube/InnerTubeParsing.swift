import Foundation

/// Helpers for walking InnerTube's JSON. The response layout shifts often
/// (renderers become view models, rows move around), so extraction searches by
/// node name rather than following fixed paths.
nonisolated enum JSONNode {
    static func value(_ node: Any?, _ path: String...) -> Any? {
        var current = node
        for key in path {
            if let index = Int(key), let array = current as? [Any] {
                current = array.indices.contains(index) ? array[index] : nil
            } else {
                current = (current as? [String: Any])?[key]
            }
        }
        return current
    }

    static func string(_ node: Any?, _ path: String...) -> String? {
        var current = node
        for key in path {
            if let index = Int(key), let array = current as? [Any] {
                current = array.indices.contains(index) ? array[index] : nil
            } else {
                current = (current as? [String: Any])?[key]
            }
        }
        return current as? String
    }

    /// `{simpleText}`, `{runs:[{text}]}` or `{content}` → plain text.
    static func text(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else { return node as? String }
        if let simple = dict["simpleText"] as? String { return simple }
        if let content = dict["content"] as? String { return content }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return nil
    }

    static func first(_ key: String, in node: Any) -> Any? {
        if let dict = node as? [String: Any] {
            if let hit = dict[key] { return hit }
            for value in dict.values {
                if let hit = first(key, in: value) { return hit }
            }
        } else if let array = node as? [Any] {
            for value in array {
                if let hit = first(key, in: value) { return hit }
            }
        }
        return nil
    }

    static func all(_ key: String, in node: Any, into results: inout [Any]) {
        if let dict = node as? [String: Any] {
            for (k, value) in dict {
                if k == key { results.append(value) }
                all(key, in: value, into: &results)
            }
        } else if let array = node as? [Any] {
            for value in array { all(key, in: value, into: &results) }
        }
    }
}

nonisolated enum InnerTubeParser {
    private static let itemKeys: Set<String> = [
        "lockupViewModel", "videoRenderer", "playlistVideoRenderer", "gridVideoRenderer", "richItemRenderer",
    ]

    struct Page {
        var videos: [Video] = []
        var continuation: String?
    }

    /// Videos on one page of a channel's Videos tab or a playlist, plus the
    /// token for the next page. The token is taken only from the list that
    /// holds the videos: the same response carries other continuations (sort
    /// chips, engagement panels) that lead elsewhere.
    static func page(from json: Any) -> Page {
        var page = Page()
        var seen = Set<String>()
        walk(json, page: &page, seen: &seen)
        return page
    }

    private static func walk(_ node: Any, page: inout Page, seen: inout Set<String>) {
        if let array = node as? [Any] {
            let holdsItems = array.contains { element in
                guard let dict = element as? [String: Any] else { return false }
                return dict.keys.contains(where: itemKeys.contains)
            }
            for element in array {
                if holdsItems, page.continuation == nil, let dict = element as? [String: Any],
                   let token = continuationToken(dict) {
                    page.continuation = token
                    continue
                }
                walk(element, page: &page, seen: &seen)
            }
            return
        }

        guard let dict = node as? [String: Any] else { return }

        if let lockup = dict["lockupViewModel"] as? [String: Any] {
            if let video = parseLockup(lockup), seen.insert(video.id).inserted { page.videos.append(video) }
            return
        }
        for key in ["videoRenderer", "gridVideoRenderer", "playlistVideoRenderer"] {
            if let renderer = dict[key] as? [String: Any] {
                if let video = parseRenderer(renderer), seen.insert(video.id).inserted { page.videos.append(video) }
                return
            }
        }
        for value in dict.values { walk(value, page: &page, seen: &seen) }
    }

    private static func continuationToken(_ element: [String: Any]) -> String? {
        guard let holder = element["continuationItemRenderer"] ?? element["continuationItemViewModel"] else { return nil }
        var commands: [Any] = []
        JSONNode.all("continuationCommand", in: holder, into: &commands)
        return commands.lazy.compactMap { ($0 as? [String: Any])?["token"] as? String }.first
    }

    static func thumbnail(for videoID: String) -> String {
        "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"
    }

    private static func parseLockup(_ lockup: [String: Any]) -> Video? {
        guard let type = lockup["contentType"] as? String, type.contains("VIDEO"),
              let id = lockup["contentId"] as? String,
              let title = JSONNode.text(JSONNode.value(lockup, "metadata", "lockupMetadataViewModel", "title")),
              !title.isEmpty
        else { return nil }

        if isMembersOnly(lockup) { return nil }

        var badges: [Any] = []
        JSONNode.all("thumbnailBadgeViewModel", in: lockup["contentImage"] ?? [:], into: &badges)
        let badgeTexts = badges.compactMap { ($0 as? [String: Any])?["text"] as? String }
        let duration = badgeTexts.first { $0.contains(":") } ?? "Live"

        var publishedAt: Double?
        var parts: [Any] = []
        JSONNode.all("metadataParts", in: lockup["metadata"] ?? [:], into: &parts)
        outer: for case let list as [Any] in parts {
            for part in list {
                // Related videos abbreviate the text ("9y ago") and spell it
                // out only in the accessibility label.
                let texts = [JSONNode.text(JSONNode.value(part, "text")), JSONNode.string(part, "accessibilityLabel")]
                if let date = texts.lazy.compactMap({ $0 }).compactMap(RelativeTime.parse).first {
                    publishedAt = date
                    break outer
                }
            }
        }

        return Video(id: id, title: title, thumbnail: thumbnail(for: id), duration: duration, publishedAt: publishedAt,
                     channelID: channelID(in: lockup["metadata"] ?? [:]))
    }

    // MARK: Search results

    /// Videos in a search response (first page or continuation), each with
    /// its channel's name as `sourceTitle`. Unlike a channel or playlist page,
    /// the next-page token sits beside the results rather than among them.
    static func videoSearchPage(from json: Any) -> Page {
        var page = Page()
        var seen = Set<String>()
        var renderers: [Any] = []
        JSONNode.all("videoRenderer", in: json, into: &renderers)
        for case let renderer as [String: Any] in renderers {
            guard var video = parseRenderer(renderer), seen.insert(video.id).inserted else { continue }
            video.sourceTitle = JSONNode.text(renderer["ownerText"]) ?? JSONNode.text(renderer["longBylineText"])
            page.videos.append(video)
        }
        // Newer responses use lockups for videos too.
        var lockups: [Any] = []
        JSONNode.all("lockupViewModel", in: json, into: &lockups)
        for case let lockup as [String: Any] in lockups {
            guard var video = parseLockup(lockup), seen.insert(video.id).inserted else { continue }
            let rows = JSONNode.value(lockup, "metadata", "lockupMetadataViewModel", "metadata",
                                      "contentMetadataViewModel", "metadataRows") as? [Any]
            video.sourceTitle = JSONNode.text(JSONNode.value(rows?.first, "metadataParts", "0", "text"))
            page.videos.append(video)
        }
        page.continuation = firstContinuation(in: json)
        return page
    }

    /// The videos beside a watch page's player, in a `next` response (first
    /// page or continuation). The rest of the response has continuations of
    /// its own (comments, panels), so only the related list is looked at.
    static func relatedPage(from json: Any) -> Page {
        let list = JSONNode.value(json, "contents", "twoColumnWatchNextResults", "secondaryResults")
            ?? JSONNode.value(json, "onResponseReceivedEndpoints")
        return list.map(videoSearchPage(from:)) ?? Page()
    }

    /// Channels (`channelRenderer`) or playlists (`lockupViewModel` of type
    /// playlist or course) in a search response, in YouTube's order.
    static func sourceResults(from json: Any, kind: SourceKind) -> [SourceSearchResult] {
        var nodes: [Any] = []
        JSONNode.all(kind == .channel ? "channelRenderer" : "lockupViewModel", in: json, into: &nodes)
        var seen = Set<String>()
        return nodes.compactMap { node -> SourceSearchResult? in
            guard let dict = node as? [String: Any] else { return nil }
            let result = kind == .channel ? parseChannelResult(dict) : parsePlaylistResult(dict)
            guard let result, seen.insert(result.id).inserted else { return nil }
            return result
        }
    }

    private static func parseChannelResult(_ renderer: [String: Any]) -> SourceSearchResult? {
        guard let id = renderer["channelId"] as? String, id.hasPrefix("UC"),
              let title = JSONNode.text(renderer["title"]), !title.isEmpty
        else { return nil }
        // Despite the names, the handle comes in `subscriberCountText` and
        // the subscriber count in `videoCountText` on channel results.
        let subtitle = [renderer["subscriberCountText"], renderer["videoCountText"]]
            .compactMap { JSONNode.text($0) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let thumbnails = JSONNode.value(renderer, "thumbnail", "thumbnails") as? [[String: Any]]
        let thumbnail = (thumbnails?.first { ($0["width"] as? Int ?? 0) >= 88 } ?? thumbnails?.last)?["url"] as? String
        return SourceSearchResult(kind: .channel, id: id, title: title, subtitle: subtitle,
                                  thumbnail: thumbnail.map { $0.hasPrefix("//") ? "https:" + $0 : $0 })
    }

    private static func parsePlaylistResult(_ lockup: [String: Any]) -> SourceSearchResult? {
        guard let type = lockup["contentType"] as? String,
              type.contains("PLAYLIST") || type.contains("COURSE"),
              let id = lockup["contentId"] as? String,
              // Mixes (RD…) are generated per viewer and can't be browsed as a list.
              !id.hasPrefix("RD"),
              let title = JSONNode.text(JSONNode.value(lockup, "metadata", "lockupMetadataViewModel", "title")),
              !title.isEmpty
        else { return nil }

        let rows = JSONNode.value(lockup, "metadata", "lockupMetadataViewModel", "metadata",
                                  "contentMetadataViewModel", "metadataRows") as? [Any]
        // Search results lead with the owner; a channel's own Playlists tab
        // has only the type ("Playlist") and a "View full playlist" link.
        let nonOwners: Set<String> = ["Playlist", "Course", "Podcast", "Mix", "View full playlist", "View full course"]
        let owner = (rows ?? []).lazy
            .compactMap { $0 as? [String: Any] }
            .flatMap { ($0["metadataParts"] as? [Any]) ?? [] }
            .compactMap { JSONNode.text(JSONNode.value($0, "text")) }
            .first { !nonOwners.contains($0) && !$0.isEmpty }

        var badges: [Any] = []
        JSONNode.all("thumbnailBadgeViewModel", in: lockup["contentImage"] ?? [:], into: &badges)
        let count = badges.lazy.compactMap { ($0 as? [String: Any])?["text"] as? String }.first

        // Badge icons carry `sources` too (as `clientResource`, no URL), so
        // take the first one that is an actual image.
        var sourceLists: [Any] = []
        JSONNode.all("sources", in: lockup["contentImage"] ?? [:], into: &sourceLists)
        let thumbnail = sourceLists.lazy
            .compactMap { ($0 as? [[String: Any]])?.first?["url"] as? String }
            .first { $0.hasPrefix("http") }
        let subtitle = [owner, count].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return SourceSearchResult(kind: .playlist, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
    }

    /// The first channel (`UC…`) a node links to.
    static func channelID(in node: Any) -> String? {
        var endpoints: [Any] = []
        JSONNode.all("browseEndpoint", in: node, into: &endpoints)
        return endpoints.lazy.compactMap { ($0 as? [String: Any])?["browseId"] as? String }.first { $0.hasPrefix("UC") }
    }

    /// The display texts under `node` (`content`, `simpleText` and run
    /// `text` values), for headers whose layout varies: the caller picks the
    /// ones it wants by their shape, such as "@handle" or "12 videos".
    static func texts(in node: Any) -> [String] {
        var out: [String] = []
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                for (key, value) in dict {
                    if let string = value as? String, ["content", "simpleText", "text"].contains(key) {
                        out.append(string)
                    } else {
                        walk(value)
                    }
                }
            } else if let array = node as? [Any] {
                array.forEach(walk)
            }
        }
        walk(node)
        return out
    }

    /// A video count such as "256 videos" or "16 lessons" among `texts`.
    static func countText(in texts: [String]) -> String? {
        texts.first { $0.range(of: #"^[\d.,]+[KMB]? (videos?|lessons?)$"#, options: .regularExpression) != nil }
    }

    /// The next-page token of the first `continuationItemRenderer` in `json`.
    static func firstContinuation(in json: Any) -> String? {
        var holders: [Any] = []
        JSONNode.all("continuationItemRenderer", in: json, into: &holders)
        return holders.lazy.compactMap { holder -> String? in
            var commands: [Any] = []
            JSONNode.all("continuationCommand", in: holder, into: &commands)
            return commands.lazy.compactMap { ($0 as? [String: Any])?["token"] as? String }.first
        }.first
    }

    private static func isMembersOnly(_ node: Any) -> Bool {
        var badges: [Any] = []
        JSONNode.all("badgeText", in: node, into: &badges)
        if badges.contains(where: { ($0 as? String)?.localizedCaseInsensitiveContains("members only") == true }) { return true }
        var styles: [Any] = []
        JSONNode.all("style", in: node, into: &styles)
        return styles.contains { ($0 as? String) == "BADGE_STYLE_TYPE_MEMBERS_ONLY" }
    }

    private static func parseRenderer(_ renderer: [String: Any]) -> Video? {
        guard let id = renderer["videoId"] as? String,
              let title = JSONNode.text(renderer["title"]), !title.isEmpty
        else { return nil }
        if isMembersOnly(renderer["badges"] ?? []) { return nil }

        let duration = JSONNode.text(renderer["lengthText"]) ?? "Live"
        var published = JSONNode.text(renderer["publishedTimeText"]) ?? ""
        if published.isEmpty, let info = JSONNode.text(renderer["videoInfo"]) { published = info }

        let byline = renderer["ownerText"] ?? renderer["shortBylineText"] ?? renderer["longBylineText"]
        return Video(id: id, title: title, thumbnail: thumbnail(for: id), duration: duration,
                     publishedAt: RelativeTime.parse(published), channelID: byline.flatMap(channelID(in:)))
    }
}
