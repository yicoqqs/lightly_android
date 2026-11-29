import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/cast_server.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/video_playlist.dart';

class _CastTestHttpOverrides extends HttpOverrides {}

final class _CastTestFiles extends IOOverrides {
  _CastTestFiles(this.deviceFile);

  final File deviceFile;

  @override
  File createFile(String path) =>
      path.endsWith('cast-device.json') ? deviceFile : super.createFile(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _CastTestHttpOverrides();
  test('parses range headers', () {
    expect(CastServer.parseRangeForTest(null, 1000), (0, 1000));
    expect(CastServer.parseRangeForTest('bytes=0-99', 1000), (0, 100));
    expect(CastServer.parseRangeForTest('bytes=10-', 1000), (10, 1000));
    expect(CastServer.parseRangeForTest('bytes=-200', 1000), (800, 1000));
    expect(CastServer.parseRangeForTest('bytes=999-', 1000), (999, 1000));
    expect(CastServer.parseRangeForTest('bytes=1000-', 1000), isNull);
    expect(CastServer.parseRangeForTest('bytes=0-1,4-5', 1000), isNull);
  });

  test('serves a local file with range requests', () async {
    final directory = await Directory.systemTemp.createTemp('cast-test');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video.mp4');
    final bytes = List<int>.generate(1000, (index) => index % 256);
    await file.writeAsBytes(bytes);

    final server = await CastServer.start(
      media: file.path,
      page: '',
      title: '测试视频',
      host: '127.0.0.1',
    );
    addTearDown(server.close);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final head = await client.headUrl(Uri.parse(server.playUrl));
    head.headers.set('getcontentFeatures.dlna.org', '1');
    final info = await head.close();
    expect(
      info.headers.value('contentFeatures.dlna.org'),
      server.dlnaContentFeatures,
    );
    expect(server.dlnaContentFeatures, contains('DLNA.ORG_OP=01'));
    expect(info.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    await info.drain<void>();

    final request = await client.getUrl(Uri.parse(server.playUrl));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=10-19');
    final response = await request.close();
    expect(response.statusCode, 206);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 10-19/1000',
    );
    final body = await response.fold<List<int>>(
      [],
      (acc, chunk) => acc..addAll(chunk),
    );
    expect(body, bytes.sublist(10, 20));
  });

  test('serves bounded byte ranges of a selected Android document', () async {
    final bytes = Uint8List.fromList(
      List.generate(1024, (index) => index % 256),
    );
    final methods = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      methods.add(call.method);
      final arguments = call.arguments as Map;
      switch (call.method) {
        case 'openCastDocument':
          expect(arguments['uri'], 'content://media/external/downloads/1');
          return {'id': 5, 'length': bytes.length};
        case 'readCastDocument':
          expect(arguments['id'], 5);
          final offset = arguments['offset'] as int;
          return bytes.sublist(offset, offset + (arguments['length'] as int));
        case 'closeCastDocument':
          expect(arguments['id'], 5);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    final server = await CastServer.start(
      media: 'content://media/external/downloads/1',
      page: '',
      title: '视频.mp4',
      host: '127.0.0.1',
    );
    final client = HttpClient();
    try {
      final head = await client.headUrl(Uri.parse(server.playUrl));
      final info = await head.close();
      expect(info.contentLength, bytes.length);
      await info.drain<void>();
      final request = await client.getUrl(Uri.parse(server.playUrl));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=45-68');
      final response = await request.close();
      expect(response.statusCode, HttpStatus.partialContent);
      expect(
        await response.expand((part) => part).toList(),
        bytes.sublist(45, 69),
      );
    } finally {
      client.close(force: true);
      await server.close();
    }
    expect(methods, [
      'openCastDocument',
      'readCastDocument',
      'closeCastDocument',
    ]);
  });

  test('automatically casts the next selected Android document', () async {
    const first = 'content://local/document/1';
    const second = 'content://local/document/2';
    final opened = <String>[];
    final released = <int>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      final arguments = call.arguments as Map;
      if (call.method == 'openCastDocument') {
        opened.add(arguments['uri'] as String);
        return {'id': opened.length, 'length': 1024};
      }
      if (call.method == 'closeCastDocument') {
        released.add(arguments['id'] as int);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidDownloads, null),
    );
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final sampledEnd = Completer<void>();
    var state = 'PLAYING';
    renderer.listen((request) async {
      await request.drain<void>();
      final action = request.headers.value('SOAPAction')!;
      if (action.endsWith('#Play"')) state = 'PLAYING';
      request.response.write(
        '<response><CurrentTransportState>$state</CurrentTransportState>'
        '<TrackDuration>00:01:00</TrackDuration><RelTime>00:00:59</RelTime></response>',
      );
      await request.response.close();
      if (action.endsWith('#GetPositionInfo"') && !sampledEnd.isCompleted) {
        sampledEnd.complete();
      }
    });
    final endpoint = Uri.parse('http://127.0.0.1:${renderer.port}/control');
    final scratch = await Directory.systemTemp.createTemp('cast-document-test');
    addTearDown(() => scratch.delete(recursive: true));
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await IOOverrides.runWithIOOverrides(
      () => manager.start(
        device: CastDevice(
          name: 'Test TV',
          model: '',
          manufacturer: '',
          controlUrl: endpoint,
          location: endpoint,
          serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        ),
        media: first,
        title: '第1集.mp4',
        page: '',
        playlistSession: VideoPlaylistSession(
          documents: const [
            (path: first, name: '第1集.mp4'),
            (path: second, name: '第2集.mp4'),
          ],
          resumePosition: (_) => 0,
          savePosition: (_, _) {},
        ),
      ),
      _CastTestFiles(File.fromUri(scratch.uri.resolve('cast-device.json'))),
    );
    final advanced = Completer<void>();
    session.addListener(() {
      if (!advanced.isCompleted &&
          session.media == second &&
          !session.switching) {
        advanced.complete();
      }
    });
    await sampledEnd.future.timeout(const Duration(seconds: 8));
    state = 'STOPPED';
    await advanced.future.timeout(const Duration(seconds: 8));
    expect(manager.session, same(session));
    expect(opened, [first, second]);
    expect(released, [1]);
    await manager.stop();
    expect(released, [1, 2]);
  });

  test('rewrites HLS playlist URIs through the proxy', () async {
    final directory = await Directory.systemTemp.createTemp('cast-test');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/video.mp4');
    await file.writeAsBytes(List<int>.filled(16, 0));

    final server = await CastServer.start(
      media: file.path,
      page: '',
      title: '测试视频',
      host: '127.0.0.1',
    );
    addTearDown(server.close);

    const playlist =
        '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
        '#EXTINF:4.0,\nseg0.ts\n#EXTINF:4.0,\nseg1.ts\n';
    final rewritten = server.rewritePlaylistForTest(
      playlist,
      Uri.parse('http://cdn.example.com/live/master.m3u8'),
    );
    final lines = const LineSplitter().convert(rewritten).toList();
    expect(lines.first, '#EXTM3U');
    expect(lines[1], startsWith('#EXT-X-KEY:METHOD=AES-128,URI="http://'));
    expect(lines[1], contains('/proxy/key.bin?u='));
    expect(lines[2], '#EXTINF:4.0,');
    expect(lines[3], contains(server.localAddress));
    expect(lines[3], contains('/cast/'));
    expect(lines[3], contains('/proxy/seg0.ts?u='));
  });

  test('proxies redirected master playlists, variants and segments', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final origin = 'http://127.0.0.1:${upstream.port}';
    final referer = '$origin/player/watch';
    const userAgent = 'Lightly WebView test';
    upstream.listen((request) {
      final response = request.response;
      if (request.headers.value(HttpHeaders.refererHeader) != referer ||
          request.headers.value(HttpHeaders.userAgentHeader) != userAgent) {
        response.statusCode = HttpStatus.forbidden;
      } else {
        switch (request.uri.path) {
          case '/watch.m3u8':
            response.statusCode = HttpStatus.found;
            response.headers.set(
              HttpHeaders.locationHeader,
              '/cdn/master.m3u8',
            );
          case '/cdn/master.m3u8':
            response.write(
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=72000\nquality/list.m3u8',
            );
          case '/cdn/quality/list.m3u8':
            response.write('#EXTM3U\n#EXTINF:2,\nsegment.ts\n#EXT-X-ENDLIST');
          case '/cdn/quality/segment.ts':
            response.write('segment bytes');
          default:
            response.statusCode = HttpStatus.notFound;
        }
      }
      response.close();
    });

    final cast = await CastServer.start(
      media: '$origin/watch.m3u8',
      page: referer,
      title: 'video',
      host: '127.0.0.1',
      userAgent: userAgent,
    );
    addTearDown(cast.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    Future<String> read(String url) async {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok, reason: url);
      return utf8.decoder.bind(response).join();
    }

    String firstLink(String playlist) => const LineSplitter()
        .convert(playlist)
        .firstWhere((line) => line.startsWith('http://'));

    final master = await read(cast.playUrl);
    final variant = await read(firstLink(master));
    expect(await read(firstLink(variant)), 'segment bytes');
  });
}
