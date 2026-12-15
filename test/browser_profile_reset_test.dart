import 'dart:io';

import 'package:lightly_android/browser_profile_reset.dart';
import 'package:lightly_android/browser_settings.dart';
import 'package:lightly_android/browser_sync.dart';
import 'package:lightly_android/download_engine.dart';
import 'package:lightly_android/download_settings.dart';
import 'package:lightly_android/main.dart';
import 'package:lightly_android/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _IdleEngine extends DownloadEngine {
  int resets = 0;
  int? rejectedTaskLimit;
  int? httpLimit;
  int? taskLimit;
  @override
  Future<void> ensureReady() async {}
  @override
  Future<void> setDownloadTaskLimit(int value) async {
    taskLimit = value;
    if (value == rejectedTaskLimit) throw StateError('Fixture failure');
  }

  @override
  Future<void> setHttpDownloadLimit(int value) async {
    httpLimit = value;
  }

  @override
  Future<List<Map<String, dynamic>>> pending() async => [];
  @override
  Future<void> resetConfiguredLimits() async {
    resets++;
  }

  @override
  void dispose() {}
}

void main() {
  testWidgets(
    'a failed sync settings update restores engine limits and can retry',
    (tester) async {
      final store = DownloadSettingsStore.memory();
      final engine = _IdleEngine();
      final initial = DownloadSettings.defaults();
      final updated = initial.copyWith(
        httpLimitKiB: initial.httpLimitKiB + 64,
        taskLimit: initial.taskLimit + 1,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: engine,
            settingsStore: store,
            historyStore: TaskHistoryStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic page = tester.state(find.byType(DownloadHome));
      engine.rejectedTaskLimit = updated.taskLimit;
      store.save(updated);
      await page.reloadSyncedSettings();
      expect(engine.httpLimit, initial.httpLimitKiB);
      expect(engine.taskLimit, initial.taskLimit);
      engine.rejectedTaskLimit = null;
      await page.reloadSyncedSettings();
      expect(engine.httpLimit, updated.httpLimitKiB);
      expect(engine.taskLimit, updated.taskLimit);
    },
  );

  testWidgets(
    'A local clear discards an unsaved homepage draft without changing settings section',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('reset-settings-');
      final sync = BrowserSync(directory)..loaded = true;
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserSettingsPage(
              preferences: const BrowserPreferences(
                homeUrl: 'https://old.test',
              ),
              onSave: (_) => true,
              sync: sync,
            ),
          ),
        ),
      );
      await tester.tap(find.text('主页与活动'));
      await tester.pumpAndSettle();
      final input = find.byType(TextField).first;
      await tester.enterText(input, 'https://unsaved.test');
      sync.notifyLocalDataReset();
      await tester.pump();
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);
      expect(find.text('主页'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Download settings and drafts refresh immediately after a profile reset',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('reset-downloads-');
      final store = DownloadSettingsStore(
        File('${directory.path}/settings.json'),
      );
      store.save(
        const DownloadSettings(
          directory: 'D:/old-downloads',
          connections: 20,
          taskLimit: 8,
        ),
      );
      final engine = _IdleEngine();
      addTearDown(() => directory.deleteSync(recursive: true));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: DownloadHome(
            downloadEngine: engine,
            settingsStore: store,
            historyStore: TaskHistoryStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载设置'));
      await tester.pumpAndSettle();
      expect(find.text('D:/old-downloads'), findsOneWidget);
      store.save(DownloadSettings.defaults());
      browserProfileResets.value = (
        directory: directory.path,
        revision: 'fixture-reset',
      );
      await tester.pumpAndSettle();
      expect(find.text('D:/old-downloads'), findsNothing);
      expect(find.text(DownloadSettings.defaults().directory), findsOneWidget);
      expect(engine.resets, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
