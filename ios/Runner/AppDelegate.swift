import AVFoundation
import Flutter
import UIKit

/// Reprodutor nativo Hi-Fi PCM16 24 kHz para iOS (paridade 100% com HiFiPcmPlayer.kt no Android).
/// Usa AVAudioEngine + AVAudioPlayerNode com corte instantâneo (<15 ms) no barge-in.
final class HiFiPcmPlayerIOS {
  private let engine = AVAudioEngine()
  private let playerNode = AVAudioPlayerNode()
  private let queue = DispatchQueue(label: "com.chatbot.hifi_audio", qos: .userInteractive)
  private var inputFormat: AVAudioFormat?
  private var isOpen = false

  func open(sampleRate: Double, channelCount: AVAudioChannelCount) throws {
    try queue.sync {
      if isOpen, let fmt = inputFormat, fmt.sampleRate == sampleRate, fmt.channelCount == channelCount {
        if !engine.isRunning {
          try engine.start()
        }
        return
      }
      closeLocked()

      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .default,
        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
      )
      try session.setActive(true)

      guard let fmt = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: channelCount,
        interleaved: false
      ) else {
        throw NSError(domain: "HiFiPcmPlayerIOS", code: -1, userInfo: [NSLocalizedDescriptionKey: "Formato de áudio inválido"])
      }

      if !engine.attachedNodes.contains(playerNode) {
        engine.attach(playerNode)
      }
      engine.connect(playerNode, to: engine.mainMixerNode, format: fmt)
      engine.prepare()
      try engine.start()

      inputFormat = fmt
      isOpen = true
    }
  }

  func write(pcm16Bytes: Data) {
    guard !pcm16Bytes.isEmpty else { return }
    queue.async { [weak self] in
      guard let self = self, self.isOpen, let fmt = self.inputFormat else { return }
      let sampleCount = pcm16Bytes.count / 2
      guard sampleCount > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleCount)),
            let channelData = buffer.floatChannelData?[0] else {
        return
      }
      buffer.frameLength = AVAudioFrameCount(sampleCount)
      pcm16Bytes.withUnsafeBytes { rawBuf in
        let int16Ptr = rawBuf.bindMemory(to: Int16.self)
        let scale: Float = 1.0 / 32768.0
        for i in 0..<sampleCount {
          channelData[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
        }
      }
      if !self.engine.isRunning {
        try? self.engine.start()
      }
      self.playerNode.scheduleBuffer(buffer, completionHandler: nil)
      if !self.playerNode.isPlaying {
        self.playerNode.play()
      }
    }
  }

  func flushImmediate() {
    queue.sync {
      guard isOpen else { return }
      playerNode.stop()
      playerNode.reset()
    }
  }

  func close() {
    queue.sync {
      closeLocked()
    }
  }

  private func closeLocked() {
    isOpen = false
    playerNode.stop()
    playerNode.reset()
    if engine.isRunning {
      engine.stop()
    }
    inputFormat = nil
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let hifiPlayer = HiFiPcmPlayerIOS()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ChatbotHiFiAudio")
    if let messenger = registrar?.messenger() {
      let channel = FlutterMethodChannel(name: "com.chatbot/hifi_audio", binaryMessenger: messenger)
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(nil)
          return
        }
        switch call.method {
        case "open":
          let args = call.arguments as? [String: Any]
          let sr = Double(args?["sampleRate"] as? Int ?? 24000)
          let ch = AVAudioChannelCount(args?["channelCount"] as? Int ?? 1)
          do {
            try self.hifiPlayer.open(sampleRate: sr, channelCount: ch)
            result(true)
          } catch {
            result(FlutterError(code: "hifi_audio_error", message: error.localizedDescription, details: nil))
          }
        case "write":
          let args = call.arguments as? [String: Any]
          if let typed = args?["bytes"] as? FlutterStandardTypedData {
            self.hifiPlayer.write(pcm16Bytes: typed.data)
          }
          result(true)
        case "flushImmediate":
          self.hifiPlayer.flushImmediate()
          result(true)
        case "close":
          self.hifiPlayer.close()
          result(true)
        default:
          result(FlutterMethodNotImplemented)
        }
      }

      let browserChannel = FlutterMethodChannel(name: "com.chatbot/browser", binaryMessenger: messenger)
      browserChannel.setMethodCallHandler { call, result in
        if call.method == "openUrl",
           let args = call.arguments as? [String: Any],
           let rawUrl = args["url"] as? String,
           let url = URL(string: rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
           let scheme = url.scheme?.lowercased(),
           (scheme == "https" || scheme == "http") {
          DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
              result(ok)
            }
          }
        } else {
          result(false)
        }
      }
    }
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    hifiPlayer.close()
    super.applicationWillTerminate(application)
  }
}
