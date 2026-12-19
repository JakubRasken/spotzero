import AppKit
import Foundation
import ImageIO
import QuartzCore
import ServiceManagement

// MARK: - Models & Settings

enum DisplayMode: String, CaseIterable {
    case singleLine = "single"
    case compactTwoLine = "compact"
}

final class AppSettings {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard

    var displayMode: DisplayMode {
        get { DisplayMode(rawValue: defaults.string(forKey: "displayMode") ?? "") ?? .compactTwoLine }
        set { defaults.set(newValue.rawValue, forKey: "displayMode"); notifyChange() }
    }

    var showArtist: Bool {
        get { defaults.object(forKey: "showArtist") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showArtist"); notifyChange() }
    }

    var showTitle: Bool {
        get { defaults.object(forKey: "showTitle") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showTitle"); notifyChange() }
    }

    var showPlayStateIcon: Bool {
        get { defaults.object(forKey: "showPlayStateIcon") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "showPlayStateIcon"); notifyChange() }
    }

    var hideTextWhenPaused: Bool {
        get { defaults.object(forKey: "hideTextWhenPaused") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "hideTextWhenPaused"); notifyChange() }
    }

    var maxWidth: CGFloat {
        get {
            let val = defaults.double(forKey: "maxWidth")
            return val > 0 ? CGFloat(val) : 210
        }
        set { defaults.set(Double(newValue), forKey: "maxWidth"); notifyChange() }
    }

    var launchAtLogin: Bool {
        get {
            if #available(macOS 13.0, *) {
                return SMAppService.mainApp.status == .enabled
            }
            return false
        }
        set {
            if #available(macOS 13.0, *) {
                do {
                    if newValue {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    NSLog("SpotMenuLite: LaunchAtLogin update failed: \(error.localizedDescription)")
                }
            }
        }
    }

    static let changedNotification = Notification.Name("SpotMenuLiteSettingsChanged")

    private func notifyChange() {
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }
}

enum PlayerSource: String {
    case spotify = "Spotify"
    case appleMusic = "Music"
}

struct TrackState: Equatable {
    var source: PlayerSource = .spotify
    var isRunning: Bool = false
    var isPlaying: Bool = false
    var title: String = ""
    var artist: String = ""
    var album: String = ""
    var trackID: String = ""
    var duration: Double = 0
    var basePosition: Double = 0
    var positionTimestamp: Date = Date()

    var hasTrack: Bool {
        isRunning && (!title.isEmpty || !artist.isEmpty)
    }

    func currentPosition(at now: Date = Date()) -> Double {
        guard duration > 0 else { return 0 }
        if isPlaying {
            let elapsed = now.timeIntervalSince(positionTimestamp)
            return min(duration, max(0, basePosition + elapsed))
        }
        return min(duration, max(0, basePosition))
    }
}

// MARK: - Event-Driven Playback Monitor (Zero Polling!)

final class PlaybackMonitor {
    static let shared = PlaybackMonitor()
    static let spotifyBundleID = "com.spotify.client"
    static let musicBundleID = "com.apple.Music"

    private(set) var state = TrackState()
    var onStateChange: ((TrackState) -> Void)?

    private let scriptQueue = DispatchQueue(label: "com.local.spotmenulite.script", qos: .userInitiated)
    private let artworkQueue = DispatchQueue(label: "com.local.spotmenulite.artwork", qos: .userInitiated)
    private let artworkCache = NSCache<NSString, NSImage>()
    private var artworkCallbacks: [String: [(NSImage?) -> Void]] = [:]
    private lazy var artworkDiskDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.local.SpotMenuLite/covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // Pre-compiled AppleScripts (compiled lazily ONCE, never in a timer!)
    private var compiledPlayPauseSpotify: NSAppleScript?
    private var compiledNextSpotify: NSAppleScript?
    private var compiledPrevSpotify: NSAppleScript?
    private var compiledStateSpotify: NSAppleScript?
    private var compiledGetVolumeSpotify: NSAppleScript?

    private var compiledPlayPauseMusic: NSAppleScript?
    private var compiledNextMusic: NSAppleScript?
    private var compiledPrevMusic: NSAppleScript?

    private var pendingVolume: Int?
    private var isSendingVolume = false

    weak var appBeforePopover: NSRunningApplication?
    var isPopoverOpen: (() -> Bool)?
    private var suppressSpotifyUntil: Date = .distantPast
    private var restoreAppAfterSuppress: NSRunningApplication?
    private var spotifyRunningCached: Bool = false
    private var musicRunningCached: Bool = false

    var isSuppressingSpotify: Bool {
        Date() < suppressSpotifyUntil
    }

    private init() {
        artworkCache.countLimit = 80
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleSpotifyNotification(_:)),
            name: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        dnc.addObserver(
            self,
            selector: #selector(handleMusicNotification(_:)),
            name: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(
            self,
            selector: #selector(handleAppLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleSpotifyAutoFocus(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleSpotifyAutoFocus(_:)),
            name: NSWorkspace.didUnhideApplicationNotification,
            object: nil
        )

        // One-time initial hydration ONLY if Spotify is already running.
        spotifyRunningCached = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyBundleID).isEmpty
        musicRunningCached = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.musicBundleID).isEmpty
        if spotifyRunningCached {
            fetchInitialSpotifyState()
        } else {
            publish(TrackState())
        }
    }

    func isSpotifyRunning() -> Bool {
        spotifyRunningCached
    }

    func isMusicRunning() -> Bool {
        musicRunningCached
    }

    // MARK: Distributed Notification Handlers (0% CPU when idle!)

    @objc private func handleSpotifyNotification(_ note: Notification) {
        spotifyRunningCached = true
        guard let info = note.userInfo else { return }
        let playerState = (info["Player State"] as? String) ?? ""
        if playerState == "Stopped" {
            var next = TrackState()
            next.source = .spotify
            next.isRunning = isSpotifyRunning()
            publish(next)
            return
        }

        let name = (info["Name"] as? String) ?? ""
        let artist = (info["Artist"] as? String) ?? ""
        let album = (info["Album"] as? String) ?? ""
        let trackID = (info["Track ID"] as? String) ?? ""
        let rawDuration = (info["Duration"] as? NSNumber)?.doubleValue ?? 0
        // Spotify sends Duration in milliseconds; normalize to seconds.
        let durationSec = rawDuration > 10000 ? (rawDuration / 1000.0) : rawDuration
        let positionSec = (info["Playback Position"] as? NSNumber)?.doubleValue ?? 0

        let next = TrackState(
            source: .spotify,
            isRunning: true,
            isPlaying: playerState == "Playing",
            title: name,
            artist: artist,
            album: album,
            trackID: trackID,
            duration: durationSec,
            basePosition: positionSec,
            positionTimestamp: Date()
        )
        publish(next)
    }

    @objc private func handleMusicNotification(_ note: Notification) {
        musicRunningCached = true
        // Prefer Spotify when Spotify is actively playing.
        if state.source == .spotify && state.isPlaying && isSpotifyRunning() {
            return
        }
        guard let info = note.userInfo else { return }
        let playerState = (info["Player State"] as? String) ?? ""
        if playerState == "Stopped" {
            if state.source == .appleMusic {
                var next = TrackState()
                next.source = .appleMusic
                next.isRunning = isMusicRunning()
                publish(next)
            }
            return
        }

        let name = (info["Name"] as? String) ?? ""
        let artist = (info["Artist"] as? String) ?? ""
        let album = (info["Album"] as? String) ?? ""
        let rawDuration = (info["Total Time"] as? NSNumber)?.doubleValue ?? 0
        let durationSec = rawDuration > 10000 ? (rawDuration / 1000.0) : rawDuration

        let next = TrackState(
            source: .appleMusic,
            isRunning: true,
            isPlaying: playerState == "Playing",
            title: name,
            artist: artist,
            album: album,
            trackID: "music:\(artist):\(name)",
            duration: durationSec,
            basePosition: 0,
            positionTimestamp: Date()
        )
        publish(next)
    }

    @objc private func handleAppLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == Self.musicBundleID {
            musicRunningCached = true
            return
        }
        guard app.bundleIdentifier == Self.spotifyBundleID else { return }
        spotifyRunningCached = true
        // Give Spotify ~1.5s to initialize before one-shot state read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isSpotifyRunning() else { return }
            self.fetchInitialSpotifyState()
        }
    }

    @objc private func handleAppTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == Self.spotifyBundleID {
            spotifyRunningCached = false
            if state.source == .spotify { publish(TrackState()) }
        } else if app.bundleIdentifier == Self.musicBundleID {
            musicRunningCached = false
            if state.source == .appleMusic { publish(TrackState()) }
        }
    }

    @objc private func handleSpotifyAutoFocus(_ note: Notification) {
        guard Date() < suppressSpotifyUntil,
              let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Self.spotifyBundleID else { return }
        hideSpotifyAndRestoreFocus(app)
    }

    private func hideSpotifyAndRestoreFocus(_ spotifyApp: NSRunningApplication? = nil) {
        let target = spotifyApp ?? NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyBundleID).first
        target?.hide()
        if isPopoverOpen?() == true {
            NSApp.activate(ignoringOtherApps: true)
        } else if let restore = restoreAppAfterSuppress,
                  !restore.isTerminated,
                  restore.bundleIdentifier != Self.spotifyBundleID,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.spotifyBundleID {
            restore.activate(options: [])
        }
    }

    private func scheduleSpotifyHidePass(delays: [TimeInterval]) {
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, Date() < self.suppressSpotifyUntil else { return }
                self.hideSpotifyAndRestoreFocus()
            }
        }
    }

    private func publish(_ newState: TrackState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.state = newState
            // Event-driven background prefetch on track change so artwork is already in RAM before popover opens.
            if newState.hasTrack, self.cachedArtwork(for: newState) == nil {
                self.fetchArtworkIfNeeded(for: newState) { _, _ in }
            }
            self.onStateChange?(newState)
        }
    }

    // MARK: One-Shot Initial State Read (Only when Spotify is already running)

    func fetchInitialSpotifyState() {
        guard isSpotifyRunning() else { return }
        scriptQueue.async { [weak self] in
            guard let self else { return }
            let scriptSource = """
            if application "Spotify" is running then
                tell application "Spotify"
                    set ps to player state as string
                    if ps is "stopped" then return "STOPPED"
                    set tName to name of current track
                    set tArtist to artist of current track
                    set tAlbum to album of current track
                    set tId to id of current track
                    set tDur to duration of current track
                    set tPos to player position
                    return ps & "|||" & tName & "|||" & tArtist & "|||" & tAlbum & "|||" & tId & "|||" & (tDur as string) & "|||" & (tPos as string)
                end tell
            end if
            """
            if self.compiledStateSpotify == nil {
                let s = NSAppleScript(source: scriptSource)
                var compileErr: NSDictionary?
                s?.compileAndReturnError(&compileErr)
                self.compiledStateSpotify = s
            }
            var err: NSDictionary?
            guard let result = self.compiledStateSpotify?.executeAndReturnError(&err).stringValue else {
                return
            }
            if result == "STOPPED" {
                var next = TrackState()
                next.source = .spotify
                next.isRunning = true
                self.publish(next)
                return
            }
            let parts = result.components(separatedBy: "|||")
            guard parts.count >= 7 else { return }
            let isPlaying = parts[0].lowercased() == "playing"
            let rawDur = Double(parts[5].replacingOccurrences(of: ",", with: ".")) ?? 0
            let durSec = rawDur > 10000 ? rawDur / 1000.0 : rawDur
            let posSec = Double(parts[6].replacingOccurrences(of: ",", with: ".")) ?? 0

            let next = TrackState(
                source: .spotify,
                isRunning: true,
                isPlaying: isPlaying,
                title: parts[1],
                artist: parts[2],
                album: parts[3],
                trackID: parts[4],
                duration: durSec,
                basePosition: posSec,
                positionTimestamp: Date()
            )
            self.publish(next)
        }
    }

    // MARK: On-Demand Playback Controls (Pre-compiled, zero polling)

    func togglePlayPause() {
        if state.source == .appleMusic && !isSpotifyRunning() && isMusicRunning() {
            runPreCompiled(&compiledPlayPauseMusic, source: "tell application \"Music\" to playpause")
            return
        }
        guard isSpotifyRunning() else {
            openActivePlayer()
            return
        }
        runPreCompiled(&compiledPlayPauseSpotify, source: "tell application \"Spotify\" to playpause")
    }

    func nextTrack() {
        if state.source == .appleMusic && !isSpotifyRunning() && isMusicRunning() {
            runPreCompiled(&compiledNextMusic, source: "tell application \"Music\" to next track")
            return
        }
        guard isSpotifyRunning() else { return }
        runPreCompiled(&compiledNextSpotify, source: "tell application \"Spotify\" to next track")
    }

    func previousTrack() {
        if state.source == .appleMusic && !isSpotifyRunning() && isMusicRunning() {
            runPreCompiled(&compiledPrevMusic, source: "tell application \"Music\" to previous track")
            return
        }
        guard isSpotifyRunning() else { return }
        runPreCompiled(&compiledPrevSpotify, source: "tell application \"Spotify\" to previous track")
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(state.duration, seconds))
        var optimistic = state
        optimistic.basePosition = clamped
        optimistic.positionTimestamp = Date()
        publish(optimistic)

        guard state.source == .spotify, isSpotifyRunning() else { return }
        let formatted = String(format: "%.2f", clamped)
        scriptQueue.async {
            let script = NSAppleScript(source: "tell application \"Spotify\" to set player position to \(formatted)")
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
        }
    }

    /// Reads Spotify's internal app volume (0...100), never system volume.
    func fetchSpotifyVolume(completion: @escaping (Int?) -> Void) {
        guard isSpotifyRunning() else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        scriptQueue.async { [weak self] in
            guard let self else { return }
            if self.compiledGetVolumeSpotify == nil {
                let s = NSAppleScript(source: "tell application \"Spotify\" to return sound volume")
                var compileErr: NSDictionary?
                s?.compileAndReturnError(&compileErr)
                self.compiledGetVolumeSpotify = s
            }
            var err: NSDictionary?
            let res = self.compiledGetVolumeSpotify?.executeAndReturnError(&err)
            let vol = res.map { Int($0.int32Value) }
            DispatchQueue.main.async { completion(vol) }
        }
    }

    /// Sets Spotify's internal app volume (0...100) only — never touches macOS system volume.
    /// Coalesces rapid drags so AppleEvents never pile up.
    func setSpotifyVolume(_ volume: Int) {
        guard isSpotifyRunning() else { return }
        let clamped = max(0, min(100, volume))
        scriptQueue.async { [weak self] in
            guard let self else { return }
            self.pendingVolume = clamped
            if self.isSendingVolume { return }
            self.drainPendingVolume()
        }
    }

    private func drainPendingVolume() {
        guard let target = pendingVolume else {
            isSendingVolume = false
            return
        }
        pendingVolume = nil
        isSendingVolume = true
        let script = NSAppleScript(source: "tell application \"Spotify\" to set sound volume to \(target)")
        var err: NSDictionary?
        script?.executeAndReturnError(&err)
        if pendingVolume != nil {
            scriptQueue.async { [weak self] in self?.drainPendingVolume() }
        } else {
            isSendingVolume = false
        }
    }

    func openActivePlayer() {
        suppressSpotifyUntil = .distantPast
        let bundleID = (state.source == .appleMusic && !isSpotifyRunning() && isMusicRunning())
            ? Self.musicBundleID
            : Self.spotifyBundleID
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
        }
    }

    func playPlaylist(uri: String) {
        let safeURI = uri.replacingOccurrences(of: "\"", with: "")
        let spotifyWasFrontmost =
            (appBeforePopover?.bundleIdentifier == Self.spotifyBundleID)
            || (NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.spotifyBundleID)

        if !spotifyWasFrontmost {
            if let prev = appBeforePopover, prev.bundleIdentifier != Self.spotifyBundleID {
                restoreAppAfterSuppress = prev
            } else {
                restoreAppAfterSuppress = nil
            }
            // Spotify's SPPlayTrackScriptCommand unconditionally activates/shows its main window.
            // Suppress and re-hide Spotify immediately so playlists start silently in the background.
            suppressSpotifyUntil = Date().addingTimeInterval(isSpotifyRunning() ? 2.0 : 6.0)
        }

        if isSpotifyRunning() {
            scriptQueue.async { [weak self] in
                let script = NSAppleScript(source: "tell application \"Spotify\" to play track \"\(safeURI)\"")
                var err: NSDictionary?
                script?.executeAndReturnError(&err)
                DispatchQueue.main.async {
                    guard let self, !spotifyWasFrontmost else { return }
                    self.hideSpotifyAndRestoreFocus()
                    self.scheduleSpotifyHidePass(delays: [0.06, 0.18, 0.45, 0.9])
                }
            }
            return
        }

        // Launch Spotify minimized/hidden in the background, then start the playlist without showing its window.
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.spotifyBundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            config.arguments = ["--minimized"]
            NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] app, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if !spotifyWasFrontmost {
                        self.hideSpotifyAndRestoreFocus(app)
                        self.scheduleSpotifyHidePass(delays: [0.25, 0.7, 1.4])
                    }
                }
                self?.scriptQueue.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                    let script = NSAppleScript(source: "tell application \"Spotify\" to play track \"\(safeURI)\"")
                    var err: NSDictionary?
                    script?.executeAndReturnError(&err)
                    DispatchQueue.main.async {
                        guard let self, !spotifyWasFrontmost else { return }
                        self.hideSpotifyAndRestoreFocus(app)
                        self.scheduleSpotifyHidePass(delays: [0.08, 0.25, 0.6, 1.2])
                    }
                }
            }
        }
    }

    private func runPreCompiled(_ slot: inout NSAppleScript?, source: String) {
        if slot == nil {
            let s = NSAppleScript(source: source)
            var compileErr: NSDictionary?
            s?.compileAndReturnError(&compileErr)
            slot = s
        }
        let script = slot
        scriptQueue.async {
            var err: NSDictionary?
            script?.executeAndReturnError(&err)
        }
    }

    // MARK: Instant Artwork Pipeline (RAM + Album-Keyed Disk Cache + Event-Driven Prefetch)

    func artworkKey(for track: TrackState) -> String {
        let album = track.album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !album.isEmpty {
            return "alb:\(artist)|\(album)"
        }
        return track.trackID
    }

    func cachedArtwork(for track: TrackState) -> NSImage? {
        let key = artworkKey(for: track)
        guard !key.isEmpty else { return nil }
        return artworkCache.object(forKey: key as NSString)
    }

    func fetchArtworkIfNeeded(for track: TrackState, completion: @escaping (String, NSImage?) -> Void) {
        let key = artworkKey(for: track)
        let id = track.trackID
        guard !key.isEmpty else {
            completion(id, nil)
            return
        }
        if let cached = artworkCache.object(forKey: key as NSString) {
            completion(id, cached)
            return
        }

        let deliver: (NSImage?) -> Void = { img in completion(id, img) }
        if artworkCallbacks[key] != nil {
            artworkCallbacks[key]?.append(deliver)
            return
        }
        artworkCallbacks[key] = [deliver]

        let diskURL = diskFileURL(forKey: key)
        artworkQueue.async { [weak self] in
            guard let self else { return }

            // 1) Instant disk cache hit (< 1 ms, survives restarts & covers entire albums!)
            if let data = try? Data(contentsOf: diskURL),
               let decoded = Self.decodeCoverImage(from: data) {
                self.finishArtworkFetch(key: key, image: decoded)
                return
            }

            // 2) Spotify oEmbed (fast 300px JPEG, zero Automation wake)
            if let openURL = self.spotifyWebURL(from: id),
               let encoded = openURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let oembedURL = URL(string: "https://open.spotify.com/oembed?url=\(encoded)") {
                URLSession.shared.dataTask(with: oembedURL) { [weak self] data, _, _ in
                    guard let self else { return }
                    if let data,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let thumb = json["thumbnail_url"] as? String,
                       let imgURL = URL(string: thumb) {
                        self.downloadImage(from: imgURL, key: key, diskURL: diskURL)
                    } else {
                        self.fetchArtworkURLViaAppleScript(key: key, diskURL: diskURL)
                    }
                }.resume()
            } else {
                self.fetchArtworkURLViaAppleScript(key: key, diskURL: diskURL)
            }
        }
    }

    private func finishArtworkFetch(key: String, image: NSImage?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let image {
                self.artworkCache.setObject(image, forKey: key as NSString)
            }
            let callbacks = self.artworkCallbacks.removeValue(forKey: key) ?? []
            for cb in callbacks {
                cb(image)
            }
        }
    }

    private func diskFileURL(forKey key: String) -> URL {
        // Stable FNV-1a 64-bit hash filename
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return artworkDiskDir.appendingPathComponent(String(format: "%016llx.jpg", hash))
    }

    /// Decodes & downscales JPEG off the main thread to 392x392 (196pt @2x) so painting is instant.
    private static func decodeCoverImage(from data: Data) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 392,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cgImg, size: NSSize(width: 196, height: 196))
    }

    private func spotifyWebURL(from trackID: String) -> String? {
        // e.g. "spotify:track:4cOdK2wGLETKBW3PvgPWqT" or "spotify:episode:..."
        let comps = trackID.split(separator: ":")
        guard comps.count == 3, comps[0] == "spotify" else { return nil }
        let kind = comps[1]
        let code = comps[2]
        guard kind == "track" || kind == "episode" else { return nil }
        return "https://open.spotify.com/\(kind)/\(code)"
    }

    private func fetchArtworkURLViaAppleScript(key: String, diskURL: URL) {
        guard isSpotifyRunning() else {
            finishArtworkFetch(key: key, image: nil)
            return
        }
        scriptQueue.async { [weak self] in
            guard let self else { return }
            let script = NSAppleScript(source: "tell application \"Spotify\" to return artwork url of current track")
            var err: NSDictionary?
            if let urlStr = script?.executeAndReturnError(&err).stringValue,
               let url = URL(string: urlStr) {
                self.downloadImage(from: url, key: key, diskURL: diskURL)
            } else {
                self.finishArtworkFetch(key: key, image: nil)
            }
        }
    }

    private func downloadImage(from url: URL, key: String, diskURL: URL) {
        URLSession.shared.dataTask(with: url) { [weak self] data, resp, _ in
            guard let self else { return }
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            guard ok, let data else {
                self.finishArtworkFetch(key: key, image: nil)
                return
            }
            self.artworkQueue.async {
                try? data.write(to: diskURL, options: .atomic)
                let decoded = Self.decodeCoverImage(from: data)
                self.finishArtworkFetch(key: key, image: decoded)
            }
        }.resume()
    }
}

// MARK: - Quick Playlist Tile View

final class PlaylistTileView: NSView {
    private let grayImageView = NSImageView()
    private let colorImageView = NSImageView()
    private let scrimView = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let hoverOverlay = NSView()
    private let hoverPlayIcon = NSImageView()

    private var colorCover: NSImage?
    private var grayCover: NSImage?
    private var isHovering = false

    private(set) var playlist: QuickPlaylist?
    var onSelect: ((QuickPlaylist) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
        alphaValue = 0.52

        grayImageView.translatesAutoresizingMaskIntoConstraints = false
        grayImageView.imageScaling = .scaleNone
        grayImageView.image = placeholderIcon()
        addSubview(grayImageView)

        colorImageView.translatesAutoresizingMaskIntoConstraints = false
        colorImageView.wantsLayer = true
        colorImageView.imageScaling = .scaleProportionallyUpOrDown
        colorImageView.alphaValue = 0.0
        addSubview(colorImageView)

        scrimView.translatesAutoresizingMaskIntoConstraints = false
        scrimView.wantsLayer = true
        scrimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.60).cgColor
        addSubview(scrimView)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = .systemFont(ofSize: 8.5, weight: .medium)
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        scrimView.addSubview(nameLabel)

        hoverOverlay.translatesAutoresizingMaskIntoConstraints = false
        hoverOverlay.wantsLayer = true
        hoverOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        hoverOverlay.alphaValue = 0.0
        addSubview(hoverOverlay)

        hoverPlayIcon.translatesAutoresizingMaskIntoConstraints = false
        let playCfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        hoverPlayIcon.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "Play")?.withSymbolConfiguration(playCfg)
        hoverPlayIcon.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        hoverOverlay.addSubview(hoverPlayIcon)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 58),
            heightAnchor.constraint(equalToConstant: 58),

            grayImageView.topAnchor.constraint(equalTo: topAnchor),
            grayImageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            grayImageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            grayImageView.trailingAnchor.constraint(equalTo: trailingAnchor),

            colorImageView.topAnchor.constraint(equalTo: topAnchor),
            colorImageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            colorImageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            colorImageView.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrimView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrimView.heightAnchor.constraint(equalToConstant: 16),

            nameLabel.leadingAnchor.constraint(equalTo: scrimView.leadingAnchor, constant: 2),
            nameLabel.trailingAnchor.constraint(equalTo: scrimView.trailingAnchor, constant: -2),
            nameLabel.centerYAnchor.constraint(equalTo: scrimView.centerYAnchor),

            hoverOverlay.topAnchor.constraint(equalTo: topAnchor),
            hoverOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            hoverOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            hoverOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),

            hoverPlayIcon.centerXAnchor.constraint(equalTo: hoverOverlay.centerXAnchor),
            hoverPlayIcon.centerYAnchor.constraint(equalTo: hoverOverlay.centerYAnchor, constant: -5),
        ])

        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
    }

    private func placeholderIcon() -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 18, weight: .light)
        return NSImage(systemSymbolName: "music.note.list", accessibilityDescription: "Playlist")?.withSymbolConfiguration(cfg)
    }

    func configure(with playlist: QuickPlaylist?, coverPair: PlaylistCoverPair?) {
        let sameItem = (self.playlist?.id == playlist?.id) && (self.playlist?.name == playlist?.name)
        let sameCover = (self.colorCover === coverPair?.color)
        self.playlist = playlist
        if isHovering {
            isHovering = false
        }
        guard let playlist else {
            isHidden = true
            return
        }
        isHidden = false
        if !sameItem {
            nameLabel.stringValue = playlist.name
            toolTip = "Play \"\(playlist.name)\""
        }
        if !sameItem || !sameCover {
            setCoverPair(coverPair)
        } else {
            applyVisualState(animated: false)
        }
    }

    func setCoverPair(_ pair: PlaylistCoverPair?) {
        colorCover = pair?.color
        grayCover = pair?.gray
        if let pair {
            grayImageView.imageScaling = .scaleProportionallyUpOrDown
            grayImageView.image = pair.gray
            colorImageView.image = pair.color
        } else {
            grayImageView.imageScaling = .scaleNone
            grayImageView.image = placeholderIcon()
            colorImageView.image = nil
        }
        applyVisualState(animated: false)
    }

    private func applyVisualState(animated: Bool) {
        let targetTileAlpha: CGFloat = isHovering ? 1.0 : 0.52
        let targetColorAlpha: CGFloat = (isHovering && colorCover != nil) ? 1.0 : 0.0
        let targetOverlayAlpha: CGFloat = isHovering ? 1.0 : 0.0
        let targetBorder = NSColor.white.withAlphaComponent(isHovering ? 0.34 : 0.08).cgColor
        let duration: TimeInterval = isHovering ? 0.28 : 0.36

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: isHovering ? .easeOut : .easeInEaseOut)
                self.animator().alphaValue = targetTileAlpha
                self.colorImageView.animator().alphaValue = targetColorAlpha
                self.hoverOverlay.animator().alphaValue = targetOverlayAlpha
            }
            if let layer {
                let anim = CABasicAnimation(keyPath: "borderColor")
                anim.fromValue = layer.presentation()?.borderColor ?? layer.borderColor
                anim.toValue = targetBorder
                anim.duration = duration
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.borderColor = targetBorder
                layer.add(anim, forKey: "borderColor")
            }
        } else {
            alphaValue = targetTileAlpha
            colorImageView.alphaValue = targetColorAlpha
            hoverOverlay.alphaValue = targetOverlayAlpha
            layer?.borderColor = targetBorder
        }
    }

    func updateName(_ name: String) {
        if var pl = playlist {
            pl.name = name
            playlist = pl
        }
        nameLabel.stringValue = name
        toolTip = "Play \"\(name)\""
    }

    override func mouseEntered(with event: NSEvent) {
        guard playlist != nil else { return }
        isHovering = true
        applyVisualState(animated: true)
        NSCursor.pointingHand.push()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        applyVisualState(animated: true)
        NSCursor.pop()
    }

    override func mouseDown(with event: NSEvent) {
        guard let playlist else { return }
        // Calm Spotify-green confirmation glow
        let green = NSColor(calibratedRed: 0.11, green: 0.73, blue: 0.33, alpha: 0.95).cgColor
        if let layer {
            let anim = CABasicAnimation(keyPath: "borderColor")
            anim.fromValue = layer.borderColor
            anim.toValue = green
            anim.duration = 0.18
            layer.borderWidth = 1.4
            layer.borderColor = green
            layer.add(anim, forKey: "borderColor")
        }
        onSelect?(playlist)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self else { return }
            self.layer?.borderWidth = 0.5
            self.applyVisualState(animated: true)
        }
    }
}

// MARK: - Popover UI (Only active while shown!)

final class PopoverViewController: NSViewController {
    private let artworkView = NSImageView()
    private var playlistTiles: [PlaylistTileView] = []
    private let titleLabel = NSTextField(labelWithString: "Not Playing")
    private let artistLabel = NSTextField(labelWithString: "Open Spotify to start listening")
    private let albumLabel = NSTextField(labelWithString: "")
    private let progressSlider = NSSlider()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let prevButton = NSButton()
    private let playPauseButton = NSButton()
    private let nextButton = NSButton()
    private let settingsButton = NSButton()
    private let openSpotifyButton = NSButton()
    private let volumeIconButton = NSButton()
    private let volumeSlider = NSSlider()
    private let quitButton = NSButton()
    private var lastNonZeroVolume: Int = 70

    private let playerContainer = NSView()
    private let settingsContainer = NSView()
    private var showingSettings = false

    // Settings controls
    private let modeSegment = NSSegmentedControl(labels: ["2-Line Compact", "Single Line"], trackingMode: .selectOne, target: nil, action: nil)
    private let widthSegment = NSSegmentedControl(labels: ["150", "210", "300", "Full"], trackingMode: .selectOne, target: nil, action: nil)
    private let showTitleCheck = NSButton(checkboxWithTitle: "Show track title", target: nil, action: nil)
    private let showArtistCheck = NSButton(checkboxWithTitle: "Show artist name", target: nil, action: nil)
    private let showIconCheck = NSButton(checkboxWithTitle: "Show play/pause icon", target: nil, action: nil)
    private let hidePausedCheck = NSButton(checkboxWithTitle: "Hide text when paused", target: nil, action: nil)
    private let launchLoginCheck = NSButton(checkboxWithTitle: "Launch at login", target: nil, action: nil)

    // Timer runs ONLY while popover is open AND music is playing!
    private var progressTimer: Timer?
    private var isScrubbing = false
    private var currentTrackID: String = ""

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 356, height: 406))
        self.view = root
        buildPlayerUI()
        buildSettingsUI()
        buildFooterUI()
        settingsContainer.isHidden = true
    }

    private func buildPlayerUI() {
        playerContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playerContainer)

        artworkView.translatesAutoresizingMaskIntoConstraints = false
        artworkView.imageScaling = .scaleNone
        artworkView.wantsLayer = true
        artworkView.layer?.cornerRadius = 10
        artworkView.layer?.masksToBounds = true
        artworkView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        artworkView.image = placeholderArtwork()
        playerContainer.addSubview(artworkView)

        // 6 quick playlist tiles: 3 on the left, 3 on the right of the 196x196 album art
        playlistTiles = (0..<6).map { _ in
            let tile = PlaylistTileView()
            tile.isHidden = true
            tile.onSelect = { playlist in
                PlaybackMonitor.shared.playPlaylist(uri: playlist.uri)
            }
            return tile
        }

        let leftStack = NSStackView(views: Array(playlistTiles[0..<3]))
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.orientation = .vertical
        leftStack.alignment = .centerX
        leftStack.spacing = 11
        playerContainer.addSubview(leftStack)

        let rightStack = NSStackView(views: Array(playlistTiles[3..<6]))
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.orientation = .vertical
        rightStack.alignment = .centerX
        rightStack.spacing = 11
        playerContainer.addSubview(rightStack)

        let clickArt = NSClickGestureRecognizer(target: self, action: #selector(openPlayerClicked))
        artworkView.addGestureRecognizer(clickArt)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        playerContainer.addSubview(titleLabel)

        artistLabel.translatesAutoresizingMaskIntoConstraints = false
        artistLabel.font = .systemFont(ofSize: 12, weight: .regular)
        artistLabel.textColor = .secondaryLabelColor
        artistLabel.alignment = .center
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.maximumNumberOfLines = 1
        playerContainer.addSubview(artistLabel)

        albumLabel.translatesAutoresizingMaskIntoConstraints = false
        albumLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        albumLabel.textColor = .tertiaryLabelColor
        albumLabel.alignment = .center
        albumLabel.lineBreakMode = .byTruncatingTail
        albumLabel.maximumNumberOfLines = 1
        playerContainer.addSubview(albumLabel)

        progressSlider.translatesAutoresizingMaskIntoConstraints = false
        progressSlider.controlSize = .small
        progressSlider.minValue = 0
        progressSlider.maxValue = 1
        progressSlider.doubleValue = 0
        progressSlider.target = self
        progressSlider.action = #selector(sliderChanged(_:))
        progressSlider.isContinuous = true
        playerContainer.addSubview(progressSlider)

        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false
        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        elapsedLabel.textColor = .secondaryLabelColor
        playerContainer.addSubview(elapsedLabel)

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        durationLabel.textColor = .secondaryLabelColor
        durationLabel.alignment = .right
        playerContainer.addSubview(durationLabel)

        configureControlButton(prevButton, symbol: "backward.fill", size: 17, action: #selector(prevClicked))
        configureControlButton(playPauseButton, symbol: "play.fill", size: 22, action: #selector(playPauseClicked))
        configureControlButton(nextButton, symbol: "forward.fill", size: 17, action: #selector(nextClicked))

        let controlsStack = NSStackView(views: [prevButton, playPauseButton, nextButton])
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 28
        playerContainer.addSubview(controlsStack)

        NSLayoutConstraint.activate([
            playerContainer.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            playerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            playerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            playerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -52),

            artworkView.topAnchor.constraint(equalTo: playerContainer.topAnchor),
            artworkView.centerXAnchor.constraint(equalTo: playerContainer.centerXAnchor),
            artworkView.widthAnchor.constraint(equalToConstant: 196),
            artworkView.heightAnchor.constraint(equalToConstant: 196),

            leftStack.topAnchor.constraint(equalTo: artworkView.topAnchor),
            leftStack.trailingAnchor.constraint(equalTo: artworkView.leadingAnchor, constant: -10),

            rightStack.topAnchor.constraint(equalTo: artworkView.topAnchor),
            rightStack.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 10),

            titleLabel.topAnchor.constraint(equalTo: artworkView.bottomAnchor, constant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),

            artistLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            artistLabel.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            artistLabel.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),

            albumLabel.topAnchor.constraint(equalTo: artistLabel.bottomAnchor, constant: 1),
            albumLabel.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            albumLabel.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),

            progressSlider.topAnchor.constraint(equalTo: albumLabel.bottomAnchor, constant: 10),
            progressSlider.leadingAnchor.constraint(equalTo: playerContainer.leadingAnchor),
            progressSlider.trailingAnchor.constraint(equalTo: playerContainer.trailingAnchor),

            elapsedLabel.topAnchor.constraint(equalTo: progressSlider.bottomAnchor, constant: 2),
            elapsedLabel.leadingAnchor.constraint(equalTo: progressSlider.leadingAnchor),

            durationLabel.topAnchor.constraint(equalTo: progressSlider.bottomAnchor, constant: 2),
            durationLabel.trailingAnchor.constraint(equalTo: progressSlider.trailingAnchor),

            controlsStack.topAnchor.constraint(equalTo: elapsedLabel.bottomAnchor, constant: 10),
            controlsStack.centerXAnchor.constraint(equalTo: playerContainer.centerXAnchor),
        ])
    }

    private func buildSettingsUI() {
        settingsContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(settingsContainer)

        let header = NSTextField(labelWithString: "SpotMenuLite Settings")
        header.font = .systemFont(ofSize: 14, weight: .semibold)

        let badge = NSTextField(labelWithString: "Zero-polling event-driven mode • 0% idle CPU")
        badge.font = .systemFont(ofSize: 10.5, weight: .medium)
        badge.textColor = .systemGreen

        let modeTitle = NSTextField(labelWithString: "Menu Bar Style")
        modeTitle.font = .systemFont(ofSize: 11, weight: .medium)
        modeTitle.textColor = .secondaryLabelColor
        modeSegment.target = self
        modeSegment.action = #selector(settingsChanged)

        let widthTitle = NSTextField(labelWithString: "Max Width (pt)")
        widthTitle.font = .systemFont(ofSize: 11, weight: .medium)
        widthTitle.textColor = .secondaryLabelColor
        widthSegment.target = self
        widthSegment.action = #selector(settingsChanged)

        for check in [showTitleCheck, showArtistCheck, showIconCheck, hidePausedCheck, launchLoginCheck] {
            check.target = self
            check.action = #selector(settingsChanged)
        }

        let stack = NSStackView(views: [
            header,
            badge,
            modeTitle,
            modeSegment,
            widthTitle,
            widthSegment,
            showTitleCheck,
            showArtistCheck,
            showIconCheck,
            hidePausedCheck,
            launchLoginCheck,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: badge)
        stack.setCustomSpacing(12, after: modeSegment)
        stack.setCustomSpacing(14, after: widthSegment)
        settingsContainer.addSubview(stack)

        NSLayoutConstraint.activate([
            settingsContainer.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            settingsContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            settingsContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            settingsContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -52),

            stack.topAnchor.constraint(equalTo: settingsContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: settingsContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: settingsContainer.trailingAnchor),
        ])
    }

    private func buildFooterUI() {
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(divider)

        let footerBar = NSView()
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(footerBar)

        openSpotifyButton.translatesAutoresizingMaskIntoConstraints = false
        openSpotifyButton.isBordered = false
        openSpotifyButton.title = ""
        openSpotifyButton.imagePosition = .imageOnly
        openSpotifyButton.image = makeSpotifyLogoImage(size: 16)
        openSpotifyButton.contentTintColor = .secondaryLabelColor
        openSpotifyButton.target = self
        openSpotifyButton.action = #selector(openPlayerClicked)
        openSpotifyButton.toolTip = "Open Spotify"

        volumeIconButton.translatesAutoresizingMaskIntoConstraints = false
        volumeIconButton.isBordered = false
        volumeIconButton.title = ""
        volumeIconButton.imagePosition = .imageOnly
        volumeIconButton.contentTintColor = .secondaryLabelColor
        volumeIconButton.target = self
        volumeIconButton.action = #selector(volumeMuteToggled)
        volumeIconButton.toolTip = "Mute / Unmute Spotify"
        updateVolumeIcon(for: 70)

        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.controlSize = .mini
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 100
        volumeSlider.doubleValue = 70
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged(_:))
        volumeSlider.toolTip = "Spotify Volume"

        configureFooterButton(settingsButton, title: nil, symbol: "gearshape", action: #selector(toggleSettingsClicked))
        configureFooterButton(quitButton, title: nil, symbol: "power", action: #selector(quitClicked))

        settingsButton.toolTip = "Settings"
        quitButton.toolTip = "Quit SpotMenuLite"

        footerBar.addSubview(openSpotifyButton)
        footerBar.addSubview(volumeIconButton)
        footerBar.addSubview(volumeSlider)
        footerBar.addSubview(settingsButton)
        footerBar.addSubview(quitButton)

        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            divider.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -46),

            footerBar.topAnchor.constraint(equalTo: divider.bottomAnchor),
            footerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            openSpotifyButton.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 16),
            openSpotifyButton.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor, constant: -1),
            openSpotifyButton.widthAnchor.constraint(equalToConstant: 20),
            openSpotifyButton.heightAnchor.constraint(equalToConstant: 20),

            volumeIconButton.leadingAnchor.constraint(equalTo: openSpotifyButton.trailingAnchor, constant: 14),
            volumeIconButton.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor, constant: -1),
            volumeIconButton.widthAnchor.constraint(equalToConstant: 16),

            volumeSlider.leadingAnchor.constraint(equalTo: volumeIconButton.trailingAnchor, constant: 6),
            volumeSlider.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -16),
            volumeSlider.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor, constant: -1),

            quitButton.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -16),
            quitButton.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor, constant: -1),

            settingsButton.trailingAnchor.constraint(equalTo: quitButton.leadingAnchor, constant: -14),
            settingsButton.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor, constant: -1),
        ])
    }

    private func makeSpotifyLogoImage(size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return true }
            ctx.saveGState()
            ctx.scaleBy(x: rect.width / 24.0, y: rect.height / 24.0)

            // Outer circle
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: CGRect(x: 0.8, y: 0.8, width: 22.4, height: 22.4))

            // Three concentric circular arcs rotated subtly clockwise (official Spotify mark)
            ctx.translateBy(x: 12.0, y: 12.0)
            ctx.rotate(by: 7.5 * .pi / 180.0)
            ctx.translateBy(x: -12.0, y: -12.0)

            ctx.setBlendMode(.clear)
            ctx.setLineCap(.round)

            let arcCenter = CGPoint(x: 12.0, y: 31.5)
            let arcs: [(r: CGFloat, halfDeg: CGFloat, lw: CGFloat)] = [
                (23.0, 17.5, 2.15),
                (19.3, 16.5, 1.80),
                (15.8, 15.2, 1.50),
            ]
            for a in arcs {
                ctx.setLineWidth(a.lw)
                let start = (-90.0 - a.halfDeg) * .pi / 180.0
                let end = (-90.0 + a.halfDeg) * .pi / 180.0
                ctx.beginPath()
                ctx.addArc(center: arcCenter, radius: a.r, startAngle: start, endAngle: end, clockwise: false)
                ctx.strokePath()
            }

            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }

    private func updateVolumeIcon(for volume: Int) {
        let symbol: String
        if volume <= 0 {
            symbol = "speaker.slash.fill"
        } else if volume < 50 {
            symbol = "speaker.wave.1.fill"
        } else {
            symbol = "speaker.wave.2.fill"
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        volumeIconButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Spotify Volume")?.withSymbolConfiguration(cfg)
    }

    private func configureControlButton(_ btn: NSButton, symbol: String, size: CGFloat, action: Selector) {
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)?.withSymbolConfiguration(config)
        btn.contentTintColor = .labelColor
        btn.target = self
        btn.action = action
    }

    private func configureFooterButton(_ btn: NSButton, title: String?, symbol: String, action: Selector) {
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isBordered = false
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)?.withSymbolConfiguration(config)
        if let title {
            btn.title = " " + title
            btn.imagePosition = .imageLeading
        } else {
            btn.title = ""
            btn.imagePosition = .imageOnly
        }
        btn.contentTintColor = .secondaryLabelColor
        btn.target = self
        btn.action = action
    }

    private func placeholderArtwork() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 56, weight: .light)
        return NSImage(systemSymbolName: "music.note", accessibilityDescription: "Music")?.withSymbolConfiguration(config)
    }

    private func setArtwork(_ image: NSImage?) {
        if let image {
            artworkView.imageScaling = .scaleProportionallyUpOrDown
            artworkView.image = image
        } else {
            artworkView.imageScaling = .scaleNone
            artworkView.image = placeholderArtwork()
        }
    }

    func update(with state: TrackState, popoverIsShown: Bool) {
        guard isViewLoaded else { return }
        if state.hasTrack {
            titleLabel.stringValue = state.title.isEmpty ? "Unknown Track" : state.title
            artistLabel.stringValue = state.artist
            albumLabel.stringValue = state.album
        } else if state.isRunning {
            titleLabel.stringValue = "Paused / Stopped"
            artistLabel.stringValue = "\(state.source.rawValue) is open"
            albumLabel.stringValue = ""
        } else {
            titleLabel.stringValue = "Spotify Closed"
            artistLabel.stringValue = "Zero polling active (0% CPU)"
            albumLabel.stringValue = ""
        }

        let spotifyActive = PlaybackMonitor.shared.isSpotifyRunning()
        volumeSlider.isEnabled = spotifyActive
        volumeIconButton.isEnabled = spotifyActive

        let playSymbol = state.isPlaying ? "pause.fill" : "play.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        playPauseButton.image = NSImage(systemSymbolName: playSymbol, accessibilityDescription: playSymbol)?.withSymbolConfiguration(config)

        prevButton.isEnabled = state.isRunning
        nextButton.isEnabled = state.isRunning
        progressSlider.isEnabled = state.hasTrack && state.duration > 0 && state.source == .spotify

        updateProgressUI(state: state)

        if state.trackID != currentTrackID {
            currentTrackID = state.trackID
            if let cached = PlaybackMonitor.shared.cachedArtwork(for: state) {
                setArtwork(cached)
            } else if state.hasTrack {
                // Keep placeholder only when nothing is displayed; load immediately (disk hit <1ms).
                if artworkView.image == nil { setArtwork(nil) }
                loadArtwork(for: state)
            } else {
                setArtwork(nil)
            }
        } else if popoverIsShown && state.hasTrack {
            if let cached = PlaybackMonitor.shared.cachedArtwork(for: state) {
                if artworkView.image !== cached { setArtwork(cached) }
            } else {
                loadArtwork(for: state)
            }
        }

        if popoverIsShown {
            refreshProgressTimer(for: state)
        } else {
            stopProgressTimer()
        }
    }

    private func loadArtwork(for state: TrackState) {
        PlaybackMonitor.shared.fetchArtworkIfNeeded(for: state) { [weak self] fetchedID, image in
            guard let self, self.currentTrackID == fetchedID else { return }
            if let image {
                self.setArtwork(image)
            }
        }
    }

    func prewarm() {
        _ = self.view
        refreshQuickPlaylists()
    }

    func popoverWillOpen() {
        _ = self.view
        showingSettings = false
        playerContainer.isHidden = false
        settingsContainer.isHidden = true
        let monitor = PlaybackMonitor.shared
        update(with: monitor.state, popoverIsShown: true)
    }

    func popoverDidOpen() {
        let monitor = PlaybackMonitor.shared
        if monitor.isSpotifyRunning() && !monitor.state.hasTrack {
            monitor.fetchInitialSpotifyState()
        }
        refreshQuickPlaylists()
        refreshSpotifyVolume()
    }

    private func refreshSpotifyVolume() {
        PlaybackMonitor.shared.fetchSpotifyVolume { [weak self] vol in
            guard let self, let vol else { return }
            let clamped = max(0, min(100, vol))
            self.volumeSlider.doubleValue = Double(clamped)
            if clamped > 0 { self.lastNonZeroVolume = clamped }
            self.updateVolumeIcon(for: clamped)
            self.volumeSlider.toolTip = "Spotify Volume: \(clamped)%"
        }
    }

    private func refreshQuickPlaylists() {
        SpotifyPlaylistStore.shared.loadTopPlaylists(limit: 6) { [weak self] playlists in
            guard let self else { return }
            for (idx, tile) in self.playlistTiles.enumerated() {
                if idx < playlists.count {
                    let pl = playlists[idx]
                    let cached = SpotifyPlaylistStore.shared.cachedCoverPair(for: pl.id)
                    tile.configure(with: pl, coverPair: cached)
                    if cached == nil {
                        SpotifyPlaylistStore.shared.fetchCover(for: pl) { [weak tile] fetchedID, pair, oembedTitle in
                            guard let tile, tile.playlist?.id == fetchedID else { return }
                            if let pair { tile.setCoverPair(pair) }
                            if let oembedTitle, !oembedTitle.isEmpty, tile.playlist?.name == "Playlist" {
                                tile.updateName(oembedTitle)
                            }
                        }
                    }
                } else {
                    tile.configure(with: nil, coverPair: nil)
                }
            }
        }
    }

    func popoverDidClose() {
        stopProgressTimer()
    }

    private func refreshProgressTimer(for state: TrackState) {
        if state.isPlaying && state.duration > 0 {
            if progressTimer == nil {
                let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    guard let self, !self.isScrubbing else { return }
                    self.updateProgressUI(state: PlaybackMonitor.shared.state)
                }
                timer.tolerance = 0.25
                RunLoop.main.add(timer, forMode: .common)
                progressTimer = timer
            }
        } else {
            stopProgressTimer()
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func updateProgressUI(state: TrackState) {
        guard state.duration > 0 else {
            progressSlider.maxValue = 1
            progressSlider.doubleValue = 0
            elapsedLabel.stringValue = "0:00"
            durationLabel.stringValue = "0:00"
            return
        }
        let pos = state.currentPosition()
        progressSlider.maxValue = state.duration
        if !isScrubbing {
            progressSlider.doubleValue = pos
        }
        elapsedLabel.stringValue = formatTime(pos)
        durationLabel.stringValue = formatTime(state.duration)
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func syncSettingsControls() {
        let s = AppSettings.shared
        modeSegment.selectedSegment = (s.displayMode == .compactTwoLine) ? 0 : 1
        switch Int(s.maxWidth) {
        case ..<180: widthSegment.selectedSegment = 0
        case 180..<260: widthSegment.selectedSegment = 1
        case 260..<500: widthSegment.selectedSegment = 2
        default: widthSegment.selectedSegment = 3
        }
        showTitleCheck.state = s.showTitle ? .on : .off
        showArtistCheck.state = s.showArtist ? .on : .off
        showIconCheck.state = s.showPlayStateIcon ? .on : .off
        hidePausedCheck.state = s.hideTextWhenPaused ? .on : .off
        launchLoginCheck.state = s.launchAtLogin ? .on : .off
    }

    @objc private func prevClicked() { PlaybackMonitor.shared.previousTrack() }
    @objc private func playPauseClicked() { PlaybackMonitor.shared.togglePlayPause() }
    @objc private func nextClicked() { PlaybackMonitor.shared.nextTrack() }
    @objc private func openPlayerClicked() { PlaybackMonitor.shared.openActivePlayer() }
    @objc private func quitClicked() { NSApp.terminate(nil) }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        let vol = max(0, min(100, Int(sender.doubleValue.rounded())))
        if vol > 0 { lastNonZeroVolume = vol }
        updateVolumeIcon(for: vol)
        volumeSlider.toolTip = "Spotify Volume: \(vol)%"
        PlaybackMonitor.shared.setSpotifyVolume(vol)
    }

    @objc private func volumeMuteToggled() {
        let current = Int(volumeSlider.doubleValue.rounded())
        let next = current > 0 ? 0 : max(10, lastNonZeroVolume)
        volumeSlider.doubleValue = Double(next)
        updateVolumeIcon(for: next)
        volumeSlider.toolTip = "Spotify Volume: \(next)%"
        PlaybackMonitor.shared.setSpotifyVolume(next)
    }

    @objc private func toggleSettingsClicked() {
        showingSettings.toggle()
        playerContainer.isHidden = showingSettings
        settingsContainer.isHidden = !showingSettings
        if showingSettings { syncSettingsControls() }
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        guard let event = NSApp.currentEvent else { return }
        switch event.type {
        case .leftMouseDown, .leftMouseDragged:
            isScrubbing = true
            elapsedLabel.stringValue = formatTime(sender.doubleValue)
        case .leftMouseUp:
            isScrubbing = false
            PlaybackMonitor.shared.seek(to: sender.doubleValue)
        default:
            PlaybackMonitor.shared.seek(to: sender.doubleValue)
        }
    }

    @objc private func settingsChanged() {
        let s = AppSettings.shared
        s.displayMode = (modeSegment.selectedSegment == 0) ? .compactTwoLine : .singleLine
        let widths: [CGFloat] = [150, 210, 300, 600]
        if widthSegment.selectedSegment >= 0 && widthSegment.selectedSegment < widths.count {
            s.maxWidth = widths[widthSegment.selectedSegment]
        }
        s.showTitle = (showTitleCheck.state == .on)
        s.showArtist = (showArtistCheck.state == .on)
        s.showPlayStateIcon = (showIconCheck.state == .on)
        s.hideTextWhenPaused = (hidePausedCheck.state == .on)
        if s.launchAtLogin != (launchLoginCheck.state == .on) {
            s.launchAtLogin = (launchLoginCheck.state == .on)
        }
    }
}

// MARK: - Menu Bar Renderer & AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let popoverVC = PopoverViewController()
    private var eventMonitor: Any?
    private var keyMonitor: Any?
    private var noAppNapActivity: NSObjectProtocol?
    private var lastCloseTime: CFAbsoluteTime = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent macOS App Nap from throttling popover wake latency.
        // Because SpotMenuLite has ZERO idle timers, this keeps 0.0% idle CPU and 0 wakeups
        // while allowing full system sleep.
        noAppNapActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Keep zero-polling menu bar popover instant to open"
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseUp])
            button.imagePosition = .imageLeading
        }

        popover.behavior = .applicationDefined
        popover.animates = true
        popover.contentSize = NSSize(width: 356, height: 406)
        popover.contentViewController = popoverVC
        popover.delegate = self

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingsChanged),
            name: AppSettings.changedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppResignedActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        PlaybackMonitor.shared.isPopoverOpen = { [weak self] in
            self?.popover.isShown ?? false
        }
        PlaybackMonitor.shared.onStateChange = { [weak self] state in
            self?.renderStatusItem(for: state)
            self?.popoverVC.update(with: state, popoverIsShown: self?.popover.isShown ?? false)
        }
        PlaybackMonitor.shared.start()
        renderStatusItem(for: PlaybackMonitor.shared.state)

        // Pre-warm view hierarchy and playlist cache once shortly after launch so first click is instant.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.popoverVC.prewarm()
        }
    }

    @objc private func handleAppResignedActive() {
        guard popover.isShown else { return }
        if PlaybackMonitor.shared.isSuppressingSpotify {
            return
        }
        popover.performClose(nil)
    }

    @objc private func handleSettingsChanged() {
        renderStatusItem(for: PlaybackMonitor.shared.state)
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu(sender)
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            // Debounce double-toggle if a close just occurred on the same click.
            if CFAbsoluteTimeGetCurrent() - lastCloseTime < 0.15 {
                return
            }
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
                PlaybackMonitor.shared.appBeforePopover = front
            }
            popoverVC.popoverWillOpen()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            startOutsideClickMonitor()
            popoverVC.popoverDidOpen()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        lastCloseTime = CFAbsoluteTimeGetCurrent()
        popoverVC.popoverDidClose()
        stopOutsideClickMonitor()
    }

    private func startOutsideClickMonitor() {
        stopOutsideClickMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            // Ignore clicks landing on the status bar item itself — statusItemClicked handles toggling it.
            let mouseLoc = NSEvent.mouseLocation
            if let btnWindow = self.statusItem.button?.window, btnWindow.frame.contains(mouseLoc) {
                return
            }
            self.popover.performClose(nil)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.popover.isShown {
                self.popover.performClose(nil)
                return nil
            }
            return event
        }
    }

    private func stopOutsideClickMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func showContextMenu(_ sender: NSStatusBarButton) {
        let state = PlaybackMonitor.shared.state
        let menu = NSMenu()
        if state.hasTrack {
            let header = NSMenuItem(title: "\(state.title) — \(state.artist)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: state.isPlaying ? "Pause" : "Play", action: #selector(menuPlayPause), keyEquivalent: "")
        menu.addItem(withTitle: "Next Track", action: #selector(menuNext), keyEquivalent: "")
        menu.addItem(withTitle: "Previous Track", action: #selector(menuPrev), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open Spotify", action: #selector(menuOpenSpotify), keyEquivalent: "")
        let compactItem = NSMenuItem(title: "2-Line Compact Mode", action: #selector(menuToggleCompact), keyEquivalent: "")
        compactItem.state = AppSettings.shared.displayMode == .compactTwoLine ? .on : .off
        menu.addItem(compactItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit SpotMenuLite", action: #selector(menuQuit), keyEquivalent: "q")

        for item in menu.items where item.action != nil {
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func menuPlayPause() { PlaybackMonitor.shared.togglePlayPause() }
    @objc private func menuNext() { PlaybackMonitor.shared.nextTrack() }
    @objc private func menuPrev() { PlaybackMonitor.shared.previousTrack() }
    @objc private func menuOpenSpotify() { PlaybackMonitor.shared.openActivePlayer() }
    @objc private func menuToggleCompact() {
        let s = AppSettings.shared
        s.displayMode = (s.displayMode == .compactTwoLine) ? .singleLine : .compactTwoLine
    }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    // MARK: Static Menu Bar Rendering (Only runs on actual track/setting change!)

    private func renderStatusItem(for state: TrackState) {
        guard let button = statusItem.button else { return }
        let s = AppSettings.shared

        let shouldShowText = state.hasTrack
            && (s.showTitle || s.showArtist)
            && !(s.hideTextWhenPaused && !state.isPlaying)

        let iconSymbol: String = {
            if !state.hasTrack { return "music.note" }
            if s.showPlayStateIcon {
                return state.isPlaying ? "play.fill" : "pause.fill"
            }
            return "music.note"
        }()

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let iconImage = NSImage(systemSymbolName: iconSymbol, accessibilityDescription: "Music")?
            .withSymbolConfiguration(iconConfig)
        iconImage?.isTemplate = true

        guard shouldShowText else {
            button.image = iconImage
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.imagePosition = .imageOnly
            return
        }

        let titleText = s.showTitle ? state.title : ""
        let artistText = s.showArtist ? state.artist : ""

        if s.displayMode == .compactTwoLine && !titleText.isEmpty && !artistText.isEmpty {
            let rendered = renderCompactTwoLineImage(
                icon: s.showPlayStateIcon ? iconImage : nil,
                top: titleText,
                bottom: artistText,
                maxWidth: s.maxWidth
            )
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.image = rendered
            button.imagePosition = .imageOnly
        } else {
            let combined: String
            if !artistText.isEmpty && !titleText.isEmpty {
                combined = "\(artistText) — \(titleText)"
            } else {
                combined = !titleText.isEmpty ? titleText : artistText
            }
            let truncated = truncate(combined, font: .menuBarFont(ofSize: 12.5), maxWidth: s.maxWidth)
            button.image = s.showPlayStateIcon ? iconImage : nil
            button.imagePosition = s.showPlayStateIcon ? .imageLeading : .noImage
            let prefix = s.showPlayStateIcon ? " " : ""
            button.attributedTitle = NSAttributedString(
                string: prefix + truncated,
                attributes: [.font: NSFont.menuBarFont(ofSize: 12.5)]
            )
        }
    }

    private func truncate(_ text: String, font: NSFont, maxWidth: CGFloat) -> String {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        if (text as NSString).size(withAttributes: attrs).width <= maxWidth {
            return text
        }
        var low = 0
        var high = text.count
        let chars = Array(text)
        while low < high {
            let mid = (low + high + 1) / 2
            let candidate = String(chars[0..<mid]) + "…"
            if (candidate as NSString).size(withAttributes: attrs).width <= maxWidth {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low > 0 ? String(chars[0..<low]) + "…" : "…"
    }

    private func renderCompactTwoLineImage(icon: NSImage?, top: String, bottom: String, maxWidth: CGFloat) -> NSImage {
        let topFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        let bottomFont = NSFont.systemFont(ofSize: 8.5, weight: .regular)

        let iconWidth: CGFloat = icon != nil ? 17 : 0
        let textBudget = max(60, maxWidth - iconWidth)

        let topStr = truncate(top, font: topFont, maxWidth: textBudget)
        let bottomStr = truncate(bottom, font: bottomFont, maxWidth: textBudget)

        let topAttrs: [NSAttributedString.Key: Any] = [
            .font: topFont,
            .foregroundColor: NSColor.black,
        ]
        let bottomAttrs: [NSAttributedString.Key: Any] = [
            .font: bottomFont,
            .foregroundColor: NSColor.black.withAlphaComponent(0.75),
        ]

        let topSize = (topStr as NSString).size(withAttributes: topAttrs)
        let bottomSize = (bottomStr as NSString).size(withAttributes: bottomAttrs)
        let textWidth = ceil(min(textBudget, max(topSize.width, bottomSize.width)))
        let totalWidth = ceil(iconWidth + textWidth + 2)
        let height: CGFloat = 22

        let image = NSImage(size: NSSize(width: totalWidth, height: height), flipped: false) { _ in
            if let icon {
                let sz = icon.size
                let iconRect = NSRect(
                    x: 0,
                    y: (height - sz.height) / 2.0,
                    width: sz.width,
                    height: sz.height
                )
                icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            let topX = iconWidth + max(0, floor((textWidth - topSize.width) / 2.0))
            let bottomX = iconWidth + max(0, floor((textWidth - bottomSize.width) / 2.0))
            (topStr as NSString).draw(at: NSPoint(x: topX, y: 10.5), withAttributes: topAttrs)
            (bottomStr as NSString).draw(at: NSPoint(x: bottomX, y: 0.5), withAttributes: bottomAttrs)
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
