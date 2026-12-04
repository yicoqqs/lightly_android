import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import 'app_language.dart';
import 'bookmark_store.dart' show withProfileFileWriteLock;

const _maxPlaylistBytes = 4 * 1024 * 1024;
const _playlistTimeout = Duration(seconds: 15);
final _random = Random.secure();
final _sourceIdPattern = RegExp(r'^[0-9a-f]{32}$');
final _metadataSeparator = RegExp(r'^(?:[^",]|"[^"]*")*,');
final _groupTitle = RegExp(r'\bgroup-title="([^"]*)"', caseSensitive: false);
final _tvgName = RegExp(r'\btvg-name="([^"]*)"', caseSensitive: false);

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Uri? liveTvAddress(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

enum LiveTvCheck { playable, unavailable, unverified }

class LiveTvChannel {
  const LiveTvChannel(this.name, this.url, this.group, {this.manual = false});

  final String name;
  final Uri url;
  final String group;
  final bool manual;

  String get displayGroup => group.isEmpty && manual ? appText('手动频道') : group;

  Map<String, Object> toJson() => {
    'name': name,
    'url': url.toString(),
    'group': group,
    if (manual) 'manual': true,
  };
}

class LiveTvPlaylist {
  LiveTvPlaylist({
    required this.name,
    required List<LiveTvChannel> channels,
    this.subscription,
    this.sourceId,
    this.selected = 0,
    this.skipped = 0,
    Map<Uri, LiveTvCheck> checks = const {},
  }) : channels = List.unmodifiable(channels),
       checks = Map.unmodifiable({
         for (final channel in channels)
           if (checks[channel.url] case final status?) channel.url: status,
       });

  final String name;
  final List<LiveTvChannel> channels;
  final Uri? subscription;
  final String? sourceId;
  final int selected;
  final int skipped;
  final Map<Uri, LiveTvCheck> checks;

  LiveTvPlaylist select(int index) => LiveTvPlaylist(
    name: name,
    channels: channels,
    subscription: subscription,
    sourceId: sourceId,
    selected: index,
    skipped: skipped,
    checks: checks,
  );

  LiveTvPlaylist withChecks(Map<Uri, LiveTvCheck> checks) => LiveTvPlaylist(
    name: name,
    channels: channels,
    subscription: subscription,
    sourceId: sourceId,
    selected: selected,
    skipped: skipped,
    checks: checks,
  );

  LiveTvPlaylist updateChannel(int index, LiveTvChannel channel) =>
      LiveTvPlaylist(
        name: name,
        channels: [...channels]..[index] = channel,
        subscription: subscription,
        sourceId: sourceId,
        selected: selected,
        skipped: skipped,
        checks: channels[index].url == channel.url
            ? checks
            : ({...checks}..remove(channel.url)),
      );

  LiveTvPlaylist removeChannels(Set<int> indexes) {
    final remaining = <LiveTvChannel>[];
    var selectedIndex = 0;
    for (final (index, channel) in channels.indexed) {
      if (indexes.contains(index)) continue;
      if (index < selected) selectedIndex++;
      remaining.add(channel);
    }
    return LiveTvPlaylist(
      name: name,
      channels: remaining,
      subscription: subscription,
      sourceId: sourceId,
      selected: remaining.isEmpty
          ? 0
          : selectedIndex.clamp(0, remaining.length - 1),
      skipped: skipped,
      checks: checks,
    );
  }

  LiveTvPlaylist addManualChannel(String name, Uri address) {
    final channels = [...this.channels];
    final existing = channels.indexWhere(
      (item) => item.manual && item.url == address,
    );
    final index = existing >= 0 ? existing : channels.length;
    if (existing >= 0) {
      channels[existing] = LiveTvChannel(
        name,
        address,
        channels[existing].group,
        manual: true,
      );
    } else {
      channels.add(LiveTvChannel(name, address, '', manual: true));
    }
    return LiveTvPlaylist(
      name: this.name,
      channels: channels,
      selected: index,
      checks: {...checks}..remove(address),
    );
  }

  Map<String, Object?> get sourceData => {
    'name': name,
    'channels': channels.map((channel) => channel.toJson()).toList(),
    'subscription': subscription?.toString(),
  };

  Map<String, Object?> get playbackData => {
    'selected': selected,
    if (checks.isNotEmpty)
      'checks': {
        for (final entry in checks.entries)
          entry.key.toString(): entry.value.name,
      },
  };

  Map<String, Object?> toJson() => {
    ...sourceData,
    ...playbackData,
    if (sourceId != null) 'id': sourceId,
  };

  static LiveTvPlaylist fromJson(Object? json) {
    if (json is! Map || json['channels'] is! List) {
      throw const FormatException('Invalid saved M3U playlist');
    }
    final channels = <LiveTvChannel>[];
    for (final entry in json['channels'] as List) {
      if (entry case {
        'name': String name,
        'url': String url,
        'group': String group,
      }) {
        if (liveTvAddress(url) case final address?) {
          channels.add(
            LiveTvChannel(
              name,
              address,
              group,
              manual: entry['manual'] == true,
            ),
          );
        }
      }
    }
    final selected = json['selected'];
    final name = json['name'];
    final subscription = json['subscription'];
    final savedChecks = json['checks'];
    final checks = <Uri, LiveTvCheck>{};
    if (savedChecks is Map) {
      final statuses = LiveTvCheck.values.asNameMap();
      for (final channel in channels) {
        if (statuses[savedChecks[channel.url.toString()]] case final status?) {
          checks[channel.url] = status;
        }
      }
    }
    return LiveTvPlaylist(
      name: name is String && name.isNotEmpty ? name : 'M3U',
      channels: channels,
      subscription: subscription is String ? liveTvAddress(subscription) : null,
      sourceId: switch (json['id']) {
        final String id when _sourceIdPattern.hasMatch(id) => id,
        _ => null,
      },
      selected: selected is int && selected >= 0 && selected < channels.length
          ? selected
          : 0,
      checks: checks,
    );
  }

  static LiveTvPlaylist parse(
    String text, {
    required String name,
    Uri? subscription,
    Uri? base,
  }) {
    if (utf8.encode(text).length > _maxPlaylistBytes) throw _tooLarge();
    final lines = const LineSplitter()
        .convert(text.replaceFirst(RegExp(r'^\uFEFF'), ''))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty || lines.first.startsWith('<')) throw _emptyPlaylist();
    if (lines.any((line) => line.startsWith('#EXT-X-'))) {
      if (subscription == null) {
        throw FormatException(appText('单路 HLS 请通过 URL 地址导入'));
      }
      return LiveTvPlaylist(
        name: name,
        channels: [LiveTvChannel(name, base ?? subscription, '')],
        subscription: subscription,
      );
    }

    final channels = <LiveTvChannel>[];
    final seen = <(String, Uri, String)>{};
    String? pendingName;
    String? pendingGroup;
    var textGroup = '';
    var skipped = 0;
    final extended = lines.first.startsWith('#EXTM3U');
    for (final line in lines) {
      if (line.startsWith('#EXTINF:')) {
        final end = _metadataSeparator.firstMatch(line)?.end;
        final metadata = end == null ? line : line.substring(0, end - 1);
        final label = end == null ? '' : line.substring(end).trim();
        pendingName = label.isEmpty
            ? _tvgName.firstMatch(metadata)?.group(1)
            : label;
        pendingGroup = _groupTitle.firstMatch(metadata)?.group(1)?.trim();
        continue;
      }
      if (line.startsWith('#EXTGRP:')) {
        pendingGroup = line.substring('#EXTGRP:'.length).trim();
        continue;
      }
      if (line.startsWith('#')) continue;

      var address = liveTvAddress(line);
      String? textName;
      if (address == null && !extended) {
        final comma = line.indexOf(',');
        if (comma > 0) {
          textName = line.substring(0, comma).trim();
          final value = line.substring(comma + 1).trim();
          if (value == '#genre#') {
            textGroup = textName;
            continue;
          }
          address = liveTvAddress(value);
        }
      }
      if (address == null &&
          extended &&
          base != null &&
          !RegExp(r'\s').hasMatch(line)) {
        final relative = Uri.tryParse(line);
        if (relative != null && !relative.hasScheme) {
          address = liveTvAddress(base.resolveUri(relative).toString());
        }
      }
      if (address != null) {
        final basename = address.pathSegments.lastOrNull ?? '';
        final fallback = basename.isEmpty ? address.host : basename;
        final title = (pendingName ?? textName ?? '').trim();
        final channelName = title.isEmpty ? fallback : title;
        final group = pendingGroup ?? textGroup;
        if (seen.add((channelName, address, group))) {
          channels.add(LiveTvChannel(channelName, address, group));
        }
      } else {
        skipped++;
      }
      pendingName = null;
      pendingGroup = null;
    }
    if (channels.isEmpty) throw _emptyPlaylist();
    return LiveTvPlaylist(
      name: name,
      channels: channels,
      subscription: subscription,
      skipped: skipped,
    );
  }

  static LiveTvPlaylist fromFile(String name, List<int> bytes) {
    if (bytes.length > _maxPlaylistBytes) throw _tooLarge();
    return parse(_decode(bytes), name: name);
  }

  static Future<LiveTvPlaylist> fromUrl(String value) async {
    final subscription = liveTvAddress(value);
    if (subscription == null) {
      throw FormatException(appText('请输入有效的 HTTP 或 HTTPS 地址'));
    }
    final client = HttpClient()..connectionTimeout = _playlistTimeout;
    try {
      final (body, finalAddress) = await _readUrl(
        client,
        subscription,
      ).timeout(_playlistTimeout);
      final name = subscription.pathSegments.lastOrNull ?? subscription.host;
      return parse(
        _decode(body),
        name: name.isEmpty ? subscription.host : name,
        subscription: subscription,
        base: finalAddress,
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<(Uint8List, Uri)> _readUrl(
    HttpClient client,
    Uri address,
  ) async {
    final request = await client.getUrl(address);
    request.maxRedirects = 5;
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw const HttpException('Could not fetch M3U playlist');
    }
    if (response.contentLength > _maxPlaylistBytes) throw _tooLarge();
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > _maxPlaylistBytes) throw _tooLarge();
      bytes.add(chunk);
    }
    final effective = response.redirects.fold(
      address,
      (previous, redirect) => previous.resolveUri(redirect.location),
    );
    return (bytes.takeBytes(), effective);
  }

  static String _decode(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw FormatException(appText('请使用 UTF-8 编码的清单'));
    }
  }

  static FormatException _tooLarge() =>
      FormatException(appText('清单大小不能超过 4 MB'));

  static FormatException _emptyPlaylist() =>
      FormatException(appText('清单中没有可识别的 HTTP 或 HTTPS 频道'));
}

class LiveTvLibrary {
  LiveTvLibrary({
    List<LiveTvPlaylist> sources = const [],
    LiveTvPlaylist? manual,
    this.activeSource,
  }) : sources = List.unmodifiable(_identifySources(sources)),
       manual = manual ?? _emptyManual;

  static final _emptyManual = LiveTvPlaylist(name: '手动频道', channels: const []);

  static Iterable<LiveTvPlaylist> _identifySources(
    List<LiveTvPlaylist> sources,
  ) sync* {
    final used = sources.map((source) => source.sourceId).nonNulls.toSet();
    for (final source in sources) {
      if (source.sourceId != null) {
        yield source;
        continue;
      }
      final data = jsonEncode(source.sourceData);
      for (var duplicate = 0; ; duplicate++) {
        final digest = const DartSha256().hashSync(
          utf8.encode('$duplicate:$data'),
        );
        final id = _hex(digest.bytes.take(16).toList());
        if (!used.add(id)) continue;
        yield LiveTvPlaylist.fromJson({...source.toJson(), 'id': id});
        break;
      }
    }
  }

  final List<LiveTvPlaylist> sources;
  final LiveTvPlaylist manual;
  final int? activeSource;

  LiveTvPlaylist get current =>
      activeSource == null ? manual : sources[activeSource!];

  String? get activeId => current.sourceId;

  LiveTvLibrary selectSource(int? index) =>
      LiveTvLibrary(sources: sources, manual: manual, activeSource: index);

  LiveTvLibrary updateCurrent(LiveTvPlaylist playlist) => activeSource == null
      ? LiveTvLibrary(sources: sources, manual: playlist)
      : _updateSource(activeSource!, playlist);

  LiveTvLibrary _updateSource(int index, LiveTvPlaylist playlist) =>
      LiveTvLibrary(
        sources: [...sources]..[index] = playlist,
        manual: manual,
        activeSource: activeSource,
      );

  LiveTvLibrary removeSource(int index) {
    final remaining = [...sources]..removeAt(index);
    final active = activeSource;
    return LiveTvLibrary(
      sources: remaining,
      manual: manual,
      activeSource: active == null || remaining.isEmpty
          ? null
          : active == index
          ? min(index, remaining.length - 1)
          : active > index
          ? active - 1
          : active,
    );
  }

  LiveTvLibrary importSource(LiveTvPlaylist playlist) {
    final names = sources.map((source) => source.name).toSet();
    var name = playlist.name;
    for (var number = 2; names.contains(name); number++) {
      name = '${playlist.name} ($number)';
    }
    return LiveTvLibrary(
      sources: [
        ...sources,
        LiveTvPlaylist(
          name: name,
          channels: playlist.channels,
          subscription: playlist.subscription,
          sourceId: _hex(List.generate(16, (_) => _random.nextInt(256))),
          skipped: playlist.skipped,
        ),
      ],
      manual: manual,
      activeSource: sources.length,
    );
  }

  LiveTvLibrary refreshSource(int index, LiveTvPlaylist playlist) {
    final previous = sources[index];
    var selected = 0;
    if (previous.channels.isNotEmpty) {
      final current = previous.channels[previous.selected];
      final match = playlist.channels.indexWhere(
        (channel) =>
            channel.name == current.name && channel.group == current.group,
      );
      if (match >= 0) selected = match;
    }
    return _updateSource(
      index,
      LiveTvPlaylist(
        name: previous.name,
        channels: playlist.channels,
        subscription: previous.subscription,
        sourceId: previous.sourceId,
        selected: selected,
        skipped: playlist.skipped,
      ),
    );
  }

  static LiveTvLibrary read(File? file) {
    if (file == null || !file.existsSync()) return LiveTvLibrary();
    final json = jsonDecode(file.readAsStringSync());
    if (json case {'sources': List sources, 'manual': final manual}) {
      final active = json['activeSource'];
      return LiveTvLibrary(
        sources: sources.map(LiveTvPlaylist.fromJson).toList(),
        manual: LiveTvPlaylist.fromJson(manual),
        activeSource: active is int && active >= 0 && active < sources.length
            ? active
            : active != null && sources.isNotEmpty
            ? 0
            : null,
      );
    }
    final legacy = LiveTvPlaylist.fromJson(json);
    final selected = legacy.channels.elementAtOrNull(legacy.selected);
    final imported = legacy.channels
        .where((channel) => !channel.manual)
        .toList();
    final manual = legacy.channels.where((channel) => channel.manual).toList();
    final hasSource =
        imported.isNotEmpty || manual.isEmpty || legacy.subscription != null;
    final importedIndex = selected == null ? -1 : imported.indexOf(selected);
    final manualIndex = selected == null ? -1 : manual.indexOf(selected);
    return LiveTvLibrary(
      sources: [
        if (hasSource)
          LiveTvPlaylist(
            name: legacy.name,
            channels: imported,
            subscription: legacy.subscription,
            selected: importedIndex < 0 ? 0 : importedIndex,
            checks: legacy.checks,
          ),
      ],
      manual: LiveTvPlaylist(
        name: _emptyManual.name,
        channels: manual,
        selected: manualIndex < 0 ? 0 : manualIndex,
        checks: legacy.checks,
      ),
      activeSource: hasSource && selected?.manual != true ? 0 : null,
    );
  }

  Map<String, Object?> toJson() => {
    'sources': sources.map((source) => source.toJson()).toList(),
    'manual': manual.toJson(),
    'activeSource': activeSource,
  };

  bool sameData(LiveTvLibrary other) =>
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  void save(File? file) {
    if (file == null) return;
    withProfileFileWriteLock(file, () {
      final temporary = File('${file.path}.tmp');
      temporary.writeAsStringSync(jsonEncode(toJson()), flush: true);
      temporary.renameSync(file.path);
    });
  }
}

/// Source fields are browser settings so older clients can carry them through
/// sync. The local state field is excluded from the encrypted sync snapshot.
class LiveTvProfile {
  LiveTvProfile(Directory directory)
    : preferences = File('${directory.path}/browser-settings.json'),
      legacy = File('${directory.path}/live-tv.json');

  static const sourcePrefix = 'liveTvSource:';
  static const localStateField = 'liveTvLocalState';

  final File preferences;
  final File legacy;

  static void validateSourceField(String key, Object? value) {
    if (!_sourceIdPattern.hasMatch(key.substring(sourcePrefix.length)) ||
        value is! Map ||
        value['name'] is! String ||
        (value['subscription'] != null &&
            (value['subscription'] is! String ||
                liveTvAddress(value['subscription'] as String) == null)) ||
        value['channels'] is! List ||
        !(value['channels'] as List).every(
          (channel) =>
              channel is Map &&
              channel['name'] is String &&
              channel['group'] is String &&
              channel['url'] is String &&
              liveTvAddress(channel['url'] as String) != null,
        )) {
      throw const FormatException('Invalid synced live TV source');
    }
  }

  LiveTvLibrary read() {
    migrate();
    return _decode(_readPreferences());
  }

  Map<String, Object?>? localStateAfterReset() {
    try {
      final local = _readPreferences()[localStateField];
      final manual = local is Map && local['manual'] is Map
          ? LiveTvPlaylist.fromJson(local['manual'])
          : LiveTvLibrary.read(legacy).manual;
      if (manual.channels.isNotEmpty) return {'manual': manual.toJson()};
    } on FormatException {
      // A damaged profile should not prevent disconnecting.
    } on TypeError {
      // A damaged profile should not prevent disconnecting.
    }
    return null;
  }

  void migrate() {
    if (!legacy.existsSync() ||
        _readPreferences().containsKey(localStateField)) {
      return;
    }
    withProfileFileWriteLock(preferences, () {
      final data = _readPreferences();
      if (data.containsKey(localStateField) || !legacy.existsSync()) return;
      final library = LiveTvLibrary.read(legacy);
      // A previously installed client may already have received source fields.
      final received = _decode(data);
      final sources = {
        for (final source in library.sources) source.sourceId!: source,
        for (final source in received.sources) source.sourceId!: source,
      };
      final ordered = sources.values.toList();
      final selectedId =
          library.activeId ??
          (library.manual.channels.isEmpty ? received.activeId : null);
      final index = ordered.indexWhere(
        (source) => source.sourceId == selectedId,
      );
      final migrated = LiveTvLibrary(
        sources: ordered,
        manual: library.manual,
        activeSource: index >= 0 ? index : null,
      );
      _write(data, migrated);
    });
  }

  void save(LiveTvLibrary before, LiveTvLibrary after) {
    withProfileFileWriteLock(preferences, () {
      final data = _readPreferences();
      final actual = _decode(data);
      final expected = {
        for (final source in before.sources) source.sourceId: source,
      };
      if (jsonEncode(actual.manual.sourceData) !=
              jsonEncode(before.manual.sourceData) ||
          actual.sources.length != expected.length ||
          actual.sources.any(
            (source) =>
                jsonEncode(source.sourceData) !=
                jsonEncode(expected[source.sourceId]?.sourceData),
          )) {
        throw const LiveTvSourcesChanged();
      }
      _write(data, after);
    });
  }

  Map<String, dynamic> _readPreferences() {
    try {
      return Map<String, dynamic>.from(
        jsonDecode(preferences.readAsStringSync()) as Map,
      );
    } on PathNotFoundException {
      return {};
    }
  }

  static LiveTvLibrary _decode(Map<String, dynamic> data) {
    final local = data[localStateField];
    final state = local is Map ? local : const {};
    final order = state['order'];
    final playback = state['playback'];
    final byId = <String, LiveTvPlaylist>{};
    for (final entry in data.entries) {
      if (!entry.key.startsWith(sourcePrefix)) continue;
      validateSourceField(entry.key, entry.value);
      final id = entry.key.substring(sourcePrefix.length);
      final localPlayback = playback is Map ? playback[id] : null;
      var source = LiveTvPlaylist.fromJson({
        ...(entry.value as Map),
        if (localPlayback is Map) ...{
          'selected': localPlayback['selected'],
          'checks': localPlayback['checks'],
        },
        'id': id,
      });
      if (localPlayback is Map &&
          localPlayback['url'] is String &&
          source.channels.elementAtOrNull(source.selected)?.url.toString() !=
              localPlayback['url']) {
        final index = source.channels.indexWhere(
          (channel) => channel.url.toString() == localPlayback['url'],
        );
        source = source.select(max(0, index));
      }
      byId[id] = source;
    }
    final sources = [
      for (final id in {
        if (order is List) ...order.whereType<String>(),
        ...byId.keys,
      })
        if (byId[id] case final source?) source,
    ];
    final manual = state['manual'] is Map
        ? LiveTvPlaylist.fromJson(state['manual'])
        : LiveTvLibrary._emptyManual;
    final active = state['active'];
    final index = sources.indexWhere((source) => source.sourceId == active);
    return LiveTvLibrary(
      sources: sources,
      manual: manual,
      activeSource: index >= 0
          ? index
          : sources.isEmpty || (active == null && manual.channels.isNotEmpty)
          ? null
          : 0,
    );
  }

  void _write(Map<String, dynamic> data, LiveTvLibrary library) {
    data.removeWhere((key, _) => key.startsWith(sourcePrefix));
    for (final source in library.sources) {
      data['$sourcePrefix${source.sourceId}'] = source.sourceData;
    }
    data[localStateField] = {
      'manual': library.manual.toJson(),
      'active': library.activeId,
      'order': library.sources.map((source) => source.sourceId).toList(),
      'playback': {
        for (final source in library.sources)
          source.sourceId!: {
            ...source.playbackData,
            if (source.channels.isNotEmpty)
              'url': source.channels[source.selected].url.toString(),
          },
      },
    };
    final temp = File('${preferences.path}.$pid.tmp');
    temp.writeAsStringSync(jsonEncode(data), flush: true);
    temp.renameSync(preferences.path);
  }
}

class LiveTvSourcesChanged implements Exception {
  const LiveTvSourcesChanged();
}
