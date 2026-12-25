import Foundation
import VectorCore

/// music_play {query}: a song, artist, album or playlist. Apple Music (AppleScript, offline) or the Spotify web player in
/// Google Chrome (online; no Spotify desktop app is assumed). Spotify is driven by navigation to open.spotify.com plus
/// clicks on play buttons and the play/pause control only; nothing else is ever clicked.
/// A query that says "playlist" plays a playlist by name (library first, then search). Anything else: Apple Music
/// library songs first (only when Spotify is not named and a song matches), else Spotify's top search result.
public final class MusicActions: ActionExecutor {
    public enum Provider: String, Sendable { case appleMusic, spotifyWeb, auto }

    /// .auto: Apple Music when a local playlist matches, else Spotify; a name ending in "on spotify" forces Spotify.
    public var provider: Provider
    package var script = ScriptRunner(timeout: 20)

    public init(provider: Provider = .auto) { self.provider = provider }

    public func canExecute(_ action: Action) -> Bool {
        if case .musicPlayPlaylist = action { return true }
        return false
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let clock = Clock()
        guard case .musicPlayPlaylist(let raw) = action else { return clock.result(action, ok: false, "not a music action") }
        let (name, forced) = Self.parseRequest(raw)
        let isPlaylist = raw.range(of: #"(?i)\bplaylists?\b"#, options: .regularExpression) != nil
        do {
            let p = forced ?? provider
            if p != .appleMusic, Self.isLikedSongs(name) { return try playLikedSongs(action, clock) }
            if !isPlaylist {
                if p != .spotifyWeb, let r = try playAppleMusicSong(action, name, clock) { return r }
                if p == .appleMusic { return clock.result(action, ok: false, "Apple Music: nothing in the library matches \"\(name)\".",
                                                          spoken: "I can't find \(name) in your music library.") }
                return try playSpotifyTop(action, name, clock)
            }
            switch p {
            case .appleMusic: return try playAppleMusic(action, name, clock)
            case .spotifyWeb: return try playSpotify(action, name, clock)
            case .auto:
                let lists = (try? appleMusicPlaylists()) ?? []
                switch NameMatch.resolve(name, in: lists) {
                case .match: return try playAppleMusic(action, name, clock)
                case .ambiguous(let c):
                    return clock.result(action, ok: false, NameMatch.explain(.ambiguous(c), query: name, kind: "Apple Music playlist"))
                case .none: return try playSpotify(action, name, clock)
                }
            }
        } catch {
            return clock.result(action, ok: false, "Music: \(error)")
        }
    }

    /// Strips "playlist", "my", quotes and a trailing "on spotify"/"in apple music"; returns a forced provider if named.
    public static func parseRequest(_ s: String) -> (String, Provider?) {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var forced: Provider?
        let lower = t.lowercased()
        for (suffix, p) in [(" on spotify", Provider.spotifyWeb), (" from spotify", .spotifyWeb), (" in spotify", .spotifyWeb),
                            (" on apple music", .appleMusic), (" in apple music", .appleMusic), (" in music", .appleMusic),
                            (" from apple music", .appleMusic)] where lower.hasSuffix(suffix) {
            t = String(t.dropLast(suffix.count)); forced = p; break
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ "))
        let words = t.split(separator: " ").map(String.init)
        var w = words
        if w.first?.lowercased() == "my" { w.removeFirst() }
        if w.first?.lowercased() == "the" { w.removeFirst() }
        if w.count > 1, w.last?.lowercased() == "playlist" { w.removeLast() }
        return (w.joined(separator: " "), forced)
    }

    // MARK: Apple Music

    public func appleMusicPlaylists() throws -> [String] {
        let out = try script.run("""
        tell application "Music"
            set AppleScript's text item delimiters to (ASCII character 30)
            set r to (name of every user playlist) as text
            set AppleScript's text item delimiters to ""
            return r
        end tell
        """)
        return out.components(separatedBy: ScriptRunner.recordSep).filter { !$0.isEmpty }
    }

    public struct PlayerState: Equatable, Sendable {
        public var volume: Int
        public var state: String       // playing, paused, stopped
        public var trackID: String?    // persistent ID of the current track
        public var position: Double?
    }

    public func appleMusicState() throws -> PlayerState {
        let out = try script.run("""
        tell application "Music"
            set v to sound volume
            set s to player state as text
            set tid to ""
            set pos to ""
            try
                set tid to persistent ID of current track
                set pos to player position as text
            end try
            return (v as text) & (ASCII character 31) & s & (ASCII character 31) & tid & (ASCII character 31) & pos
        end tell
        """)
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        return PlayerState(volume: Int(f[0]) ?? 100, state: f.count > 1 ? f[1] : "stopped",
                           trackID: f.count > 2 && !f[2].isEmpty ? f[2] : nil,
                           position: f.count > 3 ? Double(f[3].replacingOccurrences(of: ",", with: ".")) : nil)
    }

    public func setAppleMusicVolume(_ v: Int) throws {
        try script.run("on run argv\ntell application \"Music\" to set sound volume to (item 1 of argv as integer)\nend run",
                       args: [String(max(0, min(100, v)))])
    }

    /// Put the player back as it was: playing/paused/stopped on the same track and position, then the volume.
    /// The volume is set in its own call, so it is restored even when the replay step fails.
    public func restoreAppleMusic(_ s: PlayerState) throws {
        var replayError: Error?
        do {
            try script.run("""
            on run argv
                tell application "Music"
                    set wantState to item 1 of argv
                    set tid to item 2 of argv
                    if wantState is "stopped" or tid is "" then
                        stop
                    else
                        try
                            play (first track of library playlist 1 whose persistent ID is tid)
                            set player position to (item 3 of argv as real)
                        end try
                        if wantState is "paused" then pause
                    end if
                end tell
            end run
            """, args: [s.state, s.trackID ?? "", String(s.position ?? 0)])
        } catch { replayError = error }
        var volumeError: Error?
        for _ in 0..<3 {
            do {
                try setAppleMusicVolume(s.volume)
                if try appleMusicState().volume == s.volume { volumeError = nil; break }
            } catch { volumeError = error }
            Thread.sleep(forTimeInterval: 0.3)
        }
        if let e = volumeError ?? replayError { throw e }
    }

    func playAppleMusic(_ a: Action, _ name: String, _ clock: Clock) throws -> ActionResult {
        let lists = try appleMusicPlaylists()
        let res = NameMatch.resolve(name, in: lists)
        guard case .match(let match) = res else {
            var msg = NameMatch.explain(res, query: name, kind: "Apple Music playlist")
            if case .none(let c) = res, c.isEmpty { msg += " Have: \(lists.prefix(8).joined(separator: ", "))." }
            return clock.result(a, ok: false, msg)
        }
        let out = try script.run("""
        on run argv
            tell application "Music"
                play user playlist (item 1 of argv)
                repeat 20 times
                    if player state is playing then exit repeat
                    delay 0.1
                end repeat
                set t to ""
                try
                    set t to name of current track
                end try
                return (player state as text) & (ASCII character 31) & t
            end tell
        end run
        """, args: [match])
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        let playing = f.first == "playing"
        let track = f.count > 1 ? f[1] : ""
        return clock.result(a, ok: playing,
                            playing ? "Apple Music: playing playlist \"\(match)\" (track \"\(track)\")."
                                    : "Apple Music: asked to play \"\(match)\" but the player is \(f.first ?? "?").",
                            spoken: playing ? "Playing \(match)." : nil)
    }

    /// Play the first library song matching every word of the query ("Loser by Tame Impala" -> "Loser Tame Impala").
    /// nil = no library song matches (try Spotify).
    func playAppleMusicSong(_ a: Action, _ query: String, _ clock: Clock) throws -> ActionResult? {
        let q = query.replacingOccurrences(of: #"(?i)\s+by\s+"#, with: " ", options: .regularExpression)
        let out = try script.run("""
        on run argv
            tell application "Music"
                set hits to search library playlist 1 for (item 1 of argv) only songs
                if (count of hits) is 0 then return ""
                play item 1 of hits
                repeat 20 times
                    if player state is playing then exit repeat
                    delay 0.1
                end repeat
                return (player state as text) & (ASCII character 31) & (name of current track) & " by " & (artist of current track)
            end tell
        end run
        """, args: [q])
        guard !out.isEmpty else { return nil }
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        let playing = f.first == "playing", track = f.count > 1 ? f[1] : query
        return clock.result(a, ok: playing, playing ? "Apple Music: playing \(track) from the library."
                                                    : "Apple Music: asked to play \(track) but the player is \(f.first ?? "?").",
                            spoken: playing ? "Playing \(track)." : nil)
    }

    // MARK: Spotify web (Chrome)

    /// Spotify controls that may be clicked: play buttons and the play/pause control. Anything else is refused.
    public static let spotifyClickable: Set<String> = ["play-button", "control-button-playpause"]
    public static func spotifyMayClick(testID: String) -> Bool { spotifyClickable.contains(testID) }

    /// Only open.spotify.com, only https.
    public static func spotifyMayNavigate(_ url: String) -> Bool {
        guard let u = URL(string: url), u.scheme == "https", u.host == "open.spotify.com" else { return false }
        return true
    }

    /// Search page; `tab` "playlists" limits it to playlists.
    public static func spotifySearchURL(_ name: String, tab: String? = nil) -> String {
        var allowed = CharacterSet.urlPathAllowed; allowed.remove(charactersIn: "/?#'")
        return "https://open.spotify.com/search/\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)" + (tab.map { "/\($0)" } ?? "")
    }

    /// JavaScript that clicks `[data-testid=<id>]` (optionally inside `scope`). Refuses ids outside the allow-list.
    public static func spotifyClickJS(testID: String, scope: String? = nil) throws -> String {
        guard spotifyMayClick(testID: testID) else { throw VectorError.blocked("Spotify: clicking \(testID) is not allowed") }
        let sel = (scope.map { "[data-testid=\($0)] " } ?? "") + "[data-testid=\(testID)]"
        return "(function(){var b=document.querySelector('\(sel)'); if(!b) return 'missing'; b.click(); return 'clicked';})()"
    }

    func chromeJS(_ js: String, tabIndex: Int, windowID: Int) throws -> String {
        try script.run("""
        on run argv
            tell application "Google Chrome"
                set w to (first window whose id is (item 2 of argv as integer))
                return execute (tab (item 3 of argv as integer) of w) javascript (item 1 of argv)
            end tell
        end run
        """, args: [js, String(windowID), String(tabIndex)])
    }

    /// Find an open.spotify.com tab or open one. Returns (window id, tab index).
    func spotifyTab(navigateTo url: String) throws -> (Int, Int) {
        guard Self.spotifyMayNavigate(url) else { throw VectorError.blocked("Spotify: navigation to \(url) refused") }
        let out = try script.run("""
        on run argv
            tell application "Google Chrome"
                if (count of windows) is 0 then make new window
                repeat with w in windows
                    set i to 0
                    repeat with t in tabs of w
                        set i to i + 1
                        if URL of t starts with "https://open.spotify.com" then
                            set URL of t to (item 1 of argv)
                            set active tab index of w to i
                            return ((id of w) as text) & (ASCII character 31) & (i as text)
                        end if
                    end repeat
                end repeat
                set w to front window
                make new tab at end of tabs of w with properties {URL:(item 1 of argv)}
                return ((id of w) as text) & (ASCII character 31) & ((count of tabs of w) as text)
            end tell
        end run
        """, args: [url])
        let f = out.components(separatedBy: ScriptRunner.fieldSep)
        guard f.count == 2, let w = Int(f[0]), let t = Int(f[1]) else { throw VectorError.other("Chrome tab: \(out)") }
        return (w, t)
    }

    func waitJS(_ js: String, w: Int, t: Int, timeout: TimeInterval, until ok: (String) -> Bool) throws -> String {
        let end = Date().addingTimeInterval(timeout)
        var last = ""
        repeat {
            last = (try? chromeJS(js, tabIndex: t, windowID: w)) ?? ""
            if ok(last) { return last }
            Thread.sleep(forTimeInterval: 0.4)
        } while Date() < end
        return last
    }

    /// Pure: choose the playlist from library rows and search cards (title, url). Library first, then search.
    /// Only an exact or whole-word title counts; otherwise a failure naming the candidates (never "first result").
    public static func choosePlaylist(_ name: String, library: [(String, String)], search: [(String, String)])
        -> Result<(String, String), PlaylistChoiceError> {
        var closest: [String] = []
        for set in [library, search] {
            switch NameMatch.resolve(name, in: set.map(\.0)) {
            case .match(let t):
                if let hit = set.first(where: { $0.0 == t }) { return .success(hit) }
            case .ambiguous(let c):
                return .failure(PlaylistChoiceError(message: NameMatch.explain(.ambiguous(c), query: name, kind: "Spotify playlist")))
            case .none(let c): closest += c
            }
        }
        return .failure(PlaylistChoiceError(message: NameMatch.explain(.none(closest: Array(closest.prefix(6))), query: name,
                                                                       kind: "Spotify playlist")))
    }
    public struct PlaylistChoiceError: Error, Equatable { public var message: String }

    static let spotifyStateJS = """
    (function(){
      var q=function(s){return document.querySelector(s)};
      var loggedOut=!!q('[data-testid=login-button]') && !q('[data-testid=user-widget-link]');
      var lib=Array.from(document.querySelectorAll('[aria-labelledby^="listrow-title-spotify:playlist:"]')).map(function(e){
        var id=e.getAttribute('aria-labelledby').split(' ')[0]; var el=document.getElementById(id);
        return el ? [el.innerText, 'https://open.spotify.com/playlist/'+id.split(':').pop()] : null}).filter(Boolean);
      var cards=Array.from(document.querySelectorAll('[data-testid^=search-category-card-]')).map(function(c){
        var a=c.querySelector('a[href*="/playlist/"]'); return a ? [c.innerText.split('\\n')[0], a.href] : null}).filter(Boolean);
      return JSON.stringify({ready: document.readyState, loggedOut: loggedOut, user: !!q('[data-testid=user-widget-link]'), lib: lib, cards: cards});
    })()
    """

    struct SpotifyPage: Decodable { var ready: String; var loggedOut: Bool; var user: Bool; var lib: [[String]]; var cards: [[String]] }

    func playSpotify(_ a: Action, _ name: String, _ clock: Clock) throws -> ActionResult {
        let searchURL = Self.spotifySearchURL(name, tab: "playlists")
        let (w, t) = try spotifyTab(navigateTo: searchURL)
        let raw = try waitJS(Self.spotifyStateJS, w: w, t: t, timeout: 12) { s in
            guard let p = try? JSONDecoder().decode(SpotifyPage.self, from: Data(s.utf8)) else { return false }
            return p.loggedOut || (p.user && !p.cards.isEmpty)
        }
        guard let page = try? JSONDecoder().decode(SpotifyPage.self, from: Data(raw.utf8)) else {
            return clock.result(a, ok: false, "Spotify web player did not load in Chrome.")
        }
        if page.loggedOut || !page.user { return Self.loginWall(a, clock) }
        let pairs: ([[String]]) -> [(String, String)] = { $0.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil } }
        let title: String, url: String
        switch Self.choosePlaylist(name, library: pairs(page.lib), search: pairs(page.cards)) {
        case .success(let hit): (title, url) = hit
        case .failure(let e): return clock.result(a, ok: false, "Spotify: " + e.message)
        }
        guard Self.spotifyMayNavigate(url) else {
            return clock.result(a, ok: false, "Spotify: refused to open \(url) (only https://open.spotify.com).")
        }
        _ = try spotifyTab(navigateTo: url)
        guard try clickPlayAndConfirm(scope: "action-bar-row", w: w, t: t, timeout: 10) else {
            return clock.result(a, ok: false, "Spotify: clicked play on \"\(title)\" but it is not playing.")
        }
        return clock.result(a, ok: true, "Spotify (Chrome): playing playlist \"\(title)\".",
                            spoken: "Playing \(title) on Spotify.", artifact: url)
    }

    static func loginWall(_ a: Action, _ clock: Clock) -> ActionResult {
        clock.result(a, ok: false, "Spotify: not logged in to open.spotify.com in Chrome.",
                     spoken: "Spotify isn't logged in on Chrome. Log in there once, then ask me again.")
    }

    /// Click the play button inside `scope`, then require the play/pause control to show "Pause" and hold it (it flips back
    /// when playback does not start); click play (only play) once more if it fell back.
    func clickPlayAndConfirm(scope: String, w: Int, t: Int, timeout: TimeInterval) throws -> Bool {
        let click = try Self.spotifyClickJS(testID: "play-button", scope: scope)
        guard try waitJS(click, w: w, t: t, timeout: timeout, until: { $0 == "clicked" }) == "clicked" else { return false }
        return try confirmPlaying(w: w, t: t, again: click)
    }

    /// The play/pause control shows "Pause" and holds it (it flips back when playback does not start); `again` (a
    /// play click) is run once more if it fell back.
    func confirmPlaying(w: Int, t: Int, again: String? = nil) throws -> Bool {
        let labelJS = "document.querySelector('[data-testid=control-button-playpause]').getAttribute('aria-label')"
        for attempt in 0..<2 {
            if attempt > 0, let again { _ = try? waitJS(again, w: w, t: t, timeout: 5) { $0 == "clicked" } }
            guard try waitJS(labelJS, w: w, t: t, timeout: 6, until: { $0 == "Pause" }) == "Pause" else { continue }
            Thread.sleep(forTimeInterval: 1.5)
            if (try? waitJS(labelJS, w: w, t: t, timeout: 1) { $0 == "Pause" }) == "Pause" { return true }
        }
        return false
    }

    /// Result rows of the search page: the grid Spotify serves now (Dec 2026: rows with a title, a subtitle and a play
    /// button; the first row is the top result) and the older tracklist rows. `song` = the first row that links a track.
    static let spotifyRowsJS = """
      var rows=Array.from(document.querySelectorAll('main [role=grid] [role=row], main [data-testid=tracklist-row]'));
      var song=rows.find(function(r){return r.querySelector('a[href*="/track/"]')});
      var playIn=function(r){return r && Array.from(r.querySelectorAll('button')).find(function(b){return /^Play( |$)/.test(b.getAttribute('aria-label')||'')})};
    """

    /// The search page for `url` once it has loaded: "login", "none" (Spotify says nothing was found), "song:" + JSON
    /// {title, artists} of the first song row, "top:" + text of the top result when no row is a song, else "loading"
    /// (also while the previous page, e.g. Liked Songs with its own rows, is still showing).
    static func spotifySearchJS(_ url: String) -> String {
    """
    (function(){
      var q=function(s){return document.querySelector(s)};
      if (decodeURIComponent(location.pathname) !== decodeURIComponent(new URL('\(url)').pathname)) return 'loading';
      if (q('[data-testid=login-button]') && !q('[data-testid=user-widget-link]')) return 'login';
      if (!q('[data-testid=user-widget-link]')) return 'loading';
      \(spotifyRowsJS)
      if (song && playIn(song)) {
        var t=song.querySelector('a[href*="/track/"]'); var as=Array.from(song.querySelectorAll('a[href*="/artist/"]'));
        return 'song:' + JSON.stringify({title: t ? t.innerText : '', artists: as.map(function(a){return a.innerText})});
      }
      if (rows.length && playIn(rows[0])) return 'top:' + rows[0].innerText.split('\\n').filter(Boolean).slice(0,3).join(' | ');
      var c=q('[data-testid=top-result-card]');
      if (c && c.querySelector('[data-testid=play-button]')) return 'top:' + c.innerText.split('\\n').slice(0,3).join(' | ');
      var m=q('main'); if (m && /No results found|Couldn.t find/i.test(m.innerText)) return 'none';
      return 'loading';
    })()
    """
    }

    /// Clicks the play button (its label is "Play" or "Play <title>") of the first song row, or with `song` false of
    /// the first row (the top result). Nothing else is clicked.
    static func spotifyPlayRowJS(song: Bool) -> String {
        """
        (function(){
          \(spotifyRowsJS)
          var b=playIn(\(song ? "song" : "rows[0]")); if(!b) return 'missing'; b.click(); return 'clicked';
        })()
        """
    }

    struct SongRow: Decodable { var title: String; var artists: [String] }

    /// "Mexico by Karan Aujla" -> ("Mexico", "Karan Aujla"); no "by": (whole, nil). The last " by " splits.
    public static func titleAndArtist(_ s: String) -> (title: String, artist: String?) {
        guard let r = s.range(of: " by ", options: [.caseInsensitive, .backwards]) else { return (s, nil) }
        let t = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces), a = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return t.isEmpty || a.isEmpty ? (s, nil) : (t, a)
    }

    static func norm(_ x: String) -> String { x.lowercased().filter { $0.isLetter || $0.isNumber } }
    static func sameArtist(_ asked: String, _ artists: [String]) -> Bool {
        let a = norm(asked)
        return !a.isEmpty && artists.map(norm).contains { !$0.isEmpty && ($0.contains(a) || a.contains($0)) }
    }
    static func sameTitle(_ asked: String, _ found: String) -> Bool {
        let a = norm(asked), f = norm(found)
        return !a.isEmpty && !f.isEmpty && (f.contains(a) || a.contains(f))
    }

    /// A song by name: search open.spotify.com for the title (and artist, if said) and play the first song found.
    /// Nothing for title + artist (a misheard artist): the title alone. A different artist than asked is still
    /// played, and the reply says what. No song rows at all (an artist or album name): the top result is played.
    func playSpotifyTop(_ a: Action, _ query: String, _ clock: Clock) throws -> ActionResult {
        let (title, artist) = Self.titleAndArtist(query)
        var searches = [artist.map { "\(title) \($0)" } ?? title]
        if artist != nil { searches.append(title) }
        var w = 0, t = 0, url = "", page = ""
        for q in searches {
            url = Self.spotifySearchURL(q)
            (w, t) = try spotifyTab(navigateTo: url)
            page = try waitJS(Self.spotifySearchJS(url), w: w, t: t, timeout: 12) { $0 == "login" || $0 == "none" || $0.hasPrefix("song:") || $0.hasPrefix("top:") }
            if page == "login" { return Self.loginWall(a, clock) }
            // Spotify always lists something; a first song with another title means the artist matched nothing.
            if q != searches.last, page.hasPrefix("song:"),
               let row = try? JSONDecoder().decode(SongRow.self, from: Data(page.dropFirst(5).utf8)), !Self.sameTitle(title, row.title) { continue }
            if page.hasPrefix("song:") || page.hasPrefix("top:") { break }
        }
        let nowJS = "(function(){var e=document.querySelector('[data-testid^=now-playing-widget]'); return e ? (e.getAttribute('aria-label')||'') : ''})()"
        if page.hasPrefix("song:"), let row = try? JSONDecoder().decode(SongRow.self, from: Data(page.dropFirst(5).utf8)) {
            let found = row.artists.isEmpty ? row.title : "\(row.title) by \(row.artists.joined(separator: ", "))"
            guard try waitJS(Self.spotifyPlayRowJS(song: true), w: w, t: t, timeout: 4, until: { $0 == "clicked" }) == "clicked",
                  try confirmPlaying(w: w, t: t) else {
                return clock.result(a, ok: false, "Spotify: clicked play on \(found) but it is not playing.",
                                    spoken: "I found \(found) on Spotify, but it didn't start playing.")
            }
            if let artist, !Self.sameArtist(artist, row.artists) {
                return clock.result(a, ok: true, "Spotify (Chrome): playing \(found) (no song by \(artist) found for \"\(title)\").",
                                    spoken: "I couldn't find \(title) by \(artist), so I'm playing the top result: \(found).", artifact: url)
            }
            return clock.result(a, ok: true, "Spotify (Chrome): playing \(found).", spoken: "Playing \(found) on Spotify.", artifact: url)
        }
        guard page.hasPrefix("top:") else {
            return clock.result(a, ok: false, "Spotify: no results for \"\(query)\" (page: \(page)).", spoken: "Spotify found nothing for \(query).")
        }
        let top = String(page.dropFirst(4))
        let clicked = try waitJS(Self.spotifyPlayRowJS(song: false), w: w, t: t, timeout: 2, until: { $0 == "clicked" }) == "clicked"
        guard clicked ? try confirmPlaying(w: w, t: t) : try clickPlayAndConfirm(scope: "top-result-card", w: w, t: t, timeout: 6) else {
            return clock.result(a, ok: false, "Spotify: clicked play on the top result (\(top)) but it is not playing.")
        }
        let now = ((try? chromeJS(nowJS, tabIndex: t, windowID: w)) ?? "").replacingOccurrences(of: "Now playing: ", with: "")
        let what = now.isEmpty ? (top.components(separatedBy: " | ").first ?? query) : now
        return clock.result(a, ok: true, "Spotify (Chrome): playing \(what) (top result for \"\(query)\": \(top)).",
                            spoken: "Playing \(what) on Spotify.", artifact: url)
    }

    static let likedSongsURL = "https://open.spotify.com/collection/tracks"
    public static func isLikedSongs(_ name: String) -> Bool {
        ["liked songs", "liked song", "liked", "liked tracks", "likes", "favourite songs", "favorite songs"]
            .contains(name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Liked Songs: open the collection page and press its play button.
    func playLikedSongs(_ a: Action, _ clock: Clock) throws -> ActionResult {
        let (w, t) = try spotifyTab(navigateTo: Self.likedSongsURL)
        let ready = "(function(){var q=function(s){return document.querySelector(s)};"
            + "if (q('[data-testid=login-button]') && !q('[data-testid=user-widget-link]')) return 'login';"
            + "return q('[data-testid=action-bar-row] [data-testid=play-button]') ? 'ready' : 'loading'})()"
        let page = try waitJS(ready, w: w, t: t, timeout: 12) { $0 == "login" || $0 == "ready" }
        if page == "login" { return Self.loginWall(a, clock) }
        guard page == "ready", try clickPlayAndConfirm(scope: "action-bar-row", w: w, t: t, timeout: 6) else {
            return clock.result(a, ok: false, "Spotify: Liked Songs did not start playing (page: \(page)).",
                                spoken: "I opened your Liked Songs on Spotify, but they didn't start playing.")
        }
        return clock.result(a, ok: true, "Spotify (Chrome): playing Liked Songs.", spoken: "Playing your Liked Songs on Spotify.",
                            artifact: Self.likedSongsURL)
    }

    /// Pause Spotify in Chrome if it is playing (clicks only the play/pause control). Used by tests.
    public func pauseSpotifyIfPlaying() throws {
        let out = try script.run("""
        tell application "Google Chrome"
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t starts with "https://open.spotify.com" then
                        return execute t javascript "(function(){var b=document.querySelector('[data-testid=control-button-playpause]'); if(b && b.getAttribute('aria-label')=='Pause'){b.click(); return 'paused'} return 'idle'})()"
                    end if
                end repeat
            end repeat
            return "none"
        end tell
        """)
        _ = out
    }

    public func spotifyIsPlaying() -> Bool {
        let out = try? script.run("""
        tell application "Google Chrome"
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t starts with "https://open.spotify.com" then
                        return execute t javascript "(function(){var b=document.querySelector('[data-testid=control-button-playpause]'); return b ? b.getAttribute('aria-label') : 'none'})()"
                    end if
                end repeat
            end repeat
            return "none"
        end tell
        """)
        return out == "Pause"
    }
}
