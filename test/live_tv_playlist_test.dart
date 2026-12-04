import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/live_tv_playlist.dart';

void main() {
  test(
    'imports UTF-8 channel files with groups and skips unsupported streams',
    () {
      final playlist = LiveTvPlaylist.fromFile(
        '电视.m3u',
        utf8.encode('''\uFEFF#EXTM3U
#EXTINF:-1 tvg-name="ignored, comma" group-title="央视",新闻, HD
https://tv.example/a.m3u8?token=a%2Bb&options=1,2
#EXTINF:-1,音乐
#EXTGRP:电台
http://tv.example/music.ts
#EXTINF:-1,组播
udp://239.1.2.3:1234
'''),
      );
      expect(playlist.channels.map((channel) => channel.name), [
        '新闻, HD',
        '音乐',
      ]);
      expect(playlist.channels.map((channel) => channel.group), ['央视', '电台']);
      expect(
        playlist.channels.first.url.toString(),
        'https://tv.example/a.m3u8?token=a%2Bb&options=1,2',
      );
      expect(playlist.skipped, 1);
    },
  );

  test(
    'accepts pasted channel text and rejects webpages or local HLS segments',
    () {
      final playlist = LiveTvPlaylist.parse('''
本地,#genre#
社区台,http://tv.example/community.m3u8
社区台,http://tv.example/community.m3u8
https://tv.example/other
''', name: 'Pasted');
      expect(playlist.channels.map((channel) => channel.name), [
        '社区台',
        'other',
      ]);
      expect(playlist.channels.first.group, '本地');
      for (final invalid in [
        '<!DOCTYPE html>\nhttps://tv.example/a.m3u8',
        '#EXTM3U\n#EXT-X-TARGETDURATION:6\nhttps://tv.example/segment.ts',
        '#EXTM3U\n#EXTINF:-1,Local\nfile:///path/video.mp4',
      ]) {
        expect(
          () => LiveTvPlaylist.parse(invalid, name: 'Invalid'),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'imports subscriptions through redirects and treats HLS as one channel',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        final response = request.response;
        switch (request.uri.path) {
          case '/playlist':
            response.statusCode = HttpStatus.found;
            response.headers.set(
              HttpHeaders.locationHeader,
              '/lists/channels.m3u',
            );
          case '/lists/channels.m3u':
            response.write('#EXTM3U\n#EXTINF:-1,Live\n../streams/local.m3u8\n');
          default:
            response.write('#EXTM3U\n#EXT-X-TARGETDURATION:6\nsegment.ts\n');
        }
        response.close();
      });
      final address = 'http://127.0.0.1:${server.port}';
      final playlist = await LiveTvPlaylist.fromUrl('$address/playlist');
      expect(playlist.subscription.toString(), '$address/playlist');
      expect(
        playlist.channels.single.url.toString(),
        '$address/streams/local.m3u8',
      );
      final hls = await LiveTvPlaylist.fromUrl('$address/streams/local.m3u8');
      expect(hls.channels.single.url.toString(), '$address/streams/local.m3u8');
    },
  );

  test('migrates a saved M3U and manual channels with their selection', () {
    final directory = Directory.systemTemp.createTempSync('lightly-tv-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    final playlist = LiveTvPlaylist.parse('''
#EXTM3U
#EXTINF:-1,One
https://tv.example/one.m3u8
#EXTINF:-1,Two
https://tv.example/two.m3u8
''', name: 'My stations');
    final manual = Uri.parse('https://tv.example/manual.m3u8');
    final legacy = playlist.addManualChannel('Manual', manual).withChecks({
      manual: LiveTvCheck.playable,
    });
    final json = legacy.toJson()
      ..['subscription'] = 'https://tv.example/list.m3u';
    file.writeAsStringSync(jsonEncode(json));

    final restored = LiveTvLibrary.read(file);
    expect(restored.activeSource, isNull);
    expect(restored.current.channels[restored.current.selected].name, 'Manual');
    expect(restored.manual.checks[manual], LiveTvCheck.playable);
    expect(restored.sources.single.name, 'My stations');
    expect(restored.sources.single.channels.map((channel) => channel.name), [
      'One',
      'Two',
    ]);
    expect(
      restored.sources.single.subscription.toString(),
      'https://tv.example/list.m3u',
    );
  });

  test('retains other sources, manual channels and selections on refresh', () {
    final directory = Directory.systemTemp.createTempSync(
      'lightly-tv-sources-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    final firstUrl = Uri.parse('https://tv.example/list.m3u');
    final first = LiveTvPlaylist.parse(
      'One,https://tv.example/one\nTwo,https://tv.example/two',
      name: 'list.m3u',
      subscription: firstUrl,
    );
    final second = LiveTvPlaylist.parse(
      'Elsewhere,https://other.example/news',
      name: 'list.m3u',
      subscription: Uri.parse('https://other.example/list.m3u'),
    );
    final empty = LiveTvLibrary();
    final library = empty
        .updateCurrent(
          empty.manual.addManualChannel(
            'Manual',
            Uri.parse('https://tv.example/manual.m3u8'),
          ),
        )
        .importSource(first)
        .updateCurrent(first.select(1))
        .importSource(second);
    final secondChannel = second.channels.single;
    final refreshed = LiveTvPlaylist.parse(
      'Two,https://tv.example/two-new\nOne,https://tv.example/one',
      name: 'list.m3u',
      subscription: firstUrl,
    );

    library
        .updateCurrent(
          library.current.withChecks({secondChannel.url: LiveTvCheck.playable}),
        )
        .refreshSource(0, refreshed)
        .save(file);
    final restored = LiveTvLibrary.read(file);
    expect(restored.sources.map((source) => source.name), [
      'list.m3u',
      'list.m3u (2)',
    ]);
    expect(restored.activeSource, 1);
    expect(restored.current.channels.single.name, 'Elsewhere');
    expect(restored.current.checks[secondChannel.url], LiveTvCheck.playable);
    final updated = restored.selectSource(0).current;
    expect(
      updated.channels[updated.selected].url.toString(),
      'https://tv.example/two-new',
    );
    expect(restored.selectSource(null).current.channels.single.name, 'Manual');
  });
}
