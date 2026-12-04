import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

typedef CastVideoFormat = ({
  int? width,
  int? height,
  int? bitrate,
  double? fps,
});

const _formatProgress = ['-stats_period', '1', '-progress', 'pipe:2'];

class _FfmpegVideoOutput {
  static final _dimensions = RegExp(
    r'(?:^|[ ,])([1-9]\d{1,4})x([1-9]\d{1,4})\b',
  );
  static final _frameRate = RegExp(r'(?:^|[ ,])(\d+(?:\.\d+)?) fps\b');
  static final _nominalRate = RegExp(r'(?:^|[ ,])(\d+(?:\.\d+)?) tbr\b');
  static final _bitrateLine = RegExp(r'^bitrate=\s*(\d+(?:\.\d+)?)kbits/s$');
  static final _streamId = RegExp(r'^\s*Stream #0:(\d+)');
  final _inputVideoStreams = <String>{};
  CastVideoFormat? _inputFormat;
  bool _readingOutput = false;
  int? _width;
  int? _height;
  double? _fps;
  int? _bitrate;
  int? _progressBitrate;
  int? _mediaTimeUs;

  CastVideoFormat? get format => _width == null
      ? null
      : (width: _width, height: _height, bitrate: _bitrate, fps: _fps);
  bool get singleVideoInput => _inputVideoStreams.length == 1;

  CastVideoFormat? get sample {
    if (!singleVideoInput) return null;
    final input = _inputFormat;
    final output = format;
    if (output == null) return input;
    return (
      width: output.width ?? input?.width,
      height: output.height ?? input?.height,
      bitrate: output.bitrate,
      fps: output.fps ?? input?.fps,
    );
  }

  void readLine(String line) {
    if (line.startsWith('Output #0,')) _readingOutput = true;
    if (_streamId.firstMatch(line) case final stream?
        when line.contains(': Video:')) {
      if (!_readingOutput) {
        if (line.contains('(attached pic)')) return;
        _inputVideoStreams.add(stream[1]!);
        final size = _dimensions.firstMatch(line);
        _inputFormat = (
          width: int.tryParse(size?.group(1) ?? ''),
          height: int.tryParse(size?.group(2) ?? ''),
          bitrate: null,
          fps: _readFps(line),
        );
        return;
      }
      if (_dimensions.firstMatch(line) case final size?) {
        _width = int.parse(size[1]!);
        _height = int.parse(size[2]!);
        _fps = _readFps(line);
      }
    } else if (line.startsWith('bitrate=')) {
      final value = _bitrateLine.firstMatch(line)?.group(1);
      _progressBitrate = value == null
          ? null
          : (double.parse(value) * 1000).round();
    } else if (line.startsWith('out_time_us=')) {
      _mediaTimeUs = int.tryParse(line.substring('out_time_us='.length));
    } else if (line.startsWith('progress=') &&
        (_mediaTimeUs ?? 0) >= Duration.microsecondsPerSecond &&
        (_progressBitrate ?? 0) > 0) {
      _bitrate = _progressBitrate;
    }
  }

  static double? _readFps(String line) {
    final rate =
        _frameRate.firstMatch(line)?.group(1) ??
        _nominalRate.firstMatch(line)?.group(1);
    final value = double.tryParse(rate ?? '');
    return value != null && value > 0 ? value : null;
  }
}

/// Measures a short, copied sample when a single cast track has incomplete metadata.
Future<CastVideoFormat?> sampleCastVideoFormat(
  String program,
  Uri source, {
  required bool hls,
  bool sequential = false,
}) async {
  final output = _FfmpegVideoOutput();
  final Process process;
  try {
    process = await Process.start(program, [
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      'info',
      '-nostats',
      ..._formatProgress,
      '-rw_timeout',
      '4000000',
      '-analyzeduration',
      '2200000',
      '-probesize',
      '3200000',
      '-protocol_whitelist',
      'http,tcp,crypto',
      if (sequential) ...['-seekable', '0'],
      if (hls) ...['-allowed_extensions', 'ALL', '-extension_picky', '0'],
      '-i',
      source.toString(),
      '-t',
      '2.5',
      '-map',
      '0:V:0',
      '-map',
      '0:a:0?',
      '-c',
      'copy',
      '-f',
      'mpegts',
      'pipe:1',
    ]);
  } on ProcessException {
    return null;
  }
  final completed = Future.wait([
    process.stdout.drain<void>(),
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach(output.readLine),
    process.exitCode,
  ]);
  try {
    await completed.timeout(const Duration(seconds: 8));
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
  }
  return output.sample;
}

/// Produces a continuous MPEG transport stream for DLNA renderers.
class LiveCastTranscoder {
  LiveCastTranscoder(
    this.program, {
    this.original = false,
    Future<Process> Function(String, List<String>) startEncoder = Process.start,
  }) : _startEncoder = startEncoder;

  static const mime = 'video/mpeg';

  final String program;
  final bool original;
  final Future<Process> Function(String, List<String>) _startEncoder;
  final _format = ValueNotifier<CastVideoFormat?>(null);
  final _started = Completer<void>();
  final _processes = <Process>{};
  final _sockets = <Socket>{};
  var _requests = 0;
  var _closed = false;
  var _receivedRequest = false;

  String get contentFeatures =>
      'DLNA.ORG_OP=00;DLNA.ORG_CI=${original ? 0 : 1};'
      'DLNA.ORG_FLAGS=01100000000000000000000000000000';
  ValueListenable<CastVideoFormat?> get format => _format;
  Future<void> get started => _started.future;
  bool get receivedRequest => _receivedRequest;
  bool get sentMedia => _started.isCompleted;

  Future<void> serve(HttpRequest request, Uri source) async {
    _receivedRequest = true;
    final response = request.response;
    response.headers
      ..set(HttpHeaders.contentTypeHeader, mime)
      ..set(HttpHeaders.acceptRangesHeader, 'none')
      ..set('contentFeatures.dlna.org', contentFeatures)
      ..set('transferMode.dlna.org', 'Streaming');
    response.persistentConnection = false;
    response.headers.chunkedTransferEncoding = false;
    response.bufferOutput = false;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    if (_closed || _requests >= 2) {
      response.statusCode = HttpStatus.serviceUnavailable;
      await response.close();
      return;
    }

    _requests++;
    try {
      await _pipe(response, source);
    } on ProcessException {
      response.statusCode = HttpStatus.badGateway;
      await response.close();
    } finally {
      _requests--;
    }
  }

  Future<void> _pipe(HttpResponse response, Uri source) async {
    final process = await _startEncoder(program, [
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      'info',
      '-nostats',
      ..._formatProgress,
      '-rw_timeout',
      '10000000',
      '-protocol_whitelist',
      'http,tcp,crypto',
      '-threads',
      '4',
      '-i',
      source.toString(),
      '-map',
      '0:v:0',
      '-map',
      '0:a:0?',
      if (original) ...[
        '-c',
        'copy',
      ] else ...[
        '-vf',
        "fps=25,scale='min(1280,iw)':'min(720,ih)':"
            'force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1',
        '-c:v',
        'mpeg2video',
        '-pix_fmt',
        'yuv420p',
        '-b:v',
        '2400k',
        '-maxrate',
        '3500k',
        '-bufsize',
        '3500k',
        '-g',
        '25',
        '-bf',
        '0',
        '-c:a',
        'aac',
        '-ac',
        '2',
        '-ar',
        '48000',
        '-b:a',
        '128k',
      ],
      '-f',
      'mpegts',
      '-mpegts_flags',
      '+resend_headers',
      '-muxdelay',
      '0',
      '-muxpreload',
      '0',
      '-flush_packets',
      '1',
      'pipe:1',
    ]);
    _processes.add(process);
    var sentData = false;
    final format = _FfmpegVideoOutput();
    final errors = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
          format.readLine(line);
          if (sentData && !_closed && format.format != null) {
            _format.value = format.format;
          }
        });
    final output = StreamIterator(
      process.stdout.timeout(const Duration(seconds: 15)),
    );
    Socket? socket;
    try {
      if (_closed) {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close();
        return;
      }
      // Receivers may probe the URL during SetAVTransportURI. Detaching sends
      // the headers even when the encoder has not produced any media bytes.
      final stream = socket = await response.detachSocket();
      _sockets.add(stream);
      stream.done.ignore();
      if (_closed) return;
      await stream.flush();
      try {
        if (!await output.moveNext()) return;
      } on TimeoutException {
        return;
      }
      stream.add(output.current);
      await stream.flush();
      sentData = true;
      if (!_closed) {
        if (format.format != null) _format.value = format.format;
        if (!_started.isCompleted) _started.complete();
      }
      await stream.addStream(_packets(output));
    } finally {
      _processes.remove(process);
      process.kill(ProcessSignal.sigkill);
      try {
        await output.cancel();
        await errors;
        await process.exitCode;
      } finally {
        if (socket != null) {
          try {
            await socket.close();
          } finally {
            socket.destroy();
            _sockets.remove(socket);
          }
        }
      }
    }
  }

  Stream<List<int>> _packets(StreamIterator<List<int>> output) async* {
    while (await output.moveNext()) {
      yield output.current;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final process in _processes) {
      process.kill(ProcessSignal.sigkill);
    }
    for (final socket in _sockets) {
      socket.destroy();
    }
    _format.dispose();
  }
}
