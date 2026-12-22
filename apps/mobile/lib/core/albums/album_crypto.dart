/// 相册的 AEAD 与信封（§8.0.3）。
///
/// 三把钥匙的关系：
///   - `LK`（解锁会话持有）用来包 owner 自己的 `AK` 信封；
///   - `AK` 用来加密相册名，并把每条引用的 `FK` 包成 `wrappedFk`（AAD 带 albumId/assetId/epoch）；
///   - `FK` 才是解素材字节的钥匙。
///
/// 因此在相册里能看到的照片，**必须**同时拿到 `AK` 与该条目的 `wrappedFk`；
/// 这也是后续成员邀请能在服务端零知识前提下控制可见范围的原因。
library;

import 'dart:convert' show base64, utf8;
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

import '../crypto/envelope_aad.dart';
import '../download/downloader.dart' show DecryptException;
import 'models.dart';
import '../unlock/unlock_session.dart';

/// 建册时产出的三样东西：AK 本身、给服务端的信封、名字密文。
class AlbumKeyMaterial {
  const AlbumKeyMaterial({
    required this.ak,
    required this.akWrapped,
    required this.nameCt,
  });

  /// AK 明文（32B），只在内存里用于加密名字与包裹 FK。
  final Uint8List ak;

  /// AK 信封（base64），发给服务端保存。
  final String akWrapped;

  /// 相册名密文（base64）。
  final String nameCt;

  static const String akAlg = 'xchacha20p1305-lk-1';
  static const String nameAlg = 'xchacha20p1305-1';
}

/// 相册钥匙操作。
class AlbumCrypto {
  AlbumCrypto({required this.sodium, required this.session});

  final Sodium sodium;
  final UnlockSession session;

  /// 已解开的 AK 缓存（按 albumId|epoch）：宫格一次加 20 张时不必重复开信封。
  final Map<String, Uint8List> _akCache = <String, Uint8List>{};

  static const int _keyBytes = 32;
  static const int _nonceBytes = 24;
  static const int _tagBytes = 16;

  /// 随机生成一把 AK（建册、或未来的 epoch 轮换都用它）。
  Uint8List generateKey() => sodium.randombytes.buf(_keyBytes);

  /// 建册：生成 AK → 用 LK 包信封 → 用 AK 加密名字。
  AlbumKeyMaterial createAlbumKeys({
    required String albumId,
    required String name,
  }) {
    final userId = session.userId;
    if (!session.isUnlocked || userId == null) {
      throw const LockedException('解锁后才能创建相册');
    }
    final ak = generateKey();
    final akWrapped = _sealWithSession(
      plain: ak,
      aad: EnvelopeAad.albumKey(albumId, 1, userId),
    );
    final nameCt = encryptName(albumId: albumId, epoch: 1, name: name, ak: ak);
    return AlbumKeyMaterial(ak: ak, akWrapped: akWrapped, nameCt: nameCt);
  }

  /// 打开某册的 AK（用本人 LK 解信封）。
  Uint8List openAlbumKey({
    required String albumId,
    required int epoch,
    required String akWrappedBase64,
  }) {
    final userId = session.userId;
    if (!session.isUnlocked || userId == null) {
      throw const LockedException('解锁后才能进入相册');
    }
    return _openWithSession(
      envelope: _decodeB64(akWrappedBase64),
      aad: EnvelopeAad.albumKey(albumId, epoch, userId),
    );
  }

  /// 取某册的 AK（带缓存）。
  Uint8List akOf({
    required String albumId,
    required int epoch,
    required String akWrappedBase64,
  }) {
    final cacheKey = '$albumId|$epoch';
    final cached = _akCache[cacheKey];
    if (cached != null) return cached;
    final ak = openAlbumKey(
      albumId: albumId,
      epoch: epoch,
      akWrappedBase64: akWrappedBase64,
    );
    _akCache[cacheKey] = ak;
    return ak;
  }

  /// 锁定 / 退出登录时清掉 AK 缓存（明文 AK 不留在内存里）。
  void clearKeyCache() {
    for (final key in _akCache.values) {
      key.fillRange(0, key.length, 0);
    }
    _akCache.clear();
  }

  /// 把一张素材包成相册条目：现算 FK（不缓存）→ 用当前 AK 包裹。
  AlbumItemRequest wrapAssetFk({
    required String albumId,
    required int epoch,
    required String akWrappedBase64,
    required String assetId,
    required String dedupeTagHex,
  }) {
    final ak = akOf(
      albumId: albumId,
      epoch: epoch,
      akWrappedBase64: akWrappedBase64,
    );
    final fk = session.fileKey(dedupeTagHex: dedupeTagHex, variant: 'original');
    try {
      return AlbumItemRequest(
        assetId: assetId,
        wrappedFk: wrapFk(
          albumId: albumId,
          assetId: assetId,
          epoch: epoch,
          fk: fk,
          ak: ak,
        ),
      );
    } finally {
      // FK 是现算的临时钥匙，包完立刻擦掉。
      fk.fillRange(0, fk.length, 0);
    }
  }

  /// 加密相册名（AAD 绑定 albumId 与 epoch：名字不能被搬到别的册子里用）。
  String encryptName({
    required String albumId,
    required int epoch,
    required String name,
    required Uint8List ak,
  }) {
    final aad = EnvelopeAad.albumName(albumId, epoch);
    final nonce = sodium.randombytes.buf(_nonceBytes);
    final secureKey = sodium.secureCopy(ak);
    try {
      final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: Uint8List.fromList(_utf8(name)),
        nonce: nonce,
        key: secureKey,
        additionalData: aad,
      );
      return _encodeB64(<int>[...nonce, ...body]);
    } finally {
      secureKey.dispose();
    }
  }

  /// 解密相册名；解不开就返回空串（界面显示「已加密的相册」，不暴露原因）。
  String decryptName({
    required String albumId,
    required int epoch,
    required String nameCtBase64,
    required Uint8List ak,
  }) {
    try {
      final raw = _decodeB64(nameCtBase64);
      if (raw.length < _nonceBytes + _tagBytes) return '';
      final secureKey = sodium.secureCopy(ak);
      try {
        final plain = sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
          cipherText: Uint8List.sublistView(raw, _nonceBytes),
          nonce: Uint8List.sublistView(raw, 0, _nonceBytes),
          key: secureKey,
          additionalData: EnvelopeAad.albumName(albumId, epoch),
        );
        return _decodeUtf8(plain);
      } finally {
        secureKey.dispose();
      }
    } catch (_) {
      return '';
    }
  }

  /// 把素材的 FK 包成相册条目（AAD 绑定 albumId/assetId/epoch）。
  String wrapFk({
    required String albumId,
    required String assetId,
    required int epoch,
    required Uint8List fk,
    required Uint8List ak,
  }) {
    final aad = EnvelopeAad.albumItem(albumId, assetId, epoch);
    final nonce = sodium.randombytes.buf(_nonceBytes);
    final secureKey = sodium.secureCopy(ak);
    try {
      final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: fk,
        nonce: nonce,
        key: secureKey,
        additionalData: aad,
      );
      return _encodeB64(<int>[...nonce, ...body]);
    } finally {
      secureKey.dispose();
    }
  }

  /// 解开条目的 `wrappedFk`，得到解素材用的 FK。
  Uint8List unwrapFk({
    required String albumId,
    required String assetId,
    required int epoch,
    required String wrappedFkBase64,
    required Uint8List ak,
  }) {
    final raw = _decodeB64(wrappedFkBase64);
    if (raw.length < _nonceBytes + _tagBytes) {
      throw const DecryptException('相册条目已损坏');
    }
    final secureKey = sodium.secureCopy(ak);
    try {
      return sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(raw, _nonceBytes),
        nonce: Uint8List.sublistView(raw, 0, _nonceBytes),
        key: secureKey,
        additionalData: EnvelopeAad.albumItem(albumId, assetId, epoch),
      );
    } on SodiumException {
      // AAD 不匹配（换素材 / 换 epoch / 换册）在这里统一变成"解不开"，不泄露细节。
      throw const DecryptException('相册条目解不开，可能不属于这个相册');
    } finally {
      secureKey.dispose();
    }
  }

  // ---- LK 信封（owner 自封装；成员邀请轮次改为 UK 公钥封装） ----

  String _sealWithSession({required Uint8List plain, required Uint8List aad}) {
    final nonce = sodium.randombytes.buf(_nonceBytes);
    String out = '';
    var failed = false;
    // withLibraryKey 是异步接口，这里用同步桥接：AEAD 本身是同步的。
    session
        .withLibraryKey((lk) async {
          final secureKey = sodium.secureCopy(lk);
          try {
            final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
              message: plain,
              nonce: nonce,
              key: secureKey,
              additionalData: aad,
            );
            out = _encodeB64(<int>[...nonce, ...body]);
          } finally {
            secureKey.dispose();
          }
        })
        .catchError((Object _) {
          failed = true;
        });
    if (failed || out.isEmpty) {
      throw const LockedException('解锁后才能创建相册');
    }
    return out;
  }

  Uint8List _openWithSession({required Uint8List envelope, required Uint8List aad}) {
    if (envelope.length < _nonceBytes + _tagBytes) {
      throw const DecryptException('相册信封已损坏');
    }
    Uint8List? out;
    var failed = false;
    session
        .withLibraryKey((lk) async {
          final secureKey = sodium.secureCopy(lk);
          try {
            out = sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
              cipherText: Uint8List.sublistView(envelope, _nonceBytes),
              nonce: Uint8List.sublistView(envelope, 0, _nonceBytes),
              key: secureKey,
              additionalData: aad,
            );
          } finally {
            secureKey.dispose();
          }
        })
        .catchError((Object _) {
          failed = true;
        });
    if (failed || out == null) {
      throw const DecryptException('相册钥匙打不开，请重新解锁');
    }
    return out!;
  }

  Uint8List _decodeB64(String value) =>
      Uint8List.fromList(base64.decode(value));

  String _encodeB64(List<int> bytes) => base64.encode(bytes);
}

// ---- 编解码小工具（纯 Dart，只依赖 dart:convert） ----

List<int> _utf8(String value) => utf8.encode(value);

String _decodeUtf8(List<int> bytes) => utf8.decode(bytes, allowMalformed: true);
