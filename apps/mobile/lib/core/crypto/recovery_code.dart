/// 恢复码（ARCHITECTURE §6.3.4）：32 字节熵的两种可抄写形式。
///
/// - 24 词 BIP39 中文词表（推荐，易抄写）；
/// - 52 字符 Crockford Base32（去掉易混字符，可手抄）。
///
/// 两种形式都直接编码同一份 32 字节熵，可以互转；熵本身只用于派生 KEK_rec，
/// 服务端从不接触（服务端只有被它包裹的 MK 信封）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'crockford_base32.dart';

class RecoveryCode {
  const RecoveryCode._();

  /// 熵长度：256 bit。
  static const int entropyBytes = 32;

  /// 词数：24 词（256 bit 熵 + 8 bit 校验）。
  static const int wordCount = 24;

  /// Base32 长度：256/5 向上取整 = 52 字符。
  static const int base32Length = 52;

  /// 每词的比特数。
  static const int _bitsPerWord = 11;

  /// 把 32 字节熵编码成 52 字符 Crockford Base32（无分隔符的规范形式）。
  static String encodeBase32(Uint8List entropy) {
    if (entropy.length != entropyBytes) {
      throw ArgumentError('恢复码熵必须是 $entropyBytes 字节');
    }
    return CrockfordBase32.encode(entropy);
  }

  /// 解析 52 字符 Base32；允许小写、空格与连字符。
  static Uint8List decodeBase32(String text) {
    final normalized = text.replaceAll(RegExp(r'[\s\-]'), '').toUpperCase();
    if (normalized.length != base32Length) {
      throw FormatException('恢复码应为 $base32Length 个字符，实际 ${normalized.length}');
    }
    final bytes = CrockfordBase32.decode(normalized);
    if (bytes.length != entropyBytes) {
      throw FormatException('恢复码解码后应为 $entropyBytes 字节，实际 ${bytes.length}');
    }
    return bytes;
  }

  /// 展示用分组：13 组、每组 4 字符，用连字符连接（便于逐段抄写核对）。
  ///
  /// 说明：架构只规定了 52 字符与 Crockford 字母表，分组方式属于展示细节，
  /// 解码侧对分隔符完全宽容，因此分组调整不改变兼容性。
  static String formatBase32ForDisplay(String canonical) {
    final groups = <String>[];
    for (var i = 0; i < canonical.length; i += 4) {
      groups.add(canonical.substring(i, i + 4 > canonical.length ? canonical.length : i + 4));
    }
    return groups.join('-');
  }

  /// 把 32 字节熵编码成 24 个 BIP39 中文词。
  static List<String> encodeWords(Uint8List entropy, List<String> wordlist) {
    if (entropy.length != entropyBytes) {
      throw ArgumentError('恢复码熵必须是 $entropyBytes 字节');
    }
    if (wordlist.length != 2048) {
      throw ArgumentError('BIP39 词表必须是 2048 个词，实际 ${wordlist.length}');
    }
    final bits = _bytesToBits(entropy);
    final checksumBits = _sha256Bits(entropy, 8);
    final all = bits + checksumBits;

    final words = <String>[];
    for (var i = 0; i < wordCount; i++) {
      final start = i * _bitsPerWord;
      final index = int.parse(all.substring(start, start + _bitsPerWord), radix: 2);
      words.add(wordlist[index]);
    }
    return words;
  }

  /// 从 24 个词还原 32 字节熵，并校验 BIP39 校验位（抄错即报错）。
  static Uint8List decodeWords(List<String> words, List<String> wordlist) {
    if (words.length != wordCount) {
      throw FormatException('恢复码应为 $wordCount 个词，实际 ${words.length}');
    }
    final index = <String, int>{};
    for (var i = 0; i < wordlist.length; i++) {
      index[wordlist[i]] = i;
    }

    final bits = StringBuffer();
    for (final word in words) {
      final trimmed = word.trim();
      final value = index[trimmed];
      if (value == null) {
        throw FormatException('恢复码含词表外的词: $trimmed');
      }
      bits.write(value.toRadixString(2).padLeft(_bitsPerWord, '0'));
    }

    final all = bits.toString();
    final entropyBits = all.substring(0, entropyBytes * 8);
    final checksumBits = all.substring(entropyBytes * 8);
    final entropy = _bitsToBytes(entropyBits);
    if (_sha256Bits(entropy, 8) != checksumBits) {
      throw const FormatException('恢复码校验位不匹配（可能抄错或顺序有误）');
    }
    return entropy;
  }

  /// 解析 assets 里的词表文件（每行一个词）。
  static List<String> parseWordlist(String raw) {
    final words = raw
        .split('\n')
        .map((w) => w.trim())
        .where((w) => w.isNotEmpty)
        .toList(growable: false);
    if (words.length != 2048) {
      throw FormatException('词表行数应为 2048，实际 ${words.length}');
    }
    return words;
  }

  static String _bytesToBits(Uint8List data) {
    final buffer = StringBuffer();
    for (final byte in data) {
      buffer.write(byte.toRadixString(2).padLeft(8, '0'));
    }
    return buffer.toString();
  }

  static Uint8List _bitsToBytes(String bits) {
    final out = Uint8List(bits.length ~/ 8);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(bits.substring(i * 8, i * 8 + 8), radix: 2);
    }
    return out;
  }

  /// 取 SHA-256 的前 n 个比特作为校验位。
  static String _sha256Bits(Uint8List entropy, int n) {
    final digest = sha256.convert(entropy).bytes;
    final bits = _bytesToBits(Uint8List.fromList(digest));
    return bits.substring(0, n);
  }
}

/// 便于调试：把词连成一行。
String joinWords(List<String> words) => words.join(' ');

/// 便于调试：按空格切词（容忍连续空格与换行）。
List<String> splitWords(String text) =>
    text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList(growable: false);

/// 把任意字节转成小写十六进制（仅用于日志与测试，不用于密文）。
String hexOf(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 由 UTF-8 文本构造字节（测试用）。
Uint8List utf8Bytes(String text) => Uint8List.fromList(utf8.encode(text));
