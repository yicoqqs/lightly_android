import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/cast_shortcut_button.dart';

void main() {
  testWidgets('drags, animates to the nearest edge and still opens on tap', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var taps = 0;

    Widget app({bool visible = true, bool reduceMotion = false}) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          viewPadding: const EdgeInsets.fromLTRB(8, 24, 12, 20),
          disableAnimations: reduceMotion,
        ),
        child: CastShortcutButton(onPressed: visible ? () => taps++ : null),
      ),
    );

    await tester.pumpWidget(app());
    final button = find.bySemanticsLabel('打开投屏遥控');
    expect(tester.getTopLeft(button), const Offset(332, 660));

    final gesture = await tester.startGesture(tester.getCenter(button));
    await gesture.moveBy(const Offset(-170, -180));
    await tester.pump();
    final dragged = tester.getTopLeft(button);
    expect(dragged.dx, closeTo(162, 1));
    expect(dragged.dy, closeTo(480, 1));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final moving = tester.getTopLeft(button);
    expect(moving.dx, greaterThan(24));
    expect(moving.dx, lessThan(dragged.dx));
    await tester.pumpAndSettle();
    final docked = tester.getTopLeft(button);
    expect(docked.dx, 24);
    expect(docked.dy, closeTo(dragged.dy, 1));
    expect(taps, 0);

    await tester.tap(button);
    expect(taps, 1);
    await tester.pumpWidget(app(visible: false));
    expect(button, findsNothing);
    await tester.pumpWidget(app(reduceMotion: true));
    expect(tester.getTopLeft(button), docked);

    await tester.drag(button, const Offset(240, -700));
    await tester.pump();
    expect(tester.getTopLeft(button), const Offset(332, 40));
    expect(taps, 1);

    tester.view.physicalSize = const Size(800, 400);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(button), const Offset(732, 40));
  });
}
