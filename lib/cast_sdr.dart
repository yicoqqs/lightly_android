import 'dart:io';

import 'android_storage.dart';

enum CastColor { unknown, sdr, pq, hlg, dolbyVision }

class CastSdrFailure implements Exception {}

/// Media3 appends self-contained MP4 fragments. A temporary EOF is not the
/// end of playback until the export has closed its muxer.
class CastSdrStream {
  CastSdrStream(this.id, this.offset);

  final String id;
  final Duration offset;
  late final File _file;
  bool _closed = false;
  bool _finished = false;

  Future<void> start(Uri source, bool hls) async {
    final path = await androidDownloads.invokeMethod<String>('startCastSdr', {
      'id': id,
      'source': source.toString(),
      'offset': offset.inMilliseconds,
      'hls': hls,
    });
    if (path == null) throw CastSdrFailure();
    _file = File(path);
    final timer = Stopwatch()..start();
    while (!_closed && timer.elapsed < const Duration(seconds: 25)) {
      await _poll();
      final size = await _file.length();
      if (size >= 65536 || (_finished && size > 0)) return;
      if (_finished) break;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    throw CastSdrFailure();
  }

  Future<void> _poll() async {
    if (_finished) return;
    final state = await androidDownloads.invokeMethod<String>('pollCastSdr', {
      'id': id,
    });
    if (state == 'done') {
      _finished = true;
    } else if (state != 'running') {
      throw CastSdrFailure();
    }
  }

  Future<void> serve(HttpRequest request, String features) async {
    final out = request.response;
    out.headers
      ..set('Content-Type', 'video/mp4')
      ..set('Accept-Ranges', 'none')
      ..set('contentFeatures.dlna.org', features)
      ..set('transferMode.dlna.org', 'Streaming');
    out.persistentConnection = false;
    out.headers.chunkedTransferEncoding = false;
    if (request.method != 'HEAD') {
      var sent = 0;
      final idle = Stopwatch()..start();
      while (!_closed) {
        await _poll();
        final end = await _file.length();
        if (sent < end) {
          await out.addStream(_file.openRead(sent, end));
          await out.flush();
          sent = end;
          idle.reset();
        } else if (_finished) {
          break;
        } else if (idle.elapsed > const Duration(seconds: 45)) {
          throw CastSdrFailure();
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    }
    await out.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await androidDownloads.invokeMethod<void>('stopCastSdr', {'id': id});
  }
}
