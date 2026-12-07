import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var deviceInfoChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "erebrus.ai/device_info",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "physicalMemoryBytes":
        result(NSNumber(value: ProcessInfo.processInfo.physicalMemory))
      case "hasUrlScheme":
        // Google Sign-In needs its reversed client id scheme registered;
        // without it GIDSignIn raises an exception Dart cannot catch.
        guard let wanted = (call.arguments as? String)?.lowercased() else {
          result(false)
          return
        }
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes")
          as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        result(schemes.contains { $0.lowercased() == wanted })
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    deviceInfoChannel = channel
  }
}
