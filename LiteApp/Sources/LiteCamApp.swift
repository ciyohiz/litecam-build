import SwiftUI
import UIKit

@main
struct LiteCamApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var device = DeviceModel()

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(device)
        }
    }
}

/// 页面本身锁竖屏；全屏播放由画面层自己转 90°，不受系统方向锁影响
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Orientation.allowLandscape ? .allButUpsideDown : .portrait
    }
}

enum Orientation {
    static var allowLandscape = false

    /// 尽量让系统自己也转（转成功就不需要再旋转画面）
    static func request(_ mask: UIInterfaceOrientationMask) {
        allowLandscape = (mask != .portrait)
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.windows.forEach { $0.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
        if #available(iOS 16.0, *) {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        }
    }

    static var isLandscapeNow: Bool {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return false }
        return scene.interfaceOrientation.isLandscape
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            LiveView()
                .tabItem { Label("实时", systemImage: "video.fill") }
            GalleryView()
                .tabItem { Label("录像", systemImage: "film.fill") }
        }
    }
}
