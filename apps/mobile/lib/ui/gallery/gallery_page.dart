import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/download/media_service.dart';
import '../../core/library/api.dart';
import '../../core/library/controller.dart';
import '../../core/library/models.dart' hide TrashPage;
import '../../core/library/window.dart';
import '../theme.dart';
import '../albums/album_picker.dart';
import '../trash/trash_page.dart';
import '../usage/usage_page.dart';
import '../viewer/asset_viewer_page.dart';
import 'asset_tile.dart';
import 'filter_sheet.dart';

/// 云图库（UI v1.6 第 00 屏）：顶部常驻备份状态，宫格按天分组，每张标「已备份 / 待备份」。
///
/// 数据全部来自 [LibraryController]：首屏、上拉分页、筛选、增量对账都在那一层，
/// 这里只负责把状态画出来。
class GalleryPage extends StatefulWidget {
  const GalleryPage({
    super.key,
    required this.controller,
    this.media,
    this.trashApi,
    this.onUnlock,
    this.albums,
    this.onOpenAlbums,
  });

  final LibraryController controller;

  /// 缩略图与原图服务；未解锁时为空，宫格画占位块。
  final LibraryMediaService? media;

  /// 回收站接口；为空时隐藏删除入口（只读会话）。
  final LibraryTrashApi? trashApi;

  /// 未解锁时点照片的去处（解锁页）；为空表示不提供解锁入口。
  final VoidCallback? onUnlock;

  /// 相册控制器；为空时不显示「相册」入口与「加入相册」。
  final AlbumsController? albums;

  /// 打开相册列表页。
  final VoidCallback? onOpenAlbums;

  @override
  State<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<GalleryPage> {
  final ScrollController _scroll = ScrollController();

  /// 多选模式与已选素材（只在界面层，不写进数据窗口）。
  bool _selectionMode = false;
  final Set<String> _selected = <String>{};
  bool _deleting = false;

  LibraryController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _scroll.addListener(_onScroll);
    // 首帧之后再拉，避免在 build 里触发 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_controller.window.isEmpty && !_controller.isLoading) {
        _controller.loadFirst();
      }
    });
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
    // 距底部还有一屏的 40% 时预取下一页，滚动不会卡顿。
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 600) {
      _controller.loadMore();
    }
  }

  @override
  Widget build(BuildContext context) {
    final window = _controller.window;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (_selectionMode)
              _SelectionBar(
                count: _selected.length,
                allSelected:
                    _selected.length == _controller.window.items.length,
                onCancel: _exitSelection,
                onToggleAll: _toggleSelectAll,
              )
            else
              _TitleBar(
                onFilter: () => _openFilter(context),
                onUsage: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => UsagePage(controller: _controller),
                  ),
                ),
                onTrash: widget.trashApi == null ? null : _openTrash,
                onAlbums: widget.onOpenAlbums,
              ),
            Expanded(
              child: RefreshIndicator(
                color: WtColors.ink,
                onRefresh: _controller.refresh,
                child: CustomScrollView(
                  controller: _scroll,
                  slivers: _buildSlivers(context, window),
                ),
              ),
            ),
            // 操作条固定在底部：多选时拇指刚好落在删除键上。
            if (_selectionMode)
              _DeleteBar(
                count: _selected.length,
                busy: _deleting,
                onDelete: _confirmDelete,
                onAddToAlbum: widget.albums == null
                    ? null
                    : _addSelectedToAlbum,
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildSlivers(BuildContext context, LibraryWindow window) {
    final usage = _controller.usage;
    final slivers = <Widget>[
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(WtSpace.page, 4, WtSpace.page, 0),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _BackupCard(
                // 口径来自同一条 SQL（/library/usage），不会出现"已备份 > 总数"。
                backedUp: usage?.backedUpCount ?? window.backedUpCount,
                total: usage?.activeAssetCount ?? window.totalCount,
                pending: window.pendingCount,
                waitingUnlock: window.pending
                    .where((p) => p.waitingUnlock)
                    .length,
              ),
              if (usage != null) ...<Widget>[
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Text(
                      '云端 ${formatBytes(usage.usedBytes)} / ${formatBytes(usage.quotaBytes)} 已用',
                      style: const TextStyle(
                        fontSize: 12,
                        color: WtColors.ink2,
                      ),
                    ),
                    const Spacer(),
                    if (usage.overQuota)
                      const Text(
                        '空间已满，新照片传不上来',
                        style: TextStyle(fontSize: 11.5, color: WtColors.clay),
                      ),
                  ],
                ),
              ],
              if (widget.media == null && widget.onUnlock != null) ...<Widget>[
                const SizedBox(height: 12),
                _UnlockBanner(onUnlock: widget.onUnlock!),
              ],
              const SizedBox(height: 14),
              _DeviceChips(
                devices: usage?.devices ?? const <DeviceSummary>[],
                active: _controller.filter.deviceId,
                onSelect: (deviceId) => _controller.applyFilter(
                  _controller.filter.withDevice(deviceId),
                ),
              ),
              if (_controller.error != null) ...<Widget>[
                const SizedBox(height: 14),
                _ErrorBanner(
                  message: _controller.error!,
                  onRetry: _controller.refresh,
                ),
              ],
            ],
          ),
        ),
      ),
    ];

    if (window.isEmpty) {
      slivers.add(
        SliverFillRemaining(
          hasScrollBody: false,
          child: _controller.isLoading
              ? const Center(
                  child: CircularProgressIndicator(color: WtColors.ink),
                )
              : _EmptyState(onReload: _controller.refresh),
        ),
      );
      return slivers;
    }

    if (window.pending.isNotEmpty) {
      slivers.add(
        _sectionHeader('待备份', window.pending.length, 0, window.pending.length),
      );
      slivers.add(
        _grid(<Widget>[
          for (final pending in window.pending) _PendingTile(pending: pending),
        ]),
      );
    }

    final byDay = <String, List<LibraryAsset>>{};
    for (final asset in window.items) {
      byDay.putIfAbsent(asset.takenDay, () => <LibraryAsset>[]).add(asset);
    }
    for (final group in window.groups) {
      final assets = byDay[group.day];
      if (assets == null || assets.isEmpty) continue;
      slivers.add(
        _sectionHeader(group.day, group.count, group.backedUp, group.pending),
      );
      slivers.add(
        _grid(<Widget>[
          for (final asset in assets)
            AssetTile(
              key: ValueKey<String>(asset.assetId),
              asset: asset,
              media: widget.media,
              selectionMode: _selectionMode,
              selected: _selected.contains(asset.assetId),
              onTap: () => _onTapAsset(asset),
              onLongPress: () => _enterSelection(asset),
            ),
        ]),
      );
    }

    slivers.add(
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            WtSpace.page,
            20,
            WtSpace.page,
            28,
          ),
          child: Center(
            child: _controller.isLoadingMore
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: WtColors.ink3,
                    ),
                  )
                : Text(
                    window.hasMore
                        ? '已显示最近 ${window.items.length} 张 · 共 ${formatCount(window.totalCount)} 张 · 继续向下加载'
                        : '已显示全部 ${formatCount(window.totalCount)} 张',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: WtColors.ink3,
                    ),
                  ),
          ),
        ),
      ),
    );
    return slivers;
  }

  Widget _sectionHeader(String day, int count, int backedUp, int pending) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 22, WtSpace.page, 10),
      sliver: SliverToBoxAdapter(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: <Widget>[
            Text(
              _dayLabel(day),
              style: const TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _sectionSummary(count, backedUp, pending),
                style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _grid(List<Widget> children) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: WtSpace.page),
      sliver: SliverGrid(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          mainAxisSpacing: 4,
          crossAxisSpacing: 4,
        ),
        delegate: SliverChildListDelegate(children),
      ),
    );
  }

  /// 点一下：多选态里切换选中，否则打开查看器。
  void _onTapAsset(LibraryAsset asset) {
    if (_selectionMode) {
      setState(() {
        if (!_selected.remove(asset.assetId)) {
          _selected.add(asset.assetId);
        }
        if (_selected.isEmpty) _selectionMode = false;
      });
      return;
    }
    final media = widget.media;
    if (media == null) {
      widget.onUnlock?.call();
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AssetViewerPage(asset: asset, media: media),
      ),
    );
  }

  /// 长按进入多选并选中当前这张。
  void _enterSelection(LibraryAsset asset) {
    setState(() {
      _selectionMode = true;
      _selected.add(asset.assetId);
    });
  }

  void _exitSelection() {
    setState(() {
      _selectionMode = false;
      _selected.clear();
    });
  }

  void _toggleSelectAll() {
    final all = _controller.window.items.map((a) => a.assetId).toSet();
    setState(() {
      if (_selected.length == all.length) {
        _selected.clear();
        _selectionMode = false;
      } else {
        _selected
          ..clear()
          ..addAll(all);
      }
    });
  }

  /// 二次确认：删除是"移入回收站"，文案必须说清 60 天后才彻底删除。
  Future<void> _confirmDelete() async {
    if (_selected.isEmpty || _deleting) return;
    final count = _selected.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: Text('把这 $count 张移入回收站？'),
        content: const Text(
          '它们会从云图库里消失，但 60 天内随时可以恢复。'
          '彻底删除后不可找回，本机照片不受影响。',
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
            child: const Text('移入回收站'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _deleting = true);
    try {
      final result = await _controller.trashAssets(_selected.toList());
      if (!mounted) return;
      _exitSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.updated.isEmpty
                ? '这些照片已经不在云图库里了'
                : '已移入回收站 · ${result.updated.length} 张',
          ),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message.isEmpty ? '删除失败，请稍后重试' : e.message)),
      );
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  /// 多选「加入相册」：先选册，再逐张包 FK（需要解锁）。
  Future<void> _addSelectedToAlbum() async {
    final albums = widget.albums;
    if (albums == null || _selected.isEmpty || _deleting) return;
    final picked = await showAlbumPicker(context, albums);
    if (picked == null || !mounted) return;
    setState(() => _deleting = true);
    try {
      final chosen = _controller.window.items
          .where((asset) => _selected.contains(asset.assetId))
          .toList(growable: false);
      final added = await albums.addAssets(picked, chosen);
      if (!mounted) return;
      if (added > 0) {
        _exitSelection();
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            added > 0 ? '已加入相册 · $added 张' : (albums.error ?? '加入失败，请稍后重试'),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  /// 回收站入口：恢复后回到宫格，因此回来时重拉第一页。
  Future<void> _openTrash() async {
    final api = widget.trashApi;
    if (api == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrashPage(api: api, onRestored: _controller.refresh),
      ),
    );
    await _controller.reloadUsage();
  }

  Future<void> _openFilter(BuildContext context) async {
    final next = await showModalBottomSheet<LibraryFilter>(
      context: context,
      backgroundColor: WtColors.paper,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(WtRadius.r4)),
      ),
      builder: (_) => FilterSheet(
        filter: _controller.filter,
        devices: _controller.usage?.devices ?? const <DeviceSummary>[],
        resultCount: _controller.window.totalCount,
      ),
    );
    if (next != null) {
      await _controller.applyFilter(next);
    }
  }
}

/// 多选态标题栏：取消 / 已选 N 张 / 全选。
class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.count,
    required this.allSelected,
    required this.onCancel,
    required this.onToggleAll,
  });

  final int count;
  final bool allSelected;
  final VoidCallback onCancel;
  final VoidCallback onToggleAll;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 8, WtSpace.page, 12),
      child: Row(
        children: <Widget>[
          TextButton(
            onPressed: onCancel,
            style: TextButton.styleFrom(
              foregroundColor: WtColors.ink2,
              padding: EdgeInsets.zero,
              minimumSize: const Size(44, 32),
            ),
            child: const Text('取消', style: TextStyle(fontSize: 13)),
          ),
          const Spacer(),
          Text(
            '已选 $count 张',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: WtColors.ink,
            ),
          ),
          const Spacer(),
          TextButton(
            onPressed: onToggleAll,
            style: TextButton.styleFrom(
              foregroundColor: WtColors.ink,
              padding: EdgeInsets.zero,
              minimumSize: const Size(44, 32),
            ),
            child: Text(
              allSelected ? '取消全选' : '全选',
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

/// 多选态底部操作条：删除（移入回收站）+ 保留期口径。
class _DeleteBar extends StatelessWidget {
  const _DeleteBar({
    required this.count,
    required this.busy,
    required this.onDelete,
    this.onAddToAlbum,
  });

  final int count;
  final bool busy;
  final Future<void> Function() onDelete;

  /// 为空时不显示「加入相册」（未接相册或未解锁）。
  final Future<void> Function()? onAddToAlbum;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 10, WtSpace.page, 10),
      decoration: const BoxDecoration(
        color: WtColors.card,
        border: Border(top: BorderSide(color: WtColors.line)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              count == 0 ? '选几张再删' : '$count 张会进入回收站，60 天内可恢复',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ),
          const SizedBox(width: 8),
          if (onAddToAlbum != null)
            OutlinedButton(
              onPressed: count == 0 || busy ? null : () => onAddToAlbum!(),
              style: OutlinedButton.styleFrom(
                foregroundColor: WtColors.ink,
                side: const BorderSide(color: WtColors.line),
                shape: const RoundedRectangleBorder(
                  borderRadius: WtRadius.chip,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
              ),
              child: const Text('加入相册', style: TextStyle(fontSize: 12.5)),
            ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: count == 0 || busy ? null : () => onDelete(),
            style: FilledButton.styleFrom(
              backgroundColor: WtColors.clay,
              foregroundColor: Colors.white,
              disabledBackgroundColor: WtColors.sand2,
              disabledForegroundColor: WtColors.ink3,
              shape: const RoundedRectangleBorder(borderRadius: WtRadius.chip),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            ),
            child: busy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('删除', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }
}

/// 顶部标题栏：标题 + 筛选 + 容量入口。
class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.onFilter,
    required this.onUsage,
    this.onTrash,
    this.onAlbums,
  });

  final VoidCallback onFilter;
  final VoidCallback onUsage;

  /// 回收站入口；为空时不渲染（只读会话没有删除能力）。
  final VoidCallback? onTrash;

  /// 相册入口。
  final VoidCallback? onAlbums;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 8, WtSpace.page, 12),
      child: Row(
        children: <Widget>[
          const Expanded(
            child: Text(
              '云图库',
              style: TextStyle(
                fontSize: 25,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.25,
                color: WtColors.ink,
              ),
            ),
          ),
          _RoundIconButton(icon: Icons.tune, onTap: onFilter),
          const SizedBox(width: 8),
          if (onAlbums != null) ...<Widget>[
            _RoundIconButton(
              icon: Icons.photo_album_outlined,
              onTap: onAlbums!,
            ),
            const SizedBox(width: 8),
          ],
          if (onTrash != null) ...<Widget>[
            _RoundIconButton(icon: Icons.delete_outline, onTap: onTrash!),
            const SizedBox(width: 8),
          ],
          _RoundIconButton(icon: Icons.pie_chart_outline, onTap: onUsage),
        ],
      ),
    );
  }
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: WtColors.card,
      borderRadius: BorderRadius.circular(WtRadius.r2),
      child: InkWell(
        borderRadius: BorderRadius.circular(WtRadius.r2),
        onTap: onTap,
        child: SizedBox(
          width: 34,
          height: 34,
          child: Icon(icon, size: 18, color: WtColors.ink2),
        ),
      ),
    );
  }
}

/// 「已加密备份」状态卡：备份状态先于容量（UI v1.6 顶部常驻）。
class _BackupCard extends StatelessWidget {
  const _BackupCard({
    required this.backedUp,
    required this.total,
    required this.pending,
    required this.waitingUnlock,
  });

  final int backedUp;
  final int total;
  final int pending;
  final int waitingUnlock;

  @override
  Widget build(BuildContext context) {
    final ratio = total <= 0 ? 0.0 : (backedUp / total).clamp(0.0, 1.0);
    return Container(
      padding: const EdgeInsets.fromLTRB(15, 14, 15, 15),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: WtRadius.card,
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0D1B1917),
            blurRadius: 2,
            offset: Offset(0, 1),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(
                  color: WtColors.sage,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              const Text(
                '已加密备份',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: WtColors.sage,
                ),
              ),
              const Spacer(),
              Text(
                pending == 0 ? '全部已备份' : '$pending 张待备份',
                style: const TextStyle(fontSize: 11, color: WtColors.ink3),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: <Widget>[
              const Text(
                '已备份',
                style: TextStyle(fontSize: 12, color: WtColors.ink2),
              ),
              const SizedBox(width: 5),
              Text(
                formatCount(backedUp),
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                  letterSpacing: -0.2,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '/ 共 ${formatCount(total)} 张',
                style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
              ),
            ],
          ),
          const SizedBox(height: 9),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 4,
              backgroundColor: WtColors.sand,
              valueColor: const AlwaysStoppedAnimation<Color>(WtColors.ink),
            ),
          ),
          if (pending > 0) ...<Widget>[
            const SizedBox(height: 9),
            Text(
              waitingUnlock > 0
                  ? '$pending 张待备份 · 其中 $waitingUnlock 张等待解锁后继续'
                  : '$pending 张待备份，连上 Wi-Fi 会自动继续',
              style: const TextStyle(fontSize: 11, color: WtColors.clay),
            ),
          ],
        ],
      ),
    );
  }
}

/// 未解锁提示：宫格画的是占位块，这里给出唯一的下一条动作。
class _UnlockBanner extends StatelessWidget {
  const _UnlockBanner({required this.onUnlock});

  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: WtColors.noticeBg,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        border: Border.all(color: WtColors.line),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.lock_outline, size: 15, color: WtColors.ink2),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              '解锁后就能看到缩略图、下载原图',
              style: TextStyle(fontSize: 12, color: WtColors.ink2),
            ),
          ),
          TextButton(
            onPressed: onUnlock,
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('解锁', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }
}

/// 设备筛选 chips（横向滚动）。
class _DeviceChips extends StatelessWidget {
  const _DeviceChips({
    required this.devices,
    required this.active,
    required this.onSelect,
  });

  final List<DeviceSummary> devices;
  final String? active;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 32,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: <Widget>[
          _chip(
            '全部设备',
            active == null || active!.isEmpty,
            () => onSelect(null),
          ),
          for (final device in devices)
            _chip(
              _deviceLabel(device),
              active == device.deviceId,
              () => onSelect(device.deviceId),
            ),
        ],
      ),
    );
  }

  Widget _chip(String label, bool selected, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Material(
        color: selected ? WtColors.ink : WtColors.card,
        borderRadius: WtRadius.chip,
        child: InkWell(
          borderRadius: WtRadius.chip,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: selected ? WtColors.paper : WtColors.ink2,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 设备名由用户在「我的」里命名；没有命名的用短 ID 兜底，不猜机型。
  String _deviceLabel(DeviceSummary device) {
    final id = device.deviceId;
    return id.length <= 6 ? '设备 $id' : '设备 ${id.substring(0, 6)}';
  }
}

/// 本机还没传完的一格（同一张照片可能有多档，只要有一档在队列里就显示待备份）。
class _PendingTile extends StatelessWidget {
  const _PendingTile({required this.pending});

  final PendingUpload pending;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: WtRadius.tile,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          const ColoredBox(color: WtColors.sand),
          Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                value: pending.waitingUnlock
                    ? null
                    : (pending.progress <= 0 ? null : pending.progress),
                color: WtColors.ink3,
                backgroundColor: WtColors.sand2,
              ),
            ),
          ),
          Positioned(
            left: 5,
            bottom: 5,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              decoration: BoxDecoration(
                color: WtColors.clay,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                pending.label,
                style: const TextStyle(
                  fontSize: 9,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: WtColors.noticeBg,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        border: Border.all(color: WtColors.line),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.info_outline, size: 16, color: WtColors.clay),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(fontSize: 12, color: WtColors.ink2),
            ),
          ),
          TextButton(
            onPressed: () => onRetry(),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('重试', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

/// 空态：只给库内的两条下一步（UI v1.6 第 08 屏的文案）。
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onReload});

  final Future<void> Function() onReload;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 60, WtSpace.page, 40),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Container(
            width: 56,
            height: 56,
            decoration: const BoxDecoration(
              color: WtColors.sand,
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.add, color: WtColors.ink2),
          ),
          const SizedBox(height: 18),
          const Text(
            '这里还很安静',
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: WtColors.ink,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            '从手机里选几张照片，把日子慢慢放进来。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: WtColors.ink3, height: 1.7),
          ),
          const SizedBox(height: 18),
          TextButton(
            onPressed: () => onReload(),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink2),
            child: const Text('刷新看看', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

/// 日期头的文案：今天 / 昨天 / M 月 d 日。
String _dayLabel(String day) {
  final parsed = DateTime.tryParse(day);
  if (parsed == null) return day;
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final target = DateTime(parsed.year, parsed.month, parsed.day);
  final diff = today.difference(target).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '昨天';
  return '${parsed.month} 月 ${parsed.day} 日';
}

/// 日期头右侧的口径：「12 张 · 10 已备份 · 2 待备份」。
String _sectionSummary(int count, int backedUp, int pending) {
  if (pending <= 0) return '$count 张 · 全部已备份';
  return '$count 张 · $backedUp 已备份 · $pending 待备份';
}
