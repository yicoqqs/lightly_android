import 'package:lightly_android/cloud_session_page.dart';
import 'package:lightly_android/download_engine.dart';
import 'package:lightly_android/lightly_palette.dart';
import 'package:lightly_android/quark_login_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class SessionEngine extends DownloadEngine {
  @override
  Future<String?> quarkAccount() async => '测试账号';

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    expect(method, 'getUcAccount');
    return null;
  }
}

void main() {
  testWidgets(
    'shows the UC login and Lanzou guest status on the session page',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 640);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            splashFactory: InkRipple.splashFactory,
            colorScheme: LightlyPalette.colors,
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.3)),
            child: child!,
          ),
          home: CloudSessionPage(quark: QuarkLoginPlatform(SessionEngine())),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('夸克网盘'), findsOneWidget);
      expect(find.text('已保存登录会话'), findsOneWidget);
      expect(find.text('测试账号'), findsOneWidget);
      expect(find.text('UC 网盘'), findsOneWidget);
      expect(find.text('游客模式'), findsOneWidget);
      final ucLogin = find.widgetWithText(FilledButton, '登录 UC');
      expect(tester.widget<FilledButton>(ucLogin).onPressed, isNotNull);
      await tester.scrollUntilVisible(find.text('蓝奏云'), 100);
      expect(find.text('分享下载免登录'), findsOneWidget);

      final clear = find.widgetWithText(OutlinedButton, '清除会话');
      await tester.ensureVisible(clear);
      await tester.tap(clear);
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      expect(find.text('清除夸克登录会话？'), findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.text('登录 UC')),
        findsNothing,
      );
    },
  );
}
