import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/partial_link_dialog.dart';

void main() {
  const link = 'https://example.org/file?id=3&id=4&Signature=a+b%3D';
  Future<Future<PartialResumeChoice?> Function()> open(
    WidgetTester tester, {
    String? source,
    String? recovered,
  }) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = showPartialResumeDialog(
      tester.element(find.byType(Scaffold)),
      manifest: {
        'name': 'demo.bin',
        'completed': 4,
        'total': 8,
        'source': source,
      },
      recovered: recovered,
    );
    await tester.pumpAndSettle();
    return () => result;
  }

  testWidgets('explicitly skip remote comparison for this import', (
    tester,
  ) async {
    final result = await open(tester, source: link);
    await tester.tap(find.text(skipRemoteLabel));
    await tester.pumpAndSettle();
    expect(find.text(skipRemoteWarning), findsOneWidget);
    await tester.tap(find.text('直接续传'));
    await tester.pumpAndSettle();
    expect(await result(), (url: link, skipRemote: true));
  });

  for (final fromDevice in [false, true]) {
    testWidgets('reuse exact URL without editing, recovered=$fromDevice', (
      tester,
    ) async {
      final result = await open(
        tester,
        source: fromDevice ? null : link,
        recovered: fromDevice ? link : null,
      );
      expect(find.byType(TextFormField), findsNothing);
      expect(find.text('https://example.org'), findsOneWidget);
      expect(find.textContaining('Signature'), findsNothing);
      await tester.tap(find.text('继续下载'));
      await tester.pumpAndSettle();
      expect(await result(), (url: link, skipRemote: false));
    });
  }

  testWidgets('switch back to original after starting an edit', (tester) async {
    final result = await open(tester, source: link);
    await tester.tap(find.text('更换链接'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextFormField),
      'https://example.org/new',
    );
    await tester.tap(find.text('使用原链接'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续下载'));
    await tester.pumpAndSettle();
    expect(await result(), (url: link, skipRemote: false));
  });

  testWidgets('missing URL requires a valid direct link', (tester) async {
    final result = await open(tester);
    await tester.enterText(find.byType(TextFormField), 'file:///bad');
    await tester.tap(find.text('继续下载'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的下载直链'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), link);
    await tester.tap(find.text('继续下载'));
    await tester.pumpAndSettle();
    expect(await result(), (url: link, skipRemote: false));
  });
}
