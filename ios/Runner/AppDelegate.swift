import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "catpaw/node",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { call, result in
      if call.method == "status" {
        result(NodeRunner.isRunning())
        return
      }
      guard call.method == "start",
        let args = call.arguments as? [String: Any],
        let dataDir = args["dataDir"] as? String,
        let bundleDir = args["bundleDir"] as? String
      else {
        result(FlutterMethodNotImplemented)
        return
      }
      let port = (args["port"] as? NSNumber)?.intValue ?? 9978
      guard
        let bootstrap = Bundle.main.path(forResource: "bootstrap", ofType: "js")
      else {
        result(FlutterError(code: "no-bootstrap", message: "bootstrap.js missing", details: nil))
        return
      }
      NodeRunner.startEngine(withArguments: [
        "node", bootstrap, dataDir, bundleDir, String(port),
      ])
      result("started")
    }
  }
}
