import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../../core/download/media_service.dart';
import '../../core/library/models.dart';
import '../gallery/asset_tile.dart';
import '../theme.dart';
import 'members_page.dart';

/// 相册内时间线（UI v1.6 第 06 屏）：按天分组的宫格。
///
/// 与云图库宫格同源：缩略图仍来自解密缓存，角标仍是真实的备份状态。
/// 这里的删除只有两种粒度：移出相册（只删引用）与删除相册（进回收站）。
class AlbumDetailPage extends StatefulWidget {
  const AlbumDetailPage({
    super.key,
    required this.controller,
    required this.album,
    this.media,
  });

  final AlbumsController controller;
  final Album album;
  final LibraryMediaService? media;

  @override
  State<AlbumDetailPage> createState() => _AlbumDetailPageState();
}

class _AlbumDetailPageState extends State<AlbumDetailPage> {
  late final AlbumDetailController _detail = AlbumDetailController(
    api: widget.controller.api,
    crypto: widget.controller.crypto,
    albumId: widget.album.albumId,
  );
  final ScrollController _scroll = ScrollController();

  /// 多选（移出相册）。
  bool _selecting = false;
  final Set<String> _selected = <String>{};

  AlbumsController get _parent => widget.controller;

  @override
  void initState() {
    super.initState();
    _detail.addListener(_onChanged);
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _detail.loadFirst());
  }

  @override
  void dispose() {
    _detail.removeListener(_onChanged);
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
      _detail.loadMore();
    }
  }

  /// 成员与权限：邀请、改权限、移出（移出=换锁，走 rekey）。
  Future<void> _openMembers() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => MembersPage(controller: _parent, album: _album),
      ),
    );
    if (!mounted) return;
    await _detail.loadFirst();
  }

  Album get _album => _detail.album ?? widget.album;

  @override
  Widget build(BuildContext context) {
    final title = _detail.name.isEmpty ? '已加密的相册' : _detail.name;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: <Widget>[
          if (!_album.isTrashed)
            IconButton(
              tooltip: '成员与权限',
              onPressed: _openMembers,
              icon: const Icon(Icons.people_outline, size: 20),
            ),
          if (_album.isOwner && !_album.isTrashed)
            IconButton(
              tooltip: '删除相册',
              onPressed: _selecting ? null : _trashAlbum,
              icon: const Icon(Icons.delete_outline, size: 20),
            ),
          if (_album.isTrashed) ...<Widget>[
            TextButton(
              onPressed: _restoreAlbum,
              style: TextButton.styleFrom(foregroundColor: WtColors.sage),
              child: const Text('恢复', style: TextStyle(fontSize: 13)),
            ),
            TextButton(
              onPressed: _purgeAlbum,
              style: TextButton.styleFrom(foregroundColor: WtColors.clay),
              child: const Text('彻底删除', style: TextStyle(fontSize: 13)),
            ),
          ],
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            _header(),
            Expanded(child: _buildBody()),
            if (_selecting) _selectionBar(),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 6, WtSpace.page, 10),
      child: Row(
        children: <Widget>[
          Text(
            '${_detail.totalCount} 张',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: WtColors.ink,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _album.isTrashed
                  ? '在回收站里 · ${_album.countdownLabel}'
                  : '相册只做归组，删册不会删照片',
              style: TextStyle(
                fontSize: 11.5,
                color: _album.isTrashed ? WtColors.clay : WtColors.ink3,
              ),
            ),
          ),
          if (_album.isOwner && !_album.isTrashed)
            TextButton(
              onPressed: _detail.isEmpty ? null : _toggleSelecting,
              style: TextButton.styleFrom(
                foregroundColor: WtColors.ink,
                minimumSize: const Size(44, 30),
                padding: EdgeInsets.zero,
              ),
              child: Text(
                _selecting ? '取消' : '移出',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_detail.isLoading && _detail.items.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: WtColors.ink),
      );
    }
    if (_detail.error != null && _detail.items.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              _detail.error!,
              style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _detail.loadFirst,
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_detail.isEmpty) {
      return const Center(
        child: Text(
          '这个相册还是空的',
          style: TextStyle(fontSize: 13, color: WtColors.ink3),
        ),
      );
    }

    // 按天分组：条目已按拍摄时间倒序，遇到新的一天就插一个标题。
    final children = <Widget>[];
    String? currentDay;
    for (final entry in _detail.items) {
      if (entry.takenDay != currentDay) {
        currentDay = entry.takenDay;
        children.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 14, 2, 8),
            child: Text(
              _dayLabel(entry.takenDay),
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: WtColors.ink2,
              ),
            ),
          ),
        );
      }
      children.add(
        AssetTile(
          key: ValueKey<String>(entry.assetId),
          asset: _asAsset(entry),
          media: widget.media,
          // 共享相册里别人的照片：用条目自己的 epoch 解开 wrappedFk 才拿得到素材钥匙。
          fileKey: _detail.fkOf(entry),
          selectionMode: _selecting,
          selected: _selected.contains(entry.assetId),
          onTap: () {
            if (!_selecting) return;
            setState(() {
              if (!_selected.remove(entry.assetId)) {
                _selected.add(entry.assetId);
              }
            });
          },
          onLongPress: () {
            if (!_album.isOwner || _album.isTrashed) return;
            setState(() {
              _selecting = true;
              _selected.add(entry.assetId);
            });
          },
        ),
      );
    }

    return GridView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 6,
        mainAxisSpacing: 6,
      ),
      children: children,
    );
  }

  Widget _selectionBar() {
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
              '已选 ${_selected.length} 张 · 只移出相册，照片还在云图库',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ),
          FilledButton(
            onPressed: _selected.isEmpty ? null : _removeSelected,
            style: FilledButton.styleFrom(
              backgroundColor: WtColors.ink,
              foregroundColor: WtColors.paper,
              disabledBackgroundColor: WtColors.sand2,
              disabledForegroundColor: WtColors.ink3,
              shape: const RoundedRectangleBorder(borderRadius: WtRadius.chip),
            ),
            child: const Text('移出相册', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }

  void _toggleSelecting() {
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  Future<void> _removeSelected() async {
    final removed = await _detail.removeItems(_selected.toList());
    if (!mounted) return;
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(removed > 0 ? '已移出 $removed 张（照片仍在云图库）' : '移出失败，请稍后重试'),
      ),
    );
    await _parent.load();
  }

  Future<void> _trashAlbum() async {
    final confirmed = await _confirm(
      title: '删除这个相册？',
      body: '只删除归组关系，照片仍在云图库；30 天内可恢复，已分享的链接会立即失效。',
      confirmText: '删除相册',
    );
    if (confirmed != true) return;
    final ok = await _parent.trash(_album.albumId);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_parent.error ?? '删除失败，请稍后重试')));
    }
  }

  Future<void> _restoreAlbum() async {
    final ok = await _parent.restore(_album.albumId);
    if (!mounted) return;
    if (ok) {
      await _detail.loadFirst();
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(ok ? '已恢复相册' : '恢复失败，请稍后重试')));
  }

  Future<void> _purgeAlbum() async {
    final confirmed = await _confirm(
      title: '彻底删除这个相册？',
      body: '相册与它的归组关系会被永久删除，无法恢复。照片仍在云图库。',
      confirmText: '彻底删除',
    );
    if (confirmed != true) return;
    final ok = await _detail.purge();
    if (!mounted) return;
    if (ok) {
      await _parent.load();
      if (mounted) Navigator.of(context).pop();
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_detail.error ?? '删除失败，请稍后重试')));
    }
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
          style: const TextStyle(
            fontSize: 13,
            color: WtColors.ink2,
            height: 1.7,
          ),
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

  /// 相册条目 → 云图库读模型（缩略图服务只认识后者）。
  LibraryAsset _asAsset(AlbumEntry entry) => LibraryAsset(
    assetId: entry.assetId,
    mediaType: entry.mediaType,
    source: entry.source,
    takenDay: entry.takenDay,
    dedupeTag: entry.dedupeTag,
    hashAlg: 'blake3-256-1',
    verifyState: entry.verifyState,
    ciphertextSize: entry.ciphertextSize,
    takenAt: entry.takenAt,
    variants: entry.variants,
    resourceRoles: entry.resourceRoles,
  );

  String _dayLabel(String day) {
    final parsed = DateTime.tryParse(day);
    if (parsed == null) return day;
    return '${parsed.year} 年 ${parsed.month} 月 ${parsed.day} 日';
  }
}
