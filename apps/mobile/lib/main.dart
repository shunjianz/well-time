import 'package:flutter/material.dart';

import 'core/brand.dart';

/// 客户端骨架：Phase 0 只落品牌常量与可运行入口。
/// 云图库 / 相册 / 我的三个一级入口随 Phase 0 后续步骤接入（§8.0.1）。
void main() {
  runApp(const WeiWeiShiGuangApp());
}

class WeiWeiShiGuangApp extends StatelessWidget {
  const WeiWeiShiGuangApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: Brand.name,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF6B5B4B)),
      ),
      home: const _SplashPage(),
    );
  }
}

/// 启动页：第一行品牌名，第二行 slogan（§2.4 固定文案）。
class _SplashPage extends StatelessWidget {
  const _SplashPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(Brand.name, style: Theme.of(context).textTheme.headlineMedium),
            const SizedBox(height: 8),
            Text(Brand.slogan, style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      ),
    );
  }
}
