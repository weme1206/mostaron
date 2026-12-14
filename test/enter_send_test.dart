import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/ui/widgets/enter_to_send.dart';

void main() {
  testWidgets('回车发送，Shift+回车不发送', (tester) async {
    final ctrl = TextEditingController(text: '你好');
    var sent = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EnterToSend(
          controller: ctrl,
          onSend: () => sent++,
          child: TextField(controller: ctrl, minLines: 1, maxLines: 3),
        ),
      ),
    ));
    await tester.tap(find.byType(TextField));
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, 1, reason: '裸回车应发送');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(sent, 1, reason: 'Shift+回车不应发送');
  });

  testWidgets('空内容回车不发送', (tester) async {
    final ctrl = TextEditingController(text: '   ');
    var sent = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EnterToSend(
          controller: ctrl,
          onSend: () => sent++,
          child: TextField(controller: ctrl, minLines: 1, maxLines: 3),
        ),
      ),
    ));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, 0, reason: '空白内容不应发送');
  });
}
