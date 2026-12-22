import 'package:flutter/material.dart';

import '../../core/library/controller.dart';
import '../../core/library/models.dart';
import '../../core/library/window.dart';
import '../theme.dart';
import '../usage/usage_page.dart';
import 'filter_sheet.dart';

/// 云图库（UI v1.6 第 00 屏）：顶部常驻备份状态，宫格按天分组，每张标「已备份 / 待备份」。
///
/// 数据全部来自 [LibraryController]：首屏、上拉分页、筛选、增量对账都在那一层，
/// 这里只负责把状态画出来。
class GalleryPage extends StatefulWidget {
  const GalleryPage({super.key, required this.controller});

  final LibraryController controller;

  @override
  State<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends State<GalleryPage> {
  final ScrollController _scroll = ScrollController();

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
            _TitleBar(
              onFilter: () => _openFilter(context),
              onUsage: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => UsagePage(controller: _controller),
                ),
              ),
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
        _grid(<Widget>[for (final asset in assets) _AssetTile(asset: asset)]),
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

/// 顶部标题栏：标题 + 筛选 + 容量入口。
class _TitleBar extends StatelessWidget {
  const _TitleBar({required this.onFilter, required this.onUsage});

  final VoidCallback onFilter;
  final VoidCallback onUsage;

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
                fontSize: 24,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
          ),
          _RoundIconButton(icon: Icons.tune, onTap: onFilter),
          const SizedBox(width: 8),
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

/// 宫格里的一张照片。缩略图需要解密与图像管线，Phase 0 先按 UI v1.6 的占位块呈现，
/// 角标与「已备份 / 待备份」是真实状态。
class _AssetTile extends StatelessWidget {
  const _AssetTile({required this.asset});

  final LibraryAsset asset;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: WtRadius.tile,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: _tileColors(asset.assetId),
              ),
            ),
          ),
          if (asset.isVideo)
            const Positioned(
              right: 6,
              top: 6,
              child: Icon(
                Icons.play_circle_fill,
                size: 16,
                color: Colors.white70,
              ),
            ),
          Positioned(
            left: 5,
            bottom: 5,
            child: _Badge(
              text: asset.isBackedUp ? '已备份' : '待备份',
              background: asset.isBackedUp
                  ? const Color(0x85141210)
                  : WtColors.clay,
            ),
          ),
        ],
      ),
    );
  }

  /// 占位色：用 assetId 的哈希稳定取色，同一张照片每次渲染颜色不变。
  List<Color> _tileColors(String assetId) {
    final seed = assetId.codeUnits.fold<int>(
      7,
      (acc, unit) => (acc * 31 + unit) & 0x7fffffff,
    );
    const palette = <Color>[
      Color(0xFFE7DFD2),
      Color(0xFFDED4C4),
      Color(0xFFE9E2D6),
      Color(0xFFD8CDBD),
      Color(0xFFE3D9C9),
      Color(0xFFCFC4B4),
    ];
    final a = palette[seed % palette.length];
    final b = palette[(seed ~/ 7) % palette.length];
    return <Color>[a, b];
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
            child: _Badge(text: pending.label, background: WtColors.clay),
          ),
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text, required this.background});

  final String text;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 4,
            height: 4,
            decoration: const BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 3),
          Text(
            text,
            style: const TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.w600,
              color: Colors.white,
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
