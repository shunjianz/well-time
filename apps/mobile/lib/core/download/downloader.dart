/// 下载并解密回放（ARCHITECTURE §5.4、§8.9、§9.5「用云备份取回」）。
///
/// 一条链路的四道校验，缺一不可：
///  1. 密文长度与 `ciphertextSize` 一致；
///  2. 密文 SHA-256 与契约声明一致（覆盖 magic/version/header/chunk_size，P0-2）；
///  3. 容器里随密文存的 24 B header 与服务端元数据一致（防替换头部做 nonce 复用，R35）；
///  4. 解密后的明文 SHA-256 与调用方手里的原文件哈希一致 —— 这一条是"一字节不差"的最终判据。
///
/// 密钥永远在本机派生：`FK = HKDF(LK,"fk"‖dedupeTag)`，变体再派生 `FK_variant`。
/// 服务端只签发指向密文的门票，它既没有 `LK` 也解不开（R1/R16）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../crypto/container.dart';
import '../crypto/mk_unseal.dart';
import '../library/api.dart';
import '../library/models.dart';

/// 解密失败：统一一种异常，界面只显示"文件校验不通过，请重新备份"。
class DecryptException implements Exception {
  const DecryptException(this.message);

  final String message;

  @override
  String toString() => 'DecryptException: $message';
}

/// secretstream 解密的抽象。
///
/// 抽出来有两个目的：一是把 libsodium 的具体 API 关在 `sodium_decrypter.dart` 一个文件里，
/// 二是让"校验顺序 + 密钥派生"这部分能在纯 Dart 单测里跑（不需要真加密库）。
abstract class SlotDecrypter {
  /// 用 [key] 解开 [body] 里的全部分片。
  Future<Uint8List> decrypt({
    required Uint8List key,
    required Uint8List header,
    required Uint8List body,
    required int chunkSize,
  });
}

/// 解密成功的一份内容。
class DownloadedAsset {
  const DownloadedAsset({
    required this.assetId,
    required this.variant,
    required this.bytes,
    required this.plaintextSha256,
    this.contentType,
  });

  final String assetId;

  /// 实际取到的变体（缩略图缺席时可能是降档的 `preview`）。
  final String variant;
  final Uint8List bytes;

  /// 明文 SHA-256（32 字节），可与本地原文件比对。
  final Uint8List plaintextSha256;
  final String? contentType;

  /// 十六进制形式，便于日志与断言。
  String get plaintextSha256Hex => _hex(plaintextSha256);
}

/// 一个素材的下载器。
class AssetDownloader {
  AssetDownloader({
    required this.api,
    required this.fetcher,
    required this.decrypter,
    this.grantToken,
  });

  final LibraryReadApi api;
  final CiphertextFetcher fetcher;
  final SlotDecrypter decrypter;

  /// 取相册口令令牌（相册视图取图时放进 `X-Album-Grant`）。
  ///
  /// 云图库自己的素材不需要；共享相册里别人的素材必须带，否则服务端回
  /// `ALBUM_PASSWORD_REQUIRED`（§8.16.2 P1-15）。
  final String? Function(String albumId)? grantToken;

  /// 下载并解密一个槽位。
  ///
  /// [albumId] 非空表示"从相册视图取图"：签名 URL 会带相册上下文与口令令牌。
  /// [expectedPlaintextSha256] 来自本地索引里那张原文件的 BLAKE3/SHA-256 记录；
  /// 传了就必须一致，否则按"校验不通过"处理，绝不把可疑内容交给播放器。
  Future<DownloadedAsset> download({
    required LibraryAsset asset,
    Uint8List? libraryKey,
    Uint8List? fileKey,
    String? albumId,
    String resourceRole = 'photo',
    String variant = 'original',
    Uint8List? expectedPlaintextSha256,
  }) async {
    if (libraryKey == null && fileKey == null) {
      throw const DecryptException('缺少解密钥匙');
    }
    final token = albumId == null ? null : grantToken?.call(albumId);
    final slots = await api.fetchSlots(
      <SlotRequest>[
        SlotRequest(
          assetId: asset.assetId,
          resourceRole: resourceRole,
          variant: variant,
        ),
      ],
      albumId: albumId,
      headers: token == null || token.isEmpty
          ? null
          : <String, String>{'X-Album-Grant': token},
    );
    if (slots.isEmpty) {
      throw DecryptException('没有取到 ${asset.assetId} 的下载地址');
    }
    final slot = slots.first;

    final ciphertext = await fetcher.fetch(slot.url);
    if (slot.ciphertextSize > 0 && ciphertext.length != slot.ciphertextSize) {
      throw DecryptException(
        '密文长度不符：声明 ${slot.ciphertextSize}，实际 ${ciphertext.length}',
      );
    }
    final ciphertextSum = sha256.convert(ciphertext).bytes;
    if (slot.ciphertextSha256.isNotEmpty &&
        _hex(ciphertextSum) != slot.ciphertextSha256.toLowerCase()) {
      throw const DecryptException('密文校验不通过，请重新备份这张照片');
    }

    final container = parseContainer(ciphertext);
    if (slot.chunkSize > 0 && container.chunkSize != slot.chunkSize) {
      throw const DecryptException('分片参数与台账不一致，请重新备份这张照片');
    }
    final declaredHeader = slot.header.isEmpty
        ? null
        : base64.decode(slot.header);
    if (declaredHeader != null &&
        !_sameBytes(declaredHeader, container.header)) {
      throw const DecryptException('头部与台账不一致，已中止解密');
    }

    // 降档槽位要按**实际变体**派生密钥：thumb 缺席时服务端给的是 preview。
    //
    // 两种取钥匙方式：本人的库（`LK` + dedupeTag）与**相册条目**（AK 解开的 `FK`，
    // 跨账号共享时只有这条路可用，§8.0.3）。给了 `fileKey` 就直接用它派生变体。
    final key = fileKey != null
        ? (slot.variant == 'original'
              ? fileKey
              : deriveFkVariant(fk: fileKey, variant: slot.variant))
        : deriveFileKey(
            libraryKey: libraryKey!,
            dedupeTagHex: asset.dedupeTag,
            variant: slot.variant,
          );
    final Uint8List plaintext;
    try {
      plaintext = await decrypter.decrypt(
        key: key,
        header: container.header,
        body: container.body,
        chunkSize: container.chunkSize,
      );
    } on DecryptException {
      rethrow;
    } catch (_) {
      // 不把 libsodium 的异常原样外泄（可能带内部状态）。
      throw const DecryptException('解密失败，文件可能已损坏');
    }

    final plaintextSum = Uint8List.fromList(sha256.convert(plaintext).bytes);
    if (expectedPlaintextSha256 != null &&
        !_sameBytes(expectedPlaintextSha256, plaintextSum)) {
      throw const DecryptException('解密结果与原文件校验不一致');
    }
    return DownloadedAsset(
      assetId: asset.assetId,
      variant: slot.variant,
      bytes: plaintext,
      plaintextSha256: plaintextSum,
      contentType: slot.contentType,
    );
  }
}

/// 由 `LK` 与素材的 `dedupeTag` 派生某个变体的内容密钥（§5.4）。
///
/// `original` 直接用 `FK`；派生变体再走 `FK_variant = HKDF(FK,"variant"‖variant)`，
/// 因此同一素材的三档对象互不可推导（P0-2、R35）。
Uint8List deriveFileKey({
  required Uint8List libraryKey,
  required String dedupeTagHex,
  required String variant,
}) {
  final Uint8List tag;
  try {
    tag = _decodeHex(dedupeTagHex);
  } on FormatException {
    throw const DecryptException('素材缺少有效的去重标签，无法派生解密密钥');
  }
  if (tag.length != 32) {
    throw const DecryptException('去重标签长度不对，无法派生解密密钥');
  }
  final fk = deriveFkFromLibraryKey(libraryKey: libraryKey, dedupeTag: tag);
  if (variant == 'original') return fk;
  return deriveFkVariant(fk: fk, variant: variant);
}

/// 十六进制转字节；奇数长度或非法字符一律 [FormatException]。
Uint8List _decodeHex(String value) {
  if (value.length.isOdd) {
    throw const FormatException('十六进制长度必须是偶数');
  }
  final out = Uint8List(value.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(value.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _hex(List<int> bytes) {
  final buffer = StringBuffer();
  for (final b in bytes) {
    buffer.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
