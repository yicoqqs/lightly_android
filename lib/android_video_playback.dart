import 'dart:io';

import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'app_language.dart';
import 'cast_server.dart';
import 'hls_download.dart';
import 'video_playlist.dart';

class AndroidVideoPlayback {
  final _localServers = <String, CastServer>{};

  Future<String?> playbackUrl(String path) async {
    final file = File(path);
    if (!file.isAbsolute || !file.path.toLowerCase().endsWith('.m3u8')) {
      return null;
    }
    if (_localServers[path] case final existing?) return existing.playUrl;
    if (await OfflineHlsVideo.open(file) == null) {
      throw PlatformException(
        code: 'file_unavailable',
        message: appText('找不到本地播放清单或视频分片'),
      );
    }
    final server = await CastServer.start(
      media: path,
      page: '',
      title: file.uri.pathSegments.last,
      host: '127.0.0.1',
    );
    _localServers[path] = server;
    return server.playUrl;
  }

  Future<Map<String, Object>?> open({
    required String media,
    required String title,
    required int position,
    required bool playing,
    required int? playlistId,
    required bool hasDocumentPlaylist,
    required bool Function() canContinue,
  }) async {
    final url = await playbackUrl(media);
    final playlistDirectory =
        url != null && playlistId != null && !hasDocumentPlaylist
        ? await VideoPlaylist.directoryFor(File(media))
        : null;
    if (!canContinue()) return null;
    return androidDownloads.invokeMapMethod<String, Object>('playMedia', {
      'source': media,
      if (url != null) 'playbackUrl': url,
      'title': title,
      'positionMs': position,
      'playing': playing,
      if (playlistId != null) 'playlistId': playlistId,
      if (playlistDirectory != null)
        'playlistDirectory': playlistDirectory.path,
    });
  }

  Future<void> close() async {
    await Future.wait(_localServers.values.map((server) => server.close()));
  }
}
