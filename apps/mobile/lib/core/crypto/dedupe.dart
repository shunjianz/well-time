/// 明文指纹与去重标签（ARCHITECTURE §5.4、§6.3.1）。
///
/// 规则的唯一目的是「识别相同，又不让服务端学会比较」：
/// `dedupeTag = HMAC-SHA256(HKDF(LK, "dedupe"), BLAKE3-256(明文))`，
/// 去重域 = 云图库（每用户一把 `LK`），因此跨用户不可比（§5.4）。
///
/// **明文与明文哈希都不出设备**：上传给服务端的只有 HMAC 之后的 tag。
library;

import 'dart:typed_data';

import 'package:blake3_dart/blake3_dart.dart' as blake3;
import 'package:crypto/crypto.dart';

import 'kdf.dart';

/// BLAKE3-256 明文指纹（§6.3.1：算法固定、运行期无回退，落库 `hash_alg = blake3-256-1`）。
///
/// 只在本机使用；它参与 `dedupeTag` 与 `FK` 的派生，换算法即换钥匙（R34）。
///
/// 命名保持架构文档与调用方的既有写法，故豁免 lint 的驼峰约束。
// ignore: non_constant_identifier_names
Uint8List blake3_256Of(Uint8List data) => blake3.blake3(data, 32);

/// `dedupeTag = HMAC-SHA256(k_dedupe, plaintextHash)`，其中 `k_dedupe = HKDF(LK, "dedupe")`（§5.4）。
///
/// `plaintextHash` 必须是 [blake3_256Of] 的输出（32 字节）；`dedupeTag` 既是去重键，
/// 也是「素材稳定标识」——`FK` 靠它重算，所以同一素材在任何设备上都得到同一个 tag，
/// 但换了 `LK` 就完全不同（§5.4「LK 是全库唯一的去重域」）。
Uint8List dedupeTag({
  required Uint8List libraryKey,
  required Uint8List plaintextHash,
}) {
  if (plaintextHash.isEmpty) {
    throw ArgumentError('plaintextHash 不能为空：去重标签必须绑定明文指纹');
  }
  final kDedupe = hkdfSha256(
    ikm: libraryKey,
    info: kdfInfo(kInfoDedupe),
    length: kKeyBytes,
  );
  return Uint8List.fromList(Hmac(sha256, kDedupe).convert(plaintextHash).bytes);
}
