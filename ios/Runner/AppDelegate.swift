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
      if call.method == "battery" {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        result(level < 0 ? -1 : Int(level * 100))
        return
      }
      if call.method == "brightness" {
        result(Double(UIScreen.main.brightness))
        return
      }
      if call.method == "setBrightness" {
        if let v = (call.arguments as? NSNumber)?.doubleValue {
          UIScreen.main.brightness = CGFloat(max(0.05, min(1.0, v)))
        }
        result(Double(UIScreen.main.brightness))
        return
      }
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
