import 'package:flutter/material.dart';

import '../../core/library/models.dart';
import '../theme.dart';

/// 筛选面板（UI v1.6 第 07 屏）：设备单选 + 来源多选，底部常驻结果数量。
///
/// 返回 `null` 表示取消，返回 [LibraryFilter] 表示应用。
class FilterSheet extends StatefulWidget {
  const FilterSheet({
    super.key,
    required this.filter,
    required this.devices,
    required this.resultCount,
  });

  final LibraryFilter filter;
  final List<DeviceSummary> devices;

  /// 当前筛选下的结果数（底部按钮文案：「查看 128 张」）。
  final int resultCount;

  @override
  State<FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<FilterSheet> {
  late Set<String> _sources = <String>{...widget.filter.sources};
  late String? _deviceId = widget.filter.deviceId;

  /// 当前选择是否与进入时不同。
  bool get _isDirty =>
      LibraryFilter(sources: _sources, deviceId: _deviceId) != widget.filter;

  static const List<(String, String)> _sourceOptions = <(String, String)>[
    ('camera', '相机拍摄'),
    ('screenshot', '截图'),
    ('imported', '从其他应用导入'),
    ('other', '其他'),
  ];

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(WtSpace.page, 18, WtSpace.page, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Text(
                  '筛选',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: WtColors.ink,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(() {
                    _sources = <String>{};
                    _deviceId = null;
                  }),
                  style: TextButton.styleFrom(foregroundColor: WtColors.ink2),
                  child: const Text('重置', style: TextStyle(fontSize: 12.5)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              '按设备',
              style: TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
            const SizedBox(height: 8),
            _DeviceRow(
              label: '全部设备',
              selected: _deviceId == null,
              onTap: () => setState(() => _deviceId = null),
            ),
            for (final device in widget.devices)
              _DeviceRow(
                label: device.deviceId,
                selected: _deviceId == device.deviceId,
                subtitle: '${device.assetCount} 张',
                onTap: () => setState(() => _deviceId = device.deviceId),
              ),
            const SizedBox(height: 18),
            const Text(
              '按来源',
              style: TextStyle(fontSize: 11.5, color: WtColors.ink3),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final option in _sourceOptions)
                  _SourceChip(
                    label: option.$2,
                    selected: _sources.contains(option.$1),
                    onTap: () => setState(() {
                      if (!_sources.remove(option.$1)) _sources.add(option.$1);
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              '筛选只影响这一屏的浏览，不会改变照片本身。',
              style: TextStyle(fontSize: 11, color: WtColors.ink3, height: 1.7),
            ),
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                Expanded(
                  flex: 2,
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: WtColors.ink,
                      side: const BorderSide(color: WtColors.line2),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(WtRadius.r2),
                      ),
                    ),
                    child: const Text('取消', style: TextStyle(fontSize: 13)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 5,
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(
                      LibraryFilter(sources: _sources, deviceId: _deviceId),
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: WtColors.ink,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(WtRadius.r2),
                      ),
                    ),
                    child: Text(
                      // 改过条件就只能是"应用筛选"：真实条数要等下一次列表返回，
                      // 拿旧数字充数会让用户以为筛选没生效。
                      _isDirty ? '应用筛选' : '查看 ${widget.resultCount} 张',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(WtRadius.r2),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: WtColors.ink),
                  ),
                  if (subtitle != null)
                    Text(
                      subtitle!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: WtColors.ink3,
                      ),
                    ),
                ],
              ),
            ),
            Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? WtColors.ink : WtColors.line2,
                  width: selected ? 5 : 1.2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({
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
      color: selected ? WtColors.ink : WtColors.card,
      borderRadius: WtRadius.chip,
      child: InkWell(
        borderRadius: WtRadius.chip,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: selected ? WtColors.paper : WtColors.ink2,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}
