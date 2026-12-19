import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/cast_server.dart';
import 'package:lightly_android/cast_sdr.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/live_cast_transcoder.dart';
import 'package:lightly_android/video_playlist.dart';

class _CastTestHttpOverrides extends HttpOverrides {}

class _LiveEncoder extends Fake implements Process {
  final packets = StreamController<List<int>>();
  final _exit = Completer<int>();

  @override
  Stream<List<int>> get stdout => packets.stream;

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(0);
    if (!packets.isClosed) unawaited(packets.close());
    return true;
  }
}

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

  test(
    'SDR output follows appended fragments and releases the exporter',
    () async {
      final dir = await Directory.systemTemp.createTemp('sdr-test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/stream.mp4');
      final initial = Uint8List(65536)..[0] = 17;
      await file.writeAsBytes(initial);
      var polls = 0;
      var stops = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        switch (call.method) {
          case 'startCastSdr':
            expect(call.arguments['offset'], 3000);
            return file.path;
          case 'pollCastSdr':
            if (++polls < 4) return 'running';
            await file.writeAsBytes([31, 32], mode: FileMode.append);
            return 'done';
          case 'stopCastSdr':
            stops++;
            return null;
          default:
            throw MissingPluginException();
        }
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(androidDownloads, null),
      );
      final stream = CastSdrStream('test', const Duration(seconds: 3));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) => stream.serve(request, 'DLNA.ORG_OP=00'));
      final uri = Uri.parse('http://127.0.0.1:${server.port}/test.mp4');
      await stream.start(uri, false);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(uri)).close();
      expect(response.headers.contentType?.mimeType, 'video/mp4');
      expect(await response.expand((chunk) => chunk).toList(), [
        ...initial,
        31,
        32,
      ]);
      await stream.close();
      await stream.close();
      expect(stops, 1);
    },
  );
  test(
    'advertises a live MPEG stream before the TV requests its media',
    () async {
      final server = await CastServer.start(
        media: 'https://example.test/live.m3u8',
        page: '',
        title: 'Live channel',
        host: '127.0.0.1',
        transcoder: LiveCastTranscoder('not-run-for-head'),
      );
      addTearDown(server.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      expect(Uri.parse(server.playUrl).pathSegments.last, 'live.ts');
      expect(server.mime, 'video/mpeg');
      final response = await (await client.headUrl(
        Uri.parse(server.playUrl),
      )).close();
      expect(response.statusCode, HttpStatus.ok);
      expect(response.contentLength, -1);
      expect(response.headers.contentType?.mimeType, server.mime);
      expect(
        response.headers.value('contentfeatures.dlna.org'),
        server.dlnaContentFeatures,
      );
      expect(response.headers.value('transfermode.dlna.org'), 'Streaming');
      expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'none');
      await response.drain<void>();

      final direct = server.asDirect();
      addTearDown(direct.close);
      expect(direct.playUrl, 'https://example.test/live.m3u8');
      expect(direct.dlnaContentFeatures, isNull);
      final directHandoff = await direct.forDevice('127.0.0.1');
      addTearDown(directHandoff.close);
      expect(directHandoff.playUrl, direct.playUrl);

      final original = await direct.forDevice(
        '127.0.0.1',
        transcoder: LiveCastTranscoder('not-run-for-head', original: true),
      );
      addTearDown(original.close);
      expect(original.playUrl, isNot(server.playUrl));
      expect(original.liveTranscoder?.original, isTrue);
      expect(original.dlnaContentFeatures, contains('DLNA.ORG_CI=0'));
      final switchedDevice = await original.forDevice('127.0.0.1');
      addTearDown(switchedDevice.close);
      expect(switchedDevice.liveTranscoder?.original, isTrue);
    },
  );

  test(
    'acknowledges a cast when the TV probes the relay before its first packet',
    () async {
      final encoder = _LiveEncoder();
      final transcoder = LiveCastTranscoder(
        'test-encoder',
        original: true,
        startEncoder: (_, _) async => encoder,
      );
      final server = await CastServer.start(
        media: 'https://example.test/live.m3u8',
        page: '',
        title: 'Live channel',
        host: '127.0.0.1',
        transcoder: transcoder,
      );
      addTearDown(server.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      var mediaStarted = false;
      unawaited(transcoder.started.then((_) => mediaStarted = true));

      final receiver = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => receiver.close(force: true));
      final media = Completer<HttpClientResponse>();
      receiver.listen((request) async {
        await request.drain<void>();
        final probe = await client.getUrl(Uri.parse(server.playUrl));
        media.complete(await probe.close());
        await request.response.close();
      });
      final control = Uri.http('127.0.0.1:${receiver.port}', '/transport');
      final controller = DlnaController(
        CastDevice(
          name: 'Testing receiver',
          model: '',
          manufacturer: '',
          location: control,
          controlUrl: control,
          serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        ),
      );
      addTearDown(controller.dispose);
      await controller.setMedia(
        url: server.playUrl,
        title: 'Live channel',
        mime: server.mime,
        timeout: const Duration(seconds: 2),
      );
      final response = await media.future;
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType, 'video/mpeg');
      expect(response.headers.value('transfermode.dlna.org'), 'Streaming');
      expect(mediaStarted, isFalse);

      final packet = [0x47, 0x40, 0x00, 0x10];
      encoder.packets.add(packet);
      unawaited(encoder.packets.close());
      expect(await response.expand((chunk) => chunk).toList(), packet);
      await transcoder.started;
      expect(mediaStarted, isTrue);
    },
  );

  test('parses range headers', () {
    expect(CastServer.parseRangeForTest(null, 1000), (0, 1000));
    expect(CastServer.parseRangeForTest('bytes=0-99', 1000), (0, 100));
    expect(CastServer.parseRangeForTest('bytes=10-', 1000), (10, 1000));
    expect(CastServer.parseRangeForTest('bytes=-200', 1000), (800, 1000));
    expect(CastServer.parseRangeForTest('bytes=999-', 1000), (999, 1000));
    expect(CastServer.parseRangeForTest('bytes=1000-', 1000), isNull);
    expect(CastServer.parseRangeForTest('bytes=0-1,4-5', 1000), isNull);
  });

  test(
    'identifies download previews without treating LAN sources as local tasks',
    () async {
      for (final (url, preview) in [
        ('http://127.0.0.1:5700/preview/id/token', true),
        ('http://127.0.0.1:5700/bt-preview/id/0/token/video.mkv', true),
        ('http://127.0.0.1:5700/preview/token/video.m3u8', true),
        ('http://127.0.0.1:5700/cast/id/video.mkv', false),
        ('http://192.168.1.5:5700/preview/id/video.mkv', false),
      ]) {
        final server = await CastServer.start(
          media: url,
          page: '',
          title: 'Fixture',
          host: '127.0.0.1',
        );
        addTearDown(server.close);
        expect(server.isDownloadPreview, preview, reason: url);
      }
    },
  );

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
            if (request.headers.value(HttpHeaders.rangeHeader) != 'bytes=0-') {
              response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
              break;
            }
            response.statusCode = HttpStatus.partialContent;
            response.headers
              ..contentLength = 13
              ..set(HttpHeaders.contentRangeHeader, 'bytes 0-12/13')
              ..noFolding(HttpHeaders.acceptRangesHeader)
              ..add(HttpHeaders.acceptRangesHeader, 'bytes')
              ..add(HttpHeaders.acceptRangesHeader, 'bytes');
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
    final segment = await client.getUrl(Uri.parse(firstLink(variant)));
    segment.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await segment.close();
    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 0-12/13',
    );
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(await utf8.decoder.bind(response).join(), 'segment bytes');
  });
}
