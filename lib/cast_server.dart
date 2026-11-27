import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'android_storage.dart';
import 'hls_download.dart';
import 'video_http.dart';
import 'app_language.dart';

/// Serves one media item to a TV on the local network.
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
  );

  final HttpServer _server;
  final String _token;
  final String _media;
  final String _page;
  final String? _browserUserAgent;
  final String _name;
  final String _localAddress;
  final _CastDocument? _document;
  final OfflineHlsVideo? _offline;
  int _activeRequests = 0;
  final _elapsed = Stopwatch()..start();
  int _mediaRequests = 0;
  int _mediaErrors = 0;
  int? _lastMediaRequest;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..autoUncompress = false;

  static Future<CastServer> start({
    required String media,
    required String page,
    required String title,
    required String host,
    String? userAgent,
  }) => _start(
    media: media,
    page: page,
    name: _mediaName(title, media),
    host: host,
    userAgent: userAgent,
  );

  static Future<CastServer> _start({
    required String media,
    required String page,
    required String name,
    required String host,
    String? userAgent,
  }) async {
    final localAddress = await _resolveLocalAddress(host);
    final document = Uri.tryParse(media)?.scheme == 'content'
        ? await _CastDocument.open(media)
        : null;
    final file = File(media);
    final offline = file.isAbsolute ? await OfflineHlsVideo.open(file) : null;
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
      name,
      localAddress,
      document,
      offline,
    );
    server.listen(instance._handle, onError: (Object _) {});
    return instance;
  }

  /// The URL that should be handed to the TV.
  String get playUrl => Uri(
    scheme: 'http',
    host: _localAddress,
    port: _server.port,
    pathSegments: ['cast', _token, _name],
  ).toString();

  String get localAddress => _localAddress;

  Future<CastServer> forDevice(String host) => _start(
    media: _media,
    page: _page,
    name: _name,
    host: host,
    userAgent: _browserUserAgent,
  );
  bool get isServing => _activeRequests > 0;
  String get diagnostics => appText('视频请求 {0} 次，异常 {1} 次，最近一次在第 {2} 秒', [
    _mediaRequests,
    _mediaErrors,
    _lastMediaRequest ?? '—',
  ]);

  Future<void> close() async {
    _client.close(force: true);
    try {
      await _server.close(force: true);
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
      if (_offline case final offline?) {
        final file = segments.length == 3 && segments[2] == _name
            ? offline.manifest
            : await offline.resolve(segments.skip(2).toList());
        if (file == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        } else {
          await _serveRange(
            request,
            await file.length(),
            file.openRead,
            contentType: contentTypeFor(file.uri.pathSegments.last),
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

  String _proxyUrl(Uri target) => Uri(
    scheme: 'http',
    host: _localAddress,
    port: _server.port,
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
  ) async {
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      if (bytes.length + chunk.length > 1024 * 1024) {
        throw FormatException(appText('播放列表过大'));
      }
      bytes.addAll(chunk);
    }
    final source = utf8.decode(bytes);
    final rewritten = _rewritePlaylist(source, target);
    final body = utf8.encode(rewritten);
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

  String _rewritePlaylist(String source, Uri base) {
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
            return 'URI="${_proxyUrl(resolved)}"';
          }),
        );
        continue;
      }
      output.writeln(_proxyUrl(base.resolve(trimmed)));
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
      HttpHeaders.acceptRangesHeader,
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
    if (out.headers.value(HttpHeaders.acceptRangesHeader) == null) {
      out.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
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
