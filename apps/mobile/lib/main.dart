import 'package:flutter/material.dart';
import 'package:sodium_libs/sodium_libs.dart';

import 'core/brand.dart';
import 'core/crypto/mk_unseal.dart';
import 'core/download/downloader.dart';
import 'core/download/media_service.dart';
import 'core/download/sodium_decrypter.dart';
import 'core/library/api.dart';
import 'core/library/controller.dart';
import 'core/unlock/keys_api.dart';
import 'core/unlock/unlock_session.dart';
import 'ui/gallery/gallery_page.dart';
import 'ui/theme.dart';
import 'ui/unlock/unlock_page.dart';

/// 客户端入口（Phase 0-6）：云图库宫格 + 回收站 + 解锁后看真图与原图。
///
/// 启动顺序：`sodiumInit()` → 建传输与接口 → 建解锁会话（初始锁定）→ 进云图库。
/// 未解锁时宫格画占位块，点任意一张都会引导去「解锁」，不会假装加载失败。
/// 相册、故事、成员、分享不在本轮范围（§E.2 后续步骤）。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final sodium = await sodiumInit();
  // 全 App 只初始化一次 libsodium，并把实例绑定给纯 Dart 的加解密模块。
  bindSodium(sodium);
  runApp(WeiWeiShiGuangApp(sodium: sodium));
}

class WeiWeiShiGuangApp extends StatefulWidget {
  const WeiWeiShiGuangApp({super.key, required this.sodium});

  final Sodium sodium;

  @override
  State<WeiWeiShiGuangApp> createState() => _WeiWeiShiGuangAppState();
}

class _WeiWeiShiGuangAppState extends State<WeiWeiShiGuangApp> {
  late final ApiTransport _transport = IoApiTransport(
    baseUrl: const String.fromEnvironment(
      'WT_API_BASE_URL',
      defaultValue: 'http://127.0.0.1:8080/v1/',
    ),
    // 登录流程（Phase 0-3）把 access token 写进这里；未登录时为空，服务端回 401。
    tokens: const StaticTokenSource(String.fromEnvironment('WT_ACCESS_TOKEN')),
  );

  late final LibraryApi _api = LibraryApi(_transport);
  late final KeysApi _keysApi = KeysApi(_transport);

  late final UnlockSession _session = UnlockSession(
    sodium: widget.sodium,
    // §8.13.2：解锁后 5 分钟内可用，超时自动锁上。
    autoLockAfter: const Duration(minutes: 5),
  );

  late final AssetDownloader _downloader = AssetDownloader(
    api: _api,
    fetcher: HttpClientCiphertextFetcher(),
    decrypter: SodiumSlotDecrypter(widget.sodium),
  );

  late final LibraryController _controller = LibraryController(
    api: _api,
    mutations: _api,
  );

  /// 解锁后才建立：缩略图缓存与原图下载都要用 `LK`。
  LibraryMediaService? _media;

  @override
  void initState() {
    super.initState();
    _controller.loadFirst();
  }

  @override
  void dispose() {
    _session.lock();
    _media?.clear();
    super.dispose();
  }

  Future<void> _openUnlock() async {
    final unlocked = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => UnlockPage(
          keysApi: _keysApi,
          session: _session,
          onUnlocked: (_) {
            setState(() {
              _media = LibraryMediaService(
                downloader: _downloader,
                session: _session,
              );
            });
          },
        ),
      ),
    );
    if (unlocked != true || !mounted) return;
    // 解锁后重新拉一次：缩略图与角标都要按真实状态重画。
    await _controller.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: Brand.name,
      debugShowCheckedModeBanner: false,
      theme: buildWtTheme(),
      home: GalleryPage(
        controller: _controller,
        media: _media,
        trashApi: _api,
        onUnlock: _openUnlock,
      ),
    );
  }
}
