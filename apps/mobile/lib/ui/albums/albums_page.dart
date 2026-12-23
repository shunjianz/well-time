import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../../core/download/media_service.dart';
import '../theme.dart';
import 'album_detail_page.dart';

/// 相册列表（UI v1.6 第 05 屏）：我创建的 / 我加入的。
///
/// 相册是"容器"，不是"所有权"：卡片上的数字是引用条目数，删册不影响照片与配额。
/// 名字是密文，未解锁时显示「已加密的相册」，但仍然看得见张数与时间。
class AlbumsPage extends StatefulWidget {
  const AlbumsPage({
    super.key,
    required this.controller,
    this.media,
    this.embedded = false,
  });

  final AlbumsController controller;
  final LibraryMediaService? media;

  /// 作为底部 Tab 的一级页展示（标题用 v1.6 的 25px 大标题 + 一句说明，不带返回箭头）。
  final bool embedded;

  @override
  State<AlbumsPage> createState() => _AlbumsPageState();
}

class _AlbumsPageState extends State<AlbumsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);

  AlbumsController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _controller.load());
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _tabs.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// Tab 标题带数量（UI v1.6：「我创建的 · 3」），空列表时不显示 0。
  String _tabLabel(String name, int count) =>
      count > 0 ? '$name · $count' : name;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: widget.embedded ? 76 : kToolbarHeight,
        title: widget.embedded
            ? const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '相册',
                    style: TextStyle(
                      fontSize: 25,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.25,
                      height: 1.3,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    '把照片按故事收好，慢慢讲给在意的人。',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w400,
                      height: 1.5,
                      color: WtColors.ink3,
                    ),
                  ),
                ],
              )
            : const Text(
                '相册',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
        bottom: TabBar(
          controller: _tabs,
          indicatorColor: WtColors.ink,
          labelColor: WtColors.ink,
          unselectedLabelColor: WtColors.ink3,
          labelStyle: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
          unselectedLabelStyle: const TextStyle(fontSize: 13),
          tabs: <Widget>[
            Tab(text: _tabLabel('我创建的', _controller.created.length)),
            Tab(text: _tabLabel('我加入的', _controller.joined.length)),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _controller.isLoading ? null : _controller.load,
            icon: const Icon(Icons.refresh, size: 20),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _controller.isBusy ? null : () => _createAlbum(),
        backgroundColor: WtColors.ink,
        foregroundColor: WtColors.paper,
        icon: const Icon(Icons.add, size: 18),
        label: const Text('新建相册', style: TextStyle(fontSize: 13)),
      ),
      body: SafeArea(
        top: false,
        child: TabBarView(
          controller: _tabs,
          children: <Widget>[
            _buildList(_controller.created, owner: true),
            _buildJoined(),
          ],
        ),
      ),
    );
  }

  /// 「我加入的」：先列待接受的邀请，再列已加入的相册。
  Widget _buildJoined() {
    final invitations = _controller.invited;
    if (invitations.isEmpty) {
      return _buildList(_controller.joined, owner: false);
    }
    if (_controller.joined.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(WtSpace.page, 12, WtSpace.page, 96),
        children: <Widget>[
          ...invitations.map(_invitationCard),
          const SizedBox(height: 18),
          const Text(
            '接受之后，相册才会出现在这里；相册钥匙可能要等任意一位成员在线时补给你。',
            style: TextStyle(fontSize: 12, color: WtColors.ink3, height: 1.7),
          ),
        ],
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 12, WtSpace.page, 96),
      children: <Widget>[
        ...invitations.map(_invitationCard),
        const SizedBox(height: 18),
        ..._controller.joined.map(
          (album) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _AlbumCard(
              album: album,
              name: _controller.nameOf(album),
              onTap: () => _openAlbum(album),
            ),
          ),
        ),
      ],
    );
  }

  /// 待接受的邀请：名字还解不开（没有 AK），只显示"一本共享相册"+ 接受按钮。
  Widget _invitationCard(Album album) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: WtRadius.card,
        border: Border.all(color: WtColors.line2),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: WtColors.sand,
              borderRadius: WtRadius.tile,
            ),
            child: const Icon(
              Icons.mail_outline,
              size: 19,
              color: WtColors.ink2,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '有人邀请你加入一本共享相册',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  '相册名是加密的，接受之后才看得到 · ${album.itemCount} 张',
                  style: const TextStyle(fontSize: 11, color: WtColors.ink3),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: _controller.isBusy ? null : () => _acceptInvite(album),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('接受', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }

  Future<void> _acceptInvite(Album album) async {
    final accepted = await _controller.acceptInvite(album.albumId);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          accepted == null ? (_controller.error ?? '接受失败，请稍后重试') : '已加入相册',
        ),
      ),
    );
  }

  Widget _buildList(List<Album> albums, {required bool owner}) {
    if (_controller.isLoading && albums.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: WtColors.ink),
      );
    }
    if (_controller.error != null && albums.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              _controller.error!,
              style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _controller.load,
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (albums.isEmpty) {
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
              child: Icon(
                owner ? Icons.photo_album_outlined : Icons.group_outlined,
                color: WtColors.ink3,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              owner ? '还没有相册' : '还没有加入别人的相册',
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              owner ? '把同一段旅行的照片收进一个相册，删相册不会删照片。' : '收到邀请后，这里会列出别人分享给你的相册。',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12,
                color: WtColors.ink3,
                height: 1.7,
              ),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 12, WtSpace.page, 96),
      itemCount: albums.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final album = albums[index];
        return _AlbumCard(
          album: album,
          name: _controller.nameOf(album),
          onTap: () => _openAlbum(album),
          onLongPress: owner ? () => _albumActions(album) : null,
        );
      },
    );
  }

  Future<void> _createAlbum() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: const Text('新建相册'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(
            hintText: '例如：2026 年的秋天',
            counterText: '',
            border: UnderlineInputBorder(),
          ),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink2),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || !mounted) return;
    final album = await _controller.create(name);
    if (!mounted) return;
    if (album == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_controller.error ?? '创建失败，请稍后重试')),
      );
    }
  }

  Future<void> _albumActions(Album album) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: WtColors.paper,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(WtRadius.r4)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(
                Icons.delete_outline,
                size: 20,
                color: WtColors.clay,
              ),
              title: const Text(
                '删除相册',
                style: TextStyle(fontSize: 14, color: WtColors.clay),
              ),
              subtitle: const Text(
                '照片仍在云图库，30 天内可恢复',
                style: TextStyle(fontSize: 11.5, color: WtColors.ink3),
              ),
              onTap: () => Navigator.of(sheetContext).pop('trash'),
            ),
          ],
        ),
      ),
    );
    if (action == 'trash' && mounted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: WtColors.paper,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
          ),
          title: const Text('删除这个相册？'),
          content: const Text(
            '只删除相册里的归组关系，照片仍然在云图库里，也不会释放或占用配额。'
            '30 天内可以恢复，但已分享出去的链接会立即失效。',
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
              child: const Text('删除相册'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      final ok = await _controller.trash(album.albumId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(ok ? '已删除相册，照片仍在云图库' : '删除失败，请稍后重试')),
      );
    }
  }

  void _openAlbum(Album album) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AlbumDetailPage(
          controller: _controller,
          album: album,
          media: widget.media,
        ),
      ),
    );
  }
}

/// 相册卡片：名字（或"已加密的相册"）+ 条目数 + 状态。
class _AlbumCard extends StatelessWidget {
  const _AlbumCard({
    required this.album,
    required this.name,
    required this.onTap,
    this.onLongPress,
  });

  final Album album;
  final String name;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final title = name.isEmpty ? '已加密的相册' : name;
    return Material(
      color: WtColors.card,
      borderRadius: BorderRadius.circular(WtRadius.r3),
      child: InkWell(
        borderRadius: BorderRadius.circular(WtRadius.r3),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: <Widget>[
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: WtColors.sand,
                  borderRadius: BorderRadius.circular(WtRadius.r2),
                ),
                child: Icon(
                  name.isEmpty
                      ? Icons.lock_outline
                      : Icons.photo_album_outlined,
                  color: WtColors.ink3,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: WtColors.ink,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${album.itemCount} 张 · ${album.memberCount} 位成员'
                      '${album.isTrashed ? ' · ${album.countdownLabel}' : ''}',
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
}
