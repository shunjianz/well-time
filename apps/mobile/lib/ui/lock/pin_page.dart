import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/lock/app_lock.dart';
import '../theme.dart';

/// PIN 页的三种用途。
enum PinPageMode {
  /// 启动 / 回前台：解开应用锁。
  unlock,

  /// 首次设置（要输两次）。
  setup,

  /// 修改（先验证旧 PIN，再输两次新的）。
  change,
}

/// 应用锁的输入页（启动门与"回前台"都用它）。
///
/// 只有 6 个点 + 数字键盘：不给粘贴、不给自动填充，避免 PIN 从剪贴板漏出去。
/// 连续错误由 [AppLock] 记在封装里（跨重启有效），这里只负责显示冷却倒计时。
class PinPage extends StatefulWidget {
  const PinPage({
    super.key,
    required this.lock,
    this.mode = PinPageMode.unlock,
    this.changeFrom,
    this.onDone,
  });

  final AppLock lock;
  final PinPageMode mode;

  /// `mode == change` 时用来验证旧 PIN。
  final String? changeFrom;

  /// 成功后的回调（设置完成或解锁成功）。
  final VoidCallback? onDone;

  @override
  State<PinPage> createState() => _PinPageState();
}

class _PinPageState extends State<PinPage> {
  late PinPageMode _mode = widget.mode;
  String _pin = '';
  String? _firstPin;
  String? _error;
  bool _busy = false;
  Duration _cooldown = Duration.zero;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _cooldown = widget.lock.cooldown;
    // 冷却按秒刷新显示；页面在锁屏时一直存在，一天也就几万次空转，可忽略。
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      final left = widget.lock.cooldown;
      if (left != _cooldown && mounted) setState(() => _cooldown = left);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  bool get _enteringNewPin => _mode != PinPageMode.unlock && _firstPin == null;

  bool get _needsConfirm => _mode != PinPageMode.unlock && _firstPin != null;

  String get _title {
    if (_mode == PinPageMode.setup) {
      return _enteringNewPin ? '设置应用锁' : '再输一次';
    }
    if (_mode == PinPageMode.change) {
      return _enteringNewPin ? '设置新的 PIN' : '再输一次';
    }
    return '输入 PIN';
  }

  String get _subtitle {
    if (_mode == PinPageMode.unlock) {
      return '6 位数字，只在这台设备上校验；错了不删任何照片。';
    }
    if (_needsConfirm) return '两次输入要一致，避免手滑。';
    return '6 位数字。忘了可以用设备密码重置，云端照片一张不少。';
  }

  void _tap(String digit) {
    if (_busy || _pin.length >= kPinLength) return;
    setState(() {
      _error = null;
      _pin += digit;
    });
    if (_pin.length == kPinLength) _submit();
  }

  void _backspace() {
    if (_busy || _pin.isEmpty) return;
    setState(() {
      _error = null;
      _pin = _pin.substring(0, _pin.length - 1);
    });
  }

  Future<void> _submit() async {
    if (_busy || _pin.length != kPinLength) return;
    if (_cooldown > Duration.zero) {
      setState(() {
        _pin = '';
        _error = '试错次数过多，请 ${_cooldown.inSeconds} 秒后再试';
      });
      return;
    }
    final pin = _pin;

    // 首次输入：记下来，等第二次确认。
    if (_mode != PinPageMode.unlock && _firstPin == null) {
      setState(() {
        _firstPin = pin;
        _pin = '';
        _error = null;
      });
      return;
    }
    if (_mode != PinPageMode.unlock && _firstPin != pin) {
      setState(() {
        _firstPin = null;
        _pin = '';
        _error = '两次输入不一致，重新来一次';
      });
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      switch (_mode) {
        case PinPageMode.unlock:
          await widget.lock.unlockWithPin(pin);
        case PinPageMode.setup:
          await widget.lock.setupPin(pin);
        case PinPageMode.change:
          await widget.lock.changePin(widget.changeFrom ?? '', pin);
      }
      if (!mounted) return;
      setState(() {
        _pin = '';
        _firstPin = null;
      });
      widget.onDone?.call();
    } on AppLockException catch (e) {
      if (!mounted) return;
      setState(() {
        _pin = '';
        _error = e.message;
        _cooldown = widget.lock.cooldown;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 设备密码只用来"重置应用锁"，不动云端数据。
  Future<void> _resetLock() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: const Text('重置应用锁？'),
        content: const Text(
          '重置后要重新设一个 PIN。云端照片与相册一张不少，只清掉这台设备上的锁与缓存。',
          style: TextStyle(fontSize: 13, color: WtColors.ink2, height: 1.7),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink2),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(foregroundColor: WtColors.clay),
            child: const Text('重置'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.lock.reset();
    if (!mounted) return;
    setState(() {
      _mode = PinPageMode.setup;
      _pin = '';
      _firstPin = null;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cooling = _cooldown > Duration.zero;
    return Scaffold(
      backgroundColor: WtColors.paper,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            WtSpace.page,
            28,
            WtSpace.page,
            20,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Icon(Icons.lock_outline, size: 26, color: WtColors.ink2),
              const SizedBox(height: 18),
              Text(
                _title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _subtitle,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12,
                  color: WtColors.ink3,
                  height: 1.7,
                ),
              ),
              const SizedBox(height: 26),
              _dots(),
              const SizedBox(height: 14),
              SizedBox(
                height: 18,
                child: Text(
                  _error ?? '',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: WtColors.clay),
                ),
              ),
              if (!widget.lock.hardwareBound)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '这台设备没有可用的安全芯片，PIN 只做软件保护。',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      color: WtColors.ink3,
                      height: 1.6,
                    ),
                  ),
                ),
              const Spacer(),
              _keypad(enabled: !_busy && !cooling),
              const SizedBox(height: 12),
              if (cooling)
                Text(
                  '再等 ${_cooldown.inSeconds} 秒可以重试',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 11.5, color: WtColors.ink2),
                )
              else if (_mode == PinPageMode.unlock && widget.lock.isConfigured)
                TextButton(
                  onPressed: _busy ? null : _resetLock,
                  style: TextButton.styleFrom(foregroundColor: WtColors.ink3),
                  child: const Text(
                    '忘记 PIN？用设备密码重置',
                    style: TextStyle(fontSize: 11.5),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _dots() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        for (var i = 0; i < kPinLength; i++)
          Container(
            width: 13,
            height: 13,
            margin: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: i < _pin.length ? WtColors.ink : Colors.transparent,
              border: Border.all(
                color: i < _pin.length ? WtColors.ink : WtColors.line2,
                width: 1.2,
              ),
            ),
          ),
      ],
    );
  }

  Widget _keypad({required bool enabled}) {
    return Column(
      children: <Widget>[
        for (final row in const <List<String>>[
          <String>['1', '2', '3'],
          <String>['4', '5', '6'],
          <String>['7', '8', '9'],
          <String>['', '0', '⌫'],
        ])
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: <Widget>[
                for (final key in row)
                  Expanded(
                    child: key.isEmpty
                        ? const SizedBox(height: 54)
                        : Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 5),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(WtRadius.r3),
                              onTap: !enabled
                                  ? null
                                  : key == '⌫'
                                  ? _backspace
                                  : () => _tap(key),
                              child: Container(
                                height: 54,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: WtColors.card,
                                  borderRadius: BorderRadius.circular(WtRadius.r3),
                                  border: Border.all(color: WtColors.line),
                                ),
                                child: key == '⌫'
                                    ? const Icon(
                                        Icons.backspace_outlined,
                                        size: 19,
                                        color: WtColors.ink2,
                                      )
                                    : Text(
                                        key,
                                        style: const TextStyle(
                                          fontSize: 21,
                                          fontWeight: FontWeight.w500,
                                          color: WtColors.ink,
                                        ),
                                      ),
                              ),
                            ),
                          ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
