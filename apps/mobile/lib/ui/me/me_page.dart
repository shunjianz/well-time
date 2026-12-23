import 'package:flutter/material.dart';

import '../../core/brand.dart';
import '../../core/library/api.dart';
import '../../core/library/controller.dart';
import '../../core/lock/app_lock.dart';
import '../theme.dart';
import '../trash/trash_page.dart';
import '../usage/usage_page.dart';

/// 「我的」一级页（UI v1.6 第 23 屏）：账号、安全与空间入口。
///
/// 只做入口聚合，不复制其它页的逻辑：
///  - 容量 → [UsagePage]，回收站 → [TrashPage]（都是已有页面）；
///  - 应用锁只读展示 + 「立即锁定」，修改 PIN 仍由启动门那套 [AppLock] 负责；
///  - 登录、账号与安全、分享尚未接入，行内明确写「尚未接入」，不做成能点却没有反应的假入口。
class MePage extends StatefulWidget {
  const MePage({
    super.key,
    required this.controller,
    required this.lock,
    this.trashApi,
    this.unlocked = false,
    this.userId,
    this.onUnlock,
  });

  /// 云图库控制器：容量与回收站刷新都走它。
  final LibraryController controller;

  /// 应用锁状态机（只读展示 + 立即锁定）。
  final AppLock lock;

  /// 回收站接口；为空时该行说明不可用。
  final LibraryTrashApi? trashApi;

  /// 是否已用恢复码解锁（决定容量卡与回收站是否可用）。
  final bool unlocked;

  /// 已解锁时的账号标识（服务端 userId，用于展示，不展示手机号）。
  final String? userId;

  /// 去解锁（输入恢复码）。
  final VoidCallback? onUnlock;

  @override
  State<MePage> createState() => _MePageState();
}

class _MePageState extends State<MePage> {
  LibraryController get controller => widget.controller;
  AppLock get lock => widget.lock;
  LibraryTrashApi? get trashApi => widget.trashApi;
  bool get unlocked => widget.unlocked;
  String? get userId => widget.userId;
  VoidCallback? get onUnlock => widget.onUnlock;

  @override
  void initState() {
    super.initState();
    // 容量与回收入口要跟着控制器一起变（解锁后 usage 才有值）。
    controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: WtColors.paper,
      body: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(WtSpace.page, 8, WtSpace.page, 28),
          children: <Widget>[
            const Text(
              '我的',
              style: TextStyle(
                fontSize: 25,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.25,
                color: WtColors.ink,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '账号、安全与空间入口',
              style: TextStyle(
                fontSize: 10.5,
                color: WtColors.ink3,
                height: 1.65,
              ),
            ),
            const SizedBox(height: 18),
            _accountCard(context),
            const SizedBox(height: 12),
            _capacityCard(context),
            const SizedBox(height: 12),
            _entryList(context),
            const SizedBox(height: 14),
            const Text(
              '当前为验收测试版：登录、上传与分享尚未接入，照片只能浏览服务端已有的内容。',
              style: TextStyle(
                fontSize: 10.5,
                color: WtColors.ink3,
                height: 1.7,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 账号卡：未解锁时明确说清「还没有账号信息」，不假装已登录。
  Widget _accountCard(BuildContext context) {
    final id = userId;
    return _Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: WtColors.sand,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  unlocked ? Icons.lock_open_outlined : Icons.lock_outline,
                  size: 20,
                  color: unlocked ? WtColors.sage : WtColors.ink3,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      unlocked ? '照片已解锁' : '尚未解锁',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: WtColors.ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      unlocked
                          ? (id == null || id.isEmpty
                                ? '已用恢复码解开相册钥匙'
                                : '账号 ${_shortId(id)}')
                          : '登录接入后会显示手机号；现在只有本机界面可用',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: WtColors.ink3,
                        height: 1.6,
                      ),
                    ),
                  ],
                ),
              ),
              if (!unlocked && onUnlock != null)
                TextButton(
                  onPressed: onUnlock,
                  style: TextButton.styleFrom(foregroundColor: WtColors.ink),
                  child: const Text('输入恢复码', style: TextStyle(fontSize: 12.5)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 容量卡：口径与云图库顶部一致（同一个 /library/usage）。
  Widget _capacityCard(BuildContext context) {
    final usage = controller.usage;
    return _Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(WtRadius.r3),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => UsagePage(controller: controller),
          ),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    '云图库 · 5 GiB',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.6,
                      color: WtColors.ink3,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    usage == null ? '—' : formatBytes(usage.usedBytes),
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.3,
                      color: WtColors.ink,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    usage == null
                        ? '解锁并连上服务端后显示已用空间'
                        : '已用 ${formatBytes(usage.usedBytes)} / ${formatBytes(usage.quotaBytes)}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: WtColors.ink3,
                      height: 1.6,
                    ),
                  ),
                ],
              ),
            ),
            const Text(
              '容量明细 ›',
              style: TextStyle(fontSize: 12, color: WtColors.ink2),
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryList(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.all(Radius.circular(WtRadius.r3)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: <Widget>[
          _row(
            title: '账号与安全',
            subtitle: '登录方式与设备 · 尚未接入',
            trailing: '未接入',
            onTap: () => _toast(context, '登录与账号安全会在接入登录后开放'),
          ),
          const Divider(height: 1, thickness: 1, color: WtColors.line),
          _row(
            title: '回收站',
            subtitle: trashApi == null ? '需要先解锁才能查看' : '照片 60 天、相册 30 天后自动清除',
            trailing: '›',
            onTap: trashApi == null
                ? null
                : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => TrashPage(
                        api: trashApi!,
                        onRestored: controller.refresh,
                      ),
                    ),
                  ),
          ),
          const Divider(height: 1, thickness: 1, color: WtColors.line),
          _row(
            title: '应用锁',
            subtitle: '6 位 PIN · 启动与回前台都要，闲置 1 分钟自动锁',
            trailing: lock.isConfigured ? '已开启' : '未设置',
            onTap: () => _openAppLockSheet(context),
          ),
          const Divider(height: 1, thickness: 1, color: WtColors.line),
          _row(
            title: '关于${Brand.name}',
            subtitle: '版本 0.1.0 · 验收测试包',
            trailing: '›',
            onTap: () => _openAbout(context),
          ),
        ],
      ),
    );
  }

  Widget _row({
    required String title,
    required String subtitle,
    required String trailing,
    VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: WtColors.ink,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: 11,
                      color: WtColors.ink3,
                      height: 1.55,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Text(
              trailing,
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ],
        ),
      ),
    );
  }

  /// 应用锁说明：只读展示 + 立即锁定（锁定后会回到启动门的 PIN 页）。
  void _openAppLockSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: WtColors.paper,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(WtRadius.r4)),
      ),
      builder: (sheetContext) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '应用锁',
              style: TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              '6 位 PIN 存在本机（Keystore / Keychain 包裹），不上传服务端。\n'
              '启动、回前台、闲置 1 分钟都会重新要求输入；连续 5 次错误冷却 1 分钟。',
              style: TextStyle(
                fontSize: 12,
                color: WtColors.ink2,
                height: 1.75,
              ),
            ),
            const SizedBox(height: 18),
            SizedBox(
              height: 48,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: WtColors.ink,
                  foregroundColor: Colors.white,
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                  ),
                ),
                onPressed: () {
                  Navigator.of(sheetContext).pop();
                  lock.lock();
                },
                child: const Text(
                  '立即锁定',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openAbout(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: Text(Brand.name, style: const TextStyle(fontSize: 17)),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              Brand.slogan,
              style: TextStyle(fontSize: 12.5, color: WtColors.ink2),
            ),
            SizedBox(height: 10),
            Text(
              '版本 0.1.0（验收测试包）\n'
              '照片用恢复码在本机解开，服务端只存密文。',
              style: TextStyle(
                fontSize: 11.5,
                color: WtColors.ink3,
                height: 1.75,
              ),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  void _toast(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  static String _shortId(String id) =>
      id.length <= 8 ? id : '${id.substring(0, 8)}…';
}

/// 白卡片（UI v1.6 `.card`：白底、16 圆角、16 内边距、极轻投影）。
class _Card extends StatelessWidget {
  const _Card({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: const BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.all(Radius.circular(WtRadius.r3)),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Color(0x0D1B1917),
            blurRadius: 2,
            offset: Offset(0, 1),
          ),
        ],
      ),
      child: child,
    );
  }
}
