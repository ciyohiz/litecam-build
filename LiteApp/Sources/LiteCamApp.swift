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

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Orientation.allowLandscape ? .allButUpsideDown : .portrait
    }
}

/// 全屏播放时按需转横屏（iOS 16+ 用 requestGeometryUpdate，老系统用 UIDevice 兜底）
enum Orientation {
    static var allowLandscape = false

    static func request(_ mask: UIInterfaceOrientationMask) {
        allowLandscape = (mask != .portrait)
        if #available(iOS 16.0, *) {
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
                for w in scene.windows {
                    w.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
            }
        }
        let value: UIDeviceOrientation = (mask == .portrait) ? .portrait : .landscapeRight
        UIDevice.current.setValue(value.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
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
