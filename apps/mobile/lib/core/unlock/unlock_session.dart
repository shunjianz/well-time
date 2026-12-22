/// 解锁会话（ARCHITECTURE §6.3.3、§6.3.4、§8.13.2）：把恢复码解出的 `MK` 与库钥匙 `LK`
/// 只放在内存里，退出登录 / 超时 / 手动锁定即清零。
///
/// 三条纪律：
///   - **密钥不落盘**：`MK` 与 `LK` 只存在于本对象的 `Uint8List` 里，绝不写 SharedPreferences；
///   - **派生密钥不缓存**：每次取 `FK` / `FK_variant` 现算，缩小密钥在内存里的驻留面；
///   - **锁上就什么都不给**：`isUnlocked == false` 时任何取钥匙的调用都抛 [LockedException]，
///     界面据此显示「解锁后可查看原图」，而不是弹一个模糊的"加载失败"。
library;

import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

import '../crypto/envelope_aad.dart';
import '../crypto/kdf.dart';
import '../crypto/mk_unseal.dart';

/// 会话已锁定（或在锁定状态下尝试解密）。
class LockedException implements Exception {
  const LockedException([this.message = '请先解锁']);

  final String message;

  @override
  String toString() => 'LockedException: $message';
}

/// 解锁失败：对外只暴露「恢复码不正确」这一句（§6.3.4 不透露失败细节）。
class UnlockException implements Exception {
  const UnlockException([this.message = '恢复码不正确']);

  final String message;

  @override
  String toString() => 'UnlockException: $message';
}

/// 一次解锁会话：持有 `MK` 与 `LK`，负责打开两层信封、派生素材密钥。
class UnlockSession {
  UnlockSession({required this.sodium, required this.autoLockAfter});

  static const int _keyBytes = kKeyBytes;
  static const int _nonceBytes = kAeadNonceBytes;

  /// 已初始化的 libsodium 实例（App 启动阶段 `sodiumInit()` 之后注入）。
  final Sodium sodium;

  /// 无操作多久之后自动锁定（§8.13.2：解锁后 5 分钟内可用）。
  final Duration autoLockAfter;

  Uint8List? _mk;
  Uint8List? _lk;
  Uint8List? _ukPriv;
  Uint8List? _ukPub;
  String? _userId;
  String? _libraryId;
  DateTime? _lastUsedAt;

  /// 是否已解锁。
  bool get isUnlocked => _lk != null;

  /// 当前会话对应的账号与库（未解锁时为空）。
  String? get userId => _userId;
  String? get libraryId => _libraryId;

  /// 本人的 `UK` 公钥（32B，公开）：给别人封装我的相册信封时用。
  Uint8List? get ukPub => _ukPub;

  /// 本人的 `UK` 私钥（32B）：解开"别人封给我的"相册信封时用，锁定即抹掉。
  Uint8List get ukPriv {
    final key = _ukPriv;
    if (key == null || !isUnlocked) throw const LockedException();
    touch();
    return key;
  }

  /// 是否因超时而需要重新解锁。
  bool get isExpired {
    final at = _lastUsedAt;
    if (at == null || !isUnlocked) return true;
    return DateTime.now().difference(at) > autoLockAfter;
  }

  /// 用恢复码熵打开两层信封：`MK` ← `mk_envelope_recovery`，`LK` ← `lk_wrapped`（§6.3.3）。
  ///
  /// 同时打开 `UK` 私钥信封（`uk_priv_wrapped`，AAD `uk\0<userId>`）：相册成员的信封
  /// 是用对方 `UK` 公钥做的 ECIES，没有 `UK` 私钥就解不开自己那份（§8.4.2）。
  void unlockWithRecoveryCode({
    required Uint8List entropy,
    required String userId,
    required String libraryId,
    required Uint8List mkEnvelope,
    required Uint8List lkWrapped,
    required Uint8List ukPrivWrapped,
    required Uint8List ukPub,
  }) {
    if (entropy.length != _keyBytes) {
      throw const UnlockException('恢复码不正确');
    }
    final Uint8List mk;
    try {
      mk = unsealMkFromRecoveryCode(
        entropy: entropy,
        userId: userId,
        envelope: mkEnvelope,
        sodium: sodium,
      );
    } on SecretBoxAuthenticationError {
      throw const UnlockException('恢复码不正确');
    }

    final Uint8List lk;
    final Uint8List ukPriv;
    try {
      lk = _openEnvelope(
        key: mk,
        envelope: lkWrapped,
        aad: EnvelopeAad.libraryKey(userId, libraryId),
      );
      ukPriv = _openEnvelope(
        key: mk,
        envelope: ukPrivWrapped,
        aad: EnvelopeAad.ukEnvelope(userId),
      );
    } catch (_) {
      wipe(mk);
      throw const UnlockException('恢复码不正确');
    }

    lock();
    _mk = mk;
    _lk = lk;
    _ukPriv = ukPriv;
    _ukPub = Uint8List.fromList(ukPub);
    _userId = userId;
    _libraryId = libraryId;
    touch();
  }

  /// 取某个素材某个变体的内容密钥（§5.4）。
  ///
  /// `original` 用 `FK`，派生变体再走 `FK_variant`；两者都不缓存。
  Uint8List fileKey({required String dedupeTagHex, required String variant}) {
    final lk = _lk;
    if (lk == null) throw const LockedException();
    touch();
    final tag = decodeHex(dedupeTagHex);
    if (tag.length != 32) {
      throw ArgumentError('dedupeTag 必须是 32 字节，实际 ${tag.length} 字节');
    }
    final fk = deriveFkFromLibraryKey(libraryKey: lk, dedupeTag: tag);
    if (variant == 'original') return fk;
    return deriveFkVariant(fk: fk, variant: variant);
  }

  /// 记录一次使用，顺带把超时计时往后推。
  void touch() => _lastUsedAt = DateTime.now();

  /// 在回调期间借用 `LK`（下载器需要它派生素材密钥）。
  ///
  /// 不对外返回 `LK` 的引用：调用方只能在回调里同步/异步使用，用完即弃，
  /// 避免库钥匙被某个长生命周期对象顺手存下来。
  Future<T> withLibraryKey<T>(Future<T> Function(Uint8List libraryKey) action) {
    final lk = _requireLibraryKey();
    return action(lk);
  }

  /// 同步版本：AEAD 加解密本身是同步的，用异步桥接会把内部异常吞成 "failed"。
  T withLibraryKeySync<T>(T Function(Uint8List libraryKey) action) {
    return action(_requireLibraryKey());
  }

  Uint8List _requireLibraryKey() {
    final lk = _lk;
    if (lk == null) throw const LockedException();
    touch();
    return lk;
  }

  /// 手动锁定（切后台、退出登录、超时）。
  void lock() {
    wipe(_mk);
    wipe(_lk);
    wipe(_ukPriv);
    wipe(_ukPub);
    _mk = null;
    _lk = null;
    _ukPriv = null;
    _ukPub = null;
    _userId = null;
    _libraryId = null;
    _lastUsedAt = null;
  }

  /// 超时则自动锁定，返回是否仍然可用。
  bool ensureFresh() {
    if (isExpired) {
      lock();
      return false;
    }
    touch();
    return true;
  }

  Uint8List _openEnvelope({
    required Uint8List key,
    required Uint8List envelope,
    required Uint8List aad,
  }) {
    if (envelope.length < _nonceBytes + kAeadTagBytes) {
      throw const UnlockException('恢复码不正确');
    }
    final nonce = Uint8List.sublistView(envelope, 0, _nonceBytes);
    final cipherText = Uint8List.sublistView(envelope, _nonceBytes);
    final secureKey = sodium.secureCopy(key);
    try {
      final plain = sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: cipherText,
        nonce: nonce,
        key: secureKey,
        additionalData: aad,
      );
      if (plain.length != _keyBytes) {
        throw const UnlockException('恢复码不正确');
      }
      return plain;
    } finally {
      secureKey.dispose();
    }
  }
}

/// 把字节清零（密钥材料用完必须擦掉，不能等 GC）。
void wipe(Uint8List? bytes) {
  if (bytes == null) return;
  bytes.fillRange(0, bytes.length, 0);
}

/// 十六进制转字节；奇数长度或非法字符抛 [FormatException]。
Uint8List decodeHex(String value) {
  if (value.length.isOdd) {
    throw const FormatException('十六进制长度必须是偶数');
  }
  final out = Uint8List(value.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(value.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}
