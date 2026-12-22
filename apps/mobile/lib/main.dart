import 'package:flutter/material.dart';

import 'core/brand.dart';
import 'core/library/api.dart';
import 'core/library/controller.dart';
import 'ui/gallery/gallery_page.dart';
import 'ui/theme.dart';

/// 客户端入口（Phase 0-5）：云图库宫格 + 容量明细。
///
/// 接口地址与令牌来源走运行时配置：真机上由「我的 → 账号」写入，这里只留默认值。
/// 相册、故事、成员、分享不在本轮范围（§E.2 第 5 步只做读侧）。
void main() {
  runApp(const WeiWeiShiGuangApp());
}

class WeiWeiShiGuangApp extends StatefulWidget {
  const WeiWeiShiGuangApp({super.key});

  @override
  State<WeiWeiShiGuangApp> createState() => _WeiWeiShiGuangAppState();
}

class _WeiWeiShiGuangAppState extends State<WeiWeiShiGuangApp> {
  late final LibraryController _controller = LibraryController(
    api: LibraryApi(
      IoApiTransport(
        baseUrl: const String.fromEnvironment(
          'WT_API_BASE_URL',
          defaultValue: 'http://127.0.0.1:8080/v1/',
        ),
        // 登录流程（Phase 0-3）把 access token 写进这里；未登录时为空，服务端回 401。
        tokens: const StaticTokenSource(
          String.fromEnvironment('WT_ACCESS_TOKEN'),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: Brand.name,
      debugShowCheckedModeBanner: false,
      theme: buildWtTheme(),
      home: GalleryPage(controller: _controller),
    );
  }
}
