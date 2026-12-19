import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/cast_dialog.dart';
import 'package:lightly_android/cast_sdr.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/live_cast_transcoder.dart';
import 'package:lightly_android/video_playlist.dart';

class _RemoteSession extends Fake implements CastSession {
  _RemoteSession({bool hasVolume = false, this.live = false})
    : device = CastDevice(
        name: '电视',
        model: '',
        manufacturer: '',
        location: Uri.parse('http://127.0.0.1/'),
        controlUrl: Uri.parse('http://127.0.0.1/av'),
        serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        renderingControlUrl: hasVolume
            ? Uri.parse('http://127.0.0.1/volume')
            : null,
      );

  final seeks = <Duration>[];
  @override
  CastColor sourceColor = CastColor.unknown;
  @override
  bool sdrOutput = false;
  @override
  Future<void> setSdrOutput(bool enabled) async {
    sdrOutput = enabled;
  }

  final volumeChanges = <int>[];
  Duration reported = const Duration(seconds: 25);
  int reportedVolume = 23;
  bool ignoresVolume = false;
  bool failsTransport = false;
  String transport = 'PLAYING';
  Future<int?>? pendingVolume;
  Future<void>? pendingVolumeWrite;
  Future<CastVideoFormat?>? pendingVideoFormat;
  CastVolumeFailure? volumeError;

  final videoFormat = ValueNotifier<CastVideoFormat?>(null);
  final modeChanges = <LiveCastMode>[];
  final channelChanges = <int>[];
  Future<void>? pendingChannelChange;
  final _listeners = <VoidCallback>{};
  @override
  bool directStartFailed = false;
  @override
  late LiveCastMode? liveMode = live ? LiveCastMode.direct : null;
  @override
  ValueNotifier<CastVideoFormat?>? get liveFormat =>
      live && liveMode != LiveCastMode.direct ? videoFormat : null;
  @override
  Future<CastVideoFormat?> readVideoFormat() async => await pendingVideoFormat;
  @override
  bool isDownloadPreview = false;
  @override
  Future<void> setLiveMode(LiveCastMode mode) async {
    modeChanges.add(mode);
    liveMode = mode;
    directStartFailed = false;
    videoFormat.value = switch (mode) {
      LiveCastMode.direct => null,
      LiveCastMode.original => (
        width: 3840,
        height: 2160,
        bitrate: 17450000,
        fps: 50.0,
      ),
      LiveCastMode.compatibility => (
        width: 1280,
        height: 720,
        bitrate: 2420000,
        fps: 25.0,
      ),
    };
  }

  @override
  final stopped = Completer<void>().future;
  @override
  final CastDevice device;
  @override
  bool get active => true;
  @override
  bool get switching => false;
  @override
  bool get backgroundEnabled => false;
  @override
  final bool live;
  @override
  String mediaUrl = 'http://127.0.0.1/video.mp4';
  @override
  String get media => 'video.mp4';
  @override
  String get title =>
      liveChannelIndex == null ? '视频' : liveChannels[liveChannelIndex!].title;
  @override
  List<LiveCastChannel> liveChannels = const [];
  @override
  int? liveChannelIndex;
  @override
  Future<void> playLiveChannel(int index) async {
    channelChanges.add(index);
    await pendingChannelChange;
    liveChannelIndex = index;
    openMedia(liveChannels[index].media);
  }

  @override
  VideoPlaylist? get playlist => null;
  @override
  String? get playlistError => null;
  void openMedia(String url) {
    mediaUrl = url;
    for (final listener in _listeners.toList()) {
      listener();
    }
  }

  @override
  void addListener(VoidCallback listener) => _listeners.add(listener);
  @override
  void removeListener(VoidCallback listener) => _listeners.remove(listener);

  @override
  Future<({Duration? position, Duration? duration})> positionInfo() async =>
      (position: reported, duration: const Duration(seconds: 100));
  @override
  Future<String> transportState() async {
    if (failsTransport) throw StateError('GetTransportInfo failed');
    return transport;
  }

  @override
  Future<int?> getVolume() async {
    if (pendingVolume case final pending?) return pending;
    return reportedVolume;
  }

  @override
  Future<void> setVolume(int level) async {
    volumeChanges.add(level);
    await pendingVolumeWrite;
    if (volumeError case final error?) throw error;
    if (!ignoresVolume) reportedVolume = level;
  }

  @override
  Future<Duration> seek(Duration position) async {
    seeks.add(position);
    return position;
  }
}

void main() {
  final volumeSlider = find.byWidgetPredicate(
    (widget) => widget is Slider && widget.max == 100,
  );

  testWidgets('fills preview bitrate and frame rate when more data arrives', (
    tester,
  ) async {
    final session = _RemoteSession()
      ..isDownloadPreview = true
      ..pendingVideoFormat = Future.value((
        width: 3840,
        height: 1640,
        bitrate: null,
        fps: null,
      ));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 3840 × 1640'), findsOneWidget);
    expect(find.text('码率未知'), findsOneWidget);
    expect(find.text('帧率未知'), findsOneWidget);
    session.pendingVideoFormat = Future.value((
      width: null,
      height: null,
      bitrate: 6360000,
      fps: 25.0,
    ));
    await tester.pump(const Duration(seconds: 8));
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 3840 × 1640'), findsOneWidget);
    expect(find.text('码率 6.36 Mbps'), findsOneWidget);
    expect(find.text('帧率 25 帧/秒'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the live remote steps, searches and selects channels', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = _RemoteSession(live: true)
      ..liveChannels = [
        for (var index = 0; index < 4; index++)
          (
            title: 'CCTV ${index + 1}',
            media: 'http://127.0.0.1/live$index.m3u8',
            group: '央视频道',
          ),
      ]
      ..liveChannelIndex = 0;
    addTearDown(session.videoFormat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder channelButton(String tooltip) => find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == tooltip,
    );
    final previous = channelButton('上一频道');
    final next = channelButton('下一频道');
    expect(tester.widget<IconButton>(previous).onPressed, isNull);
    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(find.text('CCTV 2'), findsOneWidget);
    await tester.tap(previous);
    await tester.pumpAndSettle();
    await tester.tap(find.text('频道列表'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'cctv4');
    await tester.pumpAndSettle();
    expect(find.text('CCTV 2'), findsNothing);
    await tester.tap(find.text('CCTV 4'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('CCTV 4'), findsOneWidget);
    expect(tester.widget<IconButton>(next).onPressed, isNull);
    expect(session.channelChanges, [1, 0, 3]);

    final pending = Completer<void>();
    session.pendingChannelChange = pending.future;
    await tester.tap(previous);
    await tester.pump();
    await tester.tap(previous);
    await tester.pump();
    await tester.tap(previous);
    await tester.pump();
    expect(session.channelChanges, [1, 0, 3, 2]);
    pending.complete();
    await tester.pumpAndSettle();
    expect(session.channelChanges, [1, 0, 3, 2, 0]);
    expect(find.text('CCTV 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('live casting shows the shared controls without video seeking', (
    tester,
  ) async {
    final session = _RemoteSession(hasVolume: true, live: true)
      ..directStartFailed = true
      ..transport = 'NO_MEDIA_PRESENT';
    addTearDown(session.videoFormat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Slider), findsOneWidget);
    expect(volumeSlider, findsOneWidget);
    expect(find.byTooltip('继续播放'), findsOneWidget);
    expect(find.byTooltip('倍速播放'), findsNothing);
    expect(find.text('停止投屏'), findsOneWidget);
    expect(find.text('直连尚未播放，可切换原画或兼容转码'), findsOneWidget);
    expect(find.text('电视出画面后可关闭轻应用。一直加载时可切换原画或兼容转码。'), findsOneWidget);
    expect(find.text('关闭轻应用会中断投屏'), findsNothing);
    session.transport = 'PLAYING';
    await tester.tap(find.text('原画'));
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 3840 × 2160'), findsOneWidget);
    expect(find.text('码率 17.45 Mbps'), findsOneWidget);
    expect(find.text('帧率 50 帧/秒'), findsOneWidget);
    expect(find.text('关闭轻应用会中断投屏'), findsOneWidget);
    await tester.tap(find.text('兼容转码'));
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 1280 × 720'), findsOneWidget);
    expect(find.text('码率 2.42 Mbps'), findsOneWidget);
    expect(find.text('帧率 25 帧/秒'), findsOneWidget);
    expect(find.text('关闭轻应用会中断投屏'), findsOneWidget);
    await tester.tap(find.text('直连'));
    await tester.pumpAndSettle();
    expect(find.text('已向电视发送直播源地址'), findsOneWidget);
    expect(find.text('投屏分辨率 1280 × 720'), findsNothing);
    expect(find.text('关闭轻应用会中断投屏'), findsNothing);
    expect(session.modeChanges, [
      LiveCastMode.original,
      LiveCastMode.compatibility,
      LiveCastMode.direct,
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unavailable volume has a visible notice', (tester) async {
    final session = _RemoteSession();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前投屏设备不支持音量调节'), findsOneWidget);
    expect(volumeSlider, findsNothing);
    expect(find.byTooltip('倍速播放'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('volume notice distinguishes ignored and unsupported writes', (
    tester,
  ) async {
    final session = _RemoteSession(hasVolume: true)..ignoresVolume = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(volumeSlider);
    await tester.pumpAndSettle();

    final ignoredNotice = find.text('电视音量未变化，可能不支持遥控调节');
    final requested = session.volumeChanges.single;
    expect(ignoredNotice, findsNothing);
    expect(tester.widget<Slider>(volumeSlider).value, requested);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(ignoredNotice, findsOneWidget);
    expect(tester.widget<Slider>(volumeSlider).value, 23);
    session.reportedVolume = session.volumeChanges.single;
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(ignoredNotice, findsNothing);

    session.volumeError = const CastVolumeUnsupported('当前投屏设备不支持音量调节');
    await tester.tapAt(
      tester.getTopRight(volumeSlider) - const Offset(40, -20),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前投屏设备不支持音量调节'), findsOneWidget);
    expect(volumeSlider, findsNothing);
    expect(find.byTooltip('倍速播放'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'volume holds a dragged or tapped level and sends the latest tap',
    (tester) async {
      final pending = Completer<void>();
      final session = _RemoteSession(hasVolume: true)
        ..pendingVolumeWrite = pending.future
        ..ignoresVolume = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CastRemotePage(session: session, onStop: () async {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final bounds = tester.getRect(volumeSlider);
      final gesture = await tester.startGesture(bounds.center);
      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      final dragged = tester.widget<Slider>(volumeSlider).value;
      expect(dragged, greaterThan(23));
      expect(session.volumeChanges, isEmpty);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(volumeSlider).value, dragged.round());
      final sent = session.volumeChanges.single;

      await tester.tapAt(Offset(bounds.left + 44, bounds.center.dy));
      await tester.pumpAndSettle();
      final firstTap = tester.widget<Slider>(volumeSlider).value;
      await tester.tapAt(Offset(bounds.right - 12, bounds.center.dy));
      await tester.pumpAndSettle();
      final lastTap = tester.widget<Slider>(volumeSlider).value;
      expect(lastTap, greaterThan(firstTap));
      expect(tester.getRect(volumeSlider), bounds);
      expect(session.volumeChanges, [sent]);

      session.pendingVolumeWrite = null;
      pending.complete();
      await tester.pumpAndSettle();
      expect(session.volumeChanges, [sent, lastTap]);
      expect(tester.widget<Slider>(volumeSlider).value, lastTap);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.widget<Slider>(volumeSlider).value, lastTap);

      session.reportedVolume = lastTap.round();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(volumeSlider).value, lastTap);
      expect(find.text('电视音量未变化，可能不支持遥控调节'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('the volume slider works when playback polling fails', (
    tester,
  ) async {
    final session = _RemoteSession(hasVolume: true)..failsTransport = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(volumeSlider).value, 23);

    await tester.tap(volumeSlider);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Slider>(volumeSlider).value,
      session.volumeChanges.single,
    );
    expect(session.reportedVolume, isNot(23));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('volume can be set before reading it and ignores stale reads', (
    tester,
  ) async {
    final initialRead = Completer<int?>();
    final session = _RemoteSession(hasVolume: true)
      ..pendingVolume = initialRead.future;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(volumeSlider).onChanged, isNotNull);
    await tester.tap(volumeSlider);
    await tester.pumpAndSettle();

    final level = session.volumeChanges.single;
    expect(find.text('$level%'), findsOneWidget);
    expect(find.text('电视已应答，实际音量未知'), findsOneWidget);
    session.pendingVolume = null;
    initialRead.complete(23);
    await tester.pump();
    expect(tester.widget<Slider>(volumeSlider).value, level);

    session.volumeError = const CastVolumeFailure(
      '电视未能调整音量\nSetVolume · HTTP 500',
    );
    await tester.tapAt(
      tester.getTopRight(volumeSlider) - const Offset(40, -20),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('SetVolume · HTTP 500'), findsOneWidget);
    expect(tester.widget<Slider>(volumeSlider).value, level);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('seek keeps the requested position until the TV confirms it', (
    tester,
  ) async {
    final session = _RemoteSession();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    double value() => tester.widget<Slider>(slider).value;
    expect(value(), 25000);

    await tester.drag(slider, const Offset(65, 0));
    await tester.pump();
    final requested = session.seeks.single;
    expect(value(), requested.inMilliseconds);
    await tester.pump(const Duration(seconds: 1));
    expect(value(), requested.inMilliseconds);

    session.reported = requested + const Duration(seconds: 1);
    await tester.pump(const Duration(seconds: 1));
    expect(value(), session.reported.inMilliseconds);
    expect(find.text('电视未能跳转到所选进度'), findsNothing);

    await tester.drag(slider, const Offset(-100, 0));
    await tester.pump();
    expect(session.seeks, hasLength(2));
    await tester.pump(const Duration(seconds: 4));
    expect(value(), session.reported.inMilliseconds);
    expect(find.text('电视未能跳转到所选进度'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('HDR remote switches to SDR and back', (tester) async {
    final session = _RemoteSession()..sourceColor = CastColor.pq;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('HDR (PQ)'), findsOneWidget);
    await tester.tap(find.text('SDR 兼容'));
    await tester.pumpAndSettle();
    expect(find.text('HDR (PQ) → SDR · H.264'), findsOneWidget);
    await tester.tap(find.text('原画'));
    await tester.pumpAndSettle();
    expect(session.sdrOutput, isFalse);
  });

  testWidgets('SDR and Dolby Vision do not offer unsupported mapping', (
    tester,
  ) async {
    for (final color in [CastColor.sdr, CastColor.dolbyVision]) {
      final session = _RemoteSession()..sourceColor = color;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CastRemotePage(
              key: ValueKey(color),
              session: session,
              onStop: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('SDR 兼容'), findsNothing);
    }
  });

  testWidgets('the remote displays resolution, bitrate and frame rate', (
    tester,
  ) async {
    final first = Completer<CastVideoFormat?>();
    final session = _RemoteSession()..pendingVideoFormat = first.future;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('倍速播放'), findsNothing);
    expect(find.byIcon(Icons.speed_rounded), findsNothing);
    expect(find.text('正在读取投屏信息…'), findsOneWidget);

    first.complete((
      width: 1920,
      height: 1080,
      bitrate: 950500,
      fps: 29.970029,
    ));
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 1920 × 1080'), findsOneWidget);
    expect(find.text('码率 950.5 kbps'), findsOneWidget);
    expect(find.text('帧率 29.97 帧/秒'), findsOneWidget);

    final next = Completer<CastVideoFormat?>();
    session
      ..pendingVideoFormat = next.future
      ..openMedia('http://127.0.0.1/next.m3u8');
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率 1920 × 1080'), findsNothing);
    expect(find.text('正在读取投屏信息…'), findsOneWidget);

    next.complete((width: null, height: null, bitrate: null, fps: 25.0));
    await tester.pumpAndSettle();
    expect(find.text('投屏分辨率未知'), findsOneWidget);
    expect(find.text('码率未知'), findsOneWidget);
    expect(find.text('帧率 25 帧/秒'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
