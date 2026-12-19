import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'cast_shortcut_button.dart';
import 'cast_sdr.dart';
import 'dlna_cast.dart';
import 'live_cast_transcoder.dart' show CastVideoFormat;
import 'video_download_dialog.dart' show VideoSelection;
import 'video_playlist.dart';
import 'app_language.dart';
import 'transfer_format.dart';

typedef CastPlaybackResult = ({Duration position, String media, String title});

final _minimizedCast = ValueNotifier<CastSession?>(null);
bool _remoteOpen = false;

Future<void> _setCastDiscoveryEnabled(bool enabled) async {
  try {
    await androidDownloads.invokeMethod<void>('setCastDiscoveryEnabled', {
      'enabled': enabled,
    });
  } on PlatformException {
    // Unicast discovery can still work if Wi-Fi multicast is unavailable.
  } on MissingPluginException {
    // The platform bridge is unavailable in widget tests.
  }
}

Future<CastPlaybackResult?> showAndroidCast(
  BuildContext context, {
  required String? media,
  required String title,
  required Duration? position,
  bool live = false,
  LiveCastSelection? liveSelection,
  String page = '',
  String? userAgent,
  VideoPlaylistSession? playlistSession,
  Future<VideoSelection?> Function(BuildContext)? selectVideo,
  Future<void> Function()? onStarted,
}) async {
  final manager = CastManager.instance;
  var connecting = false;
  final session = await showDialog<CastSession>(
    context: context,
    barrierDismissible: false,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => PopScope(
        canPop: !connecting,
        child: AlertDialog(
          title: Text(appText('投屏到电视')),
          content: SizedBox(
            width: 360,
            height: 280,
            child: CastDevicePicker(
              recent: manager.lastDevice,
              onRemote: manager.session == null
                  ? null
                  : () => Navigator.pop(context, manager.session),
              onDevice: (device) async {
                update(() => connecting = true);
                final CastSession session;
                try {
                  final selection = await selectVideo?.call(context);
                  if (!context.mounted) return null;
                  if (selectVideo != null && selection == null) {
                    update(() => connecting = false);
                    return appText('请选择投屏设备');
                  }
                  final source = selection?.url.toString() ?? media;
                  if (source == null) {
                    update(() => connecting = false);
                    return appText('当前视频暂无可投屏的地址');
                  }
                  session = await manager.start(
                    device: device,
                    media: source,
                    page: page,
                    userAgent: userAgent,
                    title: selection?.title ?? title,
                    position: position,
                    live: live,
                    liveSelection: liveSelection,
                    playlistSession: playlistSession,
                  );
                } catch (_) {
                  if (context.mounted) update(() => connecting = false);
                  return appText('无法投屏，请确认电视和手机在同一局域网，且电视支持此视频格式');
                }
                if (context.mounted) Navigator.pop(context, session);
                if (onStarted != null) unawaited(onStarted());
                return null;
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: connecting ? null : () => Navigator.pop(context),
              child: Text(appText('关闭')),
            ),
          ],
        ),
      ),
    ),
  );
  if (!context.mounted || session == null) return null;
  return _openCastRemote(Navigator.of(context, rootNavigator: true), session);
}

Future<CastPlaybackResult?> _openCastRemote(
  NavigatorState navigator,
  CastSession session,
) async {
  if (_remoteOpen || !session.active) return null;
  _remoteOpen = true;
  _minimizedCast.value = null;
  try {
    return await navigator.push<CastPlaybackResult>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(appText('投屏遥控'))),
          body: CastRemotePage(
            session: session,
            onStop: () async {
              final position = await CastManager.instance.stop(
                expected: session,
              );
              if (context.mounted &&
                  ModalRoute.of(context)?.isCurrent == true) {
                Navigator.pop(
                  context,
                  position == null
                      ? null
                      : (
                          position: position,
                          media: session.media,
                          title: session.title,
                        ),
                );
              }
            },
          ),
        ),
      ),
    );
  } finally {
    _remoteOpen = false;
    if (session.active) {
      _minimizedCast.value = session;
      unawaited(
        session.stopped.then((_) {
          if (identical(_minimizedCast.value, session)) {
            _minimizedCast.value = null;
          }
        }),
      );
    }
  }
}

class CastRemoteShortcut extends StatelessWidget {
  const CastRemoteShortcut({
    super.key,
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final active = CastManager.instance.activeSession;
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        ListenableBuilder(
          listenable: Listenable.merge([active, _minimizedCast]),
          builder: (context, _) {
            final session = active.value;
            final visible =
                session != null &&
                identical(session, _minimizedCast.value) &&
                MediaQuery.viewInsetsOf(context).bottom == 0;
            return CastShortcutButton(
              onPressed: !visible
                  ? null
                  : () {
                      if (navigatorKey.currentState case final navigator?) {
                        unawaited(_openCastRemote(navigator, session));
                      }
                    },
            );
          },
        ),
      ],
    );
  }
}

class CastDevicePicker extends StatefulWidget {
  const CastDevicePicker({
    super.key,
    required this.recent,
    required this.onDevice,
    this.current,
    this.onWirelessDisplay,
    this.onRemote,
  });

  final CastDevice? recent;
  final CastDevice? current;
  final Future<String?> Function(CastDevice) onDevice;
  final Future<String?> Function()? onWirelessDisplay;
  final VoidCallback? onRemote;

  @override
  State<CastDevicePicker> createState() => _CastDevicePickerState();
}

class _CastDevicePickerState extends State<CastDevicePicker> {
  final _devices = <CastDevice>[];
  StreamSubscription<CastDevice>? _search;
  int _scanGeneration = 0;
  bool _connecting = false;
  String _status = appText('正在搜索附近设备…');

  @override
  void initState() {
    super.initState();
    _scan();
  }

  void _scan() {
    unawaited(_search?.cancel());
    _devices.clear();
    if (widget.current case final current?) _devices.add(current);
    _status = appText('正在搜索附近设备…');
    unawaited(_startDiscovery(++_scanGeneration));
  }

  Future<void> _startDiscovery(int generation) async {
    await _setCastDiscoveryEnabled(true);
    if (!mounted || generation != _scanGeneration) return;
    var failed = false;
    _search = DlnaDiscovery()
        .discover(recent: widget.recent)
        .listen(
          (device) {
            if (!_devices.contains(device))
              setState(() => _devices.add(device));
          },
          onError: (Object _) => failed = true,
          onDone: () {
            unawaited(_setCastDiscoveryEnabled(false));
            setState(() {
              _status = _devices.any((device) => device != widget.current)
                  ? appText('请选择投屏设备')
                  : failed
                  ? appText('搜索失败，请重试')
                  : widget.current != null
                  ? appText('暂未找到其他在线设备')
                  : appText('暂未找到在线设备');
            });
          },
        );
  }

  Future<void> _connect(CastDevice device) async {
    if (_connecting) return;
    _scanGeneration++;
    unawaited(_search?.cancel());
    unawaited(_setCastDiscoveryEnabled(false));
    setState(() {
      _connecting = true;
      _status = appText('正在连接 {0}…', [device.name]);
    });
    final error = await widget.onDevice(device);
    if (mounted && error != null) {
      setState(() {
        _connecting = false;
        _status = error;
      });
    }
  }

  @override
  void dispose() {
    unawaited(_search?.cancel());
    unawaited(_setCastDiscoveryEnabled(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
          child: Text(_status, style: Theme.of(context).textTheme.bodySmall),
        ),
        for (final device in _devices)
          ListTile(
            dense: true,
            minTileHeight: 34,
            leading: Icon(
              device == widget.current ? Icons.cast_connected : Icons.cast,
              size: 17,
            ),
            title: Text(
              device == widget.current
                  ? appText('{0} · 当前设备', [device.name])
                  : device == widget.recent
                  ? appText('{0} · 上次使用', [device.name])
                  : device.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: _connecting || device == widget.current
                ? null
                : () => unawaited(_connect(device)),
          ),
        Wrap(
          children: [
            TextButton(
              onPressed: _connecting ? null : () => setState(_scan),
              child: Text(appText('重新搜索')),
            ),
            if (widget.onRemote case final open?)
              TextButton(
                onPressed: _connecting ? null : open,
                child: Text(appText('投屏遥控')),
              ),
            if (widget.onWirelessDisplay case final openDisplay?)
              TextButton(
                onPressed: _connecting
                    ? null
                    : () async {
                        final error = await openDisplay();
                        if (mounted && error != null) {
                          setState(() => _status = error);
                        }
                      },
                child: Text(appText('Windows 无线显示')),
              ),
          ],
        ),
      ],
    );
  }
}

Future<void> _showCastDevicePicker(
  BuildContext context,
  CastSession session,
) async {
  var connecting = false;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => PopScope(
        canPop: !connecting,
        child: AlertDialog(
          title: Text(appText('切换投屏设备')),
          content: SizedBox(
            width: 360,
            height: 280,
            child: CastDevicePicker(
              recent: CastManager.instance.lastDevice,
              current: session.device,
              onDevice: (device) async {
                update(() => connecting = true);
                try {
                  await CastManager.instance.switchDevice(
                    expected: session,
                    device: device,
                  );
                  if (context.mounted) Navigator.pop(context);
                  return null;
                } catch (_) {
                  if (context.mounted) update(() => connecting = false);
                  return session.active
                      ? appText('切换设备失败，请重试')
                      : appText('投屏已结束');
                }
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: connecting ? null : () => Navigator.pop(context),
              child: Text(appText('关闭')),
            ),
          ],
        ),
      ),
    ),
  );
}

class CastRemotePage extends StatefulWidget {
  const CastRemotePage({
    super.key,
    required this.session,
    required this.onStop,
  });

  final CastSession session;
  final Future<void> Function() onStop;

  @override
  State<CastRemotePage> createState() => _CastRemotePageState();
}

enum _VolumeFeedback { unknown, unchanged, unsupported }

class _CastRemotePageState extends State<CastRemotePage> {
  late final Timer _timer;
  late CastDevice _device;
  late final AppLifecycleListener _lifecycle;
  late String _media;
  late String _mediaItem;
  Future<CastVideoFormat?>? _videoFormat;
  Timer? _formatDelay;
  Timer? _previewFormatRetry;
  int? _channelTarget;
  bool _switchingChannel = false;
  Duration _position = Duration.zero;
  Duration? _duration;
  double? _seekDrag;
  Duration? _seekTarget;
  Timer? _seekConfirmation;
  bool _seeking = false;
  String? _seekError;
  double? _volumeDrag;
  int? _volume;
  int? _volumeTarget;
  int? _requestedVolume;
  Timer? _volumeConfirmation;
  Future<void>? _volumeWrite;
  int _volumeRevision = 0;
  bool _pollingVolume = false;
  String? _volumeError;
  _VolumeFeedback? _volumeFeedback;
  bool _playing = true;
  String? _transport;
  bool _polling = false;
  bool _busy = false;
  bool _ended = false;
  bool _batteryOptimized = false;
  String? _error;

  bool get _hasVolume =>
      widget.session.device.renderingControlUrl != null &&
      _volumeFeedback != _VolumeFeedback.unsupported;
  bool get _controlsBusy =>
      _busy || _switchingChannel || widget.session.switching;
  bool get _volumeBusy => _volumeWrite != null || _controlsBusy;
  bool get _canChooseChannel =>
      widget.session.active &&
      !_busy &&
      (!widget.session.switching || _switchingChannel);

  @override
  void initState() {
    super.initState();
    _device = widget.session.device;
    _media = widget.session.mediaUrl;
    _mediaItem = widget.session.media;
    _readVideoFormat();
    _playing = widget.session.liveMode != LiveCastMode.direct;
    widget.session.addListener(_updateSession);
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(_readBatteryOptimization()),
    );
    unawaited(_readBatteryOptimization());
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_refresh());
    });
    unawaited(
      widget.session.stopped.then((_) {
        if (!mounted) return;
        _timer.cancel();
        setState(() => _ended = true);
      }),
    );
  }

  @override
  void dispose() {
    widget.session.removeListener(_updateSession);
    _lifecycle.dispose();
    _timer.cancel();
    _seekConfirmation?.cancel();
    _volumeConfirmation?.cancel();
    _formatDelay?.cancel();
    _previewFormatRetry?.cancel();
    super.dispose();
  }

  void _updateSession() {
    setState(() {
      final device = widget.session.device;
      final deviceChanged = _device != device;
      if (!identical(_device, device)) {
        _volumeRevision++;
        _clearVolumeTarget();
        _volumeWrite = null;
        _volume = null;
        _requestedVolume = null;
        _volumeDrag = null;
        _volumeError = null;
        _volumeFeedback = null;
      }
      if (deviceChanged) _error = null;
      _device = device;
      final media = widget.session.mediaUrl;
      if (media != _media) {
        _media = media;
        _readVideoFormat();
        final sameMedia = _mediaItem == widget.session.media;
        _mediaItem = widget.session.media;
        if (_seeking && sameMedia && !deviceChanged) return;
        if (!deviceChanged) {
          _position = Duration.zero;
          _duration = null;
        }
        _transport = null;
        _playing = widget.session.liveMode != LiveCastMode.direct;
        _seekDrag = null;
        _clearSeekTarget();
        _seekError = null;
        _error = null;
      }
    });
    unawaited(_readBatteryOptimization());
    unawaited(_refresh());
  }

  void _readVideoFormat() {
    final session = widget.session;
    _formatDelay?.cancel();
    _previewFormatRetry?.cancel();
    _videoFormat = null;
    if (session.liveFormat != null) return;
    if (session.live && session.liveChannelIndex != null) {
      // Rapid channel changes should leave the network to the renderer.
      _formatDelay = Timer(const Duration(milliseconds: 900), () {
        if (!mounted || !session.active || _switchingChannel) return;
        final format = session.readVideoFormat();
        setState(() {
          _videoFormat = format;
        });
      });
    } else if (session.isDownloadPreview) {
      _videoFormat = _readPreviewFormat(session);
    } else {
      _videoFormat = session.readVideoFormat();
    }
  }

  Future<CastVideoFormat?> _readPreviewFormat(CastSession session) async {
    final source = session.mediaUrl;
    final format = await session.readVideoFormat();
    _retryPreviewFormat(session, source, format, remaining: 2);
    return format;
  }

  void _retryPreviewFormat(
    CastSession session,
    String source,
    CastVideoFormat? previous, {
    required int remaining,
  }) {
    bool stillCurrent() =>
        mounted && session.active && session.mediaUrl == source;
    if (!stillCurrent() ||
        remaining == 0 ||
        (previous?.fps != null && previous?.bitrate != null)) {
      return;
    }
    _previewFormatRetry = Timer(const Duration(seconds: 8), () async {
      if (!stillCurrent()) return;
      final sample = await session.readVideoFormat();
      if (!stillCurrent()) return;
      final format = (
        width: sample?.width ?? previous?.width,
        height: sample?.height ?? previous?.height,
        bitrate: sample?.bitrate ?? previous?.bitrate,
        fps: sample?.fps ?? previous?.fps,
      );
      if (format != previous) {
        setState(() {
          _videoFormat = Future.value(format);
        });
      }
      _retryPreviewFormat(session, source, format, remaining: remaining - 1);
    });
  }

  Future<void> _readBatteryOptimization() async {
    if (!widget.session.backgroundEnabled || _ended) return;
    try {
      final optimized = await androidDownloads.invokeMethod<bool>(
        'isCastBatteryOptimized',
      );
      if (mounted && optimized != null && optimized != _batteryOptimized) {
        setState(() => _batteryOptimized = optimized);
      }
    } on PlatformException {
      // Android may be closing the activity.
    } on MissingPluginException {
      // This page can also be shown without the Android bridge in tests.
    }
  }

  Future<void> _openBatterySettings() async {
    try {
      await androidDownloads.invokeMethod<void>('openCastBatterySettings');
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message);
    }
  }

  Future<void> _refresh() async {
    if (_ended || !widget.session.active) return;
    if (!_volumeBusy) unawaited(_refreshVolume());
    if (_controlsBusy || _polling) return;
    _polling = true;
    try {
      final session = widget.session;
      final media = session.mediaUrl;
      final channel = session.live ? session.liveChannelIndex : null;
      final (info, transport) = await (
        session.positionInfo(),
        session.transportState(),
      ).wait;
      if (!mounted ||
          _controlsBusy ||
          !session.active ||
          media != session.mediaUrl ||
          (session.live && channel != session.liveChannelIndex)) {
        return;
      }
      setState(() {
        if (info.position case final position?) {
          _position = position;
          if (_seekTarget case final target?
              when (_position - target).abs() <= const Duration(seconds: 3)) {
            _clearSeekTarget();
          }
        }
        _duration = info.duration ?? _duration;
        _transport = transport;
        _playing = session.liveMode == LiveCastMode.direct
            ? transport == 'PLAYING'
            : transport != 'PAUSED_PLAYBACK' &&
                  transport != 'STOPPED' &&
                  transport != 'NO_MEDIA_PRESENT';
      });
    } catch (_) {
      // The next poll can recover from a transient TV connection failure.
    } finally {
      _polling = false;
    }
  }

  Future<void> _refreshVolume() async {
    if (_volumeBusy ||
        _pollingVolume ||
        !_hasVolume ||
        !widget.session.active) {
      return;
    }
    final session = widget.session;
    final revision = _volumeRevision;
    _pollingVolume = true;
    int? volume;
    try {
      volume = await session.getVolume();
    } catch (_) {
      // Some renderers accept SetVolume without returning GetVolume.
    } finally {
      _pollingVolume = false;
    }
    if (!mounted ||
        _volumeBusy ||
        !session.active ||
        revision != _volumeRevision) {
      return;
    }
    // Some TVs briefly report the old level after accepting SetVolume.
    if (_volumeConfirmation != null && volume != _volumeTarget) return;
    setState(() {
      _clearVolumeTarget();
      if (volume != null && (volume == _requestedVolume || volume != _volume)) {
        _requestedVolume = null;
      }
      _volume = volume;
      _volumeFeedback = switch ((volume, _requestedVolume)) {
        (null, _) => _VolumeFeedback.unknown,
        (_, int()) => _VolumeFeedback.unchanged,
        _ => null,
      };
    });
  }

  Future<void> _setVolume(double value) async {
    final session = widget.session;
    if (_controlsBusy || !session.active || !_hasVolume) {
      if (_volumeDrag != null) setState(() => _volumeDrag = null);
      return;
    }
    final revision = ++_volumeRevision;
    final level = value.round();
    setState(() {
      _clearVolumeTarget();
      _volumeDrag = null;
      _volumeTarget = level;
      _volumeError = null;
      _volumeFeedback = null;
    });
    final write = _writeVolume(_volumeWrite, revision, level);
    _volumeWrite = write;
    await write;
    if (mounted && identical(_volumeWrite, write)) {
      _volumeWrite = null;
      unawaited(_refreshVolume());
    }
  }

  void _clearVolumeTarget() {
    _volumeConfirmation?.cancel();
    _volumeConfirmation = null;
    _volumeTarget = null;
  }

  Future<void> _writeVolume(
    Future<void>? previous,
    int revision,
    int level,
  ) async {
    final session = widget.session;
    final device = session.device;
    // Serialize requests to the TV and skip any queued level that was superseded.
    await previous;
    if (!mounted || revision != _volumeRevision || !session.active) return;
    try {
      await session.setVolume(level);
      if (!mounted || !session.active || !identical(device, session.device)) {
        return;
      }
      setState(() => _requestedVolume = level);
      if (revision != _volumeRevision) return;
      _volumeConfirmation = Timer(const Duration(seconds: 2), () {
        _volumeConfirmation = null;
        unawaited(_refreshVolume());
      });
    } catch (error) {
      if (!mounted || revision != _volumeRevision || !session.active) return;
      setState(() {
        _clearVolumeTarget();
        _volumeError = error is CastVolumeFailure
            ? error.message
            : appText('电视未能调整音量');
        if (error is CastVolumeUnsupported) {
          _volumeFeedback = _VolumeFeedback.unsupported;
        }
      });
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_controlsBusy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on CastSdrFailure {
      if (mounted) setState(() => _error = appText('无法转换为 SDR，已保留原播放模式'));
    } catch (_) {
      if (mounted) setState(() => _error = appText('电视未响应，请重试'));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        unawaited(_refresh());
      }
    }
  }

  void _clearSeekTarget() {
    _seekConfirmation?.cancel();
    _seekConfirmation = null;
    _seekTarget = null;
  }

  Future<void> _seek(double milliseconds) async {
    final session = widget.session;
    final limit = _duration?.inMilliseconds ?? 0;
    if (_controlsBusy || !session.active || limit <= 0) {
      if (_seekDrag != null) setState(() => _seekDrag = null);
      return;
    }
    final media = session.media;
    final device = session.device;
    bool onSameMedia() =>
        mounted &&
        session.active &&
        media == session.media &&
        device == session.device;
    final target = Duration(milliseconds: milliseconds.round().clamp(0, limit));
    setState(() {
      _clearSeekTarget();
      _seekDrag = null;
      _seekTarget = target;
      _seekError = null;
    });
    _seeking = true;
    await _run(() async {
      try {
        final applied = await session.seek(target);
        if (!onSameMedia()) return;
        setState(() => _seekTarget = applied);
        _seekConfirmation = Timer(const Duration(seconds: 4), () {
          if (!onSameMedia()) return;
          setState(() {
            _clearSeekTarget();
            _seekError = appText('电视未能跳转到所选进度');
          });
        });
      } catch (error) {
        if (!onSameMedia()) return;
        final heading = appText('电视未能跳转到所选进度');
        setState(() {
          _clearSeekTarget();
          _seekError = error is CastSeekFailure
              ? '$heading\n${error.detail}'
              : heading;
        });
      } finally {
        _seeking = false;
      }
    });
  }

  Future<void> _showPlaylist() async {
    final session = widget.session;
    if (session.playlist == null || _controlsBusy) return;
    await _run(session.refreshPlaylist);
    if (!mounted || !session.active || session.playlist == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => _CastPlaylistSheet(session: session),
    );
  }

  void _chooseLiveChannel(int index) {
    final session = widget.session;
    if (!_canChooseChannel ||
        index == (_channelTarget ?? session.liveChannelIndex)) {
      return;
    }
    _formatDelay?.cancel();
    setState(() {
      _channelTarget = index;
      _error = null;
    });
    if (!_switchingChannel) unawaited(_switchLiveChannels());
  }

  Future<void> _switchLiveChannels() async {
    final session = widget.session;
    _switchingChannel = true;
    while (mounted && session.active && _channelTarget != null) {
      final target = _channelTarget!;
      String? error;
      try {
        await session.playLiveChannel(target);
      } on CastChannelSwitchFailure catch (failure) {
        debugPrint('Live channel switch: ${failure.detail}');
        error = '${appText('无法切换频道，请重试')}\n${failure.detail}';
      } catch (failure) {
        debugPrint('Live channel switch: ${failure.runtimeType}');
        error = appText('无法切换频道，请重试');
      }
      if (mounted && _channelTarget == target) {
        _channelTarget = null;
        _error = error;
      }
    }
    _switchingChannel = false;
    if (!mounted) return;
    setState(() {
      _channelTarget = null;
      _readVideoFormat();
    });
    unawaited(_refresh());
  }

  Future<void> _showLiveChannels() async {
    final session = widget.session;
    final current = _channelTarget ?? session.liveChannelIndex;
    if (!_canChooseChannel || current == null) return;
    final chosen = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _CastChannelsSheet(
        channels: session.liveChannels,
        currentIndex: current,
      ),
    );
    if (mounted && chosen != null) _chooseLiveChannel(chosen);
  }

  String _clock(Duration value) =>
      formatMediaClock(value, MediaClockFormat.totalMinutes);

  String _formatMetric(double value) =>
      value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  Widget _videoFormatSummary(CastVideoFormat? format, {required bool loading}) {
    final style = Theme.of(context).textTheme.bodyMedium;
    if (loading) {
      return Text(
        appText('正在读取投屏信息…'),
        textAlign: TextAlign.center,
        style: style,
      );
    }
    final width = format?.width;
    final height = format?.height;
    final bitrate = format?.bitrate;
    final fps = format?.fps;
    final bitrateValue = bitrate == null
        ? null
        : bitrate >= 1000000
        ? '${_formatMetric(bitrate / 1000000)} Mbps'
        : '${_formatMetric(bitrate / 1000)} kbps';
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 12,
      runSpacing: 4,
      children: [
        Text(
          width == null || height == null
              ? appText('投屏分辨率未知')
              : appText('投屏分辨率 {0} × {1}', [width, height]),
          style: style,
        ),
        Text(
          bitrateValue == null
              ? appText('码率未知')
              : appText('码率 {0}', [bitrateValue]),
          style: style,
        ),
        Text(
          fps == null
              ? appText('帧率未知')
              : appText('帧率 {0}', [
                  appText('{0} 帧/秒', [_formatMetric(fps)]),
                ]),
          style: style,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    if (_ended) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(appText('投屏已结束'), style: theme.textTheme.titleMedium),
            const SizedBox(height: 12),
            TextButton(onPressed: widget.onStop, child: Text(appText('关闭'))),
          ],
        ),
      );
    }
    final session = widget.session;
    final playlist = session.playlist;
    final liveIndex = session.live ? session.liveChannelIndex : null;
    final channelIndex = _channelTarget ?? liveIndex;
    final previous = playlist?.adjacent(forward: false);
    final next = playlist?.adjacent(forward: true);
    final busy = _controlsBusy;
    final duration = _duration ?? Duration.zero;
    final max = duration.inMilliseconds.toDouble();
    final position =
        (_seekDrag ?? (_seekTarget ?? _position).inMilliseconds.toDouble())
            .clamp(0.0, max);
    final volume = _volumeDrag ?? (_volumeTarget ?? _volume)?.toDouble();
    final volumeThumb = volume ?? _requestedVolume?.toDouble() ?? 0;
    final volumeNotice =
        _volumeError ??
        (!_hasVolume
            ? appText('当前投屏设备不支持音量调节')
            : _volume == null && _requestedVolume != null
            ? appText('电视已应答，实际音量未知')
            : switch (_volumeFeedback) {
                _VolumeFeedback.unknown => appText('无法读取电视音量，可能不支持遥控调节'),
                _VolumeFeedback.unchanged => appText('电视音量未变化，可能不支持遥控调节'),
                _ => null,
              });
    final liveMode = session.liveMode;
    final liveFormat = session.liveFormat;
    final direct = liveMode == LiveCastMode.direct;
    final playbackStatus = switch (_transport) {
      _ when _switchingChannel => appText('正在切换频道…'),
      _ when session.switching => appText('正在切换…'),
      _ when direct && session.directStartFailed => appText(
        '直连尚未播放，可切换原画或兼容转码',
      ),
      'NO_MEDIA_PRESENT' ||
      'STOPPED' when direct => appText('直连尚未播放，可切换原画或兼容转码'),
      null || 'TRANSITIONING' when direct => appText('正在连接直播源…'),
      null || 'TRANSITIONING' when liveIndex != null => appText('正在连接直播源…'),
      'PLAYING' when direct => appText('已向电视发送直播源地址'),
      _ when _playing => appText('正在投屏 · 播放中'),
      _ => appText('正在投屏 · 已暂停'),
    };
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.cast_connected,
                    size: 36,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    session.device.name,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  Text(playbackStatus, textAlign: TextAlign.center),
                  Center(
                    child: TextButton.icon(
                      onPressed: busy || !session.active
                          ? null
                          : () => _showCastDevicePicker(context, session),
                      icon: const Icon(Icons.swap_horiz),
                      label: Text(appText('切换投屏设备')),
                    ),
                  ),
                  if (!direct && !session.backgroundEnabled)
                    Text(
                      appText('系统暂未允许后台投屏，请保持应用在前台'),
                      textAlign: TextAlign.center,
                    ),
                  if (!direct && session.backgroundEnabled && _batteryOptimized)
                    TextButton(
                      onPressed: _openBatterySettings,
                      child: Text(appText('允许熄屏投屏')),
                    ),
                  const SizedBox(height: 20),
                  Text(
                    _channelTarget == null
                        ? session.title
                        : session.liveChannels[_channelTarget!].title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 8),
                  if (_switchingChannel)
                    _videoFormatSummary(null, loading: true)
                  else if (liveFormat != null)
                    ValueListenableBuilder(
                      valueListenable: liveFormat,
                      builder: (_, format, _) =>
                          _videoFormatSummary(format, loading: format == null),
                    )
                  else
                    FutureBuilder<CastVideoFormat?>(
                      future: _videoFormat,
                      builder: (_, snapshot) {
                        final loading =
                            _formatDelay?.isActive == true ||
                            snapshot.connectionState == ConnectionState.waiting;
                        final color = session.live
                            ? CastColor.unknown
                            : session.sourceColor;
                        if (!loading &&
                            (color == CastColor.pq || color == CastColor.hlg)) {
                          final hdr = color == CastColor.hlg
                              ? 'HDR (HLG)'
                              : 'HDR (PQ)';
                          return Column(
                            children: [
                              if (!session.sdrOutput)
                                _videoFormatSummary(
                                  snapshot.data,
                                  loading: false,
                                ),
                              const SizedBox(height: 8),
                              Text(
                                session.sdrOutput ? '$hdr → SDR · H.264' : hdr,
                              ),
                              const SizedBox(height: 8),
                              SegmentedButton<bool>(
                                showSelectedIcon: false,
                                segments: [
                                  ButtonSegment(
                                    value: false,
                                    label: Text(appText('原画')),
                                  ),
                                  ButtonSegment(
                                    value: true,
                                    label: Text(appText('SDR 兼容')),
                                  ),
                                ],
                                selected: {session.sdrOutput},
                                onSelectionChanged: busy
                                    ? null
                                    : (choice) => _run(
                                        () =>
                                            session.setSdrOutput(choice.single),
                                      ),
                              ),
                              if (session.switching)
                                const LinearProgressIndicator(),
                            ],
                          );
                        }
                        return _videoFormatSummary(
                          loading ? null : snapshot.data,
                          loading: loading,
                        );
                      },
                    ),
                  if (liveMode != null) ...[
                    const SizedBox(height: 8),
                    Center(
                      child: SegmentedButton<LiveCastMode>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(
                          padding: WidgetStatePropertyAll(
                            EdgeInsets.symmetric(horizontal: 8),
                          ),
                        ),
                        segments: [
                          ButtonSegment(
                            value: LiveCastMode.direct,
                            label: Text(appText('直连')),
                          ),
                          ButtonSegment(
                            value: LiveCastMode.original,
                            label: Text(appText('原画')),
                          ),
                          ButtonSegment(
                            value: LiveCastMode.compatibility,
                            label: Text(appText('兼容转码')),
                          ),
                        ],
                        selected: {liveMode},
                        onSelectionChanged: busy || !session.active
                            ? null
                            : (value) =>
                                  _run(() => session.setLiveMode(value.single)),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      direct
                          ? appText('电视出画面后可关闭轻应用。一直加载时可切换原画或兼容转码。')
                          : appText('关闭轻应用会中断投屏'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (!session.live) ...[
                    Slider(
                      max: max > 0 ? max : 1,
                      value: position,
                      semanticFormatterCallback: (value) => appText(
                        '播放进度 {0}',
                        [_clock(Duration(milliseconds: value.round()))],
                      ),
                      onChanged: busy || max <= 0
                          ? null
                          : (value) => setState(() {
                              _clearSeekTarget();
                              _seekError = null;
                              _seekDrag = value;
                            }),
                      onChangeEnd: _seek,
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(_clock(Duration(milliseconds: position.round()))),
                        Text(_clock(duration)),
                      ],
                    ),
                    if (_seekError case final error?)
                      Text(
                        error,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                  ],
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      if (!session.live)
                        IconButton(
                          tooltip: appText('后退 10 秒'),
                          onPressed: busy || max <= 0
                              ? null
                              : () => _seek(position - 10000),
                          icon: const Icon(Icons.replay_10),
                        ),
                      if (playlist != null)
                        IconButton(
                          tooltip: appText('上一集'),
                          icon: const Icon(Icons.skip_previous),
                          onPressed: busy || previous == null
                              ? null
                              : () => _run(
                                  () => session.playPlaylistItem(previous),
                                ),
                        ),
                      if (channelIndex != null)
                        IconButton(
                          tooltip: appText('上一频道'),
                          icon: const Icon(Icons.skip_previous),
                          onPressed: !_canChooseChannel || channelIndex == 0
                              ? null
                              : () => _chooseLiveChannel(channelIndex - 1),
                        ),
                      IconButton.filled(
                        tooltip: _playing ? appText('暂停') : appText('继续播放'),
                        iconSize: 36,
                        onPressed: busy
                            ? null
                            : () => _run(() async {
                                final playing = !_playing;
                                if (playing) {
                                  await widget.session.resume();
                                } else {
                                  await widget.session.pause();
                                }
                                if (mounted) setState(() => _playing = playing);
                              }),
                        icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                      ),
                      if (playlist != null)
                        IconButton(
                          tooltip: appText('下一集'),
                          icon: const Icon(Icons.skip_next),
                          onPressed: busy || next == null
                              ? null
                              : () =>
                                    _run(() => session.playPlaylistItem(next)),
                        ),
                      if (channelIndex != null)
                        IconButton(
                          tooltip: appText('下一频道'),
                          icon: const Icon(Icons.skip_next),
                          onPressed:
                              !_canChooseChannel ||
                                  channelIndex + 1 >=
                                      session.liveChannels.length
                              ? null
                              : () => _chooseLiveChannel(channelIndex + 1),
                        ),
                      if (!session.live)
                        IconButton(
                          tooltip: appText('快进 10 秒'),
                          onPressed: busy || max <= 0
                              ? null
                              : () => _seek(position + 10000),
                          icon: const Icon(Icons.forward_10),
                        ),
                    ],
                  ),
                  if (channelIndex != null) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: _canChooseChannel ? _showLiveChannels : null,
                      icon: const Icon(Icons.playlist_play),
                      label: Text(appText('频道列表')),
                    ),
                  ],
                  if (playlist != null) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: busy ? null : _showPlaylist,
                      icon: const Icon(Icons.playlist_play),
                      label: Text(
                        appText('播放列表 · {0}/{1}', [
                          playlist.currentIndex + 1,
                          playlist.items.length,
                        ]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  if ((_error ?? session.playlistError) case final error?)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        error,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  const SizedBox(height: 16),
                  if (_hasVolume)
                    Row(
                      children: [
                        const Icon(Icons.volume_up_outlined),
                        Expanded(
                          child: Slider(
                            max: 100,
                            value: volumeThumb,
                            semanticFormatterCallback: (value) => volume == null
                                ? appText('未知电视音量')
                                : appText('电视音量 {0}%', [value.round()]),
                            onChanged: _controlsBusy || !session.active
                                ? null
                                : (value) =>
                                      setState(() => _volumeDrag = value),
                            onChangeEnd: _setVolume,
                          ),
                        ),
                        SizedBox(
                          width: MediaQuery.textScalerOf(context).scale(40),
                          child: Text(
                            volume == null ? '–' : '${volume.round()}%',
                            textAlign: TextAlign.end,
                          ),
                        ),
                      ],
                    ),
                  if (volumeNotice case final notice?)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        notice,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: _volumeError == null
                              ? theme.colorScheme.onSurfaceVariant
                              : theme.colorScheme.error,
                        ),
                      ),
                    ),
                  const SizedBox(height: 16),
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : () => _run(widget.onStop),
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: Text(appText('停止投屏')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CastChannelsSheet extends StatefulWidget {
  const _CastChannelsSheet({
    required this.channels,
    required this.currentIndex,
  });

  final List<LiveCastChannel> channels;
  final int currentIndex;

  @override
  State<_CastChannelsSheet> createState() => _CastChannelsSheetState();
}

class _CastChannelsSheetState extends State<_CastChannelsSheet> {
  static final _spaces = RegExp(r'\s+');
  final _scroll = ScrollController();
  var _query = '';

  static String _searchKey(String text) =>
      text.toLowerCase().replaceAll(_spaces, '');

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final results = widget.channels.indexed.where((entry) {
      final (_, channel) = entry;
      return _query.isEmpty ||
          _searchKey(channel.title).contains(_query) ||
          _searchKey(channel.group).contains(_query);
    }).toList();
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: .86,
        child: SafeArea(
          top: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 20, end: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        appText('频道列表'),
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: appText('关闭'),
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: appText('搜索频道'),
                    prefixIcon: const Icon(Icons.search_rounded),
                    isDense: true,
                  ),
                  onChanged: (value) {
                    setState(() => _query = _searchKey(value));
                    if (_scroll.hasClients) _scroll.jumpTo(0);
                  },
                ),
              ),
              Expanded(
                child: results.isEmpty
                    ? Center(child: Text(appText('没有找到匹配的频道')))
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        itemCount: results.length,
                        itemBuilder: (context, row) {
                          final (index, channel) = results[row];
                          final current = index == widget.currentIndex;
                          return ListTile(
                            selected: current,
                            selectedTileColor:
                                theme.colorScheme.primaryContainer,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            title: Text(
                              channel.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: channel.group.isEmpty
                                ? null
                                : Text(channel.group),
                            trailing: current ? const Icon(Icons.check) : null,
                            onTap: () => Navigator.pop(context, index),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CastPlaylistSheet extends StatefulWidget {
  const _CastPlaylistSheet({required this.session});

  final CastSession session;

  @override
  State<_CastPlaylistSheet> createState() => _CastPlaylistSheetState();
}

class _CastPlaylistSheetState extends State<_CastPlaylistSheet> {
  static const _rowHeight = 56.0;
  late final ScrollController _scroll;

  @override
  void initState() {
    super.initState();
    _scroll = ScrollController(
      initialScrollOffset: widget.session.playlist!.currentIndex * _rowHeight,
    );
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _select(int index) async {
    try {
      await widget.session.playPlaylistItem(index);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法切换视频，请重试'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final session = widget.session;
    final theme = Theme.of(context);
    return FractionallySizedBox(
      heightFactor: .72,
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: session,
          builder: (context, _) {
            final playlist = session.playlist!;
            final enabled = session.active && !session.switching;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: 24, right: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          appText('播放列表'),
                          style: theme.textTheme.titleLarge,
                        ),
                      ),
                      IconButton(
                        tooltip: appText('关闭播放列表'),
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: SegmentedButton<VideoPlaylistMode>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment(
                        value: VideoPlaylistMode.sequential,
                        label: Text(appText('顺序播放')),
                      ),
                      ButtonSegment(
                        value: VideoPlaylistMode.repeat,
                        label: Text(appText('循环播放')),
                      ),
                      ButtonSegment(
                        value: VideoPlaylistMode.shuffle,
                        label: Text(appText('随机播放')),
                      ),
                    ],
                    selected: {playlist.mode},
                    onSelectionChanged: enabled
                        ? (selection) =>
                              session.setPlaylistMode(selection.single)
                        : null,
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    controller: _scroll,
                    itemCount: playlist.items.length,
                    itemExtent: _rowHeight,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemBuilder: (context, index) {
                      final selected = playlist.currentIndex == index;
                      return ListTile(
                        enabled: enabled,
                        selected: selected,
                        selectedTileColor: theme.colorScheme.primaryContainer,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        leading: Icon(
                          selected
                              ? Icons.cast_connected
                              : Icons.play_arrow_outlined,
                        ),
                        title: Text(
                          playlist.items[index].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: selected ? null : () => _select(index),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
