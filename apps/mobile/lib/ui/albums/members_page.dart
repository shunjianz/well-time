import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../theme.dart';

/// 成员与权限（UI v1.6 第 00 屏 · 一起看）。
///
/// 三件事在这里完成：邀请、改权限、移出。
/// 文案严格按架构口径：移出成员 = **他看不到之后新增的内容**，已经看过的收不回来。
class MembersPage extends StatefulWidget {
  const MembersPage({super.key, required this.controller, required this.album});

  final AlbumsController controller;
  final Album album;

  @override
  State<MembersPage> createState() => _MembersPageState();
}

class _MembersPageState extends State<MembersPage> {
  late final AlbumMembersController _members = AlbumMembersController(
    api: widget.controller.api,
    crypto: widget.controller.crypto,
    album: widget.album,
    onAlbumChanged: (_) => widget.controller.load(),
  );

  @override
  void initState() {
    super.initState();
    _members.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _members.load());
  }

  @override
  void dispose() {
    _members.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Album get _album => _members.album;

  @override
  Widget build(BuildContext context) {
    final title = _members.name.isEmpty ? '成员与权限' : _members.name;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '成员与权限',
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: WtColors.ink),
            child: const Text('完成', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: RefreshIndicator(
          color: WtColors.ink,
          onRefresh: _members.load,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              WtSpace.page,
              8,
              WtSpace.page,
              32,
            ),
            children: <Widget>[
              _summary(title),
              if (_members.canFillEnvelopes) ...<Widget>[
                const SizedBox(height: 12),
                _pendingKeyBanner(),
              ],
              if (_members.needsRotation && _members.isOwner) ...<Widget>[
                const SizedBox(height: 12),
                _rotationBanner(),
              ],
              if (_members.error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  _members.error!,
                  style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
                ),
              ],
              const SizedBox(height: 18),
              _sectionTitle('成员', '${_members.members.length} 人'),
              ..._members.members.map(_memberRow),
              if (_members.invitations.isNotEmpty) ...<Widget>[
                const SizedBox(height: 18),
                _sectionTitle('待接受', '${_members.invitations.length} 个邀请'),
                ..._members.invitations.map(_memberRow),
                const SizedBox(height: 8),
                const Text(
                  '邀请发出后不会打扰对方；他把邀请接受之后才会出现在成员里。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: WtColors.ink3,
                    height: 1.7,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              _aboutRemovalCard(),
              const SizedBox(height: 12),
              _roleCard(),
              if (_members.isOwner) ...<Widget>[
                const SizedBox(height: 20),
                _inviteButton(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(String title) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.circular(WtRadius.card),
        border: Border.all(color: WtColors.line),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: WtColors.sand,
              borderRadius: BorderRadius.circular(11),
            ),
            child: const Icon(
              Icons.photo_album_outlined,
              size: 20,
              color: WtColors.ink2,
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
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${_album.itemCount} 张照片 · ${_members.members.length} 位成员'
                  '${_members.invitations.isEmpty ? '' : ' · ${_members.invitations.length} 个邀请待接受'}',
                  style: const TextStyle(fontSize: 11.5, color: WtColors.ink3),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 有人接受了邀请但还没拿到钥匙：任一在线成员都能补（邀请者离线也不影响）。
  Widget _pendingKeyBanner() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.sand2,
        borderRadius: BorderRadius.circular(WtRadius.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '有成员还在等钥匙',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text(
            '他接受了邀请，但相册的钥匙还没配给他。你在线就可以帮忙补上，不必等邀请人。',
            style: TextStyle(fontSize: 11.5, color: WtColors.ink2, height: 1.7),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _members.isBusy
                  ? null
                  : () async {
                      final ok = await _members.fillPendingKeys();
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            ok ? '钥匙已补给对方' : (_members.error ?? '暂时补不了'),
                          ),
                        ),
                      );
                    },
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('帮他补上钥匙', style: TextStyle(fontSize: 12.5)),
            ),
          ),
        ],
      ),
    );
  }

  /// from_join 的新成员要等到下一代钥匙，只有创建者能推进。
  Widget _rotationBanner() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.sand2,
        borderRadius: BorderRadius.circular(WtRadius.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '需要换一代钥匙',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text(
            '这本相册的规则是「新成员只能看到加入之后的内容」，所以要换一把新钥匙。换完之前他看不到任何照片。',
            style: TextStyle(fontSize: 11.5, color: WtColors.ink2, height: 1.7),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _members.isBusy
                  ? null
                  : () async {
                      final ok = await _members.rotateKeys();
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            ok ? '已换新钥匙' : (_members.error ?? '换钥匙失败'),
                          ),
                        ),
                      );
                    },
              style: TextButton.styleFrom(foregroundColor: WtColors.ink),
              child: const Text('换新钥匙', style: TextStyle(fontSize: 12.5)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _memberRow(AlbumMember member) {
    final roleLabel = member.isOwner
        ? '创建者'
        : member.canUpload
        ? '可上传'
        : '可查看';
    final subtitle = member.isInvited
        ? '已邀请 · 等待接受 · $roleLabel'
        : member.isSelf
        ? '$roleLabel · 这是你'
        : '已加入 · $roleLabel';
    final manageable = _members.isOwner && !member.isOwner && !member.isSelf;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(
        onTap: manageable ? () => _openManageSheet(member) : null,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: WtColors.sand,
                  borderRadius: BorderRadius.circular(WtRadius.chip),
                ),
                child: Text(
                  member.isOwner ? '我' : member.userId.substring(0, 1),
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      member.isSelf ? '你' : '成员 · ${_shortId(member)}',
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11,
                        color: WtColors.ink3,
                      ),
                    ),
                  ],
                ),
              ),
              if (member.keyPending && !member.isInvited)
                Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: WtColors.sand2,
                    borderRadius: BorderRadius.circular(WtRadius.chip),
                  ),
                  child: const Text(
                    '等钥匙',
                    style: TextStyle(fontSize: 10, color: WtColors.ink2),
                  ),
                ),
              if (manageable)
                const Icon(Icons.more_horiz, size: 18, color: WtColors.ink3),
            ],
          ),
        ),
      ),
    );
  }

  void _openManageSheet(AlbumMember member) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: WtColors.paper,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(WtRadius.r4)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                WtSpace.page,
                18,
                WtSpace.page,
                8,
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '管理 · ${_shortId(member)}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    member.canUpload ? '可上传' : '可查看',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: WtColors.ink3,
                    ),
                  ),
                ],
              ),
            ),
            _roleTile(
              title: '可以一起加照片',
              subtitle: '能新建故事、上传照片，也能把照片加进别人的故事',
              selected: member.canUpload,
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await _members.changeRole(member, 'upload');
              },
            ),
            _roleTile(
              title: '只能看',
              subtitle: '只能浏览，不能再上传；已经上传的照片会留下',
              selected: member.isViewOnly,
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await _members.changeRole(member, 'view');
              },
            ),
            const Divider(height: 1, color: WtColors.line),
            ListTile(
              tileColor: Colors.transparent,
              leading: const Icon(
                Icons.person_remove_outlined,
                size: 20,
                color: WtColors.clay,
              ),
              title: const Text(
                '移出成员',
                style: TextStyle(fontSize: 13.5, color: WtColors.clay),
              ),
              subtitle: const Text(
                '他看不到这本相册之后新增的内容',
                style: TextStyle(fontSize: 11, color: WtColors.ink3),
              ),
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await _confirmRemove(member);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _roleTile({
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(WtSpace.page, 12, WtSpace.page, 12),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: 11,
                      color: WtColors.ink3,
                      height: 1.6,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 18,
              color: selected ? WtColors.ink : WtColors.ink3,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmRemove(AlbumMember member) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: WtColors.paper,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(WtRadius.r4)),
        ),
        title: Text('移出 ${_shortId(member)}？'),
        content: const Text(
          '他将看不到这本相册的新内容，也不能再上传。\n'
          '· 他放进来的照片仍然留在相册里\n'
          '· 照片不会从云图库删除，也不会释放云端空间\n'
          '· 已经看过的照片，技术上无法收回\n'
          '· 之后可以重新邀请他加入',
          style: TextStyle(fontSize: 12.5, color: WtColors.ink2, height: 1.75),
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
            child: const Text('移出成员'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final done = await _members.removeMember(member);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          done ? '已移出；他看不到之后新增的内容' : (_members.error ?? '移出失败，请稍后重试'),
        ),
      ),
    );
  }

  Widget _sectionTitle(String title, String trailing) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
      child: Row(
        children: <Widget>[
          Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          const Spacer(),
          Text(
            trailing,
            style: const TextStyle(fontSize: 11, color: WtColors.ink3),
          ),
        ],
      ),
    );
  }

  Widget _aboutRemovalCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.circular(WtRadius.card),
        border: Border.all(color: WtColors.line),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '关于移出成员',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          SizedBox(height: 8),
          _Rule('移出后他看不到这本相册之后新增的内容'),
          _Rule('已经看过的照片，技术上无法收回——邀请前请确认对方可信'),
          _Rule('他放进来的照片仍然留在相册里，也不会从云图库删除'),
        ],
      ),
    );
  }

  Widget _roleCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.circular(WtRadius.card),
        border: Border.all(color: WtColors.line),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '谁能做什么',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          SizedBox(height: 8),
          _Rule('创建者：可以邀请成员、改权限、移出成员，也可以从相册移除任何条目'),
          _Rule('可上传：可以往相册里加自己的照片、新建故事，也能移出自己加进来的照片'),
          _Rule('可查看：只能浏览，没有新建、上传与移出入口'),
        ],
      ),
    );
  }

  Widget _inviteButton() {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: FilledButton.icon(
        onPressed: _openInvite,
        style: FilledButton.styleFrom(
          backgroundColor: WtColors.ink,
          foregroundColor: WtColors.paper,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(WtRadius.r3),
          ),
        ),
        icon: const Icon(Icons.person_add_alt_1_outlined, size: 18),
        label: const Text('邀请成员', style: TextStyle(fontSize: 14)),
      ),
    );
  }

  Future<void> _openInvite() async {
    final invited = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(builder: (_) => InvitePage(controller: _members)),
    );
    if (invited == true) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('邀请已发出，对方接受后才会出现在成员里')));
    }
  }

  String _shortId(AlbumMember member) => member.userId.length <= 4
      ? member.userId
      : member.userId.substring(member.userId.length - 4);
}

/// 邀请成员（UI v1.6 第 00 屏 · 邀请页）。
///
/// 两种角色二选一；邀请只落"待接受"，对方接受后由任一在线成员补钥匙。
class InvitePage extends StatefulWidget {
  const InvitePage({super.key, required this.controller});

  final AlbumMembersController controller;

  @override
  State<InvitePage> createState() => _InvitePageState();
}

class _InvitePageState extends State<InvitePage> {
  final TextEditingController _phone = TextEditingController();
  String _role = 'upload';

  @override
  void dispose() {
    _phone.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '邀请成员',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            WtSpace.page,
            18,
            WtSpace.page,
            32,
          ),
          children: <Widget>[
            const Text(
              '邀请家人一起看',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w600,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '对方接受后，会出现在成员列表里。你能随时改权限或移出。',
              style: TextStyle(
                fontSize: 12.5,
                color: WtColors.ink2,
                height: 1.7,
              ),
            ),
            const SizedBox(height: 22),
            const Text(
              '对方的手机号',
              style: TextStyle(fontSize: 12, color: WtColors.ink2),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              style: const TextStyle(fontSize: 14),
              decoration: InputDecoration(
                hintText: '13800138000',
                hintStyle: const TextStyle(fontSize: 13, color: WtColors.ink3),
                filled: true,
                fillColor: WtColors.card,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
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
                  borderSide: const BorderSide(color: WtColors.ink2),
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '对方需要已经注册娓娓时光，并且已绑定这个手机号。',
              style: TextStyle(fontSize: 11, color: WtColors.ink3, height: 1.6),
            ),
            const SizedBox(height: 22),
            const Text(
              '他进来后可以做什么',
              style: TextStyle(fontSize: 12, color: WtColors.ink2),
            ),
            const SizedBox(height: 8),
            _roleOption(
              role: 'upload',
              title: '可以一起加照片',
              subtitle: '能新建故事、上传照片，也能把照片加进别人的故事',
            ),
            _roleOption(
              role: 'view',
              title: '只能看',
              subtitle: '可以浏览，没有新建、上传与移除入口',
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: WtColors.sand2,
                borderRadius: BorderRadius.circular(WtRadius.card),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Icon(
                    Icons.info_outline,
                    size: 16,
                    color: WtColors.ink2,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.controller.album.historyPolicy == 'from_join'
                          ? '这本相册的规则是「新成员只能看到加入之后的内容」，他看不到之前的照片。'
                          : '对方将能看到这本相册的全部 ${widget.controller.album.itemCount} 张照片，包括别人上传的。',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: WtColors.ink2,
                        height: 1.75,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.controller.error != null) ...<Widget>[
              const SizedBox(height: 14),
              Text(
                widget.controller.error!,
                style: const TextStyle(fontSize: 12.5, color: WtColors.clay),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              height: 48,
              child: FilledButton(
                onPressed: widget.controller.isBusy ? null : _submit,
                style: FilledButton.styleFrom(
                  backgroundColor: WtColors.ink,
                  foregroundColor: WtColors.paper,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(WtRadius.r3),
                  ),
                ),
                child: Text(
                  widget.controller.isBusy ? '发送中…' : '发送邀请',
                  style: const TextStyle(fontSize: 14),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              '邀请发出后不会打扰对方；他接受之后，随便哪位成员在线都可以把相册钥匙配给他。',
              style: TextStyle(fontSize: 11, color: WtColors.ink3, height: 1.7),
            ),
          ],
        ),
      ),
    );
  }

  Widget _roleOption({
    required String role,
    required String title,
    required String subtitle,
  }) {
    final selected = _role == role;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: () => setState(() => _role = role),
        borderRadius: BorderRadius.circular(WtRadius.card),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: WtColors.card,
            borderRadius: BorderRadius.circular(WtRadius.card),
            border: Border.all(color: selected ? WtColors.ink2 : WtColors.line),
          ),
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
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11,
                        color: WtColors.ink3,
                        height: 1.6,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 18,
                color: selected ? WtColors.ink : WtColors.ink3,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _submit() async {
    final ok = await widget.controller.invite(_phone.text, _role);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {});
  }
}

class _Rule extends StatelessWidget {
  const _Rule(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(top: 6, right: 8),
            child: SizedBox(
              width: 3,
              height: 3,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: WtColors.ink3,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 11.5,
                color: WtColors.ink2,
                height: 1.7,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
