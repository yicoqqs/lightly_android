import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/video_playlist.dart';

void main() {
  const description = '''
<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>&#23458;&#21381;&#30005;&#35270;</friendlyName>
    <UDN>uuid:living-room-tv</UDN>
    <manufacturer>Xiaomi</manufacturer>
    <modelName>Mi TV 4A</modelName>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <controlURL>/upnp/control/ConnectionManager</controlURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <controlURL>/upnp/control/AVTransport1</controlURL>
        <eventSubURL>/upnp/event/AVTransport1</eventSubURL>
        <SCPDURL>/AVTransport1.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <controlURL>/upnp/control/RenderingControl1</controlURL>
      </service>
    </serviceList>
  </device>
</root>''';

  test('parses a MediaRenderer description', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device, isNotNull);
    expect(device!.name, '客厅电视');
    expect(device.model, 'Mi TV 4A');
    expect(device.manufacturer, 'Xiaomi');
    expect(
      device.controlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/AVTransport1',
    );
    expect(device.serviceType, 'urn:schemas-upnp-org:service:AVTransport:1');
    expect(device.host, '192.168.1.10');
    expect(
      device.transportDescriptionUrl.toString(),
      'http://192.168.1.10:49152/AVTransport1.xml',
    );
    expect(
      device.renderingControlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/RenderingControl1',
    );
    expect(
      device.renderingControlType,
      'urn:schemas-upnp-org:service:RenderingControl:1',
    );
  });

  test('sends a live HLS source directly to the TV by default', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final actions = <String>[];
    String? mediaMetadata;
    renderer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final action = request.headers.value('SOAPACTION')!.split('#').last;
      actions.add(action.replaceAll('"', ''));
      if (action == 'SetAVTransportURI"') mediaMetadata = body;
      await request.response.close();
    });

    final origin = 'http://127.0.0.1:${renderer.port}';
    final source = '$origin/live.m3u8?key=one&quality=2160';
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final session = await manager.start(
      device: parseDeviceDescription(description, '$origin/description.xml')!,
      media: source,
      page: '',
      title: '直播频道.ts',
      live: true,
      position: const Duration(seconds: 12),
    );
    expect(session.live, isTrue);
    expect(session.liveMode, LiveCastMode.direct);
    expect(session.mediaUrl, source);
    expect(session.backgroundEnabled, isFalse);
    expect(mediaMetadata, contains('application/vnd.apple.mpegurl'));
    expect(
      mediaMetadata,
      contains(
        '<CurrentURI>$origin/live.m3u8?key=one&amp;quality=2160</CurrentURI>',
      ),
    );
    expect(await session.positionInfo(), (position: null, duration: null));
    await manager.stop(expected: session);
    expect(actions, ['SetAVTransportURI', 'Play', 'Stop']);
  });

  test(
    'switches live channels on the same renderer and restores on rejection',
    () async {
      final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => renderer.close(force: true));
      final actions = <String>[];
      var mediaMetadata = '';
      renderer.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers
            .value('SOAPACTION')!
            .split('#')
            .last
            .replaceAll('"', '');
        actions.add(action);
        if (action == 'SetAVTransportURI') mediaMetadata = body;
        if (action == 'Play' && mediaMetadata.contains('/rejected.m3u8')) {
          request.response
            ..statusCode = HttpStatus.internalServerError
            ..write('<errorCode>718</errorCode>');
        }
        await request.response.close();
      });
      final origin = 'http://127.0.0.1:${renderer.port}';
      final channels = [
        (media: '$origin/one.m3u8', title: '直播一', group: '新闻'),
        (media: '$origin/two.ts', title: '直播二', group: '体育'),
        (media: '$origin/rejected.m3u8', title: '不可播', group: ''),
      ];
      final manager = CastManager.instance;
      addTearDown(manager.stop);
      final session = await manager.start(
        device: parseDeviceDescription(description, '$origin/description.xml')!,
        media: channels.first.media,
        page: '',
        title: channels.first.title,
        live: true,
        liveSelection: (channels: channels, index: 0),
      );
      actions.clear();
      await session.playLiveChannel(1);
      expect(actions, ['SetAVTransportURI', 'Play']);
      expect(manager.session, same(session));
      expect(session.liveChannelIndex, 1);
      expect(session.mediaUrl, channels[1].media);
      expect(session.title, '直播二');
      expect(mediaMetadata, contains(channels[1].media));

      actions.clear();
      await expectLater(
        session.playLiveChannel(2),
        throwsA(
          isA<CastChannelSwitchFailure>().having(
            (failure) => failure.detail,
            'television error',
            contains('UPnP 718'),
          ),
        ),
      );
      expect(actions, [
        'SetAVTransportURI',
        'Play',
        'SetAVTransportURI',
        'Play',
      ]);
      expect(session.liveChannelIndex, 1);
      expect(session.mediaUrl, channels[1].media);
      expect(mediaMetadata, contains(channels[1].media));
    },
  );

  for (final rejection in [501, 701, 714]) {
    test('recovers a live switch rejected with UPnP $rejection', () async {
      final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => renderer.close(force: true));
      final origin = 'http://127.0.0.1:${renderer.port}';
      final channels = [
        (media: '$origin/one.m3u8', title: '直播一', group: ''),
        (media: '$origin/two.m3u8', title: '直播二', group: ''),
      ];
      final actions = <String>[];
      var stopped = false;
      renderer.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers
            .value('SOAPACTION')!
            .split('#')
            .last
            .replaceAll('"', '');
        actions.add(action);
        if (action == 'Stop') {
          stopped = true;
          if (rejection == 501) {
            request.response
              ..statusCode = HttpStatus.internalServerError
              ..write('<errorCode>501</errorCode>');
          }
        }
        if (action == 'SetAVTransportURI' &&
            body.contains('<CurrentURI>${channels[1].media}</CurrentURI>') &&
            (rejection != 701 || !stopped)) {
          request.response
            ..statusCode = HttpStatus.internalServerError
            ..write('<errorCode>$rejection</errorCode>');
        }
        await request.response.close();
      });

      // The simulated receiver accepts the relay URL without requesting media.
      AndroidStorage.nativeLibraries = Directory.systemTemp.path;
      final manager = CastManager.instance;
      addTearDown(manager.stop);
      final session = await manager.start(
        device: parseDeviceDescription(description, '$origin/description.xml')!,
        media: channels.first.media,
        page: '',
        title: channels.first.title,
        live: true,
        liveSelection: (channels: channels, index: 0),
      );
      actions.clear();
      await session.playLiveChannel(1);
      expect(session.title, '直播二');
      expect(session.media, channels[1].media);
      expect(session.liveChannelIndex, 1);
      if (rejection == 701) {
        expect(actions, [
          'SetAVTransportURI',
          'Stop',
          'SetAVTransportURI',
          'Play',
        ]);
        expect(session.liveMode, LiveCastMode.direct);
        actions.clear();
        await session.playLiveChannel(0);
        expect(actions, ['Stop', 'SetAVTransportURI', 'Play']);
      } else {
        expect(actions, [
          'SetAVTransportURI',
          if (rejection == 501) ...['Stop', 'SetAVTransportURI'],
          'SetAVTransportURI',
          'Play',
        ]);
        expect(session.liveMode, LiveCastMode.original);
        expect(session.mediaUrl, endsWith('/live.ts'));
      }
    });
  }

  for (final startupStalls in [false, true]) {
    test(
      startupStalls
          ? 'remembers a direct URI timeout when the first relay was rejected'
          : 'falls back while the old SetAVTransportURI has not responded',
      () async {
        final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => renderer.close(force: true));
        final releaseStalledRequest = Completer<void>();
        addTearDown(releaseStalledRequest.complete);
        final origin = 'http://127.0.0.1:${renderer.port}';
        final channels = [
          (media: '$origin/one.m3u8', title: '直播一', group: ''),
          (media: '$origin/two.m3u8', title: '直播二', group: ''),
        ];
        final stalledUri = channels[startupStalls ? 0 : 1].media;
        final actions = <String>[];
        final urls = <String>[];
        var relayRequests = 0;
        renderer.listen((request) async {
          final body = await utf8.decoder.bind(request).join();
          final action = request.headers
              .value('SOAPACTION')!
              .split('#')
              .last
              .replaceAll('"', '');
          actions.add(action);
          if (action == 'SetAVTransportURI') {
            final url = RegExp(
              r'<CurrentURI>([^<]+)</CurrentURI>',
            ).firstMatch(body)![1]!;
            urls.add(url);
            if (url == stalledUri) {
              await releaseStalledRequest.future;
            } else if (url.endsWith('/live.ts')) {
              relayRequests++;
              if (startupStalls && relayRequests == 1) {
                request.response
                  ..statusCode = HttpStatus.internalServerError
                  ..write('<errorCode>718</errorCode>');
              }
            }
          }
          try {
            await request.response.close();
          } on IOException {
            // The client has already disconnected a stalled request.
          }
        });
        AndroidStorage.nativeLibraries = Directory.systemTemp.path;
        final manager = CastManager.instance;
        addTearDown(manager.stop);
        final session = await manager.start(
          device: parseDeviceDescription(
            description,
            '$origin/description.xml',
          )!,
          media: channels.first.media,
          page: '',
          title: channels.first.title,
          live: true,
          liveSelection: (channels: channels, index: 0),
        );
        if (startupStalls) {
          expect(session.directStartFailed, isTrue);
          expect(urls, [channels.first.media, endsWith('/live.ts')]);
        }
        actions.clear();
        urls.clear();
        await session.playLiveChannel(1).timeout(const Duration(seconds: 6));
        expect(session.liveMode, LiveCastMode.original);
        expect(session.liveChannelIndex, 1);
        expect(session.directStartFailed, isFalse);
        expect(releaseStalledRequest.isCompleted, isFalse);
        expect(urls, [
          if (!startupStalls) channels[1].media,
          endsWith('/live.ts'),
        ]);
        expect(actions, [
          if (!startupStalls) 'SetAVTransportURI',
          'SetAVTransportURI',
          'Play',
        ]);
      },
    );
  }

  test('round-trips a device through JSON', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    )!;
    final restored = CastDevice.fromJson(device.toJson());
    expect(restored, isNotNull);
    expect(restored!.controlUrl, device.controlUrl);
    expect(restored.udn, 'uuid:living-room-tv');
    expect(restored.name, device.name);
    expect(restored.transportDescriptionUrl, device.transportDescriptionUrl);
    expect(restored.renderingControlUrl, device.renderingControlUrl);
    expect(
      CastDevice.fromJson(
        device.toJson()..remove('renderingControlUrl'),
      )?.renderingControlUrl,
      isNull,
    );
  });

  for (final legacy in [false, true]) {
    test(
      'uses the TV volume service${legacy ? ' with the legacy fallback' : ''}',
      () async {
        final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => renderer.close(force: true));
        const v1 = 'urn:schemas-upnp-org:service:RenderingControl:1';
        const v2 = 'urn:schemas-upnp-org:service:RenderingControl:2';
        final requests = <String>[];
        var volume = 23;
        int? volumeError;
        renderer.listen((request) async {
          final body = await utf8.decoder.bind(request).join();
          final header = request.headers
              .value('SOAPACTION')!
              .replaceAll('"', '');
          requests.add(header);
          final service = legacy ? v1 : v2;
          if (request.uri.path != '/upnp/control/RenderingControl1' ||
              !header.startsWith('$service#') ||
              !body.contains('xmlns:u="$service"') ||
              !body.contains('<Channel>Master</Channel>')) {
            request.response
              ..statusCode = HttpStatus.internalServerError
              ..write('<UPnPError><errorCode>401</errorCode></UPnPError>');
          } else if (header.endsWith('#GetVolume')) {
            request.response.write('<CurrentVolume>$volume</CurrentVolume>');
          } else if (volumeError case final code?) {
            request.response
              ..statusCode = HttpStatus.internalServerError
              ..write('<UPnPError><errorCode>$code</errorCode></UPnPError>');
          } else {
            volume = int.parse(
              RegExp(r'<DesiredVolume>(\d+)').firstMatch(body)![1]!,
            );
          }
          await request.response.close();
        });
        final device = parseDeviceDescription(
          description.replaceFirst(v1, v2),
          'http://127.0.0.1:${renderer.port}/description.xml',
        )!;
        final controller = DlnaController(device);
        addTearDown(controller.dispose);

        expect(await controller.getVolume(), 23);
        await controller.setVolume(57);
        expect(volume, 57);
        expect(requests, [
          '$v2#GetVolume',
          if (legacy) '$v1#GetVolume',
          '${legacy ? v1 : v2}#SetVolume',
        ]);
        volume = -1;
        expect(await controller.getVolume(), isNull);
        volumeError = 501;
        await expectLater(
          controller.setVolume(60),
          throwsA(
            isA<CastVolumeFailure>().having(
              (failure) => failure.message,
              'message',
              contains('SetVolume · HTTP 500 · UPnP 501'),
            ),
          ),
        );
        volumeError = 602;
        await expectLater(
          controller.setVolume(60),
          throwsA(isA<CastVolumeUnsupported>()),
        );
      },
    );
  }

  test('resolves an absolute control URL', () {
    final xml = description.replaceFirst(
      '/upnp/control/AVTransport1',
      'http://192.168.1.10:8080/control',
    );
    final device = parseDeviceDescription(
      xml,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(device!.controlUrl.toString(), 'http://192.168.1.10:8080/control');
  });

  test('resolves relative control paths with vendor URNs', () {
    final xml = description
        .replaceFirst(
          '/upnp/control/AVTransport1',
          '_urn:schemas-upnp-org:service:AVTransport_control',
        )
        .replaceFirst(
          '/upnp/control/RenderingControl1',
          '_urn:schemas-upnp-org:service:RenderingControl_control',
        );
    final device = parseDeviceDescription(
      xml,
      'http://192.168.1.10:49152/description.xml',
    );
    expect(
      device?.controlUrl.toString(),
      'http://192.168.1.10:49152/_urn:schemas-upnp-org:service:AVTransport_control',
    );
    expect(
      device?.renderingControlUrl?.toString(),
      'http://192.168.1.10:49152/_urn:schemas-upnp-org:service:RenderingControl_control',
    );
  });

  test('ignores devices without AVTransport', () {
    final xml = description.replaceFirst(
      '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>',
      '<serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>',
    );
    expect(parseDeviceDescription(xml, 'http://x/'), isNull);
  });

  test('unescapes XML entities in the friendly name', () {
    final xml = description.replaceFirst(
      '&#23458;&#21381;&#30005;&#35270;',
      '&amp;Living Room',
    );
    final device = parseDeviceDescription(xml, 'http://x/');
    expect(device!.name, '&Living Room');
  });

  test('formats a clock position for AVTransport', () {
    expect(escapeXml('a&b<c>"d"'), 'a&amp;b&lt;c&gt;&quot;d&quot;');
  });

  test('keeps playing when the TV rejects the initial seek', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final actions = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      final action = request.headers
          .value('SOAPACTION')!
          .replaceAll('"', '')
          .split('#')
          .last;
      actions.add(action);
      request.response.statusCode = action == 'Seek'
          ? HttpStatus.internalServerError
          : HttpStatus.ok;
      await request.response.close();
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${server.port}/description.xml',
    )!;
    final controller = DlnaController(device);
    addTearDown(controller.dispose);

    await controller.play(from: const Duration(minutes: 2));
    expect(actions, ['Play', 'Seek']);
    await expectLater(
      controller.seek(const Duration(minutes: 3)),
      throwsStateError,
    );
  });

  test(
    'retries the Invalid Name playback fault with a decimal speed',
    () async {
      final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => renderer.close(force: true));
      final attempts = <String>[];
      renderer.listen((request) async {
        if (request.method == 'GET') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        final body = await utf8.decoder.bind(request).join();
        final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
        attempts.add(speed);
        if (speed == '5/4' || speed == '2') {
          request.response
            ..statusCode = HttpStatus.internalServerError
            ..write(
              '<UPnPError><errorCode>701</errorCode>'
              '<errorDescription>Invalid Name</errorDescription></UPnPError>',
            );
        }
        await request.response.close();
      });
      final device = parseDeviceDescription(
        description,
        'http://127.0.0.1:${renderer.port}/description.xml',
      )!;
      final controller = DlnaController(device);
      addTearDown(controller.dispose);
      await controller.play(speed: 1.25);
      await controller.play(speed: 2);
      expect(attempts, ['5/4', '1.25', '2', '2.0']);
    },
  );

  for (final declaresNormalOnly in [false, true]) {
    test(
      'rejected speed keeps playback and volume active (declared rates: $declaresNormalOnly)',
      () async {
        final directory = await Directory.systemTemp.createTemp('cast-rate-');
        addTearDown(() => directory.delete(recursive: true));
        final file = await File.fromUri(
          directory.uri.resolve('video.mp4'),
        ).create();
        final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => renderer.close(force: true));
        final commands = <String>[];
        var state = 'STOPPED';
        var volume = 23;
        renderer.listen((request) async {
          final response = request.response;
          if (request.method == 'GET') {
            commands.add('Read speed capabilities');
            if (declaresNormalOnly) {
              response.write(
                '<scpd><serviceStateTable><stateVariable sendEvents="no">'
                '<name>TransportPlaySpeed</name><allowedValueList><allowedValue>1</allowedValue>'
                '</allowedValueList></stateVariable></serviceStateTable></scpd>',
              );
            } else {
              response.statusCode = HttpStatus.notFound;
            }
            await response.close();
            return;
          }
          final body = await utf8.decoder.bind(request).join();
          final action = request.headers
              .value('SOAPACTION')!
              .replaceAll('"', '')
              .split('#')
              .last;
          if (action == 'Pause') {
            commands.add('Pause');
            state = 'PAUSED_PLAYBACK';
          } else if (action == 'Play') {
            final speed = RegExp(r'<Speed>([^<]+)').firstMatch(body)![1]!;
            commands.add('Play $speed');
            if (speed == '1') {
              state = 'PLAYING';
            } else {
              response
                ..statusCode = HttpStatus.internalServerError
                ..write(
                  '<UPnPError><errorCode>701</errorCode>'
                  '<errorDescription>Invalid Name</errorDescription></UPnPError>',
                );
            }
          } else if (action == 'GetTransportInfo') {
            response.write(
              '<CurrentTransportState>$state</CurrentTransportState>'
              '<CurrentSpeed>1</CurrentSpeed>',
            );
          } else if (action == 'GetVolume') {
            response.write('<CurrentVolume>$volume</CurrentVolume>');
          } else if (action == 'SetVolume') {
            volume = int.parse(
              RegExp(r'<DesiredVolume>(\d+)').firstMatch(body)![1]!,
            );
          }
          await response.close();
        });
        final manager = CastManager.instance;
        addTearDown(manager.stop);
        final session = await manager.start(
          device: parseDeviceDescription(
            description,
            'http://127.0.0.1:${renderer.port}/description.xml',
          )!,
          media: file.path,
          title: 'video.mp4',
          page: '',
        );
        if (declaresNormalOnly && !session.rejectsPlaybackSpeed(2)) {
          final capabilities = Completer<void>();
          void onCapabilities() {
            if (session.rejectsPlaybackSpeed(2) && !capabilities.isCompleted) {
              capabilities.complete();
            }
          }

          session.addListener(onCapabilities);
          try {
            await capabilities.future.timeout(const Duration(seconds: 5));
          } finally {
            session.removeListener(onCapabilities);
          }
        }
        await expectLater(
          session.setPlaybackSpeed(2),
          throwsA(
            isA<CastPlaybackSpeedUnsupported>().having(
              (error) => error.message,
              'message',
              contains(declaresNormalOnly ? '电视不支持所选播放倍速' : 'UPnP 701'),
            ),
          ),
        );
        expect(commands, [
          'Play 1',
          'Read speed capabilities',
          if (!declaresNormalOnly) ...['Play 2', 'Play 2.0'],
        ]);
        expect(state, 'PLAYING');
        expect(session.playbackSpeed, 1);
        expect(session.rejectsPlaybackSpeed(2), isTrue);
        expect(session.rejectsPlaybackSpeed(1.5), declaresNormalOnly);
        expect(await session.getVolume(), 23);
        await session.setVolume(28);
        expect(await session.getVolume(), 28);
      },
    );
  }

  test(
    'reloads a downloaded HLS playlist when the renderer ignores seeking',
    () async {
      final folder = await Directory.systemTemp.createTemp('cast-hls-seek-');
      addTearDown(() => folder.delete(recursive: true));
      final parts = Directory.fromUri(folder.uri.resolve('segments/'));
      await parts.create();
      final manifest = File.fromUri(folder.uri.resolve('video.m3u8'));
      await manifest.writeAsString(
        '#EXTM3U\n#LIGHTLY-OFFLINE-HLS\n#EXT-X-VERSION:7\n'
        '#EXT-X-TARGETDURATION:10\n#EXT-X-PLAYLIST-TYPE:VOD\n'
        '#EXT-X-MAP:URI="segments/0"\n'
        '#EXTINF:10,\nsegments/1\n'
        '#EXT-X-DISCONTINUITY\n'
        '#EXT-X-MAP:URI="segments/2"\n'
        '#EXTINF:10,\nsegments/3\n'
        '#EXTINF:10,\nsegments/4\n'
        '#EXT-X-ENDLIST\n',
      );
      await File.fromUri(
        parts.uri.resolve('3'),
      ).writeAsBytes([0, 0, 0, 8, ...ascii.encode('moof')]);
      final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => renderer.close(force: true));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final applied = <Uri>[];
      var relTime = '00:00:02';
      var duration = '00:00:30';
      renderer.listen((request) async {
        if (request.method == 'GET') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers.value('SOAPACTION')!.split('#').last;
        if (action == 'SetAVTransportURI"') {
          final uri = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          applied.add(Uri.parse(uri));
          if (applied.length > 1) relTime = '00:00:00';
        } else if (action == 'GetPositionInfo"') {
          request.response.write(
            '<response><RelTime>$relTime</RelTime>'
            '<TrackDuration>$duration</TrackDuration></response>',
          );
        } else if (action == 'GetTransportInfo"') {
          request.response.write(
            '<CurrentTransportState>PLAYING</CurrentTransportState>',
          );
        }
        await request.response.close();
      });
      final manager = CastManager.instance;
      addTearDown(manager.stop);
      final session = await manager.start(
        device: parseDeviceDescription(
          description,
          'http://127.0.0.1:${renderer.port}/description.xml',
        )!,
        media: manifest.path,
        title: 'video.m3u8',
        page: '',
      );
      expect(
        await session.seek(const Duration(seconds: 16)),
        const Duration(seconds: 10),
      );
      expect(applied, hasLength(2));
      final response = await (await client.getUrl(applied.last)).close();
      final slice = await utf8.decoder.bind(response).join();
      expect(slice, contains('MEDIA-SEQUENCE:1'));
      expect(slice, contains('DISCONTINUITY-SEQUENCE:1'));
      expect(slice, isNot(contains('\nsegments/1\n')));
      expect(slice, contains('MAP:URI="segments/2"'));
      final segment = await (await client.getUrl(
        applied.last.resolve('segments/3'),
      )).close();
      expect(segment.headers.contentType?.mimeType, 'video/mp4');
      expect(await segment.expand((chunk) => chunk).toList(), [
        0,
        0,
        0,
        8,
        ...ascii.encode('moof'),
      ]);
      relTime = '00:00:03';
      duration = '00:00:20';
      expect(await session.positionInfo(), (
        position: const Duration(seconds: 13),
        duration: const Duration(seconds: 30),
      ));

      expect(await session.seek(const Duration(seconds: 5)), Duration.zero);
      expect(applied, hasLength(3));
      final restored = await (await client.getUrl(applied.last)).close();
      expect(
        await utf8.decoder.bind(restored).join(),
        contains('\nsegments/1\n'),
      );
    },
  );

  test(
    'retries an unsupported relative seek and remembers the accepted mode',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seeks = <(String, String)>[];
      var position = '00:00:04';
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final response = request.response;
        if (request.headers.value('SOAPACTION')!.endsWith('#Seek"')) {
          final unit = RegExp(r'<Unit>([^<]+)').firstMatch(body)![1]!;
          final target = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
          seeks.add((unit, target));
          if (unit == 'REL_TIME') {
            response
              ..statusCode = HttpStatus.internalServerError
              ..write('<UPnPError><errorCode>710</errorCode></UPnPError>');
          } else {
            position = target;
          }
        } else {
          response.write(
            '<response><RelTime>NOT_IMPLEMENTED</RelTime>'
            '<AbsTime>$position</AbsTime></response>',
          );
        }
        await response.close();
      });
      final device = parseDeviceDescription(
        description,
        'http://127.0.0.1:${server.port}/description.xml',
      )!;
      final controller = DlnaController(device);
      addTearDown(controller.dispose);

      await controller.seek(const Duration(seconds: 20));
      expect(await controller.position(), const Duration(seconds: 20));
      await controller.seek(const Duration(seconds: 30));
      expect(await controller.position(), const Duration(seconds: 30));
      expect(seeks, [
        ('REL_TIME', '00:00:20'),
        ('ABS_TIME', '00:00:20'),
        ('ABS_TIME', '00:00:30'),
      ]);
    },
  );

  test('switches and advances episodes within the active cast', () async {
    final renderer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => renderer.close(force: true));
    final directory = await Directory.systemTemp.createTemp('cast-playlist-');
    final files = [
      for (final number in [1, 2, 10])
        await File.fromUri(directory.uri.resolve('第$number集.mp4')).create(),
    ];
    addTearDown(() async {
      for (final file in files) {
        await file.delete();
      }
      await directory.delete();
    });
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final actions = <String>[];
    final playSpeeds = <String>[];
    var reportedSpeed = '1';
    var state = 'STOPPED';
    var clock = '00:00:15';
    var failedPlays = 0;
    var rejectNextPlay = false;
    final sampledNearEnd = Completer<void>();
    final sampledResetClock = Completer<void>();
    final sampledTransition = Completer<void>();
    renderer.listen((request) async {
      if (request.method == 'GET') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final body = await utf8.decoder.bind(request).join();
      final action = request.headers
          .value('SOAPACTION')!
          .replaceAll('"', '')
          .split('#')
          .last;
      actions.add(action);
      if (action == 'Play' && rejectNextPlay) {
        rejectNextPlay = false;
        failedPlays++;
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
        return;
      }
      if (action == 'Play') {
        final speed = RegExp(r'<Speed>([^<]+)</Speed>').firstMatch(body)![1]!;
        playSpeeds.add(speed);
        if (speed == '2') {
          request.response
            ..statusCode = HttpStatus.internalServerError
            ..write('<UPnPError><errorCode>717</errorCode></UPnPError>');
          await request.response.close();
          return;
        }
        if (speed == '5/4') {
          request.response
            ..statusCode = HttpStatus.internalServerError
            ..write(
              '<UPnPError><errorCode>501</errorCode>'
              '<errorDescription>Action Failed</errorDescription></UPnPError>',
            );
          await request.response.close();
          return;
        }
        if (speed != '3/4') reportedSpeed = speed;
        state = 'PLAYING';
      }
      if (action == 'Pause') state = 'PAUSED_PLAYBACK';
      final observeNearEnd =
          action == 'GetPositionInfo' &&
          state == 'PLAYING' &&
          clock == '00:00:54';
      final observeResetClock =
          action == 'GetPositionInfo' &&
          state == 'PLAYING' &&
          clock == '00:00:00';
      final observeTransition =
          action == 'GetTransportInfo' && state == 'TRANSITIONING';
      request.response.write(
        '<response><CurrentTransportState>$state</CurrentTransportState>'
        '<CurrentSpeed>$reportedSpeed</CurrentSpeed>'
        '<TrackDuration>${state == 'NO_MEDIA_PRESENT' ? '00:00:00' : '00:01:00'}</TrackDuration>'
        '<RelTime>$clock</RelTime>'
        '</response>',
      );
      await request.response.close();
      if (observeNearEnd && !sampledNearEnd.isCompleted) {
        sampledNearEnd.complete();
      }
      if (observeResetClock && !sampledResetClock.isCompleted) {
        sampledResetClock.complete();
      }
      if (observeTransition && !sampledTransition.isCompleted) {
        sampledTransition.complete();
      }
    });
    final device = parseDeviceDescription(
      description,
      'http://127.0.0.1:${renderer.port}/description.xml',
    )!;
    final positions = {files[1].path: 9000};
    final session = await manager.start(
      device: device,
      media: files[0].path,
      title: '第1集.mp4',
      page: '',
      playlistSession: VideoPlaylistSession(
        resumePosition: (path) => positions[path] ?? 0,
        savePosition: (path, position) => positions[path] = position,
      ),
    );
    expect(manager.activeSession.value, same(session));
    expect(session.playlist!.items.map((item) => item.name), [
      '第1集.mp4',
      '第2集.mp4',
      '第10集.mp4',
    ]);
    final firstUrl = session.mediaUrl;
    final playlist = session.playlist!;
    expect(session.playbackSpeed, 1.0);
    await session.setPlaybackSpeed(1.5);
    expect(session.playbackSpeed, 1.5);
    await expectLater(
      session.setPlaybackSpeed(2),
      throwsA(
        isA<CastPlaybackSpeedUnsupported>().having(
          (error) => error.message,
          'message',
          contains('Play · HTTP 500 · UPnP 717'),
        ),
      ),
    );
    await expectLater(
      session.setPlaybackSpeed(1.25),
      throwsA(
        isA<CastPlaybackSpeedFailure>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('Play Speed=5/4'),
            contains('HTTP 500 · UPnP 501 · Action Failed'),
          ),
        ),
      ),
    );
    await expectLater(
      session.setPlaybackSpeed(0.75),
      throwsA(
        isA<CastPlaybackSpeedUnsupported>().having(
          (error) => error.message,
          'message',
          allOf(contains('Play Speed=3/4'), contains('1.5×')),
        ),
      ),
    );
    expect(session.diagnostics, contains(contains('UPnP 501 · Action Failed')));
    expect(session.playbackSpeed, 1.5);
    await session.pause();
    await session.resume();
    expect(playSpeeds, ['1', '3/2', '2', '5/4', '3/4', '3/2']);
    expect(actions, isNot(contains('Seek')));
    await session.playPlaylistItem(playlist.adjacent(forward: true)!);
    expect(manager.activeSession.value, same(session));
    expect(session.mediaUrl, isNot(firstUrl));
    expect(session.media, files[1].path);
    expect(positions[files[0].path], 15000);
    expect(actions, contains('Seek'));
    expect(playSpeeds.last, '3/2');
    expect(playlist.adjacent(forward: false), 0);

    Future<void> waitForEpisode(File file) async {
      final advanced = Completer<void>();
      void checkEpisode() {
        if (!advanced.isCompleted && session.media == file.path) {
          advanced.complete();
        }
      }

      session.addListener(checkEpisode);
      try {
        await advanced.future.timeout(const Duration(seconds: 12));
      } finally {
        session.removeListener(checkEpisode);
      }
    }

    expect(await session.transportState(), 'PLAYING');
    await session.positionInfo();
    state = 'STOPPED';
    clock = '00:00:59';
    await waitForEpisode(files[2]);
    expect(manager.activeSession.value, same(session));
    expect(positions[files[1].path], 0);
    expect(playlist.adjacent(forward: true), isNull);

    session.setPlaylistMode(VideoPlaylistMode.repeat);
    expect(playlist.adjacent(forward: true), 0);

    // The TV clears its clock before reporting a transition, keeps the
    // old media request open, and rejects the first attempt to play the next.
    final video = await files[2].open(mode: FileMode.write);
    await video.truncate(32 * 1024 * 1024);
    await video.close();
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    clock = '00:00:15';
    final request = await client.getUrl(Uri.parse(session.mediaUrl));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    clock = '00:00:54';
    await sampledNearEnd.future.timeout(const Duration(seconds: 12));
    clock = '00:00:00';
    await sampledResetClock.future.timeout(const Duration(seconds: 12));
    state = 'TRANSITIONING';
    await sampledTransition.future.timeout(const Duration(seconds: 12));
    rejectNextPlay = true;
    state = 'NO_MEDIA_PRESENT';
    await waitForEpisode(files[0]);
    expect(manager.activeSession.value, same(session));
    expect(failedPlays, 1);
    expect(positions[files[2].path], 0);

    clock = '00:00:15';
    expect(await session.transportState(), 'PLAYING');
    await session.positionInfo();
    state = 'NO_MEDIA_PRESENT';
    clock = '00:00:00';
    await session.stopped.timeout(const Duration(seconds: 12));
    expect(manager.activeSession.value, isNull);
    expect(playlist.currentIndex, 0);
  });

  test('hands off a paused cast and keeps the original on failure', () async {
    final original = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => original.close(force: true));
    final replacement = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => replacement.close(force: true));
    final directory = await Directory.systemTemp.createTemp('lightly-cast-');
    addTearDown(directory.delete);
    final video = await File.fromUri(
      directory.uri.resolve('episode.mp4'),
    ).writeAsBytes([1, 2, 3]);
    addTearDown(video.delete);

    final actions = <String>[];
    var rejectPlay = true;
    var seekTarget = '';
    var castUri = '';
    void listen(HttpServer server, String name) {
      var state = 'STOPPED';
      server.listen((request) async {
        if (request.method == 'GET') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        final body = await utf8.decoder.bind(request).join();
        final action = request.headers
            .value('SOAPACTION')!
            .split('#')
            .last
            .replaceAll('"', '');
        actions.add('$name:$action');
        final response = request.response;
        if (server == replacement && action == 'Play' && rejectPlay) {
          response.statusCode = HttpStatus.internalServerError;
        } else {
          if (action == 'Play') state = 'PLAYING';
          if (action == 'Pause') state = 'PAUSED_PLAYBACK';
          if (action == 'Stop') state = 'STOPPED';
          if (server == replacement && action == 'SetAVTransportURI') {
            castUri = RegExp(r'<CurrentURI>([^<]+)').firstMatch(body)![1]!;
          }
          if (server == replacement && action == 'Seek') {
            seekTarget = RegExp(r'<Target>([^<]+)').firstMatch(body)![1]!;
          }
          response.write(
            '<response><CurrentTransportState>$state</CurrentTransportState>'
            '<TrackDuration>00:01:00</TrackDuration>'
            '<RelTime>00:00:23</RelTime></response>',
          );
        }
        await response.close();
      });
    }

    CastDevice deviceFor(HttpServer server) => parseDeviceDescription(
      description,
      'http://127.0.0.1:${server.port}/description.xml',
    )!;

    listen(original, 'original');
    listen(replacement, 'replacement');
    final manager = CastManager.instance;
    addTearDown(manager.stop);
    final source = deviceFor(original);
    final target = deviceFor(replacement);
    final session = await manager.start(
      device: source,
      media: video.path,
      title: 'Episode',
      page: '',
      playlistSession: VideoPlaylistSession(
        resumePosition: (_) => 0,
        savePosition: (_, _) {},
      ),
    );
    final playlist = session.playlist!;
    session.setPlaylistMode(VideoPlaylistMode.repeat);
    await session.pause();
    final originalUrl = session.mediaUrl;

    await expectLater(
      manager.switchDevice(expected: session, device: target),
      throwsStateError,
    );
    expect(manager.session, same(session));
    expect(session.device, source);
    expect(session.mediaUrl, originalUrl);
    expect(await session.transportState(), 'PAUSED_PLAYBACK');
    expect(actions, contains('replacement:Stop'));
    expect(actions, isNot(contains('original:Stop')));

    rejectPlay = false;
    actions.clear();
    await manager.switchDevice(expected: session, device: target);
    expect(manager.session, same(session));
    expect(session.device, target);
    expect(session.media, video.path);
    expect(session.playlist, same(playlist));
    expect(playlist.mode, VideoPlaylistMode.repeat);
    expect(session.mediaUrl, isNot(originalUrl));
    expect(castUri, session.mediaUrl);
    expect(seekTarget, '00:00:23');
    expect(
      actions,
      containsAllInOrder([
        'replacement:SetAVTransportURI',
        'replacement:Play',
        'replacement:Seek',
        'replacement:Pause',
        'original:Stop',
      ]),
    );
    expect(await session.transportState(), 'PAUSED_PLAYBACK');

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(Uri.parse(castUri));
    expect(await (await request.close()).expand((chunk) => chunk).toList(), [
      1,
      2,
      3,
    ]);
    await manager.stop(expected: session);
    expect(manager.session, isNull);
    expect(actions.last, 'replacement:Stop');
  });
}
