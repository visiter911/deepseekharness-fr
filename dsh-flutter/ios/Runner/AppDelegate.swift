import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// 原生半边（路径 / 权限 / 文件选择）。持有到进程退出，通道回调不会因释放而丢失。
  private var nativeBridge: DshNativeBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // 三个 MethodChannel（dsh/paths、dsh/files、dsh/permissions）。
    // `pluginRegistry.registrar(forPlugin:)` 给出带 messenger 的 registrar；
    // 持有 weak registrar 的 bridge 在这里注册，随后立即刷新一次通知授权缓存。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DshNativeBridge") {
      let bridge = DshNativeBridge(registrar: registrar)
      bridge.register(with: registrar)
      bridge.refreshNotificationCache()
      self.nativeBridge = bridge
    }
  }
}
