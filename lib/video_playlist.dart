import 'dart:io';

import 'package:flutter/services.dart';
import 'app_language.dart';
import 'hls_download.dart' show OfflineHlsVideo;

const videoPlaylistChannel = MethodChannel('clear_download/video_playlist');

enum VideoPlaylistMode { sequential, repeat, shuffle }

typedef VideoPlaylistItem = ({String path, String name});

final _videoExtension = RegExp(
  r'\.(m3u8|mp4|mkv|mov|avi|webm|m4v|wmv|flv|mpg|mpeg|ts|m2ts|mts|3gp|asf|rm|rmvb|ogv|vob|mxf|f4v|divx)$',
  caseSensitive: false,
);

bool isPlaylistVideo(String name) => _videoExtension.hasMatch(name);

String videoPathKey(String path) {
  if (Uri.tryParse(path)?.scheme == 'content') return path;
  final normalized = File(path).absolute.uri.normalizePath().toFilePath();
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

final _nameParts = RegExp(r'[0-9]+|[^0-9]+');

// Keep the same natural ordering as the Windows download playlist.
int _compareNames(String a, String b) {
  final left = a.toLowerCase();
  final right = b.toLowerCase();
  final leftParts = _nameParts.allMatches(left).iterator;
  final rightParts = _nameParts.allMatches(right).iterator;
  while (leftParts.moveNext()) {
    if (!rightParts.moveNext()) return 1;
    final leftPart = leftParts.current[0]!;
    final rightPart = rightParts.current[0]!;
    final leftDigit = leftPart.codeUnitAt(0);
    final rightDigit = rightPart.codeUnitAt(0);
    final comparison =
        leftDigit >= 48 &&
            leftDigit <= 57 &&
            rightDigit >= 48 &&
            rightDigit <= 57
        ? BigInt.parse(leftPart).compareTo(BigInt.parse(rightPart))
        : leftPart.compareTo(rightPart);
    if (comparison != 0) return comparison;
  }
  if (rightParts.moveNext()) return -1;
  return left.compareTo(right);
}

class VideoPlaylist {
  VideoPlaylist._(this.items, this.currentIndex, this._aliases);

  final List<VideoPlaylistItem> items;
  final Map<String, String> _aliases;
  int currentIndex;
  VideoPlaylistMode mode = VideoPlaylistMode.sequential;
  List<int> _shuffled = const [];

  static Future<VideoPlaylist?> load(
    String media, {
    Map<String, String> preferredPaths = const {},
  }) async {
    final file = File(media);
    if (!file.isAbsolute) return null;
    final items = <VideoPlaylistItem>[];
    final folder = file.parent;
    final published = await OfflineHlsVideo.publishedPlaylists(folder);
    final sourceKey = videoPathKey(file.path);
    final inPackage = published.any(
      (item) => videoPathKey(item.path) == sourceKey,
    );
    final root = inPackage ? folder.parent : folder;

    void addVideo(File entry) {
      final name = entry.uri.pathSegments.last;
      if (isPlaylistVideo(name)) items.add((path: entry.path, name: name));
    }

    try {
      await for (final entry in root.list(followLinks: false)) {
        if (entry is File) {
          addVideo(entry);
        } else if (entry is Directory) {
          // A downloaded HLS video lives beside its segments in its own folder.
          final manifests =
              videoPathKey(entry.path) == videoPathKey(folder.path)
              ? published
              : await OfflineHlsVideo.publishedPlaylists(entry);
          for (final manifest in manifests) {
            addVideo(manifest);
          }
        }
      }
    } on FileSystemException {
      return null;
    }
    return fromItems(file.path, items, preferredPaths: preferredPaths);
  }

  static VideoPlaylist? fromItems(
    String source,
    Iterable<VideoPlaylistItem> items, {
    Map<String, String> preferredPaths = const {},
  }) {
    final byPath = {for (final item in items) videoPathKey(item.path): item};
    final aliases = <String, String>{};
    for (final MapEntry(key: original, value: preferred)
        in preferredPaths.entries) {
      final originalKey = videoPathKey(original);
      final preferredKey = videoPathKey(preferred);
      if (originalKey != preferredKey && byPath.containsKey(preferredKey)) {
        aliases[originalKey] = preferredKey;
        byPath.remove(originalKey);
      }
    }
    final sorted = byPath.values.toList()
      ..sort((a, b) => _compareNames(a.name, b.name));
    final currentPath = videoPathKey(source);
    final index = sorted.indexWhere(
      (item) =>
          videoPathKey(item.path) == (aliases[currentPath] ?? currentPath),
    );
    return index < 0
        ? null
        : VideoPlaylist._(List.unmodifiable(sorted), index, aliases);
  }

  int indexOf(String source) {
    final key = videoPathKey(source);
    return items.indexWhere(
      (item) => videoPathKey(item.path) == (_aliases[key] ?? key),
    );
  }

  bool hasSameItems(VideoPlaylist other) {
    if (items.length != other.items.length) return false;
    if (_aliases.length != other._aliases.length ||
        _aliases.entries.any(
          (entry) => other._aliases[entry.key] != entry.value,
        )) {
      return false;
    }
    for (var index = 0; index < items.length; index++) {
      if (items[index] != other.items[index]) return false;
    }
    return true;
  }

  void setMode(VideoPlaylistMode value) {
    if (value == mode) return;
    mode = value;
    if (mode == VideoPlaylistMode.shuffle) {
      final remaining = [
        for (var index = 0; index < items.length; index++)
          if (index != currentIndex) index,
      ]..shuffle();
      _shuffled = [currentIndex, ...remaining];
    }
  }

  int? adjacent({required bool forward}) {
    if (items.length < 2) return null;
    final shuffled = mode == VideoPlaylistMode.shuffle;
    final position = shuffled ? _shuffled.indexOf(currentIndex) : currentIndex;
    final target = position + (forward ? 1 : -1);
    if (mode == VideoPlaylistMode.sequential &&
        (target < 0 || target >= items.length)) {
      return null;
    }
    final next = target % items.length;
    return shuffled ? _shuffled[next] : next;
  }

  int? get nextOnEnd =>
      adjacent(forward: true) ??
      (mode == VideoPlaylistMode.repeat ? currentIndex : null);
}

/// Supplies the native player with the directory and each item's saved progress.
class VideoPlaylistSession {
  VideoPlaylistSession({
    required this.resumePosition,
    required this.savePosition,
    this.documents,
    this.playbackUrl,
    this.preferredPaths,
  });

  final int Function(String path) resumePosition;
  final void Function(String path, int position) savePosition;
  final List<VideoPlaylistItem>? documents;
  final Future<String?> Function(String path)? playbackUrl;
  final Map<String, String> Function()? preferredPaths;
  VideoPlaylist? _playlist;

  Future<VideoPlaylist?> playlistFor(
    String source, {
    bool refresh = false,
  }) async {
    var playlist = _playlist;
    if (refresh || playlist == null) {
      final selected = documents;
      final preferred = preferredPaths?.call() ?? const <String, String>{};
      final refreshed = selected == null
          ? await VideoPlaylist.load(source, preferredPaths: preferred)
          : VideoPlaylist.fromItems(
              source,
              selected,
              preferredPaths: preferred,
            );
      if (refreshed == null) return null;
      if (playlist == null || !playlist.hasSameItems(refreshed)) {
        refreshed.setMode(playlist?.mode ?? VideoPlaylistMode.sequential);
        _playlist = playlist = refreshed;
      }
    }
    final current = playlist.indexOf(source);
    if (current < 0) return null;
    playlist.currentIndex = current;
    return playlist;
  }

  Future<Map<String, Object?>?> handle(MethodCall call) async {
    final source = call.arguments['source'] as String?;
    if (source == null) return null;
    final playlist = await playlistFor(source, refresh: call.method == 'list');
    if (playlist == null) return null;
    final current = playlist.currentIndex;
    final index = call.arguments['index'] as int?;
    if (call.method == 'mode' &&
        index != null &&
        index >= 0 &&
        index < VideoPlaylistMode.values.length) {
      playlist.setMode(VideoPlaylistMode.values[index]);
    }
    final opening = switch (call.method) {
      'previous' => playlist.adjacent(forward: false),
      'next' => playlist.adjacent(forward: true),
      'ended' => playlist.nextOnEnd,
      'select' when index != current => index,
      _ => null,
    };
    Map<String, Object?>? media;
    if (opening != null && opening >= 0 && opening < playlist.items.length) {
      final item = playlist.items[opening];
      if (Uri.tryParse(item.path)?.scheme != 'content' &&
          !await File(item.path).exists()) {
        throw PlatformException(
          code: 'file_unavailable',
          message: appText('无法打开播放列表中的视频'),
        );
      }
      final url = await playbackUrl?.call(item.path);
      savePosition(source, call.arguments['positionMs'] as int? ?? 0);
      playlist.currentIndex = opening;
      media = {
        'path': item.path,
        if (url != null) 'playbackUrl': url,
        'title': item.name,
        'positionMs': opening == current ? 0 : resumePosition(item.path),
      };
    }
    return {
      if (call.method == 'list')
        'names': [for (final item in playlist.items) item.name],
      'currentIndex': playlist.currentIndex,
      'mode': playlist.mode.index,
      'previous': playlist.adjacent(forward: false) != null,
      'next': playlist.adjacent(forward: true) != null,
      if (media != null) 'media': media,
    };
  }
}
