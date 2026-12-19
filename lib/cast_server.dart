import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'cast_sdr.dart';
import 'hls_download.dart';
import 'live_cast_transcoder.dart';
import 'video_http.dart';
import 'app_language.dart';
import 'bounded_response.dart';

typedef _HlsCastClip = ({
  String manifest,
  Uri? base,
  Duration offset,
  Duration duration,
});

/// Supplies a playback address for one cast media item.
///
/// Local files are streamed straight from disk. Remote URLs (the direct video
/// or HLS playlist discovered by the in-page player) are proxied so the TV only
/// ever talks to this computer and the original page URL can be sent as the
/// `Referer` header, which several CDNs require.
class CastServer {
  CastServer._(
    this._server,
    this._token,
    this._media,
    this._page,
    this._browserUserAgent,
    this._name,
    this._localAddress,
    this._document,
    this._offline,
    this._features,
    this._hlsClip,
    this._transcoder,
  );

  /// Gives the renderer the source URL without opening a local HTTP server.
  CastServer.direct(String media, {String page = '', String? userAgent})
    : _server = null,
      _token = '',
      _media = media,
      _page = page,
      _browserUserAgent = userAgent,
      _name = Uri.parse(media).pathSegments.lastOrNull ?? '',
      _localAddress = '',
      _document = null,
      _offline = null,
      _features = null,
      _hlsClip = null,
      _transcoder = null;

  final HttpServer? _server;
  final String _token;
  final String _media;
  final String _page;
  final String? _browserUserAgent;
  final String _name;
  final String _localAddress;
  final _CastDocument? _document;
  final OfflineHlsVideo? _offline;
  final String? _features;
  String? get dlnaContentFeatures => converting
      ? 'DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01100000000000000000000000000000'
      : _features;
  CastSdrStream? _sdr;
  bool get converting => _sdr != null;
  CastColor color = CastColor.unknown;
  Future<Map<String, num>?>? _metadata;

  Future<Map<String, num>?> _probe() => _metadata ??= _probeSource();

  Future<Map<String, num>?> _probeSource() async {
    if (!Platform.isAndroid) return null;
    final data = await androidDownloads
        .invokeMapMethod<String, num>('readCastVideoFormat', {
          'source': isDownloadPreview && !isHls ? _media : _sourceUrl,
          'hls':
              isHls || contentTypeFor(_name) == 'application/vnd.apple.mpegurl',
        });
    final code = data?['color']?.toInt() ?? 0;
    final duration = data?['durationUs']?.toInt();
    if (duration != null && duration > 0) {
      _sourceDuration = Duration(microseconds: duration);
    }
    if (code >= 0 && code < CastColor.values.length) {
      color = CastColor.values[code];
    }
    return data;
  }

  Future<bool> enableSdr(Duration position) async {
    await _probe();
    if (color != CastColor.pq && color != CastColor.hlg) return false;
    final stream = CastSdrStream(_token, position);
    try {
      await stream.start(
        Uri.parse(_sourceUrl).replace(host: '127.0.0.1'),
        isHls || mime == 'application/vnd.apple.mpegurl',
      );
      _sdr = stream;
      return true;
    } catch (_) {
      await stream.close();
      throw CastSdrFailure();
    }
  }

  final _HlsCastClip? _hlsClip;
  final LiveCastTranscoder? _transcoder;
  int _activeRequests = 0;
  final _elapsed = Stopwatch()..start();
  int _mediaRequests = 0;
  int _mediaErrors = 0;
  int? _lastMediaRequest;
  Future<CastVideoFormat?>? _videoFormat;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..autoUncompress = false;

  static Future<CastServer> start({
    required String media,
    required String page,
    required String title,
    required String host,
    String? userAgent,
    LiveCastTranscoder? transcoder,
  }) => _start(
    media: media,
    page: page,
    name: _mediaName(title, media),
    host: host,
    userAgent: userAgent,
    transcoder: transcoder,
  );

  static Future<CastServer> _start({
    required String media,
    required String page,
    required String name,
    required String host,
    String? userAgent,
    _HlsCastClip? hlsClip,
    LiveCastTranscoder? transcoder,
    String? localAddress,
  }) async {
    localAddress ??= await _resolveLocalAddress(host);
    final mediaUri = Uri.tryParse(media);
    final document = mediaUri?.scheme == 'content'
        ? await _CastDocument.open(media)
        : null;
    final file = File(media);
    final offline = file.isAbsolute ? await OfflineHlsVideo.open(file) : null;
    final seekableTorrent =
        mediaUri?.scheme == 'http' &&
        mediaUri?.host == '127.0.0.1' &&
        mediaUri?.pathSegments.firstOrNull == 'bt-preview';
    final seekableFile =
        seekableTorrent ||
        document != null ||
        (offline == null && file.isAbsolute && await file.exists());
    final HttpServer server;
    try {
      server = await HttpServer.bind(
        host == '127.0.0.1' || host == 'localhost'
            ? InternetAddress.loopbackIPv4
            : InternetAddress.anyIPv4,
        0,
      );
    } catch (_) {
      await document?.close();
      rethrow;
    }
    final instance = CastServer._(
      server,
      _newToken(),
      media,
      page,
      userAgent,
      transcoder == null ? name : 'live.ts',
      localAddress,
      document,
      offline,
      transcoder != null
          ? transcoder.contentFeatures
          : seekableFile &&
                !name.toLowerCase().endsWith('.m3u8') &&
                !name.toLowerCase().endsWith('.mpd')
          ? 'DLNA.ORG_OP=01;DLNA.ORG_CI=0;'
                'DLNA.ORG_FLAGS=01700000000000000000000000000000'
          : null,
      hlsClip,
      transcoder,
    );
    server.listen(instance._handle, onError: (Object _) {});
    return instance;
  }

  /// The URL that should be handed to the TV.
  String get playUrl => converting
      ? Uri.parse(_sourceUrl)
            .replace(pathSegments: ['cast', _token, 'output', 'sdr.mp4'])
            .toString()
      : _sourceUrl;

  String get _sourceUrl => direct
      ? _media
      : Uri(
          scheme: 'http',
          host: _localAddress,
          port: _server!.port,
          pathSegments: ['cast', _token, _name],
        ).toString();

  String get localAddress => _localAddress;
  String get sourcePage => _page;
  String? get sourceUserAgent => _browserUserAgent;
  bool get direct => _server == null;
  LiveCastTranscoder? get liveTranscoder => _transcoder;
  String get mime {
    if (converting) return 'video/mp4';
    if (_transcoder != null) return LiveCastTranscoder.mime;
    final type = contentTypeFor(_name);
    return direct && type == 'application/octet-stream'
        ? 'application/vnd.apple.mpegurl'
        : type;
  }

  bool get isHls =>
      _offline != null ||
      (Uri.tryParse(_media)?.path.toLowerCase().endsWith('.m3u8') ?? false);
  bool get isDownloadPreview {
    final source = Uri.tryParse(_media);
    return source != null &&
        source.scheme == 'http' &&
        source.host == '127.0.0.1' &&
        const {
          'preview',
          'bt-preview',
        }.contains(source.pathSegments.firstOrNull);
  }

  Duration get playbackOffset =>
      (_hlsClip?.offset ?? Duration.zero) + (_sdr?.offset ?? Duration.zero);
  Duration? _sourceDuration;
  Duration? get originalDuration =>
      _hlsClip?.duration ?? (converting ? _sourceDuration : null);

  Future<CastVideoFormat?> readVideoFormat() =>
      _videoFormat ??= _readVideoFormat().then((format) {
        if (isDownloadPreview &&
            (format?.bitrate == null || format?.fps == null)) {
          _videoFormat = null;
        }
        return format;
      });

  Future<CastVideoFormat?> _readVideoFormat() async {
    if (!Platform.isAndroid) return null;
    final hls = isHls || mime == 'application/vnd.apple.mpegurl';
    final preview = isDownloadPreview && !hls;
    var sample = preview ? await _sampleVideoFormat(hls: false) : null;
    Map<String, num>? metadata;
    try {
      metadata = await _probe();
      if (preview && metadata == null) _metadata = null;
    } on PlatformException {
      // Some cast sources do not provide readable metadata.
    } on MissingPluginException {
      // Video metadata is read by Android.
    }
    final width = metadata?['width']?.toInt();
    final height = metadata?['height']?.toInt();
    final bitrate = metadata?['bitrate']?.toInt();
    final fps = metadata?['fps']?.toDouble();
    if (!preview &&
        (hls || metadata?['videoTracks'] == 1) &&
        (width == null || height == null || bitrate == null || fps == null)) {
      sample = await _sampleVideoFormat(hls: hls);
    }
    if (metadata == null && sample == null) return null;
    return (
      width: width ?? sample?.width,
      height: height ?? sample?.height,
      bitrate: bitrate ?? sample?.bitrate,
      fps: fps ?? sample?.fps,
    );
  }

  Future<CastVideoFormat?> _sampleVideoFormat({required bool hls}) async {
    CastServer? temporaryProxy;
    try {
      final preview = isDownloadPreview && !hls;
      var source = Uri.parse(preview ? _media : _sourceUrl);
      // The bundled FFmpeg reads HTTP. Keep any HTTPS access inside the app.
      if (direct && source.scheme == 'https') {
        temporaryProxy = await CastServer.start(
          media: _media,
          page: _page,
          title: _name,
          host: '127.0.0.1',
          userAgent: _browserUserAgent,
        );
        source = Uri.parse(temporaryProxy.playUrl);
      }
      return await sampleCastVideoFormat(
        '${AndroidStorage.nativeLibraries}/liblightly_ffmpeg.so',
        source,
        hls: hls,
        // MP4 and MOV can store their track metadata at the end of the file.
        sequential: preview && mime != 'video/mp4' && mime != 'video/quicktime',
      );
    } catch (_) {
      return null;
    } finally {
      await temporaryProxy?.close();
    }
  }

  Future<CastServer?> fromHlsPosition(Duration target, String host) async {
    if (!isHls) return null;
    final String playlist;
    final Uri? base;
    if (_offline case final video?) {
      playlist = await _readPlaylist(video.manifest.openRead());
      base = null;
    } else {
      final mediaUrl = Uri.parse(_media);
      if (mediaUrl.scheme != 'http' && mediaUrl.scheme != 'https') return null;
      final (:url, :response) = await requestVideo(
        _client,
        mediaUrl,
        referer: _page,
        userAgent: _browserUserAgent ?? _userAgent,
        timeout: const Duration(seconds: 8),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>().timeout(const Duration(seconds: 8));
        return null;
      }
      playlist = await _readPlaylist(response);
      base = url;
    }
    final clip = _clipHls(playlist, base, target);
    if (clip == null) return null;
    return _start(
      media: _media,
      page: _page,
      name: _name,
      host: host,
      userAgent: _browserUserAgent,
      hlsClip: clip,
    );
  }

  Future<CastServer> forDevice(
    String host, {
    LiveCastTranscoder? transcoder,
  }) async {
    if (direct && transcoder == null) return asDirect();
    final current = _transcoder;
    return _start(
      media: _media,
      page: _page,
      name: _name,
      host: host,
      userAgent: _browserUserAgent,
      hlsClip: _hlsClip,
      transcoder:
          transcoder ??
          (current == null
              ? null
              : LiveCastTranscoder(
                  current.program,
                  original: current.original,
                )),
    );
  }

  CastServer asDirect() =>
      CastServer.direct(_media, page: _page, userAgent: _browserUserAgent);

  Future<CastServer> forLiveChannel(
    String media,
    String host, {
    LiveCastTranscoder? transcoder,
  }) async {
    final current = _transcoder;
    final relay =
        transcoder ??
        (current == null
            ? null
            : LiveCastTranscoder(current.program, original: current.original));
    if (relay == null) {
      return CastServer.direct(
        media,
        page: _page,
        userAgent: _browserUserAgent,
      );
    }
    return _start(
      media: media,
      page: _page,
      name: 'live.ts',
      host: host,
      localAddress: direct ? null : _localAddress,
      userAgent: _browserUserAgent,
      transcoder: relay,
    );
  }

  bool get isServing => _activeRequests > 0;
  String get diagnostics => appText('视频请求 {0} 次，异常 {1} 次，最近一次在第 {2} 秒', [
    _mediaRequests,
    _mediaErrors,
    _lastMediaRequest ?? '—',
  ]);

  Future<void> close() async {
    try {
      await _sdr?.close();
    } on PlatformException {
      // Still release sockets and document handles if Android already stopped.
    }
    _transcoder?.close();
    _client.close(force: true);
    try {
      await _server?.close(force: true);
    } finally {
      await _document?.close();
    }
  }

  static String _newToken() {
    final random = Random.secure();
    final bytes = List<int>.generate(18, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static const _videoExtensions = {
    'mp4',
    'm4v',
    'mkv',
    'webm',
    'mov',
    'avi',
    'ts',
    'flv',
    'm3u8',
    'mpd',
    'mp3',
    'm4a',
    'aac',
  };

  static String _mediaName(String title, String media) {
    final mediaPath = Uri.tryParse(media)?.path ?? media;
    final mediaExtension = mediaPath.contains('.')
        ? mediaPath.split('.').last.toLowerCase()
        : '';
    var name = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (name.isEmpty) name = 'video';
    if (name.length > 96) name = name.substring(0, 96);
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    if (mediaExtension == 'm3u8' && extension != 'm3u8') return '$name.m3u8';
    if (_videoExtensions.contains(extension)) return name;
    if (_videoExtensions.contains(mediaExtension)) {
      return '$name.$mediaExtension';
    }
    return '$name.mp4';
  }

  static String contentTypeFor(String name) {
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    return switch (extension) {
      'mp4' || 'm4v' || 'm4s' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      'mov' => 'video/quicktime',
      'avi' => 'video/x-msvideo',
      'ts' => 'video/mp2t',
      'flv' => 'video/x-flv',
      'm3u8' => 'application/vnd.apple.mpegurl',
      'mpd' => 'application/dash+xml',
      'm4a' => 'audio/mp4',
      'mp3' => 'audio/mpeg',
      'aac' => 'audio/aac',
      _ => 'application/octet-stream',
    };
  }

  static bool _isPrivate(String address) {
    if (address.startsWith('10.')) return true;
    if (address.startsWith('192.168.')) return true;
    if (address.startsWith('169.254.')) return true;
    final parts = address.split('.');
    if (parts.length != 4) return false;
    final first = int.tryParse(parts[0]);
    final second = int.tryParse(parts[1]);
    return first == 172 && second != null && second >= 16 && second <= 31;
  }

  static int _addressRank(String address) {
    if (address.startsWith('192.168.')) return 3;
    if (address.startsWith('10.')) return 2;
    if (address.startsWith('172.')) return 1;
    return 0;
  }

  /// Finds the local address that the TV can use to reach this computer.
  static Future<String> _resolveLocalAddress(String host) async {
    if (host == '127.0.0.1' || host == 'localhost') return '127.0.0.1';
    InternetAddress? target;
    try {
      final targets = await InternetAddress.lookup(host);
      target = targets.firstWhere(
        (address) => address.type == InternetAddressType.IPv4,
        orElse: () => targets.first,
      );
    } catch (_) {
      // Fall through to the interface scan below.
    }
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final addresses = [
      for (final interface in interfaces) ...interface.addresses,
    ];
    if (target != null && !target.isLoopback) {
      // Prefer an address on the same subnet as the TV.
      for (final address in addresses) {
        if (_sameSubnet(address.address, target.address)) {
          return address.address;
        }
      }
    }
    final private =
        addresses.where((address) => _isPrivate(address.address)).toList()
          ..sort((a, b) => _addressRank(b.address) - _addressRank(a.address));
    if (private.isNotEmpty) return private.first.address;
    if (addresses.isNotEmpty) return addresses.first.address;
    throw StateError(appText('找不到可供电视访问的局域网地址，请检查网络连接'));
  }

  static bool _sameSubnet(String a, String b) {
    final aParts = a.split('.');
    final bParts = b.split('.');
    if (aParts.length != 4 || bParts.length != 4) return false;
    for (var i = 0; i < 3; i++) {
      if (aParts[i] != bParts[i]) return false;
    }
    return true;
  }

  Future<void> _handle(HttpRequest request) async {
    _activeRequests++;
    var authorized = false;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments[0] != 'cast') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (segments[1] != _token) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      authorized = true;
      _mediaRequests++;
      _lastMediaRequest = _elapsed.elapsed.inSeconds;
      if (_sdr case final sdr?
          when segments.length == 4 &&
              segments[2] == 'output' &&
              segments[3] == 'sdr.mp4') {
        await sdr.serve(request, dlnaContentFeatures!);
        return;
      }
      if (_hlsClip case final clip?
          when segments.length == 3 && segments[2] == _name) {
        await _sendPlaylist(
          request,
          clip.base == null
              ? clip.manifest
              : _rewritePlaylist(clip.manifest, clip.base!),
        );
        return;
      }
      if (_offline case final offline?) {
        final file = segments.length == 3 && segments[2] == _name
            ? offline.manifest
            : await offline.resolve(segments.skip(2).toList());
        if (file == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        } else {
          final name = file.uri.pathSegments.last;
          await _serveRange(
            request,
            await file.length(),
            file.openRead,
            contentType: name.endsWith('.m3u8')
                ? contentTypeFor(name)
                : (await hlsSegmentContentType(file)).mimeType,
          );
        }
        return;
      }
      if (segments.length >= 3 && segments[2] == 'proxy') {
        final encoded = request.uri.queryParameters['u'];
        final target = encoded == null ? null : _decodeTarget(encoded);
        if (target == null) {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
          return;
        }
        await _serveRemote(request, target);
        return;
      }
      if (_transcoder case final transcoder?) {
        if (segments.length == 3 && segments[2] == _name) {
          await transcoder.serve(
            request,
            Uri(
              scheme: 'http',
              host: '127.0.0.1',
              port: _server!.port,
              pathSegments: ['cast', _token, 'source'],
            ),
          );
        } else if (segments.length == 3 &&
            segments[2] == 'source' &&
            request.connectionInfo?.remoteAddress.isLoopback == true) {
          await _serveRemote(request, Uri.parse(_media));
        } else {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
        return;
      }
      final document = _document;
      final file = File(_media);
      if (document != null) {
        await _serveRange(request, document.length, document.openRead);
      } else if (await file.exists()) {
        await _serveFile(request, file);
      } else {
        await _serveRemote(request, Uri.parse(_media));
      }
    } catch (_) {
      if (authorized) _mediaErrors++;
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {
        // The TV may already have closed the connection.
      }
    } finally {
      _activeRequests--;
    }
  }

  static Uri? _decodeTarget(String encoded) {
    try {
      final padded = encoded.padRight((encoded.length + 3) ~/ 4 * 4, '=');
      final uri = Uri.parse(utf8.decode(base64Url.decode(padded)));
      if (uri.scheme != 'http' && uri.scheme != 'https') return null;
      return uri;
    } catch (_) {
      return null;
    }
  }

  String _proxyUrl(Uri target, String host) => Uri(
    scheme: 'http',
    host: host,
    port: _server!.port,
    pathSegments: [
      'cast',
      _token,
      'proxy',
      target.pathSegments.lastOrNull ?? 'media',
    ],
    queryParameters: {
      'u': base64UrlEncode(utf8.encode(target.toString())).replaceAll('=', ''),
    },
  ).toString();

  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36';

  Future<void> _serveFile(HttpRequest request, File file) async =>
      _serveRange(request, await file.length(), file.openRead);

  Future<void> _serveRange(
    HttpRequest request,
    int length,
    Stream<List<int>> Function(int start, int end) openRead, {
    String? contentType,
  }) async {
    final range = _parseRange(
      request.headers.value(HttpHeaders.rangeHeader),
      length,
    );
    final response = request.response;
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      await response.close();
      return;
    }
    final (start, end) = range;
    final partial = request.headers.value(HttpHeaders.rangeHeader) != null;
    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (dlnaContentFeatures case final features?
        when request.headers.value('getcontentFeatures.dlna.org') == '1') {
      response.headers.set('contentFeatures.dlna.org', features);
    }
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      contentType ?? contentTypeFor(_name),
    );
    response.headers.set(HttpHeaders.contentLengthHeader, '${end - start}');
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$length',
      );
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    try {
      await response.addStream(openRead(start, end));
    } finally {
      await response.close();
    }
  }

  Future<void> _serveRemote(HttpRequest request, Uri target) async {
    final isPlaylist = target.path.toLowerCase().endsWith('.m3u8');
    if (isPlaylist) {
      await _servePlaylist(request, target);
      return;
    }
    final type = contentTypeFor(target.path);
    await _proxy(
      request,
      target,
      contentType:
          type == 'application/octet-stream' && target.toString() == _media
          ? contentTypeFor(_name)
          : type,
    );
  }

  Future<void> _servePlaylist(HttpRequest request, Uri target) async {
    final (:url, :response) = await requestVideo(
      _client,
      target,
      referer: _page,
      userAgent: _browserUserAgent ?? _userAgent,
      timeout: const Duration(seconds: 15),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      await response.drain<void>();
      return;
    }
    await _respondWithPlaylist(request, url, response);
  }

  Future<void> _respondWithPlaylist(
    HttpRequest request,
    Uri target,
    HttpClientResponse response,
  ) async => _sendPlaylist(
    request,
    _rewritePlaylist(
      await _readPlaylist(response),
      target,
      host:
          _transcoder != null &&
              request.connectionInfo?.remoteAddress.isLoopback == true
          ? '127.0.0.1'
          : _localAddress,
    ),
  );

  static Future<String> _readPlaylist(Stream<List<int>> source) =>
      readBoundedUtf8(
        source,
        maxBytes: 1024 * 1024,
        timeout: const Duration(seconds: 15),
        limitError: () => FormatException(appText('播放列表过大')),
      );

  static Future<void> _sendPlaylist(HttpRequest request, String source) async {
    final body = utf8.encode(source);
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/vnd.apple.mpegurl',
    );
    request.response.headers.set(
      HttpHeaders.contentLengthHeader,
      '${body.length}',
    );
    if (request.method == 'HEAD') {
      await request.response.close();
      return;
    }
    request.response.add(body);
    await request.response.close();
  }

  static _HlsCastClip? _clipHls(String source, Uri? base, Duration target) {
    final lines = const LineSplitter()
        .convert(source)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.firstOrNull != '#EXTM3U' ||
        lines.lastOrNull != '#EXT-X-ENDLIST') {
      return null;
    }
    // A single complete media list can be shortened without losing another
    // rendition, encryption state, or an implicit byte-range offset.
    final headers = <String>['#EXTM3U'];
    final media = <String>[];
    var sequence = 0;
    var discontinuitySequence = 0;
    var segment = 0;
    var discard = 0;
    var firstLine = 0;
    var firstDiscontinuity = 0;
    var elapsedUs = 0;
    var startUs = 0;
    String? currentMap;
    String? firstMap;
    for (var i = 1; i < lines.length - 1; i++) {
      final line = lines[i];
      final colon = line.indexOf(':');
      final tag = colon < 0 ? line : line.substring(0, colon);
      switch (tag) {
        case '#EXT-X-VERSION':
        case '#EXT-X-TARGETDURATION':
        case '#EXT-X-PLAYLIST-TYPE':
        case '#EXT-X-INDEPENDENT-SEGMENTS':
          headers.add(line);
        case '#EXT-X-MEDIA-SEQUENCE':
          final parsed = int.tryParse(line.substring(colon + 1));
          if (parsed == null || parsed < 0) return null;
          sequence = parsed;
        case '#EXT-X-DISCONTINUITY-SEQUENCE':
          final parsed = int.tryParse(line.substring(colon + 1));
          if (parsed == null || parsed < 0) return null;
          discontinuitySequence = parsed;
        case '#EXT-X-START':
          break;
        case '#EXT-X-KEY':
          if (line != '#EXT-X-KEY:METHOD=NONE') return null;
        case '#EXT-X-MAP':
          if (line.contains('BYTERANGE=')) return null;
          currentMap = line;
          media.add(line);
        case '#EXT-X-DISCONTINUITY':
          discontinuitySequence++;
          media.add(line);
        case '#EXT-X-PROGRAM-DATE-TIME':
          media.add(line);
        case '#EXTINF':
          final seconds = double.tryParse(
            line.substring(colon + 1).split(',').first,
          );
          if (seconds == null ||
              !seconds.isFinite ||
              seconds <= 0 ||
              seconds > 86400 ||
              i + 1 >= lines.length - 1 ||
              lines[i + 1].startsWith('#')) {
            return null;
          }
          if (segment == 0 || elapsedUs <= target.inMicroseconds) {
            startUs = elapsedUs;
            discard = segment;
            firstLine = media.length;
            firstMap = currentMap;
            firstDiscontinuity = discontinuitySequence;
          }
          segment++;
          elapsedUs += (seconds * Duration.microsecondsPerSecond).round();
          media.addAll([line, lines[++i]]);
        default:
          if (!line.startsWith('#') || line.startsWith('#EXT')) return null;
      }
    }
    if (segment == 0) return null;
    final manifest = [
      ...headers,
      '#EXT-X-MEDIA-SEQUENCE:${sequence + discard}',
      if (firstDiscontinuity > 0)
        '#EXT-X-DISCONTINUITY-SEQUENCE:$firstDiscontinuity',
      ?firstMap,
      ...media.skip(firstLine),
      '#EXT-X-ENDLIST',
      '',
    ].join('\n');
    return (
      manifest: manifest,
      base: base,
      offset: Duration(microseconds: startUs),
      duration: Duration(microseconds: elapsedUs),
    );
  }

  String _rewritePlaylist(String source, Uri base, {String? host}) {
    final proxyHost = host ?? _localAddress;
    final output = StringBuffer();
    final uriAttribute = RegExp(r'URI="([^"]+)"');
    for (final line in const LineSplitter().convert(source)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        output.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        output.writeln(
          line.replaceAllMapped(uriAttribute, (match) {
            final resolved = base.resolve(match.group(1)!);
            return 'URI="${_proxyUrl(resolved, proxyHost)}"';
          }),
        );
        continue;
      }
      output.writeln(_proxyUrl(base.resolve(trimmed), proxyHost));
    }
    return output.toString();
  }

  Future<void> _proxy(
    HttpRequest request,
    Uri target, {
    String? contentType,
  }) async {
    final (:url, :response) = await requestVideo(
      _client,
      target,
      method: request.method,
      referer: _page,
      userAgent: _browserUserAgent ?? _userAgent,
      range: request.headers.value(HttpHeaders.rangeHeader),
      timeout: const Duration(seconds: 15),
    );
    final mime = response.headers.contentType?.mimeType.toLowerCase();
    if (request.method == 'GET' &&
        response.statusCode == HttpStatus.ok &&
        (mime == 'application/vnd.apple.mpegurl' ||
            mime == 'application/x-mpegurl')) {
      await _respondWithPlaylist(request, url, response);
      return;
    }
    final out = request.response;
    out.statusCode = response.statusCode;
    for (final name in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
    ]) {
      final value = response.headers.value(name);
      if (value != null) out.headers.set(name, value);
    }
    if (out.headers.value(HttpHeaders.contentTypeHeader) == null) {
      out.headers.set(
        HttpHeaders.contentTypeHeader,
        contentType ?? 'application/octet-stream',
      );
    }
    final ranges = response.headers[HttpHeaders.acceptRangesHeader];
    out.headers.set(
      HttpHeaders.acceptRangesHeader,
      ranges?.toSet().join(', ') ?? 'bytes',
    );
    if (request.method == 'HEAD') {
      await response.drain<void>();
      await out.close();
      return;
    }
    await out.addStream(response);
    await out.close();
  }

  /// Returns an inclusive start and exclusive end, or null for `416`.
  static (int, int)? _parseRange(String? header, int length) {
    if (header == null || header.isEmpty) return (0, length);
    if (!header.startsWith('bytes=')) return null;
    final parts = header.substring(6);
    if (parts.contains(',')) return null;
    final dash = parts.indexOf('-');
    if (dash < 0) return null;
    final startText = parts.substring(0, dash).trim();
    final endText = parts.substring(dash + 1).trim();
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      final start = max(0, length - suffix);
      return (start, length);
    }
    final start = int.tryParse(startText);
    if (start == null || start < 0 || start >= length) return null;
    final end = endText.isEmpty ? length : int.tryParse(endText);
    if (end == null) return null;
    final exclusive = min(length, end + 1);
    if (exclusive <= start) return null;
    return (start, exclusive);
  }

  /// Exposed for tests: parse a single-range `Range` header.
  static (int, int)? parseRangeForTest(String? header, int length) =>
      _parseRange(header, length);

  /// Exposed for tests: rewrite playlist URIs to go through this server.
  String rewritePlaylistForTest(String source, Uri base) =>
      _rewritePlaylist(source, base);
}

class _CastDocument {
  _CastDocument(this.id, this.length);

  final int id;
  final int length;

  static Future<_CastDocument> open(String uri) async {
    final result = await androidDownloads.invokeMapMethod<String, int>(
      'openCastDocument',
      {'uri': uri},
    );
    if (result == null) throw FileSystemException(appText('无法读取视频'));
    return _CastDocument(result['id']!, result['length']!);
  }

  Stream<List<int>> openRead(int start, int end) async* {
    var offset = start;
    while (offset < end) {
      final size = min(end - offset, 512 * 1024);
      final bytes = await androidDownloads.invokeMethod<Uint8List>(
        'readCastDocument',
        {'id': id, 'offset': offset, 'length': size},
      );
      if (bytes == null || bytes.isEmpty || bytes.length > size) {
        throw FileSystemException(appText('无法读取视频'));
      }
      offset += bytes.length;
      yield bytes;
    }
  }

  Future<void> close() =>
      androidDownloads.invokeMethod<void>('closeCastDocument', {'id': id});
}
