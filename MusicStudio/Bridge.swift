import Foundation
import UIKit
import WebKit

/// 登录页结果(宿主 ViewController 呈现 QQ 网页登录后回传)。
enum LoginOutcome {
    case success
    case cancelled
    case failed(String)
}

/// 桥的宿主: 主 ViewController 实现, 提供 WebView/呈现/缓存等 UI 能力。
protocol BridgeHost: AnyObject {
    /// 在主 WebView 执行 JS(主线程)。
    func evalJS(_ js: String)
    /// 把最新原生状态(isLoggedIn/version/cacheInfo/log)推给页面缓存。
    func pushNativeState()
    /// 呈现 QQ 网页登录页, 完成回调结果。
    func presentLogin(completion: @escaping (LoginOutcome) -> Void)
    /// 系统分享面板导出日志文件。
    func presentShare(fileURL: URL)
    /// 清 WKWebView 网页缓存 + 封面缓存(不清 cookie/登录), 回 (释放字节, 文件数)。
    func clearWebCache(completion: @escaping (Int64, Int) -> Void)
    /// 退出登录时清 WK cookie 罐里的 qq.com cookie。
    func clearQQCookies(completion: @escaping () -> Void)
}

/// JS <-> 原生桥: 页面 window.AndroidQQ.xxx 经注入脚本转发到
/// WKScriptMessageHandler "mtBridge", 消息 {method, args}。
/// 同步返回方法(isLoggedIn/getVersion/getCacheInfo/getLog)读注入时写入的
/// window.__mtNativeState 缓存, 原生状态变化时由宿主 evaluateJavaScript 更新。
/// 回调统一 window.onXxx(...), 参数 JSON 编码后拼接, 防注入/转义问题。
final class Bridge: NSObject, WKScriptMessageHandler {

    static let handlerName = "mtBridge"

    private weak var host: BridgeHost?
    private let qq = QQClient.shared
    private let player: Player

    private var syncInFlight = false
    private var cacheEmitted = false
    private var playGeneration = 0

    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let heavyHaptic = UIImpactFeedbackGenerator(style: .heavy)

    init(host: BridgeHost, player: Player) {
        self.host = host
        self.player = player
        super.init()
        player.onState = { [weak self] songMid, mode, playing, pos, dur, ended in
            let state: [String: Any] = [
                "songMid": songMid, "mode": mode, "playing": playing,
                "currentTime": pos, "duration": dur, "ended": ended,
            ]
            self?.call("onPlayState", [Bridge.jsonLiteral(state)])
        }
        player.onError = { [weak self] msg in
            self?.call("onPlayError", [Bridge.jsString(msg)])
        }
        player.onRemoteStep = { [weak self] next in
            self?.host?.evalJS(next
                ? "window.__mtNext && window.__mtNext()"
                : "window.__mtPrev && window.__mtPrev()")
        }
    }

    // MARK: - JS 注入

    /// documentStart 注入脚本: window.__mtPlatform / __mtNativeState / AndroidQQ。
    /// initialStateJSON 为 {"loggedIn":Bool,"version":String,
    /// "cacheInfo":String,"log":String} 的 JSON 字面量。
    static func makeUserScript(initialStateJSON: String) -> WKUserScript {
        let methods = [
            "login", "syncFavorites", "play", "playWithMediaMid", "playMeta",
            "playMetaWithMediaMid", "pause", "resume", "seek", "stop",
            "fetchChart", "searchSongs", "coverColor", "fetchLyric",
            "fetchFavCount", "setFavorite", "logout", "haptic", "clearCache",
            "pageLog", "copyLog", "importPlaylist", "syncPlaylist",
        ]
        let definitions = methods.map { name in
            "    \(name): function() { post('\(name)', arguments); },"
        }.joined(separator: "\n")
        let source = """
        (function() {
          window.__mtPlatform = 'ios';
          window.__mtNativeState = \(initialStateJSON);
          function post(method, args) {
            try {
              window.webkit.messageHandlers.\(handlerName)
                .postMessage({method: method,
                              args: Array.prototype.slice.call(args)});
            } catch (e) {}
          }
          window.AndroidQQ = {
        \(definitions)
            isLoggedIn: function() {
              return !!(window.__mtNativeState && window.__mtNativeState.loggedIn);
            },
            getVersion: function() {
              return (window.__mtNativeState && window.__mtNativeState.version) || '';
            },
            getCacheInfo: function() {
              return (window.__mtNativeState && window.__mtNativeState.cacheInfo)
                || '{"bytes":0,"files":0,"coverBytes":0,"coverFiles":0}';
            },
            getLog: function() {
              post('refreshLog', []);
              return (window.__mtNativeState && window.__mtNativeState.log) || '';
            },
            exportLog: function() { post('exportLog', []); return true; }
          };
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart,
                            forMainFrameOnly: true)
    }

    // MARK: - 回调页面

    static func jsonLiteral(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    static func jsString(_ s: String) -> String {
        // 借 JSON 数组编码单个字符串, 去掉外层 []
        let wrapped = jsonLiteral([s])
        return String(wrapped.dropFirst().dropLast())
    }

    /// window.<name>(args...) , args 为已编码的 JSON 字面量。
    func call(_ name: String, _ args: [String]) {
        let js = "window.\(name) && window.\(name)(\(args.joined(separator: ",")))"
        DispatchQueue.main.async { [weak self] in
            self?.host?.evalJS(js)
        }
    }

    // MARK: - 消息分发

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Bridge.handlerName,
              let body = message.body as? [String: Any],
              let method = body["method"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        DispatchQueue.main.async { [weak self] in
            self?.handle(method: method, args: args)
        }
    }

    private func str(_ args: [Any], _ i: Int) -> String {
        guard i < args.count else { return "" }
        if let s = args[i] as? String { return s }
        if let n = args[i] as? NSNumber { return n.stringValue }
        return ""
    }

    private func num(_ args: [Any], _ i: Int) -> Double {
        guard i < args.count else { return 0 }
        if let n = args[i] as? NSNumber { return n.doubleValue }
        if let s = args[i] as? String { return Double(s) ?? 0 }
        return 0
    }

    private func bool(_ args: [Any], _ i: Int) -> Bool {
        guard i < args.count else { return false }
        if let n = args[i] as? NSNumber { return n.boolValue }
        if let s = args[i] as? String { return s == "true" || s == "1" }
        return false
    }

    private func handle(method: String, args: [Any]) {
        switch method {
        case "login":
            login()
        case "syncFavorites":
            syncFavorites()
        case "play":
            startPlay(songMid: str(args, 0), mode: str(args, 1), mediaMid: "",
                      title: "", artist: "", album: "", coverMid: "")
        case "playWithMediaMid":
            startPlay(songMid: str(args, 0), mode: str(args, 1),
                      mediaMid: str(args, 2),
                      title: "", artist: "", album: "", coverMid: "")
        case "playMeta", "playMetaWithMediaMid":
            // 页面实际签名: (mid,mode,title,artist,album,coverMid[,mediaMid])
            // 兼容任务书签名: (mid,mode,title,artist,coverMid,durSec[,mediaMid])
            var album = ""
            var coverMid = ""
            var mediaMid = ""
            if args.count > 5, args[5] is NSNumber {
                coverMid = str(args, 4)
                mediaMid = str(args, 6)
            } else {
                album = str(args, 4)
                coverMid = str(args, 5)
                mediaMid = str(args, 6)
            }
            startPlay(songMid: str(args, 0), mode: str(args, 1),
                      mediaMid: mediaMid, title: str(args, 2),
                      artist: str(args, 3), album: album, coverMid: coverMid)
        case "pause":
            player.pause()
        case "resume":
            player.resume()
        case "seek":
            player.seek(seconds: num(args, 0))
        case "stop":
            player.stop()
        case "fetchChart":
            qq.fetchChart { [weak self] result in
                switch result {
                case .success(let json):
                    self?.call("onChart", [json])
                case .failure(let e):
                    self?.call("onChartError", [Bridge.jsString(e.displayText)])
                }
            }
        case "searchSongs":
            let kw = str(args, 0)
            let page = max(1, Int(num(args, 1)))
            qq.searchSongs(keyword: kw, page: page) { [weak self] result in
                switch result {
                case .success(let json):
                    self?.call("onSearchResult",
                               [Bridge.jsString(kw), String(page), json])
                case .failure(let e):
                    self?.call("onSearchError",
                               [Bridge.jsString(kw),
                                Bridge.jsString(e.displayText)])
                }
            }
        case "coverColor":
            let mid = str(args, 0)
            qq.coverColor(coverMid: mid) { [weak self] css in
                self?.call("onCoverColor",
                           [Bridge.jsString(mid), Bridge.jsString(css)])
            }
        case "fetchLyric":
            let mid = str(args, 0)
            qq.fetchLyric(songMid: mid) { [weak self] text in
                self?.call("onLyric",
                           [Bridge.jsString(mid), Bridge.jsString(text)])
            }
        case "fetchFavCount":
            let mid = str(args, 0)
            qq.fetchFavCount(songMid: mid, songId: Int64(num(args, 1))) {
                [weak self] count in
                self?.call("onFavCount", [Bridge.jsString(mid),
                                          Bridge.jsString(count.show),
                                          String(count.number)])
            }
        case "setFavorite":
            let mid = str(args, 0)
            let add = bool(args, 3)
            qq.setFavorite(songMid: mid, songId: Int64(num(args, 1)),
                           rawType: Int(num(args, 2)), add: add) {
                [weak self] result in
                self?.call("onFavoriteResult",
                           [Bridge.jsString(mid), add ? "true" : "false",
                            result.ok ? "true" : "false",
                            Bridge.jsString(result.err)])
            }
        case "logout":
            qq.logout()
            host?.clearQQCookies { [weak self] in
                self?.host?.pushNativeState()
            }
            host?.pushNativeState()
        case "haptic":
            haptic(ms: Int(num(args, 0)))
        case "clearCache":
            host?.clearWebCache { [weak self] freed, files in
                guard let self = self else { return }
                let info: [String: Any] = [
                    "files": files, "bytes": freed,
                    "loggedIn": self.qq.isLoggedIn,
                ]
                AppLog.log("cache cleared freed=\(freed) "
                           + "loggedIn=\(self.qq.isLoggedIn)")
                self.call("onCacheCleared", [Bridge.jsonLiteral(info)])
                self.host?.pushNativeState()
            }
        case "pageLog":
            var msg = str(args, 0)
            if msg.count > 2000 { msg = String(msg.prefix(2000)) }
            AppLog.log("page[stage=report]: " + msg)
        case "refreshLog":
            host?.pushNativeState()
        case "copyLog":
            let text = AppLog.dumpTail(200_000)
            UIPasteboard.general.string = text
            call("onLogCopied", [String(text.count)])
        case "exportLog":
            exportLog()
        case "importPlaylist", "syncPlaylist":
            importPlaylist(urlString: str(args, 0))
        default:
            AppLog.log("bridge[stage=unknown-method]: \(method)")
        }
    }

    // MARK: - 登录 / 同步

    private func login() {
        if qq.isLoggedIn {
            AppLog.log("login[stage=already]: sync favorites directly")
            syncFavorites()
            return
        }
        AppLog.log("login[stage=open-page]")
        host?.presentLogin { [weak self] outcome in
            guard let self = self else { return }
            switch outcome {
            case .success:
                self.host?.pushNativeState()
                self.syncFavorites()
            case .cancelled:
                self.call("onQQLoginError",
                          [Bridge.jsString("已取消 QQ 登录")])
            case .failed(let msg):
                self.call("onQQLoginError", [Bridge.jsString(msg)])
            }
        }
    }

    /// 冷启动/手动同步: 缓存先行(每启动只回放一次, 防重置正在播的队列),
    /// 后台拉新鲜收藏。未登录且无缓存时静默(页面冷启动无条件调用)。
    func syncFavorites() {
        if !cacheEmitted, let cache = qq.loadFavoritesCacheJSON() {
            cacheEmitted = true
            call("onQQPlaylist", [cache])
        }
        guard qq.isLoggedIn else {
            AppLog.log("sync[stage=skip]: not logged in")
            return
        }
        guard !syncInFlight else {
            AppLog.log("sync[stage=skip]: in flight")
            return
        }
        syncInFlight = true
        qq.syncFavorites { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.syncInFlight = false
                switch result {
                case .success(let payload):
                    self.call("onQQPlaylist", [payload.playlist])
                    self.call("onQQSongList", [payload.songs])
                    self.host?.pushNativeState()
                case .failure(let e):
                    // 过期/网络文案页面据此区分: 过期引导重登, 网络保留缓存
                    self.call("onQQLoginError",
                              [Bridge.jsString(e.displayText)])
                    self.host?.pushNativeState()
                }
            }
        }
    }

    private func importPlaylist(urlString: String) {
        qq.importPlaylist(urlString: urlString) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let payload):
                    self.call("onQQPlaylist", [payload.playlist])
                    self.call("onQQSongList", [payload.songs])
                case .failure(let e):
                    self.call("onQQLoginError",
                              [Bridge.jsString(e.displayText)])
                }
            }
        }
    }

    // MARK: - 播放

    private func startPlay(songMid: String, mode: String, mediaMid: String,
                           title: String, artist: String, album: String,
                           coverMid: String) {
        playGeneration += 1
        let gen = playGeneration
        let effectiveMode = mode == "highlight" ? "highlight" : "full"
        AppLog.log("play[stage=start]: mode=\(effectiveMode) "
                   + "midLen=\(songMid.count) mediaMidPresent=\(!mediaMid.isEmpty) "
                   + "mediaEqSongMid=\(mediaMid == songMid) gen=\(gen) "
                   + "loggedIn=\(qq.isLoggedIn)")
        player.setMeta(songMid: songMid, mode: effectiveMode, title: title,
                       artist: artist, album: album, coverMid: coverMid)
        guard !songMid.isEmpty else {
            player.failToPlay(message: "没有可播放的歌曲")
            return
        }
        qq.playCandidates(songMid: songMid, mediaMid: mediaMid) {
            [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, gen == self.playGeneration else { return }
                switch result {
                case .success(let candidates):
                    self.player.play(candidates: candidates)
                case .failure(let e):
                    AppLog.log("play[stage=vkey-fail]: \(e.displayText)")
                    self.player.failToPlay(message: e.displayText)
                }
            }
        }
    }

    // MARK: - 震动 / 日志导出

    /// 按 ms 分档: <=10 轻 / <=25 中 / 更长重, 强度随 ms 渐强。
    private func haptic(ms: Int) {
        let clamped = max(5, min(60, ms))
        let intensity = CGFloat(clamped) / 60.0 * 0.7 + 0.3
        let generator: UIImpactFeedbackGenerator
        if clamped <= 10 {
            generator = lightHaptic
        } else if clamped <= 25 {
            generator = mediumHaptic
        } else {
            generator = heavyHaptic
        }
        generator.prepare()
        generator.impactOccurred(intensity: intensity)
    }

    private func exportLog() {
        let text = AppLog.dumpTail(300_000)
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
        let file = (caches ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("musictree-log-export.txt")
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            AppLog.log("log[stage=export]: chars=\(text.count)")
            host?.presentShare(fileURL: file)
        } catch {
            AppLog.log("log[stage=export-fail]: \(error.localizedDescription)")
            UIPasteboard.general.string = text
            call("onLogCopied", [String(text.count)])
        }
        call("onLogExported", [String(text.count)])
    }
}
