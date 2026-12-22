import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/download/media_service.dart';
import '../../core/library/models.dart';
import '../theme.dart';

/// 宫格里的一张照片（UI v1.6 第 00 屏）。
///
/// 缩略图来自 [LibraryMediaService]：解密出的明文只在内存 LRU 里，界面拿到就交给
/// `Image.memory`；没解锁 / 没缩略图时画占位块，角标照常显示真实备份状态。
class AssetTile extends StatefulWidget {
  const AssetTile({
    super.key,
    required this.asset,
    required this.media,
    required this.selectionMode,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    this.fileKey,
    this.albumId,
  });

  final LibraryAsset asset;

  /// 可能为空：只读页面（未接媒体服务）不显示真图。
  final LibraryMediaService? media;

  /// 共享相册条目的素材钥匙（用 AK 解开 `wrappedFk` 得到）；为空则按本人库钥匙取。
  final Uint8List? fileKey;

  /// 相册视图的上下文：签名 URL 要带上相册口令令牌，才能取别人的素材。
  final String? albumId;

  /// 是否处于多选模式（显示选择圈）。
  final bool selectionMode;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  State<AssetTile> createState() => _AssetTileState();
}

class _AssetTileState extends State<AssetTile> {
  Future<Uint8List?>? _thumb;

  /// 取图时媒体服务的代数；缓存被清过就重新取（负缓存也要失效）。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(AssetTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 解锁状态变化后 media 实例会换新（缓存也换了），此时重新取一次。
    if (oldWidget.media != widget.media ||
        oldWidget.asset.assetId != widget.asset.assetId ||
        oldWidget.albumId != widget.albumId ||
        _generation != (widget.media?.generation ?? 0)) {
      _load();
    }
  }

  void _load() {
    final media = widget.media;
    _generation = media?.generation ?? 0;
    _thumb = media == null
        ? null
        : media.thumbnail(
            widget.asset,
            fileKey: widget.fileKey,
            albumId: widget.albumId,
          );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: ClipRRect(
        borderRadius: WtRadius.tile,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            _thumb == null
                ? _placeholder()
                : FutureBuilder<Uint8List?>(
                    future: _thumb,
                    builder: (context, snapshot) {
                      final bytes = snapshot.data;
                      if (bytes == null || bytes.isEmpty) {
                        return _placeholder();
                      }
                      return Image.memory(
                        bytes,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        // 缩略图解码失败（极少见）退回占位块，不留红屏。
                        errorBuilder: (_, _, _) => _placeholder(),
                      );
                    },
                  ),
            if (widget.asset.isVideo)
              const Positioned(
                right: 6,
                top: 6,
                child: Icon(
                  Icons.play_circle_fill,
                  size: 16,
                  color: Colors.white70,
                ),
              ),
            if (widget.selected)
              const ColoredBox(color: Color(0x661B1917)),
            Positioned(
              left: 5,
              bottom: 5,
              child: _Badge(
                text: widget.asset.isBackedUp ? '已备份' : '待备份',
                background: widget.asset.isBackedUp
                    ? const Color(0x85141210)
                    : WtColors.clay,
              ),
            ),
            if (widget.selectionMode)
              Positioned(
                right: 5,
                bottom: 5,
                child: _SelectCircle(selected: widget.selected),
              ),
          ],
        ),
      ),
    );
  }

  Widget _placeholder() {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: tileGradient(widget.asset.assetId),
        ),
      ),
    );
  }
}

/// 占位色：用 assetId 的哈希稳定取色，同一张照片每次渲染颜色不变。
List<Color> tileGradient(String assetId) {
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

/// 多选圈：未选中是白描边，选中是墨色实心 + 勾。
class _SelectCircle extends StatelessWidget {
  const _SelectCircle({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: selected ? WtColors.ink : const Color(0x33FFFFFF),
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 1.4),
      ),
      child: selected
          ? const Icon(Icons.check, size: 12, color: Colors.white)
          : null,
    );
  }
}

/// 「已备份 / 待备份」角标。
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
