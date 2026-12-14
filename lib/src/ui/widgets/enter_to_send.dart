import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 输入框的桌面键盘行为：**回车发送、Shift+回车换行**。
///
/// 背景：Flutter 的多行 [TextField] 把回车当"插入换行"（`InsertNewlineIntent`
/// 由全局 `DefaultTextEditingShortcuts` 提供），桌面端因此只能换行、发不出去。
/// 这里在输入框**紧邻的上层**放一个 [Shortcuts]，它的优先级高于全局默认，
/// 只接管"裸回车"，Shift+回车不匹配本表、继续走默认的换行。
///
/// 移动端（无物理键盘）不生效，仍由 `TextInputAction.newline` 换行。
class EnterToSend extends StatelessWidget {
  final TextEditingController controller;

  /// 发送回调；传 null 表示当前不允许发送（生成中/改写中），此时回车不发送。
  final VoidCallback? onSend;
  final Widget child;

  const EnterToSend({
    super.key,
    required this.controller,
    required this.onSend,
    required this.child,
  });

  static bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) return child;
    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.enter): _SendIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter): _SendIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _SendIntent: CallbackAction<_SendIntent>(
            onInvoke: (_) {
              // 中文等输入法正在组字时，回车是"上屏候选词"，不能当作发送。
              if (controller.value.composing.isValid) return null;
              if (controller.text.trim().isEmpty) return null;
              onSend?.call();
              return null;
            },
          ),
        },
        child: child,
      ),
    );
  }
}

class _SendIntent extends Intent {
  const _SendIntent();
}
