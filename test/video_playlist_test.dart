import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/video_playlist.dart';

void main() {
  late Directory directory;
  late File first;
  late File second;
  late File last;

  File video(String name) => File.fromUri(directory.uri.resolve(name));

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('lightly-playlist-');
    first = await video('第1集.mp4').create();
    second = await video('第2集.mp4').create();
    last = await video('第10集.MKV').create();
    await video('第1集.srt').create();
    await Directory.fromUri(directory.uri.resolve('extras/')).create();
    await video('extras/extra.mp4').create();
  });

  tearDown(() => directory.delete(recursive: true));

  test(
    'uses the Windows directory scope and natural filename ordering',
    () async {
      final playlist = (await VideoPlaylist.load(first.path))!;
      expect(playlist.items.map((it) => it.name), [
        '第1集.mp4',
        '第2集.mp4',
        '第10集.MKV',
      ]);
      expect(playlist.adjacent(forward: false), isNull);
      expect(playlist.nextOnEnd, 1);
      playlist.currentIndex = 2;
      expect(playlist.nextOnEnd, isNull);
      expect(
        await VideoPlaylist.load('http://127.0.0.1:9999/preview/x'),
        isNull,
      );
    },
  );

  test(
    'repeat wraps the list and shuffle visits every video in each cycle',
    () async {
      final playlist = (await VideoPlaylist.load(last.path))!;
      playlist.setMode(VideoPlaylistMode.repeat);
      expect(playlist.nextOnEnd, 0);
      playlist.currentIndex = 0;
      expect(playlist.adjacent(forward: false), 2);
      playlist.setMode(VideoPlaylistMode.shuffle);
      final visited = {playlist.currentIndex};
      for (var index = 1; index < playlist.items.length; index++) {
        final previous = playlist.currentIndex;
        playlist.currentIndex = playlist.nextOnEnd!;
        expect(visited.add(playlist.currentIndex), isTrue);
        expect(playlist.adjacent(forward: false), previous);
      }
      expect(playlist.nextOnEnd, 0);
    },
  );

  test(
    'selected documents use the same playback order and switching',
    () async {
      const first = 'content://media/external/downloads/1';
      const second = 'content://media/external/downloads/2';
      final session = VideoPlaylistSession(
        documents: const [
          (path: second, name: '第10集.mp4'),
          (path: first, name: '第2集.mp4'),
        ],
        resumePosition: (_) => 0,
        savePosition: (_, _) {},
      );
      final list = await session.handle(
        const MethodCall('list', {'source': first}),
      );
      expect(list!['names'], ['第2集.mp4', '第10集.mp4']);
      expect(list['currentIndex'], 0);
      final next = await session.handle(
        const MethodCall('ended', {'source': first}),
      );
      expect(next!['media'], {
        'path': second,
        'title': '第10集.mp4',
        'positionMs': 0,
      });
    },
  );

  test(
    'native switches share mode, save the previous video and resume the next',
    () async {
      final positions = {second.path: 12500};
      final session = VideoPlaylistSession(
        resumePosition: (path) => positions[path] ?? 0,
        savePosition: (path, position) => positions[path] = position,
      );
      Future<Map<String, Object?>> request(
        String action,
        File file, [
        int? index,
      ]) async => (await session.handle(
        MethodCall(action, {
          'source': file.path,
          'positionMs': action == 'ended' ? 0 : 4567,
          'index': index,
        }),
      ))!;

      final listed = await request('list', first);
      expect(listed['mode'], 0);
      expect(listed['next'], isTrue);
      expect(listed['previous'], isFalse);
      final selected = await request('next', first);
      expect(selected['currentIndex'], 1);
      expect(selected['media'], {
        'path': second.path,
        'title': '第2集.mp4',
        'positionMs': 12500,
      });
      expect(positions[first.path], 4567);
      expect((await request('ended', last))['media'], isNull);
      expect((await request('mode', last, 1))['mode'], 1);
      final repeated = await request('ended', last);
      expect((repeated['media'] as Map)['path'], first.path);
      expect(positions[last.path], 0);
      final added = await video('第3集.mp4').create();
      final rescanned = await request('list', first);
      expect(rescanned['mode'], 1);
      expect(rescanned['names'], contains('第3集.mp4'));
      await added.delete();
    },
  );

  test('repeat keeps a single video eligible to start over', () async {
    final only = await video('extras/extra.mp4').create();
    final playlist = (await VideoPlaylist.load(only.path))!;
    playlist.setMode(VideoPlaylistMode.repeat);
    expect(playlist.adjacent(forward: true), isNull);
    expect(playlist.nextOnEnd, 0);
  });
}
