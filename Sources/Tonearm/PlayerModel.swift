import AppKit
import Combine
import SwiftUI

@MainActor
final class PlayerModel: ObservableObject {
    enum Status: Equatable {
        case notInstalled
        case notRunning
        case notAuthorized
        case ready
    }

    @Published private(set) var status: Status = .notRunning
    @Published private(set) var playback = Playback(state: .stopped, track: nil, position: 0, volume: 50) {
        didSet {
            let old = oldValue.track, new = playback.track
            if old?.id != new?.id || old?.title != new?.title { notifier?.trackChanged(new) }
        }
    }
    /// When `playback.position` was true, used to advance the progress bar locally.
    @Published private(set) var positionDate = Date()
    @Published private(set) var artwork: NSImage?
    @Published private(set) var artworkColors: ArtworkColors?
    /// True from `openSpotify()` until Spotify answers, or 20 seconds pass.
    @Published private(set) var isLaunching = false
    /// True while macOS shows its "Tonearm wants to control Spotify" prompt. `status` is
    /// `.notAuthorized` meanwhile (never `.notRunning` while Spotify runs), so check this first.
    @Published private(set) var isAskingPermission = false
    /// True while the popover is open. Polls faster while visible. The view sets it on
    /// appear and disappear; the model also follows `popoverWindow`, because a
    /// MenuBarExtra window does not reliably call those again after the first open.
    @Published var popoverVisible = false {
        didSet { if popoverVisible != oldValue { popoverVisibilityChanged() } }
    }
    /// True while a Spotify process is running, even before it answers Apple Events.
    /// `status == .notRunning` with this true means Spotify is still starting.
    @Published private(set) var spotifyRunning = false
    /// True when "Notify on song change" is on but macOS does not allow Tonearm to post.
    /// The setting is left on; the user can allow notifications in System Settings.
    @Published private(set) var notificationsDenied = false

    /// What a model does. The app runs `.live`; snapshots show fixed state with `.preview`.
    enum Mode {
        /// Reads Spotify, follows macOS notifications, records listens, global shortcuts.
        case live
        /// Never talks to Spotify. State comes from `setPreview`.
        case preview
        /// Reads and commands go through the bridge, and nothing else: no notifications,
        /// recorder, shortcuts or network. Tests drive the lifecycle by hand.
        case test
    }

    let bridge: SpotifyBridge
    let settings: AppSettings
    private let mode: Mode
    /// False only for previews, which must never send an Apple Event.
    private var talksToSpotify: Bool { mode != .preview }
    private var observers: [Any] = []
    private var cancellables: Set<AnyCancellable> = []
    private var hotKeys: HotKeys?
    private var notifier: TrackNotifier?
    /// Records listens for Liner Notes. Live mode only.
    private let recorder: PlayRecorder?

    private var pollTimer: Timer?
    private var pollInterval: TimeInterval?
    private var fetchInFlight = false
    private var fetchQueued = false
    private var delayedRefresh: DispatchWorkItem?
    /// Bumped by every local command and every notification from Spotify. A read that
    /// started before either may predate the change, so its state is dropped and read again.
    private var stateGeneration = 0
    /// Bumped when Spotify stops. A read from a Spotify that has quit is dropped entirely.
    private var runGeneration = 0

    private var holdPositionUntil = Date.distantPast
    private var holdVolumeUntil = Date.distantPast
    private var holdStateUntil = Date.distantPast
    private var holdModesUntil = Date.distantPast
    private var seekInFlight = false
    private var queuedSeek: Double?
    private var volumeInFlight = false
    private var queuedVolume: Int?
    /// Last volume Tonearm set. Spotify often reads it back one lower.
    private var lastSentVolume: Int?
    private var launchTimeout: DispatchWorkItem?
    /// Reads scheduled after Spotify starts, until one succeeds.
    private var startupReads: [DispatchWorkItem] = []
    /// ⌃⌥P launched Spotify: start playback after the first good read.
    private var playWhenReady = false
    /// No reads until then. Spotify pauses (or stops) as it quits, and an Apple Event that
    /// reaches it mid-quit makes AppleScript launch it again.
    private var quietUntil = Date.distantPast
    /// The MenuBarExtra window. See `followWindow`.
    private weak var trackedPopoverWindow: NSWindow?

    private var artworkURL: URL?
    /// The URL whose image is in `artwork`. `artwork` keeps the old cover while a new one loads.
    private var loadedArtworkURL: URL?
    private var artworkFailure: (url: URL, date: Date)?
    private let artworkCache = ArtworkCache(limit: 10)

    /// Position corrections smaller than this are ignored while playing.
    static let driftTolerance = 0.75
    /// Seconds after Spotify launches at which to read, until a read succeeds.
    static let startupReadDelays: [TimeInterval] = [1, 3, 6]

    var track: Track? { playback.track }
    var isPlaying: Bool { playback.state == .playing }
    var shuffling: Bool { playback.shuffling }
    var repeating: Bool { playback.repeating }
    /// open.spotify.com link for the current song or episode. Nil for local files and ads.
    var trackURL: URL? { track.flatMap { SpotifyLink.webURL(for: $0.id) } }
    /// The MenuBarExtra window, once it has been shown. Use it to tell the player's own key
    /// events from those of other windows (`event.window === model.popoverWindow`).
    var popoverWindow: NSWindow? { trackedPopoverWindow }

    convenience init(bridge: SpotifyBridge = SpotifyBridge(), settings: AppSettings = .shared, live: Bool = true) {
        self.init(bridge: bridge, settings: settings, mode: live ? .live : .preview)
    }

    init(bridge: SpotifyBridge, settings: AppSettings, mode: Mode) {
        self.bridge = bridge
        self.settings = settings
        self.mode = mode
        recorder = mode == .live ? PlayRecorder.live(
            settings: settings, sink: ListenTee(store: HistoryStore.shared, listenBrainz: .shared)) : nil
        guard mode != .preview else { return }
        bridge.permissionPromptChanged = { [weak self] asking in self?.permissionPromptChanged(asking) }
        if mode == .live { startLive() }

        setSpotifyRunning(bridge.isRunning)
        if spotifyRunning {
            refresh()
            readUntilReady()
        } else {
            spotifyStopped()
        }
    }

    /// macOS notifications, ListenBrainz, global shortcuts and song notifications.
    private func startLive() {
        // Sends what was left queued for ListenBrainz last time, if it is on.
        ListenBrainzSync.shared.start()

        observers.append(SpotifyBridge.observeChanges { [weak self] update in
            Task { @MainActor in self?.notificationArrived(update) }
        })
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                        object: nil, queue: .main) { [weak self] note in
            guard Self.isSpotify(note) else { return }
            Task { @MainActor in self?.spotifyLaunched() }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                        object: nil, queue: .main) { [weak self] note in
            guard Self.isSpotify(note) else { return }
            Task { @MainActor in self?.spotifyTerminated() }
        })
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh(after: 2) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recheckIfBlocked()
                self?.checkNotifications(ask: false)
            }
        })
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                guard let window = note.object as? NSWindow else { return }
                let name = note.name
                MainActor.assumeIsolated { self?.windowEvent(window, name: name) }
            })
        }

        startExtras()
    }

    private nonisolated static func isSpotify(_ note: Notification) -> Bool {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        return app?.bundleIdentifier == SpotifyBridge.bundleID
    }

    /// Global shortcuts and song notifications, driven by settings. Live mode only.
    private func startExtras() {
        hotKeys = HotKeys { [weak self] action in
            Task { @MainActor in self?.perform(action) }
        }
        notifier = TrackNotifier(
            isEnabled: { [weak self] in self?.settings.notifyOnTrackChange ?? false },
            isPopoverVisible: { [weak self] in self?.popoverVisible ?? false }
        )
        TrackNotifier.installDelegate { [weak self] in self?.showInSpotify() }
        // The publishers fire before the value is stored, so read it again after a hop.
        settings.$globalShortcuts.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.hotKeys?.setEnabled(self.settings.globalShortcuts)
            }
        }.store(in: &cancellables)
        settings.$notifyOnTrackChange.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.checkNotifications(ask: true) }
        }.store(in: &cancellables)
    }

    /// Updates `notificationsDenied`. With `ask`, shows macOS's prompt if the user never
    /// answered it; macOS shows it only once, so this never nags. The setting stays as the
    /// user left it either way.
    private func checkNotifications(ask: Bool) {
        guard settings.notifyOnTrackChange else {
            if notificationsDenied { notificationsDenied = false }
            return
        }
        TrackNotifier.authorization { [weak self] auth in
            guard let self else { return }
            if ask, auth == .notDetermined {
                TrackNotifier.requestAuthorization { [weak self] _ in self?.checkNotifications(ask: false) }
                return
            }
            let denied = TrackNotifier.isBlocked(settingOn: self.settings.notifyOnTrackChange, authorization: auth)
            if denied != self.notificationsDenied { self.notificationsDenied = denied }
        }
    }

    /// Opens System Settings at Notifications, where the user can allow Tonearm again.
    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let links = ["x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)",
                     "x-apple.systempreferences:com.apple.preference.notifications"]
        for link in links {
            if let url = URL(string: link), NSWorkspace.shared.open(url) { return }
        }
    }

    private func permissionPromptChanged(_ asking: Bool) {
        let asking = asking && spotifyRunning
        if isAskingPermission != asking { isAskingPermission = asking }
        // Spotify is running and the answer is pending: not ready, but not "not running" either.
        if asking, status != .ready { status = .notAuthorized }
    }

    private func perform(_ action: HotKeys.Action) {
        switch action {
        case .playPause:
            if status == .ready {
                playPause()
            } else if !spotifyRunning {
                // Start Spotify in the background, then play.
                playWhenReady = true
                launchSpotify(activate: false)
            } else if status == .notRunning {
                // Spotify is still starting.
                playWhenReady = true
            }
        case .next: next()
        case .previous: previous()
        }
    }

    // MARK: Popover window

    /// Tells the model which window shows the player. Optional: the model also finds the
    /// MenuBarExtra window on its own (see `isPopoverWindow`). Call it from the view that
    /// lives in the window, for example when it moves to a window.
    func attachPopoverWindow(_ window: NSWindow?) {
        guard let window else { return }
        trackedPopoverWindow = window
        followWindow()
    }

    /// The MenuBarExtra window is created by SwiftUI itself. That rules out the status
    /// item's window (AppKit), the welcome window (Tonearm) and update windows (Sparkle).
    /// Pure, for tests.
    nonisolated static func isPopoverWindow(className: String, classBundleID: String?,
                                            identifier: String? = nil) -> Bool {
        guard !className.contains("StatusBar"), !LinerNotesWindow.isLinerNotes(identifier: identifier) else {
            return false
        }
        return className.contains("MenuBarExtra") || classBundleID == "com.apple.SwiftUI"
    }

    private static func isPopoverWindow(_ window: NSWindow) -> Bool {
        !LinerNotesWindow.owns(window)
            && isPopoverWindow(className: window.className, classBundleID: Bundle(for: type(of: window)).bundleIdentifier,
                               identifier: window.identifier?.rawValue)
    }

    /// Follows key, occlusion and close events of the one popover window; other windows are
    /// ignored. The window is (re)learned when it becomes key, in case SwiftUI makes a new one.
    private func windowEvent(_ window: NSWindow, name: Notification.Name) {
        if name == NSWindow.didBecomeKeyNotification, window !== trackedPopoverWindow,
           Self.isPopoverWindow(window) {
            trackedPopoverWindow = window
        }
        guard window === trackedPopoverWindow else { return }
        if name == NSWindow.willCloseNotification {
            if popoverVisible { popoverVisible = false }
            return
        }
        // Look now, and again once an order-in or fade-out animation has finished.
        followWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            MainActor.assumeIsolated { self?.followWindow() }
        }
    }

    private func followWindow() {
        guard let window = trackedPopoverWindow else { return }
        let visible = window.isVisible && window.alphaValue > 0 && window.occlusionState.contains(.visible)
        if visible != popoverVisible { popoverVisible = visible }
    }

    // MARK: Position

    private var clock: PositionClock {
        PositionClock(position: playback.position, date: positionDate, isPlaying: isPlaying,
                      duration: track?.duration)
    }

    /// Current position, advanced by wall-clock time while playing.
    func position(at date: Date) -> Double { clock.position(at: date) }

    // MARK: Updates

    /// Reads everything from Spotify once. Every read goes through here. During the quiet
    /// period after a pause or stop it waits until the period ends instead.
    func refresh() {
        guard talksToSpotify else { return }
        guard spotifyRunning else { return spotifyStopped() }
        let wait = quietUntil.timeIntervalSinceNow
        if wait > 0 { return scheduleRefresh(after: wait + 0.05) }
        if fetchInFlight { fetchQueued = true; return }
        fetchInFlight = true
        delayedRefresh?.cancel()
        delayedRefresh = nil
        let generation = stateGeneration, run = runGeneration
        bridge.fetch { [weak self] result, readAt in
            guard let self else { return }
            self.fetchInFlight = false
            if run == self.runGeneration {
                self.fetched(result, readAt: readAt, generation: generation)
            } else if self.spotifyRunning {
                // Spotify quit and started again while this read ran. Read the new one.
                self.fetchQueued = true
            }
            if self.fetchQueued {
                self.fetchQueued = false
                self.refresh()
            }
            self.updatePolling()
        }
    }

    /// One refresh after `delay`, replacing any already scheduled.
    private func scheduleRefresh(after delay: TimeInterval) {
        delayedRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        delayedRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fetched(_ result: Result<Playback, BridgeError>, readAt: Date, generation: Int) {
        guard spotifyRunning else { return }
        switch result {
        case .success(let p):
            status = .ready
            endLaunch()
            cancelStartupReads()
            // A command or a notification came while this fetch ran; its answer may predate it.
            guard generation == stateGeneration else { fetchQueued = true; return }
            merge(state: p.state, track: p.track, reportedPosition: p.position, volume: p.volume,
                  modes: (p.shuffling, p.repeating), at: readAt, fromNotification: false)
            loadArtwork(p.track?.artworkURL)
            if playWhenReady {
                playWhenReady = false
                if p.state != .playing { startPlayback() }
            }
        case .failure(.notAuthorized):
            status = .notAuthorized
            // Do not start playing later, out of the blue, once access is granted.
            playWhenReady = false
        case .failure(.notRunning):
            // Spotify quit mid-call, or is still starting. The terminate notification handles a real quit.
            if !bridge.isRunning { spotifyTerminated() }
        case .failure:
            // Transient (timeout, no current track, Spotify busy). Keep the last good state.
            // While Spotify starts, `readUntilReady` tries again.
            break
        }
    }

    /// Internal for tests.
    func notificationArrived(_ update: NowPlayingUpdate?) {
        guard talksToSpotify else { return }
        if !spotifyRunning {
            guard bridge.isRunning else { return }
            setSpotifyRunning(true)
        }
        // A read already under way may have sampled Spotify before this change.
        if update != nil { stateGeneration += 1 }
        if let update, status == .ready {
            var track = update.track
            if track?.id == playback.track?.id { track?.artworkURL = playback.track?.artworkURL }
            merge(state: update.state, track: track, reportedPosition: update.position, volume: nil,
                  modes: nil, at: Date(), fromNotification: true)
        }
        // One AppleScript read for artwork, volume and the exact position. Spotify pauses
        // when it quits, and an Apple Event that reaches it mid-quit makes AppleScript
        // relaunch it. So after a pause or stop every read waits (see `refresh`) until a
        // quit would be visible; the terminate notification then cancels it.
        quietUntil = PollPolicy.quietUntil(after: update?.state, now: Date(), current: quietUntil)
        refresh()
        updatePolling()
    }

    /// Applies new state from Spotify without undoing recent local changes.
    private func merge(state reportedState: PlayState, track: Track?, reportedPosition: Double?, volume: Int?,
                       modes: (shuffling: Bool, repeating: Bool)?, at readAt: Date, fromNotification: Bool) {
        let now = Date()
        let sameTrack = track?.id == playback.track?.id
        // Spotify posts its notification after a change, so it settles play/pause at once.
        // A read that started right after play/pause can still see the old state.
        if fromNotification { holdStateUntil = .distantPast }
        let state = sameTrack && now < holdStateUntil ? playback.state : reportedState
        let playing = state == .playing
        var next = playback
        next.state = state
        next.track = track

        let newClock: PositionClock
        if !sameTrack {
            newClock = PositionClock(position: max(0, reportedPosition ?? 0), date: readAt, isPlaying: playing,
                                     duration: track?.duration)
        } else if let reported = reportedPosition, now >= holdPositionUntil, state == reportedState {
            newClock = clock.reconciled(reported: reported, at: readAt, isPlaying: playing,
                                        tolerance: Self.driftTolerance)
        } else {
            // Recently seeked, held state, or no position given: keep the local playhead,
            // re-anchor on a state change.
            newClock = clock.reconciled(reported: clock.position(at: now), at: now, isPlaying: playing,
                                        tolerance: .infinity)
        }
        next.position = newClock.position
        if let volume, now >= holdVolumeUntil, !volumeInFlight, queuedVolume == nil {
            let shown = PlayerMath.volumeToShow(reported: volume, local: playback.volume, lastSent: lastSentVolume)
            if shown != lastSentVolume { lastSentVolume = nil }
            next.volume = shown
        }
        if let modes, now >= holdModesUntil {
            next.shuffling = modes.shuffling
            next.repeating = modes.repeating
        }
        if next != playback { playback = next }
        if newClock.date != positionDate { positionDate = newClock.date }
        recordPlayback()
    }

    private func recordPlayback() {
        recorder?.observe(track: track, playing: isPlaying, position: position(at: Date()))
    }

    private func updatePolling() {
        let interval = talksToSpotify
            ? PollPolicy.interval(spotifyRunning: spotifyRunning, windowOpen: popoverVisible,
                                  playing: isPlaying, ready: status == .ready)
            : nil
        guard interval != pollInterval else { return }
        pollTimer?.invalidate()
        pollTimer = nil
        pollInterval = interval
        guard let interval else { return }
        // A timer holds only its block, so it would outlive the model and wake the app for
        // nothing. It ends itself instead.
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] fired in
            guard let self else { return fired.invalidate() }
            Task { @MainActor in self.refresh() }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    /// The poll timer, for tests.
    var pollTimerForTesting: Timer? { pollTimer }

    private func popoverVisibilityChanged() {
        guard talksToSpotify else { return }
        if popoverVisible {
            if spotifyRunning { refresh() } else { spotifyStopped() }
        }
        updatePolling()
    }

    private func recheckIfBlocked() {
        if status == .notAuthorized || !spotifyRunning { refresh() }
    }

    // MARK: Spotify lifecycle

    private func setSpotifyRunning(_ running: Bool) {
        if spotifyRunning != running { spotifyRunning = running }
    }

    /// Internal for tests.
    func spotifyLaunched() {
        setSpotifyRunning(true)
        quietUntil = .distantPast
        if status == .notInstalled { status = .notRunning }
        updatePolling()
        readUntilReady()
    }

    /// Spotify answers Apple Events a while after its process starts. Reads a few times
    /// until one succeeds, so the player does not wait for the next song change.
    private func readUntilReady() {
        cancelStartupReads()
        startupReads = Self.startupReadDelays.map { delay in
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.spotifyRunning, self.status != .ready else { return }
                    self.refresh()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    private func cancelStartupReads() {
        startupReads.forEach { $0.cancel() }
        startupReads = []
    }

    /// Internal for tests.
    func spotifyTerminated() {
        setSpotifyRunning(bridge.isRunning)
        guard !spotifyRunning else { return }
        // Spotify quit before it answered, so it is no longer starting.
        endLaunch()
        spotifyStopped()
    }

    private func endLaunch() {
        launchTimeout?.cancel()
        launchTimeout = nil
        if isLaunching { isLaunching = false }
    }

    /// Resets to the idle state. Never sends Apple Events.
    private func spotifyStopped() {
        setSpotifyRunning(false)
        if isAskingPermission { isAskingPermission = false }
        runGeneration += 1
        fetchQueued = false
        playWhenReady = false
        quietUntil = .distantPast
        cancelStartupReads()
        delayedRefresh?.cancel()
        delayedRefresh = nil
        let idle: Status = bridge.isInstalled ? .notRunning : .notInstalled
        if status != idle { status = idle }
        let empty = Playback(state: .stopped, track: nil, position: 0, volume: playback.volume)
        if playback != empty { playback = empty }
        artworkURL = nil
        loadedArtworkURL = nil
        if artwork != nil { artwork = nil }
        if artworkColors != nil { artworkColors = nil }
        recordPlayback()
        updatePolling()
    }

    // MARK: Artwork

    private func loadArtwork(_ url: URL?) {
        guard url != artworkURL else {
            // Same cover as before, e.g. the next song on the same album.
            if url == nil || loadedArtworkURL == url { artworkSettled(url, image: artwork) }
            return
        }
        artworkURL = url
        guard let url else {
            setArtwork(nil, colors: nil, for: nil)
            return
        }
        if let hit = artworkCache[url] {
            setArtwork(hit.image, colors: hit.colors, for: url)
            return
        }
        if let failure = artworkFailure, failure.url == url, Date().timeIntervalSince(failure.date) < 30 {
            // Failed a moment ago. Leave `artworkURL` unset so a later read tries again.
            artworkURL = nil
            setArtwork(nil, colors: nil, for: url)
            return
        }
        // Keep the old cover until the new one arrives, so it does not flash empty.
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            let data = ok ? data : nil
            // Decode and pick colors here, off the main thread.
            let image = data.flatMap(NSImage.init(data:))
            let colors = data.flatMap(ArtworkColors.init(data:))
            Task { @MainActor [weak self] in
                guard let self, self.artworkURL == url else { return }
                if let image {
                    self.artworkCache[url] = ArtworkCache.Entry(image: image, colors: colors)
                    // Kept beside the history, so Liner Notes shows it without fetching it again.
                    if self.recorder != nil, self.settings.recordHistory, let data {
                        HistoryStore.shared.covers.save(data, for: url.absoluteString)
                    }
                } else {
                    // Try again on a later read instead of never.
                    self.artworkFailure = (url, Date())
                    self.artworkURL = nil
                }
                self.setArtwork(image, colors: colors, for: url)
            }
        }.resume()
    }

    private func setArtwork(_ image: NSImage?, colors: ArtworkColors?, for url: URL?) {
        loadedArtworkURL = image == nil ? nil : url
        if artwork !== image { artwork = image }
        let colors = image == nil ? nil : colors
        if artworkColors != colors { artworkColors = colors }
        artworkSettled(url, image: image)
    }

    /// Hands the cover to the notifier once it is known for the current song.
    private func artworkSettled(_ url: URL?, image: NSImage?) {
        guard let track, track.artworkURL == url else { return }
        notifier?.artworkReady(image, trackID: track.id)
    }

    // MARK: Commands

    /// Every command goes through here. A preview never reaches Spotify: `swift test` on a
    /// Mac with Spotify open used to seek and change its volume.
    private func send(_ command: SpotifyBridge.Command, then done: @escaping () -> Void) {
        guard talksToSpotify else { return done() }
        bridge.send(command, then: done)
    }

    func playPause() {
        guard status == .ready else { return }
        let now = Date()
        playback.position = position(at: now)
        positionDate = now
        playback.state = isPlaying ? .paused : .playing
        holdStateUntil = now.addingTimeInterval(1.5)
        stateGeneration += 1
        send(.playPause) { [weak self] in self?.refresh() }
        updatePolling()
    }

    /// Starts playback (never pauses). Used after ⌃⌥P launched Spotify.
    private func startPlayback() {
        stateGeneration += 1
        send(.play) { [weak self] in self?.refresh() }
    }

    func next() {
        guard status == .ready else { return }
        stateGeneration += 1
        send(.next) { [weak self] in self?.refresh() }
    }

    func previous() {
        guard status == .ready else { return }
        stateGeneration += 1
        send(.previous) { [weak self] in self?.refresh() }
    }

    func toggleShuffle() {
        guard status == .ready else { return }
        playback.shuffling.toggle()
        sendMode(.shuffle(playback.shuffling))
    }

    func toggleRepeat() {
        guard status == .ready else { return }
        playback.repeating.toggle()
        sendMode(.repeating(playback.repeating))
    }

    /// Shows the new shuffle or repeat value at once; reads ignore Spotify's until it caught up.
    private func sendMode(_ command: SpotifyBridge.Command) {
        holdModesUntil = Date().addingTimeInterval(5)
        send(command) { [weak self] in
            guard let self else { return }
            self.holdModesUntil = Date().addingTimeInterval(1)
            self.refresh()
        }
    }

    /// Moves the playhead now and tells Spotify. Rapid calls coalesce: one send in flight, last value wins.
    func seek(to seconds: Double) {
        guard status == .ready, let track else { return }
        let s = PlayerMath.clampPosition(seconds, duration: track.duration)
        playback.position = s
        positionDate = Date()
        holdPositionUntil = Date().addingTimeInterval(1.5)
        stateGeneration += 1
        queuedSeek = s
        sendQueuedSeek()
        recordPlayback()
    }

    /// Jumps forward (positive) or back (negative) from the current position.
    func seek(by seconds: Double) {
        guard status == .ready, track != nil else { return }
        seek(to: position(at: Date()) + seconds)
    }

    private func sendQueuedSeek() {
        guard !seekInFlight, let s = queuedSeek else { return }
        queuedSeek = nil
        seekInFlight = true
        send(.seek(s)) { [weak self] in
            guard let self else { return }
            self.seekInFlight = false
            self.holdPositionUntil = Date().addingTimeInterval(1)
            self.sendQueuedSeek()
        }
    }

    /// Sets the volume (0...100) now and tells Spotify. Rapid calls coalesce: one send in flight,
    /// last value wins. Volume read back from Spotify is ignored for a second after a change.
    func setVolume(_ v: Int) {
        guard status == .ready else { return }
        let v = SpotifyBridge.clampVolume(v)
        holdVolumeUntil = Date().addingTimeInterval(1)
        if v == playback.volume && !volumeInFlight && queuedVolume == nil { return }
        playback.volume = v
        queuedVolume = v
        sendQueuedVolume()
    }

    /// Adds `delta` to the volume, clamped to 0...100.
    func changeVolume(by delta: Int) {
        setVolume(playback.volume + delta)
    }

    private func sendQueuedVolume() {
        guard !volumeInFlight, let v = queuedVolume else { return }
        queuedVolume = nil
        volumeInFlight = true
        lastSentVolume = v
        send(.volume(v)) { [weak self] in
            guard let self else { return }
            self.volumeInFlight = false
            self.holdVolumeUntil = Date().addingTimeInterval(1)
            self.sendQueuedVolume()
        }
    }

    /// Launches Spotify in the background without taking focus. If it is already running
    /// (still starting, say), brings it to the front instead, so the button always does something.
    func openSpotify() {
        guard talksToSpotify else { return }
        launchSpotify(activate: spotifyRunning)
    }

    /// Brings Spotify to the front, opening its window. Launches it if it is not running.
    func showInSpotify() {
        guard talksToSpotify else { return }
        launchSpotify(activate: true)
    }

    private func launchSpotify(activate: Bool) {
        if !spotifyRunning {
            isLaunching = true
            launchTimeout?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.endLaunch()
                    self?.playWhenReady = false
                }
            }
            launchTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
        }
        bridge.launch(activate: activate) { [weak self] ok in
            guard let self, !ok, !self.spotifyRunning else { return }
            self.endLaunch()
            self.spotifyStopped()
        }
    }

    /// Puts the open.spotify.com link of the current song on the clipboard.
    /// Returns false, and leaves the clipboard alone, for local files, ads and no song.
    @discardableResult
    func copyTrackLink() -> Bool {
        guard let url = trackURL else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
        pasteboard.setString(url.absoluteString, forType: .URL)
        return true
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Asks macOS for Automation access to Spotify (shows the prompt if the user has not
    /// answered yet), then refreshes. macOS never asks twice, so after a denial this opens
    /// the Automation pane in System Settings instead.
    func requestPermission() {
        guard talksToSpotify else { return }
        guard spotifyRunning else { return refresh() }
        bridge.checkPermission(ask: true) { [weak self] permission in
            guard let self else { return }
            switch permission {
            case .denied:
                self.status = .notAuthorized
                self.openAutomationSettings()
            case .notRunning:
                self.spotifyTerminated()
            case .granted, .needsConsent, .unknown:
                self.refresh()
            }
        }
    }

    /// Used by the snapshot renderer: the state while the permission prompt is open.
    func setPreviewAskingPermission() {
        status = .notAuthorized
        isAskingPermission = true
    }

    /// Used by the snapshot renderer and previews.
    func setPreview(_ playback: Playback, artwork: NSImage?) {
        status = .ready
        isAskingPermission = false
        self.playback = playback
        self.positionDate = Date()
        self.artwork = artwork
        self.artworkColors = artwork.flatMap(ArtworkColors.init(image:))
    }
}

/// Pure helpers for the model, kept apart for tests.
enum PlayerMath {
    /// Clamps a seek target to 0...duration. A duration of 0 means unknown: no upper bound.
    static func clampPosition(_ seconds: Double, duration: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        var s = max(0, seconds)
        if duration > 0 { s = min(s, duration) }
        return s
    }

    /// The volume to show after Spotify reported `reported`. Spotify often reads a volume
    /// back one lower than it was set to; keep ours then, so the bar does not twitch.
    static func volumeToShow(reported: Int, local: Int, lastSent: Int?) -> Int {
        let reported = SpotifyBridge.clampVolume(reported)
        if let lastSent, local == lastSent, abs(reported - lastSent) <= 1 { return local }
        return reported
    }
}

/// How often to read from Spotify. Spotify's own notification keeps the menu bar label
/// current, so with the popover closed a paused player is never read and a playing one only
/// rarely, as a fallback for a missed notification. Pure, for tests.
enum PollPolicy {
    static let openPlaying: TimeInterval = 2
    static let openIdle: TimeInterval = 5
    static let closedPlaying: TimeInterval = 30

    /// Seconds without reads after Spotify reports a pause or stop.
    static let quietPeriod: TimeInterval = 2

    /// The end of the quiet period after a notification with `state`. A pause or stop
    /// starts one; playing shows Spotify is not quitting and ends it.
    static func quietUntil(after state: PlayState?, now: Date, current: Date) -> Date {
        switch state {
        case .playing: return .distantPast
        case .paused, .stopped: return now.addingTimeInterval(quietPeriod)
        case nil: return current
        }
    }

    /// Seconds between reads, or nil for none.
    static func interval(spotifyRunning: Bool, windowOpen: Bool, playing: Bool, ready: Bool) -> TimeInterval? {
        guard spotifyRunning else { return nil }
        let playing = playing && ready
        if windowOpen { return playing ? openPlaying : openIdle }
        return playing ? closedPlaying : nil
    }
}

/// Last few covers and their colors, keyed by URL.
@MainActor
final class ArtworkCache {
    struct Entry {
        var image: NSImage
        var colors: ArtworkColors?
    }

    private let limit: Int
    private var entries: [URL: Entry] = [:]
    private var order: [URL] = []

    init(limit: Int) { self.limit = limit }

    subscript(url: URL) -> Entry? {
        get {
            guard let e = entries[url] else { return nil }
            order.removeAll { $0 == url }
            order.append(url)
            return e
        }
        set {
            order.removeAll { $0 == url }
            entries[url] = newValue
            guard newValue != nil else { return }
            order.append(url)
            while order.count > limit { entries[order.removeFirst()] = nil }
        }
    }

    var count: Int { entries.count }
}
