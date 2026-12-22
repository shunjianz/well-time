/// HKDF-SHA256（RFC 5869）与全库的 HKDF `info` 标签（ARCHITECTURE §5.4、§6.3.1、§6.3.2）。
///
/// 密钥层级里的每一把子密钥都只能由 HKDF 派生，且每次带不同的 `info` 标签
/// （§6.3.1「所有子密钥来源唯一」）。**本文件里的标签是跨版本契约**：改一个字节
/// 就等于换掉全库的钥匙，因此集中在这里、并逐条标注文档出处。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 去重密钥标签：`k_dedupe = HKDF(LK, "dedupe")`（§5.4）。
const String kInfoDedupe = 'dedupe';

/// 素材密钥的 info 前缀：`FK = HKDF(LK, "fk" ‖ dedupeTag)`（§5.4）。
///
/// 注意它是**前缀**，真实 info 还必须拼上 32 字节 `dedupeTag`，见 [kdfInfo]。
const String kInfoFk = 'fk';

/// 变体密钥的 info 前缀：`FK_variant = HKDF(FK, "variant" ‖ variant)`（§5.4）。
const String kInfoFkVariant = 'variant';

/// 恢复码 → `KEK_rec` 的标签：§6.3.1 明确写 `info="recovery"`。
const String kInfoKekRecovery = 'recovery';

/// MK 包裹 `UK_priv` 的标签（§6.3.2 只画了「包裹 UK_priv」，未固定字符串）。
///
/// 文档未固定，取 `wt/<用途>/v1` 形式，并集中在此便于一次性改。
const String kInfoUkPriv = 'wt/uk-priv/v1';

/// HKDF-SHA256 的 HashLen：32 字节。
const int kHashLen = 32;

/// 所有对称密钥（MK/LK/FK/KEK/k_dedupe）统一 32 字节（§6.3.1、§6.3.2）。
const int kKeyBytes = 32;

/// RFC 5869 定义的单次派生上限：`255 * HashLen`。
const int _maxOutputBytes = 255 * kHashLen;

/// 标准 RFC 5869 HKDF-SHA256（Extract + Expand）。
///
/// - `ikm`：输入密钥材料（如 32 字节恢复码熵、`LK`、`FK`）；
/// - `salt`：可选；不传（或传空）时按 RFC 用 32 字节全零盐；
/// - `info`：用途标签，**必须**用本文件的 `kInfo*` 常量拼出来；
/// - `length`：输出字节数，1..255*32。
///
/// 需要超过 255 段时直接拒绝：RFC 里 counter 只有 1 字节，静默截断会派生出错误密钥。
Uint8List hkdfSha256({
  required Uint8List ikm,
  Uint8List? salt,
  required List<int> info,
  required int length,
}) {
  if (length <= 0 || length > _maxOutputBytes) {
    throw ArgumentError('HKDF 输出长度必须在 1..$_maxOutputBytes 之间，实际 $length');
  }

  final saltBytes = (salt == null || salt.isEmpty) ? Uint8List(kHashLen) : salt;
  // Extract：PRK = HMAC-SHA256(salt, IKM)
  final prk = Hmac(sha256, saltBytes).convert(ikm).bytes;

  // Expand：T(i) = HMAC(PRK, T(i-1) ‖ info ‖ i)
  final out = BytesBuilder(copy: false);
  var previous = const <int>[];
  var counter = 1;
  while (out.length < length) {
    final block = Hmac(sha256, prk)
        .convert(<int>[...previous, ...info, counter])
        .bytes;
    out.add(block);
    previous = block;
    counter += 1;
  }
  return Uint8List.sublistView(out.toBytes(), 0, length);
}

/// 把「标签 + 后缀」拼成 HKDF 的 `info` 字节。
///
/// 文档写法是 `"fk" ‖ dedupeTag`、`"variant" ‖ variant`（§5.4），即标签是 UTF-8
/// 明文前缀、后缀是原始字节；拼接顺序不可交换，否则同一把 LK 会派生出别的密钥。
Uint8List kdfInfo(String label, [List<int>? suffix]) {
  final out = BytesBuilder(copy: false)..add(utf8.encode(label));
  if (suffix != null && suffix.isNotEmpty) out.add(suffix);
  return out.toBytes();
}
