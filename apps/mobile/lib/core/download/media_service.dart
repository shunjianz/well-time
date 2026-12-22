/// 云图库的取媒体服务：缩略图解密缓存 + 原图下载校验（§5.4、§8.9、§9.5）。
///
/// 两件事：
///  - [thumbnail]：宫格要的是"能立刻画出图"的缩略图。解密一次就进 LRU，
///    滚动来回只解一次；失败记一笔负缓存，滚动时不会对同一张反复重试；
///  - [original]：查看器要的是原图，走 [AssetDownloader] 的四道校验
///    （密文长度 → 密文哈希 → header/分片参数 → 明文哈希），一字节不差才交给播放器。
///
/// 密钥不在这里保存：`LK` 由 [UnlockSession] 持有，这里只是借用一瞬间（`withLibraryKey`）。
library;

import 'dart:typed_data';

import '../library/models.dart';
import '../unlock/unlock_session.dart';
import 'downloader.dart';

/// 宫格缩略图 + 查看器原图。
class LibraryMediaService {
  LibraryMediaService({
    required this.downloader,
    required this.session,
    this.cacheCapacity = 240,
  });

  final AssetDownloader downloader;
  final UnlockSession session;

  /// 缩略图 LRU 上限（张）。按 3 列宫格算，240 张约 80 屏，足够来回滚动。
  final int cacheCapacity;

  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  final Map<String, Future<Uint8List?>> _inflight = <String, Future<Uint8List?>>{};
  final Set<String> _failed = <String>{};

  /// 已缓存的缩略图数量（界面可用它判断要不要清）。
  int get cachedCount => _cache.length;

  /// 缓存代数：每次 [clear] 自增。界面据此知道"负缓存也清了，可以重试"。
  int get generation => _generation;
  int _generation = 0;

  /// 取一张缩略图；未解锁、无缩略图或解密失败都返回 null（界面画占位块，不报错）。
  ///
  /// [fileKey] 是"相册条目"场景的钥匙：共享相册里的素材不属于我自己的库，
  /// 只能先用 AK 解开条目里的 `wrappedFk` 再取图（§8.0.3）。
  /// [albumId] 是相册视图的上下文：签名 URL 要带相册口令令牌（§8.16.2 P1-15）。
  Future<Uint8List?> thumbnail(
    LibraryAsset asset, {
    Uint8List? fileKey,
    String? albumId,
  }) {
    final cached = _cache.remove(asset.assetId);
    if (cached != null) {
      // 命中即刷新 LRU 顺序（Map 的插入顺序就是 LRU 顺序）。
      _cache[asset.assetId] = cached;
      return Future<Uint8List?>.value(cached);
    }
    if (_failed.contains(asset.assetId)) {
      return Future<Uint8List?>.value(null);
    }
    final running = _inflight[asset.assetId];
    if (running != null) return running;

    final future = _loadThumb(asset, fileKey, albumId);
    _inflight[asset.assetId] = future;
    return future;
  }

  Future<Uint8List?> _loadThumb(
    LibraryAsset asset,
    Uint8List? fileKey,
    String? albumId,
  ) async {
    try {
      if (!session.isUnlocked && fileKey == null) return null;
      final variant = asset.variants.contains('thumb') ? 'thumb' : 'preview';
      final downloaded = fileKey != null
          ? await downloader.download(
              asset: asset,
              fileKey: fileKey,
              albumId: albumId,
              variant: variant,
            )
          : await session.withLibraryKey(
              (lk) => downloader.download(
                asset: asset,
                libraryKey: lk,
                albumId: albumId,
                variant: variant,
              ),
            );
      _put(asset.assetId, downloaded.bytes);
      return downloaded.bytes;
    } catch (_) {
      // 单张缩略图失败不该影响整屏；记负缓存避免滚动时反复重试。
      _failed.add(asset.assetId);
      return null;
    } finally {
      _inflight.remove(asset.assetId);
    }
  }

  void _put(String assetId, Uint8List bytes) {
    _cache[assetId] = bytes;
    while (_cache.length > cacheCapacity) {
      final oldest = _cache.keys.first;
      _cache.remove(oldest);
    }
  }

  /// 取原图（或指定的原始资源角色），解密后与 [expectedPlaintextSha256] 比对。
  ///
  /// `expectedPlaintextSha256` 来自本机索引里那张原文件的哈希；换机后没有本机文件时传 null，
  /// 此时仍会校验密文与明文的一致性（下载器内部算），只是没有"与原文件一致"这一条判据。
  Future<DownloadedAsset> original(
    LibraryAsset asset, {
    String resourceRole = 'photo',
    Uint8List? expectedPlaintextSha256,
  }) {
    return session.withLibraryKey(
      (lk) => downloader.download(
        asset: asset,
        libraryKey: lk,
        resourceRole: resourceRole,
        variant: 'original',
        expectedPlaintextSha256: expectedPlaintextSha256,
      ),
    );
  }

  /// 退出登录 / 锁定后清空所有明文缩略图（同时清掉失败负缓存）。
  void clear() {
    _cache.clear();
    _failed.clear();
    _inflight.clear();
    _generation++;
  }
}
