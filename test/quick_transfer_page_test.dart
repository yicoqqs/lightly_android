import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/lightly_palette.dart';
import 'package:lightly_android/quick_transfer_history_page.dart';
import 'package:lightly_android/quick_transfer_media.dart';
import 'package:lightly_android/quick_transfer_page.dart';
import 'package:lightly_android/quick_transfer_radar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('lightly/quick_transfer');
  const events = MethodChannel('lightly/quick_transfer/events');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final streamCalls = <MethodCall>[];

  setUp(() {
    calls.clear();
    streamCalls.clear();
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(events, (call) async {
      streamCalls.add(call);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  Future<void> emit(WidgetTester tester, Map<String, Object?> state) async {
    await messenger.handlePlatformMessage(
      events.name,
      codec.encodeSuccessEnvelope(state),
      (_) {},
    );
    await tester.pump();
  }

  Future<void> open(
    WidgetTester tester, {
    double pixelRatio = 1,
    bool disableAnimations = true,
    Future<List<Map<String, Object?>>> Function()? takeDownloads,
  }) async {
    tester.view.devicePixelRatio = pixelRatio;
    tester.view.physicalSize = Size(360 * pixelRatio, 680 * pixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: LightlyPalette.colors,
          splashFactory: InkRipple.splashFactory,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: disableAnimations),
          child: child!,
        ),
        home: QuickTransferPage(takeDownloads: takeDownloads),
      ),
    );
  }

  Future<void> emitDraft(WidgetTester tester, Map<String, Object?> draft) =>
      emit(tester, {'sendDraft': draft});

  Future<void> focusSender(WidgetTester tester) async {
    await tester.tap(find.byTooltip('收起接收区'));
    await tester.pumpAndSettle();
  }

  testWidgets('sending switches invitations and supports IPv6-only networks', (
    tester,
  ) async {
    final copied = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await open(tester);
    await focusSender(tester);
    final qr = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCYsAAAAASUVORK5CYII=',
    );
    final invitation = {
      'status': 'sharing',
      'shareId': 'dual',
      'qr': qr,
      'ticket': 'ipv4-ticket',
      'ipv6Qr': qr,
      'ipv6Ticket': 'ipv6-ticket',
    };
    await emit(tester, invitation);
    final copy = find.text('复制连接信息');
    final qrView = find.bySemanticsLabel('配对二维码');
    expect(find.text('正在使用当前 Wi-Fi'), findsOneWidget);
    expect(qrView, findsNothing);
    await tester.tap(copy);
    await tester.pump();

    await tester.tap(find.text('IPv6'));
    await tester.pump();
    await tester.tap(find.byTooltip('显示二维码'));
    await tester.pump();
    expect(qrView, findsOneWidget);
    await emit(tester, {...invitation, 'devices': <Map>[]});
    expect(find.text('正在使用公网 IPv6'), findsOneWidget);
    expect(qrView, findsOneWidget);
    await tester.tap(copy);
    await tester.pump();
    expect(copied, ['ipv4-ticket', 'ipv6-ticket']);

    await emit(tester, {
      'status': 'sharing',
      'shareId': 'ipv6-only',
      'ipv6Qr': qr,
      'ipv6Ticket': 'ipv6-only-ticket',
    });
    expect(find.text('IPv4'), findsNothing);
    expect(find.text('正在使用公网 IPv6'), findsOneWidget);
    expect(qrView, findsNothing);
    await tester.tap(copy);
    await tester.pump();
    expect(copied.last, 'ipv6-only-ticket');
  });

  testWidgets('the radar starts on entry and cancels on exit', (tester) async {
    await open(tester);
    expect(find.text('文件快传'), findsOneWidget);
    expect(find.text('正在搜索附近设备…'), findsOneWidget);
    expect(find.text('接收文件'), findsOneWidget);
    expect(calls.map((call) => call.method), ['search']);
    expect(streamCalls.last.method, 'listen');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(streamCalls.last.method, 'cancel');
  });

  testWidgets('the transfer home animates its sections and keeps the draft', (
    tester,
  ) async {
    await open(tester, disableAnimations: false);
    final toolbar = find.byType(AppBar);
    for (final label in ['扫码连接', '粘贴连接信息', '接收历史']) {
      expect(
        find.descendant(of: toolbar, matching: find.byTooltip(label)),
        findsOneWidget,
      );
    }
    expect(find.byTooltip('发送文件'), findsNothing);
    final sendHeader = find.text('发送文件');
    final openPosition = tester.getTopLeft(sendHeader).dy;

    await tester.tap(find.byTooltip('收起接收区'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final midwayPosition = tester.getTopLeft(sendHeader).dy;
    expect(midwayPosition, lessThan(openPosition));
    expect(find.byType(QuickTransferRadar), findsOneWidget);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(sendHeader).dy, lessThan(midwayPosition));
    expect(find.byType(QuickTransferRadar), findsNothing);

    await emitDraft(tester, {
      'status': 'selected',
      'files': 1,
      'contents': [
        {
          'path': ['保留.txt'],
          'folder': false,
        },
      ],
    });
    await emit(tester, {'status': 'results', 'offers': []});
    expect(find.text('保留.txt'), findsOneWidget);

    await tester.tap(find.byTooltip('收起发送区'));
    await tester.pumpAndSettle();
    expect(find.text('开始发送'), findsNothing);
    expect(find.text('保留.txt'), findsNothing);
    await tester.tap(find.byTooltip('展开发送区'));
    await tester.pumpAndSettle();
    expect(find.text('保留.txt'), findsOneWidget);
    expect(calls.map((call) => call.method), ['search']);
  });

  testWidgets('downloads enter the send list when the transfer home opens', (
    tester,
  ) async {
    final downloads = [
      {'path': '/Download/after.pdf'},
    ];
    await open(tester, takeDownloads: () async => downloads);
    await focusSender(tester);
    expect(calls.map((call) => call.method), ['search', 'addDownloadSources']);
    expect(calls.last.arguments, {'entries': downloads});
    await emitDraft(tester, {
      'status': 'selected',
      'files': 1,
      'contents': [
        {
          'path': ['after.pdf'],
          'folder': false,
          'bytes': 8,
        },
      ],
    });
    expect(find.text('after.pdf'), findsOneWidget);
    expect(calls.any((call) => call.method == 'startSend'), isFalse);
  });

  testWidgets(
    'radar directions stay stable until avatars start another round',
    (tester) async {
      Widget radar(List<Map<Object?, Object?>> offers) => MaterialApp(
        home: Scaffold(
          body: Center(
            child: QuickTransferRadar(
              offers: offers,
              scanning: true,
              onSelected: (_) {},
            ),
          ),
        ),
      );
      const sender = {'id': 'sender', 'name': '测试手机'};
      const hotspot = {'id': 'hotspot:test', 'name': '测试热点', 'kind': 'hotspot'};
      await tester.pumpWidget(radar([sender]));
      await tester.pump();
      final center = tester.getCenter(
        find.byIcon(Icons.wifi_tethering_rounded),
      );
      final senderAvatar = find.byKey(const ValueKey<Object?>('sender'));
      final hotspotAvatar = find.byKey(const ValueKey<Object?>('hotspot:test'));
      Offset position(Finder avatar) => tester.getCenter(avatar) - center;
      Offset direction(Finder avatar) {
        final offset = position(avatar);
        return offset / offset.distance;
      }

      final start = position(senderAvatar);
      final startDirection = direction(senderAvatar);
      await tester.pump(const Duration(seconds: 1));
      expect(position(senderAvatar).distance, greaterThan(start.distance));
      expect(
        (direction(senderAvatar) - startDirection).distance,
        lessThan(0.01),
      );
      final senderPosition = position(senderAvatar);

      await tester.pumpWidget(radar([sender, hotspot]));
      expect(
        (position(senderAvatar) - senderPosition).distance,
        lessThan(0.01),
      );
      final hotspotPosition = position(hotspotAvatar);
      final hotspotDirection = direction(hotspotAvatar);
      await tester.pumpWidget(radar([hotspot, sender]));
      expect(
        (position(senderAvatar) - senderPosition).distance,
        lessThan(0.01),
      );
      expect(
        (position(hotspotAvatar) - hotspotPosition).distance,
        lessThan(0.01),
      );

      await tester.pump(const Duration(seconds: 9));
      expect(
        (direction(senderAvatar) - startDirection).distance,
        greaterThan(0.4),
      );
      expect(
        (direction(hotspotAvatar) - hotspotDirection).distance,
        greaterThan(0.4),
      );

      await tester.pumpWidget(radar([]));
      expect(senderAvatar, findsNothing);
      expect(hotspotAvatar, findsNothing);
    },
  );

  testWidgets(
    'sharing toggles the QR code and lets failed or cancelled receivers be removed',
    (tester) async {
      await open(tester);
      await focusSender(tester);
      expect(calls.last.method, 'search');
      final send = find.widgetWithText(FilledButton, '开始发送');
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      await tester.tap(find.text('从相册选择'));
      expect(calls.last.method, 'pickSendAlbum');

      await emitDraft(tester, {
        'status': 'selected',
        'files': 2,
        'bytes': 4096,
        'contents': [
          {
            'path': ['照片.jpg'],
            'folder': false,
            'bytes': 2048,
          },
          {
            'path': ['视频.mp4'],
            'folder': false,
            'bytes': 2048,
          },
        ],
      });
      expect(find.text('本次发送'), findsOneWidget);
      expect(find.bySemanticsLabel('照片.jpg'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('视频.mp4')), findsOneWidget);
      expect(calls.where((call) => call.method == 'send'), isEmpty);
      await tester.tap(send);
      expect(calls.last.method, 'send');
      expect(calls.last.arguments, isNull);
      final qr = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCYsAAAAASUVORK5CYII=',
      );
      final invitation = {
        'status': 'sharing',
        'shareId': 'share-1',
        'qr': qr,
        'bytes': 100,
      };
      await emit(tester, invitation);
      expect(find.text('本次发送'), findsOneWidget);
      expect(find.text('暂无接收设备'), findsOneWidget);
      final qrView = find.byWidgetPredicate(
        (widget) => widget is Image && widget.semanticLabel == '配对二维码',
      );
      expect(qrView, findsNothing);
      await tester.tap(find.byTooltip('显示二维码'));
      await tester.pump();
      final qrBytes = (tester.widget<Image>(qrView).image as MemoryImage).bytes;
      final devices = [
        {'id': 1, 'name': '一加 6', 'status': 'completed'},
        {
          'id': 2,
          'name': '荣耀',
          'address': '192.168.1.12',
          'status': 'receiving',
          'transferred': 65,
          'speed': 2048,
        },
        {'id': 3, 'name': '荣耀', 'address': '192.168.1.13', 'status': 'queued'},
        {'id': 4, 'name': '测试手机', 'status': 'choosing_location'},
      ];
      await emit(tester, {...invitation, 'devices': devices});
      expect(
        (tester.widget<Image>(qrView).image as MemoryImage).bytes,
        same(qrBytes),
      );
      expect(find.text('4 台设备 · 1 台已完成'), findsOneWidget);
      expect(find.text('一加 6'), findsOneWidget);
      expect(find.text('荣耀 · 192.168.1.12'), findsOneWidget);
      expect(find.text('荣耀 · 192.168.1.13'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('正在接收 65%'), findsOneWidget);
      expect(find.text('65 B / 100 B'), findsOneWidget);
      expect(find.text('2.0 KB/s'), findsOneWidget);
      expect(find.text('排队中'), findsOneWidget);
      expect(find.text('等待选择保存位置'), findsOneWidget);
      expect(find.text('允许发送'), findsNothing);
      final removeCancelled = find.byTooltip('删除已取消的设备');
      final removeFailed = find.byTooltip('删除接收失败的设备');
      expect(removeCancelled, findsNothing);
      expect(removeFailed, findsNothing);
      expect(calls.where((call) => call.method == 'send'), hasLength(1));
      await tester.tap(find.byTooltip('隐藏二维码'));
      await tester.pumpAndSettle();
      expect(qrView, findsNothing);
      expect(find.byTooltip('显示二维码'), findsOneWidget);
      await emit(tester, {
        ...invitation,
        'devices': [
          devices.first,
          {...devices[1], 'status': 'failed'},
          ...devices.skip(2),
        ],
      });
      expect(find.text('接收失败'), findsOneWidget);
      await tester.ensureVisible(removeFailed);
      await tester.pump();
      await tester.tap(removeFailed);
      expect(calls.last.method, 'removeReceiver');
      expect(calls.last.arguments, {'shareId': 'share-1', 'id': 2});
      await emit(tester, {
        ...invitation,
        'devices': [devices.first, ...devices.skip(2)],
      });
      expect(find.text('3 台设备 · 1 台已完成'), findsOneWidget);
      expect(find.text('接收失败'), findsNothing);
      expect(find.text('排队中'), findsOneWidget);
      expect(find.text('等待选择保存位置'), findsOneWidget);
      await tester.ensureVisible(find.text('停止发送'));
      await tester.pump();
      await tester.tap(find.text('停止发送'));
      expect(calls.last.method, 'stopSharing');
      final finished = {
        'status': 'share_finished',
        'shareId': 'share-1',
        'devices': [
          devices.first,
          {...devices[2], 'status': 'cancelled'},
        ],
      };
      await emit(tester, finished);
      expect(find.text('分享已结束'), findsOneWidget);
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('已取消'), findsOneWidget);
      expect(qrView, findsNothing);
      await tester.ensureVisible(removeCancelled);
      await tester.pump();
      await tester.tap(removeCancelled);
      expect(calls.last.method, 'removeReceiver');
      expect(calls.last.arguments, {'shareId': 'share-1', 'id': 3});
      await emit(tester, {
        ...finished,
        'devices': [devices.first],
      });
      expect(find.text('1 台设备 · 1 台已完成'), findsOneWidget);
      expect(find.text('已取消'), findsNothing);
      expect(find.text('已完成'), findsOneWidget);
    },
  );

  testWidgets('file picker adds files and folders in one selection', (
    tester,
  ) async {
    const parent = 'content://test/tree/work/document/work';
    const folder = 'content://test/tree/work/document/folder';
    const file = 'content://test/tree/work/document/file';
    const video = 'content://test/tree/work/document/preview';
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pickSendFolder' => {'name': '文档', 'uri': parent, 'folder': true},
        'listSendFolder' => [
          {'name': '资料', 'uri': folder, 'folder': true},
          {'name': '说明.txt', 'uri': file, 'folder': false, 'size': 42},
          {'name': '片段.mp4', 'uri': video, 'folder': false},
        ],
        _ => null,
      };
    });
    await open(tester);
    await focusSender(tester);
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    expect(find.text('尚未打开文件夹'), findsOneWidget);
    expect(find.textContaining('在 Android 系统界面授权后'), findsOneWidget);
    expect(find.text('从系统文件选择'), findsNothing);
    await tester.tap(find.text('打开文件夹'));
    await tester.pumpAndSettle();
    expect(find.text('尚未打开文件夹'), findsNothing);
    expect(
      calls.lastWhere((call) => call.method == 'listSendFolder').arguments,
      {'uri': parent},
    );
    await tester.tap(find.text('片段.mp4'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 1'), findsOneWidget);
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'playTransferVideo');
    expect(calls.last.arguments, {'entryUri': video, 'name': '片段.mp4'});
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, '资料'),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.tap(find.text('说明.txt'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('添加所选项目'));
    await tester.pumpAndSettle();

    expect(calls.last.method, 'addSendSources');
    expect(calls.last.arguments, {
      'entries': [
        {'uri': folder, 'folder': true},
        {'uri': file, 'folder': false},
      ],
    });
    expect(calls.where((call) => call.method == 'send'), isEmpty);
  });

  testWidgets('an authorized folder opens directly and can be added in full', (
    tester,
  ) async {
    const parent = 'content://test/tree/work/document/work';
    const file = 'content://test/tree/work/document/file';
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return switch (call.method) {
        'currentSendFolder' => {'name': '文档', 'uri': parent, 'folder': true},
        'listSendFolder' => [
          {'name': '说明.txt', 'uri': file, 'folder': false, 'size': 42},
        ],
        _ => null,
      };
    });
    await open(tester);
    await focusSender(tester);
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    expect(find.text('说明.txt'), findsOneWidget);
    expect(calls.where((call) => call.method == 'pickSendFolder'), isEmpty);
    await tester.tap(find.text('说明.txt'));
    await tester.pump();
    expect(find.text('添加整个文件夹'), findsNothing);
    await tester.tap(find.byTooltip('添加整个文件夹'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'addSendSources');
    expect(calls.last.arguments, {
      'entries': [
        {'uri': parent, 'folder': true},
      ],
    });
    expect(calls.where((call) => call.method == 'send'), isEmpty);
  });

  testWidgets(
    'Download breadcrumb and menu stay in-app and support system files',
    (tester) async {
      const root = 'lightly-download:/Download';
      const child = 'content://test/tree/lightly/document/lightly';
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        return switch (call.method) {
          'currentSendFolder' => {
            'name': 'Lightly',
            'folder': true,
            'uri': child,
            'parentNames': ['Download'],
          },
          'openSendDownloads' => {
            'name': 'Download',
            'folder': true,
            'uri': root,
            'parentNames': <String>[],
          },
          'listSendFolder' when call.arguments['uri'] == root => [
            {'name': 'Lightly', 'uri': '$root/Lightly', 'folder': true},
            {'name': 'file.txt', 'uri': 'content://test/file', 'folder': false},
          ],
          'listSendFolder' => [],
          'pickDownloadFiles' => ['content://test/a', 'content://test/b'],
          _ => null,
        };
      });
      await open(tester);
      await focusSender(tester);
      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();
      if (find.text('Download').evaluate().isEmpty) {
        await tester.tap(find.byTooltip('跳转到文件夹'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('Download'));
      await tester.pumpAndSettle();
      expect(find.text('file.txt'), findsOneWidget);
      await tester.tap(find.text('Lightly'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('file.txt'), findsOneWidget);
      await tester.tap(find.byTooltip('打开其他文件夹'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Download'));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'openSendDownloads'), hasLength(2));
      expect(calls.where((c) => c.method == 'pickSendFolder'), isEmpty);
      await tester.tap(find.text('file.txt'));
      await tester.tap(find.text('找不到文件？从系统选择文件'));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 项'), findsOneWidget);
      await tester.tap(find.text('添加所选项目'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'addSendSources');
      expect(calls.last.arguments['entries'], hasLength(3));
    },
  );

  testWidgets('folder breadcrumbs navigate and expose hidden ancestors', (
    tester,
  ) async {
    const root = 'content://test/tree/dcim/document/dcim';
    const camera = 'content://test/tree/dcim/document/camera';
    const album = 'content://test/tree/dcim/document/album';
    const file = 'content://test/tree/dcim/document/file';
    const albumName = '为了验证长路径折叠而添加的名称特别长的当前相册文件夹';
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return switch (call.method) {
        'currentSendFolder' => {
          'name': 'DCIM',
          'uri': root,
          'folder': true,
          'parentNames': <String>[],
        },
        'listSendFolder' => switch ((call.arguments as Map)['uri']) {
          root => [
            {'name': 'Camera', 'uri': camera, 'folder': true},
          ],
          camera => [
            {'name': albumName, 'uri': album, 'folder': true},
            {'name': '说明.txt', 'uri': file, 'folder': false, 'size': 42},
          ],
          _ => [],
        },
        _ => null,
      };
    });

    await open(tester);
    await focusSender(tester);
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Camera'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说明.txt'));
    await tester.tap(find.text('DCIM'));
    await tester.pumpAndSettle();
    expect(calls.last.arguments, {'uri': root});
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.text('手机存储'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'pickSendFolder');
    expect(calls.last.arguments, {'ancestor': 0});
    expect(find.text('Camera'), findsOneWidget);

    await tester.tap(find.text('Camera'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(albumName));
    await tester.pumpAndSettle();
    expect(find.text(albumName), findsOneWidget);
    expect(find.text('DCIM'), findsNothing);
    await tester.tap(find.byTooltip('跳转到文件夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('DCIM'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'listSendFolder');
    expect(calls.last.arguments, {'uri': root});
    expect(find.text('已选 1 项'), findsOneWidget);
  });

  testWidgets(
    'send picker restores the last subfolder and falls back if removed',
    (tester) async {
      const root = 'content://test/tree/work/document/work';
      const nested = 'content://test/tree/work/document/invoices';
      const file = 'content://test/tree/work/document/receipt';
      const subfolder = {'name': '发票', 'uri': nested, 'folder': true};
      var visited = false;
      var removed = false;
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        if (call.method == 'currentSendFolder') {
          return {
            'name': '文档',
            'uri': root,
            'folder': true,
            if (visited) 'subfolders': [subfolder],
          };
        }
        if (call.method == 'listSendFolder') {
          final args = call.arguments as Map;
          if (args['uri'] == root) return [if (!removed) subfolder];
          expect(args, {
            'uri': nested,
            'ancestors': [root],
          });
          if (removed) throw PlatformException(code: 'read_failed');
          visited = true;
          return [
            {'name': '收据.txt', 'uri': file, 'folder': false},
          ];
        }
        return null;
      });
      Future<void> openPicker() async {
        await tester.tap(find.text('选择文件'));
        await tester.pumpAndSettle();
      }

      Future<void> addReceipt() async {
        await tester.tap(find.text('收据.txt'));
        await tester.pump();
        await tester.tap(find.text('添加所选项目'));
        await tester.pumpAndSettle();
      }

      await open(tester);
      await focusSender(tester);
      await openPicker();
      await tester.tap(find.text('发票'));
      await tester.pumpAndSettle();
      await addReceipt();

      await openPicker();
      expect(find.text('文档'), findsOneWidget);
      expect(find.text('发票'), findsOneWidget);
      expect(find.text('收据.txt'), findsOneWidget);
      expect(find.text('已选 0 项'), findsOneWidget);
      expect(calls.where((call) => call.method == 'pickSendFolder'), isEmpty);
      await addReceipt();

      removed = true;
      await openPicker();
      expect(find.text('文档'), findsOneWidget);
      expect(find.text('此目录为空'), findsOneWidget);
      expect(find.byTooltip('打开其他文件夹'), findsOneWidget);
      expect(find.text('无法读取目录，点击重试'), findsNothing);
    },
  );

  testWidgets('send preview supports grid, folder expansion and batch removal', (
    tester,
  ) async {
    final image = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCYsAAAAASUVORK5CYII=',
    );
    final adjacentImage = Completer<Uint8List>();
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return switch (call.method) {
        'previewTransferImage' =>
          ((call.arguments as Map)['path'] as List).last == '中间.png'
              ? adjacentImage.future
              : image,
        'readTransferThumbnail' => {
          'bytes': image,
          if ((call.arguments as Map)['video'] == true) 'durationMs': 5000,
        },
        _ => null,
      };
    });
    await open(tester);
    await focusSender(tester);
    await emitDraft(tester, {
      'status': 'selected',
      'files': 4,
      'directories': 1,
      'contents': [
        {
          'path': ['资料'],
          'folder': true,
        },
        {
          'path': ['资料', '说明.txt'],
          'folder': false,
          'bytes': 42,
        },
        {
          'path': ['首页.png'],
          'folder': false,
          'bytes': 100,
        },
        {
          'path': ['中间.png'],
          'folder': false,
          'bytes': 135,
        },
        {
          'path': ['片段.mp4'],
          'folder': false,
          'bytes': 147,
        },
      ],
    });
    expect(find.byType(SliverGrid), findsOneWidget);
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();
    expect(find.text('说明.txt'), findsNothing);
    await tester.tap(find.text('资料'));
    await tester.pump();
    expect(find.text('说明.txt'), findsOneWidget);
    await tester.tap(find.byTooltip('移除 说明.txt'));
    expect(calls.last.method, 'removeSendItems');
    expect(calls.last.arguments, {
      'paths': [
        ['资料', '说明.txt'],
      ],
    });
    await tester.pump();

    await tester.tap(find.byTooltip('表格视图'));
    await tester.pumpAndSettle();
    expect(find.byType(SliverGrid), findsOneWidget);
    expect(find.text('说明.txt'), findsOneWidget);
    expect(find.text('首页.png'), findsNothing);
    expect(find.text('片段.mp4'), findsNothing);
    expect(find.byTooltip('移除 首页.png'), findsNothing);
    expect(find.byTooltip('移除 片段.mp4'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Image && widget.image is MemoryImage,
      ),
      findsNWidgets(3),
    );
    expect(find.text('00:05'), findsOneWidget);
    await tester.longPress(find.bySemanticsLabel('首页.png'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('查看图片').first);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.text('1 / 3'), findsOneWidget);
    expect(
      calls
          .where((call) => call.method == 'previewTransferImage')
          .map((call) => ((call.arguments as Map)['path'] as List).last),
      containsAll(['首页.png', '中间.png']),
    );
    await tester.drag(find.byType(PageView), const Offset(-320, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
      find.descendant(of: find.byType(PageView), matching: find.byType(Image)),
      findsWidgets,
    );
    adjacentImage.complete(image);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(PageView), const Offset(-320, 0));
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pumpAndSettle();
    expect(
      calls.lastWhere((call) => call.method == 'playTransferVideo').arguments,
      {
        'path': ['片段.mp4'],
      },
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pump();
    await tester.tap(find.text('删除'));
    expect(calls.last.method, 'removeSendItems');
    expect(calls.last.arguments, {
      'paths': [
        ['资料'],
        ['资料', '说明.txt'],
        ['首页.png'],
        ['中间.png'],
        ['片段.mp4'],
      ],
    });
  });

  testWidgets(
    'send grid keeps three columns and its scroll position with mixed files',
    (tester) async {
      await open(tester, pixelRatio: 3, disableAnimations: false);
      await focusSender(tester);
      final photos = [
        for (var i = 0; i < 30; i++)
          {
            'path': ['照片$i.jpg'],
            'folder': false,
          },
      ];
      await emitDraft(tester, {
        'status': 'selected',
        'files': 30,
        'contents': photos,
      });
      await tester.pumpAndSettle();

      Finder thumbnail(int index) => find.byWidgetPredicate(
        (widget) =>
            widget is QuickTransferThumbnail &&
            widget.item.name == '照片$index.jpg',
      );
      final first = tester.getRect(thumbnail(0));
      final third = tester.getRect(thumbnail(2));
      expect(third.top, first.top);
      expect(
        tester.getRect(thumbnail(1)).left - first.right,
        closeTo(1 / 3, 0.001),
      );
      expect(
        tester.getRect(thumbnail(3)).top - first.bottom,
        closeTo(1 / 3, 0.001),
      );
      expect(
        find.descendant(of: thumbnail(0), matching: find.byType(ClipRRect)),
        findsNothing,
      );

      await emitDraft(tester, {
        'status': 'selected',
        'files': 31,
        'directories': 1,
        'contents': [
          ...photos,
          {
            'path': ['说明.txt'],
            'folder': false,
            'bytes': 42,
          },
          {
            'path': ['资料'],
            'folder': true,
          },
        ],
      });
      await tester.pumpAndSettle();
      expect(tester.getRect(thumbnail(0)), first);
      expect(tester.getRect(thumbnail(2)), third);

      final viewport = find.byType(CustomScrollView);
      await tester.drag(viewport, const Offset(0, -450));
      await tester.pumpAndSettle();
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(of: viewport, matching: find.byType(Scrollable))
                .first,
          )
          .position;
      final offset = position.pixels;
      expect(offset, greaterThan(0));
      final selected = thumbnail(13);
      final before = tester.getRect(selected);
      final delete = find.text('删除');
      final hiddenY = tester.getCenter(delete).dy;
      expect(delete.hitTestable(), findsNothing);

      await tester.longPress(selected);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      final slidingY = tester.getCenter(delete).dy;
      expect(slidingY, lessThan(hiddenY));
      expect(position.pixels, offset);
      expect(tester.getRect(selected), before);
      await tester.pumpAndSettle();
      expect(tester.getCenter(delete).dy, lessThan(slidingY));
      expect(delete.hitTestable(), findsOneWidget);
      expect(find.text('全选').hitTestable(), findsOneWidget);
      expect(position.pixels, offset);
      expect(tester.getRect(selected), before);
    },
  );

  testWidgets('receive history opens the contents of a recorded folder', (
    tester,
  ) async {
    var folderLocated = false;
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'receiveHistory') {
        return [
          {
            'id': 7,
            'sender': '测试手机',
            'receivedAt': 1700000000000,
            'location': '/Download/lightly/Transfers/Lightly-7',
            'files': 1,
            'folders': 1,
            'bytes': 42,
          },
        ];
      }
      if (call.method == 'receiveHistoryContents') {
        final path = (call.arguments as Map)['path'] as List;
        return path.isEmpty
            ? [
                {'name': '资料', 'folder': true},
              ]
            : [
                {'name': '说明.txt', 'folder': false, 'bytes': 42},
                {'name': '片段.mp4', 'folder': false, 'bytes': 73},
                {'name': '续集.mp4', 'folder': false, 'bytes': 81},
              ];
      }
      if (call.method == 'playTransferVideo' && !folderLocated) {
        throw PlatformException(code: 'transfer_folder_required');
      }
      if (call.method == 'locateTransferReceipt') {
        folderLocated = true;
        return true;
      }
      return null;
    });
    await open(tester);
    await tester.tap(find.byTooltip('接收历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试手机'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('缩略图视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
    expect(
      (grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount)
          .crossAxisCount,
      3,
    );
    expect(find.text('说明.txt'), findsOneWidget);
    expect(
      calls
          .lastWhere((call) => call.method == 'receiveHistoryContents')
          .arguments,
      {
        'id': 7,
        'path': ['资料'],
      },
    );
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is QuickTransferThumbnail && widget.item.name == '片段.mp4',
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('播放视频'));
    await tester.pumpAndSettle();
    expect(find.text('选择接收文件夹'), findsOneWidget);
    await tester.tap(find.text('选择文件夹'));
    await tester.pumpAndSettle();
    final preview = calls
        .where(
          (call) => [
            'playTransferVideo',
            'locateTransferReceipt',
          ].contains(call.method),
        )
        .toList();
    expect(preview.map((call) => call.method), [
      'playTransferVideo',
      'locateTransferReceipt',
      'playTransferVideo',
    ]);
    expect(preview.last.arguments, {
      'receiptId': 7,
      'path': ['资料', '片段.mp4'],
      'playlist': [
        {
          'receiptId': 7,
          'path': ['资料', '续集.mp4'],
        },
      ],
    });
  });

  testWidgets(
    'received files preview text, extract ZIP, and open APK installer',
    (tester) async {
      var writable = false;
      var extracted = false;
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'receiveHistoryContents':
            final path = (call.arguments as Map)['path'] as List;
            return path.length > 1
                ? [
                    {'name': '说明.txt', 'folder': false, 'bytes': 42},
                  ]
                : [
                    {
                      'name': 'client-config.yaml',
                      'folder': false,
                      'bytes': 22,
                    },
                    {'name': 'app.apk', 'folder': false, 'bytes': 64},
                    {'name': 'sample.zip', 'folder': false, 'bytes': 122},
                    if (extracted) {'name': 'sample (2)', 'folder': true},
                  ];
          case 'previewTransferText':
            return {'text': 'enabled: true\n', 'truncated': false};
          case 'extractTransferZip':
            if (!writable)
              throw PlatformException(code: 'transfer_folder_required');
            extracted = true;
            return 'sample (2)';
          case 'locateTransferReceipt':
            writable = true;
            return true;
          default:
            return null;
        }
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: QuickTransferReceiptPage(
            methods: methods,
            id: 7,
            title: '资料',
            location: '手机存储',
            path: ['资料'],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('client-config.yaml'));
      await tester.pumpAndSettle();
      expect(find.text('enabled: true\n'), findsOneWidget);
      expect(calls.last.arguments, {
        'receiptId': 7,
        'path': ['资料', 'client-config.yaml'],
      });
      expect(calls.last.method, 'previewTransferText');
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.text('app.apk'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'installTransferApk');
      expect(calls.last.arguments, {
        'receiptId': 7,
        'path': ['资料', 'app.apk'],
      });

      await tester.tap(find.text('sample.zip'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('解压到当前文件夹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('选择文件夹'));
      await tester.pumpAndSettle();
      final locate = calls.singleWhere(
        (call) => call.method == 'locateTransferReceipt',
      );
      expect(locate.arguments, {
        'receiptId': 7,
        'path': ['资料', 'sample.zip'],
        'write': true,
      });
      expect(find.text('sample (2)'), findsOneWidget);
      expect(find.text('说明.txt'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('sample (2)'), findsOneWidget);
    },
  );

  testWidgets('receiver without a code goes to the folder choice', (
    tester,
  ) async {
    await open(tester);
    expect(calls.last.method, 'search');
    await emit(tester, {
      'status': 'results',
      'wifi': true,
      'offers': [
        {'name': '测试手机', 'ticket': 'local-test-ticket'},
      ],
    });
    await tester.tap(find.text('测试手机'));
    await tester.pumpAndSettle();
    expect(find.text('输入配对码'), findsNothing);
    expect(calls.last.method, 'connect');
    expect(calls.last.arguments, {'ticket': 'local-test-ticket'});
    final invitation = {
      'status': 'confirm',
      'name': '测试手机',
      'items': [
        {
          'path': ['资料'],
          'folder': true,
        },
        {
          'path': ['资料', '说明.txt'],
          'bytes': 100,
        },
      ],
      'files': 1,
      'bytes': 100,
    };
    await emit(tester, invitation);
    final receive = find.widgetWithText(FilledButton, '接收');
    expect(find.text('未选择文件夹'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
    expect(tester.widget<FilledButton>(receive).onPressed, isNull);
    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    expect(find.text('说明.txt'), findsOneWidget);
    expect(find.text('请选择要接收的文件'), findsOneWidget);
    await tester.tap(find.text('说明.txt'));
    await tester.pump();
    expect(find.text('相册仅支持图片和视频'), findsOneWidget);
    await tester.tap(find.text('放入相册'));
    expect(calls.last.method, 'connect');
    await tester.tap(find.text('选择文件夹'));
    expect(calls.last.method, 'chooseDestination');
    await emit(tester, {...invitation, 'receiveFolder': '手机存储/Download/资料'});
    expect(find.text('保存到 手机存储/Download/资料'), findsOneWidget);
    expect(calls.last.method, 'chooseDestination');
    await tester.tap(receive);
    expect(calls.last.method, 'receiveToFolder');
    expect(calls.last.arguments, {
      'indices': [1],
    });
  });

  testWidgets(
    'same-name files can be replaced individually, all at once, or skipped',
    (tester) async {
      await open(tester);
      const details = {
        'status': 'receive_conflicts',
        'conflicts': [
          {'index': 1, 'path': '资料/a.txt', 'canOverwrite': true},
          {'index': 2, 'path': '资料/b.txt', 'canOverwrite': true},
          {'index': 3, 'path': '资料/c.txt', 'canOverwrite': false},
        ],
      };
      final overwrite = find.widgetWithText(FilledButton, '覆盖所选并继续');
      await emit(tester, {...details, 'conflictId': 'one'});
      expect(find.text('接收文件'), findsOneWidget);
      expect(find.text('发现同名项目'), findsOneWidget);
      expect(find.text('此项目无法覆盖，将跳过'), findsOneWidget);
      expect(tester.widget<FilledButton>(overwrite).onPressed, isNull);
      await tester.tap(find.text('资料/b.txt'));
      await tester.pump();
      await tester.tap(overwrite);
      expect(calls.last.method, 'resolveReceiveConflicts');
      expect(calls.last.arguments, {
        'id': 'one',
        'overwrite': [2],
      });

      await emit(tester, {...details, 'conflictId': 'all'});
      await tester.tap(find.text('覆盖全部同名文件'));
      await tester.pump();
      await tester.tap(overwrite);
      expect(calls.last.arguments, {
        'id': 'all',
        'overwrite': [1, 2],
      });

      await emit(tester, {...details, 'conflictId': 'skip'});
      await tester.tap(find.text('全部跳过'));
      expect(calls.last.arguments, {'id': 'skip', 'overwrite': <int>[]});
      await emit(tester, {
        'status': 'receiving',
        'files': 1,
        'bytes': 4194304,
        'transferred': 1048576,
        'speed': 1572864,
      });
      expect(find.text('1.0 MB / 4.0 MB'), findsOneWidget);
      expect(find.text('1.5 MB/s'), findsOneWidget);
      expect(find.textContaining('25%'), findsOneWidget);
      expect(find.text('正在接收'), findsOneWidget);
      expect(find.text('发现同名项目'), findsNothing);
      await emit(tester, {
        'status': 'received',
        'files': 1,
        'bytes': 120,
        'skipped': 3,
      });
      expect(find.text('接收完成'), findsOneWidget);
      expect(find.text('已跳过 3 项'), findsOneWidget);
      expect(calls.where((call) => call.method == 'search'), hasLength(1));
    },
  );

  testWidgets(
    'receiver distinguishes destination errors from a lost connection',
    (tester) async {
      await open(tester);
      await emit(tester, {
        'status': 'receive_error',
        'error': 'receive_folder_unreadable',
        'name': '测试手机',
      });
      expect(find.text('无法读取接收文件夹，请重新选择'), findsOneWidget);
      expect(find.text('文件快传'), findsNothing);
      expect(find.text('测试手机'), findsOneWidget);
      await emit(tester, {
        'status': 'receive_error',
        'error': 'receive_write_failed',
      });
      expect(find.text('无法写入接收位置，请检查文件夹权限和可用空间'), findsOneWidget);
      await emit(tester, {
        'status': 'receive_error',
        'error': 'receive_connection_lost',
      });
      expect(find.text('传输连接已断开，请重新连接发送方'), findsOneWidget);
      await emit(tester, {'status': 'receive_error', 'error': 'offer_expired'});
      expect(find.text('等待接收超时，可以重新开始发送'), findsOneWidget);
    },
  );

  testWidgets('receiving reuses the folder and can choose a new location', (
    tester,
  ) async {
    await open(tester);
    final invitation = {
      'status': 'confirm',
      'name': '测试手机',
      'files': 1,
      'receiveFolder': '手机存储/Download/快传',
      'items': [
        {
          'path': ['照片.png'],
          'albumSupported': true,
        },
      ],
    };
    await emit(tester, invitation);
    expect(find.text('保存到 手机存储/Download/快传'), findsOneWidget);
    final receive = find.widgetWithText(FilledButton, '接收');
    expect(tester.widget<FilledButton>(receive).onPressed, isNull);
    await tester.tap(find.text('全选'));
    await tester.pump();
    await tester.tap(receive);
    expect(calls.last.method, 'receiveToFolder');
    expect(calls.last.arguments, {
      'indices': [0],
    });
    await emit(tester, {...invitation, 'receiveFolderBusy': true});
    expect(tester.widget<FilledButton>(receive).onPressed, isNull);
    await emit(tester, {
      ...invitation,
      'receiveFolder': null,
      'receiveFolderUnavailable': true,
    });
    expect(find.text('文件夹不可写，请重新选择保存位置。'), findsOneWidget);
    await tester.tap(find.text('选择文件夹'));
    expect(calls.last.method, 'chooseDestination');
    await emit(tester, {...invitation, 'receiveFolder': '手机存储/Documents/照片'});
    expect(tester.widget<FilledButton>(receive).onPressed, isNotNull);
    await tester.tap(find.text('更改'));
    expect(calls.last.method, 'chooseDestination');
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('退出本次快传？'), findsOneWidget);
    await tester.tap(find.text('退出'));
    await tester.pumpAndSettle();
    expect(calls.where((call) => call.method == 'search'), hasLength(2));
  });

  testWidgets(
    'incoming selection survives view changes and supports all files',
    (tester) async {
      await open(tester);
      await emit(tester, {
        'status': 'confirm',
        'name': '测试手机',
        'receiveFolder': '手机存储/Download/快传',
        'selectFiles': false,
        'items': [
          {
            'path': ['照片.jpg'],
            'albumSupported': true,
          },
          {
            'path': ['资料'],
            'folder': true,
          },
          {
            'path': ['资料', '说明.txt'],
          },
          {
            'path': ['资料', '附录.txt'],
          },
        ],
        'files': 3,
      });
      final receive = find.widgetWithText(FilledButton, '接收');
      final album = find.widgetWithText(OutlinedButton, '放入相册');
      final folderCheck = find.byWidgetPredicate(
        (widget) => widget is Checkbox && widget.semanticLabel == '资料',
      );
      expect(tester.widget<FilledButton>(receive).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(album).onPressed, isNull);

      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选择 3 / 3 项'), findsOneWidget);
      expect(tester.widget<Checkbox>(folderCheck).value, isTrue);
      expect(tester.widget<OutlinedButton>(album).onPressed, isNull);
      await tester.tap(find.text('取消全选'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(receive).onPressed, isNull);

      await tester.tap(find.text('资料'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('说明.txt'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回上级文件夹'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(folderCheck).value, isNull);
      expect(find.text('此发送端会传输整批文件，手机只保存已选文件。'), findsOneWidget);

      await tester.tap(find.byTooltip('缩略图视图'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(folderCheck).value, isNull);
      await tester.tap(folderCheck);
      await tester.pumpAndSettle();
      expect(find.text('已选择 2 / 3 项'), findsOneWidget);
      await tester.tap(receive);
      expect(calls.last.method, 'receiveToFolder');
      expect(calls.last.arguments, {
        'indices': [2, 3],
      });
    },
  );

  testWidgets('receiver requests covers when switching to thumbnail view', (
    tester,
  ) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j6ioAAAAASUVORK5CYII=',
    );
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'readTransferThumbnail') {
        return {
          'bytes': png,
          if ((call.arguments as Map)['video'] == true) 'durationMs': 12000,
        };
      }
      return null;
    });
    await open(tester);
    await emit(tester, {
      'status': 'confirm',
      'name': '测试手机',
      'incomingId': 'test-offer',
      'files': 3,
      'items': [
        {
          'path': ['照片.png'],
          'mime': 'image/png',
        },
        {
          'path': ['视频.mp4'],
          'mime': 'video/mp4',
        },
        {
          'path': ['资料'],
          'folder': true,
        },
        {
          'path': ['资料', '说明.txt'],
        },
      ],
    });
    expect(find.text('照片.png'), findsOneWidget);
    final covers = () =>
        calls.where((call) => call.method == 'readTransferThumbnail');
    expect(covers(), isEmpty);

    await tester.tap(find.byTooltip('缩略图视图'));
    await tester.pumpAndSettle();
    final grid = tester.widget<SliverGrid>(find.byType(SliverGrid));
    expect(
      (grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount)
          .crossAxisCount,
      3,
    );
    expect(covers().map((call) => (call.arguments as Map)['incomingId']), [
      'test-offer',
      'test-offer',
    ]);
    expect(covers().map((call) => (call.arguments as Map)['index']), [0, 1]);
    expect(find.text('00:12'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Image && widget.image is MemoryImage,
      ),
      findsNWidgets(2),
    );
    final photoCheck = find.byWidgetPredicate(
      (widget) => widget is Checkbox && widget.semanticLabel == '照片.png',
    );
    expect(tester.widget<Checkbox>(photoCheck).shape, isA<CircleBorder>());
    expect(tester.getSize(photoCheck).shortestSide, greaterThanOrEqualTo(48));
    expect(tester.widget<Checkbox>(photoCheck).value, isFalse);
    await tester.tap(photoCheck);
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(photoCheck).value, isTrue);

    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    expect(find.text('说明.txt'), findsOneWidget);
    await tester.tap(find.byTooltip('返回上级文件夹'));
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();
    expect(find.text('照片.png'), findsOneWidget);
    expect(tester.widget<Checkbox>(photoCheck).value, isTrue);
    expect(calls.where((call) => call.method == 'chooseDestination'), isEmpty);
  });

  testWidgets(
    'receive history slides up batch actions and deletes selected receipts',
    (tester) async {
      final records = [
        for (final id in [1, 2, 3])
          {
            'id': id,
            'sender': '设备 $id',
            'receivedAt': 1700000000000,
            'location': '/Download/Lightly-$id',
            'files': 1,
            'folders': 0,
            'bytes': 42,
          },
      ];
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        if (call.method == 'deleteReceiveHistory') {
          final ids = (call.arguments as Map)['ids'] as List;
          records.removeWhere((record) => ids.contains(record['id']));
        }
        return records;
      });
      await tester.pumpWidget(
        const MaterialApp(home: QuickTransferHistoryPage(methods: methods)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('批量选择'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项'), findsOneWidget);
      await tester.tap(find.byTooltip('退出批量选择'));
      await tester.pumpAndSettle();
      final first = find.text('设备 1');
      final origin = tester.getTopLeft(first);
      final delete = find.text('删除');
      final hiddenY = tester.getCenter(delete).dy;
      expect(delete.hitTestable(), findsNothing);
      await tester.longPress(first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      final movingY = tester.getCenter(delete).dy;
      expect(movingY, lessThan(hiddenY));
      expect(tester.getTopLeft(first), origin);
      await tester.pumpAndSettle();
      expect(tester.getCenter(delete).dy, lessThan(movingY));
      expect(find.text('已选 1 项'), findsOneWidget);

      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 项'), findsOneWidget);
      await tester.tap(find.text('设备 2'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(calls.last.method, 'deleteReceiveHistory');
      expect(calls.last.arguments, {
        'ids': [1, 3],
      });
      expect(find.text('接收历史'), findsOneWidget);
      expect(first, findsNothing);
      expect(find.text('设备 2'), findsOneWidget);
      expect(find.text('设备 3'), findsNothing);
    },
  );

  testWidgets(
    'receiver can retry a pairing code and save media to the gallery',
    (tester) async {
      await open(tester);
      await emit(tester, {'status': 'pairing_code', 'name': '测试手机'});
      expect(find.text('输入配对码'), findsOneWidget);
      expect(find.text('放入相册'), findsNothing);
      await tester.enterText(find.byType(TextField), 'wrong');
      await tester.tap(find.text('配对连接'));
      expect(calls.last.method, 'submitPairingCode');
      expect(calls.last.arguments, {'pairingCode': 'wrong'});
      await emit(tester, {
        'status': 'pairing_code',
        'name': '测试手机',
        'invalid': true,
      });
      expect(find.text('配对码错误，请重试'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Lightly123');
      await tester.tap(find.text('配对连接'));
      expect(calls.last.arguments, {'pairingCode': 'Lightly123'});
      await emit(tester, {
        'status': 'confirm',
        'name': '测试手机',
        'items': [
          {
            'path': ['照片.jpg'],
            'albumSupported': true,
          },
          {
            'path': ['说明.txt'],
          },
        ],
        'files': 2,
      });
      expect(find.text('输入配对码'), findsNothing);
      await tester.tap(find.text('照片.jpg'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('放入相册'));
      expect(calls.last.method, 'receiveToAlbum');
      expect(calls.last.arguments, {
        'indices': [0],
      });
      await emit(tester, {'status': 'queued'});
      expect(find.text('排队中…'), findsOneWidget);
      await emit(tester, {'status': 'receiving', 'files': 1});
      expect(find.text('正在接收'), findsOneWidget);
    },
  );

  testWidgets('send offers enabling Wi-Fi or using a scanned fallback', (
    tester,
  ) async {
    await open(tester);
    await focusSender(tester);
    await tester.enterText(find.byType(TextField), ' Lightly123 ');
    await emit(tester, {'status': 'sender_wifi_disabled'});
    await tester.tap(find.text('开启 Wi-Fi'));
    expect(calls.last.method, 'enableWifi');
    await tester.pump();
    await tester.tap(find.text('使用系统热点'));
    expect(calls.last.method, 'send');
    expect(calls.last.arguments, {
      'systemHotspotOnly': true,
      'pairingCode': 'Lightly123',
    });

    await emit(tester, {
      'status': 'error',
      'error': 'hotspot_busy',
      'hasSelection': true,
    });
    expect(find.text('当前 Wi-Fi 模式与临时热点冲突，可稍后重试'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '开始发送'))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.text('使用系统热点'));
    expect(calls.last.method, 'send');
    expect(calls.last.arguments, {
      'systemHotspotOnly': true,
      'pairingCode': 'Lightly123',
    });

    await emit(tester, {'status': 'sharing', 'hotspot': true});
    expect(find.text('热点由系统分配，点二维码图标后请接收方扫码连接。'), findsOneWidget);
    await emit(tester, {
      'status': 'sharing',
      'hotspot': true,
      'discoverableHotspot': true,
    });
    expect(find.text('接收方可搜索热点，也可点二维码图标后扫码连接。'), findsOneWidget);
  });

  testWidgets('the receiver can enable Wi-Fi and retry a hotspot connection', (
    tester,
  ) async {
    await open(tester);
    await emit(tester, {'status': 'wifi_disabled'});
    expect(find.byTooltip('扫码连接'), findsOneWidget);
    const ticket = '{"host":"2001:db8::42","port":1234}';
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': ' $ticket '};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byTooltip('粘贴连接信息'));
    await tester.pump();
    expect(calls.last.method, 'connect');
    expect(calls.last.arguments, {'ticket': ticket});
    await tester.tap(find.text('开启 Wi-Fi'));
    expect(calls.last.method, 'enableWifi');

    await emit(tester, {'status': 'joining_hotspot'});
    expect(find.text('如果系统弹出连接确认，点击连接即可。'), findsOneWidget);
    expect(find.text('打开 Wi-Fi 设置'), findsNothing);

    await emit(tester, {
      'status': 'manual_wifi',
      'error': 'hotspot_connect_failed',
      'ssid': 'Lightly-H5QB2',
      'password': '6PFH7CEK',
      'canRetry': true,
    });
    expect(find.text('未能自动加入热点'), findsOneWidget);
    await tester.tap(find.text('重试自动连接'));
    expect(calls.last.method, 'retryHotspot');
  });

  testWidgets(
    'radar identifies LAN devices and uses borders for connection status',
    (tester) async {
      Color avatarBorder(IconData icon) {
        final avatar = tester.widget<Container>(
          find.ancestor(
            of: find.byIcon(icon),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).shape == BoxShape.circle,
            ),
          ),
        );
        final decoration = avatar.decoration as BoxDecoration;
        return (decoration.border as Border).top.color;
      }

      const mobile = {
        'id': 'lan',
        'name': '测试设备',
        'ticket': 'lan-ticket',
        'deviceType': 'mobile',
      };
      await open(tester);
      await emit(tester, {
        'status': 'results',
        'hotspotScan': 'permission',
        'offers': [mobile],
      });
      expect(find.byIcon(Icons.smartphone_rounded), findsOneWidget);
      expect(calls.map((call) => call.method), ['search']);
      await tester.tap(find.text('授予定位权限'));
      await tester.pump();
      expect(calls.last.method, 'enableHotspotScan');
      await emit(tester, {'status': 'results', 'hotspotScan': 'location'});
      expect(find.text('开启系统定位'), findsOneWidget);

      calls.clear();
      await emit(tester, {
        'status': 'results',
        'hotspotScan': 'active',
        'offers': [
          mobile,
          {
            'id': 'pc',
            'name': 'yico-computer',
            'ticket': 'pc-ticket',
            'requiresCode': true,
          },
          {
            'id': 'hotspot:12:34:56:78:90:ab',
            'name': 'DIRECT-QT-Lightly',
            'kind': 'hotspot',
          },
        ],
      });
      expect(find.text('可直接接收'), findsNothing);
      expect(find.text('需连接热点'), findsNothing);
      expect(find.text('输入配对码'), findsNothing);
      final semantics = tester.ensureSemantics();
      try {
        await tester.pump();
        expect(find.bySemanticsLabel('测试设备 · 可直接接收'), findsOneWidget);
        expect(find.bySemanticsLabel('yico-computer · 输入配对码'), findsOneWidget);
        expect(
          find.bySemanticsLabel('DIRECT-QT-Lightly · 需连接热点'),
          findsOneWidget,
        );
      } finally {
        semantics.dispose();
      }
      expect(avatarBorder(Icons.smartphone_rounded), const Color(0xff25834f));
      expect(avatarBorder(Icons.computer_rounded), LightlyPalette.colors.error);
      expect(avatarBorder(Icons.wifi_rounded), const Color(0xffb48312));
      expect(find.text('2 台发送设备 · 1 个快传热点'), findsOneWidget);
      expect(find.text('授予定位权限'), findsNothing);
      expect(find.text('开启系统定位'), findsNothing);
      expect(calls, isEmpty);
      await tester.tap(find.text('测试设备'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'connect');
      expect(calls.last.arguments, {'ticket': 'lan-ticket'});
      await tester.tap(find.text('DIRECT-QT-Lightly'));
      await tester.pump();
      expect(calls.last.method, 'joinHotspot');
      expect(calls.last.arguments, {'id': 'hotspot:12:34:56:78:90:ab'});

      await emit(tester, {'status': 'finding_hotspot'});
      expect(find.text('正在连接快传热点…'), findsOneWidget);
      expect(find.text('如果系统弹出连接确认，点击连接即可。'), findsOneWidget);
      expect(find.byTooltip('扫码连接'), findsOneWidget);

      await emit(tester, {
        'status': 'hotspot_connected',
        'ssid': 'DIRECT-QT-Lightly',
      });
      expect(find.text('接收文件'), findsOneWidget);
      expect(find.text('已连接热点，正在查找发送方…'), findsOneWidget);
      expect(find.byType(QuickTransferRadar), findsNothing);

      await emit(tester, {
        'status': 'hotspot_sender_choice',
        'offers': [
          {'id': 'local-share', 'name': '测试手机'},
          {'id': 'another-share', 'name': '测试平板'},
        ],
      });
      await tester.tap(find.text('测试手机'));
      await tester.pumpAndSettle();
      expect(calls.last.method, 'connectDiscoveredHotspot');
      expect(calls.last.arguments, {'id': 'local-share'});
    },
  );

  testWidgets(
    'an orphaned hotspot shows a receive error and can return to radar',
    (tester) async {
      await open(tester);
      await emit(tester, {'status': 'hotspot_connected'});
      await emit(tester, {
        'status': 'hotspot_receive_error',
        'error': 'hotspot_sender_not_found',
      });
      expect(find.text('接收文件'), findsOneWidget);
      expect(find.text('已连接热点，未找到正在发送的设备'), findsOneWidget);
      expect(find.text('扫码连接'), findsOneWidget);
      await tester.tap(find.text('返回雷达'));
      await tester.pump();
      expect(calls.last.method, 'search');
      await emit(tester, {'status': 'searching'});
      expect(find.byType(QuickTransferRadar), findsOneWidget);
    },
  );
}
