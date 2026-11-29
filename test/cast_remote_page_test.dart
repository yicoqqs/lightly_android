import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/cast_dialog.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/video_playlist.dart';

class _RemoteSession extends Fake implements CastSession {
  _RemoteSession({bool hasVolume = false})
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
  final volumeChanges = <int>[];
  Duration reported = const Duration(seconds: 25);
  int reportedVolume = 23;
  bool ignoresVolume = false;
  bool rejectsAllSpeedChanges = false;
  bool failsTransport = false;
  Future<int?>? pendingVolume;
  Future<void>? pendingSpeed;
  CastVolumeFailure? volumeError;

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
  String get mediaUrl => 'http://127.0.0.1/video.mp4';
  @override
  String get media => 'video.mp4';
  @override
  String get title => '视频';
  @override
  VideoPlaylist? get playlist => null;
  @override
  String? get playlistError => null;
  @override
  double get playbackSpeed => 1;
  @override
  bool rejectsPlaybackSpeed(double speed) =>
      speed == 2 || (rejectsAllSpeedChanges && speed != 1);

  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}

  @override
  Future<({Duration? position, Duration? duration})> positionInfo() async =>
      (position: reported, duration: const Duration(seconds: 100));
  @override
  Future<String> transportState() async {
    if (failsTransport) throw StateError('GetTransportInfo failed');
    return 'PLAYING';
  }

  @override
  Future<int?> getVolume() async {
    if (pendingVolume case final pending?) return pending;
    return reportedVolume;
  }

  @override
  Future<void> setVolume(int level) async {
    volumeChanges.add(level);
    if (volumeError case final error?) throw error;
    if (!ignoresVolume) reportedVolume = level;
  }

  @override
  Future<Duration> seek(Duration position) async {
    seeks.add(position);
    return position;
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    if (pendingSpeed case final pending?) return pending;
    throw const CastPlaybackSpeedFailure(
      '请求 1.5×（Play Speed=3/2）\nPlay · HTTP 500 · UPnP 501 · Action Failed',
    );
  }
}

void main() {
  final volumeSlider = find.byWidgetPredicate(
    (widget) => widget is Slider && widget.max == 100,
  );

  testWidgets('unavailable volume and speed have visible notices', (
    tester,
  ) async {
    final session = _RemoteSession()..rejectsAllSpeedChanges = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前投屏设备不支持音量调节'), findsOneWidget);
    expect(find.text('当前投屏设备不支持可选倍速'), findsOneWidget);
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
    expect(find.byTooltip('倍速播放'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('volume can be adjusted while a speed request is pending', (
    tester,
  ) async {
    final speed = Completer<void>();
    final session = _RemoteSession(hasVolume: true)
      ..pendingSpeed = speed.future;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: session, onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('倍速播放'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1.5×'));
    await tester.pumpAndSettle();

    expect(tester.widget<Slider>(volumeSlider).onChanged, isNotNull);
    await tester.tap(volumeSlider);
    await tester.pumpAndSettle();
    expect(session.volumeChanges, hasLength(1));
    expect(
      tester.widget<Slider>(volumeSlider).value,
      session.volumeChanges.single,
    );

    speed.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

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
    expect(find.text('–'), findsOneWidget);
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

  testWidgets('the speed menu exposes the renderer failure', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastRemotePage(session: _RemoteSession(), onStop: () async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('倍速播放'));
    await tester.pumpAndSettle();
    final rejected = find.widgetWithText(MenuItemButton, '2.0× · 电视不支持');
    expect(tester.widget<MenuItemButton>(rejected).onPressed, isNull);
    await tester.tap(find.text('1.5×'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Play Speed=3/2'), findsOneWidget);
    expect(find.textContaining('HTTP 500 · UPnP 501'), findsOneWidget);
    expect(find.text('电视未响应，请重试'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
