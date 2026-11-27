import 'dart:math';

import 'package:xml/xml.dart';

import 'browser_navigation.dart';
import 'app_language.dart';

typedef DashSegment = ({
  Uri uri,
  bool initialization,
  ({int start, int end})? range,
});
typedef DashManifest = ({List<DashSegment> video, List<DashSegment>? audio});

bool isDashVideo(Uri source, {String? filename, String? mimeType}) =>
    source.path.toLowerCase().endsWith('.mpd') ||
    filename?.trim().toLowerCase().endsWith('.mpd') == true ||
    mimeType?.split(';').first.trim().toLowerCase() == 'application/dash+xml';

typedef _Representation = ({
  List<XmlElement> parents,
  Uri base,
  String? id,
  int bandwidth,
  int height,
  bool main,
});

const _maxSegments = 100000;

DashManifest readDashManifest(String text, Uri source) {
  if (RegExp(
    r'<!\s*(?:DOCTYPE|ENTITY)\b',
    caseSensitive: false,
  ).hasMatch(text)) {
    throw FormatException(appText('无效的 DASH 播放列表'));
  }
  final XmlElement? mpd;
  try {
    mpd = XmlDocument.parse(text).childElements.singleOrNull;
  } on XmlException {
    throw FormatException(appText('无效的 DASH 播放列表'));
  }
  if (mpd == null || mpd.name.local != 'MPD') {
    throw FormatException(appText('无效的 DASH 播放列表'));
  }
  if (mpd.getAttribute('type') == 'dynamic') {
    throw FormatException(appText('DASH 暂支持点播下载'));
  }
  if (mpd.descendants.whereType<XmlElement>().any(
    (element) => element.name.local == 'ContentProtection',
  )) {
    throw FormatException(appText('此 DASH 视频受加密保护'));
  }
  final period = _children(mpd, 'Period').singleOrNull;
  if (period == null) {
    throw FormatException(appText('暂只支持单段 DASH 点播列表'));
  }
  final duration =
      _durationUs(period.getAttribute('duration')) ??
      max(
        0,
        (_durationUs(mpd.getAttribute('mediaPresentationDuration')) ?? 0) -
            (_durationUs(period.getAttribute('start')) ?? 0),
      );
  final root = _base(_base(source, mpd), period);
  final video = <_Representation>[];
  final audio = <_Representation>[];
  var hasAudio = false;
  for (final adaptation in _children(period, 'AdaptationSet')) {
    final adaptationBase = _base(root, adaptation);
    for (final representation in _children(adaptation, 'Representation')) {
      final mime =
          representation.getAttribute('mimeType') ??
          adaptation.getAttribute('mimeType');
      final type =
          representation.getAttribute('contentType') ??
          adaptation.getAttribute('contentType') ??
          mime?.split('/').first;
      if (type == 'audio') hasAudio = true;
      if (mime != null && !mime.endsWith('/mp4')) continue;
      final list = switch (type) {
        'video' => video,
        'audio' => audio,
        _ => null,
      };
      if (list == null) continue;
      list.add((
        parents: [mpd, period, adaptation, representation],
        base: _base(adaptationBase, representation),
        id: representation.getAttribute('id'),
        bandwidth:
            int.tryParse(representation.getAttribute('bandwidth') ?? '') ?? 0,
        height: int.tryParse(representation.getAttribute('height') ?? '') ?? 0,
        main: _children(
          adaptation,
          'Role',
        ).any((role) => role.getAttribute('value') == 'main'),
      ));
    }
  }
  if (video.isEmpty) {
    throw FormatException(appText('DASH 列表中没有可下载的 MP4 视频轨道'));
  }
  if (hasAudio && audio.isEmpty) {
    throw FormatException(appText('DASH 列表中没有可下载的 MP4 音轨'));
  }
  video.sort((a, b) {
    final height = b.height.compareTo(a.height);
    return height == 0 ? b.bandwidth.compareTo(a.bandwidth) : height;
  });
  audio.sort((a, b) {
    if (a.main != b.main) return a.main ? -1 : 1;
    return b.bandwidth.compareTo(a.bandwidth);
  });
  return (
    video: _segments(video.first, duration, source),
    audio: audio.isEmpty ? null : _segments(audio.first, duration, source),
  );
}

Iterable<XmlElement> _children(XmlElement element, String name) =>
    element.childElements.where((child) => child.name.local == name);

Uri _base(Uri parent, XmlElement element) {
  final value = _children(element, 'BaseURL').firstOrNull?.innerText.trim();
  return value == null || value.isEmpty ? parent : _uri(parent, value);
}

Uri _uri(Uri base, String value) {
  final result = browserWebAddress(base.resolve(value).toString());
  if (result == null) throw FormatException(appText('DASH 分片地址无效'));
  return result;
}

int? _durationUs(String? text) {
  if (text == null) return null;
  final match = RegExp(
    r'^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?$',
  ).firstMatch(text);
  if (match == null) return null;
  final seconds =
      (double.tryParse(match[1] ?? '') ?? 0) * 86400 +
      (double.tryParse(match[2] ?? '') ?? 0) * 3600 +
      (double.tryParse(match[3] ?? '') ?? 0) * 60 +
      (double.tryParse(match[4] ?? '') ?? 0);
  return seconds.isFinite && seconds <= 366 * 86400
      ? (seconds * Duration.microsecondsPerSecond).round()
      : null;
}

List<DashSegment> _segments(_Representation track, int duration, Uri source) {
  final addressing = [
    for (final parent in track.parents)
      for (final child in parent.childElements)
        if (const {
          'SegmentTemplate',
          'SegmentList',
          'SegmentBase',
        }.contains(child.name.local))
          child,
  ];
  final kind = addressing.lastOrNull?.name.local;
  final config = addressing.where((element) => element.name.local == kind);
  if (kind == 'SegmentTemplate')
    return _templateSegments(track, config, duration);
  if (kind == 'SegmentList') {
    final parts = config
        .toList()
        .reversed
        .map((element) => _children(element, 'SegmentURL').toList())
        .firstWhere((parts) => parts.isNotEmpty, orElse: () => []);
    if (parts.isEmpty || parts.length > _maxSegments) {
      throw FormatException(appText('无效的 DASH 分片列表'));
    }
    final init = config
        .toList()
        .reversed
        .expand((element) => _children(element, 'Initialization'))
        .firstOrNull;
    if (init == null) throw FormatException(appText('DASH 列表缺少初始化分片'));
    return [
      (
        uri: _uri(track.base, init.getAttribute('sourceURL') ?? ''),
        initialization: true,
        range: _range(init.getAttribute('range')),
      ),
      for (final part in parts)
        (
          uri: _uri(track.base, part.getAttribute('media') ?? ''),
          initialization: false,
          range: _range(part.getAttribute('mediaRange')),
        ),
    ];
  }
  // SegmentBase ranges index the stand-alone track. Download the complete
  // resource to keep its index and byte offsets intact.
  if (track.base == source || track.base.path.endsWith('/')) {
    throw FormatException(appText('DASH 轨道缺少媒体地址'));
  }
  return [(uri: track.base, initialization: false, range: null)];
}

({int start, int end})? _range(String? value) {
  if (value == null) return null;
  final match = RegExp(r'^(\d{1,16})-(\d{1,16})$').firstMatch(value);
  final start = int.tryParse(match?[1] ?? '');
  final end = int.tryParse(match?[2] ?? '');
  if (start == null || end == null || end < start) {
    throw FormatException(appText('DASH 分片字节范围无效'));
  }
  return (start: start, end: end);
}

List<DashSegment> _templateSegments(
  _Representation track,
  Iterable<XmlElement> templates,
  int duration,
) {
  final attributes = {
    for (final template in templates)
      for (final attr in template.attributes) attr.name.local: attr.value,
  };
  final media = attributes['media'];
  final init = attributes['initialization'];
  final timescale = int.tryParse(attributes['timescale'] ?? '1') ?? 0;
  if (media == null ||
      init == null ||
      timescale <= 0 ||
      timescale > 1000000000) {
    throw FormatException(appText('DASH 分片模板无效'));
  }
  var number = int.tryParse(attributes['startNumber'] ?? '') ?? 1;
  final endNumber = int.tryParse(attributes['endNumber'] ?? '');
  final offset = int.tryParse(attributes['presentationTimeOffset'] ?? '') ?? 0;
  const micros = Duration.microsecondsPerSecond;
  final ticks =
      (duration ~/ micros) * timescale +
      _ceilDivide((duration % micros) * timescale, micros);
  final timeline = templates
      .toList()
      .reversed
      .expand((element) => _children(element, 'SegmentTimeline'))
      .firstOrNull;
  final parts = <DashSegment>[
    (
      uri: _templateUri(track, init, number, 0),
      initialization: true,
      range: null,
    ),
  ];

  void addSegments(int time, int step, int count) {
    if (endNumber != null) count = min(count, endNumber - number + 1);
    if (step <= 0 || count < 0 || count > _maxSegments - parts.length) {
      throw FormatException(appText('DASH 分片数量或时间轴无效'));
    }
    for (var index = 0; index < count; index++) {
      parts.add((
        uri: _templateUri(track, media, number++, time),
        initialization: false,
        range: null,
      ));
      time += step;
    }
  }

  if (timeline == null) {
    final step = int.tryParse(attributes['duration'] ?? '') ?? 0;
    if (step <= 0 || (ticks <= 0 && endNumber == null)) {
      throw FormatException(appText('DASH 列表缺少视频时长'));
    }
    addSegments(
      0,
      step,
      ticks > 0 ? _ceilDivide(ticks, step) : endNumber! - number + 1,
    );
  } else {
    final entries = _children(timeline, 'S').toList();
    var time = 0;
    for (final (index, entry) in entries.indexed) {
      if (endNumber != null && number > endNumber) break;
      time = int.tryParse(entry.getAttribute('t') ?? '') ?? time;
      final step = int.tryParse(entry.getAttribute('d') ?? '') ?? 0;
      final repeat = int.tryParse(entry.getAttribute('r') ?? '0') ?? -2;
      if (step <= 0 || repeat < -1) {
        throw FormatException(appText('DASH 分片时间轴无效'));
      }
      final nextTime = index + 1 < entries.length
          ? int.tryParse(entries[index + 1].getAttribute('t') ?? '')
          : (ticks > 0 ? offset + ticks : null);
      final count = repeat >= 0
          ? repeat + 1
          : nextTime != null
          ? _ceilDivide(nextTime - time, step)
          : endNumber == null
          ? -1
          : endNumber - number + 1;
      addSegments(time, step, count);
      time += count * step;
    }
  }
  if (parts.length == 1) throw FormatException(appText('DASH 列表没有媒体分片'));
  return parts;
}

int _ceilDivide(int value, int divisor) =>
    value <= 0 ? value ~/ divisor : 1 + (value - 1) ~/ divisor;

Uri _templateUri(_Representation track, String pattern, int number, int time) {
  final path = pattern.replaceAllMapped(RegExp(r'\$\$|\$([^$]+)\$'), (match) {
    if (match[0] == r'$$') return r'$';
    final token = RegExp(
      r'^(RepresentationID|Number|Time|Bandwidth)(?:%0(\d{1,2})d)?$',
    ).firstMatch(match[1]!);
    final value = switch (token?[1]) {
      'RepresentationID' => track.id,
      'Number' => '$number',
      'Time' => '$time',
      'Bandwidth' => track.bandwidth.toString(),
      _ => null,
    };
    if (value == null) throw FormatException(appText('DASH 分片模板变量无效'));
    return value.padLeft(int.tryParse(token?[2] ?? '') ?? 0, '0');
  });
  return _uri(track.base, path);
}
