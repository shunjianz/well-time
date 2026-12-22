import 'package:flutter/material.dart';

import '../../core/library/controller.dart';
import '../../core/library/models.dart';
import '../theme.dart';

/// 容量明细（UI v1.6 第 25 屏）：云端与本机分开算。
///
/// 口径（§8.10）：5 GiB 属于云图库；相册只是组织方式，不额外占空间；
/// 删相册不释放空间，删照片（或清空回收站）才释放。
class UsagePage extends StatefulWidget {
  const UsagePage({super.key, required this.controller});

  final LibraryController controller;

  @override
  State<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends State<UsagePage> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.reloadUsage();
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final usage = widget.controller.usage;
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '容量明细',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new, size: 18),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ),
      body: usage == null
          ? const Center(child: CircularProgressIndicator(color: WtColors.ink3))
          : ListView(
              padding: const EdgeInsets.fromLTRB(
                WtSpace.page,
                8,
                WtSpace.page,
                40,
              ),
              children: <Widget>[
                const Text(
                  '云图库已用',
                  style: TextStyle(fontSize: 11.5, color: WtColors.ink3),
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    Text(
                      formatBytes(usage.usedBytes),
                      style: const TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w600,
                        color: WtColors.ink,
                        letterSpacing: -0.4,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '/ ${formatBytes(usage.quotaBytes)}',
                      style: const TextStyle(
                        fontSize: 14,
                        color: WtColors.ink3,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  usage.freeBytes > 0
                      ? '剩下 ${formatBytes(usage.freeBytes)}，大约还能放 ${formatCount(usage.estimatedPhotosLeft)} 张照片。'
                      : '空间已用完，新照片传不上来；已有照片不受影响。',
                  style: const TextStyle(
                    fontSize: 12,
                    color: WtColors.ink2,
                    height: 1.7,
                  ),
                ),
                const SizedBox(height: 22),
                _SegmentedMeter(usage: usage),
                const SizedBox(height: 16),
                _LegendRow(
                  color: WtColors.ink,
                  label: '照片',
                  value: _sliceText(usage, 'photo'),
                ),
                _LegendRow(
                  color: WtColors.ink2,
                  label: '视频',
                  value: _sliceText(usage, 'video'),
                ),
                _LegendRow(
                  color: const Color(0xFFB3A997),
                  label: '回收站',
                  value: usage.trashedCount == 0
                      ? '空'
                      : '${formatBytes(usage.trashedBytes)} · ${usage.trashedCount} 项',
                ),
                const _LegendRow(
                  color: WtColors.sand2,
                  label: '相册引用',
                  value: '不占配额',
                ),
                const SizedBox(height: 16),
                _Notice(
                  text:
                      '5 GiB 是云图库的容量；相册只是把库里的照片组织起来，不额外占用空间。'
                      '空间用完后不能继续上传，但已有照片照常可以看、可以下载。',
                ),
                const SizedBox(height: 12),
                const Text(
                  '删相册不会释放空间，删照片才会。回收站清空后，空间立即释放。',
                  style: TextStyle(
                    fontSize: 11,
                    color: WtColors.ink3,
                    height: 1.7,
                  ),
                ),
                const SizedBox(height: 22),
                _CardContainer(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          const Text(
                            '按来源',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '${formatCount(usage.assetCount)} 张',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: WtColors.ink3,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (usage.bySource.isEmpty)
                        const Text(
                          '还没有内容',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: WtColors.ink3,
                          ),
                        )
                      else
                        for (final slice in usage.bySource)
                          _LegendRow(
                            color: WtColors.line2,
                            label: _sourceLabel(slice.key),
                            value:
                                '${formatBytes(slice.bytes)} · ${formatCount(slice.assetCount)} 张',
                          ),
                    ],
                  ),
                ),
                if (usage.devices.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 12),
                  _CardContainer(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Text(
                          '按设备',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 10),
                        for (final device in usage.devices)
                          _LegendRow(
                            color: WtColors.line2,
                            label: device.deviceId.length <= 6
                                ? device.deviceId
                                : device.deviceId.substring(0, 6),
                            value:
                                '${formatBytes(device.bytes)} · ${formatCount(device.assetCount)} 张',
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
    );
  }

  String _sliceText(LibraryUsage usage, String key) {
    for (final slice in usage.byMediaType) {
      if (slice.key == key) {
        return '${formatBytes(slice.bytes)} · ${formatCount(slice.assetCount)} 项';
      }
    }
    return '无';
  }

  String _sourceLabel(String key) {
    switch (key) {
      case 'camera':
        return '相机拍摄';
      case 'screenshot':
        return '截图';
      case 'imported':
        return '从其他应用导入';
      default:
        return '其他';
    }
  }
}

/// 分段容量条：照片 / 视频 / 回收站三段，剩余部分是浅沙底。
class _SegmentedMeter extends StatelessWidget {
  const _SegmentedMeter({required this.usage});

  final LibraryUsage usage;

  @override
  Widget build(BuildContext context) {
    final quota = usage.quotaBytes <= 0 ? 1 : usage.quotaBytes;
    double share(int bytes) => (bytes / quota).clamp(0.0, 1.0);

    int bytesOf(String key) {
      for (final slice in usage.byMediaType) {
        if (slice.key == key) return slice.bytes;
      }
      return 0;
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: SizedBox(
        height: 8,
        child: Row(
          // stretch 让每一段都撑满 8px 高（ColoredBox 没有子节点，否则高度为 0）。
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _segment(share(bytesOf('photo')), WtColors.ink),
            _segment(share(bytesOf('video')), WtColors.ink2),
            _segment(share(usage.trashedBytes), const Color(0xFFB3A997)),
            Expanded(child: ColoredBox(color: WtColors.sand)),
          ],
        ),
      ),
    );
  }

  Widget _segment(double ratio, Color color) {
    if (ratio <= 0) return const SizedBox.shrink();
    return Flexible(
      flex: (ratio * 10000).round().clamp(1, 10000).toInt(),
      child: ColoredBox(color: color),
    );
  }
}

class _LegendRow extends StatelessWidget {
  const _LegendRow({
    required this.color,
    required this.label,
    required this.value,
  });

  final Color color;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: <Widget>[
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: const TextStyle(fontSize: 12.5, color: WtColors.ink),
          ),
          const Spacer(),
          Text(
            value,
            style: const TextStyle(fontSize: 11.5, color: WtColors.ink2),
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
      decoration: BoxDecoration(
        color: WtColors.noticeBg,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        border: Border.all(color: WtColors.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(Icons.info_outline, size: 15, color: WtColors.ink3),
          const SizedBox(width: 8),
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

class _CardContainer extends StatelessWidget {
  const _CardContainer({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: WtColors.card,
        borderRadius: BorderRadius.circular(WtRadius.r3),
        border: Border.all(color: WtColors.line),
      ),
      child: child,
    );
  }
}
