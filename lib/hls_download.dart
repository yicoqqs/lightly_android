import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'android_storage.dart';
import 'browser_navigation.dart';
import 'dash_manifest.dart';
import 'download_rate.dart';
import 'video_http.dart';
import 'app_language.dart';

typedef _HlsRange = ({int start, int end});
typedef _HlsSegment = ({
  Uri uri,
  int durationUs,
  _HlsKey? key,
  BigInt? iv,
  _HlsRange? range,
  bool initialization,
});
typedef _HlsPeriod = ({List<_HlsSegment> segments, int durationUs});
typedef _HlsMedia = ({List<_HlsPeriod> periods, Uri? audio});

typedef HlsVariant = ({Uri url, Uri? audio, String label});

class HlsPlaylist {
  HlsPlaylist._(this._url, this._lines, List<HlsVariant> variants)
    : variants = List.unmodifiable(variants);

  final Uri _url;
  final List<String> _lines;
  final List<HlsVariant> variants;
}

class _HlsKey {
  _HlsKey(this.uri, this.iv);

  final Uri uri;
  final BigInt? iv;
}

typedef HlsTransferProgress = ({
  int completed,
  int total,
  int bytes,
  int bytesPerSecond,
  int? estimatedTotalBytes,
});

/// The downloader and player share the same committed segments and requests.
class HlsTransfer {
  HttpClient? _client;
  _HlsSegments? _segments;
  final _playlists = <String, String>{};
  HttpServer? _preview;
  Directory? _cleanup;
  Future<Directory>? _publishedParts;
  int? _publishedPackageBytes;
  bool _finished = false;
  bool _cancelled = false;

  bool get cancelled => _cancelled;
  int? get publishedPackageBytes => _publishedPackageBytes;
  bool get canPreview =>
      !_cancelled &&
      !_finished &&
      _playlists.containsKey('video.m3u8') &&
      _segments?.firstReady == true;

  void cancel() {
    _cancelled = true;
    _client?.close(force: true);
  }

  void _checkCancelled() {
    if (_cancelled) throw FormatException(appText('已取消视频下载'));
  }

  Future<Uri?> openPreview() async {
    if (!canPreview || _preview != null) return null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (!canPreview || _preview != null) {
      await server.close(force: true);
      return null;
    }
    _preview = server;
    final random = Random.secure();
    final token = base64UrlEncode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    server.listen((request) => unawaited(_serve(request, token)));
    return Uri.http('127.0.0.1:${server.port}', '/preview/$token/video.m3u8');
  }

  Future<void> _serve(HttpRequest request, String token) async {
    final response = request.response;
    try {
      final path = request.uri.pathSegments;
      if (path.length != 3 || path[0] != 'preview' || path[1] != token) {
        response.statusCode = HttpStatus.notFound;
      } else if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
      } else if (_cancelled) {
        response.statusCode = HttpStatus.gone;
      } else if (_playlists[path[2]] case final playlist?) {
        final bytes = utf8.encode(playlist);
        response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        response.contentLength = bytes.length;
        if (request.method == 'GET') response.add(bytes);
      } else {
        final index = _offlinePartName.hasMatch(path[2])
            ? int.tryParse(path[2])
            : null;
        final segments = _segments!;
        if (index == null ||
            index >= segments.parts.length ||
            path[2] != segments.parts[index].uri.pathSegments.last) {
          response.statusCode = HttpStatus.notFound;
        } else {
          File? file;
          try {
            file = await segments.load(index);
          } on Exception {
            response.statusCode = _cancelled
                ? HttpStatus.gone
                : HttpStatus.serviceUnavailable;
          }
          if (file != null) {
            if (_publishedParts case final publication?) {
              final directory = await publication;
              file = File('${directory.path}/${path[2]}');
            }
            await _serveSegment(request, file);
          }
        }
      }
    } on Exception {
      // The native player may close a request when it seeks or exits.
    } finally {
      try {
        await response.close();
      } on Exception {
        // The connection may already have been closed with the server.
      } on StateError {
        // A cancelled response may already be closed.
      }
    }
  }

  Future<void> closePreview() async {
    final server = _preview;
    if (server == null) return;
    await server.close(force: true);
    if (identical(_preview, server)) _preview = null;
    await _clearFinishedCache();
  }

  Future<void> _finish(Directory scratch, {required bool clean}) async {
    _finished = true;
    await _segments?.waitForWriters();
    if (clean) _cleanup = scratch;
    await _clearFinishedCache();
  }

  Future<void> _clearFinishedCache() async {
    final directory = _cleanup;
    if (_preview != null || directory == null) return;
    _cleanup = null;
    try {
      await clearHlsTransfer(directory);
    } on FileSystemException {
      // The final file has already been published.
    }
  }
}

Future<void> _serveSegment(HttpRequest request, File file) async {
  final response = request.response;
  final length = await file.length();
  var start = 0;
  var end = length - 1;
  response.headers.contentType = await hlsSegmentContentType(file);
  response.headers.set('accept-ranges', 'bytes');
  if (request.headers.value(HttpHeaders.rangeHeader) case final range?) {
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
    final first = int.tryParse(match?.group(1) ?? '');
    end = min(end, int.tryParse(match?.group(2) ?? '') ?? end);
    if (first == null || first > end) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      return;
    }
    start = first;
    response.statusCode = HttpStatus.partialContent;
    response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes $start-$end/$length',
    );
  }
  response.contentLength = end - start + 1;
  if (request.method == 'GET') {
    await response.addStream(file.openRead(start, end + 1));
  }
}

/// Identify extensionless HLS fragments for HTTP playback.
Future<ContentType> hlsSegmentContentType(File file) async {
  final input = await file.open();
  try {
    var header = await input.read(10);
    if (header.length == 10 &&
        String.fromCharCodes(header, 0, 3) == 'ID3' &&
        header.skip(6).every((byte) => byte < 0x80)) {
      final size = header.skip(6).fold(0, (size, byte) => (size << 7) | byte);
      final footer = header[3] == 4 && (header[5] & 0x10) != 0 ? 10 : 0;
      await input.setPosition(10 + size + footer);
      header = await input.read(10);
    }
    if (header.length >= 2 && header[0] == 0xff && (header[1] & 0xf6) == 0xf0) {
      return ContentType('audio', 'aac');
    }
    if (header.length >= 8 &&
        const {
          'ftyp',
          'styp',
          'moof',
          'moov',
          'mdat',
          'sidx',
          'emsg',
          'prft',
          'free',
        }.contains(String.fromCharCodes(header, 4, 8))) {
      return ContentType('video', 'mp4');
    }
    return ContentType('video', 'mp2t');
  } finally {
    await input.close();
  }
}

bool isHlsVideo(Uri source, {String? filename, String? mimeType}) {
  return source.path.toLowerCase().endsWith('.m3u8') ||
      filename?.trim().toLowerCase().endsWith('.m3u8') == true ||
      const {
        'application/vnd.apple.mpegurl',
        'application/x-mpegurl',
        'application/mpegurl',
        'audio/mpegurl',
        'audio/x-mpegurl',
      }.contains(mimeType?.split(';').first.trim().toLowerCase());
}

Directory hlsTransferDirectory(File manifest, String taskId) {
  if (!RegExp(r'^(?:http|hls|dash)-[a-z0-9-]{1,80}$').hasMatch(taskId)) {
    throw FormatException(appText('视频下载记录无效'));
  }
  return Directory('${manifest.parent.path}/.lightly-hls-$taskId');
}

Future<void> clearHlsTransfer(Directory directory) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) ==
      FileSystemEntityType.directory) {
    await directory.delete(recursive: true);
  }
}

Directory reserveHlsPackageFolder(File manifest, String? suggestedName) =>
    Directory(_availablePath(_hlsOutputBase(manifest, suggestedName), ''))
      ..createSync();

String _hlsOutputBase(File manifest, String? suggestedName) {
  final name = (suggestedName ?? manifest.uri.pathSegments.last)
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
      .trim();
  final stem = name
      .replaceFirst(RegExp(r'\.(?:m3u8|mpd)$', caseSensitive: false), '')
      .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  return '${manifest.parent.path}/${stem.isEmpty ? '网页视频' : stem}';
}

Directory _hlsPackageParts(Directory folder) =>
    Directory('${folder.path}/$_partsFolder');

File _hlsPackageManifest(Directory folder) => File(
  '${folder.path}/${folder.uri.pathSegments.where((name) => name.isNotEmpty).last}.m3u8',
);

File _pendingHlsManifest(Directory folder) =>
    File('${folder.path}/.lightly-playlist.m3u8');

Future<void> _removeEmptyDirectory(Directory directory) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) ==
          FileSystemEntityType.directory &&
      await directory.list(followLinks: false).isEmpty) {
    await directory.delete();
  }
}

Future<void> discardHlsPackageDraft(
  Directory folder, {
  required bool deletePublished,
}) async {
  if (await FileSystemEntity.type(folder.path, followLinks: false) !=
      FileSystemEntityType.directory)
    return;
  final manifest = _hlsPackageManifest(folder);
  final published = await OfflineHlsVideo.open(manifest);
  if (published != null) {
    if (deletePublished) {
      await _removeHlsCheckpoints(published.parts);
      await published.delete();
    }
    return;
  }
  final parts = _hlsPackageParts(folder);
  await _clearHlsPackageParts(parts);
  final pending = _pendingHlsManifest(folder);
  if (await pending.exists()) await pending.delete();
  await _removeEmptyDirectory(parts);
  await _removeEmptyDirectory(folder);
}

const _maxParallelSegments = 6;
const _maxParallelPublishCopies = 4;

Future<HlsPlaylist> inspectHlsPlaylist(
  Uri source, {
  required Future<bool> Function() canDownload,
  String? referer,
  String? userAgent,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
  if (userAgent != null && userAgent.isNotEmpty) client.userAgent = userAgent;
  try {
    return await _readHlsPlaylist(
      client,
      source,
      canDownload,
      referer,
    ).timeout(const Duration(seconds: 8));
  } finally {
    client.close(force: true);
  }
}

Future<File> downloadHlsVideo({
  required Uri source,
  required File manifest,
  String? suggestedName,
  required Future<bool> Function() canDownload,
  bool dash = false,
  String? referer,
  String? userAgent,
  String? taskId,
  Directory? packageFolder,
  int connections = _maxParallelSegments,
  HlsTransfer? transfer,
  HlsPlaylist? initialPlaylist,
  Uri? audioSource,
  void Function(HlsTransferProgress)? onProgress,
  void Function()? onFinalize,
  void Function(double)? onMp4Progress,
  void Function(int completed, int total)? onCopyProgress,
}) async {
  final job = transfer ?? HlsTransfer();
  job._checkCancelled();
  final scratch = packageFolder != null
      ? _hlsPackageParts(packageFolder)
      : taskId == null
      ? await manifest.parent.createTemp('.lightly-hls-')
      : hlsTransferDirectory(manifest, taskId);
  HttpClient? client;
  final invalidCachedParts = <String>{};
  var finished = false;
  try {
    job._checkCancelled();
    final base = _hlsOutputBase(manifest, suggestedName);

    if (packageFolder != null) {
      final type = await FileSystemEntity.type(
        packageFolder.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.notFound) {
        throw FormatException(appText('视频分片缓存目录不可用'));
      }
      final output = _hlsPackageManifest(packageFolder);
      if (await FileSystemEntity.type(output.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        final published = await OfflineHlsVideo.open(output);
        if (published == null) {
          throw FormatException(appText('播放清单或视频分片已移动、删除或修改'));
        }
        // Recover when the playlist was committed before task history was saved.
        job._publishedPackageBytes = await published.size();
        await _removeHlsCheckpoints(scratch);
        return output;
      }
    }

    if (!dash && taskId != null) {
      final saved = await _readHlsPublication(scratch);
      if (saved != null) {
        final parts = <File>[];
        for (final entry in saved.sizes.entries) {
          job._checkCancelled();
          final part = File('${scratch.path}/${entry.key}');
          if (await _cachedSegmentSize(part) != entry.value) {
            invalidCachedParts.add(entry.key);
          }
          parts.add(part);
        }
        job._checkCancelled();
        if (invalidCachedParts.isEmpty) {
          job._playlists.addAll(saved.playlists);
          onFinalize?.call();
          final result = await _publishHlsPackage(
            job,
            scratch,
            base,
            parts,
            packageFolder: packageFolder,
            mediaBytes: saved.sizes.values.fold(
              0,
              (total, size) => total + size,
            ),
            onCopyProgress: onCopyProgress,
          );
          finished = true;
          return result;
        }
      }
    }
    job._checkCancelled();

    client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    if (userAgent != null && userAgent.isNotEmpty) client.userAgent = userAgent;
    job._client = client;
    final List<_HlsPeriod> periods;
    final List<_HlsPeriod>? audio;
    if (dash) {
      final (:url, :response) = await _fetch(
        client,
        source,
        canDownload,
        referer,
      );
      final tracks = readDashManifest(await _manifestText(response), url);
      periods = _dashPeriods(tracks.video);
      audio = tracks.audio == null ? null : _dashPeriods(tracks.audio!);
    } else {
      final video = await _readHls(
        client,
        source,
        canDownload,
        referer: referer,
        initialPlaylist: initialPlaylist,
      );
      periods = video.periods;
      final audioUrl = audioSource ?? video.audio;
      audio = audioUrl == null
          ? null
          : (await _readHls(
              client,
              audioUrl,
              canDownload,
              referer: referer,
            )).periods;
    }
    final videoSegments = periods.expand((period) => period.segments).toList();
    final audioSegments =
        audio?.expand((period) => period.segments).toList() ??
        const <_HlsSegment>[];
    final sources = [...videoSegments, ...audioSegments];
    final fragmentedMp4 = videoSegments.any(
      (segment) => segment.initialization,
    );
    final fragmentedAudio = audioSegments.any(
      (segment) => segment.initialization,
    );
    final audioStart = audio == null ? null : videoSegments.length;
    final keys = <_HlsKey, SecretKey>{};
    final keyHashes = <_HlsKey, String>{};
    for (final key in sources.map((segment) => segment.key).nonNulls.toSet()) {
      final bytes = await _readHlsKey(
        client,
        key.uri,
        canDownload,
        referer,
        job,
      );
      keys[key] = SecretKey(bytes);
      keyHashes[key] = base64UrlEncode((await Sha256().hash(bytes)).bytes);
    }
    final checkpoint = await Sha256().hash(
      utf8.encode(
        jsonEncode([
          if (!dash) 'numeric-segments',
          if (audioStart != null) ['audio', audioStart],
          for (final period in [...periods, ...?audio])
            [
              period.durationUs,
              for (final segment in period.segments)
                [
                  segment.uri.toString(),
                  segment.durationUs,
                  if (segment.key != null) ...[
                    keyHashes[segment.key],
                    segment.iv.toString(),
                  ],
                  if (segment.range case final range?) [range.start, range.end],
                  if (segment.initialization) 'map',
                ],
            ],
        ]),
      ),
    );
    job._checkCancelled();
    final hasCache = await _prepareCache(
      scratch,
      base64UrlEncode(checkpoint.bytes),
      inPlace: packageFolder != null,
    );
    final segments = _HlsSegments(
      job: job,
      client: client,
      sources: sources,
      keys: keys,
      directory: scratch,
      parallelism: connections.clamp(1, _maxParallelSegments),
      audioStart: audioStart,
      dash: dash,
      canDownload: canDownload,
      referer: referer,
      onProgress: onProgress,
    );
    if (hasCache) await segments.restore(exclude: invalidCachedParts);
    if (!dash) {
      final videoPlaylist = _localPlaylist(
        periods,
        segments.parts.sublist(0, audioStart),
        fragmentedMp4,
      );
      if (audio == null) {
        job._playlists['video.m3u8'] = videoPlaylist;
      } else {
        job._playlists.addAll({
          'video.m3u8':
              '#EXTM3U\n'
              '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",'
              'DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=10000000,AUDIO="audio"\n'
              'picture.m3u8\n',
          'picture.m3u8': videoPlaylist,
          'audio.m3u8': _localPlaylist(
            audio,
            segments.parts.sublist(audioStart!),
            fragmentedAudio,
          ),
        });
      }
    }
    job._segments = segments;
    final parts = await segments.download();
    job._checkCancelled();
    if (!dash && taskId != null) {
      await _hlsPublicationFile(scratch).writeAsString(
        jsonEncode({
          'playlists': job._playlists,
          'parts': {
            for (final (index, part) in parts.indexed)
              part.uri.pathSegments.last: segments._sizes[index]!,
          },
        }),
        flush: true,
      );
      job._checkCancelled();
    }
    onFinalize?.call();
    final File result;
    if (!dash) {
      result = await _publishHlsPackage(
        job,
        scratch,
        base,
        parts,
        packageFolder: packageFolder,
        mediaBytes: segments._bytes,
        onCopyProgress: onCopyProgress,
      );
    } else {
      final videoFile = await _assembleDashTrack(
        scratch,
        'picture.mp4',
        parts.sublist(0, audioStart),
      );
      final audioFile = audioStart == null
          ? null
          : await _assembleDashTrack(
              scratch,
              'audio.mp4',
              parts.sublist(audioStart),
            );
      job._checkCancelled();
      final output = await _remuxWithFfmpeg(
        scratch,
        video: videoFile,
        audio: audioFile,
        onProgress: onMp4Progress,
      );
      if (output == null) throw FormatException(appText('无法合并 DASH 视频为 MP4'));
      job._checkCancelled();
      result = output.renameSync(_availablePath(base, '.mp4'));
      onMp4Progress?.call(1);
    }
    finished = true;
    return result;
  } finally {
    client?.close(force: true);
    job._client = null;
    await job._finish(
      scratch,
      clean: packageFolder == null && (taskId == null || finished),
    );
  }
}

const _partsFolder = 'segments';
const _offlineMarker = '#LIGHTLY-OFFLINE-HLS';
final _offlinePartName = RegExp(r'^\d+$');
const _trackPlaylists = {'picture.m3u8', 'audio.m3u8'};

final _offlineTags = RegExp(
  r'^#(?:EXTM3U|LIGHTLY-OFFLINE-HLS|EXT-X-ENDLIST|EXT-X-DISCONTINUITY|EXT-X-VERSION:\d+|EXT-X-TARGETDURATION:\d+|EXT-X-PLAYLIST-TYPE:VOD|EXTINF:\d+(?:\.\d+)?,|EXT-X-STREAM-INF:BANDWIDTH=10000000,AUDIO="audio")$',
);
final _offlineUriTag = RegExp(
  r'^#(?:EXT-X-MAP:|EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",DEFAULT=YES,AUTOSELECT=YES,)URI="([^"]+)"$',
);

String? _offlineReference(String line) {
  if (line.isEmpty || _offlineTags.hasMatch(line)) return null;
  if (!line.startsWith('#')) return line;
  return _offlineUriTag.firstMatch(line)?.group(1) ??
      (throw FormatException(appText('播放清单或视频分片已移动、删除或修改')));
}

File _hlsPublicationFile(Directory scratch) =>
    File('${scratch.path}/ready-to-save.json');

Future<bool> hasCachedHlsPublication(
  File manifest,
  String taskId, {
  Directory? packageFolder,
}) async {
  if (packageFolder != null &&
      await OfflineHlsVideo.open(_hlsPackageManifest(packageFolder)) != null) {
    return true;
  }
  final file = _hlsPublicationFile(
    packageFolder == null
        ? hlsTransferDirectory(manifest, taskId)
        : _hlsPackageParts(packageFolder),
  );
  return await FileSystemEntity.type(file.path, followLinks: false) ==
      FileSystemEntityType.file;
}

Future<({Map<String, String> playlists, Map<String, int> sizes})?>
_readHlsPublication(Directory scratch) async {
  final index = _hlsPublicationFile(scratch);
  if (await FileSystemEntity.type(index.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  final Object? record;
  try {
    record = jsonDecode(await index.readAsString());
  } on FormatException {
    return null;
  }
  if (record case {
    'playlists': final Map<String, dynamic> manifests,
    'parts': final Map<String, dynamic> files,
  } when manifests['video.m3u8'] is String && files.isNotEmpty) {
    final playlists = <String, String>{};
    for (final entry in manifests.entries) {
      if ((entry.key != 'video.m3u8' && !_trackPlaylists.contains(entry.key)) ||
          entry.value is! String) {
        return null;
      }
      playlists[entry.key] = entry.value as String;
    }
    final references = <String>{};
    try {
      for (final entry in playlists.entries) {
        if (!entry.value.startsWith('#EXTM3U\n')) return null;
        for (final line in const LineSplitter().convert(entry.value)) {
          final reference = _offlineReference(line);
          if (reference == null) continue;
          if (files.containsKey(reference)) {
            references.add(reference);
          } else if (entry.key != 'video.m3u8' ||
              !_trackPlaylists.contains(reference) ||
              !playlists.containsKey(reference)) {
            return null;
          }
        }
      }
    } on FormatException {
      return null;
    }
    if (references.length != files.length ||
        playlists.containsKey('picture.m3u8') !=
            playlists.containsKey('audio.m3u8')) {
      return null;
    }
    final sizes = <String, int>{};
    for (final entry in files.entries) {
      final size = entry.value;
      if (!_offlinePartName.hasMatch(entry.key) || size is! int || size <= 0) {
        return null;
      }
      sizes[entry.key] = size;
    }
    return (playlists: playlists, sizes: sizes);
  }
  return null;
}

Future<int> _cachedSegmentSize(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return 0;
  }
  return file.length();
}

String _availablePath(String base, String extension) {
  var path = '$base$extension';
  for (
    var suffix = 1;
    FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound;
    suffix++
  ) {
    path = '$base ($suffix)$extension';
  }
  return path;
}

Future<File> _publishHlsPackage(
  HlsTransfer job,
  Directory scratch,
  String base,
  List<File> segments, {
  required Directory? packageFolder,
  required int mediaBytes,
  void Function(int completed, int total)? onCopyProgress,
}) async {
  // Reserve the name before yielding to another download finishing in this isolate.
  final folder =
      packageFolder ?? (Directory(_availablePath(base, ''))..createSync());
  final parts = _hlsPackageParts(folder);
  final manifest = _hlsPackageManifest(folder);
  if (packageFolder != null) {
    // Segments are already in their final folder. Commit only the playlist.
    final pending = _pendingHlsManifest(folder);
    try {
      final written = await _writeHlsPlaylists(job._playlists, parts, pending);
      if (await FileSystemEntity.type(manifest.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FormatException(appText('播放清单或视频分片已移动、删除或修改'));
      }
      job._checkCancelled();
      await pending.rename(manifest.path);
      await _removeHlsCheckpoints(parts);
      job._publishedPackageBytes = mediaBytes + written.bytes;
      return manifest;
    } finally {
      await _removeHlsMetadata(pending);
    }
  }

  final copied = <File>[];
  var createdParts = false;
  try {
    final written = await _writeHlsPlaylists(job._playlists, scratch, manifest);
    job._checkCancelled();
    final publication = scratch.rename(parts.path);
    job._publishedParts = publication.then(
      (directory) => directory,
      onError: (Object _) => scratch,
    );
    try {
      await publication;
    } on FileSystemException {
      // Android shared storage can reject moving a nonempty cache directory.
      // Preserve the cache for retries and any active progressive player.
      if (!await scratch.exists() ||
          await FileSystemEntity.type(parts.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        rethrow;
      }
      await parts.create();
      createdParts = true;
      final inputs = [...segments, ...written.tracks];
      final clock = Stopwatch()..start();
      var next = 0;
      var completed = 0;
      var failed = false;

      Future<void> copyParts() async {
        try {
          while (!failed && next < inputs.length) {
            job._checkCancelled();
            final input = inputs[next++];
            final output = File('${parts.path}/${input.uri.pathSegments.last}');
            copied.add(output);
            await input.copy(output.path);
            completed++;
            if (clock.elapsedMilliseconds >= 300 ||
                completed == inputs.length) {
              onCopyProgress?.call(completed, inputs.length);
              clock.reset();
            }
          }
        } catch (_) {
          failed = true;
          rethrow;
        }
      }

      onCopyProgress?.call(0, inputs.length);
      // Wait for all in-flight copies before cleaning up a failed publication.
      await Future.wait(
        List.generate(
          min(_maxParallelPublishCopies, inputs.length),
          (_) => copyParts(),
        ),
      );
      job._checkCancelled();
    }

    if (!createdParts) await _removeHlsCheckpoints(parts);
    job._publishedPackageBytes = mediaBytes + written.bytes;
    return manifest;
  } catch (_) {
    for (final file in [manifest, ...copied]) {
      try {
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // Keep the original failure and the reusable cache.
      }
    }
    for (final directory in [if (createdParts) parts, folder]) {
      try {
        await directory.delete();
      } on FileSystemException {
        // Leave any files the user may have added to the folder.
      }
    }
    rethrow;
  }
}

Future<({int bytes, List<File> tracks})> _writeHlsPlaylists(
  Map<String, String> playlists,
  Directory parts,
  File manifest,
) async {
  var size = 0;
  Future<void> write(File file, String text) async {
    final bytes = utf8.encode(text);
    await file.writeAsBytes(bytes, flush: true);
    size += bytes.length;
  }

  final tracks = <File>[];
  for (final name in _trackPlaylists) {
    if (playlists[name] case final text?) {
      final file = File('${parts.path}/$name');
      await write(file, text);
      tracks.add(file);
    }
  }
  final playlist = playlists['video.m3u8']!
      .replaceFirst('#EXTM3U\n', '#EXTM3U\n$_offlineMarker\n')
      .replaceAllMapped(
        RegExp(
          r'(^|URI=")(\d+|picture\.m3u8|audio\.m3u8)(?=$|")',
          multiLine: true,
        ),
        (match) => '${match[1]}$_partsFolder/${match[2]}',
      );
  await write(manifest, playlist);
  return (bytes: size, tracks: tracks);
}

Future<void> _removeHlsMetadata(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // A published package can play without these temporary files.
  }
}

Future<void> _removeHlsCheckpoints(Directory parts) async {
  await _removeHlsMetadata(File('${parts.path}/playlist-id'));
  await _removeHlsMetadata(_hlsPublicationFile(parts));
}

/// A playlist and the pieces written by this app to its companion directory.
class OfflineHlsVideo {
  OfflineHlsVideo._(this.manifest, this.parts);

  final File manifest;
  final Directory parts;

  String get mp4OutputBase =>
      File.fromUri(manifest.absolute.uri.normalizePath()).parent.path;

  static Future<OfflineHlsVideo?> open(File manifest) async {
    if (!manifest.path.toLowerCase().endsWith('.m3u8') ||
        await FileSystemEntity.type(manifest.path, followLinks: false) !=
            FileSystemEntityType.file) {
      return null;
    }
    final parts = _hlsPackageParts(manifest.parent);
    if (await FileSystemEntity.type(parts.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    return await _hasOfflineHeader(manifest)
        ? OfflineHlsVideo._(manifest, parts)
        : null;
  }

  static Future<List<File>> publishedPlaylists(Directory folder) async {
    try {
      if (await FileSystemEntity.type(
            _hlsPackageParts(folder).path,
            followLinks: false,
          ) !=
          FileSystemEntityType.directory) {
        return const [];
      }
      final playlists = <File>[];
      await for (final entry in folder.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last.toLowerCase();
        if (name.startsWith('.') || !name.endsWith('.m3u8')) continue;
        if (await _hasOfflineHeader(
          entry,
        ).onError<FileSystemException>((_, _) => false)) {
          playlists.add(entry);
        }
      }
      return playlists;
    } on FileSystemException {
      return const [];
    }
  }

  static Future<bool> _hasOfflineHeader(File manifest) async {
    final header = await manifest
        .openRead(0, 32)
        .fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
    return utf8
        .decode(header, allowMalformed: true)
        .startsWith('#EXTM3U\n$_offlineMarker\n');
  }

  static bool _isPart(String name) =>
      _offlinePartName.hasMatch(name) || _trackPlaylists.contains(name);

  Future<File?> resolve(List<String> path) async {
    if (path.length != 2 || path[0] != _partsFolder || !_isPart(path[1])) {
      return null;
    }
    final file = File('${parts.path}/${path[1]}');
    return await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file
        ? file
        : null;
  }

  Future<List<File>> files() async {
    return [
      manifest,
      ...await parts
          .list(followLinks: false)
          .where(
            (entry) => entry is File && _isPart(entry.uri.pathSegments.last),
          )
          .cast<File>()
          .toList(),
    ];
  }

  Future<int> size() async {
    var bytes = 0;
    for (final file in await files()) {
      bytes += await file.length();
    }
    return bytes;
  }

  Future<void> delete() async {
    final entries = await files();
    for (final file in entries.skip(1)) {
      await file.delete();
    }
    if (await parts.list().isEmpty) await parts.delete();
    await manifest.delete();
    final folder = manifest.parent;
    if (await folder.list().isEmpty) await folder.delete();
  }

  Future<int> _validatePlaylist(File playlist, {bool main = false}) async {
    // The muxer is given only app-generated local playlists and relative files.
    var durationUs = 0;
    await for (final line
        in playlist
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final reference = _offlineReference(line);
      if (line.startsWith('#EXTINF:')) {
        final seconds = double.tryParse(line.substring(8, line.length - 1));
        if (seconds != null && seconds.isFinite && seconds <= 86400) {
          durationUs += (seconds * Duration.microsecondsPerSecond).round();
        }
      }
      if (reference == null) continue;
      final path = reference.split('/');
      if ((!main &&
              (path.length != 1 || !_offlinePartName.hasMatch(path.single))) ||
          await resolve(main ? path : [_partsFolder, ...path]) == null) {
        throw FormatException(appText('播放清单或视频分片已移动、删除或修改'));
      }
    }
    return durationUs;
  }
}

Future<File> mergeDownloadedVideoToMp4(
  File source, {
  void Function(double)? onProgress,
}) async {
  final offline = await OfflineHlsVideo.open(source);
  if (offline == null && !source.path.toLowerCase().endsWith('.ts')) {
    throw FormatException(appText('找不到可合并的 M3U8 分片或 TS 文件'));
  }
  if (!await source.exists()) throw FormatException(appText('找不到原视频文件'));
  final audio = await offline?.resolve([_partsFolder, 'audio.m3u8']);
  final picture = await offline?.resolve([_partsFolder, 'picture.m3u8']);
  int? durationUs;
  if (offline != null) {
    durationUs = await offline._validatePlaylist(source, main: true);
    if ((audio == null) != (picture == null)) {
      throw FormatException(appText('找不到视频或独立音轨分片'));
    }
    if (picture != null && audio != null) {
      durationUs = max(
        await offline._validatePlaylist(picture),
        await offline._validatePlaylist(audio),
      );
    }
  }
  final base =
      offline?.mp4OutputBase ??
      source.path.replaceFirst(RegExp(r'\.ts$', caseSensitive: false), '');
  final scratch = await File(base).parent.createTemp('.lightly-mp4-');
  try {
    final output = await _remuxWithFfmpeg(
      scratch,
      video: (picture ?? source).absolute.path,
      audio: audio?.absolute.path,
      offlineHls: offline != null,
      durationUs: durationUs,
      onProgress: onProgress,
    );
    if (output == null) {
      throw FormatException(appText('无法合并为 MP4，请检查视频格式和剩余空间'));
    }
    final saved = output.renameSync(_availablePath(base, '.mp4'));
    onProgress?.call(1);
    return saved;
  } finally {
    await scratch.delete(recursive: true);
  }
}

List<_HlsPeriod> _dashPeriods(List<DashSegment> segments) => [
  (
    durationUs: 0,
    segments: [
      for (final segment in segments)
        (
          uri: segment.uri,
          range: segment.range,
          initialization: segment.initialization,
          durationUs: 0,
          key: null,
          iv: null,
        ),
    ],
  ),
];

Future<String> _assembleDashTrack(
  Directory scratch,
  String name,
  List<File> parts,
) async {
  if (parts.length == 1) return parts.single.uri.pathSegments.last;
  await _combine(parts, File('${scratch.path}/$name'));
  return name;
}

String _localPlaylist(
  List<_HlsPeriod> periods,
  List<File> parts,
  bool fragmentedMp4,
) {
  var maxDuration = 1;
  for (final period in periods) {
    for (final segment in period.segments) {
      final seconds = (segment.durationUs / Duration.microsecondsPerSecond)
          .ceil();
      if (seconds > maxDuration) maxDuration = seconds;
    }
  }
  final lines = [
    '#EXTM3U',
    '#EXT-X-VERSION:${fragmentedMp4 ? 7 : 3}',
    '#EXT-X-TARGETDURATION:$maxDuration',
    '#EXT-X-PLAYLIST-TYPE:VOD',
  ];
  var index = 0;
  for (final period in periods) {
    if (index > 0) lines.add('#EXT-X-DISCONTINUITY');
    for (final segment in period.segments) {
      final name = parts[index++].uri.pathSegments.last;
      if (segment.initialization) {
        lines.add('#EXT-X-MAP:URI="$name"');
        continue;
      }
      final duration = segment.durationUs / Duration.microsecondsPerSecond;
      lines.add('#EXTINF:${duration.toStringAsFixed(6)},');
      lines.add(name);
    }
  }
  lines.add('#EXT-X-ENDLIST');
  return '${lines.join('\n')}\n';
}

Future<File?> _remuxWithFfmpeg(
  Directory scratch, {
  required String video,
  String? audio,
  bool offlineHls = false,
  int? durationUs,
  void Function(double)? onProgress,
}) async {
  if (!Platform.isAndroid) return null;
  final program = File(
    '${AndroidStorage.nativeLibraries}/liblightly_ffmpeg.so',
  );
  if (!await program.exists()) return null;
  final output = File('${scratch.path}/ffmpeg.mp4');
  final progressFile = onProgress == null
      ? null
      : File('${scratch.path}/progress.txt');
  if (progressFile != null) await _removeHlsMetadata(progressFile);
  var totalDurationUs = durationUs ?? 0;
  final checkInputDuration = onProgress != null && totalDurationUs <= 0;
  try {
    final process = await Process.start(program.path, [
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      checkInputDuration ? 'info' : 'error',
      if (progressFile != null) ...['-nostats', '-progress', 'progress.txt'],
      '-y',
      '-protocol_whitelist',
      'file',
      if (offlineHls) ..._numericHlsInputOptions,
      '-i',
      video,
      if (audio != null) ...[
        '-protocol_whitelist',
        'file',
        if (offlineHls) ..._numericHlsInputOptions,
        '-i',
        audio,
      ],
      '-map',
      '0:v:0',
      '-map',
      audio == null ? '0:a:0?' : '1:a:0',
      '-c',
      'copy',
      '-movflags',
      '+faststart',
      'ffmpeg.mp4',
    ], workingDirectory: scratch.path);
    final stdout = process.stdout.drain<void>();
    final stderr = checkInputDuration
        ? process.stderr
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .forEach((line) {
                if (totalDurationUs <= 0) {
                  totalDurationUs = _ffmpegInputDurationUs(line) ?? 0;
                }
              })
        : process.stderr.drain<void>();
    var reported = 0.0;
    Future<void>? sample;
    final timer = progressFile == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 500), (_) {
            if (sample != null || totalDurationUs <= 0) return;
            sample = _ffmpegOutputPositionUs(progressFile)
                .then((position) {
                  if (position == null) return;
                  final progress = (position / totalDurationUs).clamp(
                    0.0,
                    0.9999,
                  );
                  if (progress > reported) {
                    reported = progress;
                    onProgress!(progress);
                  }
                })
                .whenComplete(() => sample = null);
          });
    final int exitCode;
    try {
      (exitCode, _, _) = await (process.exitCode, stdout, stderr).wait;
    } finally {
      timer?.cancel();
      await sample;
    }
    if (exitCode == 0 && await output.exists() && await output.length() > 0) {
      return output;
    }
  } on ProcessException {
    // Keep Android's system muxer available when the executable cannot start.
  } finally {
    if (progressFile != null) await _removeHlsMetadata(progressFile);
  }
  if (await output.exists()) await output.delete();
  return null;
}

// These options are only applied to verified app-generated offline playlists.
const _numericHlsInputOptions = ['-allowed_extensions', 'ALL', '-extension_picky', '0'];

final _ffmpegDuration = RegExp(
  r'^\s*Duration:\s*(\d+):(\d{2}):(\d{2}(?:\.\d+)?),',
);

int? _ffmpegInputDurationUs(String line) {
  final match = _ffmpegDuration.firstMatch(line);
  if (match == null) return null;
  return Duration(
        hours: int.parse(match[1]!),
        minutes: int.parse(match[2]!),
      ).inMicroseconds +
      (double.parse(match[3]!) * Duration.microsecondsPerSecond).round();
}

final _ffmpegPosition = RegExp(r'(?:^|\n)out_time_us=(\d+)\r?\n');

Future<int?> _ffmpegOutputPositionUs(File progress) async {
  try {
    final handle = await progress.open();
    try {
      final length = await handle.length();
      final from = max(0, length - 4096);
      await handle.setPosition(from);
      final tail = ascii.decode(
        await handle.read(length - from),
        allowInvalid: true,
      );
      final match = _ffmpegPosition.allMatches(tail).lastOrNull;
      return match == null ? null : int.tryParse(match[1]!);
    } finally {
      await handle.close();
    }
  } on FileSystemException {
    // FFmpeg may not have created its progress file yet.
    return null;
  }
}

Future<void> _clearHlsPackageParts(Directory directory) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) !=
      FileSystemEntityType.directory)
    return;
  await for (final entry in directory.list(followLinks: false)) {
    if (entry is! File) continue;
    final name = entry.uri.pathSegments.last;
    if (name == 'playlist-id' ||
        name == 'ready-to-save.json' ||
        _trackPlaylists.contains(name) ||
        _offlinePartName.hasMatch(name.replaceFirst(RegExp(r'\.part$'), ''))) {
      await entry.delete();
    }
  }
}

Future<bool> _prepareCache(
  Directory directory,
  String plan, {
  required bool inPlace,
}) async {
  final type = await FileSystemEntity.type(directory.path, followLinks: false);
  if (type != FileSystemEntityType.notFound &&
      type != FileSystemEntityType.directory) {
    throw FormatException(appText('视频分片缓存目录不可用'));
  }
  final checkpoint = File('${directory.path}/playlist-id');
  if (await checkpoint.exists() && await checkpoint.readAsString() == plan) {
    return true;
  }
  if (type == FileSystemEntityType.directory) {
    if (inPlace) {
      await _clearHlsPackageParts(directory);
    } else {
      await clearHlsTransfer(directory);
    }
  }
  await directory.create(recursive: true);
  await checkpoint.writeAsString(plan, flush: true);
  return false;
}

Future<void> _combine(Iterable<File> parts, File output) async {
  final sink = output.openWrite();
  try {
    for (final file in parts) {
      await sink.addStream(file.openRead());
    }
  } finally {
    await sink.close();
  }
}

class _HlsSegments {
  _HlsSegments({
    required this.job,
    required this.client,
    required this.sources,
    required this.keys,
    required this.directory,
    required this.parallelism,
    required this.audioStart,
    required bool dash,
    required this.canDownload,
    required this.referer,
    required this.onProgress,
  }) : parts = [
         for (var index = 0; index < sources.length; index++)
           File('${directory.path}/${dash ? 'segment-$index.mp4' : index}'),
       ];

  final HlsTransfer job;
  final HttpClient client;
  final List<_HlsSegment> sources;
  final Map<_HlsKey, SecretKey> keys;
  final Directory directory;
  final int parallelism;
  final int? audioStart;
  final List<File> parts;
  final Future<bool> Function() canDownload;
  final String? referer;
  final void Function(HlsTransferProgress)? onProgress;
  final _sizes = <int, int>{};
  final _pending = <int, Future<File>>{};
  final _queued = Queue<({int index, Completer<File> result})>();
  final _received = <int, int>{};
  final _clock = Stopwatch();
  final _downloadRate = DownloadRate();
  int _bytes = 0;
  int _networkBytes = 0;
  int _lastReportAt = 0;
  int _lastSpeedAt = 0;
  int _bytesPerSecond = 0;
  int _active = 0;

  bool _trackReady(int start) =>
      _sizes.containsKey(start) &&
      (!sources[start].initialization || _sizes.containsKey(start + 1));

  bool get firstReady =>
      _trackReady(0) && (audioStart == null || _trackReady(audioStart!));

  Future<void> restore({required Set<String> exclude}) async {
    // Look up expected paths directly, even if shared storage's listing is incomplete.
    for (final (index, file) in parts.indexed) {
      job._checkCancelled();
      if (exclude.contains(file.uri.pathSegments.last)) continue;
      final length = await _cachedSegmentSize(file);
      if (length == 0) continue;
      _sizes[index] = length;
      _bytes += length;
    }
  }

  Future<List<File>> download() async {
    _downloadRate.sample(0, Duration.zero);
    _clock.start();
    _report(force: true);
    final audio = audioStart;
    final order = audio == null
        ? List<int>.generate(parts.length, (index) => index)
        : [
            for (var i = 0; i < max(audio, parts.length - audio); i++) ...[
              if (i < audio) i,
              if (audio + i < parts.length) audio + i,
            ],
          ];
    var next = 0;
    var failed = false;
    Future<void> worker() async {
      try {
        while (!failed && next < order.length) {
          await load(order[next++], prioritize: false);
        }
      } catch (_) {
        failed = true;
        rethrow;
      }
    }

    // Report idle time too, so a stalled request does not freeze the last rate.
    final ticker = Timer.periodic(const Duration(seconds: 1), (_) => _report());
    try {
      await Future.wait(
        List.generate(min(parallelism, parts.length), (_) => worker()),
        eagerError: true,
      );
      _report(force: true);
      return parts;
    } finally {
      ticker.cancel();
    }
  }

  Future<File> load(int index, {bool prioritize = true}) async {
    job._checkCancelled();
    if (_sizes.containsKey(index)) return parts[index];
    if (job._finished) throw HttpException(appText('视频分片未下载'));
    if (_pending[index] case final pending?) return pending;
    final result = Completer<File>();
    _pending[index] = result.future;
    final request = (index: index, result: result);
    if (prioritize) {
      _queued.addFirst(request);
    } else {
      _queued.addLast(request);
    }
    _startQueued();
    return result.future;
  }

  void _startQueued() {
    while (_queued.isNotEmpty && _active < parallelism) {
      final (:index, :result) = _queued.removeFirst();
      if (job.cancelled || job._finished) {
        _pending.remove(index);
        result.completeError(HttpException(appText('视频分片未下载')));
      } else {
        _active++;
        unawaited(_runRequest(index, result));
      }
    }
  }

  Future<void> _runRequest(int index, Completer<File> result) async {
    try {
      result.complete(await _load(index));
    } catch (error, stack) {
      result.completeError(error, stack);
    } finally {
      _pending.remove(index);
      _active--;
      _startQueued();
    }
  }

  Future<File> _load(int index) async {
    try {
      final segment = sources[index];
      final length = await _saveSegment(
        client,
        segment.uri,
        parts[index],
        canDownload,
        referer,
        job,
        (received, chunkBytes) {
          _received[index] = received;
          _networkBytes += chunkBytes;
          _report();
        },
        key: keys[segment.key],
        iv: segment.iv,
        range: segment.range,
      );
      _received.remove(index);
      final previewWasReady = firstReady;
      _sizes[index] = length;
      _bytes += length;
      _report(force: index == 0 || (!previewWasReady && firstReady));
      return parts[index];
    } finally {
      _received.remove(index);
    }
  }

  Future<void> waitForWriters() async {
    await Future.wait([
      for (final writer in _pending.values.toList())
        writer.then<void>((_) {}, onError: (Object _) {}),
    ]);
  }

  void _report({bool force = false}) {
    if (job.cancelled) return;
    final elapsed = _clock.elapsedMilliseconds;
    final updateSpeed = elapsed - _lastSpeedAt >= 1000;
    if (!force && !updateSpeed && elapsed - _lastReportAt < 300) return;
    _lastReportAt = elapsed;
    final bytes = _received.values.fold(
      _bytes,
      (total, chunk) => total + chunk,
    );
    if (updateSpeed) {
      _bytesPerSecond = _downloadRate.sample(
        _networkBytes,
        Duration(milliseconds: elapsed),
      );
      _lastSpeedAt = elapsed;
    }
    onProgress?.call((
      completed: _sizes.length,
      total: parts.length,
      bytes: bytes,
      bytesPerSecond: _bytesPerSecond,
      estimatedTotalBytes: _estimateTotalBytes(bytes),
    ));
  }

  int? _estimateTotalBytes(int received) {
    final completed = _sizes.length;
    if (completed == 0) return null;
    // Only completed segments have known sizes across the whole video.
    final remaining = parts.length - completed;
    final estimate = _bytes + (_bytes / completed * remaining).ceil();
    return max(estimate, received);
  }
}

Future<int> _saveSegment(
  HttpClient client,
  Uri source,
  File target,
  Future<bool> Function() canDownload,
  String? referer,
  HlsTransfer job,
  void Function(int received, int chunkBytes) report, {
  required SecretKey? key,
  required BigInt? iv,
  required _HlsRange? range,
}) async {
  final partial = File('${target.path}.part');
  for (var attempt = 0; ; attempt++) {
    try {
      job._checkCancelled();
      final (:response, url: _) = await _fetch(
        client,
        source,
        canDownload,
        referer,
        range: range,
      );
      final network = Stopwatch()..start();
      var received = 0;
      final chunks = response.timeout(_timeout).asyncMap((chunk) async {
        job._checkCancelled();
        if (network.elapsedMilliseconds >= 1000) {
          await _requireNetwork(canDownload);
          network.reset();
        }
        received += chunk.length;
        report(received, chunk.length);
        return chunk;
      });
      final writer = partial.openWrite();
      try {
        await writer.addStream(
          key == null ? chunks : _decryptSegment(chunks, key, iv!),
        );
      } finally {
        await writer.close();
      }
      job._checkCancelled();
      final expected = response.contentLength;
      if (received == 0 ||
          (range != null && received != range.end - range.start + 1) ||
          (expected >= 0 &&
              response.compressionState !=
                  HttpClientResponseCompressionState.decompressed &&
              received != expected)) {
        throw HttpException(appText('视频分片不完整'));
      }
      final length = key == null ? received : await partial.length();
      if (length == 0) throw FormatException(appText('解密后的视频分片为空'));
      await partial.rename(target.path);
      return length;
    } catch (error) {
      if (await partial.exists()) await partial.delete();
      job._checkCancelled();
      if (job._finished || attempt >= 2 || !_isTransient(error)) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 450 * (attempt + 1)));
    }
  }
}

final _hlsCipher = AesCbc.with128bits(
  macAlgorithm: MacAlgorithm.empty,
  paddingAlgorithm: PaddingAlgorithm.zero,
);

Stream<List<int>> _decryptSegment(
  Stream<List<int>> chunks,
  SecretKey key,
  BigInt iv,
) async* {
  const blockSize = AesCbc.blockLengthInBytes;
  final buffer = Uint8List(64 * 1024);
  var nonce = Uint8List(blockSize);
  for (var index = blockSize - 1; index >= 0; index--) {
    nonce[index] = iv.toUnsigned(8).toInt();
    iv >>= 8;
  }

  var length = 0;
  await for (final chunk in chunks) {
    var offset = 0;
    while (offset < chunk.length) {
      final count = min(buffer.length - length, chunk.length - offset);
      buffer.setRange(length, length + count, chunk, offset);
      length += count;
      offset += count;
      if (length != buffer.length) continue;

      // Keep the last block to validate PKCS#7 padding at the end of the segment.
      final end = length - blockSize;
      yield await _hlsCipher.decrypt(
        SecretBox(
          Uint8List.sublistView(buffer, 0, end),
          nonce: nonce,
          mac: Mac.empty,
        ),
        secretKey: key,
      );
      nonce = buffer.sublist(end - blockSize, end);
      buffer.setRange(0, blockSize, buffer, end);
      length = blockSize;
    }
  }
  if (length == 0 || length % blockSize != 0) {
    throw HttpException(appText('加密视频分片不完整'));
  }
  final tail = await _hlsCipher.decrypt(
    SecretBox(
      Uint8List.sublistView(buffer, 0, length),
      nonce: nonce,
      mac: Mac.empty,
    ),
    secretKey: key,
  );
  final padding = tail.last;
  if (padding < 1 ||
      padding > blockSize ||
      tail.skip(tail.length - padding).any((byte) => byte != padding)) {
    throw FormatException(appText('视频分片解密失败，密钥或分片不匹配'));
  }
  yield tail.sublist(0, tail.length - padding);
}

const _timeout = Duration(seconds: 30);

class _HlsStatusError extends FormatException {
  _HlsStatusError(this.status) : super(appText('读取视频失败（HTTP {0}）', [status]));
  final int status;
}

bool _isTransient(Object error) => switch (error) {
  TimeoutException() || SocketException() || HttpException() => true,
  _HlsStatusError(:final status) =>
    status == 408 || status == 429 || (status >= 500 && status < 600),
  _ => false,
};

Future<void> _requireNetwork(Future<bool> Function() canDownload) async {
  if (!await canDownload()) throw FormatException(appText('Wi-Fi 已断开'));
}

Future<({Uri url, HttpClientResponse response})> _fetch(
  HttpClient client,
  Uri uri,
  Future<bool> Function() canDownload,
  String? referer, {
  _HlsRange? range,
}) async {
  await _requireNetwork(canDownload);
  final result = await requestVideo(
    client,
    uri,
    referer: referer,
    range: range == null ? null : 'bytes=${range.start}-${range.end}',
    timeout: _timeout,
  );
  final expectedStatus = range == null
      ? HttpStatus.ok
      : HttpStatus.partialContent;
  if (result.response.statusCode != expectedStatus) {
    await result.response.listen((_) {}).cancel();
    throw _HlsStatusError(result.response.statusCode);
  }
  if (range != null &&
      !RegExp(
        '^bytes ${range.start}-${range.end}/'
        r'(?:[0-9]+|\*)$',
      ).hasMatch(
        result.response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      )) {
    await result.response.listen((_) {}).cancel();
    throw HttpException(appText('服务器返回的视频分片范围不正确'));
  }
  return result;
}

Uri _mediaUri(Uri base, String link) {
  final uri = browserWebAddress(base.resolve(link).toString());
  if (uri == null) throw FormatException(appText('视频地址无效'));
  return uri;
}

Future<List<int>> _readHlsKey(
  HttpClient client,
  Uri uri,
  Future<bool> Function() canDownload,
  String? referer,
  HlsTransfer job,
) async {
  for (var attempt = 0; ; attempt++) {
    try {
      job._checkCancelled();
      final (:response, url: _) = await _fetch(
        client,
        uri,
        canDownload,
        referer,
      );
      final bytes = <int>[];
      await for (final chunk in response.timeout(_timeout)) {
        job._checkCancelled();
        if (bytes.length + chunk.length > AesCbc.blockLengthInBytes) {
          throw FormatException(appText('视频密钥格式无效'));
        }
        bytes.addAll(chunk);
      }
      if (bytes.length == AesCbc.blockLengthInBytes) return bytes;
      throw FormatException(appText('视频密钥格式无效'));
    } catch (error) {
      job._checkCancelled();
      if (attempt < 2 && _isTransient(error)) {
        await Future<void>.delayed(Duration(milliseconds: 450 * (attempt + 1)));
        continue;
      }
      if (error is _HlsStatusError) {
        throw FormatException(appText('读取视频密钥失败（HTTP {0}）', [error.status]));
      }
      rethrow;
    }
  }
}

_HlsKey? _parseHlsKey(Uri playlist, String line) {
  final invalidKey = FormatException(appText('视频密钥配置无效'));
  final attributes = <String, String>{};
  final fields = line.substring('#EXT-X-KEY:'.length);
  var offset = 0;
  for (final match in RegExp(
    r'([A-Z0-9-]+)=("[^"]*"|[^",]+)(?:,|$)',
  ).allMatches(fields)) {
    final name = match[1]!;
    if (match.start != offset || attributes.containsKey(name)) throw invalidKey;
    final value = match[2]!;
    attributes[name] = value.startsWith('"')
        ? value.substring(1, value.length - 1)
        : value;
    offset = match.end;
  }
  if (offset != fields.length || !attributes.containsKey('METHOD')) {
    throw invalidKey;
  }
  if (attributes['METHOD'] == 'NONE') return null;
  if (attributes['METHOD'] != 'AES-128' ||
      (attributes['KEYFORMAT'] ?? 'identity') != 'identity' ||
      (attributes['KEYFORMATVERSIONS'] ?? '1') != '1') {
    throw FormatException(appText('此播放列表的加密方式暂不支持'));
  }
  final uri = attributes['URI'];
  if (uri == null || uri.isEmpty) throw invalidKey;
  final iv = attributes['IV'];
  if (iv != null && !RegExp(r'^0[xX][0-9a-fA-F]{1,32}$').hasMatch(iv)) {
    throw invalidKey;
  }
  return _HlsKey(
    _mediaUri(playlist, uri),
    iv == null ? null : BigInt.parse(iv.substring(2), radix: 16),
  );
}

Future<HlsPlaylist> _readHlsPlaylist(
  HttpClient client,
  Uri uri,
  Future<bool> Function() canDownload,
  String? referer,
) async {
  final (:response, url: playlistUrl) = await _fetch(
    client,
    uri,
    canDownload,
    referer,
  );
  final lines = const LineSplitter()
      .convert(await _manifestText(response))
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.firstOrNull != '#EXTM3U') {
    throw FormatException(appText('无效的 M3U8 播放列表'));
  }
  return _parseHlsPlaylist(lines, playlistUrl);
}

Future<String> _manifestText(HttpClientResponse response) async {
  final bytes = <int>[];
  await for (final chunk in response.timeout(const Duration(seconds: 30))) {
    if (bytes.length + chunk.length > 1024 * 1024) {
      throw FormatException(appText('播放列表过大'));
    }
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes);
}

HlsPlaylist _parseHlsPlaylist(List<String> lines, Uri playlistUrl) {
  final audioGroups = <String, ({int priority, Uri? url})>{};
  for (final line in lines) {
    if (!line.startsWith('#EXT-X-MEDIA:')) continue;
    final attributes = _hlsAttributes(line);
    final group = attributes['GROUP-ID'];
    if (attributes['TYPE'] != 'AUDIO' || group == null) continue;
    final priority = attributes['DEFAULT'] == 'YES'
        ? 2
        : attributes['AUTOSELECT'] == 'YES'
        ? 1
        : 0;
    if ((audioGroups[group]?.priority ?? -1) >= priority) continue;
    final audio = attributes['URI'];
    audioGroups[group] = (
      priority: priority,
      url: audio == null ? null : _mediaUri(playlistUrl, audio),
    );
  }
  final variants = <HlsVariant>[];
  final seen = <Uri>{};
  for (var index = 0; index + 1 < lines.length; index++) {
    final line = lines[index];
    final link = lines[index + 1];
    if (!line.startsWith('#EXT-X-STREAM-INF:') || link.startsWith('#'))
      continue;
    final url = browserWebAddress(playlistUrl.resolve(link).toString());
    if (url == null || !seen.add(url)) continue;
    final attributes = _hlsAttributes(line);
    final height = attributes['RESOLUTION']?.split('x').last;
    final bandwidth = int.tryParse(attributes['BANDWIDTH'] ?? '');
    final details = [
      if (height != null) '${height}p',
      if (bandwidth != null) '${(bandwidth / 1000).round()} kbps',
    ];
    variants.add((
      url: url,
      audio: audioGroups[attributes['AUDIO']]?.url,
      label: details.isEmpty
          ? appText('线路 {0}', [variants.length + 1])
          : details.join(' · '),
    ));
  }
  return HlsPlaylist._(playlistUrl, lines, variants);
}

Map<String, String> _hlsAttributes(String line) => {
  for (final match in RegExp(
    r'(?:^|,)\s*([A-Z0-9-]+)=("[^"]*"|[^,]+)',
  ).allMatches(line.substring(line.indexOf(':') + 1)))
    match[1]!: match[2]!.trim().replaceAll(RegExp(r'^"|"$'), ''),
};

Future<_HlsMedia> _readHls(
  HttpClient client,
  Uri uri,
  Future<bool> Function() canDownload, {
  required String? referer,
  HlsPlaylist? initialPlaylist,
  int depth = 0,
}) async {
  if (depth > 3) throw FormatException(appText('播放列表嵌套过深'));
  if (initialPlaylist != null) await _requireNetwork(canDownload);
  final playlist =
      initialPlaylist ??
      await _readHlsPlaylist(client, uri, canDownload, referer);
  if (playlist.variants.firstOrNull case final variant?) {
    final media = await _readHls(
      client,
      variant.url,
      canDownload,
      referer: referer,
      depth: depth + 1,
    );
    return (periods: media.periods, audio: variant.audio ?? media.audio);
  }
  final playlistUrl = playlist._url;
  final lines = playlist._lines;
  if (!lines.contains('#EXT-X-ENDLIST')) {
    throw FormatException(appText('仅支持转换完整的点播列表'));
  }
  final periods = <_HlsPeriod>[];
  var segments = <_HlsSegment>[];
  var durationUs = 0;
  var segmentDuration = 0;
  var mediaSequence = BigInt.zero;
  _HlsKey? key;
  _HlsSegment? initialization;
  var writeInitialization = false;
  String? pendingRange;
  Uri? previousUri;
  _HlsRange? previousRange;
  for (final line in lines) {
    if (line == '#EXT-X-DISCONTINUITY' && segments.isNotEmpty) {
      periods.add((segments: segments, durationUs: durationUs));
      segments = [];
      durationUs = 0;
      writeInitialization = initialization != null;
    } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      final value = line.substring('#EXT-X-MEDIA-SEQUENCE:'.length);
      final number = BigInt.tryParse(value);
      if (!RegExp(r'^[0-9]{1,20}$').hasMatch(value) ||
          number == null ||
          number.bitLength > 64) {
        throw FormatException(appText('无效的视频分片序号'));
      }
      mediaSequence = number;
    } else if (line.startsWith('#EXT-X-KEY:')) {
      key = _parseHlsKey(playlistUrl, line);
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final fields = line.substring('#EXT-X-MAP:'.length);
      final path = RegExp(r'(?:^|,)\s*URI="([^"]+)"').firstMatch(fields)?[1];
      if (path == null) throw FormatException(appText('视频初始化分片地址无效'));
      final uri = _mediaUri(playlistUrl, path);
      final bytes = RegExp(
        r'(?:^|,)\s*BYTERANGE="([^"]*)"',
      ).firstMatch(fields)?[1];
      if (key != null && (key.iv == null || bytes != null)) {
        throw FormatException(appText('暂不支持此格式的加密初始化分片'));
      }
      initialization = (
        uri: uri,
        durationUs: 0,
        key: key,
        iv: key?.iv,
        range: bytes == null
            ? null
            : _parseRange(
                bytes,
                nextOffset: initialization?.uri == uri
                    ? (initialization?.range?.end ?? -1) + 1
                    : 0,
              ),
        initialization: true,
      );
      writeInitialization = true;
    } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
      pendingRange = line.substring('#EXT-X-BYTERANGE:'.length);
    } else if (line.startsWith('#EXTINF:')) {
      final seconds = double.tryParse(line.substring(8).split(',').first);
      if (seconds == null ||
          !seconds.isFinite ||
          seconds < 0 ||
          seconds > 86400) {
        throw FormatException(appText('无效的视频分片时长'));
      }
      segmentDuration = (seconds * Duration.microsecondsPerSecond).round();
    } else if (!line.startsWith('#')) {
      final uri = _mediaUri(playlistUrl, line);
      final range = pendingRange == null
          ? null
          : _parseRange(
              pendingRange,
              nextOffset: uri == previousUri && previousRange != null
                  ? previousRange.end + 1
                  : null,
            );
      if (range != null && key != null) {
        throw FormatException(appText('暂不支持加密的字节范围分片'));
      }
      if (writeInitialization) {
        segments.add(initialization!);
        writeInitialization = false;
      }
      segments.add((
        uri: uri,
        durationUs: segmentDuration,
        key: key,
        iv: key == null ? null : key.iv ?? mediaSequence,
        range: range,
        initialization: false,
      ));
      previousUri = uri;
      previousRange = range;
      pendingRange = null;
      mediaSequence += BigInt.one;
      durationUs += segmentDuration;
      segmentDuration = 0;
    }
  }
  if (segments.isNotEmpty) {
    periods.add((segments: segments, durationUs: durationUs));
  }
  if (periods.isEmpty) throw FormatException(appText('播放列表没有视频分片'));
  return (periods: periods, audio: null);
}

_HlsRange _parseRange(String value, {required int? nextOffset}) {
  final match = RegExp(r'^(\d{1,16})(?:@(\d{1,16}))?$').firstMatch(value);
  final length = int.tryParse(match?[1] ?? '');
  final start = match?[2] == null ? nextOffset : int.parse(match![2]!);
  if (length == null || length <= 0 || start == null) {
    throw FormatException(appText('无效的视频分片字节范围'));
  }
  return (start: start, end: start + length - 1);
}
