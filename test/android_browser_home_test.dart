import 'dart:convert';
import 'dart:io';

import 'package:lightly_android/android_browser_home.dart';
import 'package:lightly_android/android_browser_profile.dart';
import 'package:lightly_android/android_storage.dart';
import 'package:lightly_android/bilibili_video_dialog.dart';
import 'package:lightly_android/browser_chrome.dart';
import 'package:lightly_android/browser_image_gallery.dart';
import 'package:lightly_android/browser_library_page.dart';
import 'package:lightly_android/browser_navigation.dart';
import 'package:lightly_android/browser_search_page.dart';
import 'package:lightly_android/browser_settings.dart';
import 'package:lightly_android/browser_tab_overview.dart';
import 'package:lightly_android/cast_dialog.dart';
import 'package:lightly_android/dlna_cast.dart';
import 'package:lightly_android/douyin_video_dialog.dart';
import 'package:lightly_android/main.dart' show DownloadApp;
import 'package:lightly_android/quick_transfer_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  String? sharedLink;
  List<String>? sharedFiles;
  String? savedSearchEngine;
  String? savedSearchHistory;
  String? scanResult;
  String? webViewChannel;
  bool delayWebFrame = false;
  final webNavigations = <String>[];
  final reloads = <Map<Object?, Object?>>[];
  List<String> legacyDesktopSites = [];
  final adFilterChanges = <Map<Object?, Object?>>[];
  final desktopRequests = <Map<Object?, Object?>>[];
  final desktopSites = <String>{};
  final savedImages = <Map<Object?, Object?>>[];
  final viewedImages = <Map<Object?, Object?>>[];
  final readImages = <Map<Object?, Object?>>[];
  final pageImageBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCYsAAAAASUVORK5CYII=',
  );

  setUp(() {
    sharedLink = null;
    sharedFiles = null;
    savedSearchEngine = null;
    savedSearchHistory = null;
    scanResult = null;
    webViewChannel = null;
    delayWebFrame = false;
    webNavigations.clear();
    reloads.clear();
    legacyDesktopSites = [];
    adFilterChanges.clear();
    desktopRequests.clear();
    desktopSites.clear();
    savedImages.clear();
    viewedImages.clear();
    readImages.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      final args = call.arguments as Map?;
      if (call.method == 'create') {
        final channel = 'clear_download/mobile_browser/${args!['id']}';
        webViewChannel = channel;
        Map? selectedPage;
        Future<void> publishPage(Map page) async {
          final url = page['url'] as String;
          await messenger.handlePlatformMessage(
            channel,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('page', {
                'id': page['id'],
                'url': url,
                'desktopSite': desktopSites.contains(Uri.parse(url).host),
                if (delayWebFrame) ...{'waitingForPage': true, 'progress': 10},
              }),
            ),
            (_) {},
          );
        }

        messenger.setMockMethodCallHandler(MethodChannel(channel), (
          call,
        ) async {
          if (call.method == 'desktopSites') {
            desktopSites
              ..clear()
              ..addAll((call.arguments as List).cast<String>());
            if (selectedPage case final page?) await publishPage(page);
            return null;
          }
          final args = call.arguments as Map;
          if (call.method == 'reload') {
            reloads.add(Map<Object?, Object?>.of(args));
            return null;
          }
          if (call.method == 'viewImage') {
            viewedImages.add(Map<Object?, Object?>.of(args));
            return null;
          }
          if (call.method == 'readGalleryImage') {
            readImages.add(Map<Object?, Object?>.of(args));
            return pageImageBytes;
          }
          if (call.method == 'adFilterState') {
            return {
              'enabled':
                  adFilterChanges.isEmpty ||
                  adFilterChanges.last['enabled'] == true,
              'canSelect': true,
            };
          }
          if (call.method == 'adFilterEnable') {
            adFilterChanges.add(Map<Object?, Object?>.of(args));
            return null;
          }
          if (call.method == 'desktopSiteKey') {
            desktopRequests.add(Map<Object?, Object?>.of(args));
            return Uri.parse(args['url'] as String).host;
          }
          if (call.method == 'select' || call.method == 'navigate') {
            if (args['url'] case final String url) {
              if (delayWebFrame) webNavigations.add(url);
              selectedPage = args;
              await publishPage(args);
            } else {
              selectedPage = null;
            }
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(MethodChannel(channel), null);
        });
        return 1;
      }
      if (call.method == 'resize') {
        return {'width': args!['width'], 'height': args['height']};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(androidDownloads, (call) async {
      switch (call.method) {
        case 'readBrowserData':
          return {
            'tabs': '["https://example.com/","", ""]',
            'searchEngine': savedSearchEngine,
            'searchHistory': savedSearchHistory,
            'legacyDesktopSites': legacyDesktopSites,
          };
        case 'clearLegacyDesktopSites':
          legacyDesktopSites = [];
          return null;
        case 'saveBrowserData':
          savedSearchEngine =
              (call.arguments as Map)['searchEngine'] as String? ??
              savedSearchEngine;
          return null;
        case 'takeIncomingLink':
          final link = sharedLink;
          sharedLink = null;
          return link;
        case 'takeIncomingSharedFiles':
          final files = sharedFiles;
          sharedFiles = null;
          return files;
        case 'takeDownloadsRequest':
          return false;
        case 'scanQrCode':
          return scanResult;
        case 'saveBrowserImage':
          savedImages.add(Map<Object?, Object?>.of(call.arguments as Map));
          return null;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(androidDownloads, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
  });

  testWidgets('search page and selection menu follow the system language', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('lightly-locale-');
    AndroidStorage.files = directory.path;
    addTearDown(() => directory.deleteSync(recursive: true));
    final dispatcher = tester.binding.platformDispatcher;
    addTearDown(dispatcher.clearLocalesTestValue);
    dispatcher.localesTestValue = const [Locale('zh', 'CN')];
    await tester.pumpWidget(const DownloadApp());
    await tester.pumpAndSettle();

    for (final (locale, title, cut, copy, paste, share) in const [
      (Locale('zh', 'CN'), '搜索', '剪切', '复制', '粘贴', '分享'),
      (Locale('zh', 'TW'), '搜尋', '剪下', '複製', '貼上', '分享'),
      (Locale('en', 'US'), 'Search', 'Cut', 'Copy', 'Paste', 'Share'),
    ]) {
      dispatcher.localesTestValue = [locale];
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BrowserAddressField).hitTestable());
      await tester.pumpAndSettle();
      final page = find.byType(BrowserSearchPage);
      expect(
        find.descendant(of: page, matching: find.text(title)),
        findsOneWidget,
      );
      final editor = find.descendant(
        of: page,
        matching: find.byType(TextField),
      );
      await tester.enterText(editor, 'example.com');
      await tester.pump();
      final localizations = MaterialLocalizations.of(tester.element(editor));
      expect(localizations.pasteButtonLabel, paste);
      expect(localizations.shareButtonLabel, share);
      final editable = tester.state<EditableTextState>(
        find.descendant(of: editor, matching: find.byType(EditableText)),
      );
      final render = editable.renderEditable;
      render.selectWordsInRange(
        from: render.localToGlobal(Offset(8, render.size.height / 2)),
        cause: SelectionChangedCause.tap,
      );
      expect(editable.showToolbar(), isTrue);
      await tester.pumpAndSettle();
      final toolbar = find.byType(AdaptiveTextSelectionToolbar);
      expect(
        find.descendant(of: toolbar, matching: find.text(cut)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: toolbar, matching: find.text(copy)),
        findsOneWidget,
      );

      Navigator.of(tester.element(page)).pop();
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byType(BrowserAddressField).hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('Search'), findsOneWidget);
    dispatcher.localesTestValue = const [Locale('zh', 'CN')];
    await tester.pumpAndSettle();
    expect(find.text('搜索'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a fresh launch opens only the home tab', (tester) async {
    const app = MaterialApp(
      home: AndroidBrowserHome(
        downloads: _emptyDownloads,
        onDownload: _ignoreDownload,
      ),
    );
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);
    await tester.tap(find.byTooltip('标签页').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('https://example.com/').hitTestable(), findsOneWidget);
    expect(find.byType(Dismissible), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    expect(find.text('轻').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('标签页').hitTestable());
    await tester.pumpAndSettle();
    final cards = tester
        .widget<BrowserTabOverview>(find.byType(BrowserTabOverview))
        .cards
        .value;
    expect(cards.map((card) => card.title), ['新标签页']);
    expect(cards.single.host, isNull);
  });

  test(
    'keyword queries use each provider and explicit addresses open directly',
    () {
      const keywords = '轻浏览器 & 测试';
      final sites = <String>[
        'www.baidu.com',
        'zh.wikipedia.org',
        'www.bing.com',
        'duckduckgo.com',
        'www.google.com',
        'www.perplexity.ai',
      ];
      for (final (index, engine) in BrowserSearchEngine.values.indexed) {
        final search = resolveBrowserInput(' $keywords ', engine: engine)!;
        expect(search.scheme, 'https');
        expect(search.host, sites[index]);
        expect(search.queryParameters.values.single, keywords);
        expect(
          resolveBrowserInput('https://example.com/test?q=1', engine: engine),
          Uri.parse('https://example.com/test?q=1'),
        );
        expect(
          resolveBrowserInput('example.com/test', engine: engine),
          Uri.parse('https://example.com/test'),
        );
      }
    },
  );

  testWidgets('the search card saves the selected engine across restarts', (
    tester,
  ) async {
    const home = MaterialApp(
      home: AndroidBrowserHome(
        downloads: _emptyDownloads,
        onDownload: _ignoreDownload,
      ),
    );
    await tester.pumpWidget(home);
    await tester.pumpAndSettle();
    expect(find.text('Bing'), findsOneWidget);
    await tester.tap(find.byTooltip('选择搜索引擎'));
    await tester.pump();
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pumpAndSettle();
    for (final engine in BrowserSearchEngine.values) {
      expect(find.text(engine.label).hitTestable(), findsOneWidget);
      expect(
        find
            .image(AssetImage('assets/search-engines/${engine.name}.png'))
            .hitTestable(),
        findsOneWidget,
      );
    }
    await tester.tap(find.text('百度'));
    await tester.pump();
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pumpAndSettle();
    expect(savedSearchEngine, 'baidu');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(home);
    await tester.pumpAndSettle();
    expect(find.text('百度'), findsOneWidget);
  });

  testWidgets(
    'search follows keyboard appearance and returns smoothly while the keyboard closes',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      savedSearchHistory = '["测试搜索","https://example.com"]';
      await tester.pumpWidget(
        const MaterialApp(
          home: AndroidBrowserHome(
            downloads: _emptyDownloads,
            onDownload: _ignoreDownload,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final homeField = find.byType(BrowserAddressField).hitTestable();
      final homeTop = tester.getTopLeft(homeField).dy;
      await tester.tap(homeField);
      await tester.pump();
      await tester.pump();
      expect(find.byType(BrowserSearchPage), findsOneWidget);

      final composer = find.descendant(
        of: find.byType(BrowserSearchPage),
        matching: find.byType(TextField),
      );
      expect(tester.getTopLeft(composer).dy, closeTo(homeTop, 4));
      await tester.pump(const Duration(milliseconds: 140));
      expect(tester.getTopLeft(composer).dy, closeTo(homeTop, 4));

      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 115));
      final movingTop = tester.getTopLeft(composer).dy;
      expect(movingTop, greaterThan(homeTop));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(composer).dy, greaterThan(movingTop));

      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pumpAndSettle();
      final config = tester.testTextInput.setClientArgs!;
      expect(config['inputType'], containsPair('name', 'TextInputType.text'));
      expect(config['enableSuggestions'], true);
      expect(config['obscureText'], false);
      expect(config['inputAction'], 'TextInputAction.search');
      expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);
      expect(
        tester.getCenter(find.text('测试搜索')).dy,
        lessThan(tester.getTopLeft(composer).dy),
      );
      expect(tester.getBottomRight(composer).dy, lessThan(844 - 320));

      const composition = TextEditingValue(
        text: '中文搜索',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      );
      tester.testTextInput.updateEditingValue(composition);
      await tester.pump();
      expect(tester.widget<TextField>(composer).controller!.value, composition);

      final docked = tester.getTopLeft(composer).dy;
      await tester.tap(find.byType(BackButton).hitTestable());
      await tester.pump();
      expect(tester.getTopLeft(composer).dy, closeTo(docked, 0.5));
      await tester.pump(const Duration(milliseconds: 80));
      final returning = tester.getTopLeft(composer).dy;
      expect(returning, lessThan(docked));

      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      await tester.pump();
      expect(tester.getTopLeft(composer).dy, closeTo(returning, 0.5));
      await tester.pump(const Duration(milliseconds: 80));
      final almostHome = tester.getTopLeft(composer).dy;
      expect(almostHome, lessThan(returning));

      // Android can finish dismissing the keyboard after the page has popped.
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(homeField).dy, closeTo(homeTop, 0.5));
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(homeField).dy, closeTo(homeTop, 0.5));
    },
  );

  testWidgets('browser settings exposes the shared sync form on Android', (
    tester,
  ) async {
    final profile = Directory.systemTemp.createTempSync('android_sync_ui_');
    addTearDown(() => profile.deleteSync(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: AndroidBrowserHome(
          profileDirectory: profile,
          downloads: _emptyDownloads,
          onDownload: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openHomeMenuAction(tester, '设置');
    await tester.tap(find.text('同步'));
    await tester.pumpAndSettle();
    expect(find.text('GitHub Gist'), findsOneWidget);
    expect(find.text('代码片段 ID'), findsOneWidget);
    expect(find.text('同步密码'), findsOneWidget);
  });

  testWidgets('home and search omit the image search shortcut', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('从相册选择'), findsNothing);
    expect(find.byTooltip('浏览历史').hitTestable(), findsOneWidget);
    expect(find.byTooltip('扫一扫').hitTestable(), findsOneWidget);
    await tester.tap(find.byType(BrowserAddressField).hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(BrowserSearchPage), findsOneWidget);
    expect(find.byTooltip('从相册选择'), findsNothing);
    await tester.enterText(
      find.byType(TextField).hitTestable(),
      'https://example.com/',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('搜索或打开').hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(BrowserSearchPage), findsNothing);
    expect(find.text('example.com').hitTestable(), findsOneWidget);
  });

  testWidgets('scan shows the decoded result before offering to open it', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pumpAndSettle();
    scanResult = 'https://example.com/scan';
    await tester.tap(find.byTooltip('扫一扫'));
    await tester.pumpAndSettle();
    expect(find.text('扫描结果'), findsOneWidget);
    expect(find.text(scanResult!), findsOneWidget);
    expect(find.text('打开网页'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    scanResult = '普通二维码文本';
    await tester.tap(find.byTooltip('扫一扫'));
    await tester.pumpAndSettle();
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('打开网页'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.longPress(find.byTooltip('扫一扫'));
    await tester.pumpAndSettle();
    expect(find.text('打开本地 PDF 或视频'), findsOneWidget);
  });

  testWidgets('a loaded page opens the shortcuts and the address editor', (
    tester,
  ) async {
    const transferEvents = MethodChannel('lightly/quick_transfer/events');
    const transferMethods = MethodChannel('lightly/quick_transfer');
    final transferCalls = <String>[];
    messenger.setMockMethodCallHandler(transferEvents, (_) async => null);
    messenger.setMockMethodCallHandler(transferMethods, (call) async {
      transferCalls.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(transferEvents, null));
    addTearDown(
      () => messenger.setMockMethodCallHandler(transferMethods, null),
    );
    final directory = Directory.systemTemp.createTempSync('lightly-web-menu-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final profile = AndroidBrowserProfile(directory);
    profile.bookmarkBar = true;
    profile.toggleBookmark('https://example.org/', '已有的测试书签');
    final work = profile.createFolder('工作', null);
    final reference = profile.createFolder('资料', work);
    const BrowserPreferences(
      homeUrl: 'https://www.baidu.com/',
    ).save(profile.preferencesFile);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final videoDownloads = <(Uri, String, Uri?, String?)>[];
    final videoOptions = <bool>[];
    final workDownloads = <String>[];
    final unfinishedDownloads = ValueNotifier<int>(1);
    addTearDown(unfinishedDownloads.dispose);
    Finder downloadCount(String value) =>
        find.descendant(of: find.byType(Badge), matching: find.text(value));
    await tester.pumpWidget(
      MaterialApp(
        home: AndroidBrowserHome(
          profileDirectory: directory,
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
          unfinishedDownloads: unfinishedDownloads,
          onVideoDownload:
              (url, title, page, userAgent, {required showOptions}) async {
                videoOptions.add(showOptions);
                if (showOptions) return null;
                if (url.path == '/unavailable.m3u8') return '无法创建测试下载';
                videoDownloads.add((url, title, page, userAgent));
                unfinishedDownloads.value++;
                return null;
              },
          onVideoWorkDownload: (work) async {
            workDownloads.add(work);
            unfinishedDownloads.value++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(downloadCount('1').hitTestable(), findsOneWidget);
    unfinishedDownloads.value = 0;
    await tester.pump();
    expect(find.byType(Badge), findsNothing);
    await _openExampleInNewTab(tester);
    await tester.tap(find.byTooltip('标签页').hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final overview = find.byType(BrowserTabOverview);
    expect(
      tester.widget<BrowserTabOverview>(overview).animation.value,
      allOf(greaterThan(0), lessThan(1)),
    );
    await tester.pumpAndSettle();
    final pageId = tester
        .widget<BrowserTabOverview>(overview)
        .cards
        .value
        .singleWhere((card) => card.host == 'example.com')
        .id;
    await tester.tap(find.text('https://example.com/').hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      tester.widget<BrowserTabOverview>(overview).animation.value,
      allOf(greaterThan(0), lessThan(1)),
    );
    await tester.pumpAndSettle();
    expect(overview, findsNothing);
    expect(find.text('已有的测试书签'), findsNothing);

    final address = find.bySemanticsLabel(RegExp('地址栏')).hitTestable();
    final menu = find.byTooltip('网页菜单').hitTestable();
    final toolbar = [
      find.byTooltip('主页').hitTestable(),
      find.byTooltip('标签页').hitTestable(),
      address,
      find.byTooltip('打开下载').hitTestable(),
      menu,
    ].map(tester.getCenter).toList();
    expect(toolbar.map((center) => center.dy).toSet(), hasLength(1));
    final leftToRight = toolbar.map((center) => center.dx).toList();
    expect(leftToRight, orderedEquals([...leftToRight]..sort()));
    expect(find.byTooltip('设置').hitTestable(), findsNothing);
    expect(find.byTooltip('书签管理').hitTestable(), findsNothing);

    final downloadEvent = messenger.handlePlatformMessage(
      webViewChannel!,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('videoAction', {
          'id': pageId,
          'action': 'download',
          'url': 'https://example.com/list.m3u8',
          'page': 'https://example.com/player#details',
          'userAgent': 'Test browser',
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(downloadCount('1').hitTestable(), findsOneWidget);
    expect(videoDownloads, [
      (
        Uri.parse('https://example.com/list.m3u8'),
        '网页视频',
        Uri.parse('https://example.com/player'),
        'Test browser',
      ),
    ]);
    await downloadEvent;
    await messenger.handlePlatformMessage(
      webViewChannel!,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('videoAction', {
          'id': pageId,
          'action': 'downloadOptions',
          'url': 'https://example.com/list.m3u8',
          'page': 'https://example.com/player',
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(videoOptions, [false, true]);
    expect(find.byType(SnackBar), findsNothing);
    expect(downloadCount('1').hitTestable(), findsOneWidget);

    Future<void> tapVideoDownload(Map<String, Object> data) async {
      await messenger.handlePlatformMessage(
        webViewChannel!,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('videoAction', {
            'id': pageId,
            'action': 'download',
            ...data,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    await tapVideoDownload({
      'page': 'https://www.bilibili.com/video/BV1GJ411x7h7/?p=2',
    });
    await tapVideoDownload({
      'url': 'https://v3-web.douyinvod.com/example.mp4',
      'page': 'https://www.douyin.com/recommend',
      'work': 'https://www.douyin.com/video/7706444912656534810',
    });
    expect(workDownloads, [
      'https://www.bilibili.com/video/BV1GJ411x7h7?p=2',
      'https://www.douyin.com/video/7706444912656534810',
    ]);
    expect(videoDownloads, hasLength(1));
    expect(find.byType(SnackBar), findsNothing);
    expect(downloadCount('3').hitTestable(), findsOneWidget);

    await tapVideoDownload({'url': 'https://example.com/unavailable.m3u8'});
    expect(find.text('无法创建测试下载'), findsOneWidget);
    expect(downloadCount('3').hitTestable(), findsOneWidget);
    unfinishedDownloads.value = 0;
    await tester.pump();
    expect(find.byType(Badge), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('打开下载').hitTestable());
    await tester.pumpAndSettle();
    expect(address, findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('example.com').hitTestable(), findsOneWidget);

    await tester.longPress(address);
    await tester.pumpAndSettle();
    expect(find.text('刷新网页'), findsOneWidget);
    expect(find.text('隐藏书签栏'), findsNothing);
    expect(find.text('显示书签栏'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(menu);
    await tester.pumpAndSettle();
    final shortcuts = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextButton),
    );
    expect(shortcuts, findsNWidgets(8));
    final firstRow = ['书签管理', '加入书签', '广告过滤', '刷新']
        .map(
          (label) => tester.getTopLeft(find.widgetWithText(TextButton, label)),
        )
        .toList();
    final secondRow = ['桌面版网站', '文件快传', '电视直播', '设置']
        .map(
          (label) => tester.getTopLeft(find.widgetWithText(TextButton, label)),
        )
        .toList();
    expect(firstRow.map((position) => position.dy).toSet(), hasLength(1));
    expect(secondRow.first.dy, greaterThan(firstRow.first.dy));
    expect(
      firstRow.map((position) => position.dx),
      orderedEquals([...firstRow.map((position) => position.dx)]..sort()),
    );
    expect(
      secondRow.map((position) => position.dx),
      firstRow.take(secondRow.length).map((position) => position.dx),
    );
    final liveTvShortcut = find.widgetWithText(TextButton, '电视直播');
    expect(liveTvShortcut.hitTestable(), findsOneWidget);
    expect(find.text('广告过滤').hitTestable(), findsOneWidget);
    expect(find.text('设置').hitTestable(), findsOneWidget);

    await tester.tap(find.text('刷新'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(reloads.single['id'], isA<int>());
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(liveTvShortcut);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.widgetWithText(AppBar, '电视直播'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('example.com').hitTestable(), findsOneWidget);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件快传'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('正在搜索附近设备…'), findsOneWidget);
    expect(transferCalls, ['search']);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('example.com').hitTestable(), findsOneWidget);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入书签'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('选择文件夹'), findsOneWidget);
    expect(find.text('书签顶层'), findsWidgets);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(profile.readBookmarks().map((bookmark) => bookmark.url), [
      'https://example.org/',
    ]);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入书签'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开 工作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择此文件夹'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      profile
          .readBookmarks()
          .singleWhere((bookmark) => bookmark.url == 'https://example.com/')
          .folder,
      reference,
    );

    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(find.text('已加入书签'), findsOneWidget);
    await tester.tap(find.text('书签管理'));
    await tester.pumpAndSettle();
    expect(find.text('书签').hitTestable(), findsOneWidget);
    expect(find.text('已有的测试书签').hitTestable(), findsOneWidget);
    expect(profile.bookmarkBar, isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('浏览器设置').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(address);
    await tester.pumpAndSettle();
    final composer = find.descendant(
      of: find.byType(BrowserSearchPage),
      matching: find.byType(TextField),
    );
    final editor = tester.widget<TextField>(composer);
    expect(editor.controller!.text, 'https://example.com/');
    expect(
      editor.controller!.selection,
      const TextSelection(baseOffset: 0, extentOffset: 20),
    );

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('主页').hitTestable());
    await tester.pump();
    expect(find.text('轻').hitTestable(), findsOneWidget);
    expect(address, findsNothing);
    expect(profile.preferences.homeUrl, 'https://www.baidu.com/');

    final tabCount = find.descendant(
      of: find.byTooltip('标签页').hitTestable(),
      matching: find.byType(Text),
    );
    final initialTabCount = tester.widget<Text>(tabCount).data;
    await _openHomeMenuAction(tester, '书签管理');
    await tester.tap(find.text('已有的测试书签'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('example.org').hitTestable(), findsOneWidget);
    expect(tester.widget<Text>(tabCount).data, initialTabCount);
  });

  testWidgets(
    'opens downloads as a page and preserves tasks without adding a tab',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 852));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const transferEvents = MethodChannel('lightly/quick_transfer/events');
      const transferMethods = MethodChannel('lightly/quick_transfer');
      final transferCalls = <String>[];
      messenger.setMockMethodCallHandler(transferEvents, (_) async => null);
      messenger.setMockMethodCallHandler(transferMethods, (call) async {
        transferCalls.add(call.method);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(transferEvents, null),
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(transferMethods, null),
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: AndroidBrowserHome(
            downloads: _downloadPageProbe,
            onDownload: _ignoreDownload,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(BrowserAddressField).hitTestable(), findsOneWidget);
      expect(find.text('轻').hitTestable(), findsOneWidget);
      expect(find.byTooltip('后退'), findsNothing);
      expect(find.byTooltip('前进'), findsNothing);
      expect(find.byTooltip('书签管理').hitTestable(), findsNothing);
      expect(find.byTooltip('设置').hitTestable(), findsNothing);
      final liveTv = find.byTooltip('电视直播').hitTestable();
      final transfer = find.byTooltip('文件快传').hitTestable();
      expect(
        find.descendant(
          of: liveTv,
          matching: find.byIcon(Icons.live_tv_outlined),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: transfer,
          matching: find.byIcon(Icons.bolt_rounded),
        ),
        findsOneWidget,
      );
      final toolbar = [
        find.byTooltip('标签页').hitTestable(),
        find.byTooltip('打开下载').hitTestable(),
        liveTv,
        transfer,
        find.byTooltip('菜单').hitTestable(),
      ].map(tester.getCenter).toList();
      expect(toolbar.map((center) => center.dy).toSet(), hasLength(1));
      final leftToRight = toolbar.map((center) => center.dx).toList();
      expect(leftToRight, orderedEquals([...leftToRight]..sort()));
      expect(
        tester.getCenter(find.byType(BrowserAddressField)).dy,
        lessThan(toolbar.first.dy),
      );
      await tester.tap(liveTv);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AppBar, '电视直播'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(liveTv, findsOneWidget);
      await tester.tap(transfer);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('文件快传'), findsOneWidget);
      expect(find.text('正在搜索附近设备…'), findsOneWidget);
      expect(transferCalls, ['search']);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('菜单'));
      await tester.pumpAndSettle();
      expect(find.text('书签管理'), findsOneWidget);
      expect(find.text('电视直播'), findsNothing);
      expect(find.text('设置'), findsOneWidget);
      expect(find.text('文件快传'), findsNothing);
      expect(find.text('加入书签'), findsNothing);
      expect(find.text('广告过滤'), findsNothing);
      await tester.tap(find.text('书签管理'));
      await tester.pumpAndSettle();
      expect(find.text('书签'), findsOneWidget);
      expect(find.text('历史'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await _openExampleInNewTab(tester, returnToHome: true);
      expect(find.text('任务 0').hitTestable(), findsNothing);
      final tabCounter = find.descendant(
        of: find.byTooltip('标签页').hitTestable(),
        matching: find.byType(Text),
      );
      final tabCount = tester.widget<Text>(tabCounter).data;
      await tester.tap(find.byTooltip('打开下载'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('标签页').hitTestable(), findsNothing);
      await tester.tap(find.text('添加任务'));
      await tester.pumpAndSettle();
      expect(find.text('任务 1').hitTestable(), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(BrowserAddressField).hitTestable(), findsOneWidget);
      expect(tester.widget<Text>(tabCounter).data, tabCount);
      await tester.tap(find.byTooltip('标签页').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('https://example.com/').hitTestable(), findsOneWidget);
      final overview = tester.widget<BrowserTabOverview>(
        find.byType(BrowserTabOverview),
      );
      expect(overview.cards.value.map((card) => card.title), [
        '新标签页',
        'https://example.com/',
      ]);
      await tester.tap(find.byTooltip('关闭全部标签页'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭全部'));
      await tester.pump();
      expect(find.text('新标签页'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.byType(BrowserAddressField).hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('打开下载').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('任务 1').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('返回网页'));
      await tester.pumpAndSettle();
      expect(find.text('轻').hitTestable(), findsOneWidget);
      expect(tester.widget<Text>(tabCounter).data, '1');
    },
  );

  testWidgets(
    'closing the final webpage or card goes straight to the home page',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        const MaterialApp(
          home: AndroidBrowserHome(
            downloads: _emptyDownloads,
            onDownload: _ignoreDownload,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final tabs = find.byTooltip('标签页');
      final overview = find.byType(BrowserTabOverview);
      await _openExampleInNewTab(tester, returnToHome: true);
      await tester.tap(tabs.hitTestable());
      await tester.pumpAndSettle();
      final initialHome = tester
          .widget<BrowserTabOverview>(overview)
          .cards
          .value
          .singleWhere((card) => card.host == null);

      final webpage = find.ancestor(
        of: find.text('https://example.com/'),
        matching: find.byType(Dismissible),
      );
      await tester.tap(
        find.descendant(of: webpage, matching: find.byTooltip('关闭标签页')),
      );
      await tester.pump();
      expect(find.text('新标签页'), findsNothing);
      await tester.pumpAndSettle();
      expect(overview, findsNothing);
      expect(find.byType(BrowserAddressField).hitTestable(), findsOneWidget);

      await tester.tap(tabs.hitTestable());
      await tester.pumpAndSettle();
      final last = tester
          .widget<BrowserTabOverview>(overview)
          .cards
          .value
          .single;
      expect(last.id, initialHome.id);

      await tester.tap(find.byTooltip('关闭标签页'));
      await tester.pumpAndSettle();
      expect(overview, findsNothing);
      expect(find.text('轻').hitTestable(), findsOneWidget);

      await tester.tap(tabs.hitTestable());
      await tester.pumpAndSettle();
      final home = tester
          .widget<BrowserTabOverview>(overview)
          .cards
          .value
          .single;
      expect(home.id, isNot(last.id));
      await tester.timedDrag(
        find.byType(Dismissible),
        const Offset(-230, 0),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();
      expect(overview, findsNothing);
      expect(find.byType(BrowserAddressField).hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'browsing history deletes entries and persists a confirmed clear',
    (tester) async {
      var savedHistory = jsonEncode([
        {'title': '第一条网页', 'url': 'https://example.com/first'},
        {'title': '第二条网页', 'url': 'https://example.com/second'},
        {'title': '第三条网页', 'url': 'https://example.org/third'},
      ]);
      var rejectSave = true;
      messenger.setMockMethodCallHandler(androidDownloads, (call) async {
        switch (call.method) {
          case 'readBrowserData':
            return {
              'history': savedHistory,
              'bookmarks': '[{"title":"已保存的书签","url":"https://example.net/"}]',
            };
          case 'saveBrowserData':
            final arguments = call.arguments as Map;
            if (arguments['commit'] == true) {
              expect(arguments.keys, unorderedEquals(['history', 'commit']));
              if (rejectSave) throw PlatformException(code: 'browser_data');
            }
            if (arguments['history'] case final String history) {
              savedHistory = history;
            }
            return null;
          default:
            return null;
        }
      });

      Future<void> openHistory() async {
        await tester.pumpWidget(
          const MaterialApp(
            home: AndroidBrowserHome(
              downloads: _emptyDownloads,
              onDownload: _ignoreDownload,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('浏览历史').hitTestable());
        await tester.pumpAndSettle();
      }

      await openHistory();
      final historyPage = find.byType(BrowserLibraryPage);
      expect(historyPage, findsOneWidget);
      expect(
        tester.widget<BrowserLibraryPage>(historyPage).history.value,
        hasLength(3),
      );
      final first = find.text('第一条网页');
      expect(first, findsOneWidget);
      final delete = find.descendant(
        of: find.ancestor(of: first, matching: find.byType(ListTile)),
        matching: find.byIcon(Icons.delete_outline),
      );
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(first, findsOneWidget);
      expect(find.text('无法保存浏览历史'), findsOneWidget);

      rejectSave = false;
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(first, findsNothing);
      expect(find.text('第二条网页'), findsOneWidget);
      expect(jsonDecode(savedHistory), hasLength(2));

      await tester.enterText(find.byType(TextField), '第二条');
      await tester.pumpAndSettle();
      expect(find.text('第三条网页'), findsNothing);
      final clear = find.text('清除浏览历史');
      await tester.tap(clear);
      await tester.pumpAndSettle();
      expect(find.text('将删除全部浏览历史。'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(jsonDecode(savedHistory), hasLength(2));

      await tester.tap(clear);
      await tester.pumpAndSettle();
      await tester.tap(find.text('清空'));
      await tester.pumpAndSettle();
      expect(find.text('暂无浏览历史'), findsOneWidget);
      expect(jsonDecode(savedHistory), isEmpty);

      await tester.pumpWidget(const SizedBox());
      await openHistory();
      expect(find.text('暂无浏览历史'), findsOneWidget);
      await tester.tap(find.text('书签'));
      await tester.pumpAndSettle();
      expect(find.text('已保存的书签'), findsOneWidget);
    },
  );

  testWidgets('bookmark library searches pages and animates inline folders', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('lightly-library-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final profile = AndroidBrowserProfile(directory);
    final file = File('${directory.path}/bookmarks.json');
    file.writeAsStringSync(jsonEncode({'https://example.com/': '示例网页'}));
    final folder = profile.createFolder('资料', null);
    final child = profile.createFolder('参考', folder);
    profile.toggleBookmark('https://example.org/', '参考网页');
    profile.updateBookmark(
      'https://example.org/',
      '参考网页',
      'https://example.org/',
      child,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: AndroidBrowserHome(
          profileDirectory: directory,
          downloads: _emptyDownloads,
          onDownload: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openHomeMenuAction(tester, '书签管理');
    final rootBookmark = find.text('示例网页');
    final folderRow = find.text('资料');
    final childRow = find.text('参考');
    final childBookmark = find.text('参考网页');
    expect(rootBookmark, findsOneWidget);
    expect(childRow, findsNothing);
    expect(childBookmark, findsNothing);
    await tester.enterText(find.byType(TextField), 'example.org');
    await tester.pumpAndSettle();
    expect(childBookmark, findsOneWidget);
    expect(rootBookmark, findsNothing);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    final collapsedY = tester.getTopLeft(rootBookmark).dy;
    await tester.tap(folderRow);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final openingY = tester.getTopLeft(rootBookmark).dy;
    await tester.pumpAndSettle();
    final expandedY = tester.getTopLeft(rootBookmark).dy;
    expect(openingY, greaterThan(collapsedY));
    expect(openingY, lessThan(expandedY));
    expect(
      tester.getTopLeft(childRow).dx,
      greaterThan(tester.getTopLeft(folderRow).dx),
    );
    expect(childBookmark, findsNothing);
    await tester.tap(childRow);
    await tester.pumpAndSettle();
    expect(childBookmark.hitTestable(), findsOneWidget);
    expect(rootBookmark.hitTestable(), findsOneWidget);

    await tester.tap(folderRow);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(rootBookmark).dy, greaterThan(collapsedY));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(rootBookmark).dy, collapsedY);
    expect(childRow, findsNothing);
    expect(childBookmark, findsNothing);
    await tester.enterText(find.byType(TextField), '资');
    await tester.pumpAndSettle();
    await tester.tap(folderRow);
    await tester.pumpAndSettle();
    expect(childBookmark.hitTestable(), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '资',
    );
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(rootBookmark.hitTestable(), findsOneWidget);

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('暂无浏览历史'), findsOneWidget);
    await tester.tap(find.text('书签'));
    await tester.pumpAndSettle();
    expect(childBookmark.hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('搜索书签'), findsNothing);

    final renamed = profile.renameFolder(folder, '项目');
    expect(
      profile
          .readLibrary()
          .entries
          .singleWhere((page) => page.url == 'https://example.org/')
          .folder,
      '$renamed ／ 参考',
    );
    profile.deleteFolder(renamed);
    expect(profile.readLibrary().entries.map((page) => page.folder), [
      null,
      null,
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('opening a bookmark shows loading and can retry a failed page', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync(
      'lightly-bookmark-load-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    const url = 'https://example.org/bookmark';
    AndroidBrowserProfile(directory).toggleBookmark(url, '示例书签');
    delayWebFrame = true;
    await tester.pumpWidget(
      MaterialApp(
        home: AndroidBrowserHome(
          profileDirectory: directory,
          downloads: _emptyDownloads,
          onDownload: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openHomeMenuAction(tester, '书签管理');
    await tester.tap(find.text('示例书签'));
    await tester.pumpAndSettle();
    expect(webNavigations, [url]);
    expect(find.text('正在加载网页…'), findsOneWidget);

    Future<void> publishPage(Map<String, Object> state) async {
      await messenger.handlePlatformMessage(
        webViewChannel!,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('page', {'id': 0, 'url': url, ...state}),
        ),
        null,
      );
      await tester.pumpAndSettle();
    }

    await publishPage({'progress': 100, 'waitingForPage': true});
    expect(find.text('正在加载网页…'), findsOneWidget);
    await publishPage({'progress': 100, 'loadFailed': true});
    expect(find.text('正在加载网页…'), findsNothing);
    expect(find.text('网页加载失败'), findsOneWidget);

    await tester.tap(find.text('重新加载'));
    await tester.pumpAndSettle();
    expect(webNavigations, [url, url]);
    expect(find.text('正在加载网页…'), findsOneWidget);
    await publishPage({'progress': 35, 'title': '网页首帧'});
    expect(find.text('正在加载网页…'), findsNothing);
    expect(find.text('网页加载失败'), findsNothing);
    expect(find.text('网页首帧'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('bookmark long press and edit menus use the folder tree', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final directory = Directory.systemTemp.createTempSync(
      'lightly-library-move-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final profile = AndroidBrowserProfile(directory);
    final work = profile.createFolder('工作', null);
    final history = ValueNotifier<List<AndroidBookmark>>(const []);
    addTearDown(history.dispose);
    final reference = profile.createFolder('参考', work);
    final archive = profile.createFolder('留档', null);
    const original = 'https://example.com/original';
    const revised = 'https://example.org/revised';
    profile.toggleBookmark(original, '待整理');
    expect(() => profile.moveFolder(work, reference), throwsFormatException);

    await tester.pumpWidget(
      MaterialApp(
        home: BrowserLibraryPage(
          profile: profile,
          fallback: const AndroidBookmarkLibrary(),
          history: history,
          sync: null,
          onBookmarksChanged: () {},
        ),
      ),
    );
    Future<void> openMenu(String name, String action) async {
      final row = find.ancestor(
        of: find.text(name),
        matching: find.byType(ListTile),
      );
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('书签操作')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(action).last);
      await tester.pumpAndSettle();
    }

    Finder inDialog(String label) => find.descendant(
      of: find.byType(AlertDialog).last,
      matching: find.text(label),
    );

    await tester.longPress(find.text('工作'));
    await tester.pumpAndSettle();
    expect(find.text('移动到…'), findsOneWidget);
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(inDialog('重命名文件夹'), findsOneWidget);
    await tester.tap(inDialog('取消'));
    await tester.pumpAndSettle();
    expect(find.text('编辑'), findsOneWidget);

    await tester.longPress(find.text('待整理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑名称和网址'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), '新名称');
    await tester.enterText(fields.at(1), '无效网址');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的名称和 HTTP 或 HTTPS 网址'), findsOneWidget);
    expect(profile.readLibrary().entries.single.url, original);

    await tester.enterText(fields.at(1), revised);
    await tester.tap(find.text('存放位置'));
    await tester.pumpAndSettle();
    expect(inDialog('参考'), findsNothing);
    await tester.tap(find.byTooltip('展开 工作'));
    await tester.pumpAndSettle();
    await tester.tap(inDialog('参考'));
    await tester.tap(inDialog('选择此文件夹'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(profile.readLibrary().entries.single, (
      id: revised,
      title: '新名称',
      url: revised,
      folder: reference,
    ));

    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    await openMenu('工作', '移动到…');
    expect(inDialog('工作'), findsNothing);
    expect(inDialog('参考'), findsNothing);
    await tester.tap(inDialog('留档'));
    await tester.pump();
    await tester.tap(inDialog('移动到这里'));
    await tester.pumpAndSettle();
    final moved = profile.readLibrary();
    expect(
      moved.folders,
      unorderedEquals([archive, '留档 ／ 工作', '留档 ／ 工作 ／ 参考']),
    );
    expect(moved.entries.single.folder, '留档 ／ 工作 ／ 参考');

    await tester.tap(find.text('留档').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('工作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('参考'));
    await tester.pumpAndSettle();
    await openMenu('参考', '重命名');
    await tester.enterText(find.byType(TextFormField), '新参考');
    await tester.tap(inDialog('保存'));
    await tester.pumpAndSettle();
    expect(find.text('新名称').hitTestable(), findsOneWidget);
    await openMenu('新参考', '新建文件夹');
    await tester.enterText(find.byType(TextFormField), '子目录');
    await tester.tap(inDialog('保存'));
    await tester.pumpAndSettle();
    expect(find.text('子目录').hitTestable(), findsOneWidget);
    expect(profile.readLibrary().folders, contains('留档 ／ 工作 ／ 新参考 ／ 子目录'));
    await openMenu('新名称', '移动到…');
    await tester.tap(inDialog('书签顶层'));
    await tester.pump();
    await tester.tap(inDialog('移动到这里'));
    await tester.pumpAndSettle();
    final atRoot = profile.readLibrary().entries.single;
    expect(atRoot.folder, isNull);
    expect(atRoot.id, revised);
    expect(atRoot.title, '新名称');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('system shares open the sender and replace the current draft', (
    tester,
  ) async {
    const transfer = MethodChannel('lightly/quick_transfer');
    const events = MethodChannel('lightly/quick_transfer/events');
    const codec = StandardMethodCodec();
    final requests = <MethodCall>[];
    var listeners = 0;
    messenger.setMockMethodCallHandler(transfer, (call) async {
      requests.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(events, (call) async {
      if (call.method == 'listen') listeners++;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(transfer, null);
      messenger.setMockMethodCallHandler(events, null);
    });

    Future<void> emit(Map<String, Object?> data) async {
      await messenger.handlePlatformMessage(
        events.name,
        codec.encodeSuccessEnvelope(data),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    Future<void> shareAgain(List<String> uris) async {
      sharedFiles = uris;
      await messenger.handlePlatformMessage(
        androidDownloads.name,
        codec.encodeMethodCall(const MethodCall('sharedFilesAvailable')),
        (_) {},
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    const firstFiles = [
      'content://share/report.pdf',
      'content://share/tasks.txt',
    ];
    sharedFiles = firstFiles;
    await tester.pumpWidget(
      const MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(QuickTransferPage), findsOneWidget);
    expect(find.byTooltip('展开接收区'), findsOneWidget);
    expect(requests.map((call) => call.method), [
      'search',
      'replaceSharedSources',
    ]);
    expect(requests.last.arguments, {'uris': firstFiles});
    await emit({
      'sendDraft': {
        'status': 'selected',
        'files': 2,
        'contents': [
          {
            'path': ['report.pdf'],
            'bytes': 32,
          },
          {
            'path': ['tasks.txt'],
            'bytes': 16,
          },
        ],
      },
    });
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('tasks.txt'), findsOneWidget);

    const replacement = ['content://share/latest.pdf'];
    await shareAgain(replacement);
    expect(listeners, 1);
    expect(requests.last.method, 'replaceSharedSources');
    expect(requests.last.arguments, {'uris': replacement});
    expect(find.text('report.pdf'), findsNothing);
    expect(find.text('tasks.txt'), findsNothing);
    await emit({
      'sendDraft': {
        'status': 'selected',
        'files': 1,
        'contents': [
          {
            'path': ['latest.pdf'],
            'bytes': 32,
          },
        ],
      },
    });
    expect(find.text('latest.pdf'), findsOneWidget);
    expect(find.text('开始发送'), findsOneWidget);

    await emit({'status': 'sharing', 'shareId': 'current-share'});
    final before = requests.length;
    const pending = ['content://share/next.pdf'];
    await shareAgain(pending);
    expect(find.text('停止发送'), findsOneWidget);
    expect(requests, hasLength(before));
    await emit({'status': 'share_finished', 'shareId': 'current-share'});
    await tester.tap(find.text('完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(requests.last.method, 'replaceSharedSources');
    expect(requests.last.arguments, {'uris': pending});
    expect(listeners, 1);
    expect(find.byType(QuickTransferPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shared links switch to downloads before opening the task', (
    tester,
  ) async {
    final links = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: AndroidBrowserHome(
          downloads: (_) => const Center(child: Text('下载管理')),
          onDownload: (request) async => links.add(request.url),
        ),
      ),
    );
    await tester.pumpAndSettle();
    sharedLink = 'https://example.com/file.zip';
    await messenger.handlePlatformMessage(
      androidDownloads.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('linksAvailable'),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(links, ['https://example.com/file.zip']);
    expect(find.text('下载管理').hitTestable(), findsOneWidget);
  });

  testWidgets('ad filtering offers an on-by-default switch for the site', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);
    final menu = find.byTooltip('网页菜单').hitTestable();
    Future<void> openFilter() async {
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('广告过滤').hitTestable());
      await tester.pumpAndSettle();
    }

    await openFilter();
    final toggle = find.widgetWithText(SwitchListTile, '自动过滤此网站广告');
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(find.text('手动隐藏页面元素'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(adFilterChanges.single, {
      'id': 1,
      'url': 'https://example.com/',
      'enabled': false,
    });
    await openFilter();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(find.text('手动隐藏页面元素'), findsNothing);
  });

  testWidgets('desktop site choices migrate and persist for each website', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('desktop_sites_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final profile = AndroidBrowserProfile(directory);
    legacyDesktopSites = ['legacy.example'];
    final app = MaterialApp(
      home: AndroidBrowserHome(
        downloads: _emptyDownloads,
        onDownload: _ignoreDownload,
        profileDirectory: directory,
      ),
    );
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    expect(legacyDesktopSites, isEmpty);
    expect(BrowserPreferences.loadDesktopSites(profile.preferencesFile), {
      'legacy.example',
    });
    await _openExampleInNewTab(tester);

    final menu = find.byTooltip('网页菜单').hitTestable();
    final toggle = find.widgetWithText(TextButton, '桌面版网站');
    final toggleState = find.ancestor(
      of: toggle,
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.toggled != null,
      ),
    );
    final checkmark = find.descendant(
      of: toggle,
      matching: find.byIcon(Icons.check_rounded),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(tester.widget<Semantics>(toggleState).properties.toggled, isFalse);
    expect(checkmark, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(desktopRequests.single, {'id': 1, 'url': 'https://example.com/'});
    expect(desktopSites, {'example.com', 'legacy.example'});

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(tester.widget<Semantics>(toggleState).properties.toggled, isTrue);
    expect(checkmark, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(desktopSites, {'legacy.example'});
    expect(BrowserPreferences.loadDesktopSites(profile.preferencesFile), {
      'legacy.example',
    });
  });

  testWidgets('casting a recognized work selects the TV before the video', (
    tester,
  ) async {
    messenger.setMockMethodCallHandler(androidQuarkLogin, (call) async {
      return call.method == 'hasDouyinSession' ? false : null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(androidQuarkLogin, null);
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);
    const douyinWork = 'https://www.douyin.com/video/7706444912656534810';
    const bilibiliWork = 'https://www.bilibili.com/video/BV1GJ411x7h7/?p=2';
    final television = CastDevice(
      name: '测试电视',
      model: '',
      manufacturer: '',
      location: Uri.parse('http://127.0.0.1/description.xml'),
      controlUrl: Uri.parse('http://127.0.0.1/control'),
      serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
    );

    for (final (page, work, directSource) in [
      ('https://www.douyin.com/recommend', douyinWork, null),
      (bilibiliWork, bilibiliWork, 'https://cdn.bilivideo.com/source.mpd'),
    ]) {
      final event = messenger.handlePlatformMessage(
        webViewChannel!,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('videoAction', {
            'id': 1,
            'action': 'cast',
            'page': page,
            'work': work,
            'url': directSource,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      final picker = find.byType(CastDevicePicker);
      expect(picker, findsOneWidget);
      expect(find.byType(DouyinVideoDialog), findsNothing);
      expect(find.byType(BilibiliVideoDialog), findsNothing);
      final result = tester
          .widget<CastDevicePicker>(picker)
          .onDevice(television);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      if (work == douyinWork) {
        final dialog = tester.widget<DouyinVideoDialog>(
          find.byType(DouyinVideoDialog),
        );
        expect(dialog.forCasting, isTrue);
        expect(dialog.link.uri.toString(), work);
      } else {
        final dialog = tester.widget<BilibiliVideoDialog>(
          find.byType(BilibiliVideoDialog),
        );
        expect(dialog.forCasting, isTrue);
        expect(dialog.link.page, 2);
      }
      await tester.tap(find.text('取消').hitTestable());
      await tester.pumpAndSettle();
      expect(await result, '请选择投屏设备');
      expect(picker, findsOneWidget);
      await tester.tap(find.text('关闭').hitTestable());
      await tester.pumpAndSettle();
      await event;
    }
  });

  for (final linked in [false, true]) {
    testWidgets(
      'long pressing a ${linked ? 'linked' : 'plain'} image saves its source to the gallery',
      (tester) async {
        final requests = <BrowserDownloadRequest>[];
        await tester.pumpWidget(
          MaterialApp(
            home: AndroidBrowserHome(
              downloads: _emptyDownloads,
              onDownload: (request) async => requests.add(request),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await _openExampleInNewTab(tester);
        const image = 'https://cdn.example.com/photo%20one.png?id=12';
        await messenger.handlePlatformMessage(
          webViewChannel!,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('imageOptions', {
              'id': 1,
              'url': image,
              'filename': 'photo one.png',
              'page': 'https://example.com/gallery#photo',
              'userAgent': 'Test browser',
              if (linked) 'link': 'https://example.com/details',
            }),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
        expect(find.text('在新标签页打开'), linked ? findsOneWidget : findsNothing);
        expect(savedImages, isEmpty);
        await tester.tap(find.text('保存到相册').hitTestable());
        await tester.pumpAndSettle();
        expect(requests, isEmpty);
        expect(find.text('已保存到相册'), findsOneWidget);
        expect(savedImages.single, {
          'url': image,
          'filename': 'photo one.png',
          'referer': 'https://example.com/',
          'userAgent': 'Test browser',
        });
      },
    );
  }

  for (final method in ['imageDownload', 'download']) {
    testWidgets('web image button uses the gallery through $method', (
      tester,
    ) async {
      final requests = <BrowserDownloadRequest>[];
      await tester.pumpWidget(
        MaterialApp(
          home: AndroidBrowserHome(
            downloads: _downloadPageProbe,
            onDownload: (request) async => requests.add(request),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openExampleInNewTab(tester);
      const image = 'https://cdn.example.com/photo@f_auto';
      await messenger.handlePlatformMessage(
        webViewChannel!,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall(method, {
            'id': 1,
            'url': image,
            'page': 'https://example.com/gallery',
            'mimeType': 'image/jpeg',
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      expect(find.byType(_DownloadPageProbe), findsNothing);
      expect(savedImages.single['url'], image);
      expect(find.text('已保存到相册'), findsOneWidget);
    });
  }

  testWidgets(
    'image viewer starts at the selected photo and saves the current slide',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: AndroidBrowserHome(
            downloads: _emptyDownloads,
            onDownload: _ignoreDownload,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openExampleInNewTab(tester);
      const first = 'https://cdn.example.com/one.jpg';
      const second = 'https://cdn.example.com/two.jpg';
      const third = 'https://cdn.example.com/three.jpg';
      const page = 'https://example.com/gallery';
      Future<void> emit(String method, Map<String, Object?> data) async {
        await messenger.handlePlatformMessage(
          webViewChannel!,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, data),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      await emit('imageOptions', {
        'id': 1,
        'url': second,
        'link': 'https://example.com/details',
        'page': page,
      });
      expect(find.text('在新标签页打开'), findsOneWidget);
      await tester.tap(find.text('查看图片').hitTestable());
      await tester.pumpAndSettle();
      expect(viewedImages.single, {'id': 1, 'url': second});

      await emit('imageGallery', {
        'id': 1,
        'url': second,
        'page': page,
        'images': [first, second, third],
        'userAgent': 'Test browser',
      });
      expect(find.text('2 / 3'), findsOneWidget);
      final gallery = find.byType(BrowserImageGallery);
      final viewer = find.descendant(
        of: gallery,
        matching: find.byType(PageView),
      );
      final saveButton = find.descendant(
        of: gallery,
        matching: find.byTooltip('保存到相册'),
      );
      expect(tester.getRect(viewer), tester.getRect(gallery));
      expect(find.text('保存到相册'), findsNothing);
      expect(
        find.descendant(
          of: saveButton,
          matching: find.byIcon(Icons.download_rounded),
        ),
        findsOneWidget,
      );
      double zoomScale() => tester
          .widget<Transform>(
            find.ancestor(
              of: viewer,
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Transform &&
                    widget.alignment == Alignment.topLeft &&
                    !widget.transformHitTests,
              ),
            ),
          )
          .transform
          .getMaxScaleOnAxis();

      await tester.fling(viewer, const Offset(-105, 0), 1400);
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
      final center = tester.getCenter(viewer);
      final left = await tester.startGesture(center.translate(-40, 0));
      await left.moveBy(const Offset(22, 0));
      await tester.pump();
      final right = await tester.startGesture(center.translate(40, 0));
      await left.moveBy(const Offset(-12, 0));
      await right.moveBy(const Offset(12, 0));
      await tester.pump();
      expect(zoomScale(), greaterThan(1.05));
      expect(find.text('3 / 3'), findsOneWidget);
      await left.moveBy(const Offset(15, 0));
      await right.moveBy(const Offset(-15, 0));
      await left.up();
      await right.up();
      await tester.pumpAndSettle();
      expect(zoomScale(), closeTo(1, 0.001));

      final tapPoint = center.translate(-80, 40);
      await tester.tapAt(tapPoint);
      await tester.pump(const Duration(milliseconds: 70));
      await tester.tapAt(tapPoint);
      await tester.pumpAndSettle();
      expect(zoomScale(), closeTo(2.5, 0.001));
      expect(
        tester.widget<PageView>(viewer).physics,
        isA<NeverScrollableScrollPhysics>(),
      );
      await tester.dragFrom(center, const Offset(100, 0));
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(zoomScale(), closeTo(1, 0.001));
      expect(tester.widget<PageView>(viewer).physics, isA<PageScrollPhysics>());
      await tester.tap(saveButton.hitTestable());
      await tester.pumpAndSettle();
      expect(savedImages.single, {
        'url': third,
        'filename': null,
        'referer': 'https://example.com/',
        'userAgent': 'Test browser',
      });
      await tester.fling(viewer, const Offset(95, 0), 1300);
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      await tester.tap(find.byType(BackButton).hitTestable().first);
      await tester.pumpAndSettle();
      expect(find.byType(BrowserImageGallery), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp('地址栏')).hitTestable(),
        findsOneWidget,
      );
    },
  );

  testWidgets('page image preview and album save use the same bytes', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: _ignoreDownload,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);
    const source = 'lightly-page-image:1';
    const document = 'test-document';
    await messenger.handlePlatformMessage(
      webViewChannel!,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('imageGallery', {
          'id': 1,
          'url': source,
          'images': [source],
          'page': 'https://example.com/gallery',
          'document': document,
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(find.text('1 / 1'), findsOneWidget);
    expect(readImages.single, {'id': 1, 'url': source, 'document': document});

    final photo = find.descendant(
      of: find.byType(BrowserImageGallery),
      matching: find.byType(Image),
    );
    expect(tester.widget<Image>(photo).fit, BoxFit.cover);
    await tester.tap(find.byTooltip('保存到相册').hitTestable());
    await tester.pumpAndSettle();
    expect(savedImages.single['bytes'], pageImageBytes);
    expect(readImages, hasLength(1));
  });

  testWidgets('WebView forwards HLS MIME and request context to downloads', (
    tester,
  ) async {
    final requests = <BrowserDownloadRequest>[];
    await tester.pumpWidget(
      MaterialApp(
        home: AndroidBrowserHome(
          downloads: _emptyDownloads,
          onDownload: (request) async => requests.add(request),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openExampleInNewTab(tester);
    await messenger.handlePlatformMessage(
      webViewChannel!,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('download', {
          'id': 1,
          'url': 'https://cdn.example.com/playlist?id=42',
          'filename': 'playlist',
          'page': 'https://example.com/player#details',
          'mimeType': 'application/vnd.apple.mpegurl',
          'userAgent': 'Test browser',
        }),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(requests.single, (
      url: 'https://cdn.example.com/playlist?id=42',
      filename: 'playlist',
      referer: Uri.parse('https://example.com/'),
      userAgent: 'Test browser',
      mimeType: 'application/vnd.apple.mpegurl',
    ));
  });
}

Future<void> _ignoreDownload(BrowserDownloadRequest request) async {}

Future<void> _openHomeMenuAction(WidgetTester tester, String label) async {
  await tester.tap(find.byTooltip('菜单').hitTestable());
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).hitTestable());
  await tester.pumpAndSettle();
}

Future<void> _openExampleInNewTab(
  WidgetTester tester, {
  bool returnToHome = false,
}) async {
  await tester.tap(find.byTooltip('标签页').hitTestable());
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('新建标签页').hitTestable());
  await tester.pumpAndSettle();
  await tester.tap(find.byType(BrowserAddressField).hitTestable());
  await tester.pumpAndSettle();
  await tester.enterText(
    find.descendant(
      of: find.byType(BrowserSearchPage),
      matching: find.byType(TextField),
    ),
    'https://example.com/',
  );
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
  if (returnToHome) {
    await tester.tap(find.byTooltip('标签页').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('新标签页').hitTestable());
    await tester.pumpAndSettle();
  }
}

Widget _emptyDownloads(VoidCallback onBack) => const SizedBox.shrink();

Widget _downloadPageProbe(VoidCallback onBack) => _DownloadPageProbe(onBack);

class _DownloadPageProbe extends StatefulWidget {
  const _DownloadPageProbe(this.onBack);

  final VoidCallback onBack;

  @override
  State<_DownloadPageProbe> createState() => _DownloadPageProbeState();
}

class _DownloadPageProbeState extends State<_DownloadPageProbe> {
  var taskCount = 0;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      IconButton(
        tooltip: '返回网页',
        onPressed: widget.onBack,
        icon: const Icon(Icons.arrow_back_rounded),
      ),
      Text('任务 $taskCount'),
      TextButton(
        onPressed: () => setState(() => taskCount++),
        child: const Text('添加任务'),
      ),
    ],
  );
}
