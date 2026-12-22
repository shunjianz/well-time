import 'package:flutter/material.dart';

import '../../core/library/api.dart';
import '../../core/library/models.dart';
import '../../core/library/trash_controller.dart';
import '../theme.dart';

/// 回收站（UI v1.6 第 07 屏的删除区）：素材 60 天、相册 30 天。
///
/// 每一行说清三件事：哪天拍的、还剩几天、能做什么（恢复 / 彻底删除）。
/// 清空回收站的按钮只在真的有内容时出现，且必须二次确认（不可逆）。
class TrashPage extends StatefulWidget {
  const TrashPage({super.key, required this.api, this.onRestored});

  final LibraryTrashApi api;

  /// 恢复完成后回调云图库刷新（素材要回到原来的那一天）。
  final Future<void> Function()? onRestored;

  @override
  State<TrashPage> createState() => _TrashPageState();
}

class _TrashPageState extends State<TrashPage> {
  late final TrashController _controller = TrashController(api: widget.api);
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _controller.onRestored = widget.onRestored;
    _controller.addListener(_onChanged);
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _controller.loadFirst());
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 400) {
      _controller.loadMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '回收站',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: <Widget>[
          if (_controller.items.isNotEmpty)
            TextButton(
              onPressed: _controller.isBusy ? null : _confirmPurgeAll,
              style: TextButton.styleFrom(foregroundColor: WtColors.clay),
              child: const Text('清空', style: TextStyle(fontSize: 13)),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(WtSpace.page, 4, WtSpace.page, 12),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.info_outline, size: 14, color: WtColors.ink3),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '这里的照片会保留 60 天，到期自动清空',
                      style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                    ),
                  ),
                  Text(
                    '共 ${_controller.totalCount} 张',
                    style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                  ),
                ],
              ),
            ),
            if (_controller.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 12),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        _controller.error!,
                        style: const TextStyle(fontSize: 12, color: WtColors.clay),
                      ),
                    ),
                    TextButton(
                      onPressed: _controller.loadFirst,
                      style: TextButton.styleFrom(foregroundColor: WtColors.ink),
                      child: const Text('重试', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            Expanded(child: _buildList()),
          ],
        ),
      ),
    );
  }

  Widget _buildList() {
    if (_controller.isLoading && _controller.items.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: WtColors.ink));
    }
    if (_controller.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 52,
              height: 52,
              decoration: const BoxDecoration(
                color: WtColors.sand,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.delete_outline, color: WtColors.ink3),
            ),
            const SizedBox(height: 14),
            const Text(
              '回收站是空的',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              '删掉的照片会先放在这里，60 天内都能找回来。',
              style: TextStyle(fontSize: 12, color: WtColors.ink3),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 24),
      itemCount: _controller.items.length + 1,
      separatorBuilder: (_, _) => const Divider(height: 1, color: WtColors.line),
      itemBuilder: (context, index) {
        if (index == _controller.items.length) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: _controller.isLoadingMore
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: WtColors.ink3,
                      ),
                    )
                  : Text(
                      _controller.hasMore ? '继续向下加载' : '到底了',
                      style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                    ),
            ),
          );
        }
        final item = _controller.items[index];
        return _TrashRow(
          asset: item,
          busy: _controller.isBusy,
          onRestore: () => _restore(item),
          onPurge: () => _confirmPurge(item),
        );
      },
    );
  }

  Future<void> _restore(TrashedAsset asset) async {
    final ok = await _controller.restore(asset.assetId);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ok ? '已恢复到云图库' : '恢复失败，请稍后重试')),
    );
  }

  Future<void> _confirmPurge(TrashedAsset asset) async {
    final confirmed = await _confirm(
      title: '彻底删除这张？',
      body: '删除后无法找回，云端的密文和分享页会一起失效。本机照片不受影响。',
      confirmText: '彻底删除',
    );
    if (confirmed != true) return;
    final done = await _controller.purgeAssets(<String>[asset.assetId]);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(done > 0 ? '已彻底删除' : '删除失败，请稍后重试')),
    );
  }

  Future<void> _confirmPurgeAll() async {
    final confirmed = await _confirm(
      title: '清空回收站？',
      body: '这里的 ${_controller.totalCount} 张会立刻彻底删除，无法找回。',
      confirmText: '清空',
    );
    if (confirmed != true) return;
    final done = await _controller.purgeAll();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(done > 0 ? '已清空 $done 张' : '没有可清空的照片')),
    );
  }

  Future<bool?> _confirm({
    required String title,
    required String body,
    required String confirmText,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: Text(title),
        content: Text(
          body,
          style: const TextStyle(fontSize: 13, color: WtColors.ink2, height: 1.7),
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
            child: Text(confirmText),
          ),
        ],
      ),
    );
  }
}

/// 回收站一行：日期 + 张数口径 + 剩余天数 + 两个动作。
class _TrashRow extends StatelessWidget {
  const _TrashRow({
    required this.asset,
    required this.busy,
    required this.onRestore,
    required this.onPurge,
  });

  final TrashedAsset asset;
  final bool busy;
  final VoidCallback onRestore;
  final VoidCallback onPurge;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: <Widget>[
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: WtColors.sand,
              borderRadius: BorderRadius.circular(WtRadius.r1),
            ),
            child: Icon(
              asset.mediaType == 'video'
                  ? Icons.videocam_outlined
                  : Icons.image_outlined,
              size: 20,
              color: WtColors.ink3,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _dayLabel(asset.takenDay),
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: WtColors.ink,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${formatBytes(asset.ciphertextSize)} · ${asset.countdownLabel}',
                  style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: busy ? null : onRestore,
            style: TextButton.styleFrom(
              foregroundColor: WtColors.sage,
              minimumSize: const Size(44, 32),
            ),
            child: const Text('恢复', style: TextStyle(fontSize: 12.5)),
          ),
          TextButton(
            onPressed: busy ? null : onPurge,
            style: TextButton.styleFrom(
              foregroundColor: WtColors.clay,
              minimumSize: const Size(44, 32),
            ),
            child: const Text('彻底删除', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }

  String _dayLabel(String day) {
    final parsed = DateTime.tryParse(day);
    if (parsed == null) return day;
    return '${parsed.year} 年 ${parsed.month} 月 ${parsed.day} 日';
  }
}
