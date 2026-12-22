/// 原生隐私层的 Flutter 侧适配（§8.13.5、§8.16.2 P1-4）。
///
/// 三件事必须落在原生，Flutter 层做不了也做不对：
///  1. **硬件密钥**：Secure Enclave（iOS）/ Android Keystore（StrongBox 优先）里的
///     不可导出私钥。这里只是把"封 / 解 / 删"三个动作转发过去，PEM 与句柄都留在原生。
///  2. **封装存储**：Keychain / EncryptedSharedPreferences（绑 `WhenUnlockedThisDeviceOnly`），
///     不用 `SharedPreferences`，避免被备份带走。
///  3. **后台遮罩**：切后台的一瞬间由原生 `UIWindow` 盖住，避免任务切换器截图里露出照片。
///     遮罩必须在 Flutter 绘制之前生效，所以只能走原生窗口。
///
/// 通道名与协议（原生侧按此实现）：
///  - `hardwareKeyAvailable` → `bool`
///  - `hardwareSeal` (base64 明文) → `String` 句柄
///  - `hardwareUnseal` (句柄) → `String` base64 明文
///  - `hardwareRemove` (句柄) → `void`
///  - `appLockRead` → `String?`
///  - `appLockWrite` (String) → `void`
///  - `appLockClear` → `void`
///  - `showMask` / `hideMask` → `void`
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../core/lock/app_lock.dart';

/// 与原生隐私通道通信的统一入口。
class PrivacyChannel {
  const PrivacyChannel();

  static const MethodChannel channel = MethodChannel('well_time/privacy_gate');

  Future<T?> invoke<T>(String method, [Object? arguments]) async {
    try {
      return await channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      // 桌面 / 单测环境没有原生实现：当作"能力不可用"，由调用方降级。
      return null;
    } on PlatformException {
      return null;
    }
  }
}

/// 硬件密钥：Secure Enclave / Keystore（StrongBox 优先）。
class NativeHardwareKeyGuard implements HardwareKeyGuard {
  const NativeHardwareKeyGuard({this.channel = const PrivacyChannel()});

  final PrivacyChannel channel;

  @override
  Future<bool> isAvailable() async =>
      await channel.invoke<bool>('hardwareKeyAvailable') ?? false;

  @override
  Future<String> seal(Uint8List plain) async {
    final handle = await channel.invoke<String>(
      'hardwareSeal',
      base64Encode(plain),
    );
    if (handle == null || handle.isEmpty) {
      throw StateError('这台设备暂时拿不到硬件密钥');
    }
    return handle;
  }

  @override
  Future<Uint8List> unseal(String handle) async {
    final raw = await channel.invoke<String>('hardwareUnseal', handle);
    if (raw == null || raw.isEmpty) {
      throw StateError('硬件句柄已失效（换机或重装后必须重置应用锁）');
    }
    return base64Decode(raw);
  }

  @override
  Future<void> remove(String handle) async {
    await channel.invoke<void>('hardwareRemove', handle);
  }
}

/// 封装存储：Keychain / EncryptedSharedPreferences。
class NativeAppLockStore implements AppLockStore {
  const NativeAppLockStore({this.channel = const PrivacyChannel()});

  final PrivacyChannel channel;

  @override
  Future<String?> read() => channel.invoke<String>('appLockRead');

  @override
  Future<void> write(String value) async {
    await channel.invoke<void>('appLockWrite', value);
  }

  @override
  Future<void> clear() async {
    await channel.invoke<void>('appLockClear');
  }
}

/// 后台遮罩：切后台立刻由原生窗口盖住整个 App。
class PrivacyMask {
  const PrivacyMask._();

  static Future<void> show() => const PrivacyChannel().invoke<void>('showMask');

  static Future<void> hide() => const PrivacyChannel().invoke<void>('hideMask');
}
