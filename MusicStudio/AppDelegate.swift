import UIKit

/// Music Studio iOS 入口: 纯 AppDelegate(无 SceneDelegate)。
/// 注意: Info.plist 不要声明 UIApplicationSceneManifest, 否则系统会走
/// Scene 生命周期而本文件建的 window 不显示。后台音频在 Info.plist 的
/// UIBackgroundModes 里配 audio(由工程侧负责)。
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        AppLog.start()
        AppLog.log("app[stage=launch]: Music Studio iOS 启动")

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = UIColor(red: 0x12 / 255.0, green: 0x03 / 255.0,
                                         blue: 0x0A / 255.0, alpha: 1)
        window.rootViewController = ViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        AppLog.log("app[stage=background]")
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        AppLog.log("app[stage=foreground]")
    }

    func applicationWillTerminate(_ application: UIApplication) {
        AppLog.log("app[stage=terminate]")
    }
}
