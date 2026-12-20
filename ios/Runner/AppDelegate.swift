import AVFoundation
import AVKit
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate,
  AVPictureInPictureControllerDelegate
{
  var pipPlayer: AVPlayer?
  var pipLayer: AVPlayerLayer?
  var pipController: AVPictureInPictureController?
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
      if call.method == "startPiP" {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
          let args = call.arguments as? [String: Any],
          let urlStr = args["url"] as? String,
          let url = URL(string: urlStr)
        else {
          result(false)
          return
        }
        let headers = args["headers"] as? [String: String] ?? [:]
        let posMs = (args["position"] as? NSNumber)?.doubleValue ?? 0
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let asset = AVURLAsset(
          url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        if posMs > 0 {
          player.seek(to: CMTime(seconds: posMs / 1000, preferredTimescale: 600))
        }
        let layer = AVPlayerLayer(player: player)
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        layer.isHidden = true
        let window = UIApplication.shared.connectedScenes
          .compactMap { $0 as? UIWindowScene }
          .flatMap { $0.windows }
          .first { $0.isKeyWindow }
        window?.layer.addSublayer(layer)
        self.pipPlayer = player
        self.pipLayer = layer
        let controller = AVPictureInPictureController(playerLayer: layer)
        controller?.delegate = self
        self.pipController = controller
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
          controller?.startPictureInPicture()
        }
        result(controller != nil)
        return
      }
      if call.method == "shareFile" {
        guard let args = call.arguments as? [String: Any],
          let path = args["path"] as? String
        else {
          result(false)
          return
        }
        let vc = UIActivityViewController(
          activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
        let window = UIApplication.shared.connectedScenes
          .compactMap { $0 as? UIWindowScene }
          .flatMap { $0.windows }
          .first { $0.isKeyWindow }
        if let root = window?.rootViewController {
          vc.popoverPresentationController?.sourceView = root.view
          root.present(vc, animated: true)
          result(true)
        } else {
          result(false)
        }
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

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    pipPlayer?.pause()
    pipLayer?.removeFromSuperlayer()
    pipPlayer = nil
    pipLayer = nil
    pipController = nil
  }
}
