import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/crypto/recovery_code.dart';
import '../../core/library/api.dart';
import '../../core/unlock/keys_api.dart';
import '../../core/unlock/unlock_session.dart';
import '../theme.dart';

/// 解锁页（§6.3.4）：输入恢复码 → 取回两层信封 → 在设备上解出 `MK` 与 `LK`。
///
/// 恢复码**不参与登录**，服务端也没有任何东西能解开信封：这里做的是纯本地解密。
/// 支持两种写法（§6.3.4 恢复码两种形态）：24 个中文词、52 字符 Crockford Base32。
class UnlockPage extends StatefulWidget {
  const UnlockPage({
    super.key,
    required this.keysApi,
    required this.session,
    this.onUnlocked,
  });

  final KeysApi keysApi;
  final UnlockSession session;

  /// 解锁成功回调（App 侧据此接入缩略图与原图服务）。
  final void Function(KeysEnvelope envelope)? onUnlocked;

  @override
  State<UnlockPage> createState() => _UnlockPageState();
}

class _UnlockPageState extends State<UnlockPage> {
  final TextEditingController _input = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _unlock() async {
    final raw = _input.text.trim();
    if (raw.isEmpty) {
      setState(() => _error = '请先填入恢复码');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final entropy = await _decodeEntropy(raw);
      final envelope = await widget.keysApi.fetchMe();
      widget.session.unlockWithRecoveryCode(
        entropy: Uint8List.fromList(entropy),
        userId: envelope.userId,
        libraryId: envelope.libraryId,
        mkEnvelope: envelope.mkEnvelopeRecovery,
        lkWrapped: envelope.lkWrapped,
        ukPrivWrapped: envelope.ukPrivWrapped,
        ukPub: envelope.ukPub,
      );
      widget.onUnlocked?.call(envelope);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on UnlockException catch (e) {
      setState(() => _error = e.message);
    } on ApiException catch (e) {
      setState(() => _error = _describe(e));
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 恢复码 → 32 字节熵：有空格按词表解，否则按 Base32 解。
  Future<List<int>> _decodeEntropy(String raw) async {
    if (raw.contains(RegExp(r'\s'))) {
      final wordlistRaw = await rootBundle.loadString(
        'assets/bip39_chinese_simplified.txt',
      );
      final wordlist = RecoveryCode.parseWordlist(wordlistRaw);
      return RecoveryCode.decodeWords(splitWords(raw), wordlist);
    }
    return RecoveryCode.decodeBase32(raw);
  }

  String _describe(ApiException e) {
    switch (e.code) {
      case 'AUTH_INVALID':
      case 'DEVICE_REVOKED':
        return '登录状态已失效，请重新登录后再解锁';
      case 'MK_ENVELOPE_MISSING':
        return '这个账号还没有恢复码信封，请用当初设置恢复码的设备打开';
      default:
        return '暂时连不上服务器，请稍后重试';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '解锁',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(WtSpace.page, 8, WtSpace.page, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                '用恢复码打开你的云图库',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                '恢复码只在这台设备上使用，不会被上传。解锁后才能看到缩略图与下载原图。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: WtColors.ink3,
                  height: 1.7,
                ),
              ),
              const SizedBox(height: 18),
              TextField(
                controller: _input,
                minLines: 3,
                maxLines: 5,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(fontSize: 13.5, height: 1.6),
                decoration: InputDecoration(
                  hintText: '24 个中文词，或 52 位恢复码（如 WT7Q-…）',
                  hintStyle: const TextStyle(
                    fontSize: 12.5,
                    color: WtColors.ink3,
                  ),
                  filled: true,
                  fillColor: WtColors.card,
                  contentPadding: const EdgeInsets.all(14),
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
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: const TextStyle(fontSize: 12, color: WtColors.clay),
                ),
              ],
              const Spacer(),
              FilledButton(
                onPressed: _busy ? null : _unlock,
                style: FilledButton.styleFrom(
                  backgroundColor: WtColors.ink,
                  foregroundColor: WtColors.paper,
                  disabledBackgroundColor: WtColors.sand2,
                  minimumSize: const Size.fromHeight(48),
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
                    : const Text('解锁', style: TextStyle(fontSize: 14)),
              ),
              const SizedBox(height: 10),
              const Text(
                '忘记恢复码？云图库里的密文只能靠它打开，我们无法帮你找回。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11,
                  color: WtColors.ink3,
                  height: 1.6,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
