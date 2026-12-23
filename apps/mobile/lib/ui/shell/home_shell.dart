import 'package:flutter/material.dart';

import '../theme.dart';

/// App 外壳：底部三 Tab（云图库 / 相册 / 我的），对应 UI v1.6 的 `.tabs`。
///
/// 三个一级页各自保留自己的 Scaffold（AppBar / FAB / 下拉刷新都是它们自己的事），
/// 这里只负责切换与底部导航。用 [IndexedStack] 是为了切回某个 Tab 时保住
/// 滚动位置、已加载的列表与相册页的 TabController 状态。
class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.gallery,
    required this.albums,
    required this.me,
  });

  /// 云图库（一级页）。
  final Widget gallery;

  /// 相册（一级页）。
  final Widget albums;

  /// 我的（一级页）。
  final Widget me;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: WtColors.paper,
      body: IndexedStack(
        index: _index,
        children: <Widget>[widget.gallery, widget.albums, widget.me],
      ),
      bottomNavigationBar: WtTabBar(
        index: _index,
        onSelect: (index) => setState(() => _index = index),
      ),
    );
  }
}

/// 底部导航条（UI v1.6 `.tabs`：高 82、纸白、1px 上边线、图标 22、文字 10）。
class WtTabBar extends StatelessWidget {
  const WtTabBar({super.key, required this.index, required this.onSelect});

  /// 当前 Tab。
  final int index;

  /// 点选回调。
  final ValueChanged<int> onSelect;

  /// 与 UI v1.6 一致的未选中色。
  static const Color _idle = Color(0xFFA69E92);

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: WtColors.paper,
        border: Border(top: BorderSide(color: WtColors.line)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 58,
          child: Row(
            children: <Widget>[
              _tab(0, Icons.grid_view_rounded, Icons.grid_view, '云图库'),
              _tab(1, Icons.photo_album_outlined, Icons.photo_album, '相册'),
              _tab(2, Icons.person_outline, Icons.person, '我的'),
            ],
          ),
        ),
      ),
    );
  }

  Widget _tab(int i, IconData idle, IconData active, String label) {
    final on = i == index;
    return Expanded(
      child: Semantics(
        selected: on,
        button: true,
        label: label,
        child: InkWell(
          onTap: () => onSelect(i),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                on ? active : idle,
                size: 22,
                color: on ? WtColors.ink : _idle,
              ),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 10,
                  height: 1.2,
                  letterSpacing: 0.2,
                  fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                  color: on ? WtColors.ink : _idle,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
