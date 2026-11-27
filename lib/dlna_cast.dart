import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'cast_server.dart';
import 'video_playlist.dart';
import 'app_language.dart';

/// A DLNA MediaRenderer found on the local network.
class CastDevice {
  const CastDevice({
    required this.name,
    required this.model,
    required this.manufacturer,
    required this.location,
    required this.controlUrl,
    required this.serviceType,
    this.renderingControlUrl,
    this.renderingControlType,
  });

  final String name;
  final String model;
  final String manufacturer;
  final Uri location;
  final Uri controlUrl;
  final String serviceType;
  final Uri? renderingControlUrl;
  final String? renderingControlType;

  String get host => controlUrl.host;

  Map<String, Object?> toJson() => {
    'name': name,
    'model': model,
    'manufacturer': manufacturer,
    'location': location.toString(),
    'controlUrl': controlUrl.toString(),
    'serviceType': serviceType,
    'renderingControlUrl': renderingControlUrl?.toString(),
    'renderingControlType': renderingControlType,
  };

  static CastDevice? fromJson(Map<String, Object?> json) {
    final control = Uri.tryParse(json['controlUrl'] as String? ?? '');
    if (control == null) return null;
    return CastDevice(
      name: json['name'] as String? ?? '',
      model: json['model'] as String? ?? '',
      manufacturer: json['manufacturer'] as String? ?? '',
      location: Uri.tryParse(json['location'] as String? ?? '') ?? control,
      controlUrl: control,
      serviceType:
          json['serviceType'] as String? ??
          'urn:schemas-upnp-org:service:AVTransport:1',
      renderingControlUrl: Uri.tryParse(
        json['renderingControlUrl'] as String? ?? '',
      ),
      renderingControlType: json['renderingControlType'] as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CastDevice && other.controlUrl == controlUrl;

  @override
  int get hashCode => controlUrl.hashCode;

  @override
  String toString() => name;
}

/// Discovers DLNA renderers with SSDP and describes them with their UPnP
/// device description document.
class DlnaDiscovery {
  DlnaDiscovery({this.timeout = const Duration(seconds: 6)});

  static final _multicastAddress = InternetAddress('239.255.255.250');
  static const _ssdpPort = 1900;
  // IP_MULTICAST_IF on Android's Linux sockets. Joining a group only sets up
  // reception and does not select the interface for outbound packets.
  static const _androidMulticastInterface = 32;

  final Duration timeout;

  Stream<CastDevice> discover({CastDevice? recent}) {
    final cancelled = Completer<void>();
    late final StreamController<CastDevice> controller;
    controller = StreamController<CastDevice>(
      onListen: () => unawaited(_run(controller, recent, cancelled)),
      onCancel: cancelled.complete,
    );
    return controller.stream;
  }

  Future<void> _run(
    StreamController<CastDevice> controller,
    CastDevice? recent,
    Completer<void> cancelled,
  ) async {
    final timers = <Timer>[];
    final locations = <Uri>{};
    final devices = <CastDevice>{};
    final resolving = <Future<void>>[];
    final probes = <RawDatagramSocket>[];
    final listeners = <RawDatagramSocket>[];

    void publish(CastDevice device) {
      if (!cancelled.isCompleted && devices.add(device)) controller.add(device);
    }

    if (recent != null) {
      const probeTimeout = Duration(seconds: 2);
      resolving.add(
        describeDevice(
          recent.location.toString(),
          timeout: probeTimeout,
        ).timeout(probeTimeout, onTimeout: () => null).then((device) {
          if (device != null && device == recent) publish(device);
        }),
      );
    }

    void collect(RawDatagramSocket socket) {
      listeners.add(socket);
      socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          while (true) {
            final datagram = socket.receive();
            if (datagram == null) break;
            final text = utf8.decode(datagram.data, allowMalformed: true);
            final upper = text.toUpperCase();
            if (!upper.startsWith('HTTP/1.1 200') &&
                !upper.startsWith('NOTIFY')) {
              continue;
            }
            final location = Uri.tryParse(_headerValue(text, 'location') ?? '');
            if (location == null ||
                !location.hasAuthority ||
                !(location.isScheme('http') || location.isScheme('https')) ||
                !locations.add(location)) {
              continue;
            }
            resolving.add(
              describeDevice(location.toString()).then((device) {
                if (device != null) publish(device);
              }),
            );
          }
        },
        onError: (Object _) {
          // This interface can disconnect during a scan. Keep the others open.
        },
      );
    }

    void search() {
      for (final target in const [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'urn:schemas-upnp-org:device:MediaRenderer:2',
        'urn:schemas-upnp-org:service:AVTransport:1',
        'ssdp:all',
      ]) {
        final message = utf8.encode(
          'M-SEARCH * HTTP/1.1\r\n'
          'HOST: ${_multicastAddress.address}:$_ssdpPort\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 2\r\n'
          'ST: $target\r\n'
          '\r\n',
        );
        for (final socket in probes) {
          try {
            socket.send(message, _multicastAddress, _ssdpPort);
          } catch (_) {
            // A missing multicast route must not stop the other probes.
          }
        }
      }
    }

    try {
      List<NetworkInterface> interfaces = [];
      try {
        interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
      } on SocketException {
        // The default route is still available even if enumeration fails.
      }
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (cancelled.isCompleted) return;
          RawDatagramSocket? socket;
          try {
            socket = await RawDatagramSocket.bind(address, 0, ttl: 2);
            if (Platform.isAndroid) {
              socket.setRawOption(
                RawSocketOption(
                  RawSocketOption.levelIPv4,
                  _androidMulticastInterface,
                  address.rawAddress,
                ),
              );
            }
            probes.add(socket);
            collect(socket);
          } on SocketException {
            socket?.close();
          }
        }
      }
      if (cancelled.isCompleted) return;
      if (probes.isEmpty) {
        final socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          0,
          ttl: 2,
        );
        probes.add(socket);
        collect(socket);
      }

      // Announcements are sent to the SSDP port, while search replies go to
      // the ephemeral source ports of the probes.
      try {
        final announcements = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          _ssdpPort,
        );
        collect(announcements);
        for (final interface in interfaces) {
          try {
            announcements.joinMulticast(_multicastAddress, interface);
          } on SocketException {
            // This interface may not support multicast reception.
          }
        }
      } on SocketException {
        // Another service can own the port. Search replies still arrive.
      }

      if (cancelled.isCompleted) return;
      search();
      final finished = Completer<void>();
      timers.addAll([
        Timer(const Duration(milliseconds: 400), search),
        Timer(const Duration(milliseconds: 1200), search),
        Timer(timeout, finished.complete),
      ]);
      await Future.any([finished.future, cancelled.future]);
    } catch (error, stack) {
      if (!cancelled.isCompleted) controller.addError(error, stack);
    } finally {
      for (final timer in timers) {
        timer.cancel();
      }
      for (final socket in listeners) {
        socket.close();
      }
      await Future.any([Future.wait(resolving), cancelled.future]);
      await controller.close();
    }
  }

  static String? _headerValue(String text, String name) {
    for (final line in const LineSplitter().convert(text)) {
      final index = line.indexOf(':');
      if (index <= 0) continue;
      if (line.substring(0, index).trim().toLowerCase() == name) {
        return line.substring(index + 1).trim();
      }
    }
    return null;
  }
}

/// Fetches and parses one UPnP device description.
Future<CastDevice?> describeDevice(
  String location, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client.getUrl(Uri.parse(location));
    final response = await request.close().timeout(timeout);
    if (response.statusCode != 200) return null;
    final xml = await utf8.decoder.bind(response).join().timeout(timeout);
    return parseDeviceDescription(xml, location);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Parses a UPnP description document. Exposed for tests.
CastDevice? parseDeviceDescription(String xml, String location) {
  final base = Uri.tryParse(location);
  if (base == null) return null;
  final services = _controlUrls(xml);
  final transportType = services.keys.firstWhere(
    (type) => type.contains('AVTransport'),
    orElse: () => '',
  );
  if (transportType.isEmpty) return null;
  final control = _resolveUri(base, services[transportType]!);
  if (control == null) return null;
  final renderingType = services.keys.firstWhere(
    (type) => type.contains('RenderingControl'),
    orElse: () => '',
  );
  final renderingControl = renderingType.isEmpty
      ? null
      : _resolveUri(base, services[renderingType]!);
  final name = _unescape(_tag(xml, 'friendlyName'))?.trim();
  return CastDevice(
    name: name == null || name.isEmpty ? base.host : name,
    model: _unescape(_tag(xml, 'modelName')) ?? '',
    manufacturer: _unescape(_tag(xml, 'manufacturer')) ?? '',
    location: base,
    controlUrl: control,
    serviceType: transportType,
    renderingControlUrl: renderingControl,
    renderingControlType: renderingType.isEmpty ? null : renderingType,
  );
}

Map<String, String> _controlUrls(String xml) {
  final result = <String, String>{};
  for (final match in RegExp(
    r'<service[\s>][\s\S]*?</service\s*>',
    caseSensitive: false,
  ).allMatches(xml)) {
    final block = match.group(0) ?? '';
    final type = _tag(block, 'serviceType')?.trim() ?? '';
    final control = _tag(block, 'controlURL')?.trim() ?? '';
    if (type.isNotEmpty && control.isNotEmpty) {
      result[type] = control;
    }
  }
  return result;
}

Uri? _resolveUri(Uri base, String value) {
  try {
    // Some TVs publish an underscore-prefixed URN as a relative HTTP path.
    // Mark it as relative so the colon isn't parsed as a URI scheme.
    final path = value.startsWith('_urn:') ? './$value' : value;
    return base.resolve(path);
  } catch (_) {
    return null;
  }
}

String? _tag(String xml, String tag) {
  final match = RegExp(
    '<\\s*$tag(?:\\s[^>]*)?>([\\s\\S]*?)<\\s*/\\s*$tag\\s*>',
    caseSensitive: false,
  ).firstMatch(xml);
  return match?.group(1);
}

String? _unescape(String? value) {
  if (value == null) return null;
  return value
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .replaceAllMapped(
        RegExp(r'&#(\d+);'),
        (match) => String.fromCharCode(int.parse(match.group(1)!)),
      )
      .replaceAllMapped(
        RegExp(r'&#x([0-9a-fA-F]+);'),
        (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 16)),
      )
      .replaceAll('&amp;', '&');
}

String escapeXml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

const _renderingService = 'urn:schemas-upnp-org:service:RenderingControl:1';

final castPlaybackSpeeds = Map<double, String>.unmodifiable({
  0.5: '1/2',
  0.75: '3/4',
  1.0: '1',
  1.25: '5/4',
  1.5: '3/2',
  2.0: '2',
});

class CastPlaybackSpeedUnsupported implements Exception {
  const CastPlaybackSpeedUnsupported();
}

/// Issues AVTransport SOAP calls against a discovered renderer.
class DlnaController {
  DlnaController(this.device);

  final CastDevice device;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);

  Future<void> setMedia({
    required String url,
    required String title,
    required String mime,
  }) => _action('SetAVTransportURI', {
    'InstanceID': '0',
    'CurrentURI': url,
    'CurrentURIMetaData': _metadata(title: title, url: url, mime: mime),
  });

  Future<void> play({Duration? from, double speed = 1}) async {
    final transportSpeed = castPlaybackSpeeds[speed];
    if (transportSpeed == null) throw ArgumentError.value(speed, 'speed');
    await _action('Play', {'InstanceID': '0', 'Speed': transportSpeed});
    if (from != null && from > const Duration(seconds: 1)) {
      await Future<void>.delayed(const Duration(milliseconds: 700));
      try {
        await seek(from);
      } catch (_) {
        // Some renderers reject seeking while the video is still buffering.
      }
    }
  }

  Future<void> pause() => _action('Pause', {'InstanceID': '0'});

  Future<void> stop() => _action('Stop', {'InstanceID': '0'});

  Future<void> seek(Duration position) => _action('Seek', {
    'InstanceID': '0',
    'Unit': 'REL_TIME',
    'Target': _clock(position),
  });

  Future<String> transportState() async => (await _transportInfo()).state;

  Future<({String state, double? speed})> _transportInfo() async {
    final body = await _action('GetTransportInfo', {'InstanceID': '0'});
    final parts = _tag(body, 'CurrentSpeed')?.trim().split('/');
    final numerator = double.tryParse(parts?.first ?? '');
    final denominator = switch (parts?.length) {
      1 => 1.0,
      2 => double.tryParse(parts!.last),
      _ => null,
    };
    final ratio = numerator == null || denominator == null
        ? null
        : numerator / denominator;
    return (
      state: _tag(body, 'CurrentTransportState')?.trim() ?? '',
      speed: ratio != null && ratio.isFinite && ratio > 0 ? ratio : null,
    );
  }

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    final body = await _action('GetPositionInfo', {'InstanceID': '0'});
    return (
      position: _parseClock(_tag(body, 'RelTime')?.trim()),
      duration: _parseClock(_tag(body, 'TrackDuration')?.trim()),
    );
  }

  Future<Duration?> position() async => (await positionInfo()).position;

  Future<void> setVolume(int level) async {
    final url = device.renderingControlUrl;
    if (url == null) return;
    await _actionAt(url, _renderingService, 'SetVolume', {
      'InstanceID': '0',
      'Channel': 'Master',
      'DesiredVolume': '${level.clamp(0, 100)}',
    });
  }

  Future<int?> getVolume() async {
    final url = device.renderingControlUrl;
    if (url == null) return null;
    final body = await _actionAt(url, _renderingService, 'GetVolume', {
      'InstanceID': '0',
      'Channel': 'Master',
    });
    return int.tryParse(_tag(body, 'CurrentVolume')?.trim() ?? '');
  }

  Future<void> dispose() async => _client.close(force: true);

  Future<String> _action(String action, Map<String, String> arguments) =>
      _actionAt(device.controlUrl, device.serviceType, action, arguments);

  Future<String> _actionAt(
    Uri url,
    String service,
    String action,
    Map<String, String> arguments,
  ) async {
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/" '
        'xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
        '<s:Body><u:$action xmlns:u="${escapeXml(service)}">'
        '${arguments.entries.map((entry) => '<${entry.key}>${escapeXml(entry.value)}</${entry.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    final request = await _client.postUrl(url);
    request.headers.set(
      HttpHeaders.contentTypeHeader,
      'text/xml; charset="utf-8"',
    );
    request.headers.set('SOAPACTION', '"$service#$action"');
    final bytes = utf8.encode(body);
    request.headers.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(const Duration(seconds: 8));
    final text = await utf8.decoder
        .bind(response)
        .join()
        .timeout(const Duration(seconds: 8));
    if (action == 'Play' && _tag(text, 'errorCode')?.trim() == '717') {
      throw const CastPlaybackSpeedUnsupported();
    }
    if (response.statusCode != 200) {
      final description =
          _unescape(_tag(text, 'errorDescription'))?.trim() ??
          'HTTP ${response.statusCode}';
      throw StateError(description);
    }
    return text;
  }

  static String _metadata({
    required String title,
    required String url,
    required String mime,
  }) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${escapeXml(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:${escapeXml(mime)}:*">${escapeXml(url)}</res>'
      '</item></DIDL-Lite>';

  static String _clock(Duration value) {
    final seconds = value.inSeconds.clamp(0, 24 * 60 * 60);
    final hours = (seconds ~/ 3600).toString().padLeft(2, '0');
    final minutes = ((seconds % 3600) ~/ 60).toString().padLeft(2, '0');
    final rest = (seconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$rest';
  }

  static Duration? _parseClock(String? value) {
    if (value == null || value.isEmpty) return null;
    final parts = value.split(':');
    if (parts.length != 3) return null;
    final hours = int.tryParse(parts[0]);
    final minutes = int.tryParse(parts[1]);
    final seconds = double.tryParse(parts[2]);
    if (hours == null || minutes == null || seconds == null) return null;
    return Duration(hours: hours, minutes: minutes, seconds: seconds.floor());
  }
}

Future<double> _playAtSavedSpeed(
  DlnaController controller,
  double speed, {
  Duration? from,
}) async {
  try {
    await controller.play(from: from, speed: speed);
    return speed;
  } on CastPlaybackSpeedUnsupported {
    if (speed == 1) rethrow;
    await controller.play(from: from);
    return 1;
  }
}

Future<bool> _readPaused(DlnaController controller, bool fallback) async {
  try {
    return switch (await controller.transportState()) {
      'PAUSED_PLAYBACK' => true,
      'PLAYING' => false,
      _ => fallback,
    };
  } catch (_) {
    return fallback;
  }
}

Future<void> _releaseCastDevice(
  DlnaController controller,
  CastServer server, {
  required bool stop,
}) async {
  if (stop) {
    try {
      await controller.stop();
    } catch (_) {
      // A disconnected renderer cannot acknowledge Stop.
    }
  }
  await controller.dispose();
  try {
    await server.close();
  } catch (_) {
    // A failed cleanup must not undo the active device selection.
  }
}

/// One active cast: the local media server plus the renderer session.
class CastSession extends ChangeNotifier {
  CastSession._(
    this._controller,
    this._server,
    this.backgroundEnabled,
    this._media,
    this._title,
    this._playlistSession,
    this._playlist,
  );

  DlnaController _controller;
  CastServer _server;
  String? _mime;
  final bool backgroundEnabled;
  String _media;
  String _title;
  final VideoPlaylistSession? _playlistSession;
  VideoPlaylist? _playlist;
  bool _switching = false;
  Duration? _lastPosition;
  Duration? _lastDuration;
  final _elapsed = Stopwatch()..start();
  final _transportEvents = <String>[];
  String? _lastTransport;
  final _stopped = Completer<void>();
  Timer? _playbackWatch;
  bool _rendererReportedPlayback = false;
  bool _paused = false;
  double _playbackSpeed = 1;
  bool _changingPlaybackSpeed = false;
  String? _playlistError;

  CastDevice get device => _controller.device;
  String get mediaUrl => _server.playUrl;
  String get media => _media;
  String get title => _title;
  VideoPlaylist? get playlist => _playlist;
  String? get playlistError => _playlistError;
  bool get switching => _switching;
  double get playbackSpeed => _playbackSpeed;
  bool get active =>
      !_stopped.isCompleted && identical(CastManager.instance.session, this);
  Future<void> get stopped => _stopped.future;
  List<String> get diagnostics => [
    appText('后台投屏服务={0}', [backgroundEnabled]),
    _server.diagnostics,
    ..._transportEvents,
  ];

  Future<void> pause() async {
    await _controller.pause();
    _paused = true;
  }

  Future<void> resume() async {
    final speed = await _playAtSavedSpeed(_controller, _playbackSpeed);
    _didPlay(speed);
  }

  void _didPlay(double speed) {
    _paused = false;
    final speedChanged = speed != _playbackSpeed;
    _playbackSpeed = speed;
    if (!active || switching) return;
    final hadPlaylistError = _playlistError != null;
    if (hadPlaylistError) {
      _playlistError = null;
      CastManager.instance._watch(this);
    }
    if (speedChanged || hadPlaylistError) notifyListeners();
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (!active || switching || _changingPlaybackSpeed) return;
    final controller = _controller;
    final server = _server;
    _changingPlaybackSpeed = true;
    try {
      await controller.play(speed: speed);
      double? reported;
      try {
        reported = (await controller._transportInfo()).speed;
      } catch (_) {
        // Some TVs acknowledge Play without implementing GetTransportInfo.
      }
      if (!active || switching || !identical(_server, server)) return;
      final applied = reported ?? speed;
      _didPlay(
        castPlaybackSpeeds.containsKey(applied) ? applied : _playbackSpeed,
      );
      if (applied != speed) throw const CastPlaybackSpeedUnsupported();
    } finally {
      _changingPlaybackSpeed = false;
    }
  }

  Future<void> seek(Duration position) async {
    await _controller.seek(position);
    _lastPosition = position;
  }

  Future<void> setVolume(int level) => _controller.setVolume(level);

  Future<int?> getVolume() => _controller.getVolume();

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    final server = _server;
    final info = await _controller.positionInfo();
    if (identical(server, _server) && !_switching) {
      if (info.position case final position?
          when position > Duration.zero || _lastPosition == null) {
        _lastPosition = position;
      }
      if (info.duration case final duration? when duration > Duration.zero) {
        _lastDuration = duration;
      }
    }
    return info;
  }

  Future<void> refreshPlaylist() async {
    if (_playlistSession == null || !active || switching) return;
    final media = _media;
    final playlist = await _playlistSession.playlistFor(media, refresh: true);
    if (!active || switching || media != _media || playlist == null) return;
    _playlist = playlist;
    notifyListeners();
  }

  void setPlaylistMode(VideoPlaylistMode mode) {
    if (!active || switching || _playlist == null) return;
    _playlist!.setMode(mode);
    notifyListeners();
  }

  Future<void> playPlaylistItem(int index) =>
      CastManager.instance._playEpisode(this, index);

  void _setSwitching(bool value) {
    _switching = value;
    notifyListeners();
  }

  void _savePosition(Duration? position) {
    if (position != null) {
      _playlistSession?.savePosition(_media, position.inMilliseconds);
    }
  }

  void _reportAutoAdvanceFailure() {
    _savePosition(Duration.zero);
    _playlistError = appText('无法自动续播，可重试播放或手动选择下一集');
    _recordPlayback(appText('自动续播失败'));
    notifyListeners();
  }

  Future<String> transportState() async {
    final server = _server;
    final speedBeforeRequest = _playbackSpeed;
    try {
      final info = await _controller._transportInfo();
      final state = info.state;
      if (!identical(server, _server) || switching) return state;
      if (state == 'PLAYING') {
        _rendererReportedPlayback = true;
        if (info.speed case final speed?
            when active &&
                !_changingPlaybackSpeed &&
                _playbackSpeed == speedBeforeRequest &&
                speed != _playbackSpeed &&
                castPlaybackSpeeds.containsKey(speed)) {
          _playbackSpeed = speed;
          notifyListeners();
        }
      }
      _recordTransport(switch (state) {
        'PLAYING' ||
        'PAUSED_PLAYBACK' ||
        'STOPPED' ||
        'NO_MEDIA_PRESENT' ||
        'TRANSITIONING' => state,
        _ => appText('未识别'),
      });
      return state;
    } catch (error) {
      _recordTransport(
        error is TimeoutException ? appText('电视响应超时') : appText('电视响应失败'),
      );
      rethrow;
    }
  }

  void _recordTransport(String state) {
    if (_lastTransport == state) return;
    _lastTransport = state;
    _recordPlayback(appText('电视状态={0}', [state]));
  }

  void _recordPlayback(String event) {
    if (_transportEvents.length >= 8) _transportEvents.removeAt(0);
    _transportEvents.add(
      appText('{0} 秒 {1}', [_elapsed.elapsed.inSeconds, event]),
    );
  }

  Future<Duration?> position() => _controller.position();

  Future<Duration?> _readPosition() async {
    try {
      final current = await position();
      if (current != null &&
          (current > Duration.zero || _lastPosition == null)) {
        return current;
      }
    } catch (_) {
      // Keep the last known position if the renderer is no longer reachable.
    }
    return _lastPosition;
  }

  bool _nearEnd(Duration? position) {
    final duration = _lastDuration;
    return position != null &&
        duration != null &&
        position > Duration.zero &&
        position >= duration - const Duration(seconds: 5);
  }

  void _watchPlayback(void Function(bool naturalEnd) onEnded) {
    _playbackWatch?.cancel();
    var checking = false;
    var endedChecks = 0;
    var unreachable = 0;
    ({Duration position, Duration observedAt})? playingClock;
    Duration? firstEndedAt;
    final interval = Duration(seconds: _playlist == null ? 10 : 2);
    _playbackWatch = Timer.periodic(interval, (timer) async {
      if (checking || switching || _changingPlaybackSpeed || !active) return;
      checking = true;
      try {
        final state = await transportState();
        if (!identical(_playbackWatch, timer) ||
            switching ||
            _changingPlaybackSpeed ||
            !active)
          return;
        unreachable = 0;
        final ended =
            state == 'NO_MEDIA_PRESENT' ||
            (_rendererReportedPlayback && state == 'STOPPED');
        final watchingPlaylist = _playlist != null && _rendererReportedPlayback;
        final playing = state == 'PLAYING';
        if (playing || state == 'PAUSED_PLAYBACK') _paused = !playing;
        if (!playing && !ended) playingClock = null;
        final observedAt = _elapsed.elapsed;
        firstEndedAt = ended ? firstEndedAt ?? observedAt : null;
        if (watchingPlaylist &&
            (playing || (ended && !_paused && !_nearEnd(_lastPosition)))) {
          try {
            final info = await positionInfo();
            if (info.position case final position? when playing) {
              playingClock = (position: position, observedAt: observedAt);
            }
          } catch (_) {
            // Some renderers omit the current position.
          }
        }
        if (!identical(_playbackWatch, timer) ||
            switching ||
            _changingPlaybackSpeed ||
            !active)
          return;
        // Bound the estimate to the first stop report. Some TVs clear their
        // clocks at EOF, and waiting for another report can't add play time.
        final clock = playingClock;
        final endedAt = firstEndedAt;
        final gap = clock == null || endedAt == null
            ? Duration.zero
            : endedAt - clock.observedAt;
        final nearEnd =
            _nearEnd(_lastPosition) ||
            (clock != null &&
                gap > Duration.zero &&
                gap <= const Duration(seconds: 15) &&
                _nearEnd(clock.position + gap * _playbackSpeed));
        final naturalEnd = ended && watchingPlaylist && !_paused && nearEnd;
        endedChecks = ended && (naturalEnd || !_server.isServing)
            ? endedChecks + 1
            : 0;
        if (endedChecks >= 2) {
          final stoppedWithoutClock =
              watchingPlaylist &&
              !_paused &&
              (_lastDuration == null ||
                  _lastPosition == null ||
                  (_lastPosition == Duration.zero && playingClock == null));
          _recordPlayback(
            appText('片尾判定={0} 进度={1}/{2} 秒', [
              naturalEnd || stoppedWithoutClock,
              _lastPosition?.inSeconds ?? '—',
              _lastDuration?.inSeconds ?? '—',
            ]),
          );
          onEnded(naturalEnd || stoppedWithoutClock);
        }
      } catch (error) {
        endedChecks = 0;
        firstEndedAt = null;
        if (!identical(_playbackWatch, timer) ||
            switching ||
            _changingPlaybackSpeed ||
            !active)
          return;
        final lost = error is IOException || error is TimeoutException;
        unreachable = lost && !_server.isServing ? unreachable + 1 : 0;
        if (unreachable >= 3) onEnded(false);
      } finally {
        checking = false;
      }
    });
  }

  Future<void> _close({required bool stopRenderer}) async {
    _playbackWatch?.cancel();
    _playbackWatch = null;
    if (stopRenderer) {
      try {
        await _controller.stop();
      } catch (_) {
        // The TV may already be offline or playing something else.
      }
    }
    try {
      await _controller.dispose();
      await _server.close();
    } finally {
      _stopped.complete();
      notifyListeners();
    }
  }
}

/// Owns the current cast so the toolbar and the in-page button share it.
class CastManager {
  CastManager._();

  static final CastManager instance = CastManager._();

  final _current = ValueNotifier<CastSession?>(null);
  bool _changingSession = false;
  Completer<void>? _pendingChange;
  CastSession? get session => _current.value;
  ValueListenable<CastSession?> get activeSession => _current;

  /// The most recently used device, persisted across launches.
  CastDevice? get lastDevice {
    try {
      final file = _castDeviceFile();
      if (!file.existsSync()) return null;
      final data = jsonDecode(file.readAsStringSync());
      return CastDevice.fromJson(Map<String, Object?>.from(data as Map));
    } catch (_) {
      return null;
    }
  }

  Future<CastSession> start({
    required CastDevice device,
    required String media,
    required String page,
    required String title,
    Duration? position,
    String? mime,
    String? userAgent,
    VideoPlaylistSession? playlistSession,
  }) async {
    if (_changingSession) throw StateError(appText('正在切换投屏，请稍候'));
    _changingSession = true;
    try {
      final playlist = await playlistSession?.playlistFor(media);
      final server = await CastServer.start(
        media: media,
        page: page,
        title: title,
        host: device.host,
        userAgent: userAgent,
      );
      final controller = DlnaController(device);
      try {
        final previous = session;
        final backgroundEnabled = await _setBackgroundCast(
          playlist == null ? title : appText('视频正在电视上播放'),
        );
        _current.value = null;
        if (previous != null) previous._savePosition(previous._lastPosition);
        await previous?._close(stopRenderer: true);
        await controller.setMedia(
          url: server.playUrl,
          title: title,
          mime: mime ?? CastServer.contentTypeFor(_nameOf(server.playUrl)),
        );
        await controller.play(from: position);
        final started =
            CastSession._(
                controller,
                server,
                backgroundEnabled || (previous?.backgroundEnabled ?? false),
                media,
                title,
                playlistSession,
                playlist,
              )
              .._mime = mime
              .._lastPosition = position;
        _current.value = started;
        _watch(started);
        unawaited(_saveDevice(device));
        return started;
      } catch (_) {
        try {
          await controller.dispose();
          await server.close();
        } finally {
          if (session == null) await _setBackgroundCast(null);
        }
        rethrow;
      }
    } finally {
      _changingSession = false;
    }
  }

  Future<void> switchDevice({
    required CastSession expected,
    required CastDevice device,
  }) async {
    if (!expected.active) throw StateError(appText('投屏已结束'));
    if (expected.device == device) return;
    if (_changingSession) throw StateError(appText('正在切换投屏，请稍后重试'));

    _changingSession = true;
    final change = _pendingChange = Completer<void>();
    expected._setSwitching(true);
    final previousController = expected._controller;
    final previousServer = expected._server;
    try {
      final (position, paused) = await (
        expected._readPosition(),
        _readPaused(previousController, expected._paused),
      ).wait;
      final server = await previousServer.forDevice(device.host);
      final controller = DlnaController(device);
      var accepted = false;
      try {
        await controller.setMedia(
          url: server.playUrl,
          title: expected.title,
          mime:
              expected._mime ??
              CastServer.contentTypeFor(_nameOf(server.playUrl)),
        );
        accepted = true;
        await controller.play(from: position);
        if (paused) await controller.pause();
      } catch (_) {
        await _releaseCastDevice(controller, server, stop: accepted);
        rethrow;
      }

      expected
        .._controller = controller
        .._server = server
        .._lastPosition = position
        .._lastTransport = null
        .._rendererReportedPlayback = false
        .._paused = paused
        .._playbackSpeed = 1;
      expected._recordPlayback(appText('已切换投屏设备'));
      _watch(expected);
      unawaited(_saveDevice(device));
      await _releaseCastDevice(previousController, previousServer, stop: true);
    } finally {
      _changingSession = false;
      _pendingChange = null;
      change.complete();
      expected._setSwitching(false);
    }
  }

  void _watch(CastSession session) {
    session._watchPlayback((naturalEnd) {
      if (!_changingSession && session.active) {
        unawaited(_endPlayback(session, naturalEnd));
      }
    });
  }

  Future<void> _endPlayback(CastSession session, bool naturalEnd) async {
    final next = naturalEnd ? session.playlist?.nextOnEnd : null;
    if (next != null) {
      session._playbackWatch?.cancel();
      try {
        await _playEpisode(session, next, naturalEnd: true);
      } catch (_) {
        if (session.active) session._reportAutoAdvanceFailure();
      }
      return;
    }
    if (naturalEnd) session._savePosition(Duration.zero);
    await _stop(session, stopRenderer: false, rememberPosition: !naturalEnd);
  }

  Future<void> _playEpisode(
    CastSession session,
    int index, {
    bool naturalEnd = false,
  }) async {
    final playlist = session.playlist;
    if (_changingSession ||
        !session.active ||
        playlist == null ||
        index < 0 ||
        index >= playlist.items.length ||
        (!naturalEnd && index == playlist.currentIndex)) {
      return;
    }
    _changingSession = true;
    final episodeChange = _pendingChange = Completer<void>();
    session._setSwitching(true);
    CastServer? next;
    final previous = session._server;
    var changingRenderer = false;
    var restoreFailed = false;
    try {
      final item = playlist.items[index];
      if (Uri.tryParse(item.path)?.scheme != 'content' &&
          await FileSystemEntity.type(item.path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw FileSystemException(appText('视频文件不存在'));
      }
      final Duration? position;
      if (naturalEnd) {
        position = Duration.zero;
      } else {
        Duration? observed;
        try {
          observed = await session.position();
        } catch (_) {
          // The last reported position is still useful if the TV does not reply.
        }
        position = observed ?? session._lastPosition;
      }
      next = await CastServer.start(
        media: item.path,
        page: '',
        title: item.name,
        host: session.device.host,
      );
      final source = next;
      changingRenderer = true;
      final resume = naturalEnd && index == playlist.currentIndex
          ? Duration.zero
          : Duration(
              milliseconds: session._playlistSession!.resumePosition(item.path),
            );
      Future<double> startEpisode() async {
        await session._controller.setMedia(
          url: source.playUrl,
          title: item.name,
          mime: CastServer.contentTypeFor(_nameOf(source.playUrl)),
        );
        return _playAtSavedSpeed(
          session._controller,
          session._playbackSpeed,
          from: resume,
        );
      }

      double speed;
      try {
        speed = await startEpisode();
      } catch (_) {
        if (!naturalEnd) rethrow;
        session._recordPlayback(appText('电视未接受下一集，重试一次'));
        await Future<void>.delayed(const Duration(milliseconds: 750));
        speed = await startEpisode();
      }
      session._savePosition(position);
      session._server = next;
      next = null;
      session._media = item.path;
      session._title = item.name;
      session._mime = null;
      session._lastPosition = resume;
      session._lastDuration = null;
      session._rendererReportedPlayback = false;
      session._paused = false;
      session._playbackSpeed = speed;
      session._playlistError = null;
      if (naturalEnd)
        session._recordPlayback(appText('已自动续播第 {0} 项', [index + 1]));
      playlist.currentIndex = index;
      _watch(session);
      try {
        await previous.close();
      } catch (_) {
        // The new source is already playing on the renderer.
      }
    } catch (_) {
      if (changingRenderer && next != null && !naturalEnd) {
        try {
          await session._controller.setMedia(
            url: previous.playUrl,
            title: session.title,
            mime:
                session._mime ??
                CastServer.contentTypeFor(_nameOf(previous.playUrl)),
          );
          session._playbackSpeed = await _playAtSavedSpeed(
            session._controller,
            session._playbackSpeed,
            from: session._lastPosition,
          );
        } catch (_) {
          restoreFailed = true;
        }
      }
      rethrow;
    } finally {
      try {
        await next?.close();
      } finally {
        _changingSession = false;
        session._setSwitching(false);
        try {
          if (restoreFailed) await _stop(session, stopRenderer: false);
        } finally {
          _pendingChange = null;
          episodeChange.complete();
        }
      }
    }
  }

  /// Stops the current cast, returning the TV position at the moment it
  /// stopped (best effort) so the caller can resume local playback there.
  Future<Duration?> stop({CastSession? expected}) async {
    final session = expected ?? this.session;
    if (session == null) return null;
    if (_pendingChange case final change?) await change.future;
    return _stop(session, stopRenderer: true);
  }

  Future<Duration?> _stop(
    CastSession session, {
    required bool stopRenderer,
    bool rememberPosition = true,
  }) async {
    if (_changingSession || !identical(this.session, session)) return null;
    _changingSession = true;
    _current.value = null;
    Duration? position;
    try {
      if (stopRenderer) {
        try {
          position = await session.position();
        } catch (_) {
          // Reading the position must not block stopping.
        }
      }
      if (rememberPosition) {
        session._savePosition(position ?? session._lastPosition);
      }
      await session._close(stopRenderer: stopRenderer);
      return position ?? session._lastPosition;
    } finally {
      await _setBackgroundCast(null);
      _changingSession = false;
    }
  }

  Future<bool> _setBackgroundCast(String? title) async {
    if (!Platform.isAndroid) return false;
    try {
      await androidDownloads.invokeMethod<void>('setBackgroundCast', {
        'title': title,
      });
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _saveDevice(CastDevice device) async {
    try {
      final file = _castDeviceFile();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(device.toJson()));
    } catch (_) {
      // Persistence is best-effort.
    }
  }

  static File _castDeviceFile() {
    final local = Platform.environment['LOCALAPPDATA'];
    final base = local == null
        ? Directory.systemTemp
        : Directory('$local${Platform.pathSeparator}ClearDownload');
    return File('${base.path}${Platform.pathSeparator}cast-device.json');
  }

  static String _nameOf(String url) => Uri.parse(url).pathSegments.last;
}
