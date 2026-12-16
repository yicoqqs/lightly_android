import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/browser_sync.dart';
import 'package:lightly_android/live_tv_checks.dart';
import 'package:lightly_android/live_tv_page.dart';
import 'package:lightly_android/live_tv_playlist.dart';

const _playlist = '''
#EXTM3U
#EXTINF:-1 group-title="新闻",新闻台
http://tv.example/news.m3u8
#EXTINF:-1 group-title="体育",体育台
http://tv.example/sport.m3u8
''';

extension on LiveTvPlaylist {
  void save(File file) => file.writeAsStringSync(jsonEncode(toJson()));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(androidDownloads, null));

  testWidgets('imports text and uses the channel list in the Android player', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('lightly-tv-ui-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    final playback = Completer<Object?>();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      calls.add(call);
      return playback.future;
    });
    await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
    await tester.tap(find.text('导入 M3U'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('粘贴文本'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _playlist);
    await tester.tap(find.text('导入 M3U').last);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('2 个频道'), findsOneWidget);

    await tester.tap(find.text('体育台'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(LiveTvLibrary.read(file).current.selected, 1);
    await tester.tap(find.text('体育台').first);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.byTooltip('播放 体育台'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'playLiveTv');
    expect(calls.single.arguments['source'], 'http://tv.example/sport.m3u8');
    const codec = StandardMethodCodec();
    final reply = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      liveTvPlaylistChannel.name,
      codec.encodeMethodCall(const MethodCall('previous')),
      reply.complete,
    );
    final response = codec.decodeEnvelope((await reply.future)!) as Map;
    expect(response['currentIndex'], 0);
    expect(response['media']['path'], 'http://tv.example/news.m3u8');
    playback.complete(null);
    await tester.pumpAndSettle();
    expect(LiveTvLibrary.read(file).current.selected, 0);
  });

  testWidgets('imports a local playlist through the system document picker', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      expect(call.method, 'pickLiveTvPlaylist');
      return {'name': 'stations.m3u', 'bytes': utf8.encode(_playlist)};
    });
    await tester.pumpWidget(const MaterialApp(home: LiveTvPage()));
    await tester.tap(find.text('导入 M3U'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('2 个频道'), findsOneWidget);
    expect(find.text('体育台'), findsOneWidget);
  });

  testWidgets('keeps multiple imports and switches the live TV channel list', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final directory = Directory.systemTemp.createTempSync(
      'lightly-tv-sources-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      expect(call.method, 'pickLiveTvPlaylist');
      return {
        'name': '电影.m3u',
        'bytes': utf8.encode('电影台,http://tv.example/movies.m3u8'),
      };
    });

    await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
    await tester.tap(find.byTooltip('直播设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('粘贴文本'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _playlist);
    await tester.tap(find.widgetWithText(FilledButton, '导入 M3U'));
    await tester.pumpAndSettle();
    expect(find.text('粘贴的清单'), findsOneWidget);
    await tester.tap(find.text('本地文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();
    expect(find.text('粘贴的清单'), findsOneWidget);
    expect(find.text('电影.m3u'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('电影台'), findsOneWidget);
    expect(find.text('体育台'), findsNothing);
    await tester.enterText(find.byType(TextField), '不存在');
    await tester.pumpAndSettle();
    await tester.tap(find.text('电影.m3u'));
    await tester.pumpAndSettle();
    expect(find.text('切换直播源'), findsOneWidget);
    await tester.tap(find.text('粘贴的清单'));
    await tester.pumpAndSettle();

    expect(find.text('电影台'), findsNothing);
    expect(find.text('体育台'), findsOneWidget);
    expect(LiveTvLibrary.read(file).activeSource, 0);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
    expect(find.text('粘贴的清单'), findsOneWidget);
    expect(find.text('体育台'), findsOneWidget);
  });

  testWidgets(
    'deletes a saved source after confirmation and selects the next',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-delete-source-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final sync = BrowserSync(directory);
      addTearDown(sync.dispose);
      final profile = LiveTvProfile(directory);
      LiveTvLibrary()
          .importSource(LiveTvPlaylist.parse(_playlist, name: '第一源'))
          .importSource(
            LiveTvPlaylist.parse(
              '电影台,http://tv.example/movies.m3u8',
              name: '第二源',
              subscription: Uri.parse('https://tv.example/movies.m3u'),
            ),
          )
          .save(profile.legacy);

      await tester.pumpWidget(MaterialApp(home: LiveTvPage(sync: sync)));
      await tester.tap(find.byTooltip('直播设置'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('刷新订阅'), findsOneWidget);
      final delete = find.byTooltip('删除直播源 第二源');
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(find.text('删除直播源「第二源」？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(profile.read().sources, hasLength(2));
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('第二源'), findsNothing);
      expect(profile.read().current.name, '第一源');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('体育台'), findsOneWidget);
      expect(find.text('电影台'), findsNothing);
    },
  );

  testWidgets(
    'casts from the channel page and returns to the watched channel',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync('lightly-tv-cast-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      LiveTvPlaylist.parse(_playlist, name: 'Imported').save(file);
      final playback = Completer<Object?>();
      final discovery = Completer<Object?>();
      final plays = <Map>[];
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        expect(call.method, isNot('checkLiveTv'));
        if (call.method == 'playLiveTv') {
          plays.add(call.arguments as Map);
          if (plays.length == 1) return playback.future;
        }
        if (call.method == 'setCastDiscoveryEnabled' &&
            (call.arguments as Map)['enabled'] == true) {
          return discovery.future;
        }
        return null;
      });
      final picker = find.widgetWithText(AlertDialog, '投屏到电视');
      final close = find.widgetWithText(TextButton, '关闭');

      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('投屏 体育台'));
      await tester.pumpAndSettle();
      expect(picker, findsOneWidget);
      expect(plays, isEmpty);
      final castSelection = LiveTvLibrary.read(file).current;
      expect(castSelection.channels[castSelection.selected].name, '体育台');
      await tester.tap(close);
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('播放 新闻台'));
      await tester.pumpAndSettle();
      expect(plays.single['source'], 'http://tv.example/news.m3u8');
      const codec = StandardMethodCodec();
      final reply = Completer<ByteData?>();
      await messenger.handlePlatformMessage(
        liveTvPlaylistChannel.name,
        codec.encodeMethodCall(const MethodCall('next')),
        reply.complete,
      );
      expect(
        (codec.decodeEnvelope((await reply.future)!) as Map)['currentIndex'],
        1,
      );
      playback.complete({'cast': true, 'playing': false});
      await tester.pumpAndSettle();
      expect(picker, findsOneWidget);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(plays, hasLength(2));
      expect(plays.last, {
        'source': 'http://tv.example/sport.m3u8',
        'title': '体育台',
        'playing': false,
      });
      expect(LiveTvLibrary.read(file).current.selected, 1);
      discovery.complete(null);
      await tester.pump();
    },
  );

  testWidgets(
    'batch deletes selected channels across filters and keeps the subscription',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-delete-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      final subscription = Uri.parse('https://tv.example/playlist.m3u');
      LiveTvPlaylist.parse(
        '$_playlist\n#EXTINF:-1 group-title="影视",电影台\nhttp://tv.example/movie.m3u8',
        name: 'Imported',
        subscription: subscription,
      ).select(1).save(file);
      final search = find.byType(TextField);
      final alert = find.byType(AlertDialog);
      final confirmDelete = find.descendant(
        of: alert,
        matching: find.widgetWithText(TextButton, '删除'),
      );

      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.pumpAndSettle();
      await tester.enterText(search, '体育');
      await tester.tap(find.byTooltip('批量删除'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '体育',
      );
      await tester.tap(find.text('全选当前列表'));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      await tester.tap(find.text('取消全选当前列表'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项'), findsOneWidget);
      await tester.tap(find.text('体育台'));
      await tester.pumpAndSettle();
      await tester.enterText(search, '新闻');
      await tester.pumpAndSettle();
      await tester.tap(find.text('新闻台'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除选中的 2 个频道？'), findsOneWidget);
      await tester.tap(find.descendant(of: alert, matching: find.text('取消')));
      await tester.pumpAndSettle();
      expect(LiveTvLibrary.read(file).current.channels, hasLength(3));
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      await tester.tap(confirmDelete);
      await tester.pumpAndSettle();
      final remaining = LiveTvLibrary.read(file).current;
      expect(remaining.channels[remaining.selected].name, '电影台');
      expect(remaining.channels, hasLength(1));

      await tester.enterText(search, '');
      await tester.tap(find.byTooltip('批量删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前列表'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      await tester.tap(confirmDelete);
      await tester.pumpAndSettle();
      expect(find.text('此直播源没有频道'), findsOneWidget);
      final empty = LiveTvLibrary.read(file).current;
      expect(empty.channels, isEmpty);
      expect(empty.subscription, subscription);
      await tester.tap(find.byTooltip('直播设置'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('刷新订阅'), findsOneWidget);
    },
  );

  testWidgets('edits a checked channel in place and plays the saved stream', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final directory = Directory.systemTemp.createTempSync('lightly-tv-edit-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    final subscription = Uri.parse('https://tv.example/playlist.m3u');
    LiveTvPlaylist.parse(
      _playlist,
      name: 'Imported',
      subscription: subscription,
    ).select(1).save(file);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      calls.add(call);
      return call.method == 'checkLiveTv' ? 'playable' : null;
    });
    await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
    await tester.tap(find.byTooltip('检测频道'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '体育'));
    await tester.pumpAndSettle();
    final buttons = [
      find.byTooltip('投屏 体育台'),
      find.byTooltip('播放 体育台'),
      find.byTooltip('编辑 体育台'),
    ];
    final centers = buttons.map(tester.getCenter).toList();
    expect(centers.map((center) => center.dy).toSet(), hasLength(1));
    expect(
      centers.map((center) => center.dx),
      orderedEquals(centers.map((center) => center.dx).toList()..sort()),
    );
    await tester.tap(buttons.last);
    await tester.pumpAndSettle();

    final fields = find.byType(TextFormField);
    final currentValues = tester
        .widgetList<TextFormField>(fields)
        .map((field) => field.controller!.text)
        .toList();
    expect(currentValues, ['体育台', '体育', 'http://tv.example/sport.m3u8']);
    await tester.enterText(fields.at(0), ' 体育直播 ');
    await tester.enterText(fields.at(1), ' 收藏体育 ');
    await tester.enterText(fields.at(2), 'file:///tmp/sport.m3u8');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的 HTTP 或 HTTPS 地址'), findsOneWidget);
    expect(LiveTvLibrary.read(file).current.channels[1].name, '体育台');

    const newUrl = 'https://tv.example/new-sport.m3u8?quality=2160';
    await tester.enterText(fields.at(2), newUrl);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = LiveTvLibrary.read(file).current;
    expect(saved.subscription, subscription);
    expect(saved.selected, 1);
    expect(saved.channels.map((channel) => channel.name), ['新闻台', '体育直播']);
    expect(saved.channels[1].group, '收藏体育');
    expect(saved.channels[1].url.toString(), newUrl);
    expect(calls.where((call) => call.method == 'playLiveTv'), isEmpty);
    expect(find.widgetWithText(ChoiceChip, '收藏体育'), findsOneWidget);
    await tester.tap(find.byTooltip('播放 体育直播'));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'playLiveTv');
    expect((calls.last.arguments as Map)['source'], newUrl);
  });

  testWidgets(
    'adds and plays a named stream without replacing imported channels',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-manual-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      LiveTvPlaylist.parse(_playlist, name: 'Imported').save(file);
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        calls.add(call);
        return null;
      });
      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.tap(find.byTooltip('直播设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手动添加频道'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加并播放'));
      await tester.pumpAndSettle();
      expect(find.text('请输入频道名称'), findsOneWidget);
      expect(find.text('请输入有效的 HTTP 或 HTTPS 地址'), findsOneWidget);
      expect(calls, isEmpty);

      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), '自定义频道');
      await tester.enterText(
        fields.at(1),
        'https://39.134.176.148/PLTV/index.m3u8',
      );
      await tester.tap(find.text('添加并播放'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'playLiveTv');
      expect(calls.single.arguments, {
        'source': 'https://39.134.176.148/PLTV/index.m3u8',
        'title': '自定义频道',
      });
      final restored = LiveTvLibrary.read(file);
      expect(restored.sources.single.channels.map((channel) => channel.name), [
        '新闻台',
        '体育台',
      ]);
      expect(restored.current.channels.single.name, '自定义频道');
      expect(restored.current.channels.single.manual, isTrue);
    },
  );

  testWidgets(
    'skips timeout retries, confirms missing URLs, and retries decoders serially',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-queue-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      final channels = List.generate(
        10,
        (index) => '频道 $index,http://tv.example/$index.m3u8',
      );
      LiveTvPlaylist.parse(channels.join('\n'), name: 'Check').save(file);
      final attempts = <(String, bool, Completer<Object?>)>[];
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        if (call.method != 'checkLiveTv') return null;
        final reply = Completer<Object?>();
        final args = call.arguments as Map;
        attempts.add((
          Uri.parse(args['source'] as String).path,
          args['quick'] == true,
          reply,
        ));
        return reply.future;
      });

      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.pump();
      expect(attempts, isEmpty);
      expect(find.text('10 个频道'), findsOneWidget);
      await tester.tap(find.byTooltip('检测频道'));
      await tester.pump();
      expect(attempts, hasLength(4));
      attempts[0].$3.complete(null);
      attempts[1].$3.complete('missing');
      attempts[2].$3.complete('decoderBusy');
      attempts[3].$3.complete('decoderBusy');
      await tester.pump();
      expect(attempts, hasLength(8));
      for (final (_, _, reply) in attempts.skip(4).toList()) {
        reply.complete('playable');
      }
      await tester.pump();
      expect(attempts, hasLength(10));
      for (final (_, _, reply) in attempts.skip(8).toList()) {
        reply.complete('playable');
      }
      await tester.pump();
      expect(find.text('正在复检 3 个频道'), findsOneWidget);
      expect(attempts, hasLength(11));
      expect((attempts.last.$1, attempts.last.$2), ('/1.m3u8', true));
      attempts.last.$3.complete('missing');
      await tester.pump();
      expect(attempts, hasLength(12));
      expect((attempts.last.$1, attempts.last.$2), ('/2.m3u8', false));
      attempts.last.$3.complete('playable');
      await tester.pump();
      expect(attempts, hasLength(13));
      expect((attempts.last.$1, attempts.last.$2), ('/3.m3u8', false));
      attempts.last.$3.complete('playable');
      await tester.pumpAndSettle();
      expect(find.text('9 个频道'), findsOneWidget);
      expect(find.text('1 个频道暂未验证'), findsOneWidget);
      expect(
        attempts.where((attempt) => attempt.$1 == '/0.m3u8'),
        hasLength(1),
      );
    },
  );

  testWidgets(
    'keeps one recheck batch running off-route and while opening casting',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-background-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      final source = LiveTvPlaylist.parse(
        List.generate(10, (i) => '频道 $i,http://tv.example/$i.m3u8').join('\n'),
        name: 'Background',
      );
      source
          .withChecks({
            for (final (index, channel) in source.channels.indexed)
              channel.url: index == 0
                  ? LiveTvCheck.playable
                  : LiveTvCheck.unverified,
          })
          .save(file);
      final controller = LiveTvChecks(file: file);
      addTearDown(controller.dispose);
      final replies = <String, Completer<Object?>>{};
      final discovery = Completer<Object?>();
      var cancellations = 0;
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        if (call.method == 'cancelLiveTvChecks') cancellations++;
        if (call.method == 'checkLiveTv') {
          final args = call.arguments as Map;
          final address = args['source'] as String;
          expect(replies, isNot(contains(address)));
          expect(args['quick'], isFalse);
          final reply = replies[address] = Completer<Object?>();
          return reply.future;
        }
        if (call.method == 'setCastDiscoveryEnabled' &&
            (call.arguments as Map)['enabled'] == true) {
          return discovery.future;
        }
        return null;
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => LiveTvPage(file: file, checks: controller),
                  ),
                ),
                child: const Text('进入直播'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('进入直播'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新检测'));
      await tester.pump();
      expect(replies, hasLength(4));

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('进入直播'), findsOneWidget);
      for (final reply in replies.values.toList()) {
        reply.complete('playable');
      }
      await tester.pump();
      expect(replies, hasLength(8));

      await tester.tap(find.text('进入直播'));
      await tester.pumpAndSettle();
      expect(find.text('正在检测频道 5/10'), findsOneWidget);
      await tester.tap(find.byTooltip('投屏 频道 0'));
      await tester.pumpAndSettle();
      final picker = find.widgetWithText(AlertDialog, '投屏到电视');
      expect(picker, findsOneWidget);
      for (final reply in replies.values.skip(4).toList()) {
        reply.complete('playable');
      }
      await tester.pump();
      expect(replies, hasLength(9));
      replies.values.last.complete('playable');
      await tester.pumpAndSettle();
      expect(picker, findsOneWidget);
      expect(
        LiveTvLibrary.read(file).current.checks.values,
        everyElement(LiveTvCheck.playable),
      );
      expect(LiveTvLibrary.read(file).current.checks, hasLength(10));
      expect(cancellations, 0);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
      discovery.complete(null);
      await tester.pump();
      expect(find.text('重新检测'), findsNothing);
    },
  );

  test(
    'keeps source switches and edits made during a background scan',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-scan-edit-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      final library = LiveTvLibrary()
          .importSource(LiveTvPlaylist.parse(_playlist, name: '检测中的源'))
          .importSource(
            LiveTvPlaylist.parse(
              '电影台,http://tv.example/movie.m3u8',
              name: '另一来源',
            ),
          )
          .selectSource(0);
      library.save(file);
      final old = library.current.channels.last;
      final edited = LiveTvChannel(
        '新体育台',
        Uri.parse('http://tv.example/new.m3u8'),
        old.group,
      );
      final release = Completer<void>();
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        if (call.method != 'checkLiveTv') return null;
        await release.future;
        return (call.arguments as Map)['source'] == old.url.toString()
            ? 'missing'
            : 'playable';
      });
      final controller = LiveTvChecks(file: file);
      addTearDown(controller.dispose);
      final finished = Completer<void>();
      controller.addListener(() {
        if (controller.completion != null && !finished.isCompleted) {
          finished.complete();
        }
      });
      controller.start(library, retry: false);
      library
          .updateCurrent(library.current.updateChannel(1, edited))
          .selectSource(1)
          .save(file);
      release.complete();
      await finished.future.timeout(const Duration(seconds: 5));
      final saved = LiveTvLibrary.read(file);
      expect(saved.activeSource, 1);
      expect(saved.current.checks, isEmpty);
      expect(saved.sources[0].channels.map((channel) => channel.url), [
        library.current.channels.first.url,
        edited.url,
      ]);
      expect(saved.sources[0].checks, {
        library.current.channels.first.url: LiveTvCheck.playable,
      });
      expect(controller.completion?.removed, 0);
    },
  );

  testWidgets(
    'retains completed checks without rechecking when the page is reopened',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-tv-check-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/live-tv.json');
      LiveTvPlaylist.parse('''
直播一,http://tv.example/one.m3u8
下线频道,http://tv.example/gone.m3u8
超时频道,http://tv.example/slow.m3u8
''', name: 'Check').select(1).save(file);
      final checks = <String, int>{};
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        if (call.method != 'checkLiveTv') return null;
        final source = call.arguments['source'] as String;
        final count = checks.update(
          source,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        if (source.endsWith('/gone.m3u8')) return 'missing';
        if (source.endsWith('/slow.m3u8') && count == 1) return 'missing';
        if (source.endsWith('/slow.m3u8') && count == 2) return null;
        if (source.endsWith('/slow.m3u8')) {
          expect(call.arguments['quick'], isFalse);
        }
        return 'playable';
      });
      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.pumpAndSettle();
      expect(checks, isEmpty);
      expect(find.byTooltip('播放 下线频道'), findsOneWidget);
      expect(find.byTooltip('播放 超时频道'), findsOneWidget);
      await tester.tap(find.byTooltip('检测频道'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放 直播一'), findsOneWidget);
      expect(find.byTooltip('播放 下线频道'), findsNothing);
      expect(find.byTooltip('播放 超时频道'), findsNothing);
      expect(find.text('1 个频道暂未验证'), findsOneWidget);
      expect(checks['http://tv.example/gone.m3u8'], 2);
      expect(
        LiveTvLibrary.read(
          file,
        ).current.channels.map((channel) => channel.name),
        ['直播一', '超时频道'],
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
      await tester.pumpAndSettle();
      expect(checks['http://tv.example/one.m3u8'], 1);
      expect(checks['http://tv.example/slow.m3u8'], 2);
      expect(find.byTooltip('播放 超时频道'), findsNothing);
      expect(find.text('1 个频道暂未验证'), findsOneWidget);
      await tester.tap(find.text('重新检测'));
      await tester.pumpAndSettle();
      expect(checks['http://tv.example/one.m3u8'], 1);
      expect(checks['http://tv.example/slow.m3u8'], 3);
      expect(checks['http://tv.example/gone.m3u8'], 2);
      expect(find.byTooltip('播放 超时频道'), findsOneWidget);
    },
  );

  testWidgets('records a playback failure for only the source that failed', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'lightly-tv-failure-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/live-tv.json');
    final bad = Uri.parse('https://tv.example/one.m3u8');
    final good = Uri.parse('https://tv.example/two.m3u8');
    LiveTvPlaylist.parse('''
CCTV 2 财经,$bad
CCTV 2 财经,$good
''', name: 'Check')
        .withChecks({bad: LiveTvCheck.playable, good: LiveTvCheck.playable})
        .save(file);
    final playback = Completer<Object?>();
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      if (call.method != 'playLiveTv') return null;
      expect((call.arguments as Map)['source'], bad.toString());
      return playback.future;
    });
    await tester.pumpWidget(MaterialApp(home: LiveTvPage(file: file)));
    await tester.pumpAndSettle();
    expect(find.byTooltip('播放 CCTV 2 财经'), findsNWidgets(2));
    await tester.tap(find.byTooltip('播放 CCTV 2 财经').first);
    await tester.pump();

    const codec = StandardMethodCodec();
    final reply = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      liveTvPlaylistChannel.name,
      codec.encodeMethodCall(
        MethodCall('playbackFailed', {'source': bad.toString()}),
      ),
      reply.complete,
    );
    await reply.future;
    playback.complete(null);
    await tester.pumpAndSettle();
    expect(find.byTooltip('播放 CCTV 2 财经'), findsOneWidget);
    expect(find.text('1 个频道暂未验证'), findsOneWidget);
    final saved = LiveTvLibrary.read(file).current;
    expect(saved.channels, hasLength(2));
    expect(saved.checks, {
      bad: LiveTvCheck.unverified,
      good: LiveTvCheck.playable,
    });
  });
}
