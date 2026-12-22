/// 用恢复码解封 `MK`，以及库链的 `FK` / `FK_variant` 派生（ARCHITECTURE §5.4、§6.3.2、§6.3.3、§6.3.4）。
///
/// 恢复码只用于解 `mk_envelope_recovery`：`KEK_rec = HKDF(熵, "recovery")`，
/// 再用 XChaCha20-Poly1305 解信封（AAD 必须逐字节等于服务端口径，见 [EnvelopeAad]）。
/// 恢复码本地生成、**从不参与登录**，服务端只存被包裹的 MK（§6.3.4）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

import 'envelope_aad.dart';
import 'kdf.dart';

/// MK 信封的 `kdfId`，同时是 `EnvelopeAad.mkEnvelope` 的第二个字段。
///
/// 另一种封装走独立口令（`kdfId = "pass"`，Argon2id 派生），两条路径共用同一套信封格式。
const String kMkKdfIdRecovery = 'recovery';

/// XChaCha20-Poly1305 的 nonce 长度：24 字节（libsodium `NPUBBYTES`）。
const int kAeadNonceBytes = 24;

/// XChaCha20-Poly1305 的认证标签长度：16 字节（libsodium `ABYTES`）。
const int kAeadTagBytes = 16;

/// 解封失败（密码学层面的失败），对外只暴露「恢复码不正确」。
///
/// 不区分「标签校验失败」「信封被截断」「AAD 不匹配」：这些细节只会帮攻击者
/// 判断自己离正确恢复码有多近，因此统一成同一个异常与同一句中文提示。
class SecretBoxAuthenticationError implements Exception {
  const SecretBoxAuthenticationError(this.message);

  /// 可直接展示给用户的文案。
  final String message;

  @override
  String toString() => 'SecretBoxAuthenticationError: $message';
}

Sodium? _boundSodium;

/// 绑定全局 libsodium 实例（由 App 启动阶段 `sodiumInit()` 之后调用一次）。
///
/// 本模块是纯 Dart，不负责加载二进制；单元测试可以省略绑定、直接把实例传给
/// [unsealMkFromRecoveryCode] 的 `sodium` 参数。
void bindSodium(Sodium sodium) {
  _boundSodium = sodium;
}

/// 用 32 字节恢复码熵解封 MK（§6.3.3 自举流程中的一步）。
///
/// 信封字节布局（客户端约定，服务端从不解析）：`nonce(24) ‖ ciphertext`，
/// 其中 ciphertext 为 `MK(32) ‖ tag(16)`；AAD 固定为
/// `EnvelopeAad.mkEnvelope(userId, 'recovery')`。
///
/// 失败一律抛 [SecretBoxAuthenticationError]（消息「恢复码不正确」），
/// 不把 libsodium 的异常原样外泄。
Uint8List unsealMkFromRecoveryCode({
  required Uint8List entropy,
  required String userId,
  required Uint8List envelope,
  Sodium? sodium,
}) {
  if (entropy.length != kKeyBytes) {
    throw ArgumentError('恢复码熵必须是 $kKeyBytes 字节');
  }
  final engine = sodium ?? _boundSodium;
  if (engine == null) {
    throw StateError('libsodium 未初始化：请先 sodiumInit() 并调用 bindSodium()');
  }
  if (envelope.length < kAeadNonceBytes + kAeadTagBytes) {
    // 结构上就不可能是信封：同样只报「恢复码不正确」，不透露长度信息。
    throw const SecretBoxAuthenticationError('恢复码不正确');
  }

  final kekRec = hkdfSha256(
    ikm: entropy,
    info: kdfInfo(kInfoKekRecovery),
    length: kKeyBytes,
  );
  final nonce = Uint8List.sublistView(envelope, 0, kAeadNonceBytes);
  final cipherText = Uint8List.sublistView(envelope, kAeadNonceBytes);
  final aad = EnvelopeAad.mkEnvelope(userId, kMkKdfIdRecovery);

  // 密钥放进 libsodium 的受保护内存，用完立即 dispose（§8.13.2 的同一思路）。
  final kekRecKey = engine.secureCopy(kekRec);
  try {
    final mk = engine.crypto.aeadXChaCha20Poly1305IETF.decrypt(
      cipherText: cipherText,
      nonce: nonce,
      key: kekRecKey,
      additionalData: aad,
    );
    if (mk.length != kKeyBytes) {
      throw const SecretBoxAuthenticationError('恢复码不正确');
    }
    return mk;
  } on SecretBoxAuthenticationError {
    rethrow;
  } catch (_) {
    throw const SecretBoxAuthenticationError('恢复码不正确');
  } finally {
    // 派生出的 KEK_rec 只应活在这一小段调用里（§6.3.2 解锁后 5 分钟内可用）。
    kekRecKey.dispose();
  }
}

/// `FK = HKDF(LK, "fk" ‖ dedupeTag)`（§5.4）。
///
/// 只依赖 `LK` 与去重标签，而标签是服务端元数据，因此换机/重装/本地清理之后
/// 拿到 `LK` 就能重算任意素材的 `FK`，不需要本地明文哈希（P0-1）。
Uint8List deriveFkFromLibraryKey({
  required Uint8List libraryKey,
  required Uint8List dedupeTag,
}) {
  if (dedupeTag.isEmpty) {
    throw ArgumentError('dedupeTag 不能为空：FK 必须绑定素材的稳定标识');
  }
  return hkdfSha256(
    ikm: libraryKey,
    info: kdfInfo(kInfoFk, dedupeTag),
    length: kKeyBytes,
  );
}

/// `FK_variant = HKDF(FK, "variant" ‖ variant)`（§5.4）。
///
/// 三档变体各自一把密钥、互不可推导：同一素材的 thumb / preview / original
/// 不会共用密钥与 header（P0-2、R35）。
Uint8List deriveFkVariant({
  required Uint8List fk,
  required String variant,
}) {
  if (variant.isEmpty) {
    throw ArgumentError('variant 不能为空');
  }
  return hkdfSha256(
    ikm: fk,
    info: kdfInfo(kInfoFkVariant, utf8.encode(variant)),
    length: kKeyBytes,
  );
}
