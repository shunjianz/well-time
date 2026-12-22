/// 设计令牌（UI v1.6 的 `:root` 变量与组件口径）。
///
/// 界面只用这里的常量：颜色、圆角、间距一改全改，避免每个页面各写一套色值。
library;

import 'package:flutter/material.dart';

/// 纸张 / 墨色 / 沙色 / 陶土 / 鼠尾草五组基色，与 UI v1.6 一一对应。
abstract final class WtColors {
  /// 底色（暖纸白）。
  static const Color paper = Color(0xFFF6F3EE);

  /// 卡片。
  static const Color card = Color(0xFFFFFFFF);

  /// 主文字。
  static const Color ink = Color(0xFF1B1917);

  /// 次级文字。
  static const Color ink2 = Color(0xFF6B655C);

  /// 三级文字（说明、时间）。
  static const Color ink3 = Color(0xFF9B948A);

  /// 分隔线。
  static const Color line = Color(0xFFEAE4DA);

  /// 更重的分隔线 / 描边。
  static const Color line2 = Color(0xFFDCD5C9);

  /// 浅沙底（提示块、占位块）。
  static const Color sand = Color(0xFFF1EBE1);

  /// 深一点的沙色。
  static const Color sand2 = Color(0xFFE5DCCE);

  /// 陶土色：待备份、警示（只用于"需要用户注意"的地方）。
  static const Color clay = Color(0xFFA9543C);

  /// 鼠尾草绿：已加密备份、安全状态。
  static const Color sage = Color(0xFF4F6455);

  /// 提醒块背景。
  static const Color noticeBg = Color(0xFFFBF7F0);
}

/// 圆角（UI v1.6：8 / 12 / 16 / 22 / 28）。
abstract final class WtRadius {
  static const double r1 = 8;
  static const double r2 = 12;
  static const double r3 = 16;
  static const double r4 = 22;
  static const double r5 = 28;

  static const BorderRadius card = BorderRadius.all(Radius.circular(r4));
  static const BorderRadius chip = BorderRadius.all(Radius.circular(999));
  static const BorderRadius tile = BorderRadius.all(Radius.circular(r1));
}

/// 间距与字号。
abstract final class WtSpace {
  static const double page = 20;
  static const double gap = 12;
  static const double gapL = 22;
}

/// 全局主题：暖纸底 + 墨色字，全部圆角，无阴影堆叠。
ThemeData buildWtTheme() {
  final base = ThemeData(
    useMaterial3: true,
    brightness: Brightness.light,
    scaffoldBackgroundColor: WtColors.paper,
    colorScheme: ColorScheme.fromSeed(
      seedColor: WtColors.sage,
      surface: WtColors.paper,
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: WtColors.ink,
      displayColor: WtColors.ink,
      fontFamily: null,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: WtColors.paper,
      surfaceTintColor: Colors.transparent,
      foregroundColor: WtColors.ink,
      elevation: 0,
      centerTitle: false,
    ),
    dividerColor: WtColors.line,
  );
}

/// 字节数按 GiB / MiB 展示（容量页与宫格顶部口径一致）。
String formatBytes(int bytes) {
  const gib = 1024 * 1024 * 1024;
  const mib = 1024 * 1024;
  if (bytes >= gib) {
    return '${(bytes / gib).toStringAsFixed(1)} GiB';
  }
  if (bytes >= mib) {
    return '${(bytes / mib).toStringAsFixed(0)} MiB';
  }
  return '${(bytes / 1024).toStringAsFixed(0)} KB';
}

/// 千分位数字（「4,218 张」）。
String formatCount(int value) {
  final raw = value.toString();
  final buffer = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    if (i > 0 && (raw.length - i) % 3 == 0) buffer.write(',');
    buffer.write(raw[i]);
  }
  return buffer.toString();
}
