import 'package:ecycloud_client/ui/widgets/auth_store_panel.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('登录类页面的文字链接悬停显示手掌光标和下划线', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Theme(
          data: AuthStorePanel.themeOf(ThemeData()),
          child: Center(
            child: TextButton(onPressed: () {}, child: const Text('链接')),
          ),
        ),
      ),
    );
    TextStyle style() =>
        tester.renderObject<RenderParagraph>(find.text('链接')).text.style!;
    expect(style().decoration, TextDecoration.none);

    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('链接')));
    await tester.pumpAndSettle();
    expect(style().decoration, TextDecoration.underline);
    expect(style().decorationColor, style().color);
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
  });
}
