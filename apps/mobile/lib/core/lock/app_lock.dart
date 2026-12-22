/// 应用锁（§8.13.5、§8.16.2 P1-4、P1-17）。
///
/// 三件事，缺一不可：
///  1. `LDK` 是用 **PIN + Argon2id** 派生的 `KEK_local` 封装的，6 位 PIN 本身很弱，
///     所以封装出来之后还要再套一层**硬件密钥**（Secure Enclave / Android Keystore，
///     StrongBox 优先）——封装文件被拷走也没法离线穷举；
///  2. 系统设备密码只能"**重置应用锁**"（丢掉本地封装与缓存），不能"解锁并保留数据"；
///  3. 启动、回前台、前台超时都必须重新输 PIN；连续错误**递增冷却**，不删任何数据。
///
/// 这个文件是纯 Dart 的状态机与密码学，硬件层由 [HardwareKeyGuard] 注入
/// （生产实现走平台通道；[InsecureMemoryGuard] 只给开发与单测用）。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs_sumo.dart';

import '../crypto/envelope_aad.dart';

/// PIN 策略：固定 6 位数字（UI 只给数字键盘）。
const int kPinLength = 6;

/// 判断 PIN 是否合法（6 位数字）。
bool isValidPin(String pin) =>
    pin.length == kPinLength && RegExp(r'^\d{6}$').hasMatch(pin);

/// PIN 的 KDF 参数（跟随封装文件存：换机、降级都按它算）。
class PinKdfParams {
  const PinKdfParams({this.memKib = 32768, this.ops = 3, this.par = 1});

  /// 内存成本（KiB）。32 MiB：低端机也不会 OOM，同时让离线穷举变贵。
  final int memKib;
  final int ops;
  final int par;

  Map<String, Object?> toJson() => <String, Object?>{
    'mem': memKib,
    'ops': ops,
    'par': par,
  };

  factory PinKdfParams.fromJson(Map<String, Object?> json) => PinKdfParams(
    memKib: _int(json['mem']) ?? 32768,
    ops: _int(json['ops']) ?? 3,
    par: _int(json['par']) ?? 1,
  );
}

/// 硬件密钥层（Secure Enclave / Keystore，StrongBox 优先）。
///
/// 生产实现必须是**不可导出**的硬件密钥：`seal` 返回的句柄只是引用，
/// 解开必须回到同一台设备的硬件里做。
abstract class HardwareKeyGuard {
  /// 本机是否有可用的硬件密钥（没有就退回"仅 PIN"，并在界面上说明）。
  Future<bool> isAvailable();

  /// 用硬件密钥封装一段明文，返回不透明句柄。
  Future<String> seal(Uint8List plain);

  /// 用句柄解回明文。
  Future<Uint8List> unseal(String handle);

  /// 删除硬件里的密钥（重置应用锁时调用）。
  Future<void> remove(String handle);
}

/// 开发 / 单测用的"假硬件"：只是 base64，**不安全**，生产不得使用。
class InsecureMemoryGuard implements HardwareKeyGuard {
  final Map<String, Uint8List> _store = <String, Uint8List>{};
  final Random _random = Random.secure();

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<String> seal(Uint8List plain) async {
    final id = base64Url.encode(
      List<int>.generate(12, (_) => _random.nextInt(256)),
    );
    _store[id] = Uint8List.fromList(plain);
    return id;
  }

  @override
  Future<Uint8List> unseal(String handle) async {
    final value = _store[handle];
    if (value == null) {
      throw StateError('硬件句柄不存在（换机后必须重置应用锁）');
    }
    return Uint8List.fromList(value);
  }

  @override
  Future<void> remove(String handle) async => _store.remove(handle);
}

/// 封装文件的本地存储。生产用 Keychain / EncryptedSharedPreferences。
///
/// **按账号分槽**：同一台设备换账号后不能复用上一个人的锁，
/// 所以读写的 key 是 `userId`（未登录时用 [AppLock.anonymousUserId]）。
abstract class AppLockStore {
  Future<String?> read(String userId);

  Future<void> write(String userId, String value);

  Future<void> clear(String userId);
}

/// 内存存储（单测 / 预览）。
class MemoryAppLockStore implements AppLockStore {
  final Map<String, String> _values = <String, String>{};

  @override
  Future<String?> read(String userId) async => _values[userId];

  @override
  Future<void> write(String userId, String value) async =>
      _values[userId] = value;

  @override
  Future<void> clear(String userId) async => _values.remove(userId);
}

/// 一次解锁失败。
class AppLockException implements Exception {
  const AppLockException(this.message, {this.remaining});

  final String message;

  /// 冷却剩余时间（没有冷却时为空）。
  final Duration? remaining;

  @override
  String toString() => 'AppLockException: $message';
}

/// 应用锁状态机。
class AppLock {
  AppLock({
    required this.sodium,
    required this.guard,
    required this.store,
    String userId = '',
    this.kdf = const PinKdfParams(),
    this.autoLockAfter = const Duration(minutes: 1),
    DateTime Function()? clock,
  }) : _userId = userId,
       _clock = clock ?? DateTime.now;

  final SodiumSumo sodium;
  final HardwareKeyGuard guard;
  final AppLockStore store;

  /// 封装绑定到账号：换账号后旧封装不能复用（AAD 里也绑了 userId）。
  String _userId;

  /// 未登录时使用的存储槽位。
  static const String anonymousUserId = 'anonymous';

  final PinKdfParams kdf;

  /// 前台无操作多久自动锁（回前台与重启一律立即锁）。
  final Duration autoLockAfter;

  final DateTime Function() _clock;

  _PinEnvelope? _envelope;
  Uint8List? _ldk;
  bool _locked = true;
  DateTime? _lastActivity;

  /// 当前绑定的账号（未登录为空串）。
  String get userId => _userId;

  /// 是否已经设置过 PIN。
  bool get isConfigured => _envelope != null;

  /// 解锁后拿到手的 `LDK`（本地缓存加密用）；锁着时为 null。
  Uint8List? get localKey => _ldk;

  /// 当前是否锁着。
  bool get isLocked => _locked;

  /// 本机是否具备硬件密钥（没有时界面上要如实说明"仅 PIN 保护"）。
  bool hardwareBound = false;

  /// 冷却剩余（<=0 表示可以尝试）。
  Duration get cooldown {
    final until = _envelope?.lockedUntil;
    if (until == null) return Duration.zero;
    final left = until.difference(_clock());
    return left.isNegative ? Duration.zero : left;
  }

  /// 启动时读取封装（不自动解锁）。
  Future<void> init() async {
    hardwareBound = await guard.isAvailable();
    final raw = await store.read(_storeKey);
    if (raw == null || raw.isEmpty) {
      _envelope = null;
      _locked = true;
      return;
    }
    _PinEnvelope? parsed;
    try {
      parsed = _PinEnvelope.fromJson(jsonDecode(raw) as Map<String, Object?>);
    } on FormatException {
      // 封装损坏：宁可当作"没设置过"，走重置流程（不删云端数据）。
      parsed = null;
    }
    // 槽位里躺着的封装必须属于当前账号：拷来的封装既不认，也不解。
    _envelope = parsed != null && parsed.userId == _userId ? parsed : null;
    _locked = true;
  }

  /// 切换账号：换一份独立的锁（AAD 与存储槽位都跟着 `userId` 走）。
  ///
  /// 登录 / 退出登录后调用；已解开的 `LDK` 立即丢弃，并重新读该账号的封装。
  Future<void> bindUser(String userId) async {
    if (_userId == userId) return;
    _userId = userId;
    _ldk = null;
    _locked = true;
    await init();
  }

  /// 存储槽位：未登录时统一放 [anonymousUserId]。
  String get _storeKey => _userId.isEmpty ? anonymousUserId : _userId;

  /// 设置 PIN：生成 `LDK` 并按"Argon2id(PIN) → 硬件封装"两层包起来。
  Future<Uint8List> setupPin(String pin) async {
    if (!isValidPin(pin)) {
      throw const AppLockException('PIN 必须是 6 位数字');
    }
    final ldk = sodium.randombytes.buf(32);
    final salt = sodium.randombytes.buf(16);
    final kek = _derivePinKey(pin, salt, kdf);
    try {
      final sealed = _sealLocalKey(ldk, kek);
      final handle = await guard.seal(sealed);
      _envelope = _PinEnvelope(
        salt: salt,
        kdf: kdf,
        sealed: sealed,
        hardwareHandle: handle,
        failures: 0,
        userId: _userId,
      );
      await _persist();
      _ldk = ldk;
      _locked = false;
      markActivity();
      return ldk;
    } finally {
      kek.dispose();
    }
  }

  /// 用 PIN 解锁，返回 `LDK`；失败按次数递增冷却。
  Future<Uint8List> unlockWithPin(String pin) async {
    final envelope = _envelope;
    if (envelope == null) {
      throw const AppLockException('还没有设置应用锁');
    }
    final wait = cooldown;
    if (wait > Duration.zero) {
      throw AppLockException('试错次数过多，请 ${_seconds(wait)} 秒后再试', remaining: wait);
    }
    if (!isValidPin(pin)) {
      await _registerFailure(envelope);
      throw const AppLockException('PIN 必须是 6 位数字');
    }
    Uint8List sealed;
    try {
      sealed = await guard.unseal(envelope.hardwareHandle);
    } catch (_) {
      // 硬件密钥没了（换机 / 重装）：只清本地锁，数据还在云端。
      throw const AppLockException('这台设备的应用锁需要重置后才能使用');
    }
    final kek = _derivePinKey(pin, envelope.salt, envelope.kdf);
    try {
      final ldk = _openLocalKey(sealed, kek);
      _envelope = envelope.resetFailures();
      await _persist();
      _ldk = ldk;
      _locked = false;
      markActivity();
      return ldk;
    } on SodiumException {
      // AEAD 认证失败 = PIN 不对（AAD 里绑了 userId，换账号也解不开）。
      await _registerFailure(envelope);
      throw const AppLockException('PIN 不对');
    } finally {
      kek.dispose();
    }
  }

  /// 改 PIN：要先验证旧 PIN（不改 `LDK`，只换外层封装）。
  Future<void> changePin(String oldPin, String newPin) async {
    final ldk = await unlockWithPin(oldPin);
    if (!isValidPin(newPin)) {
      throw const AppLockException('PIN 必须是 6 位数字');
    }
    final envelope = _envelope!;
    final salt = sodium.randombytes.buf(16);
    final kek = _derivePinKey(newPin, salt, envelope.kdf);
    try {
      final sealed = _sealLocalKey(ldk, kek);
      final oldHandle = envelope.hardwareHandle;
      final handle = await guard.seal(sealed);
      await guard.remove(oldHandle);
      _envelope = _PinEnvelope(
        salt: salt,
        kdf: envelope.kdf,
        sealed: sealed,
        hardwareHandle: handle,
        failures: 0,
        userId: _userId,
      );
      await _persist();
    } finally {
      kek.dispose();
    }
  }

  /// 回前台：一律重新锁（"回前台必须 PIN"）。
  void onAppPaused() {
    _locked = true;
    _ldk = null;
  }

  /// 回前台后调用：已锁就保持锁，未锁则重置超时计时。
  void onAppResumed() {
    if (_locked) return;
    markActivity();
  }

  /// 前台有操作：重置超时计时。
  void markActivity() => _lastActivity = _clock();

  /// 前台超时检查（界面定时调用，例如每 10 秒一次）。
  bool shouldAutoLock() {
    if (_locked) return false;
    final last = _lastActivity;
    if (last == null) return false;
    return _clock().difference(last) >= autoLockAfter;
  }

  /// 到点自动锁。
  bool lockIfIdle() {
    if (!shouldAutoLock()) return false;
    _locked = true;
    _ldk = null;
    return true;
  }

  /// 手动锁（例如"立即锁定"菜单）。
  void lock() {
    _locked = true;
    _ldk = null;
  }

  /// 设备密码重置应用锁：只清本地封装，云端照片一张不少。
  Future<void> reset() async {
    final handle = _envelope?.hardwareHandle;
    _envelope = null;
    _ldk = null;
    _locked = true;
    await store.clear(_storeKey);
    if (handle != null) {
      await guard.remove(handle);
    }
  }

  // ---- 内部 ----

  Future<void> _registerFailure(_PinEnvelope envelope) async {
    final failures = envelope.failures + 1;
    _envelope = envelope.copyWith(
      failures: failures,
      lockedUntil: _clock().add(cooldownFor(failures)),
    );
    await _persist();
  }

  /// 递增冷却：前两次不罚，之后 15s → 30s → 60s → 300s（封顶）。
  static Duration cooldownFor(int failures) {
    switch (failures) {
      case 0:
      case 1:
      case 2:
        return Duration.zero;
      case 3:
        return const Duration(seconds: 15);
      case 4:
        return const Duration(seconds: 30);
      case 5:
        return const Duration(seconds: 60);
      default:
        return const Duration(minutes: 5);
    }
  }

  Future<void> _persist() async {
    final envelope = _envelope;
    if (envelope == null) {
      await store.clear(_storeKey);
      return;
    }
    await store.write(_storeKey, jsonEncode(envelope.toJson()));
  }

  /// `KEK_local = Argon2id(PIN, salt)`（口径与口令同一套：参数随封装存）。
  SecureKey _derivePinKey(String pin, Uint8List salt, PinKdfParams params) {
    return sodium.crypto.pwhash(
      outLen: 32,
      password: Int8List.fromList(utf8.encode(pin)),
      salt: salt,
      opsLimit: params.ops,
      memLimit: params.memKib * 1024,
      alg: CryptoPwhashAlgorithm.argon2id13,
    );
  }

  Uint8List _sealLocalKey(Uint8List ldk, SecureKey kek) {
    final nonce = sodium.randombytes.buf(24);
    final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: ldk,
      nonce: nonce,
      key: kek,
      additionalData: EnvelopeAad.appLock(_userId),
    );
    return Uint8List.fromList(<int>[...nonce, ...body]);
  }

  Uint8List _openLocalKey(Uint8List sealed, SecureKey kek) {
    if (sealed.length < 24 + 16) {
      throw SodiumException('应用锁封装已损坏');
    }
    return sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
      cipherText: Uint8List.sublistView(sealed, 24),
      nonce: Uint8List.sublistView(sealed, 0, 24),
      key: kek,
      additionalData: EnvelopeAad.appLock(_userId),
    );
  }

  static String _seconds(Duration d) => '${d.inSeconds > 0 ? d.inSeconds : 1}';
}

/// 落地到本地存储的 PIN 封装。
class _PinEnvelope {
  const _PinEnvelope({
    required this.salt,
    required this.kdf,
    required this.sealed,
    required this.hardwareHandle,
    required this.failures,
    required this.userId,
    this.lockedUntil,
  });

  final Uint8List salt;
  final PinKdfParams kdf;

  /// `nonce ‖ AEAD(KEK_local, LDK)`，外层再被硬件密钥封装。
  final Uint8List sealed;
  final String hardwareHandle;
  final int failures;
  final DateTime? lockedUntil;
  final String userId;

  _PinEnvelope copyWith({int? failures, DateTime? lockedUntil}) => _PinEnvelope(
    salt: salt,
    kdf: kdf,
    sealed: sealed,
    hardwareHandle: hardwareHandle,
    failures: failures ?? this.failures,
    lockedUntil: lockedUntil ?? this.lockedUntil,
    userId: userId,
  );

  _PinEnvelope resetFailures() => _PinEnvelope(
    salt: salt,
    kdf: kdf,
    sealed: sealed,
    hardwareHandle: hardwareHandle,
    failures: 0,
    userId: userId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'v': 1,
    'userId': userId,
    'salt': base64Encode(salt),
    'kdf': kdf.toJson(),
    'sealed': base64Encode(sealed),
    'hardwareHandle': hardwareHandle,
    'failures': failures,
    'lockedUntil': lockedUntil?.toUtc().toIso8601String(),
  };

  factory _PinEnvelope.fromJson(Map<String, Object?> json) {
    final version = _int(json['v']) ?? 0;
    if (version != 1) {
      throw const FormatException('应用锁封装版本不支持');
    }
    return _PinEnvelope(
      salt: base64Decode(json['salt'] as String? ?? ''),
      kdf: PinKdfParams.fromJson(
        (json['kdf'] as Map<String, Object?>?) ?? const <String, Object?>{},
      ),
      sealed: base64Decode(json['sealed'] as String? ?? ''),
      hardwareHandle: json['hardwareHandle'] as String? ?? '',
      failures: _int(json['failures']) ?? 0,
      lockedUntil: DateTime.tryParse(json['lockedUntil'] as String? ?? ''),
      userId: json['userId'] as String? ?? '',
    );
  }
}

int? _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}
