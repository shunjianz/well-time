import 'package:flutter/material.dart';

import '../../core/albums/controller.dart';
import '../../core/albums/models.dart';
import '../theme.dart';

/// 选相册的底部弹层（云图库多选「加入相册」）。
///
/// 只列「我创建的」：本轮还是 owner 单成员，往别人的册子里加照片要等成员邀请。
/// 没有相册时给一条明确的出路（去创建），而不是一个空列表。
Future<Album?> showAlbumPicker(
  BuildContext context,
  AlbumsController controller,
) {
  return showModalBottomSheet<Album>(
    context: context,
    backgroundColor: WtColors.paper,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(WtRadius.r4)),
    ),
    builder: (sheetContext) => _AlbumPickerSheet(controller: controller),
  );
}

class _AlbumPickerSheet extends StatefulWidget {
  const _AlbumPickerSheet({required this.controller});

  final AlbumsController controller;

  @override
  State<_AlbumPickerSheet> createState() => _AlbumPickerSheetState();
}

class _AlbumPickerSheetState extends State<_AlbumPickerSheet> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.load();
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
    final controller = widget.controller;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(WtSpace.page, 14, WtSpace.page, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '加入相册',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: WtColors.ink,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '相册只是归组：之后从相册里移出，照片仍然在云图库。',
              style: TextStyle(
                fontSize: 11.5,
                color: WtColors.ink3,
                height: 1.6,
              ),
            ),
            const SizedBox(height: 12),
            if (controller.isLoading && controller.created.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: WtColors.ink3,
                    ),
                  ),
                ),
              )
            else if (controller.created.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Column(
                  children: <Widget>[
                    const Text(
                      '还没有相册，先创建一个',
                      style: TextStyle(fontSize: 12.5, color: WtColors.ink3),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: TextButton.styleFrom(
                        foregroundColor: WtColors.ink,
                      ),
                      child: const Text('去「相册」新建'),
                    ),
                  ],
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: controller.created.length,
                  separatorBuilder: (_, _) =>
                      const Divider(height: 1, color: WtColors.line),
                  itemBuilder: (context, index) {
                    final album = controller.created[index];
                    final name = controller.nameOf(album);
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.photo_album_outlined,
                        color: WtColors.ink3,
                        size: 20,
                      ),
                      title: Text(
                        name.isEmpty ? '已加密的相册' : name,
                        style: const TextStyle(
                          fontSize: 14,
                          color: WtColors.ink,
                        ),
                      ),
                      subtitle: Text(
                        '${album.itemCount} 张',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: WtColors.ink3,
                        ),
                      ),
                      onTap: controller.isBusy
                          ? null
                          : () => Navigator.of(context).pop(album),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
