/// 相册的 AEAD 与信封（§8.0.3、§8.4）。
///
/// 三把钥匙的关系：
///   - `UK`（身份密钥，解锁会话持有私钥）用来收/发 `AK` 信封；
///   - `AK` 用来加密相册名，并把每条引用的 `FK` 包成 `wrappedFk`（AAD 带 albumId/assetId/epoch）；
///   - `FK` 才是解素材字节的钥匙（由本人 `LK` 派生，见 unlock_session）。
///
/// 成员信封的算法是 `ecies-x25519-hkdf-1`（§8.4.2）：**用收件人的 UK 公钥封装**，
/// 服务端不参与密钥派生，因此任一在线成员都能给新成员代补信封，而平台依然解不开。
///
/// 信封字节布局（跨端契约，改一个字节就等于换掉所有人的钥匙）：
/// ```
/// ephemeralPub(32) ‖ nonce(24) ‖ XChaCha20-Poly1305(ak, AAD=albumKey(albumId, epoch, 收件人))
/// ```
/// 派生：`k = HKDF-SHA256(ikm = X25519(sk_eph, pk_dst), salt = pk_eph ‖ pk_dst,
/// info = "ecies-x25519-hkdf-1")`，输出 32 字节。
library;

import 'dart:convert' show base64, utf8;
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';
import 'package:sodium_libs/sodium_libs_sumo.dart' show Scalarmult, SodiumSumo;

import '../crypto/envelope_aad.dart';
import '../crypto/kdf.dart';
import '../download/downloader.dart' show DecryptException;
import '../unlock/unlock_session.dart';
import 'models.dart';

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

  /// 成员信封算法：用成员 `UK` 公钥做 ECIES（§8.4.2）。
  static const String akAlg = 'ecies-x25519-hkdf-1';
  static const String nameAlg = 'xchacha20p1305-1';
}

/// 一次轮换要提交的东西：新 AK、新名字密文、每人的信封。
class AlbumRekeyMaterial {
  const AlbumRekeyMaterial({
    required this.ak,
    required this.nameCt,
    required this.envelopes,
  });

  /// 新 epoch 的 AK 明文（只在内存里用于封 FK 与名字）。
  final Uint8List ak;
  final String nameCt;
  final List<AlbumKeyEnvelope> envelopes;
}

/// 相册钥匙操作。
class AlbumCrypto {
  AlbumCrypto({
    required this.sodium,
    required this.session,
    required this.scalarmult,
  });

  final SodiumSumo sodium;
  final UnlockSession session;

  /// X25519 标量乘（`crypto_scalarmult`）：ECIES 的唯一来源，不允许自研。
  final Scalarmult scalarmult;

  /// 已解开的 AK 缓存（按 albumId|epoch）：宫格一次加 20 张时不必重复开信封。
  final Map<String, Uint8List> _akCache = <String, Uint8List>{};

  static const int _keyBytes = 32;
  static const int _nonceBytes = 24;
  static const int _tagBytes = 16;

  /// ECIES 的 HKDF `info` 标签（与算法名一致，跨端契约）。
  static const String eciesInfo = 'ecies-x25519-hkdf-1';

  /// 信封总长度：ephemeralPub + nonce + (AK + tag)。
  static const int envelopeBytes =
      _keyBytes + _nonceBytes + _keyBytes + _tagBytes;

  /// 随机生成一把 AK（建册与 epoch 轮换都用它）。
  Uint8List generateKey() => sodium.randombytes.buf(_keyBytes);

  /// 建册：生成 AK → 用**自己的 UK 公钥**封装信封 → 用 AK 加密名字。
  AlbumKeyMaterial createAlbumKeys({
    required String albumId,
    required String name,
  }) {
    final userId = session.userId;
    final ukPub = session.ukPub;
    if (!session.isUnlocked || userId == null || ukPub == null) {
      throw const LockedException('解锁后才能创建相册');
    }
    final ak = generateKey();
    final akWrapped = wrapAkForMember(
      albumId: albumId,
      epoch: 1,
      ak: ak,
      memberUserId: userId,
      memberUkPub: ukPub,
    );
    final nameCt = encryptName(albumId: albumId, epoch: 1, name: name, ak: ak);
    return AlbumKeyMaterial(ak: ak, akWrapped: akWrapped, nameCt: nameCt);
  }

  /// 打开某册的 AK（用本人 `UK` 私钥解 ECIES 信封）。
  Uint8List openAlbumKey({
    required String albumId,
    required int epoch,
    required String akWrappedBase64,
  }) {
    final userId = session.userId;
    if (!session.isUnlocked || userId == null) {
      throw const LockedException('解锁后才能进入相册');
    }
    final envelope = _decodeB64(akWrappedBase64);
    if (envelope.length != envelopeBytes) {
      throw const DecryptException('相册信封已损坏');
    }
    final ephemeralPub = Uint8List.sublistView(envelope, 0, _keyBytes);
    final nonce = Uint8List.sublistView(
      envelope,
      _keyBytes,
      _keyBytes + _nonceBytes,
    );
    final body = Uint8List.sublistView(envelope, _keyBytes + _nonceBytes);
    final key = _deriveEciesKey(
      ephemeralPub: ephemeralPub,
      recipientPub: session.ukPub!,
      myPriv: session.ukPriv,
      peerPub: ephemeralPub,
    );
    try {
      return _aeadDecrypt(
        key: key,
        nonce: nonce,
        body: body,
        aad: EnvelopeAad.albumKey(albumId, epoch, userId),
      );
    } on SodiumException {
      throw const DecryptException('相册钥匙打不开，请重新解锁');
    } finally {
      key.fillRange(0, key.length, 0);
    }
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

  /// 把已解开的 AK 放进缓存（刚建册 / 刚轮换时不必再从信封解一遍）。
  void cacheKey({
    required String albumId,
    required int epoch,
    required Uint8List ak,
  }) {
    _akCache['$albumId|$epoch']?.fillRange(0, _keyBytes, 0);
    _akCache['$albumId|$epoch'] = Uint8List.fromList(ak);
  }

  /// 锁定 / 退出登录时清掉 AK 缓存（明文 AK 不留在内存里）。
  void clearKeyCache() {
    for (final key in _akCache.values) {
      key.fillRange(0, key.length, 0);
    }
    _akCache.clear();
  }

  /// 用收件人的 `UK` 公钥把 `AK` 封成他的信封（base64）。
  ///
  /// 这一步谁做都行：不持有 AK 的人做不了，持有 AK 的人做出来都一样（§8.4.2 代劳）。
  String wrapAkForMember({
    required String albumId,
    required int epoch,
    required Uint8List ak,
    required String memberUserId,
    required Uint8List memberUkPub,
  }) {
    if (memberUkPub.length != _keyBytes) {
      throw ArgumentError('成员 UK 公钥必须是 32 字节');
    }
    final ephemeralSk = sodium.randombytes.buf(_keyBytes);
    final ephemeralSecure = sodium.secureCopy(ephemeralSk);
    try {
      final ephemeralPub = scalarmult.base(n: ephemeralSecure);
      final key = _deriveEciesKey(
        ephemeralPub: ephemeralPub,
        recipientPub: memberUkPub,
        myPriv: ephemeralSk,
        peerPub: memberUkPub,
      );
      final nonce = sodium.randombytes.buf(_nonceBytes);
      final body = _aeadEncrypt(
        key: key,
        nonce: nonce,
        plain: ak,
        aad: EnvelopeAad.albumKey(albumId, epoch, memberUserId),
      );
      key.fillRange(0, key.length, 0);
      return _encodeB64(<int>[...ephemeralPub, ...nonce, ...body]);
    } finally {
      ephemeralSecure.dispose();
      ephemeralSk.fillRange(0, ephemeralSk.length, 0);
    }
  }

  /// 轮换：生成新 AK、用新 AK 重加密相册名，并给**每位在册成员**各封一条信封。
  ///
  /// `name` 为空时说明当前解不开旧名字（未解锁），此时不允许轮换：换锁必须能重加密名字。
  AlbumRekeyMaterial rekeyMaterial({
    required String albumId,
    required int newEpoch,
    required String name,
    required List<AlbumMember> members,
  }) {
    final selfID = session.userId;
    if (!session.isUnlocked || selfID == null) {
      throw const LockedException('解锁后才能换钥匙');
    }
    if (name.isEmpty) {
      throw const DecryptException('解不开相册名，无法换钥匙');
    }
    final ak = generateKey();
    final envelopes = <AlbumKeyEnvelope>[];
    for (final member in members) {
      final ukPub = _decodeB64OrEmpty(member.ukPub);
      if (ukPub.length != _keyBytes) {
        // 拿不到对方的公钥就不能给他配新钥匙，这样换锁会缺一条信封 → 服务端会拒。
        continue;
      }
      envelopes.add(
        AlbumKeyEnvelope(
          userId: member.userId,
          epoch: newEpoch,
          wrappedAk: wrapAkForMember(
            albumId: albumId,
            epoch: newEpoch,
            ak: ak,
            memberUserId: member.userId,
            memberUkPub: ukPub,
          ),
          alg: AlbumKeyMaterial.akAlg,
        ),
      );
    }
    return AlbumRekeyMaterial(
      ak: ak,
      nameCt: encryptName(
        albumId: albumId,
        epoch: newEpoch,
        name: name,
        ak: ak,
      ),
      envelopes: envelopes,
    );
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
    final nonce = sodium.randombytes.buf(_nonceBytes);
    final body = _aeadEncrypt(
      key: ak,
      nonce: nonce,
      plain: Uint8List.fromList(utf8.encode(name)),
      aad: EnvelopeAad.albumName(albumId, epoch),
    );
    return _encodeB64(<int>[...nonce, ...body]);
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
      final plain = _aeadDecrypt(
        key: ak,
        nonce: Uint8List.sublistView(raw, 0, _nonceBytes),
        body: Uint8List.sublistView(raw, _nonceBytes),
        aad: EnvelopeAad.albumName(albumId, epoch),
      );
      return utf8.decode(plain, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  /// 故事标题：用故事自己的 epoch 的 AK 加密（AAD 绑 albumId + storyId + epoch）。
  String encryptStoryTitle({
    required String albumId,
    required String storyId,
    required int epoch,
    required String title,
    required Uint8List ak,
  }) {
    final nonce = sodium.randombytes.buf(_nonceBytes);
    final body = _aeadEncrypt(
      key: ak,
      nonce: nonce,
      plain: Uint8List.fromList(utf8.encode(title)),
      aad: EnvelopeAad.storyTitle(albumId, storyId, epoch),
    );
    return _encodeB64(<int>[...nonce, ...body]);
  }

  /// 解故事标题；解不开返回空串（界面退回按日期显示）。
  String decryptStoryTitle({
    required String albumId,
    required String storyId,
    required int epoch,
    required String titleCtBase64,
    required Uint8List ak,
  }) {
    try {
      final raw = _decodeB64(titleCtBase64);
      if (raw.length < _nonceBytes + _tagBytes) return '';
      final plain = _aeadDecrypt(
        key: ak,
        nonce: Uint8List.sublistView(raw, 0, _nonceBytes),
        body: Uint8List.sublistView(raw, _nonceBytes),
        aad: EnvelopeAad.storyTitle(albumId, storyId, epoch),
      );
      return utf8.decode(plain, allowMalformed: true);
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
    final nonce = sodium.randombytes.buf(_nonceBytes);
    final body = _aeadEncrypt(
      key: ak,
      nonce: nonce,
      plain: fk,
      aad: EnvelopeAad.albumItem(albumId, assetId, epoch),
    );
    return _encodeB64(<int>[...nonce, ...body]);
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
    try {
      return _aeadDecrypt(
        key: ak,
        nonce: Uint8List.sublistView(raw, 0, _nonceBytes),
        body: Uint8List.sublistView(raw, _nonceBytes),
        aad: EnvelopeAad.albumItem(albumId, assetId, epoch),
      );
    } on SodiumException {
      // AAD 不匹配（换素材 / 换 epoch / 换册）在这里统一变成"解不开"，不泄露细节。
      throw const DecryptException('相册条目解不开，可能不属于这个相册');
    }
  }

  // ---- ECIES 与 AEAD 小工具 ----

  /// `k = HKDF-SHA256(X25519(myPriv, peerPub), salt = epk ‖ rpk, info = 算法名)`。
  ///
  /// 两端传入的 `(epk, rpk)` 必须一致（封装方 epk 是自己的临时公钥、rpk 是收件人公钥；
  /// 解封方正好相反），否则盐不同、派生出的钥匙也不同。
  Uint8List _deriveEciesKey({
    required Uint8List ephemeralPub,
    required Uint8List recipientPub,
    required Uint8List myPriv,
    required Uint8List peerPub,
  }) {
    final securePriv = sodium.secureCopy(myPriv);
    Uint8List shared;
    try {
      final out = scalarmult(n: securePriv, p: peerPub);
      shared = out.runUnlockedSync((data) => Uint8List.fromList(data));
    } finally {
      securePriv.dispose();
    }
    try {
      return hkdfSha256(
        ikm: shared,
        salt: Uint8List.fromList(<int>[...ephemeralPub, ...recipientPub]),
        info: kdfInfo(eciesInfo),
        length: _keyBytes,
      );
    } finally {
      shared.fillRange(0, shared.length, 0);
    }
  }

  Uint8List _aeadEncrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List plain,
    required Uint8List aad,
  }) {
    final secureKey = sodium.secureCopy(key);
    try {
      return sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: plain,
        nonce: nonce,
        key: secureKey,
        additionalData: aad,
      );
    } finally {
      secureKey.dispose();
    }
  }

  Uint8List _aeadDecrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List body,
    required Uint8List aad,
  }) {
    final secureKey = sodium.secureCopy(key);
    try {
      return sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: body,
        nonce: nonce,
        key: secureKey,
        additionalData: aad,
      );
    } finally {
      secureKey.dispose();
    }
  }

  Uint8List _decodeB64(String value) =>
      Uint8List.fromList(base64.decode(value));

  Uint8List _decodeB64OrEmpty(String value) {
    if (value.isEmpty) return Uint8List(0);
    try {
      return _decodeB64(value);
    } catch (_) {
      return Uint8List(0);
    }
  }

  String _encodeB64(List<int> bytes) => base64.encode(bytes);
}
