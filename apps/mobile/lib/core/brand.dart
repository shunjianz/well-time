/// 品牌与技术标识的唯一来源（ARCHITECTURE §2.4、红线 R24/R28）。
///
/// 铁律：
/// - 界面里只出现「娓娓时光」；`well-time` / `wt-` 只能出现在域名、URL、邮箱、包名里；
/// - slogan 是逐字常量，只允许出现在三处（启动页、分享页页脚、关于页），不得改写。
class Brand {
  const Brand._();

  /// 用户可见品牌名。
  static const String name = '娓娓时光';

  /// 品牌 slogan：中间是 U+00B7 间隔号，前后各一个半角空格。
  static const String slogan = '记录生活 · 传递爱';

  /// 双端统一包标识。
  static const String applicationId = 'com.weiweishiguang.app';

  /// 深链 Scheme。
  static const String deepLinkScheme = 'weiweishiguang';

  /// 接口域名（技术标识，允许出现 well-time）。
  static const String apiHost = 'api.well-time.com';

  /// 分享域名（技术标识，允许出现 well-time）。
  static const String shareHost = 'share.well-time.com';
}
