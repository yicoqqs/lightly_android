import 'dart:io';

import 'package:lightly_android/main.dart' show DownloadTask;
import 'package:lightly_android/task_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('transfer amounts use a compact label for known and unknown totals', () {
    final task = DownloadTask('https://example.com/video.mp4', 'HTTP 文件')
      ..state = 'active'
      ..downloadedBytes = 1024;
    expect(task.downloadAmounts, '1.0KB/—');
    task.totalDownloadBytes = 4096;
    expect(task.downloadAmounts, '1.0KB/4.0KB');
    task.hlsDownloading = true;
    expect(task.downloadAmounts, '1.0KB/4.0KB');
  });

  test('playback position survives completion and history reload', () async {
    final store = TaskHistoryStore.memory();
    final original = DownloadTask.fromRecord({
      'source': 'https://example.com/video.mp4',
      'state': 'active',
    });
    expect(original.playbackPositionMs, 0);
    original.playbackPositionMs = 43210;
    await store.save([original.toRecord()]);
    final completed = DownloadTask.fromRecord(store.load().single)
      ..state = 'complete'
      ..outputPath = 'video.mp4';
    expect(completed.playbackPositionMs, 43210);

    await store.save([completed.toRecord()]);
    final reopened = DownloadTask.fromRecord(store.load().single);
    expect(reopened.playbackPositionMs, 43210);
    reopened.playbackPositionMs = 0;
    expect(reopened.toRecord(), isNot(contains('playbackPositionMs')));
  });

  test('task history survives disk reload and can be updated', () async {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_history_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}tasks.json');
    final store = TaskHistoryStore(file);
    final first = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'waiting'},
    ]);
    final latest = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'complete'},
    ]);
    await Future.wait([first, latest]);
    final reopened = TaskHistoryStore(file);
    expect(reopened.load().single['state'], 'complete');
  });

  test(
    'stale windows preserve additions, independent changes and deletions',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'lightly-history-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File.fromUri(directory.uri.resolve('tasks.json'));
      final first = TaskHistoryStore(file);
      final second = TaskHistoryStore(file);
      await file.writeAsString('[{"source":"legacy","state":"complete"}]');
      final previous = first.load().single;
      final stale = second.load().single;
      await first.save([
        {...previous, 'filename': 'renamed.mp4'},
        {'recordId': 'new', 'source': 'new', 'state': 'waiting'},
      ]);
      await second.save([
        {...stale, 'playbackPositionMs': 3000},
      ]);
      final merged = first.load();
      expect(merged, [
        {...previous, 'filename': 'renamed.mp4', 'playbackPositionMs': 3000},
        {'recordId': 'new', 'source': 'new', 'state': 'waiting'},
      ]);
      await first.save([merged.last]);
      await second.save([
        {...stale, 'playbackPositionMs': 9000},
      ]);
      expect(first.load(), [merged.last]);
    },
  );
}
