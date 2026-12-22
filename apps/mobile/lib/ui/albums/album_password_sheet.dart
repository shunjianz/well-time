import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/password.dart';
import '../theme.dart';

/// 输入相册口令的弹层；解锁成功返回 true。
///
/// 只在服务端回了 `ALBUM_PASSWORD_REQUIRED`（缺令牌或 30 分钟过期）时出现。
Future<bool> showAlbumPasswordUnlockSheet(
  BuildContext context,
  AlbumDetailController detail,
) async {
  final changed = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: WtColors.paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _AlbumUnlockSheet(detail: detail),
  );
  return changed ?? false;
}

/// 访问口令的设置 / 修改 / 关闭（仅所有者）；有改动返回 true。
Future<bool> showAlbumPasswordSettingsSheet(
  BuildContext context,
  AlbumDetailController detail,
) async {
  final changed = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    backgroundColor: WtColors.paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _AlbumPasswordSettingsSheet(detail: detail),
  );
  return changed ?? false;
}

class _AlbumUnlockSheet extends StatefulWidget {
  const _AlbumUnlockSheet({required this.detail});

  final AlbumDetailController detail;

  @override
  State<_AlbumUnlockSheet> createState() => _AlbumUnlockSheetState();
}

class _AlbumUnlockSheetState extends State<_AlbumUnlockSheet> {
  final TextEditingController _input = TextEditingController();
  bool _busy = false;
  bool _obscure = true;
  String? _error;
  int _cooling = 0;

  @override
  void initState() {
    super.initState();
    _cooling = widget.detail.passwordCoolingSeconds;
    // 拉一次元信息：别人刚改过口令时，这里的 KDF 参数要跟着换。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.detail.loadPasswordInfo();
    });
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    final password = _input.text;
    if (password.isEmpty) {
      setState(() => _error = '请输入这个相册的口令');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await widget.detail.unlockWithPassword(password);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = widget.detail.passwordError ?? '口令不对，再试一次';
      _cooling = widget.detail.passwordCoolingSeconds;
    });
  }

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(WtSpace.page, 18, WtSpace.page, 20 + insets),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const Text(
            '这个相册设了访问口令',
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: WtColors.ink,
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            '口令只用来加一把锁，服务端存的是密文信封。解开后 30 分钟内不用再输。',
            style: TextStyle(fontSize: 12, color: WtColors.ink3, height: 1.7),
          ),
          const SizedBox(height: 16),
          _passwordField(
            controller: _input,
            hint: '相册访问口令',
            obscure: _obscure,
            onToggle: () => setState(() => _obscure = !_obscure),
            onSubmitted: (_) => _busy || _cooling > 0 ? null : _unlock(),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: const TextStyle(fontSize: 12, color: WtColors.clay),
            ),
          ],
          if (_cooling > 0) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '错误次数有点多，再等 $_cooling 秒',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink2),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _busy || _cooling > 0 ? null : _unlock,
            style: FilledButton.styleFrom(
              backgroundColor: WtColors.ink,
              foregroundColor: WtColors.paper,
              disabledBackgroundColor: WtColors.sand2,
              minimumSize: const Size.fromHeight(46),
              shape: const RoundedRectangleBorder(borderRadius: WtRadius.chip),
            ),
            child: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: WtColors.paper,
                    ),
                  )
                : const Text('打开相册', style: TextStyle(fontSize: 14)),
          ),
        ],
      ),
    );
  }
}

class _AlbumPasswordSettingsSheet extends StatefulWidget {
  const _AlbumPasswordSettingsSheet({required this.detail});

  final AlbumDetailController detail;

  @override
  State<_AlbumPasswordSettingsSheet> createState() =>
      _AlbumPasswordSettingsSheetState();
}

class _AlbumPasswordSettingsSheetState
    extends State<_AlbumPasswordSettingsSheet> {
  final TextEditingController _first = TextEditingController();
  final TextEditingController _second = TextEditingController();
  bool _busy = false;
  bool _loading = true;
  bool _enabled = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _enabled = widget.detail.password?.enabled ?? false;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await widget.detail.loadPasswordInfo();
      if (!mounted) return;
      setState(() {
        _loading = false;
        _enabled = widget.detail.password?.enabled ?? false;
      });
    });
  }

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final password = _first.text;
    if (password != _second.text) {
      setState(() => _error = '两次输入不一致，重新输一次');
      return;
    }
    final problem = validateAlbumPassword(password);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await widget.detail.setPassword(password);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = widget.detail.passwordError ?? '设置失败，请稍后再试';
    });
  }

  Future<void> _disable() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: const Text('关闭访问口令？'),
        content: const Text(
          '关闭后，这本相册的成员不用输口令就能直接看。已经打开的会话会立刻失效，照片本身不变。',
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
            child: const Text('关闭口令'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await widget.detail.disablePassword();
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = widget.detail.passwordError ?? '关闭失败，请稍后再试';
    });
  }

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(WtSpace.page, 18, WtSpace.page, 20 + insets),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Text(
                  '访问口令',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: WtColors.ink,
                  ),
                ),
                const Spacer(),
                if (!_loading)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _enabled ? WtColors.sand : WtColors.card,
                      borderRadius: WtRadius.chip,
                      border: Border.all(color: WtColors.line),
                    ),
                    child: Text(
                      _enabled ? '已开启' : '未开启',
                      style: const TextStyle(
                        fontSize: 11,
                        color: WtColors.ink2,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _enabled
                  ? '换一个新口令会作废所有已打开的会话；忘记口令可以直接覆盖，照片不会丢。'
                  : '开启后，成员（包括你自己）都要先输口令才能看到里面的照片。',
              style: const TextStyle(
                fontSize: 12,
                color: WtColors.ink3,
                height: 1.7,
              ),
            ),
            const SizedBox(height: 16),
            _passwordField(
              controller: _first,
              hint: _enabled ? '新的访问口令' : '访问口令（至少 6 位）',
              obscure: true,
            ),
            const SizedBox(height: 10),
            _passwordField(
              controller: _second,
              hint: '再输一次',
              obscure: true,
              onSubmitted: (_) => _busy ? null : _save(),
            ),
            if (_error != null) ...<Widget>[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: WtColors.clay),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _busy || _loading ? null : _save,
              style: FilledButton.styleFrom(
                backgroundColor: WtColors.ink,
                foregroundColor: WtColors.paper,
                disabledBackgroundColor: WtColors.sand2,
                minimumSize: const Size.fromHeight(46),
                shape: const RoundedRectangleBorder(
                  borderRadius: WtRadius.chip,
                ),
              ),
              child: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: WtColors.paper,
                      ),
                    )
                  : Text(
                      _enabled ? '换一个口令' : '开启口令',
                      style: const TextStyle(fontSize: 14),
                    ),
            ),
            if (_enabled) ...<Widget>[
              const SizedBox(height: 4),
              TextButton(
                onPressed: _busy ? null : _disable,
                style: TextButton.styleFrom(foregroundColor: WtColors.clay),
                child: const Text(
                  '关闭口令，成员直接可看',
                  style: TextStyle(fontSize: 12.5),
                ),
              ),
            ],
            const SizedBox(height: 6),
            const Text(
              '口令不会上传：服务端只存 KDF 参数与密文信封，连我们也解不开。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, color: WtColors.ink3, height: 1.6),
            ),
          ],
        ),
      ),
    );
  }
}

/// 统一的输入框样式（与解锁页同一套）。
Widget _passwordField({
  required TextEditingController controller,
  required String hint,
  required bool obscure,
  VoidCallback? onToggle,
  ValueChanged<String>? onSubmitted,
}) {
  return TextField(
    controller: controller,
    obscureText: obscure,
    autocorrect: false,
    enableSuggestions: false,
    textInputAction: TextInputAction.done,
    onSubmitted: onSubmitted,
    style: const TextStyle(fontSize: 14),
    decoration: InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 12.5, color: WtColors.ink3),
      filled: true,
      fillColor: WtColors.card,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      suffixIcon: onToggle == null
          ? null
          : IconButton(
              onPressed: onToggle,
              icon: Icon(
                obscure
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: 18,
                color: WtColors.ink3,
              ),
            ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(WtRadius.r3),
        borderSide: const BorderSide(color: WtColors.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(WtRadius.r3),
        borderSide: const BorderSide(color: WtColors.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(WtRadius.r3),
        borderSide: const BorderSide(color: WtColors.ink),
      ),
    ),
  );
}
