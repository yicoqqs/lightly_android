import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'cast_server.dart';
import 'cast_sdr.dart';
import 'live_cast_transcoder.dart';
import 'video_playlist.dart';
import 'app_language.dart';
import 'transfer_format.dart';

/// A DLNA MediaRenderer found on the local network.
class CastDevice {
  const CastDevice({
    required this.name,
    required this.model,
    required this.manufacturer,
    required this.location,
    required this.controlUrl,
    required this.serviceType,
    this.udn,
    this.transportDescriptionUrl,
    this.renderingControlUrl,
    this.renderingControlType,
  });

  final String name;
  final String model;
  final String manufacturer;
  final Uri location;
  final Uri controlUrl;
  final String serviceType;
  final String? udn;
  final Uri? transportDescriptionUrl;
  final Uri? renderingControlUrl;
  final String? renderingControlType;

  String get host => controlUrl.host;

  Future<bool> _sdrPreference([bool? enabled]) async {
    if (!Platform.isAndroid) return false;
    try {
      return await androidDownloads.invokeMethod<bool>('castColorPreference', {
            'id': udn?.isNotEmpty == true
                ? udn
                : jsonEncode([manufacturer, model, name, host]),
            if (enabled != null) 'enabled': enabled,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _applyColor(CastServer server, Duration? position) async {
    if (server.direct || !await _sdrPreference()) return;
    try {
      await server.enableSdr(position ?? Duration.zero);
    } catch (_) {
      // An unsupported decoder must not block playback or playlist advance.
      debugPrint('SDR export unavailable; keeping the source stream');
    }
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'model': model,
    'manufacturer': manufacturer,
    if (udn != null) 'udn': udn,
    'location': location.toString(),
    'controlUrl': controlUrl.toString(),
    'serviceType': serviceType,
    'transportDescriptionUrl': transportDescriptionUrl?.toString(),
    'renderingControlUrl': renderingControlUrl?.toString(),
    'renderingControlType': renderingControlType,
  };

  static CastDevice? fromJson(Map<String, Object?> json) {
    final control = Uri.tryParse(json['controlUrl'] as String? ?? '');
    if (control == null) return null;
    final renderingControl = Uri.tryParse(
      json['renderingControlUrl'] as String? ?? '',
    );
    final transportDescription = Uri.tryParse(
      json['transportDescriptionUrl'] as String? ?? '',
    );
    return CastDevice(
      name: json['name'] as String? ?? '',
      model: json['model'] as String? ?? '',
      manufacturer: json['manufacturer'] as String? ?? '',
      udn: json['udn'] as String?,
      location: Uri.tryParse(json['location'] as String? ?? '') ?? control,
      controlUrl: control,
      serviceType:
          json['serviceType'] as String? ??
          'urn:schemas-upnp-org:service:AVTransport:1',
      transportDescriptionUrl: transportDescription?.host.isNotEmpty == true
          ? transportDescription
          : null,
      renderingControlUrl: renderingControl?.host.isNotEmpty == true
          ? renderingControl
          : null,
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
  final services = _deviceServices(xml);
  final transportType = services.keys.firstWhere(
    (type) => type.contains('AVTransport'),
    orElse: () => '',
  );
  if (transportType.isEmpty) return null;
  final transport = services[transportType]!;
  final control = _resolveUri(base, transport.control);
  if (control == null) return null;
  final renderingType = services.keys.firstWhere(
    (type) => type.contains('RenderingControl'),
    orElse: () => '',
  );
  final renderingControl = renderingType.isEmpty
      ? null
      : _resolveUri(base, services[renderingType]!.control);
  final name = _unescape(_tag(xml, 'friendlyName'))?.trim();
  return CastDevice(
    name: name == null || name.isEmpty ? base.host : name,
    model: _unescape(_tag(xml, 'modelName')) ?? '',
    manufacturer: _unescape(_tag(xml, 'manufacturer')) ?? '',
    udn: _unescape(_tag(xml, 'UDN'))?.trim(),
    location: base,
    controlUrl: control,
    serviceType: transportType,
    transportDescriptionUrl: transport.description == null
        ? null
        : _resolveUri(base, transport.description!),
    renderingControlUrl: renderingControl,
    renderingControlType: renderingType.isEmpty ? null : renderingType,
  );
}

Map<String, ({String control, String? description})> _deviceServices(
  String xml,
) {
  final result = <String, ({String control, String? description})>{};
  for (final match in RegExp(
    r'<service[\s>][\s\S]*?</service\s*>',
    caseSensitive: false,
  ).allMatches(xml)) {
    final block = match.group(0) ?? '';
    final type = _tag(block, 'serviceType')?.trim() ?? '';
    final control = _tag(block, 'controlURL')?.trim() ?? '';
    final description = _tag(block, 'SCPDURL')?.trim();
    if (type.isNotEmpty && control.isNotEmpty) {
      result[type] = (
        control: control,
        description: description?.isNotEmpty == true ? description : null,
      );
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

double? _parsePlaybackSpeed(String? value) {
  final parts = value?.trim().split('/');
  final numerator = double.tryParse(parts?.first ?? '');
  final denominator = switch (parts?.length) {
    1 => 1.0,
    2 => double.tryParse(parts!.last),
    _ => null,
  };
  if (numerator == null || denominator == null) return null;
  final speed = numerator / denominator;
  return speed.isFinite && speed > 0 ? speed : null;
}

class CastPlaybackSpeedFailure implements Exception {
  const CastPlaybackSpeedFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

class CastPlaybackSpeedUnsupported extends CastPlaybackSpeedFailure {
  const CastPlaybackSpeedUnsupported(
    super.message, {
    bool confirmedRejection = false,
  }) : _confirmedRejection = confirmedRejection;

  final bool _confirmedRejection;
}

class CastSeekFailure implements Exception {
  const CastSeekFailure(this.detail);

  final String detail;
}

class CastVolumeFailure implements Exception {
  const CastVolumeFailure(this.message);

  final String message;
}

class CastVolumeUnsupported extends CastVolumeFailure {
  const CastVolumeUnsupported(super.message);
}

class _DlnaActionError extends StateError {
  _DlnaActionError(this.statusCode, this.code, this.description)
    : super(description ?? 'HTTP $statusCode');

  final int statusCode;
  final int? code;
  final String? description;

  bool get rejectsSpeedParameter =>
      code == 402 ||
      (code == 701 && description?.toLowerCase() == 'invalid name');
}

class CastChannelSwitchFailure implements Exception {
  CastChannelSwitchFailure._(
    this._action,
    this._cause, {
    String? mode,
    String? relayStatus,
  }) : detail = [
         if (mode != null) mode,
         _describeDlnaError(_action, _cause),
         if (relayStatus != null) relayStatus,
       ].join(' · ');

  final String _action;
  final Object _cause;
  final String detail;

  bool get _uriTimedOut =>
      _action == 'SetAVTransportURI' && _cause is TimeoutException;

  bool get _needsTransportReset => switch (_cause) {
    _DlnaActionError(code: 501 || 701 || 705) => true,
    _DlnaActionError(code: null, :final statusCode) => statusCode >= 500,
    _ => false,
  };

  bool get _canRelay =>
      _uriTimedOut ||
      _needsTransportReset ||
      switch (_cause) {
        _DlnaActionError(code: 714 || 715 || 716) => true,
        _ => false,
      };
}

String _describeDlnaError(String action, Object error) => switch (error) {
  _DlnaActionError(:final statusCode, :final code, :final description) => [
    action,
    'HTTP $statusCode',
    if (code != null) 'UPnP $code',
    if (description != null &&
        description.isNotEmpty &&
        !description.contains('://'))
      description.length <= 160
          ? description
          : '${description.substring(0, 160)}…',
  ].join(' · '),
  TimeoutException() => appText('{0} 等待电视响应超时', [action]),
  SocketException(:final osError) => [
    appText('{0} 网络连接失败', [action]),
    if (osError != null) 'OS ${osError.errorCode}',
  ].join(' · '),
  HttpException() => appText('{0} 的 HTTP 响应异常', [action]),
  FormatException() => appText('{0} 的响应无法解析', [action]),
  _ => '$action · ${error.runtimeType}',
};

/// Issues AVTransport SOAP calls against a discovered renderer.
class DlnaController {
  DlnaController(this.device);

  final CastDevice device;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);
  String _seekUnit = 'REL_TIME';
  late String _volumeService = device.renderingControlType ?? _renderingService;
  Map<double, String>? _advertisedSpeeds;
  late final Future<void> _speedCapabilities = _readPlaybackSpeeds();

  Future<void> _readPlaybackSpeeds() async {
    final url = device.transportDescriptionUrl;
    if (url == null ||
        (url.host != device.host && url.host != device.location.host) ||
        (url.scheme != 'http' && url.scheme != 'https'))
      return;
    const timeout = Duration(seconds: 3);
    try {
      final request = await _client.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      final xml = await utf8.decoder.bind(response).join().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) return;
      for (final match in RegExp(
        r'<stateVariable\b[^>]*>[\s\S]*?</stateVariable\s*>',
        caseSensitive: false,
      ).allMatches(xml)) {
        final variable = match.group(0)!;
        if (_tag(variable, 'name')?.trim() != 'TransportPlaySpeed') continue;
        final values = _tag(variable, 'allowedValueList');
        if (values == null) return;
        final speeds = <double, String>{};
        for (final value in RegExp(
          r'<allowedValue\s*>([^<]+)</allowedValue\s*>',
          caseSensitive: false,
        ).allMatches(values)) {
          final text = value.group(1)!.trim();
          if (_parsePlaybackSpeed(text) case final speed?) speeds[speed] = text;
        }
        if (speeds.isNotEmpty) _advertisedSpeeds = speeds;
        return;
      }
    } catch (_) {
      // A missing capability response leaves the explicit Play request available.
    }
  }

  bool _rejectsAdvertisedSpeed(double speed) =>
      speed != 1 && _advertisedSpeeds?.containsKey(speed) == false;

  Future<void> setMedia({
    required String url,
    required String title,
    required String mime,
    String? dlnaContentFeatures,
    Duration? timeout,
  }) => _actionAt(device.controlUrl, device.serviceType, 'SetAVTransportURI', {
    'InstanceID': '0',
    'CurrentURI': url,
    'CurrentURIMetaData': _metadata(
      title: title,
      url: url,
      mime: mime,
      dlnaContentFeatures: dlnaContentFeatures,
    ),
  }, timeout: timeout);

  Future<void> play({Duration? from, double speed = 1}) async {
    final transportSpeed = castPlaybackSpeeds[speed];
    if (transportSpeed == null) throw ArgumentError.value(speed, 'speed');
    if (speed != 1) {
      await _speedCapabilities;
      if (_rejectsAdvertisedSpeed(speed)) {
        throw CastPlaybackSpeedUnsupported(
          appText('电视不支持所选播放倍速'),
          confirmedRejection: true,
        );
      }
    }
    final parameter = speed == 1
        ? '1'
        : _advertisedSpeeds?[speed] ?? transportSpeed;
    Future<String> send(String value) =>
        _action('Play', {'InstanceID': '0', 'Speed': value});
    try {
      await send(parameter);
    } on _DlnaActionError catch (error) {
      // Some renderers require decimal notation, including for integer speeds.
      if (speed == 1 || !error.rejectsSpeedParameter) rethrow;
      if (parameter == '$speed') {
        throw CastPlaybackSpeedUnsupported(
          '${appText('电视不支持所选播放倍速')}\n${_describeDlnaError('Play', error)}',
          confirmedRejection: true,
        );
      }
      try {
        await send('$speed');
      } catch (alternateError) {
        final alternate = alternateError is CastPlaybackSpeedFailure
            ? alternateError.message
            : _describeDlnaError('Play', alternateError);
        final detail =
            '${_describeDlnaError('Play', error)}\n'
            'Speed=$speed · $alternate';
        if (alternateError is CastPlaybackSpeedUnsupported ||
            alternateError is _DlnaActionError &&
                alternateError.rejectsSpeedParameter) {
          throw CastPlaybackSpeedUnsupported(
            '${appText('电视不支持所选播放倍速')}\n$detail',
            confirmedRejection: true,
          );
        }
        throw CastPlaybackSpeedFailure(detail);
      }
    }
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

  Future<void> seek(Duration position) async {
    final unit = _seekUnit;
    final target = _clock(position);
    Future<String> send(String unit) =>
        _action('Seek', {'InstanceID': '0', 'Unit': unit, 'Target': target});

    try {
      await send(unit);
    } on _DlnaActionError catch (error) {
      if (error.code != 710 &&
          error.code != 711 &&
          !(error.code == 701 &&
              error.description?.toLowerCase() == 'invalid name')) {
        rethrow;
      }
      final alternate = unit == 'REL_TIME' ? 'ABS_TIME' : 'REL_TIME';
      await send(alternate);
      if (error.code == 710) _seekUnit = alternate;
    }
  }

  Future<String> transportState() async => (await _transportInfo()).state;

  Future<({String state, double? speed})> _transportInfo() async {
    final body = await _action('GetTransportInfo', {'InstanceID': '0'});
    return (
      state: _tag(body, 'CurrentTransportState')?.trim() ?? '',
      speed: _parsePlaybackSpeed(_tag(body, 'CurrentSpeed')),
    );
  }

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    final body = await _action('GetPositionInfo', {'InstanceID': '0'});
    return (
      position:
          _parseClock(_tag(body, 'RelTime')?.trim()) ??
          _parseClock(_tag(body, 'AbsTime')?.trim()),
      duration: _parseClock(_tag(body, 'TrackDuration')?.trim()),
    );
  }

  Future<Duration?> position() async => (await positionInfo()).position;

  Future<void> setVolume(int level) async {
    final url = device.renderingControlUrl;
    if (url == null) {
      throw CastVolumeUnsupported(appText('当前投屏设备不支持音量调节'));
    }
    try {
      await _volumeAction(url, 'SetVolume', level: level.clamp(0, 100));
    } catch (error) {
      final detail = _describeDlnaError('SetVolume', error);
      if (error is _DlnaActionError &&
          (error.code == 401 || error.code == 602)) {
        throw CastVolumeUnsupported('${appText('当前投屏设备不支持音量调节')}\n$detail');
      }
      throw CastVolumeFailure('${appText('电视未能调整音量')}\n$detail');
    }
  }

  Future<int?> getVolume() async {
    final url = device.renderingControlUrl;
    if (url == null) return null;
    final body = await _volumeAction(url, 'GetVolume');
    final level = int.tryParse(_tag(body, 'CurrentVolume')?.trim() ?? '');
    return level != null && level >= 0 ? level.clamp(0, 100) : null;
  }

  Future<String> _volumeAction(Uri url, String action, {int? level}) async {
    final arguments = {
      'InstanceID': '0',
      'Channel': 'Master',
      if (level != null) 'DesiredVolume': '$level',
    };
    final service = _volumeService;
    try {
      return await _actionAt(url, service, action, arguments);
    } on _DlnaActionError catch (error) {
      if (service == _renderingService || error.code != 401) rethrow;
      final response = await _actionAt(
        url,
        _renderingService,
        action,
        arguments,
      );
      _volumeService = _renderingService;
      return response;
    }
  }

  Future<void> dispose() async => _client.close(force: true);

  Future<String> _action(String action, Map<String, String> arguments) =>
      _actionAt(device.controlUrl, device.serviceType, action, arguments);

  Future<String> _actionAt(
    Uri url,
    String service,
    String action,
    Map<String, String> arguments, {
    Duration? timeout,
  }) async {
    if (timeout == null) {
      return _sendAction(_client, url, service, action, arguments);
    }
    // A timed-out receiver request must not occupy the connection used for recovery.
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      return await _sendAction(
        client,
        url,
        service,
        action,
        arguments,
        closeConnection: true,
      ).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _sendAction(
    HttpClient client,
    Uri url,
    String service,
    String action,
    Map<String, String> arguments, {
    bool closeConnection = false,
  }) async {
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/" '
        'xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
        '<s:Body><u:$action xmlns:u="${escapeXml(service)}">'
        '${arguments.entries.map((entry) => '<${entry.key}>${escapeXml(entry.value)}</${entry.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    final request = await client.postUrl(url);
    if (closeConnection) request.persistentConnection = false;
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
    final codeText = _tag(text, 'errorCode')?.trim();
    final errorCode = int.tryParse(codeText ?? '');
    if (response.statusCode != 200 || codeText != null) {
      final description = _unescape(
        _tag(text, 'errorDescription'),
      )?.replaceAll(RegExp(r'\s+'), ' ').trim();
      final failure = _DlnaActionError(
        response.statusCode,
        errorCode,
        description,
      );
      if (action == 'Play' && errorCode == 717) {
        throw CastPlaybackSpeedUnsupported(
          '${appText('电视不支持所选播放倍速')}\n${_describeDlnaError(action, failure)}',
          confirmedRejection: true,
        );
      }
      throw failure;
    }
    return text;
  }

  static String _metadata({
    required String title,
    required String url,
    required String mime,
    required String? dlnaContentFeatures,
  }) =>
      '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${escapeXml(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:${escapeXml(mime)}:'
      '${escapeXml(dlnaContentFeatures ?? '*')}">${escapeXml(url)}</res>'
      '</item></DIDL-Lite>';

  static String _clock(Duration value) {
    final seconds = value.inSeconds.clamp(0, 24 * 60 * 60);
    return formatMediaClock(
      Duration(seconds: seconds),
      MediaClockFormat.paddedHours,
    );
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

enum LiveCastMode { direct, original, compatibility }

/// One active cast: its playback address and renderer session.
typedef LiveCastChannel = ({String media, String title, String group});
typedef LiveCastSelection = ({List<LiveCastChannel> channels, int index});

class CastSession extends ChangeNotifier {
  CastSession._(
    this._controller,
    this._server,
    this._backgroundEnabled,
    this.live,
    this._media,
    this._title,
    this._playlistSession,
    this._playlist,
    this.liveChannels,
    this._liveChannelIndex,
  );

  DlnaController _controller;
  CastServer _server;
  String? _mime;
  bool _backgroundEnabled;
  final bool live;
  final List<LiveCastChannel> liveChannels;
  int? _liveChannelIndex;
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
  bool _directStartFailed = false;
  bool _stopBeforeLiveSwitch = false;
  bool _preferLiveRelay = false;
  bool _paused = false;
  double _playbackSpeed = 1;
  final _rejectedPlaybackSpeeds = <double>{};
  bool _changingPlaybackSpeed = false;
  String? _playlistError;

  CastDevice get device => _controller.device;
  String get mediaUrl => _server.playUrl;
  CastColor get sourceColor => _server.color;
  bool get sdrOutput => _server.converting;

  Future<void> setSdrOutput(bool enabled) async {
    if (live || !active || switching || enabled == sdrOutput) return;
    final target = device;
    final applied = await _changeColor(
      enabled,
      await _readPosition() ?? Duration.zero,
    );
    if (applied != null) await target._sdrPreference(enabled);
  }

  Future<Duration?> _changeColor(bool enabled, Duration at) =>
      CastManager.instance._replaceCastServer(this, (previous) async {
        final next = await CastServer.start(
          media: media,
          page: previous.sourcePage,
          title: title,
          host: device.host,
          userAgent: previous.sourceUserAgent,
        );
        try {
          if (enabled && !await next.enableSdr(at)) throw CastSdrFailure();
          return next;
        } catch (_) {
          await next.close();
          rethrow;
        }
      }, resumeAt: at);
  String get media => _media;
  String get title => _title;
  bool get backgroundEnabled => _backgroundEnabled;
  bool get directStartFailed => _directStartFailed;
  LiveCastMode? get liveMode => !live
      ? null
      : _server.direct
      ? LiveCastMode.direct
      : _server.liveTranscoder?.original == true
      ? LiveCastMode.original
      : LiveCastMode.compatibility;
  ValueListenable<CastVideoFormat?>? get liveFormat =>
      _server.liveTranscoder?.format;
  Future<CastVideoFormat?> readVideoFormat() => _server.readVideoFormat();
  bool get isDownloadPreview => _server.isDownloadPreview;
  VideoPlaylist? get playlist => _playlist;
  int? get liveChannelIndex => _liveChannelIndex;
  String? get playlistError => _playlistError;
  bool get switching => _switching;
  double get playbackSpeed => _playbackSpeed;
  bool rejectsPlaybackSpeed(double speed) =>
      _controller._rejectsAdvertisedSpeed(speed) ||
      _rejectedPlaybackSpeeds.contains(speed);

  Future<void> _checkPlaybackSpeedCapabilities() async {
    final controller = _controller;
    await controller._speedCapabilities;
    if (active &&
        identical(_controller, controller) &&
        controller._advertisedSpeeds != null) {
      notifyListeners();
    }
  }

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
    if (_directStartFailed) {
      await _controller.setMedia(
        url: mediaUrl,
        title: title,
        mime: _mime ?? _server.mime,
      );
    }
    final speed = await _playAtSavedSpeed(_controller, _playbackSpeed);
    _directStartFailed = false;
    _didPlay(speed);
  }

  Future<void> setLiveMode(LiveCastMode mode) async {
    if (!live || liveMode == mode) return;
    await CastManager.instance._replaceCastServer(
      this,
      (previous) async => mode == LiveCastMode.direct
          ? previous.asDirect()
          : previous.forDevice(
              device.host,
              transcoder: LiveCastTranscoder(
                '${AndroidStorage.nativeLibraries}/liblightly_ffmpeg.so',
                original: mode == LiveCastMode.original,
              ),
            ),
    );
    if (mode == LiveCastMode.direct && liveMode == mode)
      _preferLiveRelay = false;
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
    String requested(String detail) => appText('请求 {0}×（Play Speed={1}）\n{2}', [
      speed,
      castPlaybackSpeeds[speed] ?? speed,
      detail,
    ]);
    try {
      await controller.play(speed: speed);
      double? reported;
      String? verificationFailure;
      try {
        reported = (await controller._transportInfo()).speed;
      } catch (error) {
        verificationFailure = _describeDlnaError('GetTransportInfo', error);
      }
      if (!active || switching || !identical(_server, server)) return;
      _didPlay(
        castPlaybackSpeeds.containsKey(reported) ? reported! : _playbackSpeed,
      );
      if (reported == null) {
        final reason =
            verificationFailure ??
            appText('GetTransportInfo 未返回有效的 CurrentSpeed');
        throw CastPlaybackSpeedFailure(
          '${appText('电视已接收指令，实际倍速待确认')}\n$reason',
        );
      }
      if (reported != speed) {
        throw CastPlaybackSpeedUnsupported(
          '${appText('电视未切换到所选倍速')}\n'
          '${appText('电视回报 {0}×（GetTransportInfo CurrentSpeed）', [reported])}',
        );
      }
      if (_rejectedPlaybackSpeeds.remove(speed)) notifyListeners();
    } catch (error) {
      final failure = switch (error) {
        CastPlaybackSpeedUnsupported(
          :final message,
          :final _confirmedRejection,
        ) =>
          CastPlaybackSpeedUnsupported(
            requested(message),
            confirmedRejection: _confirmedRejection,
          ),
        CastPlaybackSpeedFailure(:final message) => CastPlaybackSpeedFailure(
          requested(message),
        ),
        _ => CastPlaybackSpeedFailure(
          requested(_describeDlnaError('Play', error)),
        ),
      };
      if (active && !switching && identical(_server, server)) {
        _recordPlayback(failure.message.replaceAll('\n', ' · '));
        if (speed != 1 &&
            error is CastPlaybackSpeedUnsupported &&
            error._confirmedRejection &&
            _rejectedPlaybackSpeeds.add(speed)) {
          notifyListeners();
        }
      }
      throw failure;
    } finally {
      _changingPlaybackSpeed = false;
    }
  }

  Future<Duration> seek(Duration position) async {
    if (!active || switching) return position;
    if (sdrOutput) return await _changeColor(true, position) ?? position;
    final server = _server;
    final controller = _controller;
    final relative = position - server.playbackOffset;
    String? failure;
    try {
      if (server.originalDuration == null && relative >= Duration.zero) {
        await controller.seek(relative);
        if (!server.isHls || await _confirmsHlsSeek(controller, relative)) {
          if (active && !switching && identical(server, _server)) {
            _lastPosition = position;
            if (_playlist != null && _playbackWatch?.isActive == true) {
              CastManager.instance._watch(this);
            }
          }
          return position;
        }
      }
    } catch (error) {
      failure = _describeDlnaError('Seek', error);
      if (!server.isHls || error is! _DlnaActionError) {
        throw CastSeekFailure(failure);
      }
    }
    if (!active || switching || !identical(server, _server)) return position;
    try {
      final reloaded = await CastManager.instance._seekHls(this, position);
      if (reloaded != null) return reloaded;
    } catch (error) {
      final detail = _describeDlnaError('HLS', error);
      _recordPlayback(detail);
      throw CastSeekFailure(detail);
    }
    throw CastSeekFailure(failure ?? appText('电视未报告新的 HLS 播放位置'));
  }

  Future<bool> _confirmsHlsSeek(
    DlnaController controller,
    Duration target,
  ) async {
    for (final delay in [200, 500, 750]) {
      await Future<void>.delayed(Duration(milliseconds: delay));
      if (!active || switching || !identical(controller, _controller))
        return false;
      final reported = await controller.position().timeout(
        const Duration(seconds: 3),
      );
      if (reported != null &&
          (reported - target).abs() <= const Duration(seconds: 3)) {
        return true;
      }
    }
    return false;
  }

  Future<void> setVolume(int level) => _controller.setVolume(level);

  Future<int?> getVolume() => _controller.getVolume();

  Future<({Duration? position, Duration? duration})> positionInfo() async {
    if (live) return (position: null, duration: null);
    final server = _server;
    final raw = await _controller.positionInfo();
    final info = (
      position: raw.position == null
          ? null
          : raw.position! + server.playbackOffset,
      duration:
          server.originalDuration ??
          (server.converting ? _lastDuration : raw.duration),
    );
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

  Future<void> playLiveChannel(int index) async {
    RangeError.checkValidIndex(index, liveChannels);
    if (index == _liveChannelIndex) return;
    final channel = liveChannels[index];
    final applied = await CastManager.instance._replaceCastServer(
      this,
      (previous) => previous.forLiveChannel(channel.media, device.host),
      liveChannelIndex: index,
    );
    if (applied == null) throw StateError(appText('无法切换频道，请重试'));
  }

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
        _directStartFailed = false;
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
    final entry = appText('{0} 秒 {1}', [_elapsed.elapsed.inSeconds, event]);
    _transportEvents.add(entry);
    if (kDebugMode && _playlist != null) debugPrint('Cast playback: $entry');
  }

  Future<Duration?> position() async => (await positionInfo()).position;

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
    Duration? playbackInterruptedAt;
    var lastCheck = _elapsed.elapsed;
    final interval = Duration(seconds: _playlist == null ? 10 : 2);
    _playbackWatch = Timer.periodic(interval, (timer) async {
      if (checking || switching || _changingPlaybackSpeed || !active) return;
      checking = true;
      final now = _elapsed.elapsed;
      final pollGap = now - lastCheck;
      lastCheck = now;
      if (kDebugMode &&
          _playlist != null &&
          pollGap > const Duration(seconds: 15)) {
        debugPrint('Cast playback: poll gap ${pollGap.inSeconds}s');
      }
      try {
        final state = await transportState();
        if (!identical(_playbackWatch, timer) ||
            switching ||
            _changingPlaybackSpeed ||
            !active)
          return;
        unreachable = 0;
        final ended =
            (state == 'NO_MEDIA_PRESENT' &&
                (!_server.direct || _rendererReportedPlayback)) ||
            (_rendererReportedPlayback && state == 'STOPPED');
        final watchingPlaylist = _playlist != null && _rendererReportedPlayback;
        final playing = state == 'PLAYING';
        if (playing || state == 'PAUSED_PLAYBACK') _paused = !playing;
        final observedAt = _elapsed.elapsed;
        if (ended || state == 'TRANSITIONING') {
          playbackInterruptedAt ??= observedAt;
        } else {
          playbackInterruptedAt = null;
          if (!playing) playingClock = null;
        }
        if (watchingPlaylist &&
            (playing || (ended && !_paused && !_nearEnd(_lastPosition)))) {
          try {
            final info = await positionInfo();
            if (info.position case final position?
                when playing && position > Duration.zero) {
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
        // Some TVs transition before stopping and clear their clocks at EOF.
        // Only estimate playback up to the first interruption.
        final clock = playingClock;
        final interruptedAt = playbackInterruptedAt;
        final gap = clock == null || interruptedAt == null
            ? Duration.zero
            : interruptedAt - clock.observedAt;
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
        playbackInterruptedAt = null;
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
  static const _directLiveUriTimeout = Duration(seconds: 3);
  static const _relayLiveUriTimeout = Duration(seconds: 6);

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
    bool live = false,
    VideoPlaylistSession? playlistSession,
    LiveCastSelection? liveSelection,
  }) async {
    if (_changingSession) throw StateError(appText('正在切换投屏，请稍候'));
    _changingSession = true;
    try {
      final channels = live && liveSelection != null
          ? List<LiveCastChannel>.unmodifiable(liveSelection.channels)
          : const <LiveCastChannel>[];
      final channelIndex = channels.isEmpty ? null : liveSelection!.index;
      if (channelIndex != null) {
        RangeError.checkValidIndex(channelIndex, channels);
        if (channels[channelIndex].media != media) {
          throw ArgumentError.value(channelIndex, 'liveSelection.index');
        }
      }
      final playlist = live ? null : await playlistSession?.playlistFor(media);
      final startPosition = live ? null : position;
      var server = live
          ? CastServer.direct(media, page: page, userAgent: userAgent)
          : await CastServer.start(
              media: media,
              page: page,
              title: title,
              host: device.host,
              userAgent: userAgent,
            );
      final controller = DlnaController(device);
      try {
        final previous = session;
        final backgroundEnabled = server.direct
            ? false
            : await _setBackgroundCast(
                    playlist == null ? title : appText('视频正在电视上播放'),
                  ) ||
                  (previous?.backgroundEnabled ?? false);
        _current.value = null;
        if (previous != null) previous._savePosition(previous._lastPosition);
        await previous?._close(stopRenderer: true);
        if (server.direct && previous?.backgroundEnabled == true) {
          await _setBackgroundCast(null);
        }
        final started =
            CastSession._(
                controller,
                server,
                backgroundEnabled,
                live,
                media,
                title,
                playlistSession,
                playlist,
                channels,
                channelIndex,
              )
              .._mime = mime
              .._lastPosition = startPosition;
        if (live) {
          try {
            server = await _loadLiveChannel(
              started,
              (media: media, title: title, group: ''),
              server,
              () {},
              directMime: mime,
            );
            started._server = server;
            if (!server.direct) {
              started._mime = null;
              started._backgroundEnabled = await _setBackgroundCast(title);
            }
          } on CastChannelSwitchFailure catch (failure) {
            started._directStartFailed = true;
            started._recordPlayback(failure.detail);
            debugPrint('Live cast setup: ${failure.detail}');
          } catch (failure) {
            started._directStartFailed = true;
            debugPrint('Live cast setup: ${failure.runtimeType}');
          }
        } else {
          await device._applyColor(server, startPosition);
          await controller.setMedia(
            url: server.playUrl,
            title: title,
            mime: server.converting ? server.mime : mime ?? server.mime,
            dlnaContentFeatures: server.dlnaContentFeatures,
          );
          await controller.play(from: server.converting ? null : startPosition);
        }
        _current.value = started;
        if (!live) unawaited(started._checkPlaybackSpeedCapabilities());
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
        if (!expected.live) await device._applyColor(server, position);
        await controller.setMedia(
          url: server.playUrl,
          title: expected.title,
          dlnaContentFeatures: server.dlnaContentFeatures,
          mime: server.converting ? server.mime : expected._mime ?? server.mime,
        );
        accepted = true;
        await controller.play(
          from: position == null || server.converting
              ? null
              : position - server.playbackOffset,
        );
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
        .._stopBeforeLiveSwitch = false
        .._preferLiveRelay = false
        .._directStartFailed = false
        .._paused = paused
        .._playbackSpeed = 1;
      expected._rejectedPlaybackSpeeds.clear();
      if (!expected.live) unawaited(expected._checkPlaybackSpeedCapabilities());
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

  Future<Duration?> _seekHls(CastSession session, Duration position) =>
      _replaceCastServer(
        session,
        (previous) => previous.fromHlsPosition(position, session.device.host),
      );

  Future<Duration?> _replaceCastServer(
    CastSession session,
    Future<CastServer?> Function(CastServer) replacement, {
    int? liveChannelIndex,
    Duration? resumeAt,
  }) async {
    if (_changingSession || !session.active) return null;
    _changingSession = true;
    final change = _pendingChange = Completer<void>();
    session._setSwitching(true);
    final previous = session._server;
    final controller = session._controller;
    final mime = previous.converting
        ? previous.mime
        : session._mime ?? previous.mime;
    final previousPosition = session._lastPosition ?? previous.playbackOffset;
    final previousSpeed = session._playbackSpeed;
    final channel = liveChannelIndex == null
        ? null
        : session.liveChannels[liveChannelIndex];
    final title = channel?.title ?? session.title;
    CastServer? next;
    var changedMedia = false;
    var paused = session._paused;
    try {
      next = await replacement(previous);
      if (next == null) return null;
      var speed = 1.0;
      if (channel != null) {
        next = await _loadLiveChannel(
          session,
          channel,
          next,
          () => changedMedia = true,
        );
      } else {
        paused = await _readPaused(controller, paused);
        await controller.setMedia(
          url: next.playUrl,
          title: title,
          mime: next.converting ? next.mime : session._mime ?? next.mime,
          dlnaContentFeatures: next.dlnaContentFeatures,
        );
        changedMedia = true;
        speed = await _playAtSavedSpeed(
          controller,
          previousSpeed,
          from: next.converting ? null : resumeAt,
        );
        if (next.liveTranscoder case final liveTranscoder?) {
          await liveTranscoder.started.timeout(const Duration(seconds: 12));
        }
        if (paused) await controller.pause();
      }
      var backgroundEnabled = session.backgroundEnabled;
      if (previous.direct != next.direct) {
        if (next.direct) {
          if (backgroundEnabled) await _setBackgroundCast(null);
          backgroundEnabled = false;
        } else {
          backgroundEnabled = await _setBackgroundCast(title);
        }
      }
      final newPosition = resumeAt ?? next.playbackOffset;
      session
        .._server = next
        .._backgroundEnabled = backgroundEnabled
        .._directStartFailed = false
        .._lastPosition = newPosition
        .._lastDuration = resumeAt == null
            ? next.originalDuration
            : session._lastDuration
        .._rendererReportedPlayback = false
        .._lastTransport = null
        .._paused = channel == null && paused
        .._playbackSpeed = speed;
      if (channel != null) {
        session
          .._media = channel.media
          .._title = channel.title
          .._mime = null
          .._liveChannelIndex = liveChannelIndex;
      }
      next = null;
      _watch(session);
      try {
        await previous.close();
      } catch (_) {
        // The new playlist is already active.
      }
      return newPosition;
    } catch (_) {
      if (changedMedia && !session.directStartFailed) {
        try {
          await controller.setMedia(
            url: previous.playUrl,
            title: session.title,
            mime: mime,
            dlnaContentFeatures: previous.dlnaContentFeatures,
            timeout: channel == null
                ? null
                : previous.direct
                ? _directLiveUriTimeout
                : _relayLiveUriTimeout,
          );
          await _playAtSavedSpeed(
            controller,
            previousSpeed,
            from: previous.converting
                ? null
                : previousPosition - previous.playbackOffset,
          );
          if (paused) await controller.pause();
        } catch (_) {
          // Keep the original session available if the renderer reconnects.
        }
      }
      rethrow;
    } finally {
      try {
        await next?.close();
      } finally {
        _changingSession = false;
        _pendingChange = null;
        change.complete();
        session._setSwitching(false);
      }
    }
  }

  Future<CastServer> _loadLiveChannel(
    CastSession session,
    LiveCastChannel channel,
    CastServer initial,
    void Function() rendererChanged, {
    String? directMime,
  }) async {
    final controller = session._controller;

    Future<void> stop() async {
      try {
        await controller.stop();
        rendererChanged();
      } on _DlnaActionError catch (error) {
        if (error.code != 501 && error.code != 701) {
          throw CastChannelSwitchFailure._('Stop', error);
        }
        // An idle receiver may reject Stop and still accept a new URI.
      } catch (error) {
        throw CastChannelSwitchFailure._('Stop', error);
      }
    }

    Future<void> start(CastServer server) async {
      var action = 'SetAVTransportURI';
      try {
        await controller.setMedia(
          url: server.playUrl,
          title: channel.title,
          mime: server.direct ? directMime ?? server.mime : server.mime,
          dlnaContentFeatures: server.dlnaContentFeatures,
          timeout: server.direct ? _directLiveUriTimeout : _relayLiveUriTimeout,
        );
        rendererChanged();
        action = 'Play';
        await controller.play();
      } catch (error) {
        final relay = server.liveTranscoder;
        final String? relayStatus;
        if (relay == null ||
            action != 'SetAVTransportURI' ||
            error is! TimeoutException) {
          relayStatus = null;
        } else if (relay.sentMedia) {
          relayStatus = appText('中继已发送视频数据');
        } else if (relay.receivedRequest) {
          relayStatus = appText('电视已访问中继，视频还未发出');
        } else {
          relayStatus = appText('电视未访问中继地址');
        }
        final failure = CastChannelSwitchFailure._(
          action,
          error,
          mode: relay == null ? null : appText(relay.original ? '原画' : '兼容转码'),
          relayStatus: relayStatus,
        );
        if (failure._uriTimedOut) rendererChanged();
        throw failure;
      }
    }

    Future<void> load(CastServer server) async {
      final stopFirst = session._stopBeforeLiveSwitch;
      if (stopFirst) await stop();
      try {
        await start(server);
      } on CastChannelSwitchFailure catch (failure) {
        if (stopFirst || !failure._needsTransportReset) rethrow;
        session._recordPlayback(failure.detail);
        await stop();
        await start(server);
        if (failure._cause case _DlnaActionError(code: 701 || 705)) {
          session._stopBeforeLiveSwitch = true;
        }
      }
    }

    if (!initial.direct || !session._preferLiveRelay) {
      try {
        await load(initial);
        return initial;
      } on CastChannelSwitchFailure catch (failure) {
        if (!initial.direct || !failure._canRelay) rethrow;
        session._recordPlayback(failure.detail);
        debugPrint('Live cast direct: ${failure.detail}; using relay');
        if (failure._uriTimedOut) session._preferLiveRelay = true;
      }
    }
    final relay = await initial.forLiveChannel(
      channel.media,
      session.device.host,
      transcoder: LiveCastTranscoder(
        '${AndroidStorage.nativeLibraries}/liblightly_ffmpeg.so',
        original: true,
      ),
    );
    try {
      await load(relay);
    } catch (_) {
      await relay.close();
      rethrow;
    }
    await initial.close();
    return relay;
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
      await session.device._applyColor(source, resume);
      Future<double> startEpisode() async {
        await session._controller.setMedia(
          url: source.playUrl,
          title: item.name,
          mime: source.mime,
          dlnaContentFeatures: source.dlnaContentFeatures,
        );
        return _playAtSavedSpeed(
          session._controller,
          session._playbackSpeed,
          from: source.converting ? null : resume,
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
      session._rejectedPlaybackSpeeds.clear();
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
            dlnaContentFeatures: previous.dlnaContentFeatures,
            mime: session._mime ?? previous.mime,
          );
          session._playbackSpeed = await _playAtSavedSpeed(
            session._controller,
            session._playbackSpeed,
            from: session._lastPosition == null
                ? null
                : session._lastPosition! - previous.playbackOffset,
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
}
