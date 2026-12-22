import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../../core/albums/password.dart';
import '../../core/download/media_service.dart';
import '../../core/library/models.dart';
import '../gallery/asset_tile.dart';
import '../theme.dart';
import 'album_password_sheet.dart';
import 'album_story_page.dart';
import 'members_page.dart';
import 'story_edit_sheet.dart';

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
    storyIdFactory: widget.controller.albumIdFactory,
    // 口令的 Argon2id / HMAC 与 AK 信封都用同一份 libsodium。
    passwordCrypto: AlbumPasswordCrypto(
      sodium: widget.controller.crypto.sodium,
    ),
  );
  final ScrollController _scroll = ScrollController();

  /// 多选（移出相册）。
  bool _selecting = false;
  final Set<String> _selected = <String>{};

  /// 口令框是否已自动弹过（避免失败后每次刷新都弹一遍）。
  bool _askedPassword = false;
  bool _askingPassword = false;

  /// 视图：时间线（故事 + 散片）或宫格（整册）。
  bool _timeline = true;

  AlbumsController get _parent => widget.controller;

  @override
  void initState() {
    super.initState();
    _detail.addListener(_onChanged);
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _detail.loadFirst();
      _detail.loadTimeline();
      // 所有者要知道"现在有没有口令"，才能把入口画成"设置"还是"已开启"。
      if (_album.isOwner) _detail.loadPasswordInfo();
    });
  }

  @override
  void dispose() {
    _detail.removeListener(_onChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    _maybeAskPassword();
  }

  /// 服务端要求口令时自动弹一次输入框（过期与首次进入都走这里）。
  void _maybeAskPassword() {
    if (!_detail.passwordRequired || _askingPassword || _askedPassword) return;
    _askedPassword = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        _askingPassword = false;
        return;
      }
      await _askPassword();
    });
  }

  Future<void> _askPassword() async {
    if (_askingPassword) return;
    _askingPassword = true;
    final ok = await showAlbumPasswordUnlockSheet(context, _detail);
    _askingPassword = false;
    if (!mounted) return;
    if (ok) {
      // 重新拿到令牌：下次过期还能再自动弹一次。
      _askedPassword = false;
      // 之前因 401 取图失败的照片会被负缓存，清一次让它们重试。
      widget.media?.clear();
      setState(() {});
    }
  }

  /// 所有者：设置 / 修改 / 关闭访问口令。
  Future<void> _openPasswordSettings() async {
    final changed = await showAlbumPasswordSettingsSheet(context, _detail);
    if (!mounted) return;
    if (!changed) return;
    _askedPassword = false;
    // 设/清口令后令牌与取图结果都变了，清一次缩略图缓存。
    widget.media?.clear();
    setState(() {});
    _toast(
      _detail.password?.enabled == true
          ? '访问口令已开启：你和成员都要输一次，30 分钟内有效'
          : '访问口令已关闭，成员直接可看',
    );
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels < position.maxScrollExtent - 400) return;
    if (_timeline) {
      _detail.loadMoreStories();
      _detail.loadMoreLoose();
    } else {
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
              tooltip: _timeline ? '切换到宫格' : '切换到时间线',
              onPressed: () => setState(() => _timeline = !_timeline),
              icon: Icon(
                _timeline ? Icons.grid_view_outlined : Icons.timeline,
                size: 20,
              ),
            ),
          if (!_album.isTrashed)
            IconButton(
              tooltip: '成员与权限',
              onPressed: _openMembers,
              icon: const Icon(Icons.people_outline, size: 20),
            ),
          if (_album.isOwner && !_album.isTrashed)
            IconButton(
              tooltip: (_detail.password?.enabled ?? false)
                  ? '访问口令已开启'
                  : '设置访问口令',
              onPressed: _openPasswordSettings,
              icon: Icon(
                (_detail.password?.enabled ?? false)
                    ? Icons.lock_outline
                    : Icons.lock_open_outlined,
                size: 20,
              ),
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
            Expanded(
              child: _detail.passwordRequired
                  ? _passwordGate()
                  : _album.isTrashed || !_timeline
                  ? _buildBody()
                  : _timelineBody(),
            ),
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
                  : (_detail.password?.enabled ?? false)
                  ? '已设访问口令 · 解开后 30 分钟有效'
                  : '相册只做归组，删册不会删照片',
              style: TextStyle(
                fontSize: 11.5,
                color: _album.isTrashed ? WtColors.clay : WtColors.ink3,
              ),
            ),
          ),
          if (_album.role != 'view' && !_album.isTrashed)
            TextButton(
              onPressed: (_detail.isEmpty && _detail.loose.items.isEmpty)
                  ? null
                  : _toggleSelecting,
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

  /// 口令门：没令牌或 30 分钟过期时挡住内容，输入正确才放行。
  Widget _passwordGate() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Icon(Icons.lock_outline, size: 28, color: WtColors.ink2),
            const SizedBox(height: 14),
            const Text(
              '这个相册设了访问口令',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '输入后 30 分钟内都能看；过期再输一次就好。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11.5,
                color: WtColors.ink3,
                height: 1.7,
              ),
            ),
            const SizedBox(height: 18),
            FilledButton(
              onPressed: _askPassword,
              style: FilledButton.styleFrom(
                backgroundColor: WtColors.ink,
                foregroundColor: WtColors.paper,
                minimumSize: const Size(160, 44),
                shape: const RoundedRectangleBorder(
                  borderRadius: WtRadius.chip,
                ),
              ),
              child: const Text('输入口令', style: TextStyle(fontSize: 13.5)),
            ),
          ],
        ),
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
            // view 成员只读：没有编辑入口；upload 成员可以整理自己的照片。
            if (_album.role == 'view' || _album.isTrashed) return;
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

  /// 时间线视图：故事卡（按年份分组）+ 散片区（独立游标）。
  Widget _timelineBody() {
    final stories = _detail.stories;
    final loose = _detail.loose;
    if (_detail.storiesLoading && stories.isEmpty && loose.items.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: WtColors.ink),
      );
    }
    if (_detail.storiesError != null &&
        stories.isEmpty &&
        loose.items.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              _detail.storiesError!,
              style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _detail.loadTimeline,
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }

    final canWrite = _album.role != 'view';
    final children = <Widget>[];
    if (canWrite) {
      children.add(_newStoryCard());
    }
    if (stories.isEmpty) {
      children.add(
        const Padding(
          padding: EdgeInsets.fromLTRB(2, 6, 2, 10),
          child: Text(
            '还没有故事。故事只是一个日期分组，不会搬动任何照片。',
            style: TextStyle(fontSize: 11.5, color: WtColors.ink3),
          ),
        ),
      );
    }
    String? year;
    for (final story in stories) {
      if (story.yearLabel != year) {
        year = story.yearLabel;
        children.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 14, 2, 8),
            child: Text(
              '$year 年',
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: WtColors.ink2,
              ),
            ),
          ),
        );
      }
      children.add(_storyCard(story));
    }
    if (_detail.storiesHasMore) {
      children.add(
        Center(
          child: TextButton(
            onPressed: _detail.loadMoreStories,
            style: TextButton.styleFrom(foregroundColor: WtColors.ink3),
            child: Text(
              _detail.storiesLoadingMore ? '加载中…' : '看更早的故事',
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
        ),
      );
    }

    children.add(
      Padding(
        padding: const EdgeInsets.fromLTRB(2, 20, 2, 8),
        child: Row(
          children: <Widget>[
            const Text(
              '散片',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: WtColors.ink2,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              loose.items.isEmpty
                  ? '没有未归入故事的照片'
                  : '${loose.totalCount} 张还没归入故事',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ],
        ),
      ),
    );
    if (loose.items.isNotEmpty) {
      children.add(
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            crossAxisSpacing: 6,
            mainAxisSpacing: 6,
          ),
          itemCount: loose.items.length,
          itemBuilder: (context, index) {
            final entry = loose.items[index];
            return AssetTile(
              key: ValueKey<String>(entry.assetId),
              asset: _asAsset(entry),
              media: widget.media,
              fileKey: _detail.fkOf(entry),
              albumId: _album.albumId,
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
                if (!canWrite) return;
                setState(() {
                  _selecting = true;
                  _selected.add(entry.assetId);
                });
              },
            );
          },
        ),
      );
    }
    if (_detail.looseLoadingMore) {
      children.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Center(
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: WtColors.ink3,
              ),
            ),
          ),
        ),
      );
    }
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 28),
      children: children,
    );
  }

  /// "新建故事"入口：只有两个字段，没有地点/结束时间/封面上传。
  Widget _newStoryCard() {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: InkWell(
        onTap: _createStory,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            color: WtColors.card,
            borderRadius: BorderRadius.circular(WtRadius.r3),
            border: Border.all(color: WtColors.line),
          ),
          child: Row(
            children: <Widget>[
              const Icon(Icons.add, size: 18, color: WtColors.ink2),
              const SizedBox(width: 8),
              const Text(
                '新建故事',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                ),
              ),
              const Spacer(),
              Text(
                '只需要一个日期',
                style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _storyCard(AlbumStory story) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: () => _openStory(story),
        borderRadius: BorderRadius.circular(WtRadius.r3),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: WtColors.card,
            borderRadius: BorderRadius.circular(WtRadius.r3),
            border: Border.all(color: WtColors.line),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: WtColors.sand2,
                  borderRadius: BorderRadius.circular(WtRadius.r2),
                ),
                alignment: Alignment.center,
                child: Text(
                  '${story.itemCount}',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: WtColors.ink2,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      _detail.storyTitle(story),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: WtColors.ink,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${story.storyDate} · ${story.itemCount} 张',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: WtColors.ink3,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, size: 18, color: WtColors.ink3),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _createStory() async {
    final draft = await showStoryEditSheet(context);
    if (draft == null || !mounted) return;
    final story = await _detail.createStory(
      title: draft.title,
      storyDate: draft.storyDate,
    );
    if (!mounted) return;
    _toast(
      story == null
          ? (_detail.storiesError ?? '建故事失败，请稍后重试')
          : '故事建好了，长按照片选「归入故事」就能放进来',
    );
  }

  Future<void> _openStory(AlbumStory story) async {
    final detached = await Navigator.of(context).push<int>(
      MaterialPageRoute<int>(
        builder: (_) => AlbumStoryPage(
          api: _parent.api,
          crypto: _parent.crypto,
          albumId: _album.albumId,
          story: story,
          media: widget.media,
        ),
      ),
    );
    if (!mounted) return;
    await _detail.loadTimeline();
    await _detail.loadFirst();
    if (detached != null && detached > 0) {
      _toast('故事已删除，$detached 张照片回到散片区');
    }
  }

  /// 归入 / 移出故事：手上有故事就选一个，没有就提示先建。
  Future<void> _assignSelectedToStory() async {
    final ids = _selected.toList(growable: false);
    if (ids.isEmpty) return;
    final stories = _detail.stories;
    final choice = await showModalBottomSheet<Object>(
      context: context,
      backgroundColor: WtColors.paper,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Padding(
              padding: EdgeInsets.fromLTRB(WtSpace.page, 16, WtSpace.page, 6),
              child: Text(
                '归入故事',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                ),
              ),
            ),
            if (stories.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(WtSpace.page, 6, WtSpace.page, 12),
                child: Text(
                  '这个相册还没有故事，先建一个再归入',
                  style: TextStyle(fontSize: 12.5, color: WtColors.ink3),
                ),
              ),
            for (final story in stories)
              ListTile(
                title: Text(
                  _detail.storyTitle(story),
                  style: const TextStyle(fontSize: 14, color: WtColors.ink),
                ),
                subtitle: Text(
                  '${story.storyDate} · ${story.itemCount} 张',
                  style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                ),
                onTap: () => Navigator.of(sheetContext).pop(story),
              ),
            const Divider(height: 1, color: WtColors.line),
            ListTile(
              title: const Text(
                '移出故事（回到散片区）',
                style: TextStyle(fontSize: 13.5, color: WtColors.ink2),
              ),
              onTap: () => Navigator.of(sheetContext).pop('__none__'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final storyId = choice is AlbumStory ? choice.storyId : '';
    final moved = await _detail.assignItems(storyId, ids);
    if (!mounted) return;
    if (moved == 0 && _detail.storiesError != null) {
      _toast(_detail.storiesError!);
      return;
    }
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    await _detail.loadTimeline();
    await _detail.loadFirst();
    _toast(storyId.isEmpty ? '已移回散片区' : '已归入故事');
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message, style: const TextStyle(fontSize: 12.5))),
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
              '已选 ${_selected.length} 张 · 只改归组关系，照片还在云图库',
              style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
          ),
          TextButton(
            onPressed: _selected.isEmpty ? null : _assignSelectedToStory,
            style: TextButton.styleFrom(foregroundColor: WtColors.ink2),
            child: const Text('归入故事', style: TextStyle(fontSize: 13)),
          ),
          const SizedBox(width: 6),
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
    await _detail.loadTimeline();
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
    final messenger = ScaffoldMessenger.of(context);
    final ok = await _parent.restore(_album.albumId);
    if (!mounted) return;
    if (ok) {
      await _detail.loadFirst();
      if (!mounted) return;
    }
    messenger.showSnackBar(
      SnackBar(content: Text(ok ? '已恢复相册' : '恢复失败，请稍后重试')),
    );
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
