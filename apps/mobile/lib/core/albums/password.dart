/// 相册访问口令（§8.16.2 P1-5 / P1-15）。
///
/// 口令从不出设备：
///  - `KEK_pw = Argon2id(口令, salt, mem, ops)`，参数**跟着信封存**（换机也按它算）；
///  - `verifier = HMAC-SHA256(KEK_pw, "album-password-verifier" ‖ 0x00 ‖ albumId)`：
///    服务端只存 `sha256(verifier)`，用它判断口令对不对；
///  - 每个 epoch 的 `AK` 用 `KEK_pw` 单独封一条 `wrappedAk`，服务端只存密文。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:sodium_libs/sodium_libs_sumo.dart';

import '../crypto/envelope_aad.dart';

/// 口令强度（P1-5）：≥6 位**且不是纯数字**；纯数字只允许临时分享链接。
String? validateAlbumPassword(String password) {
  if (password.length < 6) return '口令至少 6 位';
  if (RegExp(r'^\d+$').hasMatch(password)) {
    return '不要用纯数字口令，字母或符号混一点更安全';
  }
  return null;
}

/// 口令 KDF 参数。
///
/// 32 MiB / t=3：中端机约 0.4–0.8 s，低端机不会 OOM（低于 Android 常见 128 MB 堆）；
/// 服务端对 `mem` 有 8–64 MiB 的硬区间，超了直接 412。
class AlbumPasswordKdf {
  const AlbumPasswordKdf({
    this.alg = 'argon2id13-1',
    this.memKib = 32768,
    this.ops = 3,
    this.par = 1,
  });

  final String alg;
  final int memKib;
  final int ops;
  final int par;
}

/// 一次设置口令要提交的全部密文材料。
class AlbumPasswordPayload {
  const AlbumPasswordPayload({
    required this.kdfAlg,
    required this.kdfSalt,
    required this.kdfMem,
    required this.kdfOps,
    required this.kdfPar,
    required this.verifier,
    required this.wrappedAk,
    required this.alg,
    required this.epoch,
  });

  final String kdfAlg;
  final String kdfSalt;
  final int kdfMem;
  final int kdfOps;
  final int kdfPar;
  final String verifier;
  final String wrappedAk;
  final String alg;
  final int epoch;

  Map<String, Object?> toJson() => <String, Object?>{
    'kdfAlg': kdfAlg,
    'kdfSalt': kdfSalt,
    'kdfMem': kdfMem,
    'kdfOps': kdfOps,
    'kdfPar': kdfPar,
    'verifier': verifier,
    'wrappedAk': wrappedAk,
    'alg': alg,
    'epoch': epoch,
  };
}

/// 服务端下发的口令元信息。
class AlbumPasswordInfo {
  const AlbumPasswordInfo({
    required this.enabled,
    required this.keyEpoch,
    this.kdfAlg = '',
    this.kdfSalt = '',
    this.kdfMem = 0,
    this.kdfOps = 0,
    this.kdfPar = 1,
    this.alg = '',
    this.envelopes = const <AlbumPasswordEnvelope>[],
  });

  final bool enabled;
  final int keyEpoch;
  final String kdfAlg;
  final String kdfSalt;
  final int kdfMem;
  final int kdfOps;
  final int kdfPar;
  final String alg;
  final List<AlbumPasswordEnvelope> envelopes;

  /// 当前 epoch 的信封（口令没换过时通常只有一条）。
  AlbumPasswordEnvelope? envelopeFor(int epoch) {
    for (final e in envelopes) {
      if (e.epoch == epoch) return e;
    }
    return null;
  }

  factory AlbumPasswordInfo.fromJson(Map<String, Object?> json) =>
      AlbumPasswordInfo(
        enabled: json['enabled'] == true,
        keyEpoch: (json['keyEpoch'] as num?)?.toInt() ?? 1,
        kdfAlg: json['kdfAlg'] as String? ?? '',
        kdfSalt: json['kdfSalt'] as String? ?? '',
        kdfMem: (json['kdfMem'] as num?)?.toInt() ?? 0,
        kdfOps: (json['kdfOps'] as num?)?.toInt() ?? 0,
        kdfPar: (json['kdfPar'] as num?)?.toInt() ?? 1,
        alg: json['alg'] as String? ?? '',
        envelopes: (json['envelopes'] as List<dynamic>? ?? const <dynamic>[])
            .whereType<Map<String, Object?>>()
            .map(AlbumPasswordEnvelope.fromJson)
            .toList(growable: false),
      );
}

/// 某个 epoch 的口令信封（密文）。
class AlbumPasswordEnvelope {
  const AlbumPasswordEnvelope({
    required this.epoch,
    required this.wrappedAk,
    this.alg = 'xchacha20p1305-1',
  });

  final int epoch;
  final String wrappedAk;
  final String alg;

  factory AlbumPasswordEnvelope.fromJson(Map<String, Object?> json) =>
      AlbumPasswordEnvelope(
        epoch: (json['epoch'] as num?)?.toInt() ?? 1,
        wrappedAk: json['wrappedAk'] as String? ?? '',
        alg: json['alg'] as String? ?? 'xchacha20p1305-1',
      );
}

/// 解锁结果（令牌放 `X-Album-Grant`）。
class AlbumGrant {
  const AlbumGrant({
    required this.grantToken,
    required this.expiresAt,
    required this.ttlSeconds,
  });

  final String grantToken;
  final DateTime expiresAt;
  final int ttlSeconds;

  bool get isValid => DateTime.now().isBefore(expiresAt);

  factory AlbumGrant.fromJson(Map<String, Object?> json) {
    final ttl = (json['ttlSeconds'] as num?)?.toInt() ?? 1800;
    final expires =
        DateTime.tryParse(json['expiresAt'] as String? ?? '') ??
        DateTime.now().add(Duration(seconds: ttl));
    return AlbumGrant(
      grantToken: json['grantToken'] as String? ?? '',
      expiresAt: expires,
      ttlSeconds: ttl,
    );
  }
}

/// 口令的密码学部分（真 libsodium）。
class AlbumPasswordCrypto {
  AlbumPasswordCrypto({required this.sodium});

  final SodiumSumo sodium;

  /// `KEK_pw = Argon2id(口令, salt, 参数)`：参数一律用传入值，不用"设备当前档位"。
  SecureKey deriveKek({
    required String password,
    required Uint8List salt,
    required AlbumPasswordKdf kdf,
  }) {
    return sodium.crypto.pwhash(
      outLen: 32,
      password: Int8List.fromList(utf8.encode(password)),
      salt: salt,
      opsLimit: kdf.ops,
      memLimit: kdf.memKib * 1024,
      alg: CryptoPwhashAlgorithm.argon2id13,
    );
  }

  /// `verifier = HMAC-SHA256(KEK_pw, "album-password-verifier" + 0x00 + albumId)`。
  Uint8List verifier({required SecureKey kek, required String albumId}) {
    final key = kek.extractBytes();
    try {
      final mac = Hmac(sha256, key);
      final digest = mac.convert(<int>[
        ...utf8.encode('album-password-verifier'),
        0,
        ...utf8.encode(albumId),
      ]);
      return Uint8List.fromList(digest.bytes);
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }

  /// 用 `KEK_pw` 封当前 epoch 的 `AK`（AAD 绑 albumId + epoch）。
  String wrapAk({
    required String albumId,
    required int epoch,
    required Uint8List ak,
    required SecureKey kek,
  }) {
    final nonce = sodium.randombytes.buf(24);
    final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: ak,
      nonce: nonce,
      key: kek,
      additionalData: EnvelopeAad.albumPassword(albumId, epoch),
    );
    return base64Encode(<int>[...nonce, ...body]);
  }

  /// 解口令信封；口令不对返回 null（AEAD 认证失败），不抛给界面。
  Uint8List? openAk({
    required String albumId,
    required int epoch,
    required String wrappedAkBase64,
    required SecureKey kek,
  }) {
    try {
      final raw = base64Decode(wrappedAkBase64);
      if (raw.length < 24 + 16) return null;
      return sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(raw, 24),
        nonce: Uint8List.sublistView(raw, 0, 24),
        key: kek,
        additionalData: EnvelopeAad.albumPassword(albumId, epoch),
      );
    } on SodiumException {
      return null;
    }
  }

  /// 设置口令时一次算齐：salt（调用方给或随机）、verifier、wrappedAk。
  AlbumPasswordPayload buildPayload({
    required String albumId,
    required int epoch,
    required String password,
    required Uint8List ak,
    required AlbumPasswordKdf kdf,
    Uint8List? salt,
  }) {
    final saltBytes = salt ?? sodium.randombytes.buf(16);
    final kek = deriveKek(password: password, salt: saltBytes, kdf: kdf);
    try {
      return AlbumPasswordPayload(
        kdfAlg: kdf.alg,
        kdfSalt: base64Encode(saltBytes),
        kdfMem: kdf.memKib,
        kdfOps: kdf.ops,
        kdfPar: kdf.par,
        verifier: base64Encode(verifier(kek: kek, albumId: albumId)),
        wrappedAk: wrapAk(albumId: albumId, epoch: epoch, ak: ak, kek: kek),
        alg: 'xchacha20p1305-1',
        epoch: epoch,
      );
    } finally {
      kek.dispose();
    }
  }

  /// 解锁用：按元信息里的参数派生，算出 verifier 与（可选的）AK。
  ({String verifier, Uint8List? ak}) deriveForUnlock({
    required String albumId,
    required String password,
    required AlbumPasswordInfo info,
  }) {
    final salt = base64Decode(info.kdfSalt);
    final kdf = AlbumPasswordKdf(
      alg: info.kdfAlg,
      memKib: info.kdfMem,
      ops: info.kdfOps,
      par: info.kdfPar,
    );
    final kek = deriveKek(password: password, salt: salt, kdf: kdf);
    try {
      final v = verifier(kek: kek, albumId: albumId);
      final envelope = info.envelopeFor(info.keyEpoch);
      final ak = envelope == null
          ? null
          : openAk(
              albumId: albumId,
              epoch: envelope.epoch,
              wrappedAkBase64: envelope.wrappedAk,
              kek: kek,
            );
      return (verifier: base64Encode(v), ak: ak);
    } finally {
      kek.dispose();
    }
  }
}
