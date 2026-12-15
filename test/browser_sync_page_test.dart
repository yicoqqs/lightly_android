import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:lightly_android/browser_sync.dart';
import 'package:lightly_android/browser_sync_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _ConflictSync extends BrowserSync {
  _ConflictSync(super.directory) {
    loaded = true;
    automatic = false;
    conflicts = ['home', 'history'];
  }
  Map<String, String>? selected;
  int revision = 1;
  @override
  int get conflictRevision => revision;
  @override
  List<SyncConflictItem> get conflictItems => const [
    SyncConflictItem(
      key: 'home',
      title: '设置 · 主页网址',
      subtitle: '浏览器设置',
      options: [
        SyncConflictOption(
          id: 'local',
          label: '保留本机主页',
          summary: 'https://local.test',
        ),
        SyncConflictOption(
          id: 'remote',
          label: '保留云端主页',
          summary: 'https://remote.test',
        ),
      ],
    ),
    SyncConflictItem(
      key: 'history',
      title: '设置 · 保存浏览历史',
      subtitle: '浏览器设置',
      options: [
        SyncConflictOption(id: 'local', label: '保留本机开关', summary: '开启'),
        SyncConflictOption(id: 'remote', label: '保留云端开关', summary: '关闭'),
      ],
    ),
  ];
  @override
  Future<void> synchronize({
    bool? preferLocal,
    bool automaticRun = false,
    Map<String, String>? resolutions,
  }) async {
    selected = resolutions;
  }
}

class _ConnectionProbe extends GistSyncApi {
  _ConnectionProbe(super.platform, super.token, super.id);

  final methods = <String>[];

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    String? content,
    String fileName = syncFileName,
    List<String> deleteFiles = const [],
  ]) async {
    methods.add(method);
    return {'files': {}};
  }
}

class _ManualSync extends BrowserSync {
  _ManualSync(super.directory) {
    loaded = true;
    gistId = 'fixture-id';
    token = 'fixture-key';
    password = 'fixture-password';
  }

  final completed = Completer<void>();
  final attempts = <bool>[];

  @override
  Future<void> configure({
    required String newPlatform,
    required String newId,
    required String newToken,
    required String newPassword,
    required bool newAutomatic,
  }) async {
    expect(newAutomatic, isTrue);
  }

  @override
  Future<void> synchronize({
    bool? preferLocal,
    bool automaticRun = false,
    Map<String, String>? resolutions,
  }) async {
    attempts.add(automaticRun);
    await completed.future;
    status = '同步测试已完成';
    notifyListeners();
  }
}

void main() {
  testWidgets('manual sync reveals its completed status on a narrow screen', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 600));
    final directory = Directory.systemTemp.createTempSync('manual-sync-status-');
    final sync = _ManualSync(directory);
    addTearDown(() async {
      await tester.binding.setSurfaceSize(null);
      sync.dispose();
      directory.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: BrowserSyncPage(sync: sync))),
    );
    final run = find.text('立即同步');
    await tester.ensureVisible(run);
    await tester.tap(run);
    await tester.pump();
    expect(sync.attempts, [false]);
    expect(find.text('同步测试已完成'), findsNothing);

    sync.completed.complete();
    await tester.pumpAndSettle();
    expect(find.text('同步测试已完成').hitTestable(), findsOneWidget);
    expect(run.hitTestable(), findsNothing);
  });

  testWidgets('connection check reads without saving or requiring a password', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('sync-probe-');
    final probe = _ConnectionProbe('github', 'fixture-key', 'fixture-id');
    final sync = BrowserSync(
      directory,
      apiFactory: (platform, token, id) {
        expect((platform, token, id), ('github', 'fixture-key', 'fixture-id'));
        return probe;
      },
    )..loaded = true;
    addTearDown(() {
      sync.dispose();
      directory.deleteSync(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: BrowserSyncPage(sync: sync))),
    );
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), ' fixture-key ');
    await tester.enterText(fields.at(1), ' fixture-id ');
    final check = find.text('检查连接');
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(probe.methods, ['GET']);
    expect(find.textContaining('可以读取代码片段'), findsOneWidget);
    expect(sync.configured, isFalse);
    expect(directory.listSync(), isEmpty);
  });
  testWidgets(
    'Disconnect confirms deletion and keeps rendering progress while clearing in the background',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('disconnect-page-');
      final clearing = Completer<void>();
      var clearStarted = false;
      final sync =
          BrowserSync(
              directory,
              clearLocalPasswords: () async {
                clearStarted = true;
                await clearing.future;
              },
            )
            ..loaded = true
            ..token = 'fixture-key'
            ..password = 'fixture-password'
            ..gistId = 'fixture-id'
            ..automatic = false;
      final bookmark = File('${directory.path}/bookmarks.json')
        ..writeAsStringSync('{"https://example.com":"keep"}');
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      await tester.ensureVisible(find.text('断开同步'));
      await tester.runAsync(() async {
        await tester.tap(find.text('断开同步'));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('本机所有书签'), findsOneWidget);
      expect(find.textContaining('云端数据和已下载的文件不会删除'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(clearStarted, isFalse);
      expect(sync.configured, isTrue);
      await tester.runAsync(() async {
        await tester.tap(find.text('断开同步'));
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('断开并清除'));
        for (var i = 0; i < 200 && !clearStarted; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pump();
      expect(clearStarted, isTrue);
      expect(sync.busy, isTrue);
      expect(find.text('正在清除…'), findsWidgets);
      await tester.runAsync(() async {
        clearing.complete();
        for (var i = 0; i < 200 && sync.busy; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pumpAndSettle();
      expect(sync.configured, isFalse);
      expect(sync.nextSync, isNull);
      expect(
        tester
            .widgetList<TextFormField>(find.byType(TextFormField))
            .every((field) => field.controller!.text.isEmpty),
        isTrue,
      );
      expect(
        (jsonDecode(bookmark.readAsStringSync()) as Map)['bookmarks'],
        isEmpty,
      );
      expect(find.text('断开同步'), findsOneWidget);
      expect(find.text('已断开同步，本机同步数据和登录会话已清除，设置已恢复默认'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Conflict cards require every item and submit mixed selections after confirmation',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'sync-conflict-ui-',
      );
      final sync = _ConflictSync(directory);
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      final apply = find.widgetWithText(FilledButton, '应用选择并同步');
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留本机主页'));
      await tester.tap(find.text('保留本机主页'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留云端开关'));
      await tester.tap(find.text('保留云端开关'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
      // A changed review clears old selections rather than reusing them.
      sync.revision++;
      sync.notifyListeners();
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.ensureVisible(find.text('保留本机主页'));
      await tester.tap(find.text('保留本机主页'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保留云端开关'));
      await tester.tap(find.text('保留云端开关'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(apply);
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(sync.selected, isNull);
      await tester.tap(find.text('确认同步'));
      await tester.pumpAndSettle();
      expect(sync.selected, {'home': 'local', 'history': 'remote'});
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Sync defaults to automatic and validates credentials before save',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('sync-page-');
      final sync = BrowserSync(directory)..loaded = true;
      addTearDown(() {
        sync.dispose();
        directory.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserSyncPage(sync: sync)),
        ),
      );
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      final fields = tester
          .widgetList<EditableText>(find.byType(EditableText))
          .toList();
      expect(fields.first.obscureText, isTrue);
      expect(fields.last.obscureText, isTrue);
      await tester.ensureVisible(find.text('保存配置'));
      await tester.tap(find.text('保存配置'));
      await tester.pumpAndSettle();
      expect(find.text('请输入访问 Key'), findsOneWidget);
      expect(find.text('请输入代码片段 ID'), findsOneWidget);
      expect(find.text('同步密码至少 8 位'), findsOneWidget);
      expect(directory.listSync(), isEmpty);
      await tester.ensureVisible(find.byType(DropdownButtonFormField<String>));
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gitee 代码片段').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
