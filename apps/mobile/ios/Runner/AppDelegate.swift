import CryptoKit
import Flutter
import Security
import UIKit

/// 隐私门的 iOS 原生侧（§8.13.5、§8.16.2 P1-4）。
///
/// 三件事：
///  1. 硬件密钥：Secure Enclave 里的不可导出 EC P-256 私钥，用 ECIES 封 `LDK`；
///     模拟器 / 无安全隔区的设备退回 Keychain 里的 AES-256-GCM 钥匙；
///  2. 本地封装：Keychain（`WhenUnlockedThisDeviceOnly`），按账号分槽；
///  3. 后台遮罩：独立 `UIWindow`（`windowLevel = .alert + 1`）盖住整个 App，
///     `applicationWillResignActive` 同步生效，任务切换器截图里不会露出照片。
///
/// 通道名与参数见 `lib/platform/privacy_gate.dart`（两端逐字一致）。
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let gate = PrivacyGate()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    gate.register(messenger: engineBridge.applicationRegistrar.messenger())
  }

  override func applicationWillResignActive(_ application: UIApplication) {
    // 先盖遮罩再让系统截图：这一步不能等 Flutter 绘制。
    gate.showMask()
    super.applicationWillResignActive(application)
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    gate.hideMask()
    super.applicationDidBecomeActive(application)
  }
}

/// 通道实现与密钥 / 遮罩逻辑（与 AppDelegate 同文件，避免改 Xcode 工程文件）。
final class PrivacyGate {
  private let keychainService = "com.welltime.weiweishiguang.applock"
  private let enclaveTag = "com.welltime.weiweishiguang.se.v1"
  private let fallbackAccount = "hw-aes-fallback-v1"
  private var maskWindow: UIWindow?
  private var channel: FlutterMethodChannel?

  // MARK: - 通道注册

  func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "well_time/privacy_gate",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = channel
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    do {
      switch call.method {
      case "hardwareKeyAvailable":
        result(secureEnclaveKey() != nil)
      case "hardwareSeal":
        guard let raw = call.arguments as? String else {
          throw GateError.badArguments
        }
        result(try seal(raw))
      case "hardwareUnseal":
        guard let handle = call.arguments as? String else {
          throw GateError.badArguments
        }
        result(try unseal(handle))
      case "hardwareRemove":
        removeHardwareKeys()
        result(nil)
      case "appLockRead":
        result(readEnvelope(call.arguments as? String ?? ""))
      case "appLockWrite":
        guard let args = call.arguments as? [String: Any],
              let userId = args["userId"] as? String,
              let value = args["value"] as? String
        else {
          throw GateError.badArguments
        }
        try writeEnvelope(userId, value)
        result(nil)
      case "appLockClear":
        clearEnvelope(call.arguments as? String ?? "")
        result(nil)
      case "showMask":
        showMask()
        result(nil)
      case "hideMask":
        hideMask()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    } catch {
      result(
        FlutterError(
          code: "PRIVACY_GATE",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  // MARK: - 硬件密钥（Secure Enclave，退回 Keychain AES）

  private var enclaveTagData: Data { Data(enclaveTag.utf8) }

  private func secureEnclaveKey() -> SecKey? {
    if let existing = loadEnclaveKey() { return existing }
    let attributes: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
      kSecPrivateKeyAttrs as String: [
        kSecAttrIsPermanent as String: true,
        kSecAttrApplicationTag as String: enclaveTagData,
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      ],
    ]
    var error: Unmanaged<CFError>?
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
      // 模拟器 / 无安全隔区：交给 Keychain 里的 AES 兜底。
      return nil
    }
    return key
  }

  private func loadEnclaveKey() -> SecKey? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrApplicationTag as String: enclaveTagData,
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecReturnRef as String: true,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
      return nil
    }
    return (item as! SecKey)
  }

  private func seal(_ plainBase64: String) throws -> String {
    guard let plain = Data(base64Encoded: plainBase64) else {
      throw GateError.badArguments
    }
    if let key = secureEnclaveKey(), let publicKey = SecKeyCopyPublicKey(key) {
      var error: Unmanaged<CFError>?
      guard let sealed = SecKeyCreateEncryptedData(
        publicKey,
        .eciesEncryptionCofactorX963SHA256AESGCM,
        plain as CFData,
        &error
      ) else {
        throw GateError.crypto
      }
      return "se:" + (sealed as Data).base64EncodedString()
    }
    let key = try fallbackKey()
    let box = try AES.GCM.seal(plain, using: key)
    guard let combined = box.combined else { throw GateError.crypto }
    return "aes:" + combined.base64EncodedString()
  }

  private func unseal(_ handle: String) throws -> String? {
    if handle.hasPrefix("se:") {
      guard let key = loadEnclaveKey(),
            let raw = Data(base64Encoded: String(handle.dropFirst(3)))
      else { return nil }
      var error: Unmanaged<CFError>?
      guard let plain = SecKeyCreateDecryptedData(
        key,
        .eciesEncryptionCofactorX963SHA256AESGCM,
        raw as CFData,
        &error
      ) else { return nil }
      return (plain as Data).base64EncodedString()
    }
    guard handle.hasPrefix("aes:"),
          let raw = Data(base64Encoded: String(handle.dropFirst(4)))
    else { return nil }
    let key = try fallbackKey()
    guard let box = try? AES.GCM.SealedBox(combined: raw),
          let plain = try? AES.GCM.open(box, using: key)
    else { return nil }
    return plain.base64EncodedString()
  }

  private func fallbackKey() throws -> SymmetricKey {
    if let data = readSecret(account: fallbackAccount) {
      return SymmetricKey(data: data)
    }
    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0) }
    try writeSecret(account: fallbackAccount, data: raw)
    return key
  }

  private func removeHardwareKeys() {
    SecItemDelete(
      [
        kSecClass as String: kSecClassKey,
        kSecAttrApplicationTag as String: enclaveTagData,
      ] as CFDictionary
    )
    SecItemDelete(baseQuery(account: fallbackAccount) as CFDictionary)
  }

  // MARK: - 本地封装（Keychain，按账号分槽）

  private func baseQuery(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
    ]
  }

  private func readEnvelope(_ userId: String) -> String? {
    var query = baseQuery(account: "envelope:\(userId)")
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private func writeEnvelope(_ userId: String, _ value: String) throws {
    clearEnvelope(userId)
    var query = baseQuery(account: "envelope:\(userId)")
    query[kSecValueData as String] = Data(value.utf8)
    query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    if status != errSecSuccess { throw GateError.keychain(status) }
  }

  private func clearEnvelope(_ userId: String) {
    SecItemDelete(baseQuery(account: "envelope:\(userId)") as CFDictionary)
  }

  private func readSecret(account: String) -> Data? {
    var query = baseQuery(account: account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
      return nil
    }
    return item as? Data
  }

  private func writeSecret(account: String, data: Data) throws {
    SecItemDelete(baseQuery(account: account) as CFDictionary)
    var query = baseQuery(account: account)
    query[kSecValueData as String] = data
    query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    if status != errSecSuccess { throw GateError.keychain(status) }
  }

  // MARK: - 后台遮罩（独立 UIWindow）

  private func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap {
      $0 as? UIWindowScene
    }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
  }

  func showMask() {
    DispatchQueue.main.async {
      if let existing = self.maskWindow {
        existing.isHidden = false
        return
      }
      let window: UIWindow
      if let scene = self.activeWindowScene() {
        window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
      } else {
        window = UIWindow(frame: UIScreen.main.bounds)
      }
      window.windowLevel = UIWindow.Level.alert + 1
      let background = UIColor(
        red: 0.965,
        green: 0.953,
        blue: 0.933,
        alpha: 1
      )
      window.backgroundColor = background
      let controller = UIViewController()
      controller.view.backgroundColor = background
      let label = UILabel()
      label.text = "娓娓时光已锁定"
      label.textColor = UIColor(red: 0.42, green: 0.40, blue: 0.36, alpha: 1)
      label.font = UIFont.systemFont(ofSize: 15, weight: .medium)
      label.translatesAutoresizingMaskIntoConstraints = false
      controller.view.addSubview(label)
      NSLayoutConstraint.activate([
        label.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
        label.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
      ])
      window.rootViewController = controller
      window.isHidden = false
      self.maskWindow = window
    }
  }

  func hideMask() {
    DispatchQueue.main.async {
      self.maskWindow?.isHidden = true
      self.maskWindow = nil
    }
  }
}

/// 原生侧的失败分类（只用于日志与回传 Flutter，不直接当界面文案）。
enum GateError: LocalizedError {
  case badArguments
  case crypto
  case keychain(OSStatus)

  var errorDescription: String? {
    switch self {
    case .badArguments:
      return "隐私门参数不正确"
    case .crypto:
      return "隐私门加解密失败"
    case .keychain(let status):
      return "Keychain 写入失败（\(status)）"
    }
  }
}
