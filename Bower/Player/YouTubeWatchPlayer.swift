import AppKit
import Observation
import WebKit

/// Plays videos directly on youtube.com/watch inside a lazy WKWebView when
/// the iframe embed is blocked (error 101/150/152/153, `playableInEmbed: false`,
/// or age-restricted embeds). Strips surrounding YouTube chrome so only
/// `#movie_player` is visible.
@Observable
final class YouTubeWatchPlayer: NSObject {
    private(set) var state: YouTubePlayer.State = .unstarted
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var errorMessage: String?
    private(set) var isReady = false
    private(set) var isLoading = false

    @ObservationIgnored var onEnded: (() -> Void)?
    @ObservationIgnored var onStartedPlaying: (() -> Void)?
    @ObservationIgnored var onProgress: ((Double, Double) -> Void)?

    @ObservationIgnored private var _webView: WKWebView?
    @ObservationIgnored private var currentVideoID: String?
    @ObservationIgnored private var reportedPlaying = false
    @ObservationIgnored private var pendingAutoplay: Bool?
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var loadingFallbackTask: Task<Void, Never>?

    var isPlaying: Bool { state == .playing || state == .buffering }

    var webView: WKWebView { ensureWebView() }

    isolated deinit {
        loadingFallbackTask?.cancel()
    }

    private func ensureWebView() -> WKWebView {
        if let _webView { return _webView }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.allowsAirPlayForMediaPlayback = true

        let controller = WKUserContentController()
        controller.add(WeakWatchMessageHandler(self), name: "ltWatch")
        controller.addUserScript(WKUserScript(
            source: Self.bootstrapJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController = controller

        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = InnerTubeClient.userAgent
        view.setValue(false, forKey: "drawsBackground")
        view.underPageBackgroundColor = .black
        view.navigationDelegate = self
        view.uiDelegate = self
        _webView = view
        return view
    }

    func load(videoID: String, startAt start: Double?, autoplay: Bool) {
        loadingFallbackTask?.cancel()
        currentVideoID = videoID
        reportedPlaying = false
        errorMessage = nil
        isReady = false
        isLoading = true
        pendingAutoplay = nil
        pendingSeek = nil
        state = .unstarted

        let safeStart = start.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        currentTime = safeStart
        duration = 0
        let startSeconds = Int(floor(safeStart))

        var components = URLComponents(string: "https://www.youtube.com/watch")!
        components.queryItems = [
            URLQueryItem(name: "v", value: videoID),
            URLQueryItem(name: "t", value: "\(startSeconds)s"),
            URLQueryItem(name: "hl", value: "en"),
        ]
        components.fragment = "bower_ap=\(autoplay ? 1 : 0)&bower_t=\(startSeconds)"

        loadingFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, self.currentVideoID == videoID else { return }
            self.isLoading = false
        }

        let view = ensureWebView()
        view.stopLoading()
        if let url = components.url {
            view.load(URLRequest(url: url))
        }
    }

    /// Reloads the current watch page so it picks up changed cookies.
    func reload() {
        guard let currentVideoID else { return }
        load(videoID: currentVideoID, startAt: currentTime, autoplay: false)
    }

    func play() {
        if isReady {
            call("window.ltWatchPlay && ltWatchPlay()")
        } else {
            pendingAutoplay = true
        }
    }

    func pause() {
        if isReady {
            call("window.ltWatchPause && ltWatchPause()")
        } else {
            pendingAutoplay = false
        }
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func seek(to seconds: Double) {
        let target = seconds.isFinite ? max(0, seconds) : 0
        if isReady {
            call("window.ltWatchSeek && ltWatchSeek(\(target))")
        } else {
            pendingSeek = target
            pendingAutoplay = true
        }
    }

    func restart() {
        reportedPlaying = false
        if isReady {
            call("window.ltWatchRestart && ltWatchRestart()")
        } else {
            pendingSeek = 0
            pendingAutoplay = true
        }
    }

    func stop() {
        loadingFallbackTask?.cancel()
        loadingFallbackTask = nil
        currentVideoID = nil
        reportedPlaying = false
        errorMessage = nil
        isReady = false
        isLoading = false
        pendingAutoplay = nil
        pendingSeek = nil
        state = .unstarted
        currentTime = 0
        duration = 0

        guard let _webView else { return }
        _webView.stopLoading()
        _webView.evaluateJavaScript("window.ltWatchStop && ltWatchStop()", completionHandler: nil)
        _webView.loadHTMLString("<!doctype html><html><body style='margin:0;background:#000'></body></html>", baseURL: nil)
    }

    private func call(_ script: String) {
        _webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    fileprivate func handle(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        guard let currentVideoID else { return }
        if let videoID = message["videoID"] as? String, !videoID.isEmpty, videoID != currentVideoID { return }

        switch type {
        case "ready":
            isReady = true
            isLoading = false
            loadingFallbackTask?.cancel()
            loadingFallbackTask = nil

            let queuedSeek = pendingSeek
            let queuedAutoplay = pendingAutoplay
            pendingSeek = nil
            pendingAutoplay = nil
            if let queuedSeek {
                let target = queuedSeek.isFinite ? max(0, queuedSeek) : 0
                call("window.ltWatchSeek && ltWatchSeek(\(target))")
                if queuedAutoplay == false {
                    call("window.ltWatchPause && ltWatchPause()")
                }
            } else if queuedAutoplay == true {
                call("window.ltWatchPlay && ltWatchPlay()")
            } else if queuedAutoplay == false {
                call("window.ltWatchPause && ltWatchPause()")
            }

        case "state":
            let value = message["state"] as? Int ?? -1
            let isAd = message["ad"] as? Bool ?? false
            state = YouTubePlayer.State(rawValue: value) ?? .unstarted
            if state == .playing {
                errorMessage = nil
                isLoading = false
                loadingFallbackTask?.cancel()
                loadingFallbackTask = nil
            }
            guard !isAd else { return }
            updateTime(message)
            if state == .playing {
                if !reportedPlaying {
                    reportedPlaying = true
                    onStartedPlaying?()
                }
            } else if state == .ended {
                onEnded?()
            }

        case "time":
            let isAd = message["ad"] as? Bool ?? false
            guard !isAd else { return }
            updateTime(message)
            onProgress?(currentTime, duration)

        case "errorScreen":
            isLoading = false
            loadingFallbackTask?.cancel()
            loadingFallbackTask = nil

        case "error":
            isLoading = false
            loadingFallbackTask?.cancel()
            loadingFallbackTask = nil
            let code = message["code"] as? Int ?? 0
            errorMessage = "Playback failed (error \(code))."

        default:
            break
        }
    }

    private func updateTime(_ message: [String: Any]) {
        if let time = message["time"] as? Double, time.isFinite { currentTime = max(0, time) }
        if let total = message["duration"] as? Double, total.isFinite, total > 0 { duration = total }
    }

    private static func isConsentHost(_ host: String) -> Bool {
        host == "consent.youtube.com" || host == "consent.google.com"
    }

    private func isAllowedMainFrameURL(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "about" { return true }
        guard let host = url.host?.lowercased() else { return false }
        if Self.isConsentHost(host) { return true }
        let isYouTubeWatchHost = host == "www.youtube.com" || host == "youtube.com" || host == "m.youtube.com"
        guard isYouTubeWatchHost, url.path == "/watch", let currentVideoID else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        return items?.first(where: { $0.name == "v" })?.value == currentVideoID
    }

    private static let bootstrapJS = #"""
    (function () {
      var host = location.hostname;
      if ((host !== 'www.youtube.com' && host !== 'youtube.com') || location.pathname !== '/watch') {
        return;
      }

      var expectedVideoID = '';
      try {
        expectedVideoID = new URLSearchParams(location.search).get('v') || '';
      } catch (e) {}

      var hashParams = null;
      try {
        hashParams = new URLSearchParams((location.hash || '').replace(/^#/, ''));
      } catch (e) {}
      var wantAutoplay = !hashParams || hashParams.get('bower_ap') !== '0';
      var targetStart = hashParams ? (parseFloat(hashParams.get('bower_t') || '0') || 0) : 0;

      var css = [
        'html, body { margin: 0 !important; padding: 0 !important; width: 100% !important; height: 100% !important; overflow: hidden !important; background: #000 !important; }',
        'body { visibility: hidden !important; pointer-events: none !important; }',
        '#movie_player { visibility: visible !important; pointer-events: auto !important; position: fixed !important; inset: 0 !important; top: 0 !important; left: 0 !important; width: 100vw !important; height: 100vh !important; max-width: none !important; max-height: none !important; min-width: 0 !important; min-height: 0 !important; margin: 0 !important; padding: 0 !important; border-radius: 0 !important; z-index: 2147483647 !important; background: #000 !important; }',
        'ytd-app, #content.ytd-app, ytd-page-manager, #page-manager, ytd-watch-flexy, #columns, #primary, #primary-inner, #full-bleed-container, #player-full-bleed-container, #player, #player-container-outer, #player-container-inner, #player-container, ytd-player, #ytd-player, #container.ytd-player { transform: none !important; filter: none !important; perspective: none !important; contain: none !important; will-change: auto !important; }',
        ':fullscreen #movie_player, :-webkit-full-screen #movie_player, #movie_player:fullscreen, #movie_player:-webkit-full-screen { position: fixed !important; inset: 0 !important; width: 100% !important; height: 100% !important; }',
        '#movie_player .html5-video-container { position: absolute !important; inset: 0 !important; width: 100% !important; height: 100% !important; }',
        '#movie_player video.html5-main-video { position: absolute !important; inset: 0 !important; width: 100% !important; height: 100% !important; left: 0 !important; top: 0 !important; object-fit: contain !important; }',
        '#movie_player .ytp-chrome-bottom { left: 12px !important; right: 12px !important; width: auto !important; }',
        '#error-screen:not([hidden]), yt-playability-error-supported-renderers { visibility: visible !important; pointer-events: auto !important; }',
        '#error-screen:not([hidden]) { position: fixed !important; inset: 0 !important; z-index: 2147483648 !important; background: #000 !important; display: flex !important; align-items: center !important; justify-content: center !important; }',
        'ytd-masthead, #masthead-container, #secondary, #secondary-inner, #related, #below, #comments, #panels, #chat-container, ytd-live-chat-frame, ytd-mini-guide-renderer, tp-yt-app-drawer, ytd-miniplayer, ytd-popup-container, ytd-mealbar-promo-renderer, tp-yt-paper-dialog, tp-yt-iron-overlay-backdrop, #movie_player .ytp-miniplayer-button, #movie_player .ytp-size-button, #movie_player .ytp-autonav-toggle-button-container, #movie_player .ytp-next-button, #movie_player .ytp-prev-button, #movie_player .ytp-endscreen-content, #movie_player .ytp-ce-element, #movie_player .ytp-videowall-still, #movie_player .ytp-autonav-endscreen-countdown-overlay, #movie_player .ytp-autonav-endscreen-upnext-container, #movie_player .ytp-suggestion-set, #movie_player .ytp-pause-overlay, #movie_player .ytp-cards-button, #movie_player .ytp-cards-teaser, #movie_player .ytp-fullscreen-grid, #movie_player .ytp-fullscreen-quick-actions { display: none !important; }'
      ].join('\n');

      function injectStyle() {
        if (document.getElementById('lt-watch-style')) return true;
        var target = document.head || document.documentElement;
        if (!target) return false;
        var style = document.createElement('style');
        style.id = 'lt-watch-style';
        style.textContent = css;
        target.appendChild(style);
        return true;
      }

      if (!injectStyle()) {
        var styleObserver = new MutationObserver(function () {
          if (injectStyle()) styleObserver.disconnect();
        });
        styleObserver.observe(document, { childList: true, subtree: true });
        document.addEventListener('DOMContentLoaded', function () {
          injectStyle();
          styleObserver.disconnect();
        }, { once: true });
      }

      function isAllowedHistoryURL(urlArg) {
        if (urlArg === undefined || urlArg === null || urlArg === '') return true;
        try {
          var u = new URL(String(urlArg), location.href);
          if (u.origin !== location.origin || u.pathname !== '/watch') return false;
          var v = u.searchParams.get('v') || '';
          return !expectedVideoID || v === expectedVideoID;
        } catch (e) {
          return false;
        }
      }

      var origPushState = history.pushState.bind(history);
      var origReplaceState = history.replaceState.bind(history);
      history.pushState = function (state, unused, url) {
        if (!isAllowedHistoryURL(url)) return;
        return origPushState(state, unused, url);
      };
      history.replaceState = function (state, unused, url) {
        if (!isAllowedHistoryURL(url)) return;
        return origReplaceState(state, unused, url);
      };
      window.addEventListener('yt-navigate-start', function (e) {
        var nextID = e && e.detail && e.detail.endpoint && e.detail.endpoint.watchEndpoint && e.detail.endpoint.watchEndpoint.videoId;
        if (nextID && expectedVideoID && nextID !== expectedVideoID) {
          e.preventDefault();
          if (e.stopImmediatePropagation) e.stopImmediatePropagation();
        }
      }, true);

      function post(m) {
        try {
          window.webkit.messageHandlers.ltWatch.postMessage(m);
        } catch (e) {}
      }

      function getPlayer() {
        return document.getElementById('movie_player');
      }

      function isAd(p) {
        return !!(p && p.classList && (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting')));
      }

      function snapshot(p, type, extra) {
        var m = { type: type, videoID: expectedVideoID, ad: isAd(p) };
        try { m.time = p.getCurrentTime(); m.duration = p.getDuration(); } catch (e) {}
        if (extra) {
          for (var k in extra) m[k] = extra[k];
        }
        return m;
      }

      function disableAutonav(p) {
        try {
          if (p && typeof p.setAutonav === 'function') p.setAutonav(false);
        } catch (e) {}
        try {
          var btn = p && p.querySelector ? p.querySelector('.ytp-autonav-toggle-button[aria-checked="true"]') : null;
          if (btn) btn.click();
        } catch (e) {}
      }

      var captionsPicked = false;
      function pickCaptions(p) {
        if (captionsPicked || !p || !p.getOption) return;
        try {
          var tracks = p.getOption('captions', 'tracklist');
          if (!tracks || !tracks.length) return;
          captionsPicked = true;
          var current = p.getOption('captions', 'track') || {};
          if (/^en/.test(current.languageCode || '')) return;
          var english = tracks.filter(function (t) { return /^en/.test(t.languageCode); })[0];
          p.setOption('captions', 'track', english ? { languageCode: english.languageCode } : {});
        } catch (e) {}
      }

      var cuedGuardActive = !wantAutoplay;
      var initialPauseDone = false;
      var sawPlayingOrAd = false;
      var weMutedForGuard = false;
      var initialSeekApplied = false;
      var lastState = null;
      var lastTimePost = 0;
      var findTimer = null;
      var pollTimer = null;
      var boundPlayer = null;
      var errorScreenReported = false;

      function muteVideoForGuard(p) {
        if (!cuedGuardActive || initialPauseDone || !p || !p.querySelector) return;
        var v = p.querySelector('video.html5-main-video');
        if (v && !v.muted) {
          v.muted = true;
          weMutedForGuard = true;
        }
      }

      function restoreMuteFromGuard(p) {
        if (!weMutedForGuard) return;
        weMutedForGuard = false;
        if (!p || !p.querySelector) return;
        var v = p.querySelector('video.html5-main-video');
        if (v) v.muted = false;
      }

      function cancelCuedGuard(p) {
        if (!cuedGuardActive) return;
        cuedGuardActive = false;
        initialPauseDone = true;
        restoreMuteFromGuard(p);
      }

      function syncPlayerSize() {
        var p = getPlayer();
        if (p && typeof p.setInternalSize === 'function') {
          try { p.setInternalSize(); } catch (e) {}
        }
      }

      function handleStateChange(p, raw) {
        var st = (raw && typeof raw === 'object' && 'data' in raw) ? raw.data : raw;
        if (typeof st !== 'number') return;
        var ad = isAd(p);

        if (cuedGuardActive && !initialPauseDone) {
          muteVideoForGuard(p);
          if (st === 1 || (ad && st !== 2)) {
            sawPlayingOrAd = true;
            try { if (p.pauseVideo) p.pauseVideo(); } catch (e) {}
            if (st === 1) return;
          } else if (st === 2 && sawPlayingOrAd) {
            cuedGuardActive = false;
            initialPauseDone = true;
            restoreMuteFromGuard(p);
          }
        }

        if (st === 1 && !ad) {
          if (!initialSeekApplied) {
            initialSeekApplied = true;
            if (targetStart > 1) {
              try {
                var cur = p.getCurrentTime ? p.getCurrentTime() : 0;
                if (Math.abs(cur - targetStart) > 3 && p.seekTo) {
                  p.seekTo(targetStart, true);
                }
              } catch (e) {}
            }
          }
          pickCaptions(p);
        }

        lastState = st;
        post(snapshot(p, 'state', { state: st, ad: ad }));
      }

      function attachPlayer(p) {
        if (boundPlayer === p) return;
        boundPlayer = p;
        if (findTimer) { clearInterval(findTimer); findTimer = null; }

        disableAutonav(p);
        if (cuedGuardActive) muteVideoForGuard(p);

        var onUserInteract = function (e) {
          if (!e || e.isTrusted !== false) cancelCuedGuard(p);
        };
        p.addEventListener('pointerdown', onUserInteract, true);
        document.addEventListener('keydown', onUserInteract, true);

        p.addEventListener('onStateChange', function (e) { handleStateChange(p, e); });
        p.addEventListener('onApiChange', function () { pickCaptions(p); });
        p.addEventListener('onError', function (e) {
          var code = (e && typeof e === 'object' && 'data' in e) ? e.data : e;
          post(snapshot(p, 'error', { code: typeof code === 'number' ? code : 0 }));
        });

        if (typeof ResizeObserver !== 'undefined' && document.documentElement) {
          new ResizeObserver(function () {
            requestAnimationFrame(syncPlayerSize);
          }).observe(document.documentElement);
        }
        document.addEventListener('fullscreenchange', function () { requestAnimationFrame(syncPlayerSize); });
        document.addEventListener('webkitfullscreenchange', function () { requestAnimationFrame(syncPlayerSize); });
        requestAnimationFrame(syncPlayerSize);

        post({ type: 'ready', videoID: expectedVideoID });

        var currentState = p.getPlayerState();
        if (typeof currentState === 'number' && currentState !== -1) {
          handleStateChange(p, currentState);
        }

        pollTimer = setInterval(function () {
          var active = getPlayer();
          if (!active || typeof active.getPlayerState !== 'function') return;
          var ad = isAd(active);
          if (!ad) {
            var actualID = '';
            try { actualID = (active.getVideoData() && active.getVideoData().video_id) || ''; } catch (e) {}
            if (actualID && expectedVideoID && actualID !== expectedVideoID) {
              try { if (active.pauseVideo) active.pauseVideo(); } catch (e) {}
              return;
            }
          }
          disableAutonav(active);
          if (cuedGuardActive && !initialPauseDone) muteVideoForGuard(active);
          var st = active.getPlayerState();
          if (st !== lastState) {
            handleStateChange(active, st);
          }
          if (st === 1 && !ad) {
            var now = Date.now();
            if (now - lastTimePost >= 950) {
              lastTimePost = now;
              post(snapshot(active, 'time', { ad: false }));
            }
          }
        }, 500);
      }

      function scanForPlayerOrError() {
        var p = getPlayer();
        if (p && typeof p.getPlayerState === 'function') {
          attachPlayer(p);
          return;
        }
        if (!errorScreenReported) {
          var err = document.getElementById('error-screen');
          if (err && !err.hidden && err.offsetHeight > 0 && (err.textContent || '').trim().length > 0) {
            errorScreenReported = true;
            post({ type: 'errorScreen', videoID: expectedVideoID });
          }
        }
      }

      window.ltWatchPlay = function () {
        wantAutoplay = true;
        var p = getPlayer();
        if (!p) return;
        cancelCuedGuard(p);
        if (p.playVideo) p.playVideo();
      };
      window.ltWatchPause = function () {
        wantAutoplay = false;
        var p = getPlayer();
        if (!p) return;
        if (p.pauseVideo) p.pauseVideo();
      };
      window.ltWatchSeek = function (seconds) {
        wantAutoplay = true;
        targetStart = seconds;
        initialSeekApplied = true;
        var p = getPlayer();
        if (!p) return;
        cancelCuedGuard(p);
        if (p.seekTo) p.seekTo(seconds, true);
        if (p.playVideo) p.playVideo();
      };
      window.ltWatchRestart = function () {
        wantAutoplay = true;
        targetStart = 0;
        initialSeekApplied = true;
        var p = getPlayer();
        if (!p) return;
        cancelCuedGuard(p);
        if (p.seekTo) p.seekTo(0, true);
        if (p.playVideo) p.playVideo();
      };
      window.ltWatchStop = function () {
        if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
        if (findTimer) { clearInterval(findTimer); findTimer = null; }
        var p = getPlayer();
        if (p) {
          restoreMuteFromGuard(p);
          if (p.stopVideo) p.stopVideo();
          else if (p.pauseVideo) p.pauseVideo();
        }
      };

      findTimer = setInterval(scanForPlayerOrError, 150);
      if (document.readyState !== 'loading') {
        scanForPlayerOrError();
      } else {
        document.addEventListener('DOMContentLoaded', scanForPlayerOrError, { once: true });
      }
    })();
    """#
}

extension YouTubeWatchPlayer: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if navigationAction.targetFrame?.isMainFrame == false {
            return .allow
        }
        guard let url = navigationAction.request.url else {
            return .cancel
        }
        if navigationAction.navigationType == .linkActivated {
            if let currentHost = webView.url?.host?.lowercased(),
               Self.isConsentHost(currentHost),
               isAllowedMainFrameURL(url) {
                return .allow
            }
            NSWorkspace.shared.open(url)
            return .cancel
        }
        return isAllowedMainFrameURL(url) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let host = webView.url?.host?.lowercased(), Self.isConsentHost(host) {
            isLoading = false
            loadingFallbackTask?.cancel()
            loadingFallbackTask = nil
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reload()
    }

    private func handleLoadFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        loadingFallbackTask?.cancel()
        loadingFallbackTask = nil
        isLoading = false
        errorMessage = error.localizedDescription
    }
}

/// WKUserContentController retains its handlers; this breaks the cycle.
private final class WeakWatchMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: YouTubeWatchPlayer?
    init(_ target: YouTubeWatchPlayer) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handle(message.body)
    }
}
