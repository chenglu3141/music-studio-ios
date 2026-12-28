import Foundation

/// 本机诊断日志: 内存环 + 文件轮转(2MB x2), 强脱敏。
/// 只记步骤/阶段码/状态码/长度/有无, 绝不记密码/票据/授权码/完整签名 URL。
/// 账号页「查看/复制/导出日志」经桥回传, 无需服务器。与 Android AppLog 对齐。
enum AppLog {

    private static let bufferMax = 300_000
    private static let fileMax: Int64 = 2 * 1024 * 1024
    private static let lock = NSLock()
    private static var buffer = ""
    private static var fileURL: URL?
    private static var writesSinceRotateCheck = 0

    /// 日志版本号: 每次写入 +1, 供桥判断是否需要把 getLog 缓存推给页面。
    private(set) static var version = 0

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// 启动时调用一次: 定日志文件位置(Library/Application Support)。
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        if fileURL != nil { return }
        let fm = FileManager.default
        if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = base.appendingPathComponent("MusicStudio", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            fileURL = dir.appendingPathComponent("musictree-log.txt")
        }
    }

    static func log(_ msg: String) {
        let line = formatter.string(from: Date()) + " " + sanitize(msg) + "\n"
        lock.lock()
        defer { lock.unlock() }
        version += 1
        buffer += line
        if buffer.count > bufferMax {
            buffer = String(buffer.suffix(bufferMax))
        }
        guard let file = fileURL else { return }
        writesSinceRotateCheck += 1
        if writesSinceRotateCheck >= 50 {
            writesSinceRotateCheck = 0
            rotateIfNeeded(file)
        }
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: file.path),
               let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: file)
            }
        }
    }

    /// 超 2MB 轮转: 当前 -> .1(覆盖旧 .1), 总量封顶约 4MB。调用方须持锁。
    private static func rotateIfNeeded(_ file: URL) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > fileMax else { return }
        let old = URL(fileURLWithPath: file.path + ".1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: file, to: old)
    }

    /// 优先读日志文件尾部(含上次运行), 没有再用内存缓冲。读时再脱敏兜底。
    static func dumpTail(_ maxChars: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        var text = ""
        if let file = fileURL {
            text = readTail(file, maxChars: maxChars)
            if text.count < maxChars {
                let old = URL(fileURLWithPath: file.path + ".1")
                let head = readTail(old, maxChars: maxChars - text.count)
                text = head + text
            }
        }
        if text.isEmpty { text = buffer }
        if text.count > maxChars { text = String(text.suffix(maxChars)) }
        return sanitize(text)
    }

    /// 只读文件尾部字节, 不整文件进内存; UTF-8 中文 3 字节, 按 3 倍预留。
    private static func readTail(_ file: URL, maxChars: Int) -> String {
        let fm = FileManager.default
        guard maxChars > 0,
              let attrs = try? fm.attributesOfItem(atPath: file.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0,
              let handle = try? FileHandle(forReadingFrom: file) else { return "" }
        defer { try? handle.close() }
        let want = min(size, Int64(maxChars) * 3)
        handle.seek(toFileOffset: UInt64(size - want))
        let data = handle.readData(ofLength: Int(want))
        var text = String(decoding: data, as: UTF8.self)
        if want < size, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        return text
    }

    // MARK: - 脱敏(与 Android AppLog.sanitize 同规则)

    private static let sanitizeRules: [(String, String)] = [
        // 1) URL 只留 scheme://host/path, query 全抹(签名/vkey/check_sig 都在 query)
        (#"(?i)(https?://[^\s"'<>]+?)[?#][^\s"'<>]*"#, "$1?***"),
        // 2) Cookie 头整段抹掉
        (#"(?i)(cookie\s*[:=]\s*)[^\n]+"#, "$1***"),
        // 3) 凭据 + 身份标识 key=value / "key":"value"
        (#"(?i)((?:[a-z0-9]+_)?(?:code|token|key|sig|secret|password|passwd|pwd|ticket|credential|authorization|ptsigx|qrsig|ptqrtoken|g_tk|authkey|ekey|purl|vkey|guid|uin|openid|open_id|musicid|musickey|userid|user_id|auth_time)|refreshKey|refreshToken|loginUin|hostUin|accessToken)(["']?\s*[:=]\s*["']?)[^&"'\s,;}\]]+"#,
         "$1$2***"),
        (#"(?i)(bearer\s+)[a-z0-9._~+/=-]+"#, "$1***"),
        // 4) 常见 cookie 名=值 兜底
        (#"(?i)\b(ptcz|pt2gguin|RK|lskey|supertoken|superuin|pt_recent_uins|p_uin|pt4_token|o_cookie|qm_keyst|qqmusic_key|p_skey|skey)=[^;\s]+"#,
         "$1=***"),
    ]

    private static let compiledRules: [(NSRegularExpression, String)] = sanitizeRules.compactMap { pattern, template in
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (re, template)
    }

    static func sanitize(_ s: String) -> String {
        var out = s
        for (re, template) in compiledRules {
            out = re.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out),
                withTemplate: template)
        }
        return out
    }
}
