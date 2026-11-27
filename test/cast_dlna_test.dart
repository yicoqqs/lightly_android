import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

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
      device.renderingControlUrl.toString(),
      'http://192.168.1.10:49152/upnp/control/RenderingControl1',
    );
    expect(
      device.renderingControlType,
      'urn:schemas-upnp-org:service:RenderingControl:1',
    );
  });

  test('round-trips a device through JSON', () {
    final device = parseDeviceDescription(
      description,
      'http://192.168.1.10:49152/description.xml',
    )!;
    final restored = CastDevice.fromJson(device.toJson());
    expect(restored, isNotNull);
    expect(restored!.controlUrl, device.controlUrl);
    expect(restored.name, device.name);
    expect(restored.renderingControlUrl, device.renderingControlUrl);
  });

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
    renderer.listen((request) async {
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
        if (speed != '3/4') reportedSpeed = speed;
        state = 'PLAYING';
      }
      if (action == 'Pause') state = 'PAUSED_PLAYBACK';
      final observeNearEnd =
          action == 'GetPositionInfo' &&
          state == 'PLAYING' &&
          clock == '00:00:54';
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
    final rejected = throwsA(isA<CastPlaybackSpeedUnsupported>());
    await expectLater(session.setPlaybackSpeed(2), rejected);
    await expectLater(session.setPlaybackSpeed(0.75), rejected);
    expect(session.playbackSpeed, 1.5);
    await session.pause();
    await session.resume();
    expect(playSpeeds, ['1', '3/2', '2', '3/4', '3/2']);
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

    // The TV misses the last clock sample, clears its clocks, and keeps the
    // old media request open. It rejects the first attempt to play the next.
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
    rejectNextPlay = true;
    state = 'NO_MEDIA_PRESENT';
    clock = '00:00:00';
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
