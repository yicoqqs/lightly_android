import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/hls_download.dart';
import 'package:lightly_android/cast_server.dart';

class _RealHttpOverrides extends HttpOverrides {}

final class _BlockHlsDirectoryRename extends IOOverrides {
  _BlockHlsDirectoryRename(this.cachePath);

  final String cachePath;
  int attempts = 0;

  @override
  Directory createDirectory(String path) {
    final directory = super.createDirectory(path);
    return path == cachePath
        ? _UnmovableHlsDirectory(directory, () => attempts++)
        : directory;
  }
}

class _UnmovableHlsDirectory implements Directory {
  _UnmovableHlsDirectory(this.directory, this.onRename);

  final Directory directory;
  final void Function() onRename;

  @override
  String get path => directory.path;

  @override
  Future<Directory> create({bool recursive = false}) =>
      directory.create(recursive: recursive);

  @override
  Future<bool> exists() => directory.exists();

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => const Stream.empty();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      directory.delete(recursive: recursive);

  @override
  Future<Directory> rename(String newPath) async {
    onRename();
    throw FileSystemException(
      'Directory move blocked by shared storage',
      newPath,
      const OSError('Operation not permitted', 1),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<T> _withRealHttp<T>(Future<T> Function() callback) =>
    HttpOverrides.runWithHttpOverrides(callback, _RealHttpOverrides());

void main() {
  test(
    'fetches only the declared bytes of a shared TS resource',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('hls-ranges-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final ranges = <String?>[];
      final media = [99, 0x47, 1, 2, 0x47, 3, 4, 88];
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/video.m3u8') {
          response.write('''
#EXTM3U
#EXTINF:2,
#EXT-X-BYTERANGE:3@1
video.ts
#EXTINF:2,
#EXT-X-BYTERANGE:3
video.ts
#EXT-X-ENDLIST
''');
        } else {
          final range = request.headers.value(HttpHeaders.rangeHeader);
          ranges.add(range);
          final start = range == 'bytes=1-3' ? 1 : 4;
          final end = start + 2;
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${media.length}',
          );
          response.add(media.sublist(start, end + 1));
        }
        await response.close();
      });
      try {
        final result = await downloadHlsVideo(
          source: Uri.http('127.0.0.1:${server.port}', '/video.m3u8'),
          manifest: File('${directory.path}/video.m3u8'),
          canDownload: () async => true,
          connections: 2,
        );
        expect(ranges, unorderedEquals(['bytes=1-3', 'bytes=4-6']));
        expect(await _segment(result, 0).readAsBytes(), media.sublist(1, 4));
        expect(await _segment(result, 1).readAsBytes(), media.sublist(4, 7));
      } finally {
        await server.close(force: true);
        await directory.delete(recursive: true);
      }
    }),
  );

  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'HLS uses the selected variant’s default audio in its preview',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('hls-audio-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      final release = Completer<void>();
      server.listen((request) async {
        final path = request.uri.path;
        requests.add(path);
        final response = request.response;
        switch (path) {
          case '/master.m3u8':
            response.write('''
#EXTM3U
#EXT-X-MEDIA:GROUP-ID="tracks",TYPE=AUDIO,NAME="First",URI="unused.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="tracks",NAME="Default, track",DEFAULT=YES,URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,AUDIO="tracks"
picture.m3u8
''');
          case '/picture.m3u8':
            response.write(
              '#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST',
            );
          case '/audio.m3u8':
            response.write('#EXTM3U\n#EXTINF:2,\nsound.aac\n#EXT-X-ENDLIST');
          case '/a.ts':
            response.add([0x47, 1]);
          case '/sound.aac':
            response.add([0xFF, 0xF1, 2]);
          case '/b.ts':
            await release.future;
          default:
            response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      final transfer = HlsTransfer();
      final client = HttpClient();
      try {
        final origin = Uri.http('127.0.0.1:${server.port}');
        final playlist = await inspectHlsPlaylist(
          origin.resolve('master.m3u8'),
          canDownload: () async => true,
        );
        final variant = playlist.variants.single;
        expect(variant.audio, origin.resolve('audio.m3u8'));
        final ready = Completer<void>();
        final download = downloadHlsVideo(
          source: variant.url,
          audioSource: variant.audio,
          manifest: File('${directory.path}/video.m3u8'),
          canDownload: () async => true,
          connections: 1,
          transfer: transfer,
          onProgress: (_) {
            if (transfer.canPreview && !ready.isCompleted) ready.complete();
          },
        );
        final cancelled = expectLater(download, throwsFormatException);
        await ready.future.timeout(const Duration(seconds: 5));
        final url = (await transfer.openPreview())!;
        Future<String> read(Uri path) async {
          final response = await (await client.getUrl(path)).close();
          return response.transform(utf8.decoder).join();
        }

        expect(await read(url), contains('URI="audio.m3u8"'));
        expect(
          await read(url.resolve('audio.m3u8')),
          contains('\n2\n'),
        );
        final sound = await (await client.getUrl(url.resolve('2'))).close();
        expect(sound.headers.contentType?.mimeType, 'audio/aac');
        expect(await sound.expand((bytes) => bytes).toList(), [0xff, 0xf1, 2]);
        expect(
          requests,
          containsAllInOrder([
            '/picture.m3u8',
            '/audio.m3u8',
            '/a.ts',
            '/sound.aac',
          ]),
        );
        expect(requests, isNot(contains('/unused.m3u8')));
        transfer.cancel();
        release.complete();
        await cancelled;
      } finally {
        if (!release.isCompleted) release.complete();
        transfer.cancel();
        client.close(force: true);
        await transfer.closePreview();
        await server.close(force: true);
        await directory.delete(recursive: true);
      }
    }),
  );
  test(
    'progressive playback keeps serving decrypted segments after publication',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final firstReady = Completer<void>();
      final secondRequested = Completer<void>();
      final releaseSecond = Completer<void>();
      var firstRequests = 0;
      var secondRequests = 0;
      var keyRequests = 0;
      final cipher = AesCbc.with128bits(macAlgorithm: MacAlgorithm.empty);
      final key = List.generate(16, (index) => index + 1);
      final firstSegment = await cipher.encrypt(
        [0x47, 1, 2],
        secretKey: SecretKey(key),
        nonce: [...List.filled(15, 0), 25],
      );
      final secondSegment = await cipher.encrypt(
        [0x47, 3, 4],
        secretKey: SecretKey(key),
        nonce: [...List.filled(15, 0), 26],
      );
      server.listen((request) async {
        final response = request.response;
        switch (request.uri.path) {
          case '/video.m3u8':
            response.write(
              '#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:25\n'
              '#EXT-X-KEY:METHOD=AES-128,URI="test.key"\n'
              '#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
            );
          case '/test.key':
            keyRequests++;
            response.add(key);
          case '/a.ts':
            firstRequests++;
            response.add(firstSegment.cipherText);
          case '/b.ts':
            secondRequests++;
            if (!secondRequested.isCompleted) secondRequested.complete();
            await releaseSecond.future;
            response.add(secondSegment.cipherText);
        }
        await response.close();
      });

      final transfer = HlsTransfer();
      final manifest = File('${directory.path}/video.m3u8');
      final cache = hlsTransferDirectory(manifest, 'http-preview');
      final downloading = downloadHlsVideo(
        source: Uri.http('127.0.0.1:${server.port}', '/video.m3u8'),
        manifest: manifest,
        canDownload: () async => true,
        taskId: 'http-preview',
        transfer: transfer,
        onProgress: (_) {
          if (transfer.canPreview && !firstReady.isCompleted) {
            firstReady.complete();
          }
        },
      );
      await Future.wait([firstReady.future, secondRequested.future]);
      expect(transfer.canPreview, isTrue);
      final preview = (await transfer.openPreview())!;
      addTearDown(transfer.closePreview);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final list = await (await client.getUrl(preview)).close();
      final previewPlaylist = await list.transform(utf8.decoder).join();
      expect(previewPlaylist, contains('\n1\n'));
      expect(previewPlaylist, isNot(contains('#EXT-X-KEY')));
      final first = await client.getUrl(preview.resolve('0'));
      first.headers.set(HttpHeaders.rangeHeader, 'bytes=1-2');
      final partial = await first.close();
      expect(partial.statusCode, HttpStatus.partialContent);
      expect(await partial.expand((bytes) => bytes).toList(), [1, 2]);

      final next = (await client.getUrl(
        preview.resolve('1'),
      )).close();
      releaseSecond.complete();
      expect(await (await next).expand((bytes) => bytes).toList(), [
        0x47,
        3,
        4,
      ]);
      final result = await downloading;
      expect(await _segment(result, 0).readAsBytes(), [0x47, 1, 2]);
      final replay = await (await client.getUrl(
        preview.resolve('1'),
      )).close();
      expect(await replay.expand((bytes) => bytes).toList(), [0x47, 3, 4]);
      expect([firstRequests, secondRequests], [1, 1]);
      expect(keyRequests, 1);
      expect(await cache.exists(), isFalse);
      await transfer.closePreview();
      expect(await _segment(result, 1).readAsBytes(), [0x47, 3, 4]);
    }),
  );

  test(
    'limits concurrent segment requests and publishes playback order',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const order = [0, 1, 2, 3, 4, 5, 6];
      final saturated = Completer<void>();
      final release = Completer<void>();
      final received = <int>[];
      var active = 0;
      var peak = 0;
      server.listen((request) async {
        final response = request.response;
        final filename = request.uri.pathSegments.last;
        if (filename == 'video.m3u8') {
          response.write(
            [
              '#EXTM3U',
              for (final index in order) '#EXTINF:2,\n$index.ts',
              '#EXT-X-ENDLIST',
            ].join('\n'),
          );
        } else {
          final index = int.parse(filename.split('.').first);
          active++;
          if (active > peak) peak = active;
          if (active == 3 && !saturated.isCompleted) saturated.complete();
          await release.future;
          if (index == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          received.add(index);
          active--;
          response.add([0x47, index]);
        }
        await response.close();
      });

      final output = downloadHlsVideo(
        source: Uri.http('127.0.0.1:${server.port}', '/video.m3u8'),
        manifest: File('${directory.path}/video.m3u8'),
        canDownload: () async => true,
        connections: 3,
      );
      await Future.wait([
        saturated.future
            .timeout(const Duration(seconds: 3))
            .whenComplete(release.complete),
        output.then<void>((_) {}),
      ]);
      final file = await output;
      expect(peak, 3);
      expect(received.first, isNot(0));
      expect(received, unorderedEquals(order));
      expect(
        (await file.readAsLines()).where((line) => !line.startsWith('#')),
        [for (final index in order) 'segments/$index'],
      );
      for (final index in order) {
        expect(await _segment(file, index).readAsBytes(), [0x47, index]);
      }
    }),
  );

  test(
    'rotates AES keys and handles PKCS#7 across streamed blocks',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final first = List.generate(128 * 1024, (i) => (i * 7) % 256);
      final second = [4, 5, 6];
      final third = [7, 8, 9];
      final firstKey = List.generate(16, (index) => index);
      final secondKey = List.generate(16, (index) => 255 - index);
      final cipher = AesCbc.with128bits(macAlgorithm: MacAlgorithm.empty);
      final largeSegment = await cipher.encrypt(
        first,
        secretKey: SecretKey(firstKey),
        nonce: [0x12, ...List.filled(14, 0), 0xab],
      );
      final smallSegment = await cipher.encrypt(
        second,
        secretKey: SecretKey(secondKey),
        nonce: List.filled(16, 0)..[15] = 1,
      );
      final keyRequests = <String>[];
      server.listen((request) async {
        final response = request.response;
        if (request.headers.value(HttpHeaders.refererHeader) !=
                '$origin/player' ||
            request.headers.value(HttpHeaders.userAgentHeader) != 'HLS tests') {
          response.statusCode = HttpStatus.forbidden;
        } else {
          switch (request.uri.path) {
            case '/video.m3u8':
              response.redirect(Uri.parse('/redirected/video.m3u8'));
              return;
            case '/redirected/video.m3u8':
              response.write('''#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="key,a.bin",IV=0x120000000000000000000000000000ab,KEYFORMAT="identity"
#EXTINF:2,
first.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=AES-128,URI="b.bin"
#EXTINF:2,
second.ts
#EXT-X-KEY:METHOD=NONE
#EXTINF:2,
third.ts
#EXT-X-ENDLIST
''');
            case '/redirected/key,a.bin':
              keyRequests.add('a');
              response.add(firstKey);
            case '/redirected/b.bin':
              keyRequests.add('b');
              response.add(secondKey);
            case '/redirected/first.ts':
              final data = largeSegment.cipherText;
              response.add(data.sublist(0, 30011));
              await response.flush();
              response.add(data.sublist(30011));
            case '/redirected/second.ts':
              response.add(smallSegment.cipherText);
            case '/redirected/third.ts':
              response.add(third);
            default:
              response.statusCode = HttpStatus.notFound;
          }
        }
        await response.close();
      });

      final result = await downloadHlsVideo(
        source: Uri.parse('$origin/video.m3u8'),
        manifest: File('${directory.path}/video.m3u8'),
        canDownload: () async => true,
        referer: '$origin/player',
        userAgent: 'HLS tests',
      );
      expect(await _segment(result, 0).readAsBytes(), first);
      expect(await _segment(result, 1).readAsBytes(), second);
      expect(await _segment(result, 2).readAsBytes(), third);
      expect(keyRequests, ['a', 'b']);
    }),
  );

  test(
    'refreshes the speed while a segment stalls and cancels cleanly',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<void>();
      final stalledRate = Completer<int>();
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/video.m3u8') {
          response.write(
            '#EXTM3U\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
          );
          await response.close();
        } else if (request.uri.path == '/a.ts') {
          response.add(List.filled(16 * 1024, 0x47));
          await response.close();
        } else {
          started.complete();
        }
      });
      final manifest = File('${directory.path}/video.m3u8');
      final transfer = HlsTransfer();
      final downloading = downloadHlsVideo(
        source: Uri.http('127.0.0.1:${server.port}', '/video.m3u8'),
        manifest: manifest,
        canDownload: () async => true,
        taskId: 'http-cancel',
        connections: 1,
        transfer: transfer,
        onProgress: (progress) {
          if (started.isCompleted &&
              progress.completed == 1 &&
              progress.bytesPerSecond > 0 &&
              !stalledRate.isCompleted) {
            stalledRate.complete(progress.bytesPerSecond);
          }
        },
      );
      final cancelled = expectLater(downloading, throwsFormatException);
      try {
        await started.future;
        final rate = await stalledRate.future.timeout(
          const Duration(seconds: 4),
        );
        expect(rate, greaterThan(0));
      } finally {
        transfer.cancel();
        await cancelled.timeout(const Duration(seconds: 3));
      }
      final cache = hlsTransferDirectory(manifest, 'http-cancel');
      await clearHlsTransfer(cache);
      expect(await cache.exists(), isFalse);
      expect(await File('${directory.path}/video.ts').exists(), isFalse);
    }),
  );

  test(
    'keeps a playable offline manifest and fragments without merging',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final referer = 'http://127.0.0.1:${server.port}/player/watch';
      const userAgent = 'Lightly WebView test';
      server.listen((request) {
        final response = request.response;
        if (request.headers.value(HttpHeaders.refererHeader) != referer ||
            request.headers.value(HttpHeaders.userAgentHeader) != userAgent) {
          response.statusCode = HttpStatus.forbidden;
          response.close();
          return;
        }
        switch (request.uri.path) {
          case '/master.m3u8':
            response.statusCode = HttpStatus.found;
            response.headers.set(HttpHeaders.locationHeader, '/cdn/list.m3u8');
          case '/cdn/list.m3u8':
            response.write(
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=72000\nvideo/list.m3u8',
            );
          case '/cdn/video/list.m3u8':
            response.write(
              '#EXTM3U\n#EXTINF:2,\na.ts\n#EXT-X-DISCONTINUITY\n'
              '#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
            );
          case '/cdn/video/a.ts':
            response.add([0x47, 1, 2]);
          case '/cdn/video/b.ts':
            response.add([0x47, 3, 4]);
          default:
            response.statusCode = HttpStatus.notFound;
        }
        response.close();
      });
      final manifest = File('${directory.path}/video.m3u8');
      final existing = await Directory('${directory.path}/video').create();
      await File('${existing.path}/existing.ts').writeAsString('existing');

      final result = await downloadHlsVideo(
        source: Uri.http('127.0.0.1:${server.port}', '/master.m3u8'),
        manifest: manifest,
        canDownload: () async => true,
        referer: referer,
        userAgent: userAgent,
      );

      expect(result.uri.pathSegments.last, 'video (1).m3u8');
      final offline = (await OfflineHlsVideo.open(result))!;
      final indexFile = File.fromUri(result.parent.uri.resolve('index.m3u8'));
      await result.copy(indexFile.path);
      final indexedPackage = (await OfflineHlsVideo.open(indexFile))!;
      expect(
        offline.mp4OutputBase,
        File.fromUri(directory.uri.resolve('video (1)')).path,
      );
      expect(indexedPackage.mp4OutputBase, offline.mp4OutputBase);
      await indexFile.delete();
      final playlist = await result.readAsString();
      expect(playlist, contains('#EXT-X-DISCONTINUITY'));
      expect(playlist, contains('\nsegments/1\n'));
      expect((await offline.files()).map((file) => file.uri.pathSegments.last),
          unorderedEquals([result.uri.pathSegments.last, '0', '1']));
      expect(await _segment(result, 0).readAsBytes(), [0x47, 1, 2]);
      expect(await _segment(result, 1).readAsBytes(), [0x47, 3, 4]);
      expect(await offline.size(), await result.length() + 6);
      expect(
        await File('${existing.path}/existing.ts').readAsString(),
        'existing',
      );
      expect(await File('${offline.mp4OutputBase}.mp4').exists(), isFalse);

      final cast = await CastServer.start(
        media: result.path,
        page: '',
        title: 'video (1).m3u8',
        host: '127.0.0.1',
      );
      final client = HttpClient();
      try {
        final url = Uri.parse(cast.playUrl);
        final index = await (await client.getUrl(url)).close();
        expect(await index.transform(utf8.decoder).join(), playlist);
        final part = await (await client.getUrl(
          url.resolve('segments/1'),
        )).close();
        expect(part.headers.contentType?.mimeType, 'video/mp2t');
        expect(await part.expand((bytes) => bytes).toList(), [0x47, 3, 4]);
        final forbidden = await (await client.getUrl(
          url.resolve('segments/playlist-id'),
        )).close();
        expect(forbidden.statusCode, HttpStatus.notFound);
        await forbidden.drain<void>();
      } finally {
        client.close(force: true);
        await cast.close();
      }

      await _segment(result, 1).delete();
      await expectLater(
        mergeDownloadedVideoToMp4(result),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('分片'),
          ),
        ),
      );
      final unrelated = await File(
        '${result.parent.path}/notes.txt',
      ).writeAsString('keep');
      await offline.delete();
      expect(await unrelated.exists(), isTrue);
      expect(await result.exists(), isFalse);
      expect(await _segment(result, 0).exists(), isFalse);
    }),
  );

  for (final inPlace in [false, true]) {
    test(
      'retries saving a completed HLS offline (${inPlace ? 'final folder' : 'legacy cache'})',
      () => _withRealHttp(() async {
        final directory = await Directory.systemTemp.createTemp(
          'hls-save-retry-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final requests = <String>[];
        server.listen((request) async {
          requests.add(request.uri.path);
          final response = request.response;
          switch (request.uri.path) {
            case '/master.m3u8':
              response.write(
                '#EXTM3U\n'
                '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",'
                'DEFAULT=YES,URI="audio.m3u8"\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=100000,AUDIO="audio"\n'
                'picture.m3u8\n',
              );
            case '/picture.m3u8':
              response.write('#EXTM3U\n#EXTINF:1,\npicture.ts\n#EXT-X-ENDLIST');
            case '/audio.m3u8':
              response.write('#EXTM3U\n#EXTINF:1,\nsound.aac\n#EXT-X-ENDLIST');
            case '/picture.ts':
              response.add([0x47, 1, 2]);
            case '/sound.aac':
              response.add([0xff, 0xf1, 3]);
            default:
              response.statusCode = HttpStatus.notFound;
          }
          await response.close();
        });
        final source = Uri.http('127.0.0.1:${server.port}', '/master.m3u8');
        final manifest = File('${directory.path}/episode.m3u8');
        const taskId = 'hls-save-retry';
        final packageFolder = inPlace
            ? reserveHlsPackageFolder(manifest, null)
            : null;
        await expectLater(
          downloadHlsVideo(
            source: source,
            manifest: manifest,
            canDownload: () async => true,
            taskId: taskId,
            packageFolder: packageFolder,
            onFinalize: () => throw const FileSystemException('Saving failed'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(requests, hasLength(5));
        expect(
          await hasCachedHlsPublication(
            manifest,
            taskId,
            packageFolder: packageFolder,
          ),
          isTrue,
        );
        final cache = packageFolder == null
            ? hlsTransferDirectory(manifest, taskId)
            : Directory('${packageFolder.path}/segments');
        await File('${cache.path}/0').writeAsBytes([0x47]);
        requests.clear();
        await expectLater(
          downloadHlsVideo(
            source: source,
            manifest: manifest,
            canDownload: () async => true,
            taskId: taskId,
            packageFolder: packageFolder,
            onFinalize: () =>
                throw const FileSystemException('Saving failed again'),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(requests, [
          '/master.m3u8',
          '/picture.m3u8',
          '/audio.m3u8',
          '/picture.ts',
        ]);
        await server.close(force: true);
        requests.clear();

        var saving = false;
        final transfer = HlsTransfer();
        final result = await downloadHlsVideo(
          source: source,
          manifest: manifest,
          canDownload: () async => fail('The save retry used the network'),
          taskId: taskId,
          packageFolder: packageFolder,
          transfer: transfer,
          onFinalize: () => saving = true,
          onProgress: (_) => fail('The save retry started a segment download'),
          onCopyProgress: (_, _) =>
              fail('The save retry copied video segments'),
        );
        expect(saving, isTrue);
        expect(requests, isEmpty);
        expect(
          await result.readAsString(),
          contains('URI="segments/audio.m3u8"'),
        );
        expect(await _segment(result, 0).readAsBytes(), [0x47, 1, 2]);
        final offline = (await OfflineHlsVideo.open(result))!;
        expect(transfer.publishedPackageBytes, await offline.size());
        final audio = await offline.resolve(['segments', '1']);
        expect(await audio!.readAsBytes(), [0xff, 0xf1, 3]);
        expect(
          await File('${cache.path}/ready-to-save.json').exists(),
          isFalse,
        );
        if (packageFolder != null) {
          expect(result.parent.path, packageFolder.path);
          expect(
            await hasCachedHlsPublication(
              manifest,
              taskId,
              packageFolder: packageFolder,
            ),
            isTrue,
          );
          final recovered = await downloadHlsVideo(
            source: source,
            manifest: manifest,
            canDownload: () async => fail('Recovery used the network'),
            taskId: taskId,
            packageFolder: packageFolder,
          );
          expect(recovered.path, result.path);
          await discardHlsPackageDraft(packageFolder, deletePublished: false);
          expect(await recovered.exists(), isTrue);
        }
      }),
    );
  }

  test(
    'resumes committed segments and publishes when the cache directory cannot move',
    () => _withRealHttp(() async {
      final directory = await Directory.systemTemp.createTemp('lightly-hls-');
      addTearDown(() => directory.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var firstRequests = 0;
      var secondRequests = 0;
      var secondAvailable = false;
      server.listen((request) {
        final response = request.response;
        switch (request.uri.path) {
          case '/video.m3u8':
            response.write(
              '#EXTM3U\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST',
            );
          case '/a.ts':
            firstRequests++;
            response.add([0x47, 1]);
          case '/b.ts':
            secondRequests++;
            if (secondAvailable) {
              response.add([0x47, 2]);
            } else {
              response.statusCode = secondRequests == 1
                  ? HttpStatus.serviceUnavailable
                  : HttpStatus.forbidden;
            }
        }
        response.close();
      });

      final manifest = File('${directory.path}/video.m3u8');
      final source = Uri.http('127.0.0.1:${server.port}', '/video.m3u8');
      final cache = hlsTransferDirectory(manifest, 'http-resume-test');
      await expectLater(
        downloadHlsVideo(
          source: source,
          manifest: manifest,
          canDownload: () async => true,
          taskId: 'http-resume-test',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('403'),
          ),
        ),
      );
      expect(firstRequests, 1);
      expect(secondRequests, 2);
      expect(await cache.exists(), isTrue);

      secondAvailable = true;
      final progress = <HlsTransferProgress>[];
      final copies = <(int, int)>[];
      final transfer = HlsTransfer();
      final sharedStorage = _BlockHlsDirectoryRename(cache.path);
      final result = await IOOverrides.runWithIOOverrides(
        () => downloadHlsVideo(
          source: source,
          manifest: manifest,
          canDownload: () async => true,
          taskId: 'http-resume-test',
          transfer: transfer,
          onProgress: progress.add,
          onCopyProgress: (completed, total) => copies.add((completed, total)),
        ),
        sharedStorage,
      );
      expect(sharedStorage.attempts, 1);
      expect(copies.first, (0, 2));
      expect(copies.last, (2, 2));
      expect(progress.first.completed, 1);
      expect(progress.first.estimatedTotalBytes, 4);
      expect(progress.last.completed, 2);
      expect(progress.last.bytes, 4);
      expect(progress.last.estimatedTotalBytes, 4);
      expect(firstRequests, 1);
      expect(secondRequests, 3);
      expect(result.path, endsWith('.m3u8'));
      expect(transfer.publishedPackageBytes, await result.length() + 4);
      expect(await _segment(result, 0).readAsBytes(), [0x47, 1]);
      expect(await _segment(result, 1).readAsBytes(), [0x47, 2]);
      expect(await cache.exists(), isFalse);
    }),
  );
}

File _segment(File manifest, int index) =>
    File('${manifest.parent.path}/segments/$index');
