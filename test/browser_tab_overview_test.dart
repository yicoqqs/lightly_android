import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/browser_tab_overview.dart';

void main() {
  testWidgets(
    'vertical scrolling changes card depth and sideways swipes close tabs',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      BrowserTabCardData card(int id, {bool selected = false}) =>
          BrowserTabCardData(id: id, title: '网页 $id', selected: selected);
      final cards = ValueNotifier([
        for (var id = 1; id <= 5; id++) card(id, selected: id == 5),
      ]);
      final closed = <int>[];
      addTearDown(cards.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: BrowserTabOverview(
            cards: cards,
            animation: kAlwaysCompleteAnimation,
            onSelect: (_) {},
            onClose: (id) {
              closed.add(id);
              final remaining = cards.value
                  .where((entry) => entry.id != id)
                  .toList();
              cards.value = [
                for (final entry in remaining)
                  card(entry.id, selected: entry.id == remaining.last.id),
              ];
              return false;
            },
            onNewTab: () {},
            onCloseAll: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder tile(int id) => find.byWidgetPredicate(
        (widget) => widget is Dismissible && widget.key == ValueKey(id),
      );
      double width(Finder finder) =>
          tester.getTopRight(finder).dx - tester.getTopLeft(finder).dx;

      final foreground = tile(5);
      final restingWidth = width(foreground);
      final restingTop = tester.getTopLeft(foreground).dy;
      final vertical = await tester.startGesture(tester.getCenter(foreground));
      await vertical.moveBy(const Offset(0, 28));
      await vertical.moveBy(const Offset(0, 120));
      await tester.pump();
      expect(tester.getTopLeft(foreground).dy, greaterThan(restingTop));
      expect(width(foreground), lessThan(restingWidth));
      expect(closed, isEmpty);
      await vertical.up();
      await tester.pumpAndSettle();
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(0, -550),
      );
      await tester.pumpAndSettle();

      await tester.timedDrag(
        foreground,
        const Offset(62, 0),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();
      expect(foreground, findsOneWidget);
      expect(closed, isEmpty);

      await tester.timedDrag(
        foreground,
        const Offset(-240, 0),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();
      expect(foreground, findsNothing);
      expect(closed, [5]);

      await tester.timedDrag(
        tile(4),
        const Offset(240, 0),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();
      expect(tile(4), findsNothing);
      expect(closed, [5, 4]);
      expect(cards.value.last.selected, isTrue);
    },
  );
}
