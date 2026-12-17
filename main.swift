import AppKit
import AVFoundation
import CryptoKit
import UniformTypeIdentifiers

@MainActor
final class WallpaperApp: NSObject, NSApplicationDelegate {
    private let videoKey = "VideoURL"
    private var menuItem: NSStatusItem?
    private var window: NSWindow?
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var pendingVideo: URL?
    private var loadTask: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    private var posterURL: URL?
    private var itemStatus: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var displayIsAsleep = false
    private let videoFolder = URL.applicationSupportDirectory
        .appendingPathComponent("WPP Drift", isDirectory: true)
        .appendingPathComponent("Videos", isDirectory: true)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let choose = menu.addItem(withTitle: "Chọn video…", action: #selector(chooseVideo), keyEquivalent: "")
        choose.target = self
        let add = menu.addItem(withTitle: "Thêm video…", action: #selector(addVideo), keyEquivalent: "")
        add.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Thoát Video Wallpaper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "play.rectangle", accessibilityDescription: "Video Wallpaper")
        item.menu = menu
        menuItem = item

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(displaySlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(displayWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(activeSpaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        if let url = pendingVideo ?? UserDefaults.standard.url(forKey: videoKey) {
            if FileManager.default.isReadableFile(atPath: url.path) {
                loadVideo(url)
            } else {
                chooseVideo()
            }
        }
        pendingVideo = nil
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if menuItem == nil {
            pendingVideo = url
        } else {
            loadVideo(url)
        }
    }

    @objc private func chooseVideo() {
        do {
            try FileManager.default.createDirectory(at: videoFolder, withIntermediateDirectories: true)
        } catch {
            showAlert("Không mở được kho video", detail: error.localizedDescription)
            return
        }
        openVideoPanel(title: "Chọn video làm hình nền", prompt: "Chọn", directory: videoFolder) { [weak self] url in
            self?.loadVideo(url)
        }
    }

    @objc private func addVideo() {
        openVideoPanel(title: "Thêm video vào WPP Drift", prompt: "Chuyển vào app") { [weak self] url in
            self?.importVideo(url)
        }
    }

    private func openVideoPanel(
        title: String,
        prompt: String,
        directory: URL? = nil,
        onSelect: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.directoryURL = directory
        NSApp.activate()
        panel.begin { result in
            if result == .OK, let url = panel.url {
                onSelect(url)
            }
        }
    }

    private func importVideo(_ source: URL) {
        do {
            let destination = try Self.moveVideo(source, into: videoFolder)
            if let current = UserDefaults.standard.url(forKey: videoKey),
               current.standardizedFileURL == source.standardizedFileURL,
               current.standardizedFileURL != destination.standardizedFileURL {
                UserDefaults.standard.set(destination, forKey: videoKey)
                loadVideo(destination)
            }
        } catch {
            showAlert("Không chuyển được video", detail: "\(source.lastPathComponent)\n\(error.localizedDescription)")
        }
    }

    static func moveVideo(_ source: URL, into folder: URL) throws -> URL {
        if source.deletingLastPathComponent().resolvingSymlinksInPath() == folder.resolvingSymlinksInPath() {
            return source
        }

        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = source.deletingPathExtension().lastPathComponent
        var destination = folder.appendingPathComponent(source.lastPathComponent)
        var suffix = 2
        while true {
            do {
                try files.moveItem(at: source, to: destination)
                return destination
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                destination = folder.appendingPathComponent("\(name) (\(suffix))")
                if !source.pathExtension.isEmpty {
                    destination.appendPathExtension(source.pathExtension)
                }
                suffix += 1
            }
        }
    }

    private func loadVideo(_ url: URL) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let asset = AVURLAsset(url: url)
                let (playable, tracks) = try await asset.load(.isPlayable, .tracks)
                try Task.checkCancellation()
                guard playable, tracks.contains(where: { $0.mediaType == .video }) else {
                    showError(for: url)
                    return
                }
                startPlayback(asset, url: url)
            } catch {
                if !Task.isCancelled { showError(for: url) }
            }
        }
    }

    private func startPlayback(_ asset: AVURLAsset, url: URL) {
        posterTask?.cancel()
        posterURL = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }

        let item = AVPlayerItem(asset: asset)
        let playback = player ?? AVPlayer()
        playback.isMuted = true
        playback.preventsDisplaySleepDuringVideoPlayback = false
        playback.actionAtItemEnd = .pause
        player = playback
        let layer = playerLayer ?? AVPlayerLayer(player: playback)
        layer.videoGravity = .resizeAspectFill
        playerLayer = layer

        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, self.player?.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    UserDefaults.standard.set(url, forKey: self.videoKey)
                    self.preparePoster(for: asset, url: url)
                case .failed:
                    self.showError(for: url)
                default:
                    break
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.videoEnded(item) }
        }
        playback.replaceCurrentItem(with: item)
        updateDesktopWindow()
        if !displayIsAsleep { playback.play() }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        updateDesktopWindow()
        syncDesktopImage()
    }

    private func preparePoster(for asset: AVURLAsset, url: URL) {
        posterTask?.cancel()
        posterTask = Task { [weak self] in
            guard let self else { return }
            do {
                let poster = try await self.cachedPoster(for: asset, url: url)
                try Task.checkCancellation()
                self.posterURL = poster
                self.syncDesktopImage()
            } catch {
                if !Task.isCancelled {
                    NSLog("WPP Drift: Không tạo được ảnh nền tĩnh: %@", error.localizedDescription)
                }
            }
        }
    }

    private func cachedPoster(for asset: AVURLAsset, url: URL) async throws -> URL {
        let folder = videoFolder.deletingLastPathComponent()
            .appendingPathComponent("Posters", isDirectory: true)
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let identity = "\(url.standardizedFileURL.path)\n\(values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)\n\(values.fileSize ?? 0)"
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let destination = folder.appendingPathComponent(digest).appendingPathExtension("jpg")
        if FileManager.default.isReadableFile(atPath: destination.path) {
            return destination
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2560, height: 2560)
        let (image, _) = try await generator.image(at: .zero)
        try Task.checkCancellation()
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return destination
    }

    @objc private func activeSpaceChanged() {
        syncDesktopImage()
    }

    private func syncDesktopImage() {
        guard let posterURL, let screen = NSScreen.screens.first else { return }
        let workspace = NSWorkspace.shared
        guard workspace.desktopImageURL(for: screen)?.standardizedFileURL != posterURL.standardizedFileURL else { return }
        do {
            try workspace.setDesktopImageURL(posterURL, for: screen, options: [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true
            ])
        } catch {
            NSLog("WPP Drift: Không cập nhật được ảnh nền tĩnh: %@", error.localizedDescription)
        }
    }

    private func updateDesktopWindow() {
        guard let layer = playerLayer else { return }
        guard let screen = NSScreen.screens.first else {
            window?.orderOut(nil)
            return
        }

        if let window {
            window.setFrame(screen.frame, display: true)
            window.orderBack(nil)
            return
        }

        let desktop = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        desktop.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        desktop.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        desktop.ignoresMouseEvents = true
        desktop.hasShadow = false
        desktop.backgroundColor = .black
        desktop.animationBehavior = .none
        desktop.isExcludedFromWindowsMenu = true
        desktop.contentView?.layer = layer
        desktop.contentView?.wantsLayer = true
        desktop.orderBack(nil)
        window = desktop
    }

    private func videoEnded(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        item.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard finished, let self, !self.displayIsAsleep, self.player?.currentItem === item else { return }
                self.player?.play()
            }
        }
    }

    @objc private func displaySlept() {
        displayIsAsleep = true
        player?.pause()
    }

    @objc private func displayWoke() {
        displayIsAsleep = false
        player?.play()
        syncDesktopImage()
    }

    private func showError(for url: URL) {
        showAlert(
            "Không phát được video",
            detail: "\(url.lastPathComponent)\nBạn có thể chọn một file MP4 hoặc MOV khác từ thanh menu."
        )
    }

    private func showAlert(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }
}

@main
enum Main {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = WallpaperApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
