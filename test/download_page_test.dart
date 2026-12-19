import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/android_browser_home.dart';
import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/download_engine.dart';
import 'package:lightly_android/download_settings.dart';
import 'package:lightly_android/download_settings_panel.dart';
import 'package:lightly_android/file_action_menu.dart';
import 'package:lightly_android/main.dart';
import 'package:lightly_android/quick_transfer_page.dart';
import 'package:lightly_android/task_history.dart';
import 'package:lightly_android/video_playlist.dart';

class _PageEngine extends DownloadEngine {
  final states = {'http-video': 'active', 'http-archive': 'waiting'};
  final removals = <(String, bool)>[];
  final videoPreviewRequests = <String>[];
  final taskConnections = <String, int>{};
  int totalLength = 4096;
  int completedLength = 1024;
  int? configuredTaskLimit;

  @override
  Future<void> ensureReady() async {}

  @override
  Future<void> setDownloadTaskLimit(int value) async {
    configuredTaskLimit = value;
  }

  @override
  Future<void> setHttpDownloadLimit(int value) async {}

  @override
  Future<List<Map<String, dynamic>>> pending() async => [];

  @override
  Future<String?> quarkAccount() async => null;

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    'status': states[gid],
    'totalLength': totalLength,
    'completedLength': completedLength,
    'downloadSpeed': states[gid] == 'active' ? 1000 : 0,
    if (taskConnections[gid] case final int count) 'configuredConnections': count,
  };

  @override
  Future<Uri> previewUri(String gid) async {
    videoPreviewRequests.add(gid);
    return Uri.parse('http://127.0.0.1:12345/preview/$gid/token');
  }

  @override
  Future<void> changeConnections(String gid, int count) async {
    taskConnections[gid] = count;
  }

  @override
  Future<void> pause(String gid) async {
    states[gid] = 'paused';
  }

  @override
  Future<void> resume(String gid) async {
    states[gid] = 'waiting';
  }

  @override
  Future<void> remove(String gid, {bool deletePartial = false}) async {
    removals.add((gid, deletePartial));
    states[gid] = 'removed';
  }

  @override
  void dispose() {}
}

class _PageHttpOverrides extends HttpOverrides {}

class _GatedSettingsEngine extends _PageEngine {
  final taskLimitStarted = Completer<void>();
  final releaseTaskLimit = Completer<void>();
  int? configuredHttpLimit;

  @override
  Future<void> setDownloadTaskLimit(int value) async {
    if (value == 5 && !taskLimitStarted.isCompleted) {
      taskLimitStarted.complete();
      await releaseTaskLimit.future;
    }
    await super.setDownloadTaskLimit(value);
  }

  @override
  Future<void> setHttpDownloadLimit(int value) async {
    configuredHttpLimit = value;
  }
}

class _BatchRemoveEngine extends _PageEngine {
  final waitingRemovals = <String, Completer<void>>{};

  @override
  Future<void> remove(String gid, {bool deletePartial = false}) async {
    final gate = waitingRemovals.putIfAbsent(gid, Completer<void>.new);
    await gate.future;
    if (gid == 'http-batch-0') throw StateError('试验删除失败');
    await super.remove(gid, deletePartial: deletePartial);
  }
}

class _CountingTaskHistory extends TaskHistoryStore {
  _CountingTaskHistory() : super.memory();

  int saves = 0;

  @override
  Future<void> save(List<Map<String, dynamic>> tasks) {
    saves++;
    return super.save(tasks);
  }
}

class _TorrentPageEngine extends _PageEngine {
  _TorrentPageEngine(this.directory);

  final Directory directory;
  bool finished = false;
  int firstCompleted = 1024;
  (String, int, String)? previewed;

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    'status': finished ? 'complete' : 'active',
    'dir': directory.path,
    'bittorrent': {
      'info': {'name': '测试种子'},
    },
    'totalLength': 6144,
    'completedLength': finished ? 6144 : firstCompleted + 1024,
    'files': [
      {
        'index': 1,
        'path': directory.uri.resolve('视频集/第1集.mp4').toFilePath(),
        'length': '4096',
        'completedLength': finished ? 4096 : firstCompleted,
      },
      {
        'index': 4,
        'path': directory.uri.resolve('视频集/第2集.mkv').toFilePath(),
        'length': '2048',
        'completedLength': finished ? '2048' : '1024',
      },
    ],
  };

  @override
  Future<Uri> btPreviewUri(String gid, int index, String name) async {
    previewed = (gid, index, name);
    return Uri.parse(
      'http://127.0.0.1:12345/bt-preview/$gid/$index/token/$name',
    );
  }
}

class _DirectDownloadEngine extends _PageEngine {
  late File output;

  @override
  Future<String> add(
    String source, {
    String? directory,
    int connections = 8,
    String? sha256,
    String? filename,
    String? referer,
    String? userAgent,
  }) async {
    final name = Uri.parse(source).pathSegments.last;
    output = File.fromUri(Directory(directory!).uri.resolve(name));
    output.writeAsStringSync('download');
    return 'http-direct';
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    'status': 'complete',
    'dir': output.parent.path,
    'files': [
      {'path': output.path},
    ],
    'totalLength': 8,
    'completedLength': 8,
  };
}

class _DownloadLinkHistoryEngine extends _PageEngine {
  final submitted = <String>[];
  final outputs = <String, File>{};

  @override
  Future<String> add(
    String source, {
    String? directory,
    int connections = 8,
    String? sha256,
    String? filename,
    String? referer,
    String? userAgent,
  }) async {
    submitted.add(source);
    final id = 'http-history-${submitted.length}';
    final name = Uri.parse(source).pathSegments.last;
    outputs[id] = File.fromUri(Directory(directory!).uri.resolve(name))
      ..writeAsStringSync('download');
    states[id] = 'waiting';
    return id;
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    ...await super.status(gid),
    if (outputs[gid] case final file?) ...{
      'dir': file.parent.path,
      'files': [
        {'path': file.path},
      ],
    },
  };
}

Future<void> _openTaskMenu(WidgetTester tester, Finder menu) async {
  await tester.tap(menu);
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('local settings edits preserve a sync write during an engine update', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('download-sync-race-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File.fromUri(directory.uri.resolve('settings.json'));
    final store = DownloadSettingsStore(file);
    final engine = _GatedSettingsEngine();
    store.save(DownloadSettings(directory: directory.path, connections: 8));
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    final panel = tester.widget<DownloadSettingsPanel>(
      find.byType(DownloadSettingsPanel),
    );
    final pending = panel.onUpdate((settings) => settings.copyWith(taskLimit: 5));
    await engine.taskLimitStarted.future;
    final syncStore = DownloadSettingsStore(file);
    syncStore.save(syncStore.load().copyWith(connections: 16, httpLimitKiB: 128));
    engine.releaseTaskLimit.complete();
    await pending;
    await tester.pumpAndSettle();
    final saved = store.load();
    expect(saved.taskLimit, 5);
    expect(saved.connections, 16);
    expect(saved.httpLimitKiB, 128);
    expect(engine.configuredTaskLimit, 5);
    expect(engine.configuredHttpLimit, 128);
    expect(find.text('16'), findsOneWidget);
  });

  testWidgets('download empty states offer adding links and clearing search', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('暂无下载任务'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '添加下载链接'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('搜索下载任务'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的下载任务'), findsOneWidget);
    await tester.tap(find.text('清除搜索和筛选'));
    await tester.pumpAndSettle();
    expect(find.text('missing'), findsNothing);
    expect(find.text('暂无下载任务'), findsOneWidget);
  });

  testWidgets(
    'download history replays successful input and keeps tasks on clear',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final directory = Directory.systemTemp.createTempSync('download-links-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final taskFile = File.fromUri(directory.uri.resolve('tasks.json'));
      final history = TaskHistoryStore(taskFile);
      final settings = DownloadSettingsStore.memory();
      settings.save(
        DownloadSettings(directory: directory.path, connections: 8),
      );
      final engine = _DownloadLinkHistoryEngine();
      const oldLink = 'https://example.com/old.zip';
      const outsideLink = 'https://example.com/other-entry.zip';
      const cancelledLink = 'https://example.com/cancelled.zip';
      const successfulLink = 'https://example.com/movie.mkv?part=1&format=full';
      const failedLink = 'https://example.com/missing.zip';
      final oldFile = File.fromUri(directory.uri.resolve('old.zip'))
        ..writeAsStringSync('already downloaded');
      final outsideFile = File.fromUri(directory.uri.resolve('other-entry.zip'))
        ..writeAsStringSync('already downloaded elsewhere');
      await history.save([
        (DownloadTask(oldLink, 'HTTP 文件')
              ..state = 'complete'
              ..filename = 'old.zip'
              ..outputPath = oldFile.path
              ..completedAt = 1)
            .toRecord(),
        (DownloadTask(outsideLink, 'HTTP 文件')
              ..state = 'complete'
              ..filename = 'other-entry.zip'
              ..outputPath = outsideFile.path)
            .toRecord(),
      ]);
      history.downloadLinks.remember([
        const MapEntry('old-confirmed-input', (
          address: oldLink,
          name: 'old.zip',
          completedAt: 1,
        )),
      ]);

      Future<void> openDownloads(TaskHistoryStore store) async {
        await tester.pumpWidget(
          MaterialApp(
            home: DownloadHome(
              downloadEngine: engine,
              historyStore: store,
              settingsStore: settings,
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await openDownloads(history);
      final newButton = find.text('新建下载');
      final historyButton = find.text('历史下载');
      final torrentButton = find.text('打开种子');
      expect(
        tester.getCenter(historyButton).dx,
        greaterThan(tester.getCenter(newButton).dx),
      );
      expect(
        tester.getCenter(historyButton).dx,
        lessThan(tester.getCenter(torrentButton).dx),
      );
      expect(
        tester.getCenter(historyButton).dy,
        tester.getCenter(newButton).dy,
      );

      final input = find.widgetWithText(TextField, '粘贴下载链接，每行一个。');
      await tester.tap(newButton);
      await tester.pumpAndSettle();
      await tester.enterText(input, cancelledLink);
      await tester.pump();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(engine.submitted, isEmpty);

      await tester.tap(newButton);
      await tester.pumpAndSettle();
      await tester.enterText(input, '$successfulLink\n$failedLink');
      await tester.pump();
      await tester.tap(find.text('立即下载'));
      await tester.pumpAndSettle();
      expect(engine.submitted, [successfulLink, failedLink]);

      await tester.tap(historyButton);
      await tester.pumpAndSettle();
      expect(find.text(oldLink), findsOneWidget);
      expect(find.text(outsideLink), findsNothing);
      expect(find.text(cancelledLink), findsNothing);
      expect(find.text(successfulLink), findsNothing);
      engine.states['http-history-1'] = 'complete';
      engine.states['http-history-2'] = 'error';
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text(successfulLink), findsOneWidget);
      expect(find.text(failedLink), findsNothing);

      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.longPress(find.text(successfulLink));
      await tester.pumpAndSettle();
      expect(copied, [successfulLink]);
      expect(find.text('下载链接已复制'), findsOneWidget);
      expect(engine.submitted, [successfulLink, failedLink]);

      final oldRow = find.ancestor(
        of: find.text(oldLink),
        matching: find.byType(ListTile),
      );
      await tester.tap(
        find.descendant(of: oldRow, matching: find.byTooltip('删除下载链接记录')),
      );
      await tester.pumpAndSettle();
      expect(find.text(oldLink), findsNothing);
      expect(oldFile.existsSync(), isTrue);

      await tester.tap(find.text(successfulLink));
      await tester.pumpAndSettle();
      expect(engine.submitted, [successfulLink, failedLink, successfulLink]);
      expect(find.text('添加下载链接'), findsNothing);

      await tester.tap(historyButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('清空'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '清空'));
      await tester.pumpAndSettle();
      expect(find.text('暂无历史下载'), findsOneWidget);
      expect(oldFile.existsSync(), isTrue);
      engine.states['http-history-3'] = 'complete';
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('暂无历史下载'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      final reopened = TaskHistoryStore(taskFile);
      await openDownloads(reopened);
      expect(find.text('old.zip'), findsOneWidget);
      expect(reopened.load(), hasLength(5));
      await tester.tap(historyButton);
      await tester.pumpAndSettle();
      expect(find.text('暂无历史下载'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('the delete menu clears the partial file of a failed HTTP task', (
    tester,
  ) async {
    final engine = _PageEngine()..states['http-video'] = 'error';
    final history = TaskHistoryStore.memory();
    await history.save([
      (DownloadTask('https://example.com/video.mp4', 'HTTP 文件')
            ..gid = 'http-video'
            ..state = 'error'
            ..filename = 'video.mp4')
          .toRecord(),
      (DownloadTask('https://example.com/archive.zip', 'HTTP 文件')
            ..gid = 'http-archive'
            ..state = 'waiting'
            ..filename = 'archive.zip')
          .toRecord(),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _openTaskMenu(tester, find.byTooltip('更多操作').first);
    await tester.tap(find.text('删除任务和文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('video.mp4'), findsNothing);
    expect(engine.removals, [('http-video', true)]);

    await _openTaskMenu(tester, find.byTooltip('更多操作'));
    await tester.tap(find.text('移除任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('archive.zip'), findsNothing);
    expect(engine.removals, [('http-video', true), ('http-archive', false)]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('batch deletion limits parallel work and saves each group once', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('batch-delete-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final failedFile = File.fromUri(directory.uri.resolve('kept.bin'))
      ..writeAsStringSync('keep this');
    final sharedFile = File.fromUri(directory.uri.resolve('shared.bin'))
      ..writeAsStringSync('delete this');
    final controlFile = File('${sharedFile.path}.aria2')..createSync();
    final engine = _BatchRemoveEngine()..states.clear();
    final history = _CountingTaskHistory();
    final records = <Map<String, dynamic>>[];
    for (var index = 0; index < 5; index++) {
      final gid = 'http-batch-$index';
      engine.states[gid] = 'paused';
      records.add(
        (DownloadTask('https://example.com/file-$index.bin', 'HTTP 文件')
              ..gid = gid
              ..state = 'paused'
              ..filename = 'file-$index.bin'
              ..outputPath = index == 0 ? failedFile.path : sharedFile.path)
            .toRecord(),
      );
    }
    await history.save(records);
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('编辑下载任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同时删除本地文件'));
    await tester.pumpAndSettle();
    final previousSaves = history.saves;

    await tester.runAsync(() async {
      Future<void> until(bool Function() check) async {
        for (var attempt = 0; attempt < 80 && !check(); attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(check(), isTrue);
      }

      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await until(() => engine.waitingRemovals.length == 4);
      expect(history.saves, previousSaves);
      for (final gate in engine.waitingRemovals.values.toList()) {
        gate.complete();
      }
      await until(() => engine.waitingRemovals.length == 5);
      expect(history.saves, previousSaves + 1);
      engine.waitingRemovals.values.last.complete();
      await until(() => history.saves == previousSaves + 2);
    });
    expect(history.saves, previousSaves + 2);
    expect(history.load().single['gid'], 'http-batch-0');
    expect(engine.removals, hasLength(4));
    expect(engine.removals.map((entry) => entry.$2), everyElement(true));
    expect(sharedFile.existsSync(), isFalse);
    expect(controlFile.existsSync(), isFalse);
    expect(failedFile.readAsStringSync(), 'keep this');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('torrent files play by index and regroup after completion', (
    tester,
  ) async {
    final directory = Directory.fromUri(
      Directory.systemTemp.absolute.uri.resolve('bt-downloads/'),
    );
    final engine = _TorrentPageEngine(directory);
    final history = TaskHistoryStore.memory();
    await history.save([
      (DownloadTask('magnet:?xt=urn:btih:example', '种子文件')
            ..gid = 'bt-episodes'
            ..state = 'active')
          .toRecord(),
    ]);
    MethodCall? playback;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'playMedia') playback = call;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final first = find.text('第1集.mp4');
    final second = find.text('第2集.mkv');
    final folder = find.text('视频集');
    expect(first, findsOneWidget);
    expect(second, findsOneWidget);
    expect(folder, findsNothing);
    expect(find.text('25.00%'), findsNothing);
    expect(find.text('50.00%'), findsNothing);
    final speeds = find.byWidgetPredicate(
      (widget) =>
          widget is Text &&
          widget.textAlign == TextAlign.end &&
          (widget.data?.endsWith('/s') ?? false),
    );
    expect(speeds, findsNWidgets(2));
    final bars = find.byType(LinearProgressIndicator);
    final speedColumn = tester.getRect(speeds.first);
    expect(speedColumn.right, tester.getRect(bars.first).right);
    expect(tester.widget<Text>(speeds.first).data, '0 B/s');

    engine.firstCompleted = 2048;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(speeds.first).data, isNot('0 B/s'));
    expect(tester.widget<Text>(speeds.last).data, '0 B/s');
    expect(tester.getRect(speeds.first), speedColumn);
    expect(
      tester.getRect(speeds.first).right,
      tester.getRect(bars.first).right,
    );

    await _openTaskMenu(tester, find.byTooltip('更多操作').last);
    await tester.tap(find.text('边下边看'));
    await tester.pumpAndSettle();
    expect(engine.previewed, ('bt-episodes', 4, '第2集.mkv'));
    expect(playback?.arguments['title'], '第2集.mkv');
    expect(
      Uri.parse(playback!.arguments['source'] as String).pathSegments[2],
      '4',
    );

    engine.finished = true;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(folder, findsOneWidget);
    expect(find.text('2 个文件'), findsOneWidget);
    expect(first, findsNothing);
    expect(second, findsNothing);
    await tester.tap(folder);
    await tester.pumpAndSettle();
    expect(first, findsOneWidget);
    expect(second, findsOneWidget);
    expect(history.load().single['torrentFiles'], hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('renaming and deleting a file in storage updates its download', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final folder = await Directory.systemTemp.createTemp(
        'lightly-storage-task-',
      );
      addTearDown(() => folder.delete(recursive: true));
      final file = await File.fromUri(
        folder.uri.resolve('before.pdf'),
      ).writeAsString('download');
      final renamed = File.fromUri(folder.uri.resolve('after.pdf'));
      final history = TaskHistoryStore.memory();
      await history.save([
        (DownloadTask('https://example.com/before.pdf', 'HTTP 文件')
              ..gid = 'http-direct'
              ..state = 'complete'
              ..filename = 'before.pdf'
              ..outputPath = file.path
              ..downloadDirectory = folder.path)
            .toRecord(),
      ]);
      final settings = DownloadSettingsStore.memory()
        ..save(DownloadSettings(directory: folder.path, connections: 1));
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: _PageEngine(),
            historyStore: history,
            settingsStore: settings,
          ),
        ),
      );
      Future<void> waitFor(Finder finder) async {
        final timer = Stopwatch()..start();
        while (timer.elapsed < const Duration(seconds: 5)) {
          await tester.pump(const Duration(milliseconds: 25));
          if (finder.evaluate().isNotEmpty) return;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(finder, findsOneWidget);
      }

      await waitFor(find.text('before.pdf'));
      final dynamic state = tester.state(find.byType(DownloadHome));
      expect(state.poller, isNull);
      await _openTaskMenu(tester, find.byTooltip('更多操作'));
      await tester.tap(find.text('打开下载文件夹'));
      await waitFor(find.byTooltip('操作 before.pdf'));
      await tester.pumpAndSettle();
      await _openTaskMenu(tester, find.byTooltip('操作 before.pdf'));
      await tester.tap(find.text('重命名'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'after.pdf');
      await tester.tap(find.text('保存'));
      await waitFor(find.byTooltip('操作 after.pdf'));
      expect(await renamed.readAsString(), 'download');
      expect(history.load().single['filename'], 'after.pdf');
      expect(
        FileSystemEntity.identicalSync(
          history.load().single['outputPath'] as String,
          renamed.path,
        ),
        isTrue,
      );

      await _openTaskMenu(tester, find.byTooltip('操作 after.pdf'));
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await waitFor(find.text('此目录为空'));
      expect(await renamed.exists(), isFalse);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.textContaining('找不到下载文件，可能已移动或删除'), findsOneWidget);
    });
  });

  testWidgets(
    'downloads slide in and back gestures can cancel or return one page at a time',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final handlesBack = <bool>[];
      messenger.setMockMethodCallHandler(androidDownloads, (_) async => null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemNavigator.setFrameworkHandlesBack') {
          handlesBack.add(call.arguments as bool);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(androidDownloads, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final engine = _PageEngine();
      final history = TaskHistoryStore.memory();
      final settings = DownloadSettingsStore.memory();
      await tester.pumpWidget(
        MaterialApp(
          home: AndroidBrowserHome(
            downloads: (onBack) => DownloadHome(
              onBack: onBack,
              downloadEngine: engine,
              historyStore: history,
              settingsStore: settings,
            ),
            onDownload: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(handlesBack.last, isFalse);

      Future<void> backGesture(String method, [Object? arguments]) async {
        expect(handlesBack.last, isTrue);
        await messenger.handlePlatformMessage(
          SystemChannels.backGesture.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tester.tap(find.byTooltip('打开下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      final back = find.byTooltip('返回网页');
      final entering = tester.getCenter(back);
      await tester.pumpAndSettle();
      final atRest = tester.getCenter(back);
      expect(entering.dx, greaterThan(atRest.dx));
      expect(entering.dy, atRest.dy);
      expect(handlesBack.last, isTrue);
      await tester.tap(find.text('下载设置'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('返回下载').hitTestable(), findsOneWidget);

      await backGesture('commitBackGesture');
      await tester.pumpAndSettle();
      expect(back.hitTestable(), findsOneWidget);

      await backGesture('startBackGesture', {
        'touchOffset': [1, 250],
        'swipeEdge': 0,
        'progress': 0,
      });
      await backGesture('updateBackGestureProgress', {
        'touchOffset': [200, 250],
        'swipeEdge': 0,
        'progress': 0.4,
      });
      expect(tester.getCenter(back).dx, greaterThan(atRest.dx));
      await backGesture('cancelBackGesture');
      await tester.pumpAndSettle();
      expect(tester.getCenter(back), atRest);
      expect(back.hitTestable(), findsOneWidget);

      await backGesture('startBackGesture', {
        'touchOffset': [799, 250],
        'swipeEdge': 1,
        'progress': 0,
      });
      await backGesture('updateBackGestureProgress', {
        'touchOffset': [500, 250],
        'swipeEdge': 1,
        'progress': 0.4,
      });
      final dragging = tester.getCenter(back).dx;
      expect(dragging, lessThan(atRest.dx));
      await backGesture('commitBackGesture');
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getCenter(back).dx, lessThan(dragging));
      await tester.pumpAndSettle();
      expect(find.byTooltip('打开下载').hitTestable(), findsOneWidget);
      expect(handlesBack.last, isFalse);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('new tasks write to the selected public folder without a copy', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-direct-');
    addTearDown(() => root.deleteSync(recursive: true));
    final internal = Directory.fromUri(root.uri.resolve('app/'))..createSync();
    final public = Directory.fromUri(root.uri.resolve('Download/'))
      ..createSync();
    final destination = Directory.fromUri(public.uri.resolve('Videos/'))
      ..createSync();
    final oldPublic = AndroidStorage.publicDownloads;
    final oldDirect = AndroidStorage.directPublicDownloads;
    AndroidStorage.publicDownloads = public.path;
    AndroidStorage.directPublicDownloads = public.path;
    addTearDown(() {
      AndroidStorage.publicDownloads = oldPublic;
      AndroidStorage.directPublicDownloads = oldDirect;
    });
    final store = DownloadSettingsStore.memory();
    store.save(
      DownloadSettings(
        directory: internal.path,
        connections: 8,
        saveToPublicDownloads: true,
        folder: const DownloadFolder(relative: 'Videos'),
      ),
    );
    final engine = _DirectDownloadEngine();
    final history = TaskHistoryStore.memory();
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'savePublicDownloads' ||
          call.method == 'indexPublicDownloads') {
        calls.add(call);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    expect(find.text('保存到手机 Download'), findsNothing);
    expect(find.text('${public.path}/Videos'), findsOneWidget);
    await tester.tap(find.byTooltip('返回下载'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建下载'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '粘贴下载链接，每行一个。'),
      'https://example.com/video.mp4',
    );
    await tester.pump();
    await tester.tap(find.text('立即下载'));
    for (var attempt = 0; attempt < 10 && calls.isEmpty; attempt++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(history.load().single['saveToPublicDownloads'], isFalse);
    expect(
      FileSystemEntity.identicalSync(
        engine.output.parent.path,
        destination.path,
      ),
      isTrue,
    );
    expect(internal.listSync(), isEmpty);
    expect(calls.single.method, 'indexPublicDownloads');
    expect(calls.single.arguments, {
      'paths': [engine.output.path],
    });
    await _openTaskMenu(tester, find.byTooltip('更多操作'));
    expect(find.text('另存到手机'), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(find.text('查看文件详情'));
      for (var attempt = 0; attempt < 40; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('文件详情').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    final details = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(details.data, contains('video.mp4'));
    expect(details.data, contains('大小 8 B'));
    expect(details.data, contains('修改时间'));
    expect(details.data, contains(engine.output.path));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    await _openTaskMenu(tester, find.byTooltip('更多操作'));
    await tester.runAsync(() async {
      await tester.tap(find.text('打开下载文件夹'));
      for (var attempt = 0; attempt < 40; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byTooltip('操作 video.mp4').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsOneWidget);
    expect(find.text('手机 Download'), findsOneWidget);
    expect(find.text('Videos'), findsOneWidget);
    expect(find.byTooltip('操作 video.mp4'), findsOneWidget);
    expect(find.text('使用此文件夹'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('下载').hitTestable(), findsOneWidget);
    expect(store.load().folder.relative, 'Videos');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('opens a pasted Xunlei share with its extraction code', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-xunlei-');
    addTearDown(() => root.deleteSync());
    final settings = DownloadSettingsStore.memory();
    settings.save(DownloadSettings(directory: root.path, connections: 8));
    final history = TaskHistoryStore.memory();
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'openXunleiShare') calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: history,
          settingsStore: settings,
        ),
      ),
    );
    await tester.tap(find.text('新建下载'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '粘贴下载链接，每行一个。'),
      '链接：https://pan.xunlei.com/s/example_1\n提取码：a1b2',
    );
    await tester.pump();
    await tester.tap(find.text('预览迅雷分享'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.text('打开分享页'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'openXunleiShare');
    expect(calls.single.arguments, {'id': 'example_1', 'passcode': 'a1b2'});
    expect(history.load(), isEmpty);
  });

  testWidgets('download directory opens in a page and browses real files', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-downloads-');
    addTearDown(() => root.deleteSync(recursive: true));
    final video = Directory('${root.path}${Platform.pathSeparator}视频');
    video.createSync();
    File(
      '${video.path}${Platform.pathSeparator}说明.txt',
    ).writeAsStringSync('test');
    final episode = File.fromUri(video.uri.resolve('第2集.mp4'))..createSync();
    File.fromUri(video.uri.resolve('第10集.mp4')).createSync();
    final playback = Completer<Map<String, Object?>>();
    final discovery = Completer<Object?>();
    final playCalls = <Map>[];
    const transferMethods = MethodChannel('lightly/quick_transfer');
    const transferEvents = MethodChannel('lightly/quick_transfer/events');
    final transferCalls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(transferMethods, (call) async {
      transferCalls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(transferEvents, (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(transferMethods, null);
      messenger.setMockMethodCallHandler(transferEvents, null);
    });
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'playMedia') {
        playCalls.add(call.arguments as Map);
        if (playCalls.length == 1) return playback.future;
      }
      if (call.method == 'setCastDiscoveryEnabled' &&
          (call.arguments as Map)['enabled'] == true) {
        return discovery.future;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    final store = DownloadSettingsStore.memory();
    store.save(DownloadSettings(directory: root.path, connections: 8));
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('下载目录'));
      await tester.pump();
      for (
        var attempt = 0;
        attempt < 40 && find.text('视频').evaluate().isEmpty;
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('视频'));
      for (
        var attempt = 0;
        attempt < 40 && find.text('说明.txt').evaluate().isEmpty;
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('说明.txt'), findsOneWidget);
    expect(find.text('使用此文件夹'), findsOneWidget);

    await _openTaskMenu(tester, find.byTooltip('排序'));
    final ascending = find.ancestor(
      of: find.text('名称升序'),
      matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
    );
    expect(
      tester.widget<PopupMenuItem>(ascending).height,
      fileActionMenuItemHeight,
    );
    expect(
      find.descendant(
        of: ascending,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.arrow_downward_rounded), findsOneWidget);
    await tester.tap(find.text('名称降序'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('第2集.mp4')).dy,
      lessThan(tester.getTopLeft(find.text('第10集.mp4')).dy),
    );

    final castItem = find.text('投屏到电视');
    await _openTaskMenu(tester, find.byTooltip('操作 第2集.mp4'));
    expect(castItem, findsOneWidget);
    expect(find.byIcon(Icons.cast), findsOneWidget);
    expect(find.byIcon(Icons.bolt_rounded), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(castItem);
      final dialog = find.widgetWithText(AlertDialog, '投屏到电视');
      for (var attempt = 0; attempt < 40; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (dialog.evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.widgetWithText(AlertDialog, '投屏到电视'), findsOneWidget);
    expect(playCalls, isEmpty);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();

    await _openTaskMenu(tester, find.byTooltip('操作 说明.txt'));
    expect(castItem, findsNothing);
    await tester.tap(find.text('添加到快传'));
    await tester.pumpAndSettle();
    expect(transferCalls, isEmpty);
    expect(find.text('已添加到快传发送清单'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('去发送'));
      for (var attempt = 0; attempt < 40; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (transferCalls.any((call) => call.method == 'addDownloadSources')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('发送文件'), findsOneWidget);
    expect(transferCalls.map((call) => call.method), [
      'search',
      'addDownloadSources',
    ]);
    final entries = (transferCalls.last.arguments as Map)['entries'] as List;
    expect(
      FileSystemEntity.identicalSync(
        (entries.single as Map)['path'] as String,
        video.uri.resolve('说明.txt').toFilePath(),
      ),
      isTrue,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsOneWidget);

    await tester.tap(find.text('第2集.mp4'));
    await tester.pump();
    final opened = playCalls.single;
    expect(
      FileSystemEntity.identicalSync(opened['source'] as String, episode.path),
      isTrue,
    );
    await tester.runAsync(() async {
      const codec = StandardMethodCodec();
      final snapshot = Completer<Object?>();
      await messenger.handlePlatformMessage(
        videoPlaylistChannel.name,
        codec.encodeMethodCall(
          MethodCall('list', {
            'id': opened['playlistId'],
            'source': opened['source'],
          }),
        ),
        (message) => snapshot.complete(codec.decodeEnvelope(message!)),
      );
      final playlist = (await snapshot.future) as Map;
      expect(playlist['names'], ['第2集.mp4', '第10集.mp4']);
      expect(playlist['currentIndex'], 0);
      expect(playlist['next'], isTrue);
    });
    playback.complete({'positionMs': 2500, 'playing': true, 'cast': true});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('投屏到电视'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    discovery.complete();
    expect(playCalls.last['positionMs'], 2500);
    expect(playCalls.last['playlistId'], opened['playlistId']);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsNothing);
    expect(find.text('下载目录'), findsOneWidget);
    expect(store.load().folder.relative, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('public directory jumps to real folders and watches new files', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-public-picker-');
    addTearDown(() => root.deleteSync(recursive: true));
    final public = Directory.fromUri(root.uri.resolve('Download/'))
      ..createSync();
    final lightly = Directory.fromUri(public.uri.resolve('lightly/'))
      ..createSync();
    final other = Directory.fromUri(public.uri.resolve('other/'))..createSync();
    File.fromUri(lightly.uri.resolve('original.txt')).createSync();
    final oldPublic = AndroidStorage.publicDownloads;
    final oldDirect = AndroidStorage.directPublicDownloads;
    AndroidStorage.publicDownloads = public.path;
    AndroidStorage.directPublicDownloads = public.path;
    addTearDown(() {
      AndroidStorage.publicDownloads = oldPublic;
      AndroidStorage.directPublicDownloads = oldDirect;
    });
    final store = DownloadSettingsStore.memory();
    store.save(
      DownloadSettings(
        directory: root.path,
        connections: 8,
        folder: const DownloadFolder(relative: 'lightly'),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();

    Future<void> waitForText(String text) async {
      for (var attempt = 0; attempt < 80; attempt++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text(text).evaluate().isNotEmpty) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    await tester.runAsync(() async {
      await tester.tap(find.text('下载目录'));
      await waitForText('original.txt');
    });
    await tester.pumpAndSettle();
    expect(find.text('original.txt'), findsOneWidget);

    await tester.tap(find.text('lightly'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'other');
    await tester.runAsync(() async {
      await tester.tap(find.text('前往'));
      await waitForText('暂无应用可见的文件。其他应用保存的文件可能不会显示。');
    });
    await tester.pumpAndSettle();
    expect(find.text('other'), findsOneWidget);
    expect(find.text('original.txt'), findsNothing);
    expect(find.textContaining('暂无应用可见的文件'), findsOneWidget);

    await tester.runAsync(() async {
      final partial = File.fromUri(other.uri.resolve('new.clear-part'))
        ..createSync();
      partial.renameSync(other.uri.resolve('new.txt').toFilePath());
      await waitForText('new.txt');
    });
    expect(find.text('new.txt'), findsOneWidget);

    await tester.tap(find.byType(BackButton).hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsNothing);
    expect(find.text('下载目录'), findsOneWidget);
    expect(store.load().folder.relative, 'lightly');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('local playback selects videos and opens the built-in player', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-local-video-');
    addTearDown(() => root.deleteSync(recursive: true));
    final video = File.fromUri(root.uri.resolve('视频.ts'))..createSync();
    File.fromUri(root.uri.resolve('说明.txt')).createSync();
    final store = DownloadSettingsStore.memory();
    store.save(DownloadSettings(directory: root.path, connections: 8));
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'playMedia' || call.method == 'pickLocalVideos') {
        calls.add(call);
      }
      if (call.method == 'pickLocalVideos') {
        return [
          {'uri': 'content://local/document/01', 'name': '第1集.mp4'},
          {'uri': 'content://local/document/02', 'name': '第2集.mp4'},
        ];
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final local = find.text('本地播放');
    final localX = tester.getCenter(local).dx;
    expect(localX, greaterThan(tester.getCenter(find.text('打开种子')).dx));
    expect(localX, lessThan(tester.getCenter(find.text('下载设置')).dx));

    await tester.runAsync(() async {
      await tester.tap(local);
      await tester.pump();
      for (
        var attempt = 0;
        attempt < 40 && find.text('视频.ts').evaluate().isEmpty;
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('视频.ts'), findsOneWidget);
    expect(find.text('说明.txt'), findsNothing);
    expect(find.text('使用此文件夹'), findsNothing);
    await _openTaskMenu(tester, find.byTooltip('操作 视频.ts'));
    for (final label in [
      '投屏到电视',
      '添加到快传',
      '复制',
      '移动',
      '重命名',
      '分享',
      '详细信息',
      '删除',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.byIcon(Icons.cast), findsOneWidget);
    expect(find.byIcon(Icons.bolt_rounded), findsOneWidget);
    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    expect(find.text('粘贴 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('取消粘贴'));
    await tester.pumpAndSettle();
    expect(find.text('其他位置'), findsOneWidget);

    await tester.tap(find.text('视频.ts'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'playMedia');
    final opened = calls.single.arguments as Map;
    expect(opened['title'], '视频.ts');
    expect(opened['playlistId'], isA<int>());
    expect(
      FileSystemEntity.identicalSync(opened['source'] as String, video.path),
      isTrue,
    );

    await tester.tap(find.text('其他位置'));
    await tester.pumpAndSettle();
    expect(calls.map((call) => call.method), [
      'playMedia',
      'pickLocalVideos',
      'playMedia',
    ]);
    final picked = calls.last.arguments as Map;
    expect(picked['source'], 'content://local/document/01');
    expect(picked['playlistId'], isA<int>());
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a native video request opens the shared player with its list', (
    tester,
  ) async {
    const codec = StandardMethodCodec();
    const first = 'content://local/document/01';
    const second = 'content://local/document/02';
    final messenger = tester.binding.defaultBinaryMessenger;
    final playback = Completer<void>();
    Map? opened;
    var queued = true;
    messenger.setMockMethodCallHandler(videoPlaylistChannel, (call) async {
      expect(call.method, 'takeVideoRequest');
      if (!queued) return null;
      queued = false;
      return {
        'source': first,
        'name': '第1集.mp4',
        'documents': [
          {'uri': first, 'name': '第1集.mp4'},
          {'uri': second, 'name': '第2集.mp4'},
        ],
      };
    });
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method == 'playMedia') {
        opened = call.arguments as Map;
        await playback.future;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(videoPlaylistChannel, null);
      messenger.setMockMethodCallHandler(androidDownloads, null);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await messenger.handlePlatformMessage(
      videoPlaylistChannel.name,
      codec.encodeMethodCall(const MethodCall('videoAvailable')),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(opened?['source'], first);
    final snapshot = Completer<Object?>();
    await messenger.handlePlatformMessage(
      videoPlaylistChannel.name,
      codec.encodeMethodCall(
        MethodCall('next', {'id': opened!['playlistId'], 'source': first}),
      ),
      (message) => snapshot.complete(codec.decodeEnvelope(message!)),
    );
    expect(((await snapshot.future) as Map)['media']['path'], second);
    playback.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('local playback remembers its folder and reloads the videos', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-video-folder-');
    addTearDown(() => root.deleteSync(recursive: true));
    final oldPublic = AndroidStorage.publicDownloads;
    AndroidStorage.publicDownloads = '/storage/emulated/0/Download';
    addTearDown(() => AndroidStorage.publicDownloads = oldPublic);
    final settingsFile = File.fromUri(root.uri.resolve('settings.json'));
    DownloadSettingsStore(settingsFile).save(
      DownloadSettings(
        directory: root.path,
        connections: 8,
        saveToPublicDownloads: true,
        folder: const DownloadFolder(relative: 'Downloads'),
      ),
    );

    const folderUri = 'content://local/tree/lightly';
    const folderLabel = '手机存储 / Download/lightly';
    Map<String, Object> video(String name) => {
      'name': name,
      'uri': '$folderUri/document/$name',
      'folder': false,
    };
    final sharedVideos = [video('原有.mp4')];
    var videoAccessRequests = 0;
    MethodCall? systemPlayback;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      switch (call.method) {
        case 'requestLocalVideoAccess':
          videoAccessRequests++;
          return null;
        case 'playMedia':
          systemPlayback = call;
          return null;
        case 'listDownloadFolders':
          final args = call.arguments as Map;
          if (args['treeUri'] == folderUri) return sharedVideos;
          expect(args['includeVideos'], isTrue);
          return switch (args['relative']) {
            'Downloads' => [
              video('下载目录.mp4'),
              {
                'name': '系统视频.mp4',
                'uri': 'content://media/external_primary/video/media/123',
                'folder': false,
                'readOnly': true,
              },
            ],
            'Series' => [video('系列.mp4')],
            _ => [
              {'name': 'Series', 'folder': true},
            ],
          };
        case 'pickLocalVideoFolder':
          return {'uri': folderUri, 'label': folderLabel};
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );

    Future<void> mountApp() async {
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: _PageEngine(),
            historyStore: TaskHistoryStore.memory(),
            settingsStore: DownloadSettingsStore(settingsFile),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tap(String label) async {
      await tester.tap(find.text(label).hitTestable());
      await tester.pumpAndSettle();
    }

    await mountApp();
    await tap('本地播放');
    expect(find.text('下载目录.mp4'), findsOneWidget);
    expect(find.text('系统视频.mp4'), findsOneWidget);
    expect(videoAccessRequests, 1);
    await _openTaskMenu(tester, find.byTooltip('操作 系统视频.mp4'));
    expect(find.text('投屏到电视'), findsOneWidget);
    expect(find.text('删除'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap('系统视频.mp4');
    expect(
      (systemPlayback!.arguments as Map)['source'],
      'content://media/external_primary/video/media/123',
    );
    await tap('手机 Download');
    await tap('Series');
    expect(find.text('系列.mp4'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('新建下载'), findsOneWidget);

    await tap('本地播放');
    expect(find.text('Series'), findsOneWidget);
    expect(find.text('系列.mp4'), findsOneWidget);
    await tap('打开文件夹');
    expect(find.text(folderLabel), findsOneWidget);
    expect(find.text('原有.mp4'), findsOneWidget);
    expect(find.text('系列.mp4'), findsNothing);
    await _openTaskMenu(tester, find.byTooltip('存储位置'));
    final authorized = find.ancestor(
      of: find.text('已授权文件夹'),
      matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
    );
    final panel = find.ancestor(
      of: authorized,
      matching: find.byType(Material),
    );
    expect(tester.widget<Material>(panel.first).shape, fileActionMenuShape);
    expect(
      find.descendant(
        of: authorized,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.folder_shared_outlined), findsOneWidget);
    expect(find.text('应用下载'), findsOneWidget);
    await tap('手机 Download');
    expect(find.text('Series'), findsOneWidget);
    await _openTaskMenu(tester, find.byTooltip('存储位置'));
    await tap('已授权文件夹');
    expect(find.text('原有.mp4'), findsOneWidget);

    await messenger.handlePlatformMessage(
      SystemChannels.lifecycle.name,
      const StringCodec().encodeMessage('AppLifecycleState.paused'),
      null,
    );
    sharedVideos.add(video('切回新增.mp4'));
    await messenger.handlePlatformMessage(
      SystemChannels.lifecycle.name,
      const StringCodec().encodeMessage('AppLifecycleState.resumed'),
      null,
    );
    await tester.pumpAndSettle();
    expect(find.text('切回新增.mp4'), findsOneWidget);

    await tester.tap(find.byType(BackButton).hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('新建下载'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    final saved = DownloadSettingsStore(settingsFile).load();
    expect(saved.folder.relative, 'Downloads');
    expect(saved.localVideoFolder?.folder.treeUri, folderUri);

    sharedVideos.add(video('重开新增.mp4'));
    await mountApp();
    await tap('本地播放');
    expect(find.text(folderLabel), findsOneWidget);
    expect(find.text('重开新增.mp4'), findsOneWidget);
    expect(find.text('下载目录.mp4'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('download settings save switches and thread count separately', (
    tester,
  ) async {
    final store = DownloadSettingsStore.memory();
    final engine = _PageEngine();
    store.save(
      const DownloadSettings(
        directory: '/downloads',
        connections: 8,
        httpLimitKiB: 512,
        taskLimit: 4,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    expect(find.text('下载目录'), findsOneWidget);
    expect(find.text('/downloads'), findsOneWidget);

    expect(find.text('M3U8 下载自动转 MP4'), findsNothing);
    for (final label in ['仅 Wi-Fi 下载', '下载完成提示']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('下载线程数'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('5').hitTestable());
    await tester.pumpAndSettle();
    final saved = store.load();
    expect(saved.wifiOnly, isTrue);
    expect(saved.notifyOnCompletion, isFalse);
    expect(saved.connections, 5);
    expect(saved.httpLimitKiB, 512);
    expect(saved.taskLimit, 4);

    await tester.tap(find.text('下载线程数'));
    await tester.pumpAndSettle();
    final threadSheet = find.byType(BottomSheet);
    final maxThreads = find.descendant(of: threadSheet, matching: find.text('256'));
    await tester.scrollUntilVisible(
      maxThreads,
      280,
      scrollable: find.descendant(of: threadSheet, matching: find.byType(Scrollable)),
    );
    for (final count in ['64', '128']) {
      expect(find.descendant(of: threadSheet, matching: find.text(count)), findsOneWidget);
    }
    await tester.tap(maxThreads);
    await tester.pumpAndSettle();
    expect(store.load().connections, 256);

    final advanced = find.text('高级下载设置');
    await tester.scrollUntilVisible(advanced, 180);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final limit = find.text('最大同时下载任务数');
    await tester.scrollUntilVisible(limit, 180);
    await tester.tap(limit);
    await tester.pumpAndSettle();
    final sheet = find.byType(BottomSheet);
    final option = find.descendant(of: sheet, matching: find.text('50'));
    await tester.scrollUntilVisible(
      option,
      280,
      scrollable: find.descendant(of: sheet, matching: find.byType(Scrollable)),
    );
    expect(find.descendant(of: sheet, matching: find.text('51')), findsNothing);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(store.load().taskLimit, 50);
    expect(engine.configuredTaskLimit, 50);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建下载'));
    await tester.pumpAndSettle();
    expect(find.text('256 条').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an existing HTTP task can select 2048 connections independently', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final engine = _PageEngine();
    final history = TaskHistoryStore.memory();
    final settings = DownloadSettingsStore.memory()
      ..save(const DownloadSettings(directory: '/downloads', connections: 8));
    await history.save([
      (DownloadTask('https://example.com/video.mp4', 'HTTP 文件')
            ..gid = 'http-video'
            ..filename = 'video.mp4'
            ..state = 'active'
            ..connections = 8)
          .toRecord(),
    ]);
    await tester.pumpWidget(MaterialApp(
      home: DownloadHome(downloadEngine: engine, historyStore: history, settingsStore: settings),
    ));
    await tester.pumpAndSettle();
    await _openTaskMenu(tester, find.byTooltip('更多操作'));
    final adjust = find.text('调整连接数');
    final taskMenu = tester.widget<Material>(
      find.ancestor(of: adjust, matching: find.byType(Material)).first,
    );
    await tester.tap(adjust);
    await tester.pumpAndSettle();
    for (final count in [256, 512, 1024, 2048]) {
      expect(find.text('$count 个连接'), findsOneWidget);
    }
    final maximum = find.widgetWithText(PopupMenuItem<int>, '2048 个连接');
    final selected = find.widgetWithText(PopupMenuItem<int>, '8 个连接');
    final connectionMenu = tester.widget<Material>(
      find.ancestor(of: selected, matching: find.byType(Material)).first,
    );
    expect(connectionMenu.shape, taskMenu.shape);
    expect(connectionMenu.color, taskMenu.color);
    expect(connectionMenu.surfaceTintColor, taskMenu.surfaceTintColor);
    expect(tester.widget<PopupMenuItem<int>>(maximum).height, fileActionMenuItemHeight);
    expect(find.descendant(of: selected, matching: find.byIcon(Icons.check_rounded)), findsOneWidget);
    expect(find.descendant(of: maximum, matching: find.byIcon(Icons.check_rounded)), findsNothing);
    await tester.ensureVisible(maximum);
    await tester.tap(maximum.hitTestable());
    await tester.pumpAndSettle();
    expect(engine.taskConnections, {'http-video': 2048});
    expect(history.load().single['connections'], 2048);
    expect(settings.load().connections, 8);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('download directory selects public folders in app', (
    tester,
  ) async {
    final originalPath = AndroidStorage.publicDownloads;
    AndroidStorage.publicDownloads = '/storage/emulated/0/Download';
    addTearDown(() => AndroidStorage.publicDownloads = originalPath);
    final messenger = tester.binding.defaultBinaryMessenger;
    final videoEntries = <Map<String, Object>>[];
    messenger.setMockMethodCallHandler(androidDownloads, (
      MethodCall call,
    ) async {
      switch (call.method) {
        case 'listDownloadFolders':
          return (call.arguments as Map)['relative'] == ''
              ? [
                  {'name': '视频', 'modified': 0, 'folder': true},
                  {'name': '说明.txt', 'modified': 0, 'folder': false, 'size': 5},
                ]
              : videoEntries;
        default:
          return null;
      }
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    final store = DownloadSettingsStore.memory();
    store.save(
      const DownloadSettings(directory: '/app/downloads', connections: 16),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: TaskHistoryStore.memory(),
          settingsStore: store,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存到手机 Download'));
    await tester.pumpAndSettle();
    expect(store.load().saveToPublicDownloads, isTrue);
    expect(store.load().directory, '/app/downloads');
    expect(find.text('/storage/emulated/0/Download'), findsOneWidget);
    await tester.tap(find.text('下载目录'));
    await tester.pumpAndSettle();
    expect(find.text('手机存储'), findsOneWidget);
    expect(find.text('说明.txt'), findsOneWidget);
    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无应用可见的文件'), findsOneWidget);
    videoEntries.add({'name': '新增.txt', 'folder': false});
    await tester.drag(
      find.byType(CustomScrollView).hitTestable(),
      const Offset(0, 350),
    );
    await tester.pumpAndSettle();
    expect(find.text('新增.txt'), findsOneWidget);
    await messenger.handlePlatformMessage(
      SystemChannels.lifecycle.name,
      const StringCodec().encodeMessage('AppLifecycleState.paused'),
      null,
    );
    videoEntries.add({'name': '外部新增.txt', 'folder': false});
    await messenger.handlePlatformMessage(
      SystemChannels.lifecycle.name,
      const StringCodec().encodeMessage('AppLifecycleState.resumed'),
      null,
    );
    await tester.pumpAndSettle();
    expect(find.text('外部新增.txt'), findsOneWidget);
    await tester.tap(find.text('使用此文件夹'));
    await tester.pumpAndSettle();
    expect(store.load().folder.relative, '视频');
    expect(find.text('/storage/emulated/0/Download/视频'), findsOneWidget);

    await tester.tap(find.text('下载目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('新建文件夹'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '电影');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用此文件夹'));
    await tester.pumpAndSettle();
    expect(store.load().folder.relative, '视频/电影');
    await tester.tap(find.text('保存到手机 Download'));
    await tester.pumpAndSettle();
    expect(store.load().saveToPublicDownloads, isFalse);
    expect(find.text('/app/downloads'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('completed cloud downloads keep their folder hierarchy', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final directory = Directory.systemTemp.absolute.uri.resolve('downloads/');
    final base = Directory.fromUri(directory).path;
    final history = TaskHistoryStore.memory();
    final settings = DownloadSettingsStore.memory()
      ..save(DownloadSettings(directory: base, connections: 8));

    Map<String, dynamic> cloudFile(
      String name,
      List<String> folders, {
      bool legacy = false,
      String state = 'complete',
      int? completedAt,
    }) {
      final target = Directory.fromUri(
        directory.resolve(folders.map(Uri.encodeComponent).join('/')),
      ).path;
      return {
        ...(DownloadTask('https://pan.quark.cn/s/Example', '夸克网盘')
              ..filename = name
              ..state = state
              ..completedAt = completedAt
              ..downloadDirectory = target)
            .toRecord(),
        if (!legacy) 'cloudFolderBase': base,
        if (!legacy) 'cloudFolders': folders,
      };
    }

    await history.save([
      cloudFile('正在下载.zip', ['资料集'], state: 'waiting'),
      cloudFile('单独文件.pdf', []),
      cloudFile('说明.pdf', ['资料集'], legacy: true, completedAt: 0),
      cloudFile('封面.png', ['资料集', '图片']),
      (DownloadTask('https://example.com/archive.zip', 'HTTP 文件')
            ..filename = 'archive.zip'
            ..downloadDirectory = Directory.fromUri(
              directory.resolve('资料集'),
            ).path
            ..state = 'complete')
          .toRecord(),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: history,
          settingsStore: settings,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final folder = find.text('资料集');
    final nested = find.text('图片');
    final image = find.text('封面.png');
    expect(folder, findsOneWidget);
    expect(find.text('2 个文件'), findsOneWidget);
    expect(find.text('说明.pdf'), findsNothing);
    expect(nested, findsNothing);
    expect(find.text('单独文件.pdf'), findsOneWidget);
    expect(find.text('archive.zip'), findsOneWidget);
    expect(find.text('正在下载.zip'), findsOneWidget);
    expect(
      history.load().singleWhere(
        (task) => task['filename'] == '说明.pdf',
      )['cloudFolders'],
      ['资料集'],
    );

    await tester.tap(folder);
    await tester.pumpAndSettle();
    expect(find.text('说明.pdf'), findsOneWidget);
    expect(nested, findsOneWidget);
    expect(image, findsNothing);
    await tester.tap(nested);
    await tester.pumpAndSettle();
    expect(image, findsOneWidget);
    await tester.tap(folder);
    await tester.pumpAndSettle();
    expect(image, findsNothing);

    await tester.longPress(folder);
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('选择 资料集'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);
    await tester.tap(find.byTooltip('完成编辑'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('搜索下载任务'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '封面');
    await tester.pumpAndSettle();
    expect(nested, findsOneWidget);
    expect(image, findsOneWidget);
    expect(find.text('说明.pdf'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('completed downloads show a separate MP4 conversion bar', (
    tester,
  ) async {
    final history = TaskHistoryStore.memory();
    await history.save([
      (DownloadTask('https://example.com/video.m3u8', 'HTTP 文件')
            ..state = 'complete'
            ..progress = 1
            ..progressDetail = '38 MB')
          .toRecord(),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: _PageEngine(),
          historyStore: history,
          settingsStore: DownloadSettingsStore.memory(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final page = find.byType(DownloadHome);
    final dynamic state = tester.state(page);
    final task = (state.tasks as List<DownloadTask>).single;
    final bar = find.byType(LinearProgressIndicator);
    expect(bar, findsNothing);

    task.pendingAction = '正在合并 MP4…';
    task.mp4Conversion = (fraction: null);
    tester.element(page).markNeedsBuild();
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
    expect(find.text('正在合并 MP4…'), findsOneWidget);

    task.mp4Conversion = (fraction: 0.3748);
    tester.element(page).markNeedsBuild();
    await tester.pump();
    expect(tester.widget<LinearProgressIndicator>(bar).value, 0.3748);
    expect(find.text('37.48%'), findsOneWidget);
    expect(find.text('100.00%'), findsNothing);

    task.pendingAction = null;
    task.mp4Conversion = null;
    tester.element(page).markNeedsBuild();
    await tester.pumpAndSettle();
    expect(bar, findsNothing);
    expect(find.text('37.48%'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('one download list filters active tasks and completed files', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final engine = _PageEngine();
    final history = TaskHistoryStore.memory();
    await history.save([
      (DownloadTask('https://example.com/sample.mp4', 'HTTP 文件')
            ..gid = 'http-video'
            ..state = 'active')
          .toRecord(),
      (DownloadTask('https://example.com/archive.zip', 'HTTP 文件')
            ..gid = 'http-archive'
            ..state = 'waiting')
          .toRecord(),
      (DownloadTask(
        'https://example.com/guide.pdf',
        'HTTP 文件',
      )..state = 'complete').toRecord(),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: DownloadHome(
          downloadEngine: engine,
          historyStore: history,
          settingsStore: DownloadSettingsStore.memory(),
          onBack: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SegmentedButton<int>), findsNothing);
    expect(find.text('新建下载').hitTestable(), findsOneWidget);
    final videoTitle = find.text('sample.mp4');
    expect(videoTitle, findsOneWidget);
    expect(find.text('archive.zip'), findsOneWidget);
    expect(find.text('guide.pdf'), findsOneWidget);
    List<Rect> amountSlots(String label) {
      final amount = find.text(label);
      final row = find.ancestor(of: amount, matching: find.byType(Row)).first;
      return [
        tester.getRect(amount),
        tester.getRect(
          find.descendant(of: row, matching: find.textContaining('/s')),
        ),
      ];
    }

    final initialSlots = amountSlots('1.0KB/4.0KB');
    engine.completedLength = 115 * 1024 * 1024;
    engine.totalLength = 400 * 1024 * 1024;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(amountSlots('115.0MB/400.0MB'), initialSlots);
    expect(
      tester.getTopLeft(find.text('sample.mp4')).dy,
      lessThan(tester.getTopLeft(find.text('guide.pdf')).dy),
    );
    final taskMenus = find.byTooltip('更多操作');
    final videoRow = find.ancestor(
      of: videoTitle,
      matching: find.byWidgetPredicate(
        (widget) => widget is InkWell && widget.onSecondaryTapDown != null,
      ),
    );
    final videoMenu = find.descendant(of: videoRow, matching: taskMenus);
    final titleColumn = find
        .ancestor(of: videoTitle, matching: find.byType(Column))
        .first;
    expect(tester.widget<Text>(videoTitle).style?.fontSize, 14);
    expect(
      tester.getSize(titleColumn).width,
      inInclusiveRange(
        tester.getSize(videoRow).width * .64,
        tester.getSize(videoRow).width * .67,
      ),
    );
    expect(
      amountSlots('115.0MB/400.0MB').first.top -
          tester.getRect(videoTitle).bottom,
      closeTo(2, .01),
    );
    expect(tester.getSize(videoRow).height, lessThanOrEqualTo(56));
    expect(tester.getSize(videoMenu), const Size(36, 44));
    await tester.longPress(videoTitle);
    await tester.pumpAndSettle();
    final selectedCount = find.text('已选 1 项');
    expect(selectedCount, findsOneWidget);
    for (final label in ['全选', '暂停', '删除']) {
      expect(
        tester.getCenter(find.byTooltip(label)).dy,
        closeTo(tester.getCenter(selectedCount).dy, 1),
      );
    }
    await tester.tap(find.text('archive.zip'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(videoTitle);
    await tester.pumpAndSettle();
    expect(selectedCount, findsOneWidget);
    expect(engine.videoPreviewRequests, isEmpty);
    await tester.tap(find.byTooltip('完成编辑'));
    await tester.pumpAndSettle();
    expect(selectedCount, findsNothing);

    final pause = find.text('暂停');
    final resume = find.text('继续');
    expect(taskMenus, findsNWidgets(3));
    expect(find.widgetWithText(TextButton, '暂停'), findsNothing);
    expect(find.byTooltip('边下边看'), findsNothing);
    await _openTaskMenu(tester, videoMenu);
    final play = find.text('边下边看');
    final cast = find.text('投屏到电视');
    expect(play, findsOneWidget);
    expect(cast, findsOneWidget);
    expect(
      tester.getTopLeft(cast).dy - tester.getTopLeft(play).dy,
      closeTo(fileActionMenuItemHeight, 1),
    );
    await tester.runAsync(() async {
      await tester.tap(cast);
      await tester.pump();
    });
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AlertDialog, '投屏到电视'), findsOneWidget);
    expect(engine.videoPreviewRequests, ['http-video']);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();

    await _openTaskMenu(tester, videoMenu);
    await tester.tap(pause);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(engine.states, {'http-video': 'paused', 'http-archive': 'waiting'});
    await _openTaskMenu(tester, videoMenu);
    expect(resume, findsOneWidget);
    await tester.tap(resume);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(engine.states.values, everyElement('waiting'));

    await tester.tap(find.text('格式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    expect(find.text('sample.mp4'), findsOneWidget);
    expect(find.text('archive.zip'), findsNothing);
    expect(find.text('guide.pdf'), findsNothing);

    await tester.tap(find.text('全部暂停'));
    await tester.pumpAndSettle();
    expect(engine.states.values, everyElement('paused'));
    await tester.tap(find.text('全部继续'));
    await tester.pumpAndSettle();
    expect(engine.states.values, everyElement('waiting'));

    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部格式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('状态'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(MenuItemButton, '已完成'));
    await tester.pumpAndSettle();
    expect(find.text('guide.pdf'), findsOneWidget);
    expect(find.text('sample.mp4'), findsNothing);

    expect(find.text('网盘下载'), findsNothing);
    await tester.tap(find.text('下载设置'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('返回下载'), findsOneWidget);
    expect(find.text('新建下载'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('sample.mp4'), findsOneWidget);
    expect(find.text('guide.pdf'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a renamed download opens its send list from the snackbar', (
    tester,
  ) async {
    await tester.runAsync(() async {
      const methods = MethodChannel('lightly/quick_transfer');
      const events = MethodChannel('lightly/quick_transfer/events');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        return null;
      });
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(methods, null);
        messenger.setMockMethodCallHandler(events, null);
      });

      final root = Directory.systemTemp.createTempSync('lightly-rename-');
      addTearDown(() => root.deleteSync(recursive: true));
      final original = File.fromUri(root.uri.resolve('before.pdf'))
        ..writeAsStringSync('download');
      final renamed = File.fromUri(root.uri.resolve('after.pdf'));
      final history = TaskHistoryStore.memory();
      final engine = _DirectDownloadEngine()..output = original;
      await history.save([
        (DownloadTask('https://example.com/before.pdf', 'HTTP 文件')
              ..gid = 'http-direct'
              ..state = 'complete'
              ..filename = 'before.pdf'
              ..outputPath = original.path
              ..downloadDirectory = root.path)
            .toRecord(),
      ]);
      Future<void> until(bool Function() ready) async {
        for (var attempt = 0; attempt < 40; attempt++) {
          await tester.pump(const Duration(milliseconds: 25));
          if (ready()) return;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(ready(), isTrue);
      }

      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: engine,
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory(),
          ),
        ),
      );
      await until(() => find.text('before.pdf').evaluate().isNotEmpty);
      final menu = find.byTooltip('更多操作');
      await _openTaskMenu(tester, menu);
      await tester.tap(find.text('重命名'));
      await tester.pumpAndSettle();
      expect(find.text('.pdf'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField), 'after');
      await tester.tap(find.text('保存'));
      await until(() => history.load().single['filename'] == 'after.pdf');
      await tester.pumpAndSettle();
      expect(renamed.readAsStringSync(), 'download');
      expect(original.existsSync(), isFalse);
      expect(
        FileSystemEntity.identicalSync(
          history.load().single['outputPath'] as String,
          renamed.path,
        ),
        isTrue,
      );
      expect(find.text('after.pdf'), findsOneWidget);

      await _openTaskMenu(tester, menu);
      await tester.tap(find.text('添加到快传'));
      await until(() => find.text('已添加到快传发送清单').evaluate().isNotEmpty);
      expect(find.byType(QuickTransferPage), findsNothing);
      await tester.pumpAndSettle();
      await tester.tap(find.text('去发送'));
      await until(
        () => calls.any((call) => call.method == 'addDownloadSources'),
      );
      expect(find.text('发送文件'), findsOneWidget);
      expect(calls.map((call) => call.method), [
        'search',
        'addDownloadSources',
      ]);
      expect(calls.last.arguments, {
        'entries': [
          {'path': history.load().single['outputPath']},
        ],
      });
      await messenger.handlePlatformMessage(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'sendDraft': {
            'status': 'selected',
            'files': 1,
            'bytes': 8,
            'contents': [
              {
                'path': ['after.pdf'],
                'folder': false,
                'bytes': 8,
              },
            ],
          },
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(QuickTransferPage),
          matching: find.text('after.pdf'),
        ),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(QuickTransferPage), findsNothing);
      expect(find.text('下载'), findsOneWidget);

      // The engine may still return the original path after a rename.
      original.writeAsStringSync('other file');
      await _openTaskMenu(tester, menu);
      await tester.tap(find.text('删除任务和文件'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await until(() => history.load().isEmpty);
      expect(renamed.existsSync(), isFalse);
      expect(original.readAsStringSync(), 'other file');
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('a pasted M3U8 starts directly and retries cached HLS work', (
    tester,
  ) async {
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        final directory = Directory.systemTemp.createTempSync('direct-hls-');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final origin = 'http://127.0.0.1:${server.port}';
        final requests = <String>[];
        var failSecond = true;
        server.listen((request) async {
          final path = request.uri.path;
          requests.add(path);
          if (request.headers.value(HttpHeaders.refererHeader) != '$origin/') {
            request.response.statusCode = HttpStatus.forbidden;
            await request.response.close();
            return;
          }
          switch (path) {
            case '/video.M3U8':
              request.response.write(
                '#EXTM3U\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
              );
            case '/a.ts':
              request.response.add([0x47, 1, 2]);
            case '/b.ts':
              if (failSecond) {
                request.response.statusCode = HttpStatus.forbidden;
              } else {
                request.response.add([0x47, 3, 4]);
              }
          }
          await request.response.close();
        });
        final history = TaskHistoryStore.memory();
        final settings = DownloadSettingsStore.memory();
        settings.save(
          DownloadSettings(directory: directory.path, connections: 1),
        );
        Future<void> untilState(String state, {bool done = false}) async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (DateTime.now().isBefore(deadline)) {
            final task = history.load().singleOrNull;
            if (task?['state'] == state && (!done || task?['progress'] == 1)) {
              return;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
          fail('Expected state $state. History: ${history.load()}');
        }

        try {
          await tester.pumpWidget(
            MaterialApp(
              home: DownloadHome(
                downloadEngine: _PageEngine(),
                historyStore: history,
                settingsStore: settings,
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('新建下载'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.widgetWithText(TextField, '粘贴下载链接，每行一个。'),
            '$origin/video.M3U8?token=42',
          );
          await tester.pump();
          await tester.tap(find.text('立即下载'));
          await untilState('error');
          final failed = history.load().single;
          expect(failed['gid'], startsWith('hls-'));
          expect(requests, ['/video.M3U8', '/a.ts', '/b.ts']);
          failSecond = false;
          await tester.pumpAndSettle();
          await _openTaskMenu(tester, find.byTooltip('更多操作'));
          await tester.tap(find.text('重试'));
          await untilState('complete', done: true);
          final completed = history.load().single;
          expect(completed['gid'], failed['gid']);
          expect(requests, [
            '/video.M3U8',
            '/a.ts',
            '/b.ts',
            '/video.M3U8',
            '/b.ts',
          ]);
          final playlist = File(completed['outputPath'] as String);
          expect(await playlist.readAsString(), contains('segments/1'));
          final folder = playlist.parent.path;
          expect(await File('$folder/segments/0').readAsBytes(), [0x47, 1, 2]);
          expect(await File('$folder/segments/1').readAsBytes(), [0x47, 3, 4]);
          expect(completed['filename'], 'video.m3u8');
        } finally {
          await tester.pumpWidget(const SizedBox());
          await server.close(force: true);
          await directory.delete(recursive: true);
        }
      }, _PageHttpOverrides()),
    );
  });

  testWidgets('downloads the chosen HLS quality with the edited filename', (
    tester,
  ) async {
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        final directory = Directory.systemTemp.createTempSync('hls-options-');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final requests = <String>[];
        server.listen((request) async {
          requests.add(request.uri.path);
          switch (request.uri.path) {
            case '/master.m3u8':
              request.response.write(
                '#EXTM3U\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720\n'
                '720p.m3u8\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=3600000,RESOLUTION=1920x1080\n'
                '1080p.m3u8?token=sample\n',
              );
            case '/1080p.m3u8':
              expect(request.uri.queryParameters['token'], 'sample');
              request.response.write(
                '#EXTM3U\n#EXTINF:2,\n1080.ts\n#EXT-X-ENDLIST',
              );
            case '/1080.ts':
              request.response.add([0x47, 10, 80]);
            default:
              request.response.statusCode = HttpStatus.notFound;
          }
          await request.response.close();
        });
        final history = TaskHistoryStore.memory();
        final settings = DownloadSettingsStore.memory();
        settings.save(
          DownloadSettings(directory: directory.path, connections: 1),
        );
        final origin = 'http://127.0.0.1:${server.port}';

        Future<void> until(bool Function() condition) async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!condition() && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
          expect(condition(), isTrue);
        }

        try {
          await tester.pumpWidget(
            MaterialApp(
              home: DownloadHome(
                downloadEngine: _PageEngine(),
                historyStore: history,
                settingsStore: settings,
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('新建下载'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.widgetWithText(TextField, '粘贴下载链接，每行一个。'),
            '$origin/master.m3u8',
          );
          await tester.pump();
          expect(find.text('下载选项'), findsOneWidget);
          await tester.tap(find.text('立即下载'));
          await until(() => find.text('保存文件名').evaluate().isNotEmpty);
          await tester.pumpAndSettle();
          expect(history.load(), isEmpty);
          expect(requests, ['/master.m3u8']);
          expect(find.text('master'), findsOneWidget);
          await tester.tap(find.text('720p · 1800 kbps').hitTestable());
          await tester.pumpAndSettle();
          await tester.tap(find.text('1080p · 3600 kbps').last);
          await tester.pumpAndSettle();
          final filename = find.widgetWithText(TextField, '保存文件名');
          await tester.enterText(filename, '../视频');
          await tester.tap(find.text('开始下载'));
          await tester.pumpAndSettle();
          expect(find.text('文件名中含有不可用的字符'), findsOneWidget);
          await tester.enterText(filename, '自选画质.mp4');
          await tester.tap(find.text('开始下载'));
          await until(() => history.load().singleOrNull?['progress'] == 1);
          final task = history.load().single;
          expect(task['source'], '$origin/master.m3u8');
          expect(task['hlsVariantUrl'], '$origin/1080p.m3u8?token=sample');
          expect(task['filename'], '自选画质.m3u8');
          expect(requests, ['/master.m3u8', '/1080p.m3u8', '/1080.ts']);
          final playlist = File(task['outputPath'] as String);
          expect(await playlist.readAsString(), contains('segments/0'));
          final segment = File('${playlist.parent.path}/segments/0');
          expect(await segment.readAsBytes(), [0x47, 10, 80]);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await server.close(force: true);
          await directory.delete(recursive: true);
        }
      }, _PageHttpOverrides()),
    );
  });

  testWidgets(
    'HLS limits concurrent tasks and fills slots after pause, completion and failure',
    (tester) async {
      Future<void> until(bool Function() condition) async {
        final deadline = DateTime.now().add(const Duration(seconds: 6));
        while (!condition() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(condition(), isTrue);
      }

      Future<void> firstEpisodeAction(String label) async {
        final row = find.ancestor(
          of: find.text('第一集.m3u8'),
          matching: find.byType(InkWell),
        );
        await tester.tap(
          find.descendant(of: row, matching: find.byTooltip('更多操作')),
        );
        final action = find.text(label).hitTestable();
        await until(() => action.evaluate().isNotEmpty);
        await tester.tap(action);
      }

      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          final directory = Directory.systemTemp.createTempSync(
            'lightly-hls-queue-',
          );
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final releases = List.generate(5, (_) => Completer<void>());
          final requested = <int>[];
          server.listen((request) async {
            final segments = request.uri.pathSegments;
            final id = int.parse(segments.first);
            final response = request.response;
            try {
              if (segments.last == 'video.m3u8') {
                response.write(
                  '#EXTM3U\n#EXTINF:2,\nclip.ts\n#EXT-X-ENDLIST\n',
                );
              } else {
                requested.add(id);
                await releases[id - 1].future;
                if (id == 4) {
                  response.statusCode = HttpStatus.forbidden;
                } else {
                  response.add([0x47, id]);
                }
              }
              await response.close();
            } on Exception {
              // Pausing a task closes its response before the test releases it.
            }
          });
          final history = TaskHistoryStore.memory();
          final settings = DownloadSettingsStore.memory();
          final unfinishedDownloads = ValueNotifier<int>(0);
          addTearDown(unfinishedDownloads.dispose);
          settings.save(
            DownloadSettings(
              directory: directory.path,
              connections: 1,
              taskLimit: 2,
            ),
          );
          await history.save([
            for (var id = 1; id <= 5; id++)
              (DownloadTask(
                      'http://127.0.0.1:${server.port}/$id/video.m3u8',
                      '网页视频',
                    )
                    ..gid = 'hls-episode-$id'
                    ..filename = switch (id) {
                      1 => '第一集.m3u8',
                      2 || 3 => '同名视频.m3u8',
                      _ => '第 $id 集.m3u8',
                    }
                    ..state = 'complete'
                    ..outputPath = '${directory.path}/.hls-episode-$id.m3u8'
                    ..processesHls = true)
                  .toRecord(),
          ]);
          Map<String, dynamic> task(int id) => history.load().singleWhere(
            (record) => record['gid'] == 'hls-episode-$id',
          );
          bool completed(int id) =>
              task(id)['state'] == 'complete' &&
              task(id)['hlsPending'] == null &&
              task(id)['progress'] == 1;

          try {
            await tester.pumpWidget(
              MaterialApp(
                home: DownloadHome(
                  downloadEngine: _PageEngine(),
                  historyStore: history,
                  settingsStore: settings,
                  unfinishedDownloads: unfinishedDownloads,
                ),
              ),
            );
            await until(() => requested.length >= 2);
            expect(requested, unorderedEquals([1, 2]));
            expect(unfinishedDownloads.value, 5);
            expect(find.text('等待下载视频分片…'), findsWidgets);

            await firstEpisodeAction('暂停');
            await until(() => requested.contains(3));
            expect(requested, unorderedEquals([1, 2, 3]));
            expect(task(1)['hlsPaused'], isTrue);
            expect(unfinishedDownloads.value, 5);

            await firstEpisodeAction('继续');
            await until(() => task(1)['hlsPaused'] == null);
            expect(requested, hasLength(3));

            releases[1].complete();
            releases[2].complete();
            await until(() => requested.contains(4) && requested.contains(5));
            expect(requested.where((value) => value == 1), hasLength(1));
            await until(
              () =>
                  completed(2) &&
                  completed(3) &&
                  unfinishedDownloads.value == 3,
            );
            final second = File(task(2)['outputPath'] as String);
            final third = File(task(3)['outputPath'] as String);
            expect(second.path, isNot(third.path));
            expect(
              await File('${second.parent.path}/segments/0').readAsBytes(),
              [0x47, 2],
            );
            expect(
              await File('${third.parent.path}/segments/0').readAsBytes(),
              [0x47, 3],
            );

            releases[3].complete();
            await until(
              () => requested.where((value) => value == 1).length == 2,
            );
            expect(task(4)['state'], 'error');
            releases[0].complete();
            releases[4].complete();
            await until(
              () =>
                  completed(1) &&
                  completed(5) &&
                  unfinishedDownloads.value == 1,
            );
          } finally {
            for (final release in releases) {
              if (!release.isCompleted) release.complete();
            }
            await tester.pumpWidget(const SizedBox());
            await server.close(force: true);
            await directory.delete(recursive: true);
          }
        }, _PageHttpOverrides()),
      );
    },
  );

  testWidgets(
    'a paused HLS task retains its progress and resumes after launch',
    (tester) async {
      Future<void> until(bool Function() condition) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!condition() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(condition(), isTrue);
      }

      Future<void> selectMenuAction(String label) async {
        await tester.tap(find.byTooltip('更多操作'));
        final action = find.text(label).hitTestable();
        await until(() => action.evaluate().isNotEmpty);
        await tester.tap(action);
      }

      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          final directory = Directory.systemTemp.createTempSync(
            'lightly-pause-',
          );
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final releaseSecond = Completer<void>();
          var firstRequests = 0;
          var secondRequests = 0;
          server.listen((request) async {
            switch (request.uri.path) {
              case '/video.m3u8':
                request.response.write(
                  '#EXTM3U\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
                );
              case '/a.ts':
                firstRequests++;
                request.response.add([0x47, 1, 2]);
              case '/b.ts':
                secondRequests++;
                await releaseSecond.future;
                request.response.add([0x47, 3, 4]);
            }
            await request.response.close();
          });
          final history = TaskHistoryStore.memory();
          final source = 'http://127.0.0.1:${server.port}/video.m3u8';
          await history.save([
            (DownloadTask(source, '网页视频')
                  ..gid = 'http-hls'
                  ..state = 'complete'
                  ..outputPath = '${directory.path}/video.m3u8'
                  ..processesHls = true)
                .toRecord(),
          ]);

          final app = MaterialApp(
            home: DownloadHome(
              downloadEngine: _PageEngine(),
              historyStore: history,
              settingsStore: DownloadSettingsStore.memory(),
            ),
          );
          try {
            await tester.pumpWidget(app);
            await until(
              () =>
                  secondRequests == 1 &&
                  find.text('3B/6B').evaluate().isNotEmpty,
            );
            final folderName =
                history.load().single['hlsPackageFolder'] as String;
            final folder = Directory('${directory.path}/$folderName');
            expect(File('${folder.path}/segments/0').existsSync(), isTrue);
            expect(
              File('${folder.path}/$folderName.m3u8').existsSync(),
              isFalse,
            );
            await selectMenuAction('暂停');
            await until(() => find.textContaining('已暂停').evaluate().isNotEmpty);
            expect(history.load().single['hlsPaused'], isTrue);
            expect(history.load().single['progress'], 0.5);

            await tester.pumpWidget(const SizedBox());
            await tester.pumpWidget(app);
            await tester.pump(const Duration(seconds: 1));
            expect(find.text('全部继续'), findsOneWidget);
            expect(secondRequests, 1);
            releaseSecond.complete();
            await selectMenuAction('继续');
            await until(
              () =>
                  history.load().single['hlsPackageFolder'] == null &&
                  history.load().single['progress'] == 1,
            );
            expect([firstRequests, secondRequests], [1, 2]);
            expect(history.load().single['hlsPaused'], isNull);
            expect(
              File('${folder.path}/$folderName.m3u8').existsSync(),
              isTrue,
            );
            await tester.tap(find.byTooltip('更多操作'));
            await until(() => find.text('打开下载文件夹').evaluate().isNotEmpty);
            expect(find.text('暂停'), findsNothing);
          } finally {
            if (!releaseSecond.isCompleted) releaseSecond.complete();
            await tester.pumpWidget(const SizedBox());
            await server.close(force: true);
            await directory.delete(recursive: true);
          }
        }, _PageHttpOverrides()),
      );
    },
  );
}
