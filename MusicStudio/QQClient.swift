import Foundation
import UIKit
import Security

/// QQ 音乐接口层(URLSession), 移植自 Android QQMusic.java 的已验证参数:
/// - musicu comm: ct=24 / cv=4747474 / platform=yqq.json, g_tk=hash33(musickey)
/// - 取流 vkey.GetVkeyServer/CgiGetVkey(filename 用 file.media_mid 拼)
/// - 搜索 music.search.SearchCgiService/DoSearchForQQMusicMobile
/// - 榜单 musicToplist.ToplistInfoServer/GetDetail(topid=4)
/// - 歌词 c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg(nobase64)
/// - 收藏数 music.musicasset.SongFavRead/GetSongFansNumberById
/// - 收藏写 music.musicasset.PlaylistDetailWrite Add/DelSonglist(dirId=201,
///   songType 首试 13 再换档, 80092 带真实 tid, 旧通道兜底)
/// - 收藏列表 fcg_user_created_diss 找「我喜欢」-> fcg_ucc_getcdinfo_byids_cp
///
/// 凭证(uin + qm_keyst/qqmusic_key + 登录 cookie)只存 Keychain, 只进请求头,
/// 绝不打日志、不回传页面。未登录时搜索/榜单/歌词/收藏数尽量可用;
/// 取流未登录走预览通道(loginflag=0), 多数歌需登录。
final class QQClient {

    static let shared = QQClient()
    private init() {}

    // MARK: - 类型

    enum QQError: Error {
        case authExpired(String)   // 票据失效, 页面引导重新登录
        case network(String)       // 网络问题, 页面保留缓存
        case message(String)       // 其它可直接展示的失败原因

        var displayText: String {
            switch self {
            case .authExpired(let m), .network(let m), .message(let m): return m
            }
        }
    }

    struct PlayCandidate {
        let label: String   // 只记格式前缀(M800.mp3 等), 日志用
        let url: URL        // 含签名, 不记录不回传
    }

    struct FavCount {
        let show: String
        let number: Int64
        static let empty = FavCount(show: "", number: 0)
    }

    struct FavoriteResult {
        let ok: Bool
        let err: String     // login/no_song_id/network/code_X_ret_Y 等短码
    }

    /// 本机登录凭证, 只用于请求头/comm, 禁止记录/回传。
    private struct Credential {
        var uin: String = ""
        var musicKey: String = ""
        var cookies: [String: String] = [:]
        var ok: Bool { !uin.isEmpty && !musicKey.isEmpty }
    }

    typealias JSONDict = [String: Any]

    // 与 Android 版一致的 UA(接口已按此验证, 不随意换)
    private static let apiUA =
        "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"
    private static let desktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = nil        // cookie 手工管理, 不与系统罐混
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    // mid -> (songId, rawType) 本机缓存, 收藏/榜单/搜索解析时顺手记
    private let refLock = NSLock()
    private var songRefCache: [String: (id: Int64, type: Int)] = [:]

    // MARK: - 凭证存取(Keychain)

    private static let keychainService = "com.lu.musicstudio.qq"
    private static let keychainAccount = "credential-v1"

    private func keychainSave(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: QQClient.keychainService,
            kSecAttrAccount as String: QQClient.keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    private func keychainLoad() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: QQClient.keychainService,
            kSecAttrAccount as String: QQClient.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
            return nil
        }
        return item as? Data
    }

    private func keychainDelete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: QQClient.keychainService,
            kSecAttrAccount as String: QQClient.keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func loadCredential() -> Credential {
        guard let data = keychainLoad(),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? JSONDict else { return Credential() }
        var cr = Credential()
        cr.uin = dict["uin"] as? String ?? ""
        cr.musicKey = dict["musicKey"] as? String ?? ""
        if let cookies = dict["cookies"] as? [String: String] {
            cr.cookies = cookies
        }
        return cr
    }

    private func saveCredential(_ cr: Credential) {
        let dict: JSONDict = ["uin": cr.uin, "musicKey": cr.musicKey,
                              "cookies": cr.cookies]
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            keychainSave(data)
        }
    }

    var isLoggedIn: Bool { loadCredential().ok }

    /// 登录页抓到的 cookie 落 Keychain。真登录判据(与 Android 一致):
    /// uin + 音乐票据 qm_keyst/qqmusic_key; 只有 uin+p_skey 是中间态不算。
    /// 返回是否已拿到真登录态。cookie 值不打日志。
    @discardableResult
    func captureCookies(_ cookies: [HTTPCookie]) -> Bool {
        var map: [String: String] = [:]
        for c in cookies where c.domain.contains("qq.com") {
            if map[c.name] == nil { map[c.name] = c.value }
        }
        guard let uin = QQClient.uinValue(map["uin"]) else { return false }
        var key = QQClient.normalizeMusicKey(map["qm_keyst"])
        if key == nil { key = QQClient.normalizeMusicKey(map["qqmusic_key"]) }
        guard let musicKey = key else { return false }
        saveCredential(Credential(uin: uin, musicKey: musicKey, cookies: map))
        AppLog.log("login[stage=capture]: credential saved cookieCount=\(map.count)")
        return true
    }

    /// 是否处于中间态(过了 ptlogin 但没换到音乐票据)。
    static func hasPartialLogin(_ cookies: [HTTPCookie]) -> Bool {
        var names = Set<String>()
        for c in cookies where c.domain.contains("qq.com") { names.insert(c.name) }
        return names.contains("uin")
            && (names.contains("p_skey") || names.contains("skey"))
            && !names.contains("qm_keyst") && !names.contains("qqmusic_key")
    }

    /// 把存档票据种回 WKWebView cookie 罐(重启后 y.qq.com 认登录, 30 天)。
    func plantCookies() -> [HTTPCookie] {
        let cr = loadCredential()
        guard cr.ok else { return [] }
        let expires = Date().addingTimeInterval(30 * 24 * 3600)
        let pairs = [("uin", "o" + cr.uin), ("qm_keyst", cr.musicKey),
                     ("qqmusic_key", cr.musicKey)]
        return pairs.compactMap { name, value in
            HTTPCookie(properties: [
                .name: name, .value: value, .domain: ".qq.com",
                .path: "/", .expires: expires,
            ])
        }
    }

    /// 退出登录: 清 Keychain 凭证 + 收藏缓存(WK cookie 由调用方清)。
    func logout() {
        keychainDelete()
        if let file = favoritesCacheFile() {
            try? FileManager.default.removeItem(at: file)
        }
        AppLog.log("login[stage=logout]: credential cleared")
    }

    private static func uinValue(_ raw: String?) -> String? {
        guard var u = raw else { return nil }
        while u.hasPrefix("o") || u.hasPrefix("0") { u.removeFirst() }
        return u.isEmpty ? nil : u
    }

    private static func normalizeMusicKey(_ raw: String?) -> String? {
        guard var k = raw, !k.isEmpty else { return nil }
        if k.hasPrefix("qqmusic_key=") {
            k = String(k.dropFirst("qqmusic_key=".count))
        }
        return k.isEmpty ? nil : k
    }

    /// hash33(key, 5381): g_tk / g_tk_new_20200303 签名, 只用于请求。
    private static func hash33(_ key: String) -> Int64 {
        if key.isEmpty { return 5381 }
        var hash: Int64 = 5381
        for scalar in key.unicodeScalars {
            hash += (hash << 5) + Int64(scalar.value)
        }
        return hash & 0x7fff_ffff
    }

    /// 收藏/写入接口 cookie: 全量登录 cookie + 票据四项覆盖。
    private func favCookieHeader(_ cr: Credential) -> String {
        guard cr.ok else { return "" }
        var m = cr.cookies.filter { k, v in
            !k.contains(";") && !k.contains("=")
                && !v.contains(";") && !v.contains("\n") && !v.contains("\r")
        }
        m["uin"] = "o" + cr.uin
        m["qqmusic_uin"] = cr.uin
        m["qm_keyst"] = cr.musicKey
        m["qqmusic_key"] = cr.musicKey
        return m.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func cookieHeader(_ cr: Credential) -> String {
        if cr.ok { return favCookieHeader(cr) }
        return cr.cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    // MARK: - HTTP 基础

    private static func encodeQuery(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 解析可能带 JSONP 外壳的响应体。
    private static func parseJSON(_ data: Data) -> JSONDict? {
        var text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let l = text.firstIndex(of: "{"), let r = text.lastIndex(of: "}"), l < r {
            text = String(text[l...r])
        }
        guard let d = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) else { return nil }
        return obj as? JSONDict
    }

    private func perform(_ request: URLRequest,
                         completion: @escaping (Result<JSONDict, QQError>) -> Void) {
        session.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(.network("网络不通, 检查网络后重试 (\(error.localizedDescription))")))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 {
                completion(.failure(.authExpired("QQ 登录已过期, 请重新登录")))
                return
            }
            guard let data = data, let json = QQClient.parseJSON(data) else {
                completion(.failure(.message("QQ 接口响应异常 (http \(status))")))
                return
            }
            completion(.success(json))
        }.resume()
    }

    private func getJSON(_ urlString: String, cookie: String,
                         retry: Bool = true,
                         completion: @escaping (Result<JSONDict, QQError>) -> Void) {
        guard let url = URL(string: urlString) else {
            completion(.failure(.message("接口地址无效")))
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(QQClient.apiUA, forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        perform(req) { [weak self] result in
            if case .failure(.network) = result, retry {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
                    self?.getJSON(urlString, cookie: cookie, retry: false,
                                  completion: completion)
                }
            } else {
                completion(result)
            }
        }
    }

    /// musicu comm: ct24/cv4747474/yqq.json + uin + g_tk 双签名(hash33 musickey)。
    private func musicuComm(uin: String, musicKey: String) -> JSONDict {
        let gtk = QQClient.hash33(musicKey)
        return [
            "ct": 24, "cv": 4747474, "platform": "yqq.json", "chid": "0",
            "format": "json", "inCharset": "utf-8", "outCharset": "utf-8",
            "notice": 0, "needNewCode": 1,
            "uin": Int64(uin) ?? 0, "g_tk": gtk, "g_tk_new_20200303": gtk,
        ]
    }

    /// POST musicu.fcg(JSON body)。cookie 只进请求头不记录。
    /// retryOnIo 只给读接口; 写接口不自动重试防重复提交。
    private func postMusicu(_ payload: JSONDict, cookie: String,
                            retryOnIo: Bool,
                            completion: @escaping (Result<JSONDict, QQError>) -> Void) {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(.failure(.message("请求构造失败")))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(QQClient.apiUA, forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        perform(req) { [weak self] result in
            if case .failure(.network) = result, retryOnIo {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
                    self?.postMusicu(payload, cookie: cookie, retryOnIo: false,
                                     completion: completion)
                }
            } else {
                completion(result)
            }
        }
    }

    /// GET 形式 musicu(data= 参数), vkey/榜单/详情走这条(与 Android 一致)。
    private func getMusicu(_ payload: JSONDict, cookie: String,
                           completion: @escaping (Result<JSONDict, QQError>) -> Void) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            completion(.failure(.message("请求构造失败")))
            return
        }
        let url = "https://u.y.qq.com/cgi-bin/musicu.fcg?data="
            + QQClient.encodeQuery(text)
        getJSON(url, cookie: cookie, completion: completion)
    }

    // MARK: - JSON 取值小工具

    private static func dict(_ v: Any?) -> JSONDict? { v as? JSONDict }
    private static func array(_ v: Any?) -> [Any]? { v as? [Any] }
    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    private static func int(_ v: Any?, _ fallback: Int = 0) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let n = Int(s) { return n }
        return fallback
    }
    private static func int64(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String, let n = Int64(s) { return n }
        return 0
    }

    private static func validMid(_ mid: String) -> Bool {
        mid.range(of: "^[A-Za-z0-9]{6,32}$", options: .regularExpression) != nil
    }

    private static func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    // MARK: - 歌曲对象归一化(字段与页面 normalizeSongs 约定一致)

    private func rememberSongRef(mid: String, id: Int64, type: Int) {
        guard QQClient.validMid(mid), id > 0 else { return }
        refLock.lock()
        songRefCache[mid] = (id, type)
        refLock.unlock()
    }

    private func cachedSongRef(mid: String) -> (id: Int64, type: Int)? {
        refLock.lock()
        defer { refLock.unlock() }
        return songRefCache[mid]
    }

    private static func extractSongId(_ song: JSONDict) -> Int64 {
        for key in ["id", "songid", "song_id", "songId"] {
            let v = int64(song[key])
            if v > 0 { return v }
        }
        return 0
    }

    private static func extractSongType(_ song: JSONDict) -> Int {
        if song["type"] != nil, !(song["type"] is NSNull) {
            return int(song["type"], -1)
        }
        return -1
    }

    private static func extractMediaMid(_ song: JSONDict) -> String {
        var mm = ""
        if let file = dict(song["file"]) { mm = str(file["media_mid"]) }
        if !validMid(mm) { mm = str(song["media_mid"]) }
        return validMid(mm) ? mm : ""
    }

    /// 原始歌曲对象 -> 页面歌曲对象
    /// {songMid,songId,type,mediaMid,title,artist,album,coverMid,interval}
    private func normalizeSong(_ song: JSONDict) -> JSONDict? {
        let mid = QQClient.str(song["mid"])
        guard !mid.isEmpty else { return nil }
        let singers = QQClient.array(song["singer"]) ?? []
        let artist = singers.compactMap { QQClient.dict($0) }
            .map { QQClient.str($0["name"]) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        let album = QQClient.dict(song["album"])
        var coverMid = album.map { QQClient.str($0["mid"]) } ?? ""
        if coverMid.isEmpty, let album = album {
            coverMid = QQClient.str(album["pmid"])
        }
        let title = QQClient.str(song["name"])
            .replacingOccurrences(of: "<[^>]+>", with: "",
                                  options: .regularExpression)
        let item: JSONDict = [
            "songMid": mid,
            "songId": QQClient.extractSongId(song),
            "type": QQClient.extractSongType(song),
            "mediaMid": QQClient.extractMediaMid(song),
            "title": title,
            "artist": artist,
            "album": album.map { QQClient.str($0["name"]) } ?? "",
            "coverMid": coverMid,
            "interval": QQClient.int(song["interval"]),
        ]
        rememberSongRef(mid: mid, id: QQClient.extractSongId(song),
                        type: QQClient.extractSongType(song))
        return item
    }

    /// 由原始歌曲数组组 onQQPlaylist 的 data 对象 {total,artists,syncedAt}
    /// + 全量 songs 数组。艺人按首数降序取前 40(与 Android 一致)。
    private func buildPlaylist(rawSongs: [Any]) -> (playlist: JSONDict, songs: [JSONDict]) {
        var songs: [JSONDict] = []
        // singer -> (count, albumKey -> count, albumKey -> info)
        var singerCount: [String: Int] = [:]
        var albumCount: [String: [String: Int]] = [:]
        var albumInfo: [String: (album: String, coverMid: String, song: String,
                                  songMid: String, mediaMid: String,
                                  songId: Int64, type: Int)] = [:]

        for raw in rawSongs {
            guard let s = QQClient.dict(raw) else { continue }
            if let item = normalizeSong(s) { songs.append(item) }
            let songName = QQClient.str(s["name"])
            let album = QQClient.dict(s["album"])
            let albumName = album.map { QQClient.str($0["name"]) } ?? ""
            let albumMid = album.map { QQClient.str($0["mid"]) } ?? ""
            for sgRaw in QQClient.array(s["singer"]) ?? [] {
                guard let sg = QQClient.dict(sgRaw) else { continue }
                let name = QQClient.str(sg["name"])
                if name.isEmpty { continue }
                singerCount[name, default: 0] += 1
                if !albumName.isEmpty {
                    let key = name + "\u{1}" + albumName
                    albumCount[name, default: [:]][key, default: 0] += 1
                    if albumInfo[key] == nil {
                        albumInfo[key] = (albumName, albumMid, songName,
                                          QQClient.str(s["mid"]),
                                          QQClient.extractMediaMid(s),
                                          QQClient.extractSongId(s),
                                          QQClient.extractSongType(s))
                    }
                }
            }
        }

        let ranked = singerCount.sorted { $0.value > $1.value }.prefix(40)
        var artists: [JSONDict] = []
        for (name, count) in ranked {
            var bestKey: String?
            var bestN = -1
            for (key, n) in albumCount[name] ?? [:] where n > bestN {
                bestN = n
                bestKey = key
            }
            let info = bestKey.flatMap { albumInfo[$0] }
            artists.append([
                "name": name, "count": count,
                "album": info?.album ?? "", "song": info?.song ?? "",
                "coverMid": info?.coverMid ?? "", "songMid": info?.songMid ?? "",
                "mediaMid": info?.mediaMid ?? "",
                "songId": info?.songId ?? 0, "type": info?.type ?? -1,
            ])
        }

        // 与 Android 一致: onQQPlaylist 的 data 不带 songs(全量走 onQQSongList),
        // 只有落盘缓存包才合并 songs 供冷启动一次回放。
        let playlist: JSONDict = [
            "total": rawSongs.count,
            "artists": artists,
            "syncedAt": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        return (playlist, songs)
    }

    // MARK: - 收藏同步

    private func favoritesCacheFile() -> URL? {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("MusicStudio", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("qq_favorites.json")
    }

    /// 冷启动缓存包 JSON 字符串(onQQPlaylist 入参, 带 cached/songs/savedAt),
    /// 无缓存回 nil。页面据此静默填充, 后台再刷新。
    func loadFavoritesCacheJSON() -> String? {
        guard let file = favoritesCacheFile(),
              let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data),
              var dict = obj as? JSONDict,
              let songs = QQClient.array(dict["songs"]), !songs.isEmpty else {
            return nil
        }
        dict["cached"] = true
        return QQClient.jsonString(dict)
    }

    private func saveFavoritesCache(playlist: JSONDict, songs: [JSONDict]) {
        guard let file = favoritesCacheFile() else { return }
        var dict = playlist
        dict["songs"] = songs
        dict["savedAt"] = Int64(Date().timeIntervalSince1970 * 1000)
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: file, options: .atomic)
        }
    }

    /// 递归找标题为「我喜欢」的歌单 id(dissid/disstid/id/tid)。
    private static func findLikedId(_ node: Any?, depth: Int) -> String? {
        guard depth <= 8, let node = node else { return nil }
        if let o = dict(node) {
            let title = str(o["title"]).isEmpty
                ? (str(o["diss_name"]).isEmpty ? str(o["dissname"]) : str(o["diss_name"]))
                : str(o["title"])
            if title == "我喜欢" {
                for key in ["dissid", "disstid", "id", "tid"] {
                    let v = str(o[key])
                    if !v.isEmpty, v != "0" { return v }
                }
            }
            for value in o.values {
                if let r = findLikedId(value, depth: depth + 1) { return r }
            }
        } else if let a = array(node) {
            for value in a {
                if let r = findLikedId(value, depth: depth + 1) { return r }
            }
        }
        return nil
    }

    private func commonParams(_ cr: Credential) -> String {
        // g_tk 由 p_skey/skey/musickey 算(Android gTk 同序)
        let key = cr.cookies["p_skey"] ?? cr.cookies["skey"] ?? cr.musicKey
        return "&g_tk=\(QQClient.hash33(key))&loginUin=\(cr.uin)&hostUin=0"
            + "&format=json&inCharset=utf8&outCharset=utf-8&notice=0"
            + "&platform=yqq.json&needNewCode=0"
    }

    /// 同步「我喜欢」: 成功回 (onQQPlaylist 的 data JSON, onQQSongList 的数组 JSON)。
    /// 票据失效回 authExpired(页面引导重登且不清列表), 网络错误回 network。
    /// iOS 网页登录路没有 refresh 凭证, 过期只能明确提示重登(与 Android 网页路一致)。
    func syncFavorites(completion: @escaping (Result<(playlist: String, songs: String), QQError>) -> Void) {
        let cr = loadCredential()
        AppLog.log("sync[stage=start]: loggedIn=\(cr.ok)")
        guard cr.ok else {
            completion(.failure(.authExpired("QQ 登录已过期, 请重新登录同步收藏")))
            return
        }
        let common = commonParams(cr)
        let cookie = cookieHeader(cr)
        let createdURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss"
            + "?hostuin=\(cr.uin)&sin=0&size=200" + common
        getJSON(createdURL, cookie: cookie) { [weak self] result in
            guard let self = self else { return }
            var dissId: String?
            if case .success(let json) = result {
                dissId = QQClient.findLikedId(json, depth: 0)
            }
            if let dissId = dissId {
                self.fetchPlaylistSongs(dissId: dissId, cr: cr, completion: completion)
                return
            }
            // 自建歌单列表没找到 -> 个人主页兜底
            let homeURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg"
                + "?cid=205360838&userid=\(cr.uin)&reqfrom=1" + common
            self.getJSON(homeURL, cookie: cookie) { [weak self] homeResult in
                guard let self = self else { return }
                switch homeResult {
                case .success(let json):
                    if let dissId = QQClient.findLikedId(json, depth: 0) {
                        self.fetchPlaylistSongs(dissId: dissId, cr: cr,
                                                completion: completion)
                    } else {
                        completion(.failure(.authExpired(
                            "没找到「我喜欢」歌单, QQ 登录可能已过期, 请重新登录")))
                    }
                case .failure(let e):
                    completion(.failure(e))
                }
            }
        }
    }

    private func fetchPlaylistSongs(dissId: String, cr: Credential,
                                    completion: @escaping (Result<(playlist: String, songs: String), QQError>) -> Void) {
        let url = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg"
            + "?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(dissId)"
            + commonParams(cr)
        getJSON(url, cookie: cookieHeader(cr)) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                completion(.failure(e))
            case .success(let json):
                let cdlist = QQClient.array(json["cdlist"]) ?? []
                guard let first = cdlist.first.flatMap({ QQClient.dict($0) }),
                      let rawSongs = QQClient.array(first["songlist"]),
                      !rawSongs.isEmpty else {
                    completion(.failure(.authExpired(
                        "歌单读取失败, QQ 登录可能已过期, 请重新登录")))
                    return
                }
                let built = self.buildPlaylist(rawSongs: rawSongs)
                let mmPresent = built.songs.filter {
                    !QQClient.str($0["mediaMid"]).isEmpty
                }.count
                AppLog.log("sync[stage=songlist]: total=\(built.songs.count) "
                           + "mediaMidPresent=\(mmPresent)")
                self.saveFavoritesCache(playlist: built.playlist, songs: built.songs)
                completion(.success((QQClient.jsonString(built.playlist),
                                     QQClient.jsonString(built.songs))))
            }
        }
    }

    /// 导入歌单链接(syncPlaylist/importPlaylist): 从分享链接解析 disstid,
    /// 拉歌单后同收藏格式回传。解析不到 id 明确报错, 不假装成功。
    func importPlaylist(urlString: String,
                        completion: @escaping (Result<(playlist: String, songs: String), QQError>) -> Void) {
        let patterns = [#"(?:disstid|dissid|id)=(\d{4,})"#,
                        #"playlist/(\d{4,})"#, #"/(\d{6,})(?:[/?#]|$)"#]
        var dissId: String?
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: urlString,
                                        range: NSRange(urlString.startIndex...,
                                                       in: urlString)),
                  m.numberOfRanges > 1,
                  let range = Range(m.range(at: 1), in: urlString) else { continue }
            dissId = String(urlString[range])
            break
        }
        guard let id = dissId else {
            completion(.failure(.message("没从链接里认出歌单, 换个 QQ 音乐歌单分享链接试试")))
            return
        }
        AppLog.log("import[stage=start]: dissIdLen=\(id.count)")
        fetchPlaylistSongs(dissId: id, cr: loadCredential(), completion: completion)
    }

    // MARK: - 榜单 / 搜索 / 歌词(未登录尽量可用)

    /// QQ 音乐流行指数榜 topid=4, 回歌曲数组 JSON 字符串。
    func fetchChart(completion: @escaping (Result<String, QQError>) -> Void) {
        let payload: JSONDict = [
            "comm": ["ct": 24, "cv": 0],
            "req_0": [
                "module": "musicToplist.ToplistInfoServer",
                "method": "GetDetail",
                "param": ["topid": 4, "offset": 0, "num": 30, "period": ""],
            ],
        ]
        getMusicu(payload, cookie: cookieHeader(loadCredential())) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                completion(.failure(.message("榜单拉取失败, 检查网络后重试 (\(e.displayText))")))
            case .success(let json):
                let data = QQClient.dict(QQClient.dict(json["req_0"])?["data"])
                let list = QQClient.array(data?["songInfoList"]) ?? []
                let songs = list.compactMap { QQClient.dict($0) }
                    .compactMap { self.normalizeSong($0) }
                if songs.isEmpty {
                    completion(.failure(.message("榜单拉取失败, 检查网络后重试")))
                } else {
                    AppLog.log("chart[stage=done]: total=\(songs.count)")
                    completion(.success(QQClient.jsonString(songs)))
                }
            }
        }
    }

    /// 全平台搜索 DoSearchForQQMusicMobile, 回歌曲数组 JSON 字符串。
    func searchSongs(keyword: String, page: Int,
                     completion: @escaping (Result<String, QQError>) -> Void) {
        let cr = loadCredential()
        let searchId = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let payload: JSONDict = [
            "comm": musicuComm(uin: cr.uin, musicKey: cr.musicKey),
            "req_0": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicMobile",
                "param": [
                    "searchid": searchId, "query": keyword, "search_type": 0,
                    "page_num": max(1, page), "num_per_page": 30,
                    "highlight": 0, "grp": 1,
                    "remoteplace": "sizer.newclient.song",
                    "selectors": JSONDict(), "vec_selectors": [Any](),
                ],
            ],
        ]
        postMusicu(payload, cookie: cr.ok ? favCookieHeader(cr) : "",
                   retryOnIo: true) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                completion(.failure(e))
            case .success(let json):
                let r0 = QQClient.dict(json["req_0"])
                let code = QQClient.int(r0?["code"], -1)
                let body = QQClient.dict(QQClient.dict(r0?["data"])?["body"])
                var list = QQClient.array(body?["item_song"])
                if list == nil, let song = QQClient.dict(body?["song"]) {
                    list = QQClient.array(song["list"])
                }
                AppLog.log("search[stage=done]: code=\(code) "
                           + "count=\(list?.count ?? 0) kwLen=\(keyword.count)")
                guard code == 0 else {
                    completion(.failure(.message("QQ 搜索失败 code=\(code)")))
                    return
                }
                let songs = (list ?? []).compactMap { QQClient.dict($0) }
                    .compactMap { self.normalizeSong($0) }
                completion(.success(QQClient.jsonString(songs)))
            }
        }
    }

    /// 按 songMid 拉歌词(LRC 原文, nobase64 明文)。失败回空串, 页面显「暂无歌词」。
    func fetchLyric(songMid: String, completion: @escaping (String) -> Void) {
        guard QQClient.validMid(songMid) else { completion(""); return }
        let url = "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg"
            + "?songmid=\(QQClient.encodeQuery(songMid))&format=json&nobase64=1"
        getJSON(url, cookie: cookieHeader(loadCredential())) { result in
            switch result {
            case .success(let json):
                completion(QQClient.str(json["lyric"]))
            case .failure:
                AppLog.log("lyric[stage=fail]")
                completion("")
            }
        }
    }

    // MARK: - 歌曲详情补字段(media_mid / songId+type)

    private static func findMediaMid(_ node: Any?, depth: Int) -> String {
        guard depth <= 8, let node = node else { return "" }
        if let o = dict(node) {
            let mm = extractMediaMid(o)
            if !mm.isEmpty { return mm }
            for value in o.values {
                let r = findMediaMid(value, depth: depth + 1)
                if !r.isEmpty { return r }
            }
        } else if let a = array(node) {
            for value in a {
                let r = findMediaMid(value, depth: depth + 1)
                if !r.isEmpty { return r }
            }
        }
        return ""
    }

    private static func findSongRef(_ node: Any?, songMid: String,
                                    depth: Int) -> (id: Int64, type: Int)? {
        guard depth <= 8, let node = node else { return nil }
        if let o = dict(node) {
            if str(o["mid"]) == songMid {
                let id = extractSongId(o)
                if id > 0 { return (id, extractSongType(o)) }
            }
            if let ti = dict(o["track_info"]) {
                let id = extractSongId(ti)
                if id > 0 { return (id, extractSongType(ti)) }
            }
            for value in o.values {
                if let r = findSongRef(value, songMid: songMid, depth: depth + 1) {
                    return r
                }
            }
        } else if let a = array(node) {
            for value in a {
                if let r = findSongRef(value, songMid: songMid, depth: depth + 1) {
                    return r
                }
            }
        }
        return nil
    }

    /// pf_song_detail 优先, single_song 兜底, 回详情 JSON(两条路都失败回 nil)。
    private func fetchSongDetail(songMid: String,
                                 completion: @escaping (JSONDict?) -> Void) {
        let cr = loadCredential()
        let payload: JSONDict = [
            "comm": ["ct": 24, "cv": 0, "format": "json"],
            "req_0": [
                "module": "music.pf_song_detail_svr",
                "method": "get_song_detail_yqq",
                "param": ["song_mid": songMid],
            ],
        ]
        getMusicu(payload, cookie: cookieHeader(cr)) { [weak self] result in
            guard let self = self else { completion(nil); return }
            if case .success(let json) = result,
               !QQClient.findMediaMid(json, depth: 0).isEmpty
                || QQClient.findSongRef(json, songMid: songMid, depth: 0) != nil {
                completion(json)
                return
            }
            let url = "https://c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg"
                + "?songmid=\(QQClient.encodeQuery(songMid))"
                + "&tpl=yqq_song_detail&format=json"
                + "&g_tk=\(QQClient.hash33(cr.cookies["p_skey"] ?? cr.musicKey))"
                + "&loginUin=\(cr.uin.isEmpty ? "0" : cr.uin)&hostUin=0"
                + "&inCharset=utf8&outCharset=utf-8&notice=0"
                + "&platform=yqq.json&needNewCode=0"
            self.getJSON(url, cookie: self.cookieHeader(cr), retry: false) { r2 in
                if case .success(let json) = r2 { completion(json) }
                else { completion(nil) }
            }
        }
    }

    private func fetchMediaMid(songMid: String,
                               completion: @escaping (String) -> Void) {
        fetchSongDetail(songMid: songMid) { json in
            let mm = json.map { QQClient.findMediaMid($0, depth: 0) } ?? ""
            AppLog.log("play[stage=detail-media-mid]: found=\(!mm.isEmpty) "
                       + "eqSongMid=\(mm == songMid)")
            completion(mm)
        }
    }

    /// 旧缓存无数字 id/type 时按 mid 查详情换。查不到回 (0,-1)。
    private func fetchSongRef(songMid: String, needType: Bool,
                              completion: @escaping ((id: Int64, type: Int)) -> Void) {
        guard QQClient.validMid(songMid) else { completion((0, -1)); return }
        if let cached = cachedSongRef(mid: songMid), cached.id > 0,
           !needType || cached.type >= 0 {
            completion(cached)
            return
        }
        let cached = cachedSongRef(mid: songMid)
        fetchSongDetail(songMid: songMid) { [weak self] json in
            if let json = json,
               let ref = QQClient.findSongRef(json, songMid: songMid, depth: 0) {
                self?.rememberSongRef(mid: songMid, id: ref.id, type: ref.type)
                AppLog.log("fav[stage=detail-ref]: found=true type=\(ref.type)")
                completion(ref)
            } else {
                AppLog.log("fav[stage=detail-ref]: found=false")
                completion(cached ?? (0, -1))
            }
        }
    }

    // MARK: - 收藏数 / 收藏写入

    /// songType 映射: 原始 type 0/1->0, 5/111/112/113 原值, 其余(含未知 -1)->1。
    private static func mapSongType(_ rawType: Int) -> Int {
        if rawType == 0 || rawType == 1 { return 0 }
        if [5, 111, 112, 113].contains(rawType) { return rawType }
        return 1
    }

    private static func formatFavNumber(_ n: Int64) -> String {
        if n < 10_000 { return String(n) }
        let wan = (Double(n) / 1000.0).rounded() / 10.0
        var s = String(format: "%.1f", wan)
        if s.hasSuffix(".0") { s = String(s.dropLast(2)) }
        return s + "万"
    }

    /// 从 data 取 m_show/m_numbers: 兼容 {id:值} map / [值] 数组 / 直接值,
    /// 层级不固定时递归找。
    private static func findFavValue(_ node: Any?, key: String,
                                     songId: Int64, depth: Int) -> Any? {
        guard depth <= 8, let node = node else { return nil }
        if let o = dict(node) {
            if let v = o[key], !(v is NSNull) {
                if let m = dict(v) {
                    if let hit = m[String(songId)], !(hit is NSNull) { return hit }
                    if m.count == 1, let only = m.values.first,
                       !(only is NSNull) { return only }
                } else if let a = array(v) {
                    if let first = a.first, !(first is NSNull) { return first }
                } else {
                    return v
                }
            }
            for value in o.values {
                if let r = findFavValue(value, key: key, songId: songId,
                                        depth: depth + 1) { return r }
            }
        } else if let a = array(node) {
            for value in a {
                if let r = findFavValue(value, key: key, songId: songId,
                                        depth: depth + 1) { return r }
            }
        }
        return nil
    }

    private static func parseFavLong(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String {
            return Int64(s.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: ",", with: "")) ?? -1
        }
        return -1
    }

    private static func parseShowNumber(_ show: String) -> Int64 {
        let s = show.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: "")
        if s.hasSuffix("万"), let d = Double(s.dropLast()) {
            return Int64((d * 10_000).rounded())
        }
        return Int64(s) ?? -1
    }

    /// 收藏数: SongFavRead/GetSongFansNumberById, param {v_songId:[id]}。
    /// songId<=0 先查详情换 id。未登录也尝试(uin=0), 失败回 empty。
    func fetchFavCount(songMid: String, songId: Int64,
                       completion: @escaping (FavCount) -> Void) {
        guard QQClient.validMid(songMid) else { completion(.empty); return }
        let proceed: (Int64) -> Void = { [weak self] id in
            guard let self = self, id > 0 else {
                AppLog.log("fav[stage=count]: no songId for mid, give up")
                completion(.empty)
                return
            }
            let cr = self.loadCredential()
            let payload: JSONDict = [
                "comm": self.musicuComm(uin: cr.ok ? cr.uin : "0",
                                        musicKey: cr.ok ? cr.musicKey : ""),
                "req_0": [
                    "module": "music.musicasset.SongFavRead",
                    "method": "GetSongFansNumberById",
                    "param": ["v_songId": [id]],
                ],
            ]
            self.postMusicu(payload, cookie: self.favCookieHeader(cr),
                            retryOnIo: true) { result in
                guard case .success(let json) = result else {
                    AppLog.log("fav[stage=count-fail]")
                    completion(.empty)
                    return
                }
                let r0 = QQClient.dict(json["req_0"])
                let code = r0.map { QQClient.int($0["code"], -1) }
                    ?? QQClient.int(json["code"], -1)
                guard code == 0 else {
                    AppLog.log("fav[stage=count]: code=\(code) logged=\(cr.ok)")
                    completion(.empty)
                    return
                }
                let showV = QQClient.findFavValue(json, key: "m_show",
                                                  songId: id, depth: 0)
                let numV = QQClient.findFavValue(json, key: "m_numbers",
                                                 songId: id, depth: 0)
                var show = showV.map { QQClient.str($0) }
                    .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if show == "null" { show = "" }
                var number = QQClient.parseFavLong(numV)
                if number < 0 { number = QQClient.parseShowNumber(show) }
                if show.isEmpty, numV != nil, number >= 0 {
                    show = QQClient.formatFavNumber(number)
                }
                if number < 0 { number = 0 }
                AppLog.log("fav[stage=count]: code=0 logged=\(cr.ok) "
                           + "hasShow=\(!show.isEmpty) number=\(number)")
                completion(FavCount(show: show, number: number))
            }
        }
        if songId > 0 {
            proceed(songId)
        } else {
            fetchSongRef(songMid: songMid, needType: false) { proceed($0.id) }
        }
    }

    private struct FavAttempt {
        var ok = false
        var authLike = false
        var code = -1
        var retCode = -999
        var err = ""
    }

    private static func isAuthCode(_ code: Int) -> Bool {
        // 80092 是 dirId 问题非登录(Android v3.1.1 实证), 不在此列
        [1000, -1000, 2000, 10001, 401, 403].contains(code)
    }

    /// 收藏写入单次尝试: 成功判据 code==0 && (retCode==0 || retCode 缺失)。
    private func setFavoriteOnce(cr: Credential, songId: Int64, mappedType: Int,
                                 add: Bool, tid: Int64,
                                 completion: @escaping (FavAttempt) -> Void) {
        let payload: JSONDict = [
            "comm": musicuComm(uin: cr.uin, musicKey: cr.musicKey),
            "req_0": [
                "module": "music.musicasset.PlaylistDetailWrite",
                "method": add ? "AddSonglist" : "DelSonglist",
                "param": [
                    "dirId": 201, "tid": tid, "bFmtUtf8": true,
                    "v_songInfo": [["songId": songId,
                                    "songType": mappedType] as [String: Any]],
                ],
            ],
        ]
        postMusicu(payload, cookie: favCookieHeader(cr),
                   retryOnIo: false) { result in
            var a = FavAttempt()
            switch result {
            case .failure(.authExpired):
                a.authLike = true
                a.err = "login"
            case .failure(.network):
                a.err = "network"
            case .failure(.message):
                a.err = "error"
            case .success(let json):
                let r0 = QQClient.dict(json["req_0"])
                a.code = r0.map { QQClient.int($0["code"], -1) }
                    ?? QQClient.int(json["code"], -1)
                let data = QQClient.dict(r0?["data"])
                a.retCode = data.map { QQClient.int($0["retCode"], -999) } ?? -999
                a.ok = a.code == 0 && (a.retCode == 0 || a.retCode == -999)
                a.authLike = QQClient.isAuthCode(a.code)
                    || QQClient.isAuthCode(a.retCode)
                a.err = a.ok ? "" : "code_\(a.code)_ret_\(a.retCode)"
            }
            AppLog.log("fav[stage=write]: add=\(add) mappedType=\(mappedType) "
                       + "code=\(a.code) retCode=\(a.retCode) ok=\(a.ok) "
                       + "authLike=\(a.authLike) tid=\(tid)")
            completion(a)
        }
    }

    /// 80092 时取「我喜欢」真实 tid(dissid)重试。失败回 0。
    private func fetchLikedTid(cr: Credential,
                               completion: @escaping (Int64) -> Void) {
        let url = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss"
            + "?hostuin=\(cr.uin)&sin=0&size=200" + commonParams(cr)
        getJSON(url, cookie: cookieHeader(cr)) { result in
            var tid: Int64 = 0
            if case .success(let json) = result,
               let dissId = QQClient.findLikedId(json, depth: 0) {
                tid = Int64(dissId) ?? 0
            }
            AppLog.log("fav[stage=tid]: found=\(tid > 0)")
            completion(tid)
        }
    }

    /// 旧通道兜底: 加 midlist+typelist13, 删 ids+types3, g_tk 常量 5381。
    private func setFavoriteLegacy(cr: Credential, songMid: String,
                                   songId: Int64, add: Bool,
                                   completion: @escaping (FavoriteResult) -> Void) {
        let urlString: String
        if add {
            urlString = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_music_add2songdir.fcg"
                + "?g_tk=5381&midlist=\(QQClient.encodeQuery(songMid))"
                + "&typelist=13&dirid=201&addtype=&formsender=4&r2=0&r3=1&utf8=1"
        } else {
            urlString = "https://c.y.qq.com/qzone/fcgi-bin/fcg_music_delbatchsong.fcg"
                + "?g_tk=5381&loginUin=\(cr.uin)&hostUin=0&format=json"
                + "&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.post"
                + "&needNewCode=0&uin=\(cr.uin)&dirid=201&ids=\(songId)"
                + "&source=103&types=3&formsender=4&flag=2&utf8=1&from=3"
        }
        guard let url = URL(string: urlString) else {
            completion(FavoriteResult(ok: false, err: "legacy_error"))
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://y.qq.com/n/yqq/playlist",
                     forHTTPHeaderField: "Referer")
        req.setValue(QQClient.desktopUA, forHTTPHeaderField: "User-Agent")
        req.setValue(favCookieHeader(cr), forHTTPHeaderField: "Cookie")
        perform(req) { result in
            switch result {
            case .success(let json):
                let code = QQClient.int(json["code"], -1)
                AppLog.log("fav[stage=legacy]: add=\(add) code=\(code)")
                if code == 0 {
                    completion(FavoriteResult(ok: true, err: ""))
                } else {
                    completion(FavoriteResult(
                        ok: false, err: code == 1000 ? "login" : "legacy_\(code)"))
                }
            case .failure:
                AppLog.log("fav[stage=legacy]: fail")
                completion(FavoriteResult(ok: false, err: "legacy_error"))
            }
        }
    }

    /// 收藏/取消收藏: dirId=201(我喜欢)。songType 候选序与 Android v3.1.1
    /// 一致: 首试 13, 再映射档/另一档/原始 type; 80092 带 tid 重试;
    /// 全失败走旧通道。iOS 无 refresh 凭证, authLike 不续期直接换档/旧通道,
    /// 最终失败 err 透传(login 时页面提示重登)。未登录 err="login"。
    func setFavorite(songMid: String, songId: Int64, rawType: Int, add: Bool,
                     completion: @escaping (FavoriteResult) -> Void) {
        guard QQClient.validMid(songMid) else {
            completion(FavoriteResult(ok: false, err: "bad_mid"))
            return
        }
        let cr = loadCredential()
        guard cr.ok else {
            AppLog.log("fav[stage=write]: add=\(add) not logged in")
            completion(FavoriteResult(ok: false, err: "login"))
            return
        }
        var id = songId
        var type = rawType
        if type <= 0, let cached = cachedSongRef(mid: songMid) {
            type = cached.type
            if id <= 0 { id = cached.id }
        }
        let proceed: (Int64, Int) -> Void = { [weak self] finalId, finalType in
            guard let self = self else { return }
            guard finalId > 0 else {
                AppLog.log("fav[stage=write]: add=\(add) no songId for mid")
                completion(FavoriteResult(ok: false, err: "no_song_id"))
                return
            }
            let mapped = QQClient.mapSongType(finalType)
            var candidates: [Int] = []
            for t in [13, mapped, mapped == 0 ? 1 : 0]
            + (finalType > 0 ? [finalType] : []) where !candidates.contains(t) {
                candidates.append(t)
            }
            AppLog.log("fav[stage=write]: type-resolve add=\(add) "
                       + "pageType=\(rawType) rawType=\(finalType) mappedType=\(mapped)")
            self.tryFavoriteCandidates(cr: cr, songMid: songMid, songId: finalId,
                                       candidates: candidates, add: add,
                                       lastErr: "error", completion: completion)
        }
        if id <= 0 || type <= 0 {
            fetchSongRef(songMid: songMid, needType: type <= 0) { ref in
                let finalId = id > 0 ? id : ref.id
                // 详情找到歌曲才采信其 type; 查不到保留页面/缓存 type 靠换档兜底
                let finalType = (type <= 0 && ref.id > 0) ? ref.type : type
                proceed(finalId, finalType)
            }
        } else {
            proceed(id, type)
        }
    }

    private func tryFavoriteCandidates(cr: Credential, songMid: String,
                                       songId: Int64, candidates: [Int],
                                       add: Bool, lastErr: String,
                                       completion: @escaping (FavoriteResult) -> Void) {
        guard let mapped = candidates.first else {
            setFavoriteLegacy(cr: cr, songMid: songMid, songId: songId,
                              add: add) { legacy in
                if legacy.ok {
                    completion(legacy)
                } else {
                    completion(FavoriteResult(ok: false,
                                              err: lastErr == "error"
                                                ? legacy.err : lastErr))
                }
            }
            return
        }
        let rest = Array(candidates.dropFirst())
        setFavoriteOnce(cr: cr, songId: songId, mappedType: mapped, add: add,
                        tid: 0) { [weak self] attempt in
            guard let self = self else { return }
            if attempt.ok {
                completion(FavoriteResult(ok: true, err: ""))
                return
            }
            if attempt.code == 80092 || attempt.retCode == 80092 {
                self.fetchLikedTid(cr: cr) { [weak self] tid in
                    guard let self = self, tid > 0 else {
                        self?.tryFavoriteCandidates(
                            cr: cr, songMid: songMid, songId: songId,
                            candidates: rest, add: add, lastErr: attempt.err,
                            completion: completion)
                        return
                    }
                    self.setFavoriteOnce(cr: cr, songId: songId,
                                         mappedType: mapped, add: add,
                                         tid: tid) { retry in
                        if retry.ok {
                            completion(FavoriteResult(ok: true, err: ""))
                        } else {
                            self.tryFavoriteCandidates(
                                cr: cr, songMid: songMid, songId: songId,
                                candidates: rest, add: add, lastErr: retry.err,
                                completion: completion)
                        }
                    }
                }
                return
            }
            self.tryFavoriteCandidates(cr: cr, songMid: songMid, songId: songId,
                                       candidates: rest, add: add,
                                       lastErr: attempt.err,
                                       completion: completion)
        }
    }

    // MARK: - 取流(vkey)

    private static let playFormats: [(prefix: String, ext: String)] = [
        ("M800", ".mp3"), ("M500", ".mp3"), ("C400", ".m4a"),
    ]

    /// 获取播放候选(降档序 M800->M500->C400, 已探活剔除明确 4xx)。
    /// filename 用 media_mid 拼, songmid 参数始终是 songMid;
    /// mediaMid 缺失先查详情补, 探活全灭换 filename 变体重试(同 Android)。
    func playCandidates(songMid: String, mediaMid: String,
                        completion: @escaping (Result<[PlayCandidate], QQError>) -> Void) {
        guard QQClient.validMid(songMid) else {
            completion(.failure(.message("歌曲标识无效, 无法播放")))
            return
        }
        if QQClient.validMid(mediaMid) {
            tryFilenameVariants(songMid: songMid,
                                queue: [(mediaMid, "media_mid(page)")],
                                tried: [], completion: completion)
        } else {
            fetchMediaMid(songMid: songMid) { [weak self] detail in
                guard let self = self else { return }
                if !detail.isEmpty {
                    self.tryFilenameVariants(
                        songMid: songMid,
                        queue: [(detail, "media_mid(detail)")],
                        tried: [], completion: completion)
                } else {
                    self.tryFilenameVariants(
                        songMid: songMid,
                        queue: [(songMid, "songmid(fallback)")],
                        tried: [], completion: completion)
                }
            }
        }
    }

    private func tryFilenameVariants(songMid: String,
                                     queue: [(mid: String, source: String)],
                                     tried: Set<String>,
                                     completion: @escaping (Result<[PlayCandidate], QQError>) -> Void) {
        guard let cur = queue.first else {
            completion(.failure(.message(
                "这首歌的音源文件不存在(上游404), 已换 filename 重试仍失败, 请换一首或导出日志")))
            return
        }
        var tried = tried
        if tried.contains(cur.mid) {
            tryFilenameVariants(songMid: songMid, queue: Array(queue.dropFirst()),
                                tried: tried, completion: completion)
            return
        }
        tried.insert(cur.mid)
        playCandidatesOnce(songMid: songMid, filenameMid: cur.mid,
                           source: cur.source) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                completion(.failure(e))
            case .success(let cands):
                self.probeCandidates(cands) { [weak self] kept, allDead in
                    guard let self = self else { return }
                    if !kept.isEmpty {
                        completion(.success(kept))
                        return
                    }
                    if !allDead {
                        // 探活 inconclusive(网络异常): 不误杀, 原候选交播放层试
                        completion(.success(cands))
                        return
                    }
                    AppLog.log("play[stage=probe]: all upstream-error "
                               + "source=\(cur.source), switch filename variant")
                    var next = Array(queue.dropFirst())
                    if cur.mid != songMid, !tried.contains(songMid) {
                        next.append((songMid, "songmid(variant)"))
                    }
                    if cur.source.hasPrefix("media_mid(page)") {
                        self.fetchMediaMid(songMid: songMid) { detail in
                            if !detail.isEmpty, !tried.contains(detail) {
                                next.append((detail, "media_mid(detail-variant)"))
                            }
                            self.tryFilenameVariants(songMid: songMid, queue: next,
                                                     tried: tried,
                                                     completion: completion)
                        }
                    } else {
                        self.tryFilenameVariants(songMid: songMid, queue: next,
                                                 tried: tried,
                                                 completion: completion)
                    }
                }
            }
        }
    }

    private func playCandidatesOnce(songMid: String, filenameMid: String,
                                    source: String,
                                    completion: @escaping (Result<[PlayCandidate], QQError>) -> Void) {
        let cr = loadCredential()
        let logged = cr.ok
        let uin = logged ? cr.uin : "0"
        let guid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let payload: JSONDict = [
            "comm": ["uin": Int64(uin) ?? 0, "format": "json",
                     "ct": 24, "cv": 0],
            "req_0": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": [
                    "guid": guid,
                    "songmid": QQClient.playFormats.map { _ in songMid },
                    "songtype": QQClient.playFormats.map { _ in 0 },
                    "filename": QQClient.playFormats.map {
                        $0.prefix + filenameMid + $0.ext
                    },
                    "uin": uin,
                    "loginflag": logged ? 1 : 0,
                    "platform": "20",
                ],
            ],
        ]
        AppLog.log("play[stage=vkey-req]: logged=\(logged) filenameSource=\(source) "
                   + "mediaEqSongMid=\(filenameMid == songMid)")
        getMusicu(payload, cookie: cookieHeader(cr)) { result in
            switch result {
            case .failure(let e):
                completion(.failure(.message("获取播放地址失败, 请稍后重试 (\(e.displayText))")))
            case .success(let json):
                let r0 = QQClient.dict(json["req_0"])
                let data = QQClient.dict(r0?["data"])
                AppLog.log("play[stage=vkey-resp]: reqCode="
                           + "\(QQClient.int(r0?["code"], -1)) hasData=\(data != nil)")
                guard let data = data,
                      let infos = QQClient.array(data["midurlinfo"]),
                      !infos.isEmpty,
                      let sip = QQClient.array(data["sip"]),
                      let hostRaw = sip.first.map({ QQClient.str($0) }),
                      !hostRaw.isEmpty else {
                    completion(.failure(.message("获取播放地址失败, 请稍后重试")))
                    return
                }
                var host = hostRaw
                if host.hasPrefix("http://") {
                    host = "https://" + host.dropFirst("http://".count)
                }
                var out: [(candidate: PlayCandidate, result: Int, rank: Int)] = []
                for (i, raw) in infos.enumerated() {
                    guard let info = QQClient.dict(raw) else { continue }
                    let fn = QQClient.str(info["filename"])
                    var label = i < QQClient.playFormats.count
                        ? QQClient.playFormats[i].prefix + QQClient.playFormats[i].ext
                        : "fmt\(i)"
                    var rank = QQClient.playFormats.count
                    for (r, f) in QQClient.playFormats.enumerated()
                    where fn.hasPrefix(f.prefix) {
                        label = f.prefix + f.ext
                        rank = r
                    }
                    let purl = QQClient.str(info["purl"])
                    let res = QQClient.int(info["result"], -1)
                    AppLog.log("play[stage=vkey-info]: idx=\(i) label=\(label) "
                               + "result=\(res) purlLen=\(purl.count) "
                               + "filenameSource=\(source)")
                    if !purl.isEmpty, let url = URL(string: host + purl) {
                        out.append((PlayCandidate(label: label, url: url),
                                    res, rank))
                    }
                }
                out.sort {
                    let ra = $0.result == 0 ? 0 : 1
                    let rb = $1.result == 0 ? 0 : 1
                    if ra != rb { return ra < rb }
                    return $0.rank < $1.rank
                }
                AppLog.log("play[stage=vkey-done]: logged=\(logged) "
                           + "filenameSource=\(source) "
                           + "candidates=\(out.count)/\(infos.count)")
                if out.isEmpty {
                    completion(.failure(.message(logged
                        ? "这首歌暂时无法播放(登录可能过期或需会员), 请到账号页重新登录后重试"
                        : "这首预览不了(需要登录或会员), 换一首或登录 QQ")))
                } else {
                    completion(.success(out.map { $0.candidate }))
                }
            }
        }
    }

    /// 候选探活: Range bytes=0-1023 GET。200/206 可用;
    /// 401/403/404/410 明确剔除; 其它/网络异常保留交播放层。
    private func probeCandidates(_ cands: [PlayCandidate],
                                 completion: @escaping ([PlayCandidate], Bool) -> Void) {
        var kept: [PlayCandidate] = []
        var definitive = 0
        func step(_ index: Int) {
            guard index < cands.count else {
                completion(kept, !cands.isEmpty && definitive == cands.count)
                return
            }
            let cand = cands[index]
            var req = URLRequest(url: cand.url)
            req.timeoutInterval = 4
            req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            req.setValue(QQClient.apiUA, forHTTPHeaderField: "User-Agent")
            req.setValue("*/*", forHTTPHeaderField: "Accept")
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            let t0 = Date()
            session.dataTask(with: req) { _, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                let dead = [401, 403, 404, 410].contains(status)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                AppLog.log("play[stage=probe]: label=\(cand.label) "
                           + "status=\(status) ms=\(ms) \(dead ? "drop" : "keep")")
                if dead { definitive += 1 } else { kept.append(cand) }
                step(index + 1)
            }.resume()
        }
        step(0)
    }

    // MARK: - 封面(缓存 + 主色)

    /// 封面磁盘缓存目录(Caches/covers), clearCache 清这里。
    static func coverCacheDir() -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }

    /// 封面图数据: 本地 bundle Web/covers 优先, 其次磁盘缓存, 最后远程下载落缓存。
    func coverImageData(coverMid: String,
                        completion: @escaping (Data?) -> Void) {
        guard QQClient.validMid(coverMid) else { completion(nil); return }
        // bundle 内封面(页面 coverSrc 同源): Web/assets/covers/{mid}.jpg,
        // 兼容 Web/covers/{mid}.jpg
        if let webDir = Bundle.main.url(forResource: "Web", withExtension: nil) {
            for sub in ["assets/covers", "covers"] {
                let local = webDir.appendingPathComponent(
                    "\(sub)/\(coverMid).jpg")
                if let data = try? Data(contentsOf: local), !data.isEmpty {
                    completion(data)
                    return
                }
            }
        }
        let cacheFile = QQClient.coverCacheDir()?
            .appendingPathComponent("\(coverMid).jpg")
        if let cacheFile = cacheFile,
           let data = try? Data(contentsOf: cacheFile), !data.isEmpty {
            completion(data)
            return
        }
        guard let url = URL(string: "https://y.gtimg.cn/music/photo_new/"
                            + "T002R300x300M000\(coverMid).jpg") else {
            completion(nil)
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(QQClient.apiUA, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data = data, !data.isEmpty, status == 200,
                  UIImage(data: data) != nil else {
                completion(nil)
                return
            }
            if let cacheFile = cacheFile {
                try? data.write(to: cacheFile, options: .atomic)
                QQClient.pruneCoverCache()
            }
            completion(data)
        }.resume()
    }

    /// 封面缓存最多留 200 张, 超了删最旧的。
    private static func pruneCoverCache() {
        guard let dir = coverCacheDir() else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
            files.count > 200 else { return }
        let sorted = files.sorted {
            let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return d0 < d1
        }
        for f in sorted.prefix(files.count - 200) {
            try? fm.removeItem(at: f)
        }
    }

    /// 封面主色: 32x32 采样, 高饱和色相分桶加权(同页面/Android 算法),
    /// 回 rgb(r,g,b) 或空串(页面回退主题色)。
    func coverColor(coverMid: String, completion: @escaping (String) -> Void) {
        coverImageData(coverMid: coverMid) { data in
            guard let data = data, let image = UIImage(data: data),
                  let cg = image.cgImage else {
                completion("")
                return
            }
            let n = 32
            var pixels = [UInt8](repeating: 0, count: n * n * 4)
            guard let ctx = CGContext(
                data: &pixels, width: n, height: n, bitsPerComponent: 8,
                bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                completion("")
                return
            }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))

            var buckets = [[Double]](repeating: [0, 0, 0, 0], count: 24)
            var all: [Double] = [0, 0, 0, 0]
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let r = Double(pixels[i])
                let g = Double(pixels[i + 1])
                let b = Double(pixels[i + 2])
                all[0] += r; all[1] += g; all[2] += b; all[3] += 1
                let mx = max(r, max(g, b))
                let mn = min(r, min(g, b))
                let light = (mx + mn) / 510.0
                let sat = mx == 0 ? 0 : (mx - mn) / mx
                if sat < 0.28 || light < 0.12 || light > 0.88 { continue }
                var h: Double
                if mx == r {
                    h = ((g - b) / (mx - mn)).truncatingRemainder(dividingBy: 6)
                } else if mx == g {
                    h = (b - r) / (mx - mn) + 2
                } else {
                    h = (r - g) / (mx - mn) + 4
                }
                h = (h * 60 + 360).truncatingRemainder(dividingBy: 360)
                let k = Int(h / 15) % 24
                let w = sat * sat
                buckets[k][0] += r * w
                buckets[k][1] += g * w
                buckets[k][2] += b * w
                buckets[k][3] += w
            }
            var best: [Double]?
            var bestW = 0.0
            for bk in buckets where bk[3] > bestW {
                bestW = bk[3]
                best = bk
            }
            var rgb: [Double]
            if let best = best, bestW > 2 {
                rgb = [best[0] / best[3], best[1] / best[3], best[2] / best[3]]
            } else {
                rgb = [all[0] / all[3], all[1] / all[3], all[2] / all[3]]
            }
            for i in 0..<3 { rgb[i] += (255 - rgb[i]) * 0.12 }
            let mx2 = max(rgb[0], max(rgb[1], rgb[2]))
            if mx2 < 175 {
                let scale = 175 / max(mx2, 1)
                for i in 0..<3 { rgb[i] = min(255, rgb[i] * scale) }
            }
            let avg = (rgb[0] + rgb[1] + rgb[2]) / 3
            let out = rgb.map { v -> Int in
                Int((avg + (v - avg) * 1.28).rounded())
                    .clamped(to: 0...255)
            }
            completion("rgb(\(out[0]),\(out[1]),\(out[2]))")
        }
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
