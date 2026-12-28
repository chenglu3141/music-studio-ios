import UIKit
import WebKit

/// 主界面: 全屏 WKWebView 加载 bundle 内 Web/index.html(原 Android WebView 版页面)。
/// 页面自己处理安全区/布局, 原生只铺满、禁缩放回弹、注入 AndroidQQ 桥。
final class ViewController: UIViewController, BridgeHost,
                            WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView!
    private var bridge: Bridge!
    private let player = Player()
    private let qq = QQClient.shared

    private var stateTimer: Timer?
    private var lastPushedLogVersion = -1

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0x12 / 255.0, green: 0x03 / 255.0,
                                       blue: 0x0A / 255.0, alpha: 1)

        bridge = Bridge(host: self, player: player)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let controller = WKUserContentController()
        controller.add(bridge, name: Bridge.handlerName)
        controller.addUserScript(Bridge.makeUserScript(
            initialStateJSON: nativeStateJSON()))
        config.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor
        webView.scrollView.backgroundColor = view.backgroundColor
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.maximumZoomScale = 1
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        plantStoredCookies()
        loadPage()
        startStateTimer()
    }

    deinit {
        stateTimer?.invalidate()
        webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: Bridge.handlerName)
    }

    private func loadPage() {
        let webDir = Bundle.main.url(forResource: "Web", withExtension: nil)
            ?? Bundle.main.resourceURL?.appendingPathComponent("Web")
        guard let dir = webDir else {
            AppLog.log("web[stage=load-fail]: bundle Web dir missing")
            return
        }
        let index = dir.appendingPathComponent("index.html")
        guard FileManager.default.fileExists(atPath: index.path) else {
            AppLog.log("web[stage=load-fail]: Web/index.html missing")
            return
        }
        webView.loadFileURL(index, allowingReadAccessTo: dir)
        AppLog.log("web[stage=load]: Web/index.html")
    }

    /// 存档票据种回 cookie 罐, 重启后登录页/官网认登录态。
    private func plantStoredCookies() {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in qq.plantCookies() {
            store.setCookie(cookie, completionHandler: nil)
        }
    }

    // MARK: - 原生状态缓存(同步桥方法的数据源)

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "1.0"
    }

    /// {bytes,files,coverBytes,coverFiles}: 统计沙盒 Caches(含封面缓存)。
    /// WKWebView 自身磁盘缓存不在此目录, 数字为近似下限。
    private func cacheInfo() -> (bytes: Int64, files: Int,
                                 coverBytes: Int64, coverFiles: Int) {
        let fm = FileManager.default
        func stat(_ dir: URL?) -> (Int64, Int) {
            guard let dir = dir,
                  let enumerator = fm.enumerator(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey,
                                                          .isRegularFileKey])
            else { return (0, 0) }
            var bytes: Int64 = 0
            var files = 0
            for case let file as URL in enumerator {
                let values = try? file.resourceValues(
                    forKeys: [.fileSizeKey, .isRegularFileKey])
                if values?.isRegularFile == true {
                    bytes += Int64(values?.fileSize ?? 0)
                    files += 1
                }
            }
            return (bytes, files)
        }
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        let total = stat(caches)
        let covers = stat(QQClient.coverCacheDir())
        return (total.0, total.1, covers.0, covers.1)
    }

    private func cacheInfoJSON() -> String {
        let info = cacheInfo()
        return Bridge.jsonLiteral([
            "bytes": info.bytes, "files": info.files,
            "coverBytes": info.coverBytes, "coverFiles": info.coverFiles,
        ])
    }

    private func nativeStateJSON() -> String {
        Bridge.jsonLiteral([
            "loggedIn": qq.isLoggedIn,
            "version": appVersion,
            "cacheInfo": cacheInfoJSON(),
            "log": AppLog.dumpTail(60_000),
        ])
    }

    func pushNativeState() {
        lastPushedLogVersion = AppLog.version
        evalJS("window.__mtNativeState = \(nativeStateJSON());")
    }

    /// 日志有新内容时定期推送, 让页面 getLog() 同步读到近实时日志。
    private func startStateTimer() {
        stateTimer = Timer.scheduledTimer(withTimeInterval: 3,
                                          repeats: true) { [weak self] _ in
            guard let self = self,
                  AppLog.version != self.lastPushedLogVersion else { return }
            self.lastPushedLogVersion = AppLog.version
            let log = Bridge.jsString(AppLog.dumpTail(60_000))
            self.evalJS("if (window.__mtNativeState) "
                        + "window.__mtNativeState.log = \(log);")
        }
    }

    // MARK: - BridgeHost

    func evalJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func presentLogin(completion: @escaping (LoginOutcome) -> Void) {
        guard presentedViewController == nil else {
            completion(.failed("登录页已打开"))
            return
        }
        let loginVC = LoginViewController(completion: completion)
        loginVC.modalPresentationStyle = .fullScreen
        present(loginVC, animated: true)
    }

    func presentShare(fileURL: URL) {
        let share = UIActivityViewController(activityItems: [fileURL],
                                             applicationActivities: nil)
        if let popover = share.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX,
                                        y: view.bounds.midY,
                                        width: 1, height: 1)
        }
        present(share, animated: true)
    }

    /// 清网页/封面缓存: 明确不清 cookie、不清 Keychain 票据、不清收藏缓存,
    /// 清完不退登录、列表不丢(与 Android v2.81 一致)。
    func clearWebCache(completion: @escaping (Int64, Int) -> Void) {
        let before = cacheInfo()
        if let dir = QQClient.coverCacheDir(),
           let children = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) {
            for child in children {
                try? FileManager.default.removeItem(at: child)
            }
        }
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        WKWebsiteDataStore.default().removeData(
            ofTypes: types, modifiedSince: .distantPast) { [weak self] in
                let after = self?.cacheInfo()
                let freed = max(0, before.bytes - (after?.bytes ?? 0))
                completion(freed, before.files)
            }
    }

    func clearQQCookies(completion: @escaping () -> Void) {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            let group = DispatchGroup()
            for cookie in cookies where cookie.domain.contains("qq.com") {
                group.enter()
                store.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main) { completion() }
        }
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["file", "about", "data", "blob"].contains(scheme) {
            decisionHandler(.allow)
            return
        }
        // 页面内 http(s) 跳转(如打开 QQ 音乐歌曲页)交 Safari, 不冲掉主页面
        if scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 全局禁长按选字/复制, 输入框除外(运行时注入, 不改页面文件)
        evalJS("(function(){var st=document.createElement('style');"
               + "st.textContent='*{-webkit-touch-callout:none!important;"
               + "-webkit-user-select:none!important;user-select:none!important}'"
               + "+'input,textarea{-webkit-user-select:text!important;"
               + "user-select:text!important}';"
               + "document.head&&document.head.appendChild(st);})()")
        pushNativeState()
        AppLog.log("web[stage=did-finish]: loggedIn=\(qq.isLoggedIn)")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        AppLog.log("web[stage=load-fail]: \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        AppLog.log("web[stage=process-terminated]: reload")
        loadPage()
    }
}

// MARK: - QQ 网页登录页

/// 第一版登录: WKWebView 打开 y.qq.com(桌面 UA, 官网构造授权链),
/// 自动点「登录」, 轮询 cookie 判真登录(uin + qm_keyst/qqmusic_key),
/// 拿到后存 Keychain 并回宿主同步收藏。账号密码只在 QQ 官方页面输入;
/// 凭证只在本机, 不记录不回传。中间态(uin+p_skey 无音乐票据)10 秒后
/// 只补跳一次首页换票。抓不到/超时/取消都明确回错误, 不假装成功。
final class LoginViewController: UIViewController,
                                 WKNavigationDelegate, WKUIDelegate {

    private let completion: (LoginOutcome) -> Void
    private var webView: WKWebView!
    private var statusLabel: UILabel!
    private var pollTimer: Timer?
    private var finished = false
    private var healedOnce = false
    private var partialSince: Date?
    private let deadline = Date().addingTimeInterval(300)

    init(completion: @escaping (LoginOutcome) -> Void) {
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let bar = UIView()
        bar.backgroundColor = UIColor(white: 0.08, alpha: 1)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        statusLabel = UILabel()
        statusLabel.text = "在 QQ 音乐官网登录(账号密码或扫码), 登录成功自动同步收藏"
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.numberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(statusLabel)

        let cancelButton = UIButton(type: .system)
        cancelButton.setTitle("取消", for: .normal)
        cancelButton.setTitleColor(.white, for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 15)
        cancelButton.addTarget(self, action: #selector(cancelTapped),
                               for: .touchUpInside)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(cancelButton)

        let retryButton = UIButton(type: .system)
        retryButton.setTitle("重开登录页", for: .normal)
        retryButton.setTitleColor(UIColor(red: 1, green: 0.45, blue: 0.55,
                                           alpha: 1), for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 15)
        retryButton.addTarget(self, action: #selector(retryTapped),
                              for: .touchUpInside)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(retryButton)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // 默认 WKWebsiteDataStore 与主 WebView 共享 cookie 罐
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // 桌面 UA: 移动 UA 会被 y.qq.com 分流到无登录入口的移动 H5
        webView.customUserAgent =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
            + "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusLabel.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(
                equalTo: bar.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(
                equalTo: retryButton.leadingAnchor, constant: -8),
            cancelButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            cancelButton.trailingAnchor.constraint(
                equalTo: bar.trailingAnchor, constant: -14),
            retryButton.centerYAnchor.constraint(
                equalTo: cancelButton.centerYAnchor),
            retryButton.trailingAnchor.constraint(
                equalTo: cancelButton.leadingAnchor, constant: -14),
            bar.bottomAnchor.constraint(
                equalTo: statusLabel.bottomAnchor, constant: 10),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        AppLog.log("login[stage=page-open]: web login")
        loadHome()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5,
                                         repeats: true) { [weak self] _ in
            self?.pollCookies()
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    private func loadHome() {
        if let url = URL(string: "https://y.qq.com/") {
            webView.load(URLRequest(url: url))
        }
    }

    @objc private func cancelTapped() {
        finish(.cancelled)
    }

    @objc private func retryTapped() {
        healedOnce = false
        partialSince = nil
        statusLabel.text = "正在重新打开 QQ 音乐登录…"
        loadHome()
    }

    private func finish(_ outcome: LoginOutcome) {
        guard !finished else { return }
        finished = true
        pollTimer?.invalidate()
        pollTimer = nil
        dismiss(animated: true) { [completion] in
            completion(outcome)
        }
    }

    /// cookie 轮询: 只读 cookie 判真登录, 不主动刷新页面(补跳仅一次)。
    private func pollCookies() {
        guard !finished else { return }
        if Date() > deadline {
            AppLog.log("login[stage=timeout]")
            finish(.failed("QQ 登录超时, 没拿到登录状态, 请重新登录"))
            return
        }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
            [weak self] cookies in
            DispatchQueue.main.async {
                guard let self = self, !self.finished else { return }
                if QQClient.shared.captureCookies(cookies) {
                    AppLog.log("login[stage=success]: web cookie captured")
                    self.statusLabel.text = "登录成功, 正在同步收藏…"
                    self.finish(.success)
                    return
                }
                if QQClient.hasPartialLogin(cookies) {
                    if self.partialSince == nil {
                        self.partialSince = Date()
                        self.statusLabel.text = "登录确认中, 正在换取音乐登录状态…"
                    } else if !self.healedOnce,
                              let since = self.partialSince,
                              Date().timeIntervalSince(since) > 10 {
                        self.healedOnce = true
                        self.statusLabel.text = "补跳 QQ 音乐首页完成换票(仅此一次)…"
                        AppLog.log("login[stage=partial-heal]: reload home once")
                        self.loadHome()
                    }
                } else {
                    self.partialSince = nil
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" || scheme == "about" {
            decisionHandler(.allow)
            return
        }
        // mqqapi:// 等拉起 QQ 的 scheme: 交系统打开, 不在登录页内跳
        UIApplication.shared.open(url)
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // OAuth 弹窗在当前 WebView 内打开, 保持 cookie 链不断
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url?.absoluteString else { return }
        if url.hasPrefix("https://y.qq.com") {
            // 首页自动点「登录」(只点一次, 页面内标记防重复)
            webView.evaluateJavaScript(
                "(function(){if(window.__mtClicked)return;var n=0;"
                + "var iv=setInterval(function(){n++;"
                + "var els=document.querySelectorAll('a,button,div,span');"
                + "for(var i=0;i<els.length;i++){"
                + "if(els[i].textContent.trim()==='登录'&&els[i].offsetParent){"
                + "window.__mtClicked=1;els[i].click();clearInterval(iv);return;}}"
                + "if(n>20)clearInterval(iv);},500);})()",
                completionHandler: nil)
        }
        if url.contains("ptlogin") {
            // 放大表单 + 自动切账号密码登录(同机没法扫自己的屏)
            webView.evaluateJavaScript(
                "(function(){var m=document.querySelector('meta[name=viewport]');"
                + "if(!m){m=document.createElement('meta');m.name='viewport';"
                + "document.head&&document.head.appendChild(m);}"
                + "m.content='width=420,initial-scale=1';"
                + "document.body&&(document.body.style.zoom='1.15');"
                + "var n=0;var iv=setInterval(function(){n++;"
                + "var b=document.getElementById('switcher_plogin');"
                + "if(b){b.click();clearInterval(iv);}"
                + "if(n>25)clearInterval(iv);},400);})()",
                completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        let nsError = error as NSError
        // -999 是被后续跳转取消的正常情况, 不提示
        guard nsError.code != NSURLErrorCancelled else { return }
        AppLog.log("login[stage=page-load-fail]: code=\(nsError.code)")
        statusLabel.text = "网页加载失败, 检查网络后点「重开登录页」重试"
    }
}
