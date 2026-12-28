import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// 原生播放器: AVPlayer + AVAudioSession(.playback) + 锁屏/控制中心
/// (MPNowPlayingInfoCenter / MPRemoteCommandCenter)。
/// 状态经 onState 回调桥, 字段与页面 onPlayState 约定一致:
/// {songMid, mode, playing, currentTime, duration, ended}(秒)。
/// 高光模式: 从时长 30% 处播 30 秒后回 ended=true(页面自动下一首)。
/// next/prev 不在原生维护队列, 回调页面 window.__mtNext/__mtPrev。
final class Player: NSObject {

    /// 状态回调(主线程): (songMid, mode, playing, currentTime, duration, ended)
    var onState: ((_ songMid: String, _ mode: String, _ playing: Bool,
                   _ currentTime: Double, _ duration: Double,
                   _ ended: Bool) -> Void)?
    /// 播放失败回调(主线程), 文案可直接 toast。
    var onError: ((String) -> Void)?
    /// 远程切歌: true=下一首 false=上一首(桥转调页面 __mtNext/__mtPrev)。
    var onRemoteStep: ((Bool) -> Void)?

    private let player = AVPlayer()
    private var itemObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?

    private(set) var songMid = ""
    private(set) var mode = "full"
    private var title = ""
    private var artist = ""
    private var album = ""
    private var coverMid = ""
    private var artwork: MPMediaItemArtwork?

    private var candidates: [QQClient.PlayCandidate] = []
    private var attempt = 0
    private var generation = 0
    private var prepared = false
    private var endedSent = false
    private var highlightEnd: Double = -1   // 高光结束位置(秒), -1=不限
    private var loadTimeout: DispatchWorkItem?
    private var intentionalPause = false
    private var resumeAfterInterruption = false

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        setupAudioSession()
        setupRemoteCommands()
        setupNotifications()
        // 0.5s 一帧状态: 页面进度/歌词靠它对齐(页面另有插值)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main) { [weak self] _ in
            self?.tick()
        }
    }

    deinit {
        if let timeObserver = timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 音频会话 / 远程控制

    private func setupAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            AppLog.log("audio[stage=session-fail]: \(error.localizedDescription)")
        }
    }

    private func activateSession() {
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.resume(source: "remote")
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause(source: "remote")
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.isPlaying {
                self.pause(source: "remote-toggle")
            } else {
                self.resume(source: "remote-toggle")
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.onRemoteStep?(true)
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.onRemoteStep?(false)
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent
            else { return .commandFailed }
            self?.seek(seconds: e.positionTime)
            return .success
        }
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.stopCommand.addTarget { [weak self] _ in
            self?.stop()
            return .success
        }
    }

    private func setupNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleInterruption(_:)),
                       name: AVAudioSession.interruptionNotification,
                       object: AVAudioSession.sharedInstance())
        nc.addObserver(self, selector: #selector(handleRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification,
                       object: AVAudioSession.sharedInstance())
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
        else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying && !intentionalPause
            if isPlaying { pause(source: "interruption", intentional: false) }
            AppLog.log("audio[stage=interruption-began]: "
                       + "resumeAfter=\(resumeAfterInterruption)")
        case .ended:
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            AppLog.log("audio[stage=interruption-ended]: "
                       + "shouldResume=\(options.contains(.shouldResume))")
            if options.contains(.shouldResume), resumeAfterInterruption {
                resume(source: "interruption")
            }
            resumeAfterInterruption = false
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
        else { return }
        // 耳机拔出/蓝牙断开: 暂停防外放(同 Android BECOMING_NOISY)
        if reason == .oldDeviceUnavailable, isPlaying {
            pause(source: "route-change")
        }
    }

    // MARK: - 播放控制(桥调用, 主线程)

    var isPlaying: Bool { player.rate > 0 && player.currentItem != nil }

    private var currentTime: Double {
        let t = player.currentTime().seconds
        return t.isFinite ? max(0, t) : 0
    }

    private var duration: Double {
        guard let item = player.currentItem else { return 0 }
        let d = item.duration.seconds
        return d.isFinite ? max(0, d) : 0
    }

    /// 设元信息(锁屏显示), 在取流前调用, 切歌即更新。
    func setMeta(songMid: String, mode: String, title: String,
                 artist: String, album: String, coverMid: String) {
        self.songMid = songMid
        self.mode = mode == "highlight" ? "highlight" : "full"
        self.title = title
        self.artist = artist
        self.album = album
        if coverMid != self.coverMid {
            self.coverMid = coverMid
            artwork = nil
            loadArtwork(coverMid: coverMid)
        }
        updateNowPlaying()
    }

    /// 开始播放候选列表(降档序), 失败逐个降档, 全灭回 onError。
    func play(candidates: [QQClient.PlayCandidate]) {
        generation += 1
        self.candidates = candidates
        attempt = 0
        endedSent = false
        intentionalPause = false
        emitState(ended: false)
        tryAttempt(generation: generation)
    }

    /// 取流失败/无音源: 停当前并回错误(页面 toast + 状态复位)。
    func failToPlay(message: String) {
        generation += 1
        releaseItem()
        emitState(ended: false)
        onError?(message)
    }

    func pause(source: String = "page", intentional: Bool = true) {
        if intentional { intentionalPause = true }
        let was = isPlaying
        player.pause()
        AppLog.log("play[stage=pause]: source=\(source) wasPlaying=\(was) "
                   + "pos=\(String(format: "%.1f", currentTime))")
        emitState(ended: false)
        updateNowPlaying()
    }

    func resume(source: String = "page") {
        intentionalPause = false
        guard player.currentItem != nil, prepared else {
            AppLog.log("play[stage=resume]: source=\(source) no prepared item")
            emitState(ended: false)
            return
        }
        endedSent = false
        activateSession()
        player.play()
        AppLog.log("play[stage=resume]: source=\(source) "
                   + "pos=\(String(format: "%.1f", currentTime))")
        emitState(ended: false)
        updateNowPlaying()
    }

    func seek(seconds: Double) {
        guard player.currentItem != nil else { return }
        let target = max(0, seconds)
        if mode == "highlight" { highlightEnd = target + 30 }
        endedSent = false
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            self?.emitState(ended: false)
            self?.updateNowPlaying()
        }
        AppLog.log("play[stage=seek]: to=\(String(format: "%.1f", target))")
    }

    func stop() {
        generation += 1
        intentionalPause = true
        releaseItem()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        emitState(ended: false)
        AppLog.log("play[stage=stop]")
    }

    // MARK: - 内部播放流程

    private func tryAttempt(generation gen: Int) {
        guard gen == generation else { return }
        guard attempt < candidates.count else {
            AppLog.log("play[stage=all-attempts-failed]: attempts=\(attempt)")
            releaseItem()
            emitState(ended: false)
            onError?("播放失败: 多个音源都无法出声, 请换一首或到账号页导出日志")
            return
        }
        let cand = candidates[attempt]
        AppLog.log("play[stage=prepare]: attempt=\(attempt + 1)/\(candidates.count) "
                   + "label=\(cand.label)")
        // QQ 流需 Referer/UA: AVURLAsset HTTPHeaderFields 注入
        let asset = AVURLAsset(url: cand.url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://y.qq.com/",
                "User-Agent": "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 "
                    + "(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36",
            ],
        ])
        let item = AVPlayerItem(asset: asset)
        prepared = false
        highlightEnd = -1
        player.replaceCurrentItem(with: item)
        observeItem(item, generation: gen)

        loadTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, gen == self.generation, !self.prepared
            else { return }
            AppLog.log("play[stage=prepare-timeout]: 8s attempt=\(self.attempt + 1)")
            self.failAttempt(generation: gen, reason: "加载超时")
        }
        loadTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func observeItem(_ item: AVPlayerItem, generation gen: Int) {
        itemObservation?.invalidate()
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self, gen == self.generation,
                      self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.loadTimeout?.cancel()
                    self.prepared = true
                    let dur = self.duration
                    AppLog.log("play[stage=prepared]: dur=\(String(format: "%.1f", dur)) "
                               + "mode=\(self.mode)")
                    if self.mode == "highlight", dur > 0 {
                        let start = dur * 0.3
                        self.highlightEnd = min(dur, start + 30)
                        self.player.seek(
                            to: CMTime(seconds: start, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    self.activateSession()
                    self.player.play()
                    self.emitState(ended: false)
                    self.updateNowPlaying()
                case .failed:
                    let desc = item.error?.localizedDescription ?? "unknown"
                    AppLog.log("play[stage=item-failed]: \(desc)")
                    self.failAttempt(generation: gen, reason: "播放出错")
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        let nc = NotificationCenter.default
        if let endObserver = endObserver { nc.removeObserver(endObserver) }
        if let failObserver = failObserver { nc.removeObserver(failObserver) }
        endObserver = nc.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            guard let self = self, gen == self.generation else { return }
            AppLog.log("play[stage=completion]: pos="
                       + String(format: "%.1f", self.currentTime))
            self.emitState(ended: true)
            self.updateNowPlaying()
        }
        failObserver = nc.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
            queue: .main) { [weak self] _ in
            guard let self = self, gen == self.generation else { return }
            AppLog.log("play[stage=failed-to-end]")
            self.failAttempt(generation: gen, reason: "播放中断")
        }
    }

    private func failAttempt(generation gen: Int, reason: String) {
        guard gen == generation else { return }
        loadTimeout?.cancel()
        AppLog.log("play[stage=attempt-fail]: attempt=\(attempt + 1) reason=\(reason)")
        attempt += 1
        tryAttempt(generation: gen)
    }

    private func releaseItem() {
        loadTimeout?.cancel()
        itemObservation?.invalidate()
        itemObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        prepared = false
        highlightEnd = -1
    }

    private func tick() {
        guard player.currentItem != nil, prepared else { return }
        if mode == "highlight", highlightEnd > 0,
           currentTime >= highlightEnd, isPlaying {
            AppLog.log("play[stage=highlight-end]: pos="
                       + String(format: "%.1f", currentTime))
            player.pause()
            emitState(ended: true)
            updateNowPlaying()
            return
        }
        emitState(ended: false)
    }

    private func emitState(ended: Bool) {
        if ended, endedSent { return }
        if ended { endedSent = true }
        onState?(songMid, mode, isPlaying, currentTime, duration, ended)
    }

    // MARK: - 锁屏信息

    private func loadArtwork(coverMid: String) {
        guard !coverMid.isEmpty else { return }
        QQClient.shared.coverImageData(coverMid: coverMid) { [weak self] data in
            guard let self = self, self.coverMid == coverMid,
                  let data = data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard self.coverMid == coverMid else { return }
                self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in
                    image
                }
                self.updateNowPlaying()
            }
        }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "Music Studio" : title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType:
                MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artwork = artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
