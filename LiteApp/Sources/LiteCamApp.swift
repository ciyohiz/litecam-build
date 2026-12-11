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

/// 全屏播放时临时放开横屏
enum Orientation {
    static var allowLandscape = false

    static func toLandscape() {
        allowLandscape = true
        UIDevice.current.setValue(UIInterfaceOrientation.landscapeRight.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
    }

    static func toPortrait() {
        allowLandscape = false
        UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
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
