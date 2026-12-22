import 'package:flutter/material.dart';

import '../../core/albums/models.dart';
import '../theme.dart';

/// 编辑故事时回传的两个字段（故事只有这两个字段，§8.0.2）。
class StoryDraft {
  const StoryDraft({required this.storyDate, required this.title});

  /// `YYYY-MM-DD`。
  final String storyDate;

  /// 空串表示不起名（界面按日期显示）。
  final String title;
}

/// 新建 / 编辑故事：只有"日期 + 标题"两个字段。
///
/// 刻意没有：地点、结束时间、封面上传——故事不是游记，是相册里的时间分组。
/// [currentTitle] 是调用方已经解好的明文标题（编辑时回填用）。
Future<StoryDraft?> showStoryEditSheet(
  BuildContext context, {
  AlbumStory? story,
  String? currentTitle,
}) {
  return showModalBottomSheet<StoryDraft>(
    context: context,
    isScrollControlled: true,
    backgroundColor: WtColors.paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _StoryEditSheet(story: story, currentTitle: currentTitle),
  );
}

class _StoryEditSheet extends StatefulWidget {
  const _StoryEditSheet({this.story, this.currentTitle});

  final AlbumStory? story;
  final String? currentTitle;

  @override
  State<_StoryEditSheet> createState() => _StoryEditSheetState();
}

class _StoryEditSheetState extends State<_StoryEditSheet> {
  late DateTime _date = _parse(widget.story?.storyDate) ?? DateTime.now();
  late final TextEditingController _title = TextEditingController(
    text: widget.currentTitle ?? '',
  );

  static DateTime? _parse(String? raw) {
    if (raw == null || raw.length < 10) return null;
    return DateTime.tryParse(raw.substring(0, 10));
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(1900),
      lastDate: DateTime(2100, 12, 31),
      helpText: '选择故事日期',
    );
    if (picked != null) setState(() => _date = picked);
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    final isEdit = widget.story != null;
    return Padding(
      padding: EdgeInsets.fromLTRB(WtSpace.page, 14, WtSpace.page, 18 + bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                isEdit ? '编辑故事' : '新建故事',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: WtColors.ink,
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                style: TextButton.styleFrom(foregroundColor: WtColors.ink3),
                child: const Text('取消', style: TextStyle(fontSize: 13)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '只要一个日期，标题可以先空着',
            style: const TextStyle(fontSize: 12, color: WtColors.ink3),
          ),
          const SizedBox(height: 16),
          _label('日期'),
          InkWell(
            onTap: _pickDate,
            borderRadius: BorderRadius.circular(WtRadius.r2),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(
                color: WtColors.card,
                borderRadius: BorderRadius.circular(WtRadius.r2),
                border: Border.all(color: WtColors.line),
              ),
              child: Row(
                children: <Widget>[
                  Text(
                    ymd(_date),
                    style: const TextStyle(fontSize: 14, color: WtColors.ink),
                  ),
                  const Spacer(),
                  const Icon(
                    Icons.calendar_today_outlined,
                    size: 16,
                    color: WtColors.ink3,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          _label('标题（可选）'),
          Container(
            decoration: BoxDecoration(
              color: WtColors.card,
              borderRadius: BorderRadius.circular(WtRadius.r2),
              border: Border.all(color: WtColors.line),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: TextField(
              controller: _title,
              maxLength: 40,
              style: const TextStyle(fontSize: 14, color: WtColors.ink),
              decoration: const InputDecoration(
                border: InputBorder.none,
                counterText: '',
                hintText: '比如：海边的那个下午',
                hintStyle: TextStyle(fontSize: 14, color: WtColors.ink3),
              ),
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton(
              onPressed: () => Navigator.of(context).pop(
                StoryDraft(storyDate: ymd(_date), title: _title.text.trim()),
              ),
              style: FilledButton.styleFrom(
                backgroundColor: WtColors.ink,
                foregroundColor: WtColors.paper,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(WtRadius.r3)),
              ),
              child: Text(
                isEdit ? '保存' : '建好了',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: WtColors.ink2,
      ),
    ),
  );
}

/// `YYYY-MM-DD`：故事日期只有这一种写法。
String ymd(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';
