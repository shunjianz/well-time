import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/lock/app_lock.dart';
import '../../platform/privacy_gate.dart';
import '../theme.dart';
import 'pin_page.dart';

/// 启动门：启动、回前台、前台超时都要过 PIN。
///
/// 三处协同：
///  - [AppLock] 是纯 Dart 状态机（`lib/core/lock/app_lock.dart`），管封装与冷却；
///  - 本组件监听生命周期：`inactive` 立刻让原生盖遮罩（截图里不露内容），
///    `paused/hidden` 立即上锁并丢掉内存里的 `LDK`；
///  - 锁着时只渲染 [PinPage]，业务界面根本不进 widget 树，避免"闪一下"。
class AppLockGate extends StatefulWidget {
  const AppLockGate({super.key, required this.lock, required this.builder});

  final AppLock lock;

  /// 已解锁后的业务界面。
  final WidgetBuilder builder;

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  bool _ready = false;
  Timer? _idle;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  Future<void> _init() async {
    await widget.lock.init();
    if (!mounted) return;
    setState(() => _ready = true);
    // 前台超时检查：10 秒一次足够（最短的自动锁是 1 分钟）。
    _idle = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted) return;
      if (widget.lock.lockIfIdle()) setState(() {});
    });
  }

  @override
  void dispose() {
    _idle?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
        // 下拉通知中心、任务切换器都会走到这里：先盖遮罩，不急着锁定。
        unawaited(PrivacyMask.show());
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        // 真进后台：立刻上锁并把 LDK 从内存里丢掉。
        widget.lock.onAppPaused();
        unawaited(PrivacyMask.show());
        if (mounted) setState(() {});
      case AppLifecycleState.resumed:
        widget.lock.onAppResumed();
        unawaited(PrivacyMask.hide());
        if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      // 读封装是几毫秒的事；这里不给业务界面留任何一帧。
      return const Scaffold(backgroundColor: WtColors.paper, body: SizedBox());
    }
    final lock = widget.lock;
    if (!lock.isConfigured) {
      return PinPage(
        lock: lock,
        mode: PinPageMode.setup,
        onDone: () => setState(() {}),
      );
    }
    if (lock.isLocked) {
      return PinPage(
        lock: lock,
        mode: PinPageMode.unlock,
        onDone: () => setState(() {}),
      );
    }
    return widget.builder(context);
  }
}
