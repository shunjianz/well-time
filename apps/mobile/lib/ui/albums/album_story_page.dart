import 'package:flutter/material.dart';

import '../../core/albums/album_crypto.dart';
import '../../core/albums/api.dart';
import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../../core/download/media_service.dart';
import '../../core/library/api.dart' show ApiException;
import '../../core/library/models.dart';
import '../gallery/asset_tile.dart';
import '../theme.dart';
import 'story_edit_sheet.dart';

/// 故事详情（UI v1.6）：标题（没起名就是日期）、日期、张数 + 60 张/页的宫格。
///
/// 页面上只有三件能做的事：看照片、编辑（日期/标题）、删故事。
/// 删故事只解散分组，照片回散片区，不会删任何照片。
class AlbumStoryPage extends StatefulWidget {
  const AlbumStoryPage({
    super.key,
    required this.api,
    required this.crypto,
    required this.albumId,
    required this.story,
    this.media,
  });

  final AlbumsApi api;
  final AlbumCrypto crypto;
  final String albumId;
  final AlbumStory story;
  final LibraryMediaService? media;

  @override
  State<AlbumStoryPage> createState() => _AlbumStoryPageState();
}

class _AlbumStoryPageState extends State<AlbumStoryPage> {
  late final AlbumStoryController _story = AlbumStoryController(
    api: widget.api,
    crypto: widget.crypto,
    albumId: widget.albumId,
    storyId: widget.story.storyId,
    initialStory: widget.story,
  );
  final ScrollController _scroll = ScrollController();

  /// 多选（移出故事 = 回散片）。
  bool _selecting = false;
  final Set<String> _selected = <String>{};
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _story.addListener(_onChanged);
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _story.loadFirst());
  }

  @override
  void dispose() {
    _story.removeListener(_onChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 400) {
      _story.loadMore();
    }
  }

  AlbumStory? get _current => _story.story;

  Future<void> _edit() async {
    final story = _current;
    if (story == null) return;
    final draft = await showStoryEditSheet(
      context,
      story: story,
      currentTitle: story.hasTitle ? _story.title : '',
    );
    if (draft == null || !mounted) return;
    // 空标题 = 清空（服务端收空串即"没起名"）；非空要现解 AK 才能加密。
    String? titleCt = '';
    if (draft.title.isNotEmpty) {
      titleCt = _story.encryptTitle(draft.title);
      if (titleCt == null) {
        _toast('解锁后才能改标题');
        return;
      }
    }
    setState(() => _busy = true);
    try {
      await widget.api.updateStory(
        widget.albumId,
        story.storyId,
        storyDate: draft.storyDate,
        titleCt: titleCt,
      );
      await _story.loadFirst();
    } on ApiException catch (e) {
      _toast(describe(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final story = _current;
    if (story == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        title: const Text('删除这个故事？', style: TextStyle(fontSize: 16)),
        content: Text(
          '只会解散这个分组，${story.itemCount} 张照片会回到散片区，'
          '云图库里的照片一张都不会少。',
          style: const TextStyle(fontSize: 13, color: WtColors.ink2),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('算了', style: TextStyle(color: WtColors.ink3)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除', style: TextStyle(color: WtColors.clay)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final detached = await widget.api.deleteStory(
        widget.albumId,
        story.storyId,
      );
      if (!mounted) return;
      Navigator.of(context).pop<int>(detached);
    } on ApiException catch (e) {
      setState(() => _busy = false);
      _toast(describe(e));
    }
  }

  Future<void> _removeFromStory() async {
    if (_selected.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.api.assignStory(
        widget.albumId,
        storyId: '',
        assetIds: _selected.toList(growable: false),
      );
      if (!mounted) return;
      _selected.clear();
      _selecting = false;
      await _story.loadFirst();
      _toast('已移回散片区');
    } on ApiException catch (e) {
      _toast(describe(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message, style: const TextStyle(fontSize: 12.5))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final story = _current;
    final canEdit = story?.canEdit ?? false;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _story.title.isEmpty ? '故事' : _story.title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: <Widget>[
          if (canEdit && story != null)
            PopupMenuButton<String>(
              tooltip: '故事设置',
              icon: const Icon(Icons.more_horiz, size: 20),
              onSelected: (value) {
                if (value == 'edit') _edit();
                if (value == 'delete') _delete();
              },
              itemBuilder: (_) => const <PopupMenuEntry<String>>[
                PopupMenuItem<String>(value: 'edit', child: Text('编辑日期与标题')),
                PopupMenuItem<String>(value: 'delete', child: Text('删除故事')),
              ],
            ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            _header(story),
            if (_busy) const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _body(story)),
            if (_selecting) _selectionBar(),
          ],
        ),
      ),
    );
  }

  Widget _header(AlbumStory? story) {
    final count = story?.itemCount ?? _story.totalCount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 4, WtSpace.page, 10),
      child: Row(
        children: <Widget>[
          Text(
            story == null ? '' : _fullDate(story.storyDate),
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: WtColors.ink,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$count 张 · 删故事不删照片',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ),
          if ((story?.canEdit ?? false) && _story.items.isNotEmpty)
            TextButton(
              onPressed: () => setState(() {
                _selecting = !_selecting;
                if (!_selecting) _selected.clear();
              }),
              style: TextButton.styleFrom(
                foregroundColor: WtColors.ink,
                minimumSize: const Size(44, 30),
                padding: EdgeInsets.zero,
              ),
              child: Text(
                _selecting ? '取消' : '移出故事',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
        ],
      ),
    );
  }

  Widget _body(AlbumStory? story) {
    if (_story.isLoading && _story.items.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: WtColors.ink),
      );
    }
    if (_story.error != null && _story.items.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              _story.error!,
              style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _story.loadFirst,
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_story.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              const Icon(
                Icons.photo_library_outlined,
                size: 28,
                color: WtColors.ink3,
              ),
              const SizedBox(height: 12),
              const Text(
                '这张故事卡还没有照片',
                style: TextStyle(fontSize: 13, color: WtColors.ink2),
              ),
              const SizedBox(height: 4),
              Text(
                '在相册里长按照片，选「归入故事」就能放进来',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
              ),
            ],
          ),
        ),
      );
    }
    return GridView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 6,
        mainAxisSpacing: 6,
      ),
      itemCount: _story.items.length,
      itemBuilder: (context, index) {
        final entry = _story.items[index];
        return AssetTile(
          key: ValueKey<String>(entry.assetId),
          asset: _asAsset(entry),
          media: widget.media,
          fileKey: _story.fkOf(entry),
          albumId: widget.albumId,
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
            if (!(story?.canEdit ?? false)) return;
            setState(() {
              _selecting = true;
              _selected.add(entry.assetId);
            });
          },
        );
      },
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
          Text(
            '已选 ${_selected.length} 张',
            style: const TextStyle(fontSize: 12.5, color: WtColors.ink2),
          ),
          const Spacer(),
          TextButton(
            onPressed: _selected.isEmpty || _busy ? null : _removeFromStory,
            style: TextButton.styleFrom(foregroundColor: WtColors.clay),
            child: const Text('移回散片区', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
    );
  }

  LibraryAsset _asAsset(AlbumEntry entry) => LibraryAsset(
    assetId: entry.assetId,
    mediaType: entry.mediaType,
    source: entry.source,
    takenAt: entry.takenAt,
    takenDay: entry.takenDay,
    dedupeTag: entry.dedupeTag,
    hashAlg: 'blake3-256-1',
    verifyState: entry.verifyState,
    ciphertextSize: entry.ciphertextSize,
    variants: entry.variants,
    resourceRoles: entry.resourceRoles,
  );

  static String _fullDate(String day) {
    final parts = day.split('-');
    if (parts.length != 3) return day;
    return '${parts[0]}年${int.tryParse(parts[1]) ?? parts[1]}月'
        '${int.tryParse(parts[2]) ?? parts[2]}日';
  }
}
