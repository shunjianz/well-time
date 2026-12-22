import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:weiweishiguang/core/albums/password.dart';
import 'package:weiweishiguang/core/lock/app_lock.dart';

/// 隐私门（Phase 1-4）：应用锁 + 相册访问口令。
///
/// 这里跑的是**真 libsodium**：Argon2id 派生、XChaCha20-Poly1305 封装都走真实实现，
/// 因此"错 PIN / 错口令解不开"是密码学结论，不依赖假桩。
void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await _initSodium();
  });

  group('应用锁：6 位 PIN + 本地密钥', () {
    test('设置 PIN 后拿到 LDK；重启后回到锁定态', () async {
      final store = MemoryAppLockStore();
      final guard = InsecureMemoryGuard();
      final lock = AppLock(sodium: sodium, guard: guard, store: store);

      await lock.init();
      expect(lock.isConfigured, isFalse);
      expect(lock.isLocked, isTrue);

      final ldk = await lock.setupPin('135790');
      expect(ldk.length, 32);
      expect(lock.isConfigured, isTrue);
      expect(lock.isLocked, isFalse);
      expect(lock.localKey, isNotNull);

      // 模拟冷启动：新实例读同一份封装，必须重新输 PIN。
      final restarted = AppLock(sodium: sodium, guard: guard, store: store);
      await restarted.init();
      expect(restarted.isConfigured, isTrue);
      expect(restarted.isLocked, isTrue);
      expect(restarted.localKey, isNull);

      final reopened = await restarted.unlockWithPin('135790');
      expect(reopened, ldk, reason: '同一条封装解出来的必须是同一把 LDK');
    });

    test('错 PIN 递增冷却；冷却期内正确 PIN 也不放行', () async {
      var now = DateTime.utc(2026, 12, 22, 10);
      final store = MemoryAppLockStore();
      final guard = InsecureMemoryGuard();
      final lock = AppLock(
        sodium: sodium,
        guard: guard,
        store: store,
        clock: () => now,
      );
      await lock.init();
      await lock.setupPin('135790');
      lock.lock();

      // 前两次错：不罚（cooldown 为 0），只报 PIN 不对。
      for (var i = 1; i <= 2; i++) {
        await expectLater(
          lock.unlockWithPin('000000'),
          throwsA(isA<AppLockException>()),
        );
        expect(lock.cooldown, Duration.zero, reason: '第 $i 次错不该进冷却');
        expect(lock.isLocked, isTrue);
      }

      // 第三次错：进 15 秒冷却。
      await expectLater(
        lock.unlockWithPin('000000'),
        throwsA(isA<AppLockException>()),
      );
      expect(lock.cooldown, const Duration(seconds: 15));

      // 冷却期内即使 PIN 正确也拒绝，且剩余时间会随钟表走。
      await expectLater(
        lock.unlockWithPin('135790'),
        throwsA(
          isA<AppLockException>().having(
            (e) => e.remaining,
            'remaining',
            isNotNull,
          ),
        ),
      );
      now = now.add(const Duration(seconds: 10));
      expect(lock.cooldown, const Duration(seconds: 5));
      now = now.add(const Duration(seconds: 6));
      expect(lock.cooldown, Duration.zero);

      final ldk = await lock.unlockWithPin('135790');
      expect(ldk.length, 32);
      expect(lock.isLocked, isFalse);
      // 成功一次后计数清零，不会因为历史失败继续叠加。
      expect(lock.cooldown, Duration.zero);
    });

    test('回前台必须重新解锁；前台超时会自动锁', () async {
      var now = DateTime.utc(2026, 12, 22, 10);
      final lock = AppLock(
        sodium: sodium,
        guard: InsecureMemoryGuard(),
        store: MemoryAppLockStore(),
        clock: () => now,
        autoLockAfter: const Duration(minutes: 1),
      );
      await lock.init();
      await lock.setupPin('135790');
      expect(lock.isLocked, isFalse);

      // 切后台：立刻锁，LDK 从内存里丢掉。
      lock.onAppPaused();
      expect(lock.isLocked, isTrue);
      expect(lock.localKey, isNull);
      // 回前台不会自动放行。
      lock.onAppResumed();
      expect(lock.isLocked, isTrue);

      await lock.unlockWithPin('135790');
      expect(lock.isLocked, isFalse);

      // 前台闲置 59 秒不锁，61 秒锁。
      now = now.add(const Duration(seconds: 59));
      expect(lock.lockIfIdle(), isFalse);
      now = now.add(const Duration(seconds: 2));
      expect(lock.shouldAutoLock(), isTrue);
      expect(lock.lockIfIdle(), isTrue);
      expect(lock.localKey, isNull);

      // 有操作就重新计时。
      await lock.unlockWithPin('135790');
      now = now.add(const Duration(seconds: 50));
      lock.markActivity();
      now = now.add(const Duration(seconds: 50));
      expect(lock.shouldAutoLock(), isFalse);
    });

    test('改 PIN：旧 PIN 立即失效，LDK 不变', () async {
      final guard = InsecureMemoryGuard();
      final store = MemoryAppLockStore();
      final lock = AppLock(sodium: sodium, guard: guard, store: store);
      await lock.init();
      final ldk = await lock.setupPin('135790');

      await lock.changePin('135790', '246810');
      lock.lock();
      await expectLater(
        lock.unlockWithPin('135790'),
        throwsA(isA<AppLockException>()),
      );
      final again = await lock.unlockWithPin('246810');
      expect(again, ldk, reason: '改 PIN 只换外层封装，不动 LDK');
    });

    test('设备密码重置：只清本地封装，不碰云端', () async {
      final guard = InsecureMemoryGuard();
      final store = MemoryAppLockStore();
      final lock = AppLock(sodium: sodium, guard: guard, store: store);
      await lock.init();
      await lock.setupPin('135790');
      expect(await store.read(AppLock.anonymousUserId), isNotNull);

      await lock.reset();
      expect(lock.isConfigured, isFalse);
      expect(lock.isLocked, isTrue);
      expect(lock.localKey, isNull);
      expect(
        await store.read(AppLock.anonymousUserId),
        isNull,
        reason: '本地封装必须被清掉',
      );
      // 重置后 PIN 无法再解开（封装与硬件句柄都没了）。
      await expectLater(
        lock.unlockWithPin('135790'),
        throwsA(isA<AppLockException>()),
      );
    });

    test('换账号：槽位隔离，AAD 绑 userId', () async {
      final guard = InsecureMemoryGuard();
      final store = MemoryAppLockStore();
      final lock = AppLock(
        sodium: sodium,
        guard: guard,
        store: store,
        userId: 'user-aaaa',
      );
      await lock.init();
      final ldk = await lock.setupPin('135790');

      // 换账号：槽位隔离，读不到上一个人的锁。
      await lock.bindUser('user-bbbb');
      expect(lock.isConfigured, isFalse, reason: '换账号不能复用上一个人的锁');
      expect(lock.isLocked, isTrue);
      expect(lock.localKey, isNull);

      // 切回原账号：封装还在，同一 PIN 解回同一把 LDK。
      await lock.bindUser('user-aaaa');
      expect(lock.isConfigured, isTrue);
      expect(lock.isLocked, isTrue);
      expect(await lock.unlockWithPin('135790'), ldk);
    });

    test('封装被拷到别的账号槽位：既不认也解不开', () async {
      final guard = InsecureMemoryGuard();
      final store = MemoryAppLockStore();
      final mine = AppLock(
        sodium: sodium,
        guard: guard,
        store: store,
        userId: 'user-aaaa',
      );
      await mine.init();
      await mine.setupPin('135790');

      // 模拟"把 A 的封装拷进 B 的槽位"（越权拿到本机文件的情形）。
      final raw = await store.read('user-aaaa');
      expect(raw, isNotNull);
      await store.write('user-bbbb', raw!);

      final other = AppLock(
        sodium: sodium,
        guard: guard,
        store: store,
        userId: 'user-bbbb',
      );
      await other.init();
      expect(
        other.isConfigured,
        isFalse,
        reason: '封装里的 userId 与槽位对不上，只能当没设置过',
      );
      // 即便硬塞进去，AAD 里绑的 userId 也让它解不开。
      await expectLater(
        other.unlockWithPin('135790'),
        throwsA(isA<AppLockException>()),
      );
    });

    test('PIN 必须是 6 位数字', () async {
      final lock = AppLock(
        sodium: sodium,
        guard: InsecureMemoryGuard(),
        store: MemoryAppLockStore(),
      );
      await lock.init();
      await expectLater(
        lock.setupPin('13579'),
        throwsA(isA<AppLockException>()),
      );
      await expectLater(
        lock.setupPin('13579a'),
        throwsA(isA<AppLockException>()),
      );
      expect(isValidPin('135790'), isTrue);
      expect(isValidPin('13579'), isFalse);
    });
  });

  group('相册访问口令', () {
    const albumId = 'ALBUM00000000001';
    const password = 'weiwei-time';
    const kdf = AlbumPasswordKdf();

    test('强度校验：太短或纯数字都不行', () {
      expect(validateAlbumPassword('123456'), isNotNull);
      expect(validateAlbumPassword('abc12'), isNotNull);
      expect(validateAlbumPassword('weiwei-time'), isNull);
    });

    test('KDF 参数随信封存，且在服务端硬区间内（低端机不 OOM）', () {
      final crypto = AlbumPasswordCrypto(sodium: sodium);
      final ak = sodium.randombytes.buf(32);
      final payload = crypto.buildPayload(
        albumId: albumId,
        epoch: 1,
        password: password,
        ak: ak,
        kdf: kdf,
      );
      expect(payload.kdfAlg, 'argon2id13-1');
      expect(payload.kdfMem, 32768);
      expect(payload.kdfOps, 3);
      expect(payload.kdfPar, 1);
      // 服务端 8–64 MiB 的硬区间。
      expect(payload.kdfMem, inInclusiveRange(8192, 65536));
      expect(payload.wrappedAk, isNotEmpty);
      expect(payload.verifier, isNotEmpty);
    });

    test('同口令算出同一 verifier 并能解回 AK；错口令两者都不对', () {
      final crypto = AlbumPasswordCrypto(sodium: sodium);
      final ak = sodium.randombytes.buf(32);
      final payload = crypto.buildPayload(
        albumId: albumId,
        epoch: 1,
        password: password,
        ak: ak,
        kdf: kdf,
      );
      final info = AlbumPasswordInfo(
        enabled: true,
        keyEpoch: 1,
        kdfAlg: payload.kdfAlg,
        kdfSalt: payload.kdfSalt,
        kdfMem: payload.kdfMem,
        kdfOps: payload.kdfOps,
        kdfPar: payload.kdfPar,
        alg: payload.alg,
        envelopes: <AlbumPasswordEnvelope>[
          AlbumPasswordEnvelope(epoch: 1, wrappedAk: payload.wrappedAk),
        ],
      );

      final right = crypto.deriveForUnlock(
        albumId: albumId,
        password: password,
        info: info,
      );
      expect(right.verifier, payload.verifier);
      expect(right.ak, isNotNull);
      expect(right.ak, ak);

      final wrong = crypto.deriveForUnlock(
        albumId: albumId,
        password: 'not-the-password',
        info: info,
      );
      expect(wrong.verifier, isNot(payload.verifier));
      expect(wrong.ak, isNull, reason: 'AEAD 认证失败即口令错，界面据此提示重试');
    });

    test('信封绑定 albumId 与 epoch：跨相册 / 跨 epoch 都解不开', () {
      final crypto = AlbumPasswordCrypto(sodium: sodium);
      final ak = sodium.randombytes.buf(32);
      final payload = crypto.buildPayload(
        albumId: albumId,
        epoch: 2,
        password: password,
        ak: ak,
        kdf: kdf,
      );
      final otherAlbum = AlbumPasswordInfo(
        enabled: true,
        keyEpoch: 2,
        kdfAlg: payload.kdfAlg,
        kdfSalt: payload.kdfSalt,
        kdfMem: payload.kdfMem,
        kdfOps: payload.kdfOps,
        kdfPar: payload.kdfPar,
        alg: payload.alg,
        envelopes: <AlbumPasswordEnvelope>[
          AlbumPasswordEnvelope(epoch: 2, wrappedAk: payload.wrappedAk),
        ],
      );
      final borrowed = crypto.deriveForUnlock(
        albumId: 'ALBUM00000000002',
        password: password,
        info: otherAlbum,
      );
      expect(borrowed.ak, isNull);

      final wrongEpoch = crypto.deriveForUnlock(
        albumId: albumId,
        password: password,
        info: AlbumPasswordInfo(
          enabled: true,
          keyEpoch: 3,
          kdfAlg: payload.kdfAlg,
          kdfSalt: payload.kdfSalt,
          kdfMem: payload.kdfMem,
          kdfOps: payload.kdfOps,
          kdfPar: payload.kdfPar,
          alg: payload.alg,
          envelopes: <AlbumPasswordEnvelope>[
            AlbumPasswordEnvelope(epoch: 2, wrappedAk: payload.wrappedAk),
          ],
        ),
      );
      expect(wrongEpoch.ak, isNull, reason: '当前 epoch 没有信封时不能拿旧信封凑合');
    });
  });
}

Future<SodiumSumo> _initSodium() {
  final override = Platform.environment['WT_LIBSODIUM'];
  final name = override == null || override.isEmpty ? 'libsodium.so' : override;
  return SodiumSumoInit.init(() => DynamicLibrary.open(name));
}
