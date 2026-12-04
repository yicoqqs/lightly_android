import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'app_language.dart';
import 'browser_sync.dart';
import 'cast_dialog.dart';
import 'dlna_cast.dart';
import 'live_tv_playlist.dart';

const liveTvPlaylistChannel = MethodChannel('clear_download/live_tv_playlist');

enum _ScanState { idle, pending, completed }

enum _CheckResult { playable, missing, decoderBusy, unverified }

const _checkLimit = 4;

class LiveTvPage extends StatefulWidget {
  const LiveTvPage({super.key, this.file, this.sync});

  final File? file;
  final BrowserSync? sync;

  @override
  State<LiveTvPage> createState() => _LiveTvPageState();
}

class _LiveTvPageState extends State<LiveTvPage> {
  var _library = LiveTvLibrary();
  late final _profile = widget.sync == null
      ? null
      : LiveTvProfile(widget.sync!.directory);
  (int, int)? _syncRevision;
  var _reloadAfterPlayback = false;
  LiveTvPlaylist get _playlist => _library.current;
  Set<int>? _checked;
  String? _group;
  var _query = '';
  var _searchReset = 0;
  var _playing = false;
  List<int> _playerChannels = const [];
  var _loadFailed = false;
  final _checks = <Uri, LiveTvCheck>{};
  final _rechecks = <Uri, _CheckResult>{};
  var _extendedChecks = false;
  var _scanState = _ScanState.idle;
  var _checking = false;
  var _scan = 0;

  @override
  void initState() {
    super.initState();
    try {
      _library = _profile?.read() ?? LiveTvLibrary.read(widget.file);
      _loadChecks(_playlist.checks);
    } on Exception {
      _loadFailed = true;
    }
    if (widget.sync case final sync?) {
      _syncRevision = (sync.appliedDataRevision, sync.localDataRevision);
      sync.addListener(_syncChanged);
    }
    liveTvPlaylistChannel.setMethodCallHandler(_handlePlayer);
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_syncChanged);
    if (_checking) unawaited(_cancelPlatformChecks());
    liveTvPlaylistChannel.setMethodCallHandler(null);
    super.dispose();
  }

  void _syncChanged() {
    final sync = widget.sync!;
    final revision = (sync.appliedDataRevision, sync.localDataRevision);
    if (revision == _syncRevision) return;
    _syncRevision = revision;
    _reloadProfile();
  }

  void _reloadProfile() {
    if (_playing) {
      _reloadAfterPlayback = true;
      return;
    }
    try {
      final updated = _profile?.read();
      if (updated == null || updated.sameData(_library)) return;
      _pauseChecks();
      _applyLibrary(updated);
    } on Exception {
      _message(appText('无法读取保存的直播清单'));
    }
  }

  bool _persist(LiveTvLibrary updated) {
    try {
      if (_profile case final profile?) {
        profile.save(_library, updated);
      } else {
        updated.save(widget.file);
      }
      return true;
    } on LiveTvSourcesChanged {
      _reloadProfile();
      _message(appText('直播源已更新，请重试'));
    } on Exception {
      _message(appText('无法保存直播清单'));
    }
    return false;
  }

  void _loadChecks(Map<Uri, LiveTvCheck> checks) {
    _checks
      ..clear()
      ..addAll(checks);
    _rechecks.clear();
    _scanState = checks.isEmpty ? _ScanState.idle : _ScanState.completed;
  }

  Future<_CheckResult> _check(Uri url, {required bool quick}) async {
    try {
      final status = await androidDownloads.invokeMethod<String>(
        'checkLiveTv',
        {'source': url.toString(), 'quick': quick},
      );
      return switch (status) {
        'playable' => _CheckResult.playable,
        'missing' => _CheckResult.missing,
        'decoderBusy' => _CheckResult.decoderBusy,
        _ => _CheckResult.unverified,
      };
    } on PlatformException {
      return _CheckResult.unverified;
    } on MissingPluginException {
      return _CheckResult.unverified;
    }
  }

  Future<void> _cancelPlatformChecks() async {
    try {
      await androidDownloads.invokeMethod<void>('cancelLiveTvChecks');
    } on PlatformException {
      // The player also has a timeout for abandoned checks.
    } on MissingPluginException {
      // No native player is running.
    }
  }

  void _pauseChecks() {
    if (!_checking) return;
    setState(() {
      _scan++;
      _checking = false;
    });
    unawaited(_cancelPlatformChecks());
  }

  void _startChecks({bool retry = false}) {
    if (_checking || _playing || _checked != null) return;
    setState(() {
      _scanState = _ScanState.pending;
      _extendedChecks = retry;
      _rechecks.clear();
      if (retry) {
        _checks.removeWhere((_, status) => status == LiveTvCheck.unverified);
      } else {
        _checks.clear();
        _group = null;
      }
    });
    unawaited(_checkChannels());
  }

  Future<void> _checkChannels() async {
    final playlist = _playlist;
    if (_scanState != _ScanState.pending ||
        _checking ||
        _playing ||
        _checked != null) {
      return;
    }
    final urls = {for (final channel in playlist.channels) channel.url};
    final pending = urls
        .where(
          (url) => !_checks.containsKey(url) && !_rechecks.containsKey(url),
        )
        .toList();
    final scan = ++_scan;
    bool current() => mounted && scan == _scan;
    if (pending.isNotEmpty || urls.any(_rechecks.containsKey)) {
      setState(() => _checking = true);
      Future<void> runChecks(
        List<Uri> addresses,
        int limit, {
        _CheckResult? confirming,
      }) async {
        final queue = addresses.iterator;
        Future<void> worker() async {
          while (current() && queue.moveNext()) {
            final url = queue.current;
            final status = await _check(
              url,
              quick: !_extendedChecks && confirming != _CheckResult.decoderBusy,
            );
            if (!current()) return;
            setState(() {
              if (confirming == null &&
                  (status == _CheckResult.missing ||
                      status == _CheckResult.decoderBusy)) {
                _rechecks[url] = status;
                return;
              }
              _rechecks.remove(url);
              _checks[url] = switch (status) {
                _CheckResult.playable => LiveTvCheck.playable,
                _CheckResult.missing when confirming == _CheckResult.missing =>
                  LiveTvCheck.unavailable,
                _ => LiveTvCheck.unverified,
              };
            });
          }
        }

        await Future.wait([
          for (var slot = 0; slot < limit && slot < addresses.length; slot++)
            worker(),
        ]);
      }

      await runChecks(pending, _checkLimit);
      await runChecks(
        urls.where((url) => _rechecks[url] == _CheckResult.missing).toList(),
        _checkLimit,
        confirming: _CheckResult.missing,
      );
      await runChecks(
        urls
            .where((url) => _rechecks[url] == _CheckResult.decoderBusy)
            .toList(),
        1,
        confirming: _CheckResult.decoderBusy,
      );
      if (!current()) return;
    }
    setState(() {
      _checking = false;
      _scanState = _ScanState.completed;
    });
    final invalid = {
      for (final (index, channel) in playlist.channels.indexed)
        if (_checks[channel.url] == LiveTvCheck.unavailable) index,
    };
    final checked = _playlist.withChecks(_checks);
    final saved = _savePlaylist(
      invalid.isEmpty ? checked : checked.removeChannels(invalid),
    );
    if (saved && invalid.isNotEmpty) {
      _message(appText('已删除 {0} 个失效频道', [invalid.length]));
    }
  }

  bool _showsChannel(LiveTvChannel channel) =>
      _scanState == _ScanState.idle ||
      _checks[channel.url] == LiveTvCheck.playable ||
      (_scanState == _ScanState.completed && !_checks.containsKey(channel.url));

  void _selectChannel(LiveTvChannel channel) {
    final playlist = _playlist;
    if (_playing) return;
    final index = playlist.channels.indexOf(channel);
    if (index < 0 || playlist.selected == index) return;
    _savePlaylist(playlist.select(index));
  }

  Future<void> _editChannel(LiveTvChannel channel) async {
    _pauseChecks();
    try {
      final edited = await showDialog<LiveTvChannel>(
        context: context,
        builder: (_) => _ChannelDialog(channel: channel),
      );
      final playlist = _playlist;
      if (!mounted || edited == null) return;
      final index = playlist.channels.indexOf(channel);
      if (index < 0) return;
      final updated = playlist.updateChannel(index, edited);
      final library = _library.updateCurrent(updated);
      if (!_persist(library)) return;
      setState(() {
        _library = library;
        if (edited.url != channel.url) {
          _checks.remove(edited.url);
          _rechecks.remove(edited.url);
        }
        if (_group != null &&
            !updated.channels.any(
              (item) => _showsChannel(item) && item.displayGroup == _group,
            )) {
          _group = null;
        }
      });
      _message(appText('频道已保存'));
    } on FileSystemException {
      if (mounted) _message(appText('无法保存直播清单'));
    } finally {
      if (mounted) unawaited(_checkChannels());
    }
  }

  Future<Object?> _handlePlayer(MethodCall call) async {
    final playlist = _playlist;
    if (!_playing || playlist.channels.isEmpty) return null;
    final args = (call.arguments as Map?) ?? const {};
    if (call.method == 'playbackFailed') {
      final source = args['source'];
      final channel = playlist.channels[playlist.selected];
      if (source == channel.url.toString()) {
        final updated = playlist.withChecks({
          ...playlist.checks,
          channel.url: LiveTvCheck.unverified,
        });
        setState(() {
          _checks[channel.url] = LiveTvCheck.unverified;
          _rechecks.remove(channel.url);
          if (_scanState == _ScanState.idle) _scanState = _ScanState.completed;
        });
        _savePlaylist(updated);
      }
      return null;
    }
    final playable = _playerChannels;
    final current = playable.indexOf(playlist.selected);
    if (current < 0) return null;
    final next = switch (call.method) {
      'previous' => current - 1,
      'next' => current + 1,
      'select' => args['index'],
      _ => null,
    };
    final nextIndex = next is int && next >= 0 && next < playable.length
        ? next
        : null;
    final index = nextIndex ?? current;
    final channel = playlist.channels[playable[index]];
    if (index != current) {
      setState(() {
        _library = _library.updateCurrent(playlist.select(playable[index]));
      });
    }
    return {
      if (call.method == 'list')
        'names': playable
            .map((index) => playlist.channels[index].name)
            .toList(),
      'currentIndex': index,
      'previous': index > 0,
      'next': index + 1 < playable.length,
      if (nextIndex != null)
        'media': {'path': channel.url.toString(), 'title': channel.name},
    };
  }

  Future<void> _play(LiveTvChannel channel, {bool cast = false}) async {
    final playlist = _playlist;
    if (_playing) return;
    final index = playlist.channels.indexOf(channel);
    if (index < 0) return;
    setState(() {
      _playing = true;
      _library = _library.updateCurrent(playlist.select(index));
      _playerChannels = [
        for (final (position, channel) in playlist.channels.indexed)
          if (position == index || _showsChannel(channel)) position,
      ];
    });
    _pauseChecks();
    try {
      if (cast) {
        if (!_persist(_library)) return;
        await _castChannel(channel);
        return;
      }
      var playing = true;
      while (mounted) {
        final current = _playlist;
        final channel = current.channels[current.selected];
        final playback = await androidDownloads
            .invokeMapMethod<String, Object?>('playLiveTv', {
              'source': channel.url.toString(),
              'title': channel.name,
              if (!playing) 'playing': false,
            });
        if (!mounted) return;
        final updated = _playlist;
        if (!_persist(_library)) return;
        if (playback?['cast'] != true ||
            await _castChannel(updated.channels[updated.selected])) {
          return;
        }
        playing = playback?['playing'] != false;
      }
    } on PlatformException {
      if (mounted) _message(appText('无法打开此频道'));
    } on MissingPluginException {
      if (mounted) _message(appText('无法打开此频道'));
    } on FileSystemException {
      if (mounted) _message(appText('无法保存直播清单'));
    } finally {
      if (mounted) {
        setState(() => _playing = false);
        if (_reloadAfterPlayback) {
          _reloadAfterPlayback = false;
          _reloadProfile();
        }
        unawaited(_checkChannels());
      }
    }
  }

  Future<bool> _castChannel(LiveTvChannel channel) async {
    final playlist = _playlist;
    final positions = _playerChannels;
    final channels = [
      for (final position in positions)
        (
          media: playlist.channels[position].url.toString(),
          title: playlist.channels[position].name,
          group: playlist.channels[position].displayGroup,
        ),
    ];
    final current = positions.indexOf(playlist.selected);
    CastSession? started;
    await showAndroidCast(
      context,
      media: channel.url.toString(),
      title: channel.name,
      position: null,
      live: true,
      liveSelection: current < 0 ? null : (channels: channels, index: current),
      onStarted: () async {
        started = CastManager.instance.session;
      },
    );
    final selected = started?.liveChannelIndex;
    if (mounted &&
        selected != null &&
        positions[selected] != _playlist.selected) {
      _savePlaylist(_playlist.select(positions[selected]));
    }
    return started?.active == true;
  }

  Future<void> _openSettings() async {
    if (_playing) return;
    _pauseChecks();
    final play = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _LiveTvSettings(
          initialLibrary: _library,
          file: widget.file,
          sync: widget.sync,
          profile: _profile,
          onSaved: (updated) {
            if (mounted) _applyLibrary(updated);
          },
        ),
      ),
    );
    if (!mounted) return;
    final channel = _playlist.channels.elementAtOrNull(_playlist.selected);
    if (play == true && channel != null) {
      await _play(channel);
    } else {
      unawaited(_checkChannels());
    }
  }

  void _applyLibrary(LiveTvLibrary library) {
    final changed = !identical(_playlist, library.current);
    setState(() {
      _library = library;
      _loadFailed = false;
      if (changed) {
        _loadChecks(_playlist.checks);
        _group = null;
        _query = '';
        _searchReset++;
      }
    });
  }

  Future<void> _switchSource() async {
    final library = _library;
    final selection = await showModalBottomSheet<({String? source})>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.65,
          ),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  appText('切换直播源'),
                  style: Theme.of(sheetContext).textTheme.titleLarge,
                ),
              ),
              for (final (index, source) in library.sources.indexed)
                _sourceOption(sheetContext, library, index, source),
              if (_showManualSource)
                _sourceOption(sheetContext, library, null, library.manual),
            ],
          ),
        ),
      ),
    );
    if (!mounted ||
        selection == null ||
        selection.source == _library.activeId) {
      return;
    }
    final id = selection.source;
    final index = _library.sources.indexWhere(
      (source) => source.sourceId == id,
    );
    if (id != null && index < 0) return;
    final updated = _library.selectSource(id == null ? null : index);
    if (!_persist(updated)) return;
    _pauseChecks();
    _applyLibrary(updated);
  }

  bool get _showManualSource =>
      _library.manual.channels.isNotEmpty || _library.activeSource == null;

  Widget _sourceOption(
    BuildContext context,
    LiveTvLibrary library,
    int? index,
    LiveTvPlaylist source,
  ) {
    final selected = library.activeSource == index;
    return ListTile(
      leading: Icon(
        index == null ? Icons.live_tv_outlined : Icons.playlist_play_rounded,
      ),
      title: Text(
        index == null ? appText('手动频道') : source.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(_sourceDetails(source)),
      selected: selected,
      trailing: selected ? const Icon(Icons.check_rounded) : null,
      onTap: () => Navigator.pop(context, (source: source.sourceId)),
    );
  }

  void _startSelecting() {
    _pauseChecks();
    setState(() => _checked = {});
  }

  void _stopSelecting() {
    setState(() => _checked = null);
    unawaited(_checkChannels());
  }

  Future<void> _deleteChecked() async {
    final playlist = _playlist;
    final checked = _checked;
    if (checked == null || checked.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('删除选中的 {0} 个频道？', [checked.length])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            child: Text(appText('删除')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || !identical(_playlist, playlist)) {
      return;
    }
    if (_removeChannels(checked)) {
      _message(appText('已删除 {0} 个频道', [checked.length]));
      unawaited(_checkChannels());
    }
  }

  bool _removeChannels(Set<int> indexes) =>
      _savePlaylist(_playlist.removeChannels(indexes));

  bool _savePlaylist(LiveTvPlaylist updated) {
    final library = _library.updateCurrent(updated);
    if (!_persist(library)) return false;
    setState(() {
      _library = library;
      _checked = null;
      if (!updated.channels.any(
        (channel) => _showsChannel(channel) && channel.displayGroup == _group,
      )) {
        _group = null;
      }
    });
    return true;
  }

  void _message(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final playlist = _playlist;
    final checked = _checked;
    final hasVisibleChannels = playlist.channels.any(_showsChannel);
    return PopScope<void>(
      canPop: checked == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _checked != null) _stopSelecting();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: checked == null
              ? null
              : IconButton(
                  tooltip: appText('取消'),
                  icon: const Icon(Icons.close_rounded),
                  onPressed: _stopSelecting,
                ),
          title: Text(
            checked == null
                ? appText('电视直播')
                : appText('已选 {0} 项', [checked.length]),
          ),
          actions: [
            if (checked == null) ...[
              if (playlist.channels.isNotEmpty)
                IconButton(
                  tooltip: appText('检测频道'),
                  onPressed: _playing || _checking ? null : _startChecks,
                  icon: const Icon(Icons.fact_check_outlined),
                ),
              if (hasVisibleChannels)
                IconButton(
                  tooltip: appText('批量删除'),
                  onPressed: _playing ? null : _startSelecting,
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
              IconButton(
                tooltip: appText('直播设置'),
                onPressed: _playing ? null : _openSettings,
                icon: const Icon(Icons.settings_outlined),
              ),
            ] else
              TextButton(
                onPressed: checked.isEmpty ? null : _deleteChecked,
                child: Text(appText('删除')),
              ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: Column(
                children: [
                  if (checked == null &&
                      (_library.sources.isNotEmpty ||
                          playlist.channels.isNotEmpty))
                    _sourceSwitcher(playlist),
                  Expanded(
                    child: playlist.channels.isEmpty
                        ? _empty(context)
                        : _channelContent(
                            playlist,
                            checked,
                            hasVisibleChannels,
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sourceSwitcher(LiveTvPlaylist playlist) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
    child: Card(
      child: ListTile(
        leading: const Icon(Icons.playlist_play_rounded),
        title: Text(
          _library.activeSource == null ? appText('手动频道') : playlist.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(appText('{0} 个频道', [playlist.channels.length])),
        trailing: const Icon(Icons.expand_more_rounded),
        onTap: _playing ? null : _switchSource,
      ),
    ),
  );

  Widget _empty(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(28),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.live_tv_outlined,
          size: 62,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 20),
        Text(
          appText(
            _loadFailed
                ? '无法读取保存的直播清单'
                : _library.sources.isEmpty
                ? '还没有直播频道'
                : '此直播源没有频道',
          ),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        Text(appText('导入文件、文本或订阅地址后即可选台。'), textAlign: TextAlign.center),
        const SizedBox(height: 24),
        FilledButton.icon(
          onPressed: _openSettings,
          icon: const Icon(Icons.playlist_add_rounded),
          label: Text(appText('导入 M3U')),
        ),
      ],
    ),
  );

  Widget _channelContent(
    LiveTvPlaylist playlist,
    Set<int>? checked,
    bool hasVisibleChannels,
  ) {
    final finished = playlist.channels
        .where((channel) => _checks.containsKey(channel.url))
        .length;
    final retrying = playlist.channels
        .where((channel) => _rechecks.containsKey(channel.url))
        .length;
    final total = playlist.channels.length;
    final unverified = playlist.channels
        .where((channel) => _checks[channel.url] == LiveTvCheck.unverified)
        .length;
    return Column(
      children: [
        if (_checking) ...[
          LinearProgressIndicator(
            value: (finished * 2 + retrying) / (total * 2),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              finished + retrying == total && retrying > 0
                  ? appText('正在复检 {0} 个频道', [retrying])
                  : appText('正在检测频道 {0}/{1}', [finished + retrying, total]),
            ),
          ),
        ] else if (unverified > 0 && checked == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(child: Text(appText('{0} 个频道暂未验证', [unverified]))),
                TextButton(
                  onPressed: _playing ? null : () => _startChecks(retry: true),
                  child: Text(appText('重新检测')),
                ),
              ],
            ),
          ),
        Expanded(
          child: hasVisibleChannels
              ? _channels(playlist, checked)
              : _checking
              ? const SizedBox.shrink()
              : Center(child: Text(appText('暂未找到可播放的频道'))),
        ),
      ],
    );
  }

  Widget _channels(LiveTvPlaylist playlist, Set<int>? checked) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final visible = playlist.channels.indexed
        .where((entry) => _showsChannel(entry.$2))
        .toList();
    final (selectedIndex, _) = visible.firstWhere(
      (entry) => entry.$1 == playlist.selected,
      orElse: () => visible.first,
    );
    final groups = {
      for (final (_, channel) in visible)
        if (channel.displayGroup.isNotEmpty) channel.displayGroup,
    };
    final query = _query.trim().toLowerCase();
    final matches = [
      for (final (index, channel) in visible)
        if ((_group == null || channel.displayGroup == _group) &&
            (query.isEmpty ||
                channel.name.toLowerCase().contains(query) ||
                channel.displayGroup.toLowerCase().contains(query)))
          (index, channel),
    ];
    final allVisibleChecked =
        checked != null &&
        matches.isNotEmpty &&
        matches.every((entry) => checked.contains(entry.$1));
    return Column(
      children: [
        Padding(
          key: const ValueKey('channel-search'),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            key: ValueKey(_searchReset),
            decoration: InputDecoration(
              hintText: appText('搜索频道'),
              prefixIcon: const Icon(Icons.search_rounded),
              isDense: true,
            ),
            onChanged: (value) => setState(() => _query = value),
          ),
        ),
        if (groups.isNotEmpty)
          SingleChildScrollView(
            key: ValueKey(_searchReset),
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Row(
              children: [
                for (final group in [null, ...groups])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(group ?? appText('全部频道')),
                      selected: _group == group,
                      onSelected: (_) => setState(() => _group = group),
                    ),
                  ),
              ],
            ),
          ),
        if (checked != null && matches.isNotEmpty)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 16),
              child: TextButton.icon(
                icon: Icon(
                  allVisibleChecked ? Icons.deselect : Icons.select_all,
                ),
                label: Text(appText(allVisibleChecked ? '取消全选当前列表' : '全选当前列表')),
                onPressed: () => setState(() {
                  final visible = matches.map((entry) => entry.$1);
                  if (allVisibleChecked) {
                    checked.removeAll(visible);
                  } else {
                    checked.addAll(visible);
                  }
                }),
              ),
            ),
          ),
        Expanded(
          child: matches.isEmpty
              ? Center(child: Text(appText('没有找到匹配的频道')))
              : ListView.builder(
                  key: ValueKey(_searchReset),
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  itemCount: matches.length,
                  itemBuilder: (context, row) {
                    final (index, channel) = matches[row];
                    final selected = checked == null && index == selectedIndex;
                    final last = row == matches.length - 1;
                    final title = Text(
                      channel.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: colors.onSurface,
                        fontWeight: selected ? FontWeight.w600 : null,
                      ),
                    );
                    final subtitle =
                        channel.displayGroup.isEmpty || _group != null
                        ? null
                        : Text(
                            channel.displayGroup,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          );
                    return Material(
                      color: selected
                          ? Color.alphaBlend(
                              colors.primaryContainer.withValues(alpha: .55),
                              colors.surface,
                            )
                          : colors.surface,
                      borderRadius: BorderRadius.vertical(
                        top: row == 0 ? const Radius.circular(18) : Radius.zero,
                        bottom: last ? const Radius.circular(18) : Radius.zero,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          if (checked != null)
                            CheckboxListTile(
                              controlAffinity: ListTileControlAffinity.leading,
                              title: title,
                              subtitle: subtitle,
                              value: checked.contains(index),
                              onChanged: (value) => setState(() {
                                if (value == true) {
                                  checked.add(index);
                                } else {
                                  checked.remove(index);
                                }
                              }),
                            )
                          else
                            _channelRow(
                              colors,
                              channel,
                              title,
                              subtitle,
                              selected: selected,
                            ),
                          if (!last)
                            Divider(
                              height: 1,
                              indent: 16,
                              endIndent: 16,
                              color: colors.outlineVariant,
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _channelRow(
    ColorScheme colors,
    LiveTvChannel channel,
    Widget title,
    Widget? subtitle, {
    required bool selected,
  }) => Row(
    children: [
      Expanded(
        child: Semantics(
          selected: selected,
          child: InkWell(
            onTap: _playing ? null : () => _selectChannel(channel),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    title,
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      subtitle,
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      IconButton(
        tooltip: appText('投屏 {0}', [channel.name]),
        icon: const Icon(Icons.cast),
        iconSize: 21,
        color: colors.onSurfaceVariant,
        onPressed: _playing ? null : () => _play(channel, cast: true),
      ),
      IconButton.filledTonal(
        tooltip: appText('播放 {0}', [channel.name]),
        iconSize: 22,
        icon: const Icon(Icons.play_arrow_rounded),
        style: IconButton.styleFrom(
          backgroundColor: selected
              ? colors.primary
              : colors.surfaceContainerHigh,
          foregroundColor: selected ? colors.onPrimary : colors.onSurface,
        ),
        onPressed: _playing ? null : () => _play(channel),
      ),
      IconButton(
        tooltip: appText('编辑 {0}', [channel.name]),
        icon: const Icon(Icons.edit_outlined),
        iconSize: 21,
        color: colors.onSurfaceVariant,
        onPressed: _playing ? null : () => _editChannel(channel),
      ),
      const SizedBox(width: 4),
    ],
  );
}

enum _ImportMode { file, text, url }

String _sourceDetails(LiveTvPlaylist source) {
  final count = appText('{0} 个频道', [source.channels.length]);
  final host = source.subscription?.host;
  return host == null ? count : '$count · $host';
}

class _LiveTvSettings extends StatefulWidget {
  const _LiveTvSettings({
    required this.initialLibrary,
    required this.onSaved,
    this.file,
    this.sync,
    this.profile,
  });

  final LiveTvLibrary initialLibrary;
  final ValueChanged<LiveTvLibrary> onSaved;
  final File? file;
  final BrowserSync? sync;
  final LiveTvProfile? profile;

  @override
  State<_LiveTvSettings> createState() => _LiveTvSettingsState();
}

class _LiveTvSettingsState extends State<_LiveTvSettings> {
  final _url = TextEditingController();
  final _text = TextEditingController();
  late var _library = widget.initialLibrary;
  var _mode = _ImportMode.url;
  var _busy = false;
  String? _error;
  (int, int)? _syncRevision;

  @override
  void initState() {
    super.initState();
    if (widget.sync case final sync?) {
      _syncRevision = (sync.appliedDataRevision, sync.localDataRevision);
      sync.addListener(_syncChanged);
    }
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_syncChanged);
    _url.dispose();
    _text.dispose();
    super.dispose();
  }

  void _syncChanged() {
    final sync = widget.sync!;
    final revision = (sync.appliedDataRevision, sync.localDataRevision);
    if (revision == _syncRevision) return;
    _syncRevision = revision;
    _reloadProfile();
  }

  void _reloadProfile() {
    try {
      final updated = widget.profile?.read();
      if (updated != null && !updated.sameData(_library)) {
        setState(() => _library = updated);
      }
    } on Exception {
      _message(appText('无法读取保存的直播清单'));
    }
  }

  Future<LiveTvPlaylist?> _pick() async {
    final result = await androidDownloads.invokeMapMethod<String, Object?>(
      'pickLiveTvPlaylist',
    );
    if (result == null) return null;
    return LiveTvPlaylist.fromFile(
      result['name'] as String,
      (result['bytes'] as List).cast<int>(),
    );
  }

  Future<void> _import([LiveTvPlaylist? refresh]) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final playlist = refresh != null
          ? await LiveTvPlaylist.fromUrl(refresh.subscription!.toString())
          : switch (_mode) {
              _ImportMode.file => await _pick(),
              _ImportMode.text => LiveTvPlaylist.parse(
                _text.text,
                name: appText('粘贴的清单'),
              ),
              _ImportMode.url => await LiveTvPlaylist.fromUrl(_url.text),
            };
      if (!mounted ||
          playlist == null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final index = refresh == null
          ? null
          : _library.sources.indexWhere(
              (source) => source.sourceId == refresh.sourceId,
            );
      if (index == -1) return;
      if (!_save(
        index == null
            ? _library.importSource(playlist)
            : _library.refreshSource(index, playlist),
      )) {
        return;
      }
      if (refresh == null) {
        if (_mode == _ImportMode.url) _url.clear();
        if (_mode == _ImportMode.text) _text.clear();
      }
      final count = playlist.channels.length;
      _message(
        refresh != null
            ? appText('订阅已刷新，共 {0} 个频道', [count])
            : playlist.skipped == 0
            ? appText('已导入 {0} 个频道', [count])
            : appText('已导入 {0} 个频道，跳过 {1} 条不支持的地址', [count, playlist.skipped]),
      );
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on FileSystemException {
      if (mounted) setState(() => _error = appText('无法保存直播清单'));
    } on Exception {
      if (mounted) setState(() => _error = appText('无法读取直播清单，请检查文件或地址'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addChannel() async {
    final channel = await showDialog<LiveTvChannel>(
      context: context,
      builder: (_) => const _ChannelDialog(),
    );
    if (!mounted ||
        channel == null ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    if (_save(
      _library
          .selectSource(null)
          .updateCurrent(
            _library.manual.addManualChannel(channel.name, channel.url),
          ),
    )) {
      Navigator.pop(context, true);
    }
  }

  Future<void> _deleteSource(LiveTvPlaylist source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('删除直播源「{0}」？', [source.name])),
        content: Text(appText('该来源及其频道会一并移除。同步后，其他设备也会应用此删除。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            child: Text(appText('删除')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final index = _library.sources.indexWhere(
      (entry) => entry.sourceId == source.sourceId,
    );
    if (index >= 0 && _save(_library.removeSource(index))) {
      _message(appText('已删除直播源'));
    }
  }

  bool _save(LiveTvLibrary library) {
    try {
      if (widget.profile case final profile?) {
        profile.save(_library, library);
      } else {
        library.save(widget.file);
      }
    } on LiveTvSourcesChanged {
      _reloadProfile();
      _message(appText('直播源已更新，请重试'));
      return false;
    } on Exception {
      _message(appText('无法保存直播清单'));
      return false;
    }
    setState(() => _library = library);
    widget.onSaved(library);
    return true;
  }

  void _message(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(appText('直播设置'))),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.add_circle_outline_rounded),
                    title: Text(appText('手动添加频道')),
                    subtitle: Text(appText('填写频道名称和播放地址')),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: _busy ? null : _addChannel,
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  appText('导入 M3U'),
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 6),
                Text(appText('每次导入会保存为独立的直播源。')),
                const SizedBox(height: 14),
                SegmentedButton<_ImportMode>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                      value: _ImportMode.url,
                      label: Text(appText('URL 地址')),
                    ),
                    ButtonSegment(
                      value: _ImportMode.file,
                      label: Text(appText('本地文件')),
                    ),
                    ButtonSegment(
                      value: _ImportMode.text,
                      label: Text(appText('粘贴文本')),
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: _busy
                      ? null
                      : (value) => setState(() {
                          _mode = value.single;
                          _error = null;
                        }),
                ),
                const SizedBox(height: 14),
                switch (_mode) {
                  _ImportMode.url => TextField(
                    controller: _url,
                    enabled: !_busy,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      labelText: appText('订阅地址'),
                      hintText: 'https://example.com/tv.m3u',
                    ),
                    onSubmitted: (_) => _import(),
                  ),
                  _ImportMode.text => TextField(
                    controller: _text,
                    enabled: !_busy,
                    minLines: 5,
                    maxLines: 9,
                    decoration: InputDecoration(
                      labelText: appText('M3U 清单内容'),
                      hintText: '#EXTM3U',
                    ),
                  ),
                  _ImportMode.file => Text(
                    appText('选择 .m3u、.m3u8 或 .txt 清单文件。'),
                  ),
                },
                if (_error case final error?) ...[
                  const SizedBox(height: 12),
                  Text(error, style: TextStyle(color: colors.error)),
                ],
                if (_busy) ...[
                  const SizedBox(height: 14),
                  const LinearProgressIndicator(),
                ],
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: _busy ? null : _import,
                  icon: Icon(
                    _mode == _ImportMode.file
                        ? Icons.folder_open_outlined
                        : Icons.playlist_add_rounded,
                  ),
                  label: Text(
                    appText(_mode == _ImportMode.file ? '选择文件' : '导入 M3U'),
                  ),
                ),
                if (_library.sources.isNotEmpty) ...[
                  const SizedBox(height: 26),
                  Text(
                    appText('已保存的 M3U 源'),
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Card(
                    margin: EdgeInsets.zero,
                    elevation: 0,
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        for (final (index, source) in _library.sources.indexed)
                          _SavedSourceRow(
                            key: ValueKey(source.sourceId),
                            source: source,
                            showDivider: index != 0,
                            onRefresh: _busy ? null : () => _import(source),
                            onDelete: _busy
                                ? null
                                : () => _deleteSource(source),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SavedSourceRow extends StatelessWidget {
  const _SavedSourceRow({
    super.key,
    required this.source,
    required this.showDivider,
    this.onRefresh,
    this.onDelete,
  });

  final LiveTvPlaylist source;
  final bool showDivider;
  final VoidCallback? onRefresh;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final host = source.subscription?.host;
    return Column(
      children: [
        if (showDivider)
          Divider(
            height: 1,
            indent: 64,
            endIndent: 14,
            color: colors.outlineVariant,
          ),
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 4, 10),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: host == null
                      ? colors.surfaceContainerHigh
                      : colors.primaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  host == null
                      ? Icons.description_outlined
                      : Icons.language_rounded,
                  color: host == null
                      ? colors.onSurfaceVariant
                      : colors.onPrimaryContainer,
                  size: 20,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      source.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 3),
                    DefaultTextStyle.merge(
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        children: [
                          Text(appText('{0} 个频道', [source.channels.length])),
                          if (host != null)
                            Tooltip(
                              message: host,
                              excludeFromSemantics: true,
                              child: Text(
                                host,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (host != null)
                IconButton(
                  tooltip: appText('刷新订阅'),
                  onPressed: onRefresh,
                  color: colors.primary,
                  icon: const Icon(Icons.refresh_rounded, size: 21),
                ),
              IconButton(
                tooltip: appText('删除直播源 {0}', [source.name]),
                onPressed: onDelete,
                color: colors.onSurfaceVariant,
                icon: const Icon(Icons.delete_outline_rounded, size: 20),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ChannelDialog extends StatefulWidget {
  const _ChannelDialog({this.channel});

  final LiveTvChannel? channel;

  @override
  State<_ChannelDialog> createState() => _ChannelDialogState();
}

class _ChannelDialogState extends State<_ChannelDialog> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.channel?.name);
  late final _address = TextEditingController(
    text: widget.channel?.url.toString(),
  );
  late final _group = widget.channel == null
      ? null
      : TextEditingController(text: widget.channel!.group);

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _group?.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState?.validate() != true) return;
    Navigator.pop(
      context,
      LiveTvChannel(
        _name.text.trim(),
        liveTvAddress(_address.text)!,
        _group?.text.trim() ?? '',
        manual: widget.channel?.manual ?? true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(appText(widget.channel == null ? '手动添加频道' : '编辑频道')),
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _name,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(labelText: appText('频道名称')),
            validator: (value) =>
                value?.trim().isNotEmpty == true ? null : appText('请输入频道名称'),
          ),
          if (_group case final group?) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: group,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(labelText: appText('频道分组（选填）')),
            ),
          ],
          const SizedBox(height: 12),
          TextFormField(
            controller: _address,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: appText('播放地址'),
              hintText: 'https://example.com/live.m3u8',
            ),
            validator: (value) => liveTvAddress(value ?? '') == null
                ? appText('请输入有效的 HTTP 或 HTTPS 地址')
                : null,
            onFieldSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(appText('取消')),
      ),
      FilledButton(
        onPressed: _submit,
        child: Text(appText(widget.channel == null ? '添加并播放' : '保存')),
      ),
    ],
  );
}
