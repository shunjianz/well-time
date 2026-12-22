import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/download/downloader.dart';
import '../../core/download/media_service.dart';
import '../../core/library/models.dart';
import '../theme.dart';

/// 查看器（§8.9、§9.5「用云备份取回」）。
///
/// 打开即下载原图并做四道校验，成功后显示：
///  - 原图（image 资源）；
///  - 「原图 · 已校验」与明文 SHA-256 前 8 字节 —— 让"一字节不差"变成看得见的一句话；
///  - Live Photo / RAW 的其余资源角色，可切换下载并展示校验结果
///    （视频播放器随视频模块接入，这里只证明字节完整）。
class AssetViewerPage extends StatefulWidget {
  const AssetViewerPage({super.key, required this.asset, required this.media});

  final LibraryAsset asset;
  final LibraryMediaService media;

  @override
  State<AssetViewerPage> createState() => _AssetViewerPageState();
}

class _AssetViewerPageState extends State<AssetViewerPage> {
  late String _role = widget.asset.resourceRoles.contains('photo')
      ? 'photo'
      : (widget.asset.resourceRoles.isEmpty
            ? 'photo'
            : widget.asset.resourceRoles.first);

  DownloadedAsset? _downloaded;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final downloaded = await widget.media.original(
        widget.asset,
        resourceRole: _role,
      );
      if (!mounted) return;
      setState(() {
        _downloaded = downloaded;
        _loading = false;
      });
    } on DecryptException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = '原图没能取回来，请检查网络后重试';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final roles = widget.asset.resourceRoles;
    return Scaffold(
      backgroundColor: WtColors.ink,
      appBar: AppBar(
        backgroundColor: WtColors.ink,
        foregroundColor: Colors.white,
        title: Text(
          _roleLabel(_role),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
        ),
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            if (roles.length > 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(WtSpace.page, 0, WtSpace.page, 10),
                child: Row(
                  children: <Widget>[
                    for (final role in roles)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: _RoleChip(
                          label: _roleLabel(role),
                          selected: role == _role,
                          onTap: () {
                            if (role == _role) return;
                            setState(() {
                              _role = role;
                              _downloaded = null;
                            });
                            _load();
                          },
                        ),
                      ),
                  ],
                ),
              ),
            Expanded(child: _buildBody()),
            _buildFooter(),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            CircularProgressIndicator(color: Colors.white70),
            SizedBox(height: 14),
            Text(
              '正在取回原图并校验…',
              style: TextStyle(fontSize: 12.5, color: Colors.white54),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              const Icon(Icons.error_outline, color: WtColors.clay, size: 28),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, color: Colors.white70),
              ),
              const SizedBox(height: 16),
              TextButton(
                onPressed: _load,
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }

    final downloaded = _downloaded;
    if (downloaded == null) return const SizedBox.shrink();
    if (_isImageRole(_role)) {
      return InteractiveViewer(
        maxScale: 4,
        child: Center(
          child: Image.memory(
            Uint8List.fromList(downloaded.bytes),
            fit: BoxFit.contain,
            gaplessPlayback: true,
          ),
        ),
      );
    }
    // 非图像资源（Live Photo 动态部分 / RAW 容器）：只证明字节完整，播放器随视频模块接入。
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Icon(Icons.movie_outlined, color: Colors.white54, size: 30),
            const SizedBox(height: 12),
            Text(
              '${_roleLabel(_role)}已完整取回',
              style: const TextStyle(fontSize: 14, color: Colors.white),
            ),
            const SizedBox(height: 6),
            const Text(
              '字节已逐段校验通过；动态部分与 RAW 预览的播放随视频模块接入。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Colors.white54, height: 1.7),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFooter() {
    final downloaded = _downloaded;
    if (downloaded == null) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(WtSpace.page, 12, WtSpace.page, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: WtColors.sage,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${_roleLabel(downloaded.variant == 'original' ? _role : downloaded.variant)} · 已逐字节校验',
                style: const TextStyle(fontSize: 11.5, color: Colors.white70),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${_formatSize(downloaded.bytes.length)} · SHA-256 ${downloaded.plaintextSha256Hex.substring(0, 16)}…',
            style: const TextStyle(fontSize: 10.5, color: Colors.white38),
          ),
        ],
      ),
    );
  }

  String _roleLabel(String role) {
    switch (role) {
      case 'photo':
        return '原图';
      case 'live_video':
        return 'Live Photo 动态';
      case 'raw':
        return 'RAW 原片';
      case 'adjustment':
        return '编辑记录';
      case 'depth':
        return '景深信息';
      default:
        return '原始文件';
    }
  }

  bool _isImageRole(String role) =>
      role == 'photo' || role == 'raw' || role == 'preview' || role == 'other';

  String _formatSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '$bytes B';
  }
}

class _RoleChip extends StatelessWidget {
  const _RoleChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? Colors.white : const Color(0x22FFFFFF),
      borderRadius: WtRadius.chip,
      child: InkWell(
        borderRadius: WtRadius.chip,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: selected ? WtColors.ink : Colors.white70,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}
