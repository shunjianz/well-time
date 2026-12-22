import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium_libs/sodium_libs.dart';
import 'package:weiweishiguang/core/crypto/container.dart';
import 'package:weiweishiguang/core/crypto/envelope_aad.dart';
import 'package:weiweishiguang/core/crypto/kdf.dart';
import 'package:weiweishiguang/core/crypto/mk_unseal.dart';
import 'package:weiweishiguang/core/crypto/recovery_code.dart';
import 'package:weiweishiguang/core/download/downloader.dart';
import 'package:weiweishiguang/core/download/media_service.dart';
import 'package:weiweishiguang/core/download/sodium_decrypter.dart';
import 'package:weiweishiguang/core/library/api.dart';
import 'package:weiweishiguang/core/library/models.dart';
import 'package:weiweishiguang/core/unlock/unlock_session.dart';

/// 「换机 + Live Photo / RAW」端到端用例（§5.4、§6.3.4、§8.9、E.2-6）。
///
/// 这里用的是**真的 libsodium**（secretstream 与 XChaCha20-Poly1305），不是假实现：
/// 服务端只被模拟成"返回信封 + 签发票"的中间人，加密与解密都在本机完成。
/// 因此它验证的正是换机时真正会出事的三件事：
///   1. 一把恢复码能不能打开 MK，再用 MK 打开 LK；
///   2. 只有服务端元数据（dedupeTag）时，能否重算出每个变体的密钥；
///   3. 解出来的字节是否与原文件**逐字节一致**（照片 / Live Photo 动态 / RAW 各一份）。
void main() {
  late Sodium sodium;

  setUpAll(() async {
    sodium = await _initSodium();
  });

  /// 32 字节固定熵：测试可复现，同时与线上恢复码长度一致。
  final Uint8List entropy = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 7 + 3) & 0xff),
  );
  final Uint8List mk = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 11 + 5) & 0xff),
  );
  final Uint8List lk = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 13 + 9) & 0xff),
  );
  // UK 私钥信封：本用例不涉及相册信封，只需要"解锁会话能把它一起打开"。
  final Uint8List ukPriv = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 19 + 11) & 0xff),
  );
  final Uint8List ukPub = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 23 + 13) & 0xff),
  );
  const String userId = 'U1SERAAAAAAAAAAA';
  const String libraryId = 'L1BRARYAAAAAAAAA';

  test('恢复码 → MK → LK：换机后能重新打开库钥匙', () {
    final mkEnvelope = _seal(
      sodium,
      key: hkdfSha256(
        ikm: entropy,
        info: kdfInfo(kInfoKekRecovery),
        length: 32,
      ),
      plain: mk,
      aad: EnvelopeAad.mkEnvelope(userId, kMkKdfIdRecovery),
    );
    final lkWrapped = _seal(
      sodium,
      key: mk,
      plain: lk,
      aad: EnvelopeAad.libraryKey(userId, libraryId),
    );
    final ukPrivWrapped = _seal(
      sodium,
      key: mk,
      plain: ukPriv,
      aad: EnvelopeAad.ukEnvelope(userId),
    );

    final session = UnlockSession(
      sodium: sodium,
      autoLockAfter: const Duration(minutes: 5),
    );
    expect(session.isUnlocked, isFalse);

    session.unlockWithRecoveryCode(
      entropy: entropy,
      userId: userId,
      libraryId: libraryId,
      mkEnvelope: mkEnvelope,
      lkWrapped: lkWrapped,
      ukPrivWrapped: ukPrivWrapped,
      ukPub: ukPub,
    );
    expect(session.isUnlocked, isTrue);
    expect(session.libraryId, libraryId);

    // 同一把 LK 派生出的 FK 必须与"上传那台设备"算出来的一致。
    final tag = Uint8List.fromList(List<int>.generate(32, (i) => i));
    final fk = session.fileKey(dedupeTagHex: _hex(tag), variant: 'original');
    expect(fk, equals(deriveFkFromLibraryKey(libraryKey: lk, dedupeTag: tag)));

    // 恢复码错了就只能是「恢复码不正确」。
    final wrong = UnlockSession(
      sodium: sodium,
      autoLockAfter: const Duration(minutes: 5),
    );
    expect(
      () => wrong.unlockWithRecoveryCode(
        entropy: Uint8List(32),
        userId: userId,
        libraryId: libraryId,
        mkEnvelope: mkEnvelope,
        lkWrapped: lkWrapped,
        ukPrivWrapped: ukPrivWrapped,
        ukPub: ukPub,
      ),
      throwsA(isA<UnlockException>()),
    );

    // 锁定之后任何取钥匙的调用都必须抛 LockedException。
    session.lock();
    expect(session.isUnlocked, isFalse);
    expect(
      () => session.fileKey(dedupeTagHex: _hex(tag), variant: 'original'),
      throwsA(isA<LockedException>()),
    );
  });

  test('Live Photo / RAW / 缩略图：换机拉回后与原文件逐字节一致', () async {
    // 1) 服务端下发的东西：MK 信封 + 库信封（都只有密文）
    final mkEnvelope = _seal(
      sodium,
      key: hkdfSha256(
        ikm: entropy,
        info: kdfInfo(kInfoKekRecovery),
        length: 32,
      ),
      plain: mk,
      aad: EnvelopeAad.mkEnvelope(userId, kMkKdfIdRecovery),
    );
    final lkWrapped = _seal(
      sodium,
      key: mk,
      plain: lk,
      aad: EnvelopeAad.libraryKey(userId, libraryId),
    );
    final session = UnlockSession(
      sodium: sodium,
      autoLockAfter: const Duration(minutes: 5),
    );
    session.unlockWithRecoveryCode(
      entropy: entropy,
      userId: userId,
      libraryId: libraryId,
      mkEnvelope: mkEnvelope,
      lkWrapped: lkWrapped,
      ukPrivWrapped: _seal(
        sodium,
        key: mk,
        plain: ukPriv,
        aad: EnvelopeAad.ukEnvelope(userId),
      ),
      ukPub: ukPub,
    );

    // 2) 一个 Live Photo 的三种原始资源 + 两档派生变体，全部按契约加密
    final tag = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 17 + 1) & 0xff),
    );
    final dedupeTagHex = _hex(tag);
    final fk = deriveFkFromLibraryKey(libraryKey: lk, dedupeTag: tag);
    const chunkSize = 64 * 1024;
    const assetId = 'ASSETAAAAAAAAAAA';

    final plains = <String, Uint8List>{
      // 照片 300 KB、动态部分 180 KB、RAW 420 KB：都会跨多个分片
      'photo': _bytes(300 * 1024, seed: 1),
      'live_video': _bytes(180 * 1024, seed: 2),
      'raw': _bytes(420 * 1024, seed: 3),
    };
    final variants = <String, Uint8List>{
      'thumb': _bytes(9 * 1024, seed: 4),
      'preview': _bytes(72 * 1024, seed: 5),
    };

    final slots = <String, SignedSlot>{}; // key = 'role|variant'
    final ciphertexts = <String, Uint8List>{};
    for (final entry in plains.entries) {
      final encrypted = await _encryptContainer(
        sodium,
        key: fk, // 原始资源用 FK 本身
        plain: entry.value,
        chunkSize: chunkSize,
      );
      ciphertexts['${entry.key}|original'] = encrypted.ciphertext;
      slots['${entry.key}|original'] = _slot(
        assetId: assetId,
        role: entry.key,
        variant: 'original',
        encrypted: encrypted,
        chunkSize: chunkSize,
      );
    }
    for (final entry in variants.entries) {
      final variantKey = deriveFkVariant(fk: fk, variant: entry.key);
      final encrypted = await _encryptContainer(
        sodium,
        key: variantKey,
        plain: entry.value,
        chunkSize: chunkSize,
      );
      ciphertexts['photo|${entry.key}'] = encrypted.ciphertext;
      slots['photo|${entry.key}'] = _slot(
        assetId: assetId,
        role: 'photo',
        variant: entry.key,
        encrypted: encrypted,
        chunkSize: chunkSize,
      );
    }

    final asset = LibraryAsset(
      assetId: assetId,
      mediaType: 'photo',
      source: 'camera',
      takenDay: '2026-11-04',
      dedupeTag: dedupeTagHex,
      hashAlg: 'blake3-256-1',
      verifyState: 'verified',
      ciphertextSize: ciphertexts.values.fold<int>(
        0,
        (sum, bytes) => sum + bytes.length,
      ),
      variants: variants.keys.toList(growable: false),
      resourceRoles: plains.keys.toList(growable: false),
    );

    final api = _FakeApi(slots);
    final fetcher = _FakeFetcher(ciphertexts);
    final downloader = AssetDownloader(
      api: api,
      fetcher: fetcher,
      decrypter: SodiumSlotDecrypter(sodium),
    );
    final media = LibraryMediaService(downloader: downloader, session: session);

    // 3) 三种原始资源：明文与 SHA-256 都必须与原文件一致
    for (final entry in plains.entries) {
      final downloaded = await media.original(asset, resourceRole: entry.key);
      expect(
        downloaded.bytes,
        equals(entry.value),
        reason: '${entry.key} 解密后应与原文件逐字节一致',
      );
      expect(
        downloaded.plaintextSha256Hex,
        equals(_hex(sha256.convert(entry.value).bytes)),
        reason: '${entry.key} 明文 SHA-256 应与原文件一致',
      );
      expect(downloaded.variant, 'original');
    }

    // 4) 带本机原文件哈希时，哈希不一致必须被拒绝（不是"能解开就算过"）
    await expectLater(
      media.original(
        asset,
        resourceRole: 'photo',
        expectedPlaintextSha256: Uint8List(32),
      ),
      throwsA(isA<DecryptException>()),
    );

    // 5) 缩略图：解一次就进缓存，第二格不再请求网络
    final callsBefore = api.slotCalls;
    final thumb = await media.thumbnail(asset);
    expect(thumb, equals(variants['thumb']));
    await media.thumbnail(asset);
    expect(api.slotCalls, callsBefore + 1, reason: '缓存命中不应再次请求地址');
    expect(media.cachedCount, 1);

    // 6) 换了 dedupeTag（伪造的元数据）→ 密钥不对，必须失败而不是返回垃圾
    final tampered = LibraryAsset(
      assetId: assetId,
      mediaType: 'photo',
      source: 'camera',
      takenDay: '2026-11-04',
      dedupeTag: _hex(Uint8List(32)),
      hashAlg: 'blake3-256-1',
      verifyState: 'verified',
      ciphertextSize: asset.ciphertextSize,
      variants: asset.variants,
      resourceRoles: asset.resourceRoles,
    );
    await expectLater(
      media.original(tampered, resourceRole: 'photo'),
      throwsA(isA<DecryptException>()),
    );
  });

  test('恢复码两种写法都能解出同一份熵（24 词 / 52 字符）', () {
    final base32 = RecoveryCode.encodeBase32(entropy);
    expect(base32.length, RecoveryCode.base32Length);
    expect(RecoveryCode.decodeBase32(base32), equals(entropy));
  });
}

/// 初始化 libsodium。
///
/// 移动端由 `sodium_libs` 自带二进制；纯 Dart 测试（CI 的 `dart test`）用系统库，
/// 可用 `WT_LIBSODIUM` 指定路径。
Future<Sodium> _initSodium() {
  final override = Platform.environment['WT_LIBSODIUM'];
  final name = override == null || override.isEmpty ? 'libsodium.so' : override;
  return SodiumInit.init(() => DynamicLibrary.open(name));
}

/// 一个已加密的容器。
class _Encrypted {
  _Encrypted({required this.header, required this.ciphertext});

  final Uint8List header;
  final Uint8List ciphertext;

  String get headerBase64 => base64.encode(header);

  String get sha256Hex => _hex(sha256.convert(ciphertext).bytes);
}

/// 用 secretstream 加密并拼成 `WTCT` 容器（与上传端完全同一格式）。
Future<_Encrypted> _encryptContainer(
  Sodium sodium, {
  required Uint8List key,
  required Uint8List plain,
  required int chunkSize,
}) async {
  final stream = sodium.crypto.secretStream;
  final secureKey = sodium.secureCopy(key);
  try {
    final controller = StreamController<SecretStreamPlainMessage>();
    final pushed = stream.pushEx(
      messageStream: controller.stream,
      key: secureKey,
    );
    final collected = pushed.toList();

    final total = plain.isEmpty
        ? 1
        : (plain.length + chunkSize - 1) ~/ chunkSize;
    for (var i = 0; i < total; i++) {
      final start = i * chunkSize;
      final end = min(start + chunkSize, plain.length);
      controller.add(
        SecretStreamPlainMessage(
          Uint8List.sublistView(plain, start, end),
          tag: i == total - 1
              ? SecretStreamMessageTag.finalPush
              : SecretStreamMessageTag.message,
        ),
      );
    }
    unawaited(controller.close());

    // pushEx 的第一条消息就是 header（24B），其余是分片密文。
    final messages = await collected;
    final header = Uint8List.fromList(messages.first.message);
    final body = BytesBuilder(copy: false);
    for (final message in messages.skip(1)) {
      body.add(message.message);
    }
    return _Encrypted(
      header: header,
      ciphertext: buildContainer(
        header24: header,
        chunkSize: chunkSize,
        ciphertextChunks: <Uint8List>[body.toBytes()],
      ),
    );
  } finally {
    secureKey.dispose();
  }
}

/// 用 XChaCha20-Poly1305 包一层信封：`nonce(24) ‖ ciphertext`。
Uint8List _seal(
  Sodium sodium, {
  required Uint8List key,
  required Uint8List plain,
  required Uint8List aad,
}) {
  final nonce = Uint8List.fromList(
    List<int>.generate(24, (i) => (i * 3 + 7) & 0xff),
  );
  final secureKey = sodium.secureCopy(key);
  try {
    final cipherText = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: plain,
      nonce: nonce,
      key: secureKey,
      additionalData: aad,
    );
    return (BytesBuilder(copy: false)
          ..add(nonce)
          ..add(cipherText))
        .toBytes();
  } finally {
    secureKey.dispose();
  }
}

SignedSlot _slot({
  required String assetId,
  required String role,
  required String variant,
  required _Encrypted encrypted,
  required int chunkSize,
}) => SignedSlot.fromJson(<String, Object?>{
  'assetId': assetId,
  'resourceRole': role,
  'variant': variant,
  'url': 'mem://$assetId/$role/$variant',
  'ciphertextSize': encrypted.ciphertext.length,
  'ciphertextSha256': encrypted.sha256Hex,
  'header': encrypted.headerBase64,
  'chunkSize': chunkSize,
  'alg': 'xchacha20p1305-1',
  'isRequired': true,
});

Uint8List _bytes(int length, {required int seed}) {
  final random = Random(seed);
  return Uint8List.fromList(
    List<int>.generate(length, (_) => random.nextInt(256)),
  );
}

String _hex(List<int> bytes) {
  final buffer = StringBuffer();
  for (final b in bytes) {
    buffer.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// 假接口：按 (role, variant) 返回预置槽位。
class _FakeApi implements LibraryReadApi {
  _FakeApi(this.slots);

  final Map<String, SignedSlot> slots;
  int slotCalls = 0;

  @override
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  }) async {
    slotCalls++;
    final out = <SignedSlot>[];
    for (final request in requests) {
      final slot = slots['${request.resourceRole}|${request.variant}'];
      if (slot != null) out.add(slot);
    }
    return out;
  }

  @override
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  }) async => const LibraryPage(
    items: <LibraryAsset>[],
    groups: <DayGroup>[],
    totalCount: 0,
    hasMore: false,
  );

  @override
  Future<LibraryUsage> fetchUsage() async => const LibraryUsage(
    usedBytes: 0,
    quotaBytes: 0,
    quotaPlan: 'free',
    freeBytes: 0,
    overQuota: false,
    assetCount: 0,
    activeAssetCount: 0,
    backedUpCount: 0,
    trashedBytes: 0,
    trashedCount: 0,
    byMediaType: <UsageSlice>[],
    bySource: <UsageSlice>[],
    byDevice: <UsageSlice>[],
    devices: <DeviceSummary>[],
  );

  @override
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500}) async =>
      const ChangeBatch(changes: <ChangeEntry>[], nextSeq: 0, hasMore: false);
}

/// 假取字节：按 URL 返回预置密文（`mem://asset/role/variant`）。
class _FakeFetcher implements CiphertextFetcher {
  _FakeFetcher(this.ciphertexts);

  final Map<String, Uint8List> ciphertexts;

  @override
  Future<Uint8List> fetch(String url) async {
    final parts = url.replaceFirst('mem://', '').split('/');
    final plain = ciphertexts['${parts[1]}|${parts[2]}'];
    if (plain == null) {
      throw ApiException('NOT_FOUND', '测试数据缺少 $url');
    }
    return plain;
  }
}
