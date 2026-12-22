/// Crockford Base32 编解码（ARCHITECTURE §7.1 资源 ID、§6.3.4 恢复码）。
///
/// 字母表去掉 I、L、O、U，避免与 1、0 混淆；解码时接受小写与常见误抄
/// （I/i/L/l → 1，O/o → 0），但编码输出永远是规范大写形式。
library;

import 'dart:typed_data';

class CrockfordBase32 {
  const CrockfordBase32._();

  static const String alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  /// 编码：5 bit 一组，高位在前；结尾不足 5 bit 的补零（解码时必须校验补零位）。
  static String encode(Uint8List data) {
    final buffer = StringBuffer();
    var acc = 0;
    var bits = 0;
    for (final byte in data) {
      acc = (acc << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        buffer.write(alphabet[(acc >> bits) & 0x1f]);
      }
    }
    if (bits > 0) {
      buffer.write(alphabet[(acc << (5 - bits)) & 0x1f]);
    }
    return buffer.toString();
  }

  /// 解码：忽略空格、连字符与大小写；若末位有非零填充位则抛 [FormatException]。
  static Uint8List decode(String input) {
    final cleaned = input.replaceAll(RegExp(r'[\s\-_]'), '').toUpperCase();
    final out = <int>[];
    var acc = 0;
    var bits = 0;
    for (var i = 0; i < cleaned.length; i++) {
      final ch = cleaned[i];
      final value = _valueOf(ch);
      if (value < 0) {
        throw FormatException('恢复码含非法字符: $ch');
      }
      acc = (acc << 5) | value;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        out.add((acc >> bits) & 0xff);
      }
    }
    if (bits > 0) {
      final padding = acc & ((1 << bits) - 1);
      if (padding != 0) {
        throw const FormatException('恢复码末尾校验位不为零（可能抄错）');
      }
    }
    return Uint8List.fromList(out);
  }

  /// 判断某字符是否属于字母表（不含别名）。
  static bool isCanonical(String ch) => alphabet.contains(ch);

  static int _valueOf(String ch) {
    const aliases = {'I': '1', 'L': '1', 'O': '0'};
    final normalized = aliases[ch] ?? ch;
    return alphabet.indexOf(normalized);
  }
}
