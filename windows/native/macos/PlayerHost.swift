import AVFoundation
import AVKit
import AppKit
import Foundation

final class PlayerHost: NSObject, AVPlayerItemMetadataOutputPushDelegate {
    private var player: AVPlayer?
    private var window: NSWindow?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var showVideo = true

    func handle(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String
        else { return }
        DispatchQueue.main.async {
            switch cmd {
            case "play":
                let url = obj["url"] as? String ?? ""
                let video = obj["video"] as? Bool ?? true
                self.play(urlString: url, video: video)
            case "pause":
                self.player?.pause()
                self.emit(["event": "paused"])
            case "resume":
                self.player?.play()
                self.emit(["event": "playing"])
            case "seek":
                let seconds = obj["seconds"] as? Double ?? 0
                let time = CMTime(seconds: seconds, preferredTimescale: 600)
                self.player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            case "rate":
                let rate = Float(obj["value"] as? Double ?? 1)
                self.player?.rate = rate
            case "video":
                self.showVideo = obj["value"] as? Bool ?? true
                self.window?.setIsVisible(self.showVideo)
            case "stop":
                self.stop()
            default:
                break
            }
        }
    }

    private func play(urlString: String, video: Bool) {
        stop()
        showVideo = video
        guard let url = URL(string: urlString) else {
            emit(["event": "error", "message": "bad url"])
            return
        }
        let headers = [
            "User-Agent": "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36",
            "Referer": "https://www.youtube.com/",
            "Origin": "https://www.youtube.com",
        ]
        let asset: AVURLAsset
        if url.isFileURL {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        self.player = player
        if video {
            let view = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
            view.player = player
            view.controlsStyle = .floating
            let window = NSWindow(
                contentRect: NSRect(x: 200, y: 200, width: 720, height: 405),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Mixtube"
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            self.window = window
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self, let item = self.player?.currentItem else { return }
            let duration = item.duration.seconds
            self.emit([
                "event": "time",
                "position": time.seconds.isFinite ? time.seconds : 0,
                "duration": duration.isFinite ? duration : 0,
            ])
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.emit(["event": "ended"])
        }
        item.asset.loadValuesAsynchronously(forKeys: ["playable"]) { [weak self] in
            DispatchQueue.main.async {
                var error: NSError?
                let status = item.asset.statusOfValue(forKey: "playable", error: &error)
                if status == .failed {
                    self?.emit(["event": "error", "message": error?.localizedDescription ?? "asset not playable"])
                }
            }
        }
        player.play()
        emit(["event": "playing"])
    }

    private func stop() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
        window?.orderOut(nil)
        window = nil
    }

    private func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let line = String(data: data, encoding: .utf8)
        else { return }
        print(line)
        fflush(stdout)
    }
}

let host = PlayerHost()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        host.handle(line)
    }
    DispatchQueue.main.async {
        NSApp.terminate(nil)
    }
}

host.handle("{\"cmd\":\"noop\"}")
print("{\"event\":\"ready\"}")
fflush(stdout)
app.run()
