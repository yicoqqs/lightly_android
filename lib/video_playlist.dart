import 'dart:io';

import 'package:flutter/services.dart';
import 'app_language.dart';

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
  VideoPlaylist._(this.items, this.currentIndex);

  final List<VideoPlaylistItem> items;
  int currentIndex;
  VideoPlaylistMode mode = VideoPlaylistMode.sequential;
  List<int> _shuffled = const [];

  static Future<VideoPlaylist?> load(String media) async {
    final file = File(media);
    if (!file.isAbsolute) return null;
    final items = <VideoPlaylistItem>[];
    try {
      await for (final entry in file.parent.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (isPlaylistVideo(name)) items.add((path: entry.path, name: name));
      }
    } on FileSystemException {
      return null;
    }
    return fromItems(file.path, items);
  }

  static VideoPlaylist? fromItems(
    String source,
    Iterable<VideoPlaylistItem> items,
  ) {
    final sorted = {
      for (final item in items) videoPathKey(item.path): item,
    }.values.toList()..sort((a, b) => _compareNames(a.name, b.name));
    final currentPath = videoPathKey(source);
    final index = sorted.indexWhere(
      (item) => videoPathKey(item.path) == currentPath,
    );
    return index < 0 ? null : VideoPlaylist._(List.unmodifiable(sorted), index);
  }

  bool hasSameItems(VideoPlaylist other) {
    if (items.length != other.items.length) return false;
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
  });

  final int Function(String path) resumePosition;
  final void Function(String path, int position) savePosition;
  final List<VideoPlaylistItem>? documents;
  final Future<String?> Function(String path)? playbackUrl;
  VideoPlaylist? _playlist;

  Future<VideoPlaylist?> playlistFor(
    String source, {
    bool refresh = false,
  }) async {
    var playlist = _playlist;
    if (refresh || playlist == null) {
      final selected = documents;
      final refreshed = selected == null
          ? await VideoPlaylist.load(source)
          : VideoPlaylist.fromItems(source, selected);
      if (refreshed == null) return null;
      if (playlist == null || !playlist.hasSameItems(refreshed)) {
        refreshed.setMode(playlist?.mode ?? VideoPlaylistMode.sequential);
        _playlist = playlist = refreshed;
      }
    }
    final key = videoPathKey(source);
    final current = playlist.items.indexWhere(
      (item) => videoPathKey(item.path) == key,
    );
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
