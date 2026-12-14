//
//  SuperimposeManager.swift
//  Handles background media (superimpose) playback and settings.
//
//  The background source can be a local video file (looped, muted), a
//  still image, or another app's window captured live with
//  ScreenCaptureKit (e.g. super-imposer's EARTH (demo) window). The
//  chosen file and the keying settings are persisted in
//  UserDefaults (the file as a security-scoped bookmark) and restored on
//  the next launch, so the background does not have to be picked again
//  every time.
//

import Foundation
import SpriteKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import CoreMedia
import VideoToolbox

final class SuperimposeManager: NSObject {
    enum VideoBrightness: String, CaseIterable, Codable {
        case high, medium, low

        var level: CGFloat {
            switch self {
            case .high: return 1.0
            case .medium: return 0.6
            case .low: return 0.3
            }
        }

        var menuTitle: String {
            switch self {
            case .high: return "High (100%)"
            case .medium: return "Medium (60%)"
            case .low: return "Low (30%)"
            }
        }
    }

    /// What kind of file can serve as the superimpose background.
    enum BackgroundSourceKind {
        case video
        case image
        case windowCapture
    }

    /// A capturable window, as offered in the picker.
    struct CaptureWindowInfo {
        let windowID: CGWindowID
        let title: String
        let appName: String
        var displayName: String {
            appName.isEmpty ? title : "\(appName) — \(title)"
        }
    }

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp"
    ]

    /// Classify a file URL as a usable background source, if it is one.
    /// Extension-based on purpose: it is also used to decide whether a
    /// drag-and-drop payload should be accepted before any file is read.
    static func sourceKind(for url: URL) -> BackgroundSourceKind? {
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        if imageExtensions.contains(ext) { return .image }
        // Fall back to the declared type for less common extensions
        // (e.g. .qt, .jp2) that AVFoundation / ImageIO can still open.
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            if type.conforms(to: .image) { return .image }
        }
        return nil
    }

    struct Settings: Codable, Equatable {
        var enabled: Bool = false
        var threshold: Float = 0.03
        var softness: Float = 0.04
        var alpha: Float = 1.0
        var videoScale: Float = 1.0  // Scale factor for the background (1.0 = 100% of emulator screen)
        var videoBrightness: VideoBrightness = .high
        var bookmarkedURLData: Data? = nil
    }

    private static let settingsDefaultsKey = "SuperimposeSettings.v1"

    private(set) var settings = Settings()
    private(set) var currentSourceKind: BackgroundSourceKind?

    private var player: AVPlayer?
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private(set) var videoNode: SKVideoNode?
    private(set) var imageNode: SKSpriteNode?
    private weak var scene: SKScene?

    /// Width / height of the current background source, once known.
    /// Used to fit the background inside the guest screen area without
    /// distorting it.
    private var sourceAspect: CGFloat?
    /// URL we currently hold security-scoped access to, if any.
    private var scopedAccessURL: URL?
    private var didAttemptRestore = false
    /// Live window capture (SCStream / SCWindow on macOS 12.3+).
    private var captureStream: Any?
    private var captureWindow: Any?
    private(set) var captureWindowTitle: String?
    private let captureQueue = DispatchQueue(label: "MPX68K.SuperimposeCapture")
    private var captureFrameInFlight = false

    /// The node currently showing the background, whichever kind it is.
    var backgroundNode: SKNode? { videoNode ?? imageNode }
    var hasBackground: Bool { backgroundNode != nil }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.settingsDefaultsKey),
           let restored = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = restored
        }
    }

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsDefaultsKey)
        }
    }

    func attach(to scene: SKScene) {
        self.scene = scene
        if let node = backgroundNode {
            if node.parent == nil {
                node.zPosition = -10
                node.position = .zero
                scene.addChild(node)
            }
            adjustBackgroundScale(matching: nil)
        } else {
            restoreBackgroundIfNeeded()
        }
    }

    /// Reopen the background file chosen in a previous session.
    private func restoreBackgroundIfNeeded() {
        guard !didAttemptRestore else { return }
        didAttemptRestore = true
        guard let bookmark = settings.bookmarkedURLData else { return }
        var isStale = false
        do {
            let url: URL
            do {
                url = try URL(resolvingBookmarkData: bookmark,
                              options: .withSecurityScope,
                              relativeTo: nil,
                              bookmarkDataIsStale: &isStale)
            } catch {
                // Plain (non-security-scoped) bookmark, e.g. saved by an
                // unsandboxed debug build.
                url = try URL(resolvingBookmarkData: bookmark,
                              options: [],
                              relativeTo: nil,
                              bookmarkDataIsStale: &isStale)
            }
            errorLog("Restoring background media: \(url.lastPathComponent)", category: .ui)
            loadBackground(url: url)
            if isStale {
                // Refresh the bookmark so the next launch resolves cleanly.
                rememberBackground(url: url)
            }
        } catch {
            errorLog("Could not restore background media", error: error, category: .ui)
            settings.bookmarkedURLData = nil
            persistSettings()
        }
    }

    /// Remember `url` as the background to restore next launch.
    /// Security-scoped access to the URL is taken over by the manager and
    /// held until the background is replaced or removed.
    private func rememberBackground(url: URL) {
        let started = url.startAccessingSecurityScopedResource()
        do {
            settings.bookmarkedURLData = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
        } catch {
            // App-scope bookmarks need the sandbox entitlement; fall back
            // to a plain bookmark so unsandboxed builds still restore.
            do {
                settings.bookmarkedURLData = try url.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil)
            } catch {
                errorLog("Could not bookmark background media", error: error, category: .ui)
                settings.bookmarkedURLData = nil
            }
        }
        persistSettings()
        if started {
            if let previous = scopedAccessURL, previous != url {
                previous.stopAccessingSecurityScopedResource()
            }
            scopedAccessURL = url
        }
    }

    /// Load a video or still image file as the superimpose background.
    func loadBackground(url: URL) {
        switch Self.sourceKind(for: url) {
        case .video:
            rememberBackground(url: url)
            loadVideoDirect(url: url)
        case .image:
            loadImage(url: url)
        case .windowCapture, nil:
            errorLog("Unsupported background media: \(url.lastPathComponent)", category: .ui)
        }
    }

    func loadVideo(url: URL) throws {
        errorLog("Loading background video: \(url.lastPathComponent)", category: .ui)
        rememberBackground(url: url)
        loadVideoDirect(url: url)
    }

    // Simple loader using AVPlayer + SKVideoNode with proper setup
    func loadVideoDirect(url: URL) {
        errorLog("loadVideoDirect called for: \(url.lastPathComponent)", category: .ui)

        DispatchQueue.main.async {
            // Clean up existing resources
            self.removeCurrentNode()
            self.currentSourceKind = .video
            self.sourceAspect = nil

            // Create AVPlayer for proper control. Security-scoped access
            // is held by rememberBackground(url:) for the whole session,
            // so playback is not cut off when a panel grant expires.
            let player = AVPlayer(url: url)
            player.isMuted = true
            self.player = player

            if let currentItem = player.currentItem {
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: currentItem,
                    queue: .main
                ) { notification in
                    if let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error {
                        errorLog("Video playback failed: \(error)", category: .ui)
                    }
                }
            }

            // Setup looping
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { _ in
                player.seek(to: .zero)
                player.play()
            }

            // Learn the video's aspect ratio so it can be fitted into the
            // guest screen area instead of being stretched to fill it.
            let asset = player.currentItem?.asset
            asset?.loadValuesAsynchronously(forKeys: ["tracks"]) { [weak self] in
                guard let self, self.player === player,
                      let track = asset?.tracks(withMediaType: .video).first else { return }
                let size = track.naturalSize.applying(track.preferredTransform)
                let width = abs(size.width)
                let height = abs(size.height)
                guard width > 0, height > 0 else { return }
                DispatchQueue.main.async {
                    self.sourceAspect = width / height
                    self.adjustBackgroundScale(matching: nil)
                }
            }

            // Monitor player status first
            player.addObserver(self, forKeyPath: "status", options: [.new], context: nil)

            if player.status == .readyToPlay {
                self.createAndAddVideoNode(player: player)
            } else {
                errorLog("Waiting for player to be ready...", category: .ui)
            }
        }
    }

    /// Load a still image as the background. The image is decoded off the
    /// main queue (downsampled to at most 2048 px on its long side) and
    /// only replaces the current background once decoding has succeeded,
    /// so picking a broken file keeps the previous background.
    func loadImage(url: URL) {
        errorLog("Loading background image: \(url.lastPathComponent)", category: .ui)
        let started = url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async {
            let image = Self.decodeImage(at: url)
            DispatchQueue.main.async {
                guard let image else {
                    errorLog("Could not decode background image: \(url.lastPathComponent)", category: .ui)
                    if started { url.stopAccessingSecurityScopedResource() }
                    return
                }
                self.rememberBackground(url: url)
                if started {
                    // The image is fully decoded and rememberBackground
                    // took its own access; balance the one taken above.
                    url.stopAccessingSecurityScopedResource()
                }
                self.removeCurrentNode()
                self.currentSourceKind = .image
                self.sourceAspect = CGFloat(image.width) / CGFloat(max(image.height, 1))

                let node = SKSpriteNode(texture: SKTexture(cgImage: image))
                node.zPosition = -10
                node.position = .zero
                node.alpha = self.settings.videoBrightness.level
                node.isHidden = !self.settings.enabled
                self.imageNode = node
                if let scene = self.scene {
                    scene.addChild(node)
                }
                self.adjustBackgroundScale(matching: nil)
                errorLog("Background image set: \(url.lastPathComponent)", category: .ui)
            }
        }
    }

    private static func decodeImage(at url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Remove the current background node and player, keeping settings.
    private func removeCurrentNode() {
        stopWindowCapture()
        captureWindow = nil
        captureWindowTitle = nil
        if let player = player {
            player.removeObserver(self, forKeyPath: "status")
        }
        NotificationCenter.default.removeObserver(self)
        player?.pause()
        videoNode?.removeFromParent()
        videoNode = nil
        imageNode?.removeFromParent()
        imageNode = nil
        player = nil
        queuePlayer = nil
        looper = nil
        currentSourceKind = nil
        sourceAspect = nil
    }

    /// Remove the background entirely, including the persisted choice.
    func removeBackground() {
        removeCurrentNode()
        if let scoped = scopedAccessURL {
            scoped.stopAccessingSecurityScopedResource()
            scopedAccessURL = nil
        }
        settings.bookmarkedURLData = nil
        persistSettings()
    }

    func removeVideo() { removeBackground() }

    private func createAndAddVideoNode(player: AVPlayer) {
        DispatchQueue.main.async {
            guard self.player === player, self.videoNode == nil else { return }
            let videoNode = SKVideoNode(avPlayer: player)
            videoNode.zPosition = -10
            videoNode.position = .zero
            videoNode.alpha = self.settings.videoBrightness.level
            videoNode.isHidden = !self.settings.enabled
            self.videoNode = videoNode

            if let scene = self.scene {
                scene.addChild(videoNode)
                if self.settings.enabled {
                    videoNode.play()
                }
                errorLog("Added video node to scene", category: .ui)
                self.adjustBackgroundScale(matching: nil)
            } else {
                errorLog("WARNING: No scene attached for video node", category: .ui)
            }
        }
    }

    // KVO observer for player status
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "status" {
            if let player = object as? AVPlayer {
                switch player.status {
                case .readyToPlay:
                    errorLog("Video player ready to play", category: .ui)
                    if videoNode == nil {
                        createAndAddVideoNode(player: player)
                    }
                case .failed:
                    if let error = player.error {
                        errorLog("Video player failed: \(error)", category: .ui)
                    }
                case .unknown:
                    errorLog("Video player status unknown", category: .ui)
                @unknown default:
                    errorLog("Video player status unknown default", category: .ui)
                }
            }
        }
    }

    func play() {
        if currentSourceKind == .windowCapture {
            startWindowCaptureIfNeeded()
            return
        }
        guard currentSourceKind == .video else { return }
        if let node = videoNode {
            node.play()
        } else {
            player?.play()
        }
    }

    func pause() {
        if currentSourceKind == .windowCapture {
            stopWindowCapture()
            return
        }
        guard currentSourceKind == .video else { return }
        if let node = videoNode {
            node.pause()
        } else {
            player?.pause()
        }
    }

    func setEnabled(_ on: Bool) {
        settings.enabled = on
        persistSettings()
        backgroundNode?.isHidden = !on
        if on {
            play()
        } else {
            pause()
        }
    }
    func setThreshold(_ v: Float) {
        settings.threshold = max(0, min(0.2, v))
        persistSettings()
    }
    func setSoftness(_ v: Float) {
        settings.softness = max(0, min(0.2, v))
        persistSettings()
    }
    func setAlpha(_ v: Float) {
        settings.alpha = max(0, min(1, v))
        persistSettings()
    }

    /// Background sizes offered in the menu, as a fraction of the
    /// guest screen area. 100% fills the guest screen; 80% is the
    /// smaller size earlier versions always used.
    static let backgroundScaleOptions: [Float] = [0.8, 1.0]

    func setBackgroundScale(_ scale: Float) {
        settings.videoScale = max(0.1, min(1.0, scale))
        persistSettings()
        adjustBackgroundScale(matching: nil)
    }

    // The scene background is black, so lowering the node's alpha dims it.
    func setVideoBrightness(_ b: VideoBrightness) {
        settings.videoBrightness = b
        persistSettings()
        backgroundNode?.alpha = b.level
    }

    /// Fit the background inside the guest screen area (scaled by
    /// `videoScale`), preserving the source aspect ratio when known.
    /// Until a video's aspect is known it fills the area as before.
    func adjustBackgroundScale(matching sprite: SKSpriteNode?) {
        guard let scene = scene, backgroundNode != nil else { return }

        let box: CGSize
        if let sp = sprite {
            box = CGSize(width: sp.size.width * CGFloat(settings.videoScale),
                         height: sp.size.height * CGFloat(settings.videoScale))
            backgroundNode?.position = sp.position
            backgroundNode?.zRotation = sp.zRotation
            backgroundNode?.xScale = sp.xScale
            backgroundNode?.yScale = sp.yScale
        } else {
            // Fallback: a reasonable emulator screen size (4:3 aspect ratio)
            let emulatorAspect: CGFloat = 640.0 / 480.0
            let sceneAspect = scene.size.width / scene.size.height
            let fitted: CGSize
            if emulatorAspect > sceneAspect {
                fitted = CGSize(width: scene.size.width, height: scene.size.width / emulatorAspect)
            } else {
                fitted = CGSize(width: scene.size.height * emulatorAspect, height: scene.size.height)
            }
            box = CGSize(width: fitted.width * CGFloat(settings.videoScale),
                         height: fitted.height * CGFloat(settings.videoScale))
            backgroundNode?.position = .zero
            backgroundNode?.xScale = 1.0
            backgroundNode?.yScale = 1.0
        }

        let size: CGSize
        if let aspect = sourceAspect, aspect > 0 {
            // Contain: whole source visible, no distortion, no spill
            // outside the guest screen area.
            if box.width / box.height > aspect {
                size = CGSize(width: box.height * aspect, height: box.height)
            } else {
                size = CGSize(width: box.width, height: box.width / aspect)
            }
        } else {
            size = box
        }
        videoNode?.size = size
        imageNode?.size = size
    }

    func adjustVideoScale(matching sprite: SKSpriteNode?) {
        adjustBackgroundScale(matching: sprite)
    }

    // MARK: - Window capture background (ScreenCaptureKit)

    /// List windows that can be captured as the background.
    /// Triggers the Screen Recording permission prompt on first use;
    /// an empty list means permission was denied or no window qualifies.
    static func fetchCaptureWindows(completion: @escaping ([CaptureWindowInfo]) -> Void) {
        guard #available(macOS 12.3, *) else {
            completion([])
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            if let error {
                errorLog("Could not list capturable windows", error: error, category: .ui)
                completion([])
                return
            }
            let ownBundleID = Bundle.main.bundleIdentifier
            let windows = (content?.windows ?? [])
                .filter { window in
                    guard let title = window.title, !title.isEmpty else { return false }
                    guard window.windowLayer == 0 else { return false }
                    guard window.frame.width >= 50, window.frame.height >= 50 else { return false }
                    // Never capture our own windows (feedback loop).
                    if let bundleID = window.owningApplication?.bundleIdentifier,
                       bundleID == ownBundleID { return false }
                    return true
                }
                .map { window in
                    CaptureWindowInfo(windowID: window.windowID,
                                      title: window.title ?? "",
                                      appName: window.owningApplication?.applicationName ?? "")
                }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            completion(windows)
        }
    }

    /// Use the window with the given ID as the live background.
    func loadWindowCapture(windowID: CGWindowID) {
        guard #available(macOS 12.3, *) else {
            errorLog("Window capture needs macOS 12.3 or later", category: .ui)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            if let error {
                errorLog("Could not start window capture", error: error, category: .ui)
                return
            }
            guard let window = content?.windows.first(where: { $0.windowID == windowID }) else {
                errorLog("Capture window \(windowID) no longer exists", category: .ui)
                return
            }
            DispatchQueue.main.async { self.beginWindowCapture(window: window) }
        }
    }

    /// Use the first window whose title contains `title` as the live
    /// background (e.g. "EARTH" for super-imposer's earth demo).
    func loadWindowCapture(titleContains title: String) {
        guard #available(macOS 12.3, *) else {
            errorLog("Window capture needs macOS 12.3 or later", category: .ui)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            guard let self else { return }
            if let error {
                errorLog("Could not start window capture", error: error, category: .ui)
                return
            }
            guard let window = content?.windows.first(where: {
                ($0.title ?? "").localizedCaseInsensitiveContains(title)
            }) else {
                errorLog("No window with title containing \(title)", category: .ui)
                return
            }
            DispatchQueue.main.async { self.beginWindowCapture(window: window) }
        }
    }

    @available(macOS 12.3, *)
    private func beginWindowCapture(window: SCWindow) {
        removeCurrentNode()
        currentSourceKind = .windowCapture
        captureWindow = window
        captureWindowTitle = window.title
        sourceAspect = window.frame.width / max(window.frame.height, 1)
        // A captured window cannot be restored next launch (window IDs
        // change), so drop any persisted file choice.
        settings.bookmarkedURLData = nil
        persistSettings()

        let node = SKSpriteNode(texture: nil, size: CGSize(width: 640, height: 480))
        node.zPosition = -10
        node.position = .zero
        node.alpha = settings.videoBrightness.level
        node.isHidden = !settings.enabled
        imageNode = node
        if let scene {
            scene.addChild(node)
        }
        adjustBackgroundScale(matching: nil)
        errorLog("Background window capture: \(window.title ?? "")", category: .ui)
        if settings.enabled {
            startWindowCaptureIfNeeded()
        }
    }

    private func startWindowCaptureIfNeeded() {
        guard #available(macOS 12.3, *),
              currentSourceKind == .windowCapture,
              captureStream == nil,
              let window = captureWindow as? SCWindow else { return }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        // Cap the capture width; the guest screen is at most 1024 wide.
        let scale = min(1.0, 1280.0 / max(window.frame.width, 1))
        config.width = max(2, Int(window.frame.width * scale))
        config.height = max(2, Int(window.frame.height * scale))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        } catch {
            errorLog("Could not add capture output", error: error, category: .ui)
            return
        }
        captureStream = stream
        stream.startCapture { [weak self] error in
            if let error {
                errorLog("Window capture failed to start", error: error, category: .ui)
                DispatchQueue.main.async {
                    if (self?.captureStream as? SCStream) === stream {
                        self?.captureStream = nil
                    }
                }
            }
        }
    }

    private func stopWindowCapture() {
        guard #available(macOS 12.3, *),
              let stream = captureStream as? SCStream else {
            captureStream = nil
            return
        }
        captureStream = nil
        stream.stopCapture(completionHandler: nil)
    }

    /// Turn one captured frame into the background texture.
    /// Called on captureQueue; frames are dropped while one is in flight.
    @available(macOS 12.3, *)
    fileprivate func handleCaptureFrame(_ sampleBuffer: CMSampleBuffer) {
        guard !captureFrameInFlight else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        captureFrameInFlight = true
        var cgImage: CGImage?
        let result = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard result == noErr, let cgImage else {
            captureFrameInFlight = false
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.captureFrameInFlight = false
            guard self.currentSourceKind == .windowCapture, let node = self.imageNode else { return }
            node.texture = SKTexture(cgImage: cgImage)
            let aspect = CGFloat(cgImage.width) / CGFloat(max(cgImage.height, 1))
            if self.sourceAspect == nil || abs((self.sourceAspect ?? 0) - aspect) > 0.01 {
                self.sourceAspect = aspect
                self.adjustBackgroundScale(matching: nil)
            }
        }
    }
}

@available(macOS 12.3, *)
extension SuperimposeManager: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen else { return }
        handleCaptureFrame(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        errorLog("Window capture stopped", error: error, category: .ui)
        DispatchQueue.main.async { [weak self] in
            if (self?.captureStream as? SCStream) === stream {
                self?.captureStream = nil
            }
        }
    }
}
