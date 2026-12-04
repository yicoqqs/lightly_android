import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_browser_profile.dart';
import 'android_storage.dart';
import 'bilibili_video.dart';
import 'bilibili_video_dialog.dart';
import 'browser_chrome.dart';
import 'browser_image_gallery.dart';
import 'browser_library_page.dart';
import 'browser_navigation.dart';
import 'browser_search_engine_menu.dart';
import 'browser_search_page.dart';
import 'browser_settings.dart';
import 'browser_sync.dart';
import 'quark_session_sync.dart';
import 'browser_tab_overview.dart';
import 'cast_dialog.dart';
import 'dlna_cast.dart' show CastManager;
import 'douyin_video.dart';
import 'douyin_video_dialog.dart';
import 'download_settings.dart';
import 'app_language.dart';
import 'live_tv_page.dart';
import 'quick_transfer_page.dart';
import 'video_download_dialog.dart' show VideoSelection;

const _viewType = 'clear_download/mobile_browser';
const _searchHistoryLimit = 36;
final _pageImageAddress = RegExp(
  '^$pageImageScheme:'
  r'[1-9][0-9]{0,8}$',
);

Uri? _galleryImageAddress(String? source) =>
    browserWebAddress(source) ??
    (source != null && _pageImageAddress.hasMatch(source)
        ? Uri.parse(source)
        : null);

typedef _Page = AndroidBookmark;

enum _ScanAction { copy, open }

class _Tab {
  _Tab(this.id, [this.url]);

  final int id;
  String? url;
  String? visitedUrl;
  String title = '';
  int progress = 100;
  bool waitingForPage = false;
  bool loadFailed = false;
  bool back = false;
  bool desktopSite = false;
  ({String url, Uint8List bytes})? preview;

  String get label => title.isNotEmpty ? title : url ?? appText('新标签页');
}

typedef BrowserDownloadRequest = ({
  String url,
  String? filename,
  Uri? referer,
  String? userAgent,
  String? mimeType,
});

class AndroidBrowserHome extends StatefulWidget {
  const AndroidBrowserHome({
    super.key,
    required this.downloads,
    required this.onDownload,
    this.unfinishedDownloads,
    this.onDownloadsOpened,
    this.onDownloadNetworkChanged,
    this.profileDirectory,
    this.onSyncedDownloadSettings,
    this.onSyncedQuarkSession,
    this.onVideoDownload,
    this.onVideoWorkDownload,
    this.takeQuickTransferDownloads,
  });

  final Widget Function(VoidCallback onBack) downloads;
  final Future<void> Function(BrowserDownloadRequest request) onDownload;
  final ValueListenable<int>? unfinishedDownloads;
  final VoidCallback? onDownloadsOpened;
  final VoidCallback? onDownloadNetworkChanged;
  final Directory? profileDirectory;
  final VoidCallback? onSyncedDownloadSettings;
  final Future<void> Function()? onSyncedQuarkSession;
  final Future<String?> Function(
    Uri url,
    String title,
    Uri? referer,
    String? userAgent, {
    required bool showOptions,
  })?
  onVideoDownload;
  final Future<void> Function(String url)? onVideoWorkDownload;
  final Future<List<Map<String, Object?>>> Function()?
  takeQuickTransferDownloads;

  @override
  State<AndroidBrowserHome> createState() => _AndroidBrowserHomeState();
}

class _AndroidBrowserHomeState extends State<AndroidBrowserHome>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _address = TextEditingController();
  final _homeSearchCard = GlobalKey();
  final _tabs = [_Tab(0)];
  final _bookmarks = <_Page>[];
  final _history = ValueNotifier<List<_Page>>(const []);
  final _visitedIcons = <String, Uint8List>{};
  final _searchHistory = <String>[];
  final _pending = Queue<BrowserDownloadRequest>();
  final _savingImages = <String>{};
  AndroidBrowserProfile? _profile;
  BrowserSync? _sync;
  BrowserPreferences _preferences = const BrowserPreferences();
  Set<String> _desktopSites = {};
  BrowserSearchEngine _searchEngine = BrowserSearchEngine.bing;
  bool _scanning = false;
  bool _searchFromHome = false;
  int _appliedSyncRevision = 0;
  int _resetSyncRevision = 0;
  MethodChannel? _web;
  ValueNotifier<List<BrowserTabCardData>>? _tabOverview;
  int _nextId = 1;
  int _selectedTabId = 0;
  late final _downloadsTransition =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 280),
        reverseDuration: const Duration(milliseconds: 230),
      )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && !_showDownloads) {
          unawaited(_setVideoOverlayVisible(true));
        }
      });
  bool _showDownloads = false;
  bool _trackingDownloadsBack = false;
  double _downloadsSlideDirection = 1;
  bool _webCreated = false;
  bool _useStartupHomepage = true;
  bool _reading = false;
  bool _readAgain = false;
  bool _handlingDownload = false;
  bool _handlingVideoAction = false;

  int get _selected => _tabs.indexWhere((tab) => tab.id == _selectedTabId);
  _Tab get _current => _tabs[_selected];
  String? get _homeDestination =>
      _preferences.openHomeInNewTabs ? _preferences.homeUrl : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.profileDirectory case final directory?) {
      final profile = _profile = AndroidBrowserProfile(directory);
      try {
        _desktopSites = BrowserPreferences.loadDesktopSites(
          profile.preferencesFile,
        );
      } on FileSystemException {
        // Profile initialization will retry the read.
      }
      _sync = BrowserSync(
        directory,
        clearLocalPasswords: _clearBrowserProfile,
        quarkSessions: Platform.isAndroid
            ? LocalQuarkSessionStore(
                directory,
                onAndroidChanged: widget.onSyncedQuarkSession,
              )
            : null,
      )..addListener(_syncChanged);
    }
    unawaited(_initializeBrowserProfile());
    androidDownloads.setMethodCallHandler((call) async {
      if (call.method == 'linksAvailable' ||
          call.method == 'pagesAvailable' ||
          call.method == 'sharedFilesAvailable' ||
          call.method == 'downloadsRequested') {
        unawaited(_readAndroidRequests());
      } else if (call.method == 'downloadNetworkChanged') {
        widget.onDownloadNetworkChanged?.call();
      } else if (call.method == 'stopCast') {
        await CastManager.instance.stop();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_readAndroidRequests());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _downloadsTransition.dispose();
    _history.dispose();
    androidDownloads.setMethodCallHandler(null);
    _sync?.dispose();
    _web?.setMethodCallHandler(null);
    _address.dispose();
    super.dispose();
  }

  List<Object?> _decodeList(Object? value) {
    if (value is! String) return const [];
    try {
      final list = jsonDecode(value);
      return list is List ? List<Object?>.from(list) : const [];
    } on FormatException {
      return const [];
    }
  }

  Iterable<_Page> _decodePages(Object? value) sync* {
    for (final row in _decodeList(value)) {
      if (row is! Map) continue;
      final url = row['url'];
      final title = row['title'];
      if (url is String && browserWebAddress(url) != null) {
        yield (
          title: title is String && title.isNotEmpty ? title : url,
          url: url,
          folder: null,
        );
      }
    }
  }

  Future<void> _initializeBrowserProfile() async {
    await _loadBrowserData();
    if (!mounted) return;
    final profile = _profile;
    if (profile == null) return;
    try {
      DownloadSettingsStore(
        File('${profile.directory.path}/settings.json'),
      ).migrateAndroidDirectory();
    } on Exception {
      // The settings page can repair a malformed local settings file.
    }
    _refreshProfile();
    final home = _homeDestination;
    if (_useStartupHomepage && !_showDownloads && home != null) {
      _navigate(home);
    }
    await _sync?.initialize();
  }

  Future<void> _clearBrowserProfile() async {
    await const MethodChannel(
      'clear_download/browser_passwords',
    ).invokeMethod<void>('clear');
    await androidDownloads.invokeMethod<void>('clearBrowserData', {
      'history': true,
    });
    if (mounted) {
      setState(() {
        _history.value = const [];
        _visitedIcons.clear();
        _searchHistory.clear();
        for (final tab in _tabs) {
          tab.preview = null;
        }
      });
      _refreshTabOverview();
    }
  }

  void _syncChanged() {
    final sync = _sync!;
    if (!mounted ||
        (sync.appliedDataRevision == _appliedSyncRevision &&
            sync.localDataRevision == _resetSyncRevision)) {
      return;
    }
    _appliedSyncRevision = sync.appliedDataRevision;
    _resetSyncRevision = sync.localDataRevision;
    _refreshProfile();
    widget.onSyncedDownloadSettings?.call();
  }

  void _refreshProfile() {
    final profile = _profile!;
    try {
      _desktopSites = BrowserPreferences.loadDesktopSites(
        profile.preferencesFile,
      );
      unawaited(_applyDesktopSites());
      final bookmarks = profile
          .readBookmarks()
          .where((page) => browserWebAddress(page.url) != null)
          .toList();
      setState(() {
        _bookmarks
          ..clear()
          ..addAll(bookmarks);
        _preferences = profile.preferences;
      });
    } on Exception {
      _message(appText('无法读取本机书签或浏览器设置'));
    }
  }

  Future<void> _loadBrowserData() async {
    try {
      final data = await androidDownloads.invokeMapMethod<String, Object?>(
        'readBrowserData',
      );
      if (!mounted || data == null) return;
      final legacyBookmarks = _decodePages(
        data['bookmarks'],
      ).take(500).toList();
      setState(() {
        _searchEngine = BrowserSearchEngine.restore(data['searchEngine']);
        _searchHistory.addAll(
          _decodeList(data['searchHistory'])
              .whereType<String>()
              .where((entry) => entry.trim().isNotEmpty)
              .take(_searchHistoryLimit),
        );
        if (_profile == null) _bookmarks.addAll(legacyBookmarks);
        _history.value = [
          ..._history.value,
          ..._decodePages(data['history']),
        ].take(200).toList();
      });
      _refreshTabOverview();
      if (_profile case final profile?) {
        final sites = data['legacyDesktopSites'];
        if (sites is List && sites.isNotEmpty) {
          try {
            BrowserPreferences.importDesktopSites(
              profile.preferencesFile,
              sites.whereType<String>(),
            );
            await androidDownloads.invokeMethod<void>(
              'clearLegacyDesktopSites',
            );
          } on FileSystemException {
            if (mounted) _message(appText('无法迁移旧版桌面网站设置，已保留原记录'));
          } on PlatformException {
            // Repeating the import on the next launch preserves saved choices.
          }
        }
      }
      if (_profile case final profile? when legacyBookmarks.isNotEmpty) {
        profile.importLegacyBookmarks(legacyBookmarks);
        await androidDownloads.invokeMethod<void>('clearBrowserData');
      }
    } on PlatformException {
      // Browser data is optional at startup.
    } on FileSystemException {
      _message(appText('无法迁移本机书签，保留原记录'));
    }
  }

  Future<void> _saveData(Map<String, Object> data) async {
    try {
      await androidDownloads.invokeMethod<void>('saveBrowserData', data);
    } on PlatformException {
      // Browsing can continue with the current session.
    }
  }

  String _encodeHistory(List<_Page> pages) => jsonEncode([
    for (final page in pages) {'title': page.title, 'url': page.url},
  ]);

  Future<void> _deleteHistory({String? url}) async {
    if (!mounted || _sync?.clearingLocalData == true) return;
    final previous = _history.value;
    final updated = url == null
        ? <_Page>[]
        : previous.where((page) => page.url != url).toList();
    if (updated.length == previous.length) return;
    _history.value = updated;
    try {
      await androidDownloads.invokeMethod<void>('saveBrowserData', {
        'history': _encodeHistory(updated),
        'commit': true,
      });
    } on PlatformException {
      if (mounted && identical(_history.value, updated)) {
        _history.value = previous;
        unawaited(_saveData({'history': _encodeHistory(previous)}));
      }
      rethrow;
    }
  }

  Future<void> _readAndroidRequests() async {
    if (!mounted) return;
    _readAgain = true;
    if (_reading) return;
    _reading = true;
    try {
      while (mounted && _readAgain) {
        _readAgain = false;
        final open = await androidDownloads.invokeMethod<bool>(
          'takeDownloadsRequest',
        );
        if (!mounted) return;
        if (open == true) _openDownloads();
        final sharedFiles = await androidDownloads.invokeListMethod<String>(
          'takeIncomingSharedFiles',
        );
        if (!mounted) return;
        if (sharedFiles != null) {
          await QuickTransferPage.openSharedFiles(context, sharedFiles);
        }
        while (mounted) {
          final page = await androidDownloads.invokeMethod<String>(
            'takeIncomingPage',
          );
          if (!mounted || page == null) break;
          if (browserWebAddress(page) == null) continue;
          _closeDownloads();
          if (_current.url == null || _tabs.length >= browserTabLimit) {
            _navigate(page);
          } else {
            _newTab(url: page);
          }
        }
        while (mounted) {
          final link = await androidDownloads.invokeMethod<String>(
            'takeIncomingLink',
          );
          if (!mounted || link == null) break;
          _queueDownload(link);
        }
      }
    } on PlatformException {
      _message(appText('无法打开来自其他应用的链接'));
    } finally {
      _reading = false;
    }
  }

  void _queueDownload(
    String url, {
    String? filename,
    Uri? referer,
    String? userAgent,
    String? mimeType,
  }) {
    _pending.add((
      url: url,
      filename: filename,
      referer: referer,
      userAgent: userAgent,
      mimeType: mimeType,
    ));
    if (!_handlingDownload) unawaited(_drainDownloads());
  }

  Future<void> _drainDownloads() async {
    _handlingDownload = true;
    try {
      while (mounted && _pending.isNotEmpty) {
        final request = _pending.removeFirst();
        _openDownloads();
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) await widget.onDownload(request);
      }
    } finally {
      _handlingDownload = false;
    }
  }

  void _message(String text, {bool aboveToolbar = false}) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(text),
          behavior: aboveToolbar ? SnackBarBehavior.floating : null,
          margin: aboveToolbar
              ? const EdgeInsets.fromLTRB(16, 0, 16, 68)
              : null,
        ),
      );
    }
  }

  Uri? _mediaReferer(Uri? page, Uri? media) =>
      page == null || media == null || page.origin == media.origin
      ? page
      : Uri.parse('${page.origin}/');

  Future<void> _videoAction(_Tab tab, Map<Object?, Object?> data) async {
    if (_showDownloads ||
        _current != tab ||
        _handlingVideoAction ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final media = browserWebAddress(data['url'] as String?);
    final page = browserWebAddress(data['page'] as String?)?.removeFragment();
    final referer = _mediaReferer(page, media);
    final userAgent = data['userAgent'] as String?;
    final title = tab.title.isNotEmpty ? tab.title : appText('网页视频');
    final action = data['action'];
    final downloading = action == 'download' || action == 'downloadOptions';
    _handlingVideoAction = true;
    try {
      if (widget.onVideoWorkDownload case final workDownload?
          when downloading) {
        final work = _videoWork(tab, page, data['work']);
        if (work != null) {
          await workDownload(work);
          return;
        }
        if (page?.origin == 'https://www.douyin.com') {
          _message(appText('请从抖音分享菜单复制作品链接，再到下载页解析'), aboveToolbar: true);
          return;
        }
      }
      final download = widget.onVideoDownload;
      if (downloading && download != null && media != null) {
        final error = await download(
          media,
          title,
          referer,
          userAgent,
          showOptions: action == 'downloadOptions',
        );
        if (error != null) _message(error, aboveToolbar: true);
      } else if (action == 'cast') {
        await _castBrowserVideo(tab, media, page, title, userAgent, data);
      }
    } finally {
      _handlingVideoAction = false;
    }
  }

  Future<void> _castBrowserVideo(
    _Tab tab,
    Uri? media,
    Uri? page,
    String title,
    String? userAgent,
    Map<Object?, Object?> data,
  ) async {
    final workHint = data['work'] as String?;
    final work = browserWebAddress(workHint);
    final sameOrigin = page != null && work?.origin == page.origin;
    final douyin = sameOrigin && page.origin == 'https://www.douyin.com'
        ? DouyinLink.parse(workHint!)
        : null;
    final bilibili = sameOrigin ? BilibiliLink.parse(page.toString()) : null;
    final resolveWork =
        douyin?.uri.path.startsWith('/video/') == true || bilibili?.id != null;
    if (!resolveWork && media == null) return;
    final playerSource = resolveWork ? workHint! : media.toString();
    final tabUrl = tab.url;
    bool isCurrentPage() => mounted && _current == tab && tab.url == tabUrl;

    final seconds = data['position'];
    await showAndroidCast(
      context,
      media: media?.toString(),
      title: title,
      page: bilibili != null
          ? 'https://www.bilibili.com/'
          : _mediaReferer(page, media)?.toString() ?? '',
      userAgent: userAgent,
      position: bilibili == null && seconds is num && seconds.isFinite
          ? Duration(milliseconds: (seconds.clamp(0, 8640000) * 1000).round())
          : null,
      selectVideo: resolveWork
          ? (dialogContext) async {
              if (!isCurrentPage()) return null;
              final selection = await showDialog<VideoSelection>(
                context: dialogContext,
                builder: (_) => douyin != null
                    ? DouyinVideoDialog(link: douyin, forCasting: true)
                    : BilibiliVideoDialog(link: bilibili!, forCasting: true),
              );
              return isCurrentPage() ? selection : null;
            }
          : null,
      onStarted: () async {
        if (isCurrentPage()) await _command('pauseVideo', tab, playerSource);
      },
    );
  }

  String? _videoWork(_Tab tab, Uri? page, Object? workHint) {
    for (final url in [page?.toString(), tab.url].nonNulls) {
      final douyin = DouyinLink.parse(url);
      if (douyin != null) return douyin.uri.toString();
      final bilibili = BilibiliLink.parse(url);
      if (bilibili != null) return bilibili.uri.toString();
    }
    if (page?.origin == 'https://www.douyin.com' && workHint is String) {
      final work = DouyinLink.parse(workHint);
      if (work != null && work.uri.path.startsWith('/video/')) {
        return work.uri.toString();
      }
    }
    return null;
  }

  void _connectWeb(int id) {
    if (!mounted) return;
    final channel = MethodChannel('$_viewType/$id');
    _web = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || call.arguments is! Map) return;
      final data = Map<Object?, Object?>.of(call.arguments as Map);
      final index = _tabs.indexWhere((tab) => tab.id == data['id']);
      if (index < 0) return;
      final tab = _tabs[index];
      if (call.method == 'videoAction') {
        await _videoAction(tab, data);
        return;
      }
      final url = data['url'] as String?;
      if (url == null) return;
      if (call.method == 'pagePreview') {
        final bytes = data['bytes'];
        if (url == tab.url &&
            _sync?.clearingLocalData != true &&
            bytes is Uint8List &&
            bytes.length <= 262144) {
          tab.preview = (url: url, bytes: bytes);
          _refreshTabOverview();
        }
        return;
      }
      if (call.method == 'pageIcon') {
        final origin = browserWebAddress(url)?.origin;
        final bytes = data['bytes'];
        if (origin != null && bytes is Uint8List && bytes.length <= 65536) {
          _visitedIcons.remove(origin);
          _visitedIcons[origin] = bytes;
          if (_visitedIcons.length > 100) {
            _visitedIcons.remove(_visitedIcons.keys.first);
          }
          _refreshTabOverview();
        }
        return;
      }
      if (call.method == 'linkOptions') {
        if (!_showDownloads && index == _selected) unawaited(_linkOptions(url));
        return;
      }
      if (call.method == 'imageGallery') {
        if (!_showDownloads && index == _selected) {
          unawaited(_openImageGallery(url, data));
        }
        return;
      }
      if (call.method == 'imageOptions' || call.method == 'imageDownload') {
        final image = _galleryImageAddress(url);
        if (image != null && !_showDownloads && index == _selected) {
          final page = browserWebAddress(
            data['page'] as String?,
          )?.removeFragment();
          final link = browserWebAddress(data['link'] as String?);
          final inlineImage = image.scheme == pageImageScheme;
          final request = (
            url: image.toString(),
            filename: data['filename'] as String?,
            referer: inlineImage ? null : _mediaReferer(page, image),
            userAgent: data['userAgent'] as String?,
            mimeType: 'image/*',
          );
          if (call.method == 'imageDownload') {
            unawaited(_saveBrowserImage(request));
          } else {
            unawaited(
              _linkOptions(
                link?.toString(),
                image: request,
                onViewImage: () => _command('viewImage', tab, request.url),
                readPageImage: inlineImage
                    ? () => _readGalleryImage(
                        tab,
                        image,
                        data['document'] as String?,
                      )
                    : null,
              ),
            );
          }
        }
        return;
      }
      if (call.method == 'adElementHidden') {
        if (!_showDownloads && index == _selected) {
          _message(appText('已隐藏此元素'), aboveToolbar: true);
        }
        return;
      }
      if (call.method == 'download') {
        final page = browserWebAddress(data['page'] as String?);
        final referer = page?.toString() == url
            ? browserWebAddress(tab.visitedUrl)?.removeFragment()
            : page?.removeFragment();
        setState(() {
          tab.url = page?.toString() != url
              ? page?.toString() ?? tab.visitedUrl
              : tab.visitedUrl;
          tab.progress = 100;
          tab.waitingForPage = false;
          tab.loadFailed = false;
          if (index == _selected) _updateAddress();
        });
        final request = (
          url: url,
          filename: data['filename'] as String?,
          referer: _mediaReferer(referer, browserWebAddress(url)),
          userAgent: data['userAgent'] as String?,
          mimeType: data['mimeType'] as String?,
        );
        final mime = request.mimeType?.split(';').first.trim().toLowerCase();
        final filename = request.filename ?? browserWebAddress(url)?.path ?? '';
        final imageFile = RegExp(
          r'\.(?:jpe?g|png|gif|webp|avif|bmp|tiff?|heic|heif|ico|svg)$',
          caseSensitive: false,
        ).hasMatch(filename);
        if (mime?.startsWith('image/') == true ||
            (imageFile &&
                (mime == null ||
                    mime.isEmpty ||
                    mime == 'application/octet-stream'))) {
          unawaited(_saveBrowserImage(request));
        } else {
          _queueDownload(
            request.url,
            filename: request.filename,
            referer: request.referer,
            userAgent: request.userAgent,
            mimeType: request.mimeType,
          );
        }
      } else if (call.method == 'page') {
        final visited = data['visited'] == true;
        final title = (data['title'] as String?)?.trim() ?? '';
        final changed = tab.url != url || tab.title != title;
        setState(() {
          tab.url = url;
          tab.title = title;
          tab.progress = data['progress'] as int? ?? 100;
          tab.waitingForPage = data['waitingForPage'] == true;
          tab.loadFailed = data['loadFailed'] == true;
          tab.back = data['back'] == true;
          tab.desktopSite = data['desktopSite'] == true;
          if (visited) tab.visitedUrl = url;
          if (index == _selected) _updateAddress();
        });
        if (changed) _refreshTabOverview();
        if (visited) {
          if (_preferences.recordHistory && _sync?.clearingLocalData != true) {
            final pages = <_Page>[
              (title: tab.label, url: url, folder: null),
              for (final page in _history.value)
                if (page.url != url) page,
            ].take(200).toList();
            _history.value = pages;
            unawaited(_saveData({'history': _encodeHistory(pages)}));
          }
        }
      }
    });
    unawaited(_applyDesktopSites());
    _selectWeb();
    unawaited(
      _setVideoOverlayVisible(
        !_showDownloads && _downloadsTransition.isDismissed,
      ),
    );
  }

  Future<void> _setVideoOverlayVisible(bool visible) async {
    try {
      await _web?.invokeMethod<void>('videoVisibility', {
        'id': _current.id,
        'enabled': visible,
      });
    } on PlatformException {
      // The platform view may already have been replaced.
    }
  }

  Future<void> _command(String name, _Tab tab, [String? url]) async {
    try {
      await _web?.invokeMethod<void>(name, {'id': tab.id, 'url': url});
    } on PlatformException catch (error) {
      if (mounted &&
          url != null &&
          tab.url == url &&
          (name == 'navigate' || name == 'select')) {
        setState(() {
          tab.progress = 100;
          tab.waitingForPage = false;
          tab.loadFailed = true;
        });
      }
      _message(error.message ?? appText('无法操作网页，请重试'));
    }
  }

  void _selectWeb() {
    final tab = _current;
    unawaited(_command('select', tab, tab.url));
  }

  void _updateAddress() {
    final value = _current.url ?? '';
    if (_address.text != value) _address.text = value;
  }

  void _selectSearchEngine(BrowserSearchEngine engine) {
    if (_searchEngine == engine) return;
    setState(() => _searchEngine = engine);
    unawaited(_saveData({'searchEngine': engine.name}));
  }

  Future<void> _openSearch() async {
    if (_searchFromHome || ModalRoute.of(context)?.isCurrent != true) return;
    final tab = _current;
    final card = tab.url == null && !MediaQuery.disableAnimationsOf(context)
        ? _homeSearchCard.currentContext?.findRenderObject()
        : null;
    final entryBottom = card is RenderBox && card.hasSize
        ? card.localToGlobal(Offset(0, card.size.height)).dy
        : null;
    final page = BrowserSearchPage(
      initialInput: _address.text,
      engine: _searchEngine,
      recent: List.of(_searchHistory),
      entryBottom: entryBottom,
      onEngineSelected: _selectSearchEngine,
      onClearRecent: () {
        _searchHistory.clear();
        unawaited(_saveData({'searchHistory': '[]'}));
      },
    );
    final route = entryBottom == null
        ? MaterialPageRoute<String>(builder: (_) => page)
        : BrowserHomeSearchRoute(builder: (_) => page);
    final opening = Navigator.of(context).push(route);
    if (entryBottom != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && route.isActive) setState(() => _searchFromHome = true);
      });
      unawaited(
        route.completed.then((_) {
          if (mounted) setState(() => _searchFromHome = false);
        }),
      );
    }
    final input = await opening;
    if (!mounted || input == null || _current != tab || _showDownloads) return;
    _submitAddress(input);
  }

  void _submitAddress(String input) {
    final value = input.trim();
    if (value.isEmpty) return;
    if (_preferences.recordHistory &&
        _sync?.clearingLocalData != true &&
        Uri.tryParse(value)?.scheme != 'magnet') {
      _searchHistory.remove(value);
      _searchHistory.insert(0, value);
      if (_searchHistory.length > _searchHistoryLimit) {
        _searchHistory.removeLast();
      }
      unawaited(_saveData({'searchHistory': jsonEncode(_searchHistory)}));
    }
    _navigate(value);
  }

  void _navigate(String input) {
    final value = input.trim();
    if (value.isEmpty) return;
    if (Uri.tryParse(value)?.scheme == 'magnet') {
      _queueDownload(value);
      return;
    }
    final uri = resolveBrowserInput(value, engine: _searchEngine)!;
    _openAddress(uri);
  }

  void _openAddress(Uri uri) {
    final tab = _current;
    setState(() {
      _useStartupHomepage = false;
      _webCreated = true;
      if (browserWebAddress(tab.url)?.host != uri.host) {
        tab.desktopSite = false;
      }
      if (tab.url != uri.toString()) tab.title = '';
      tab.url = uri.toString();
      tab.progress = 0;
      tab.waitingForPage = true;
      tab.loadFailed = false;
      _updateAddress();
    });
    _refreshTabOverview();
    if (_web != null) unawaited(_command('navigate', tab, tab.url));
  }

  void _openDownloads() {
    if (_showDownloads) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    if (_downloadsTransition.isDismissed) _downloadsSlideDirection = 1;
    setState(() => _showDownloads = true);
    unawaited(_setVideoOverlayVisible(false));
    _animateDownloads();
    widget.onDownloadsOpened?.call();
  }

  void _closeDownloads() {
    if (!_showDownloads) return;
    if (!_trackingDownloadsBack && _downloadsTransition.isCompleted) {
      _downloadsSlideDirection = 1;
    }
    _trackingDownloadsBack = false;
    setState(() => _showDownloads = false);
    _animateDownloads();
  }

  void _animateDownloads() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _downloadsTransition.value = _showDownloads ? 1 : 0;
    } else if (_showDownloads) {
      _downloadsTransition.animateTo(1, curve: Curves.easeOutCubic);
    } else {
      _downloadsTransition.animateBack(0, curve: Curves.easeOutCubic);
    }
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent event) {
    if (!_showDownloads ||
        !_downloadsTransition.isCompleted ||
        event.isButtonEvent ||
        MediaQuery.disableAnimationsOf(context)) {
      return false;
    }
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent || route.willHandlePopInternally) {
      return false;
    }
    _trackingDownloadsBack = true;
    _downloadsSlideDirection = event.swipeEdge == SwipeEdge.left ? 1 : -1;
    handleUpdateBackGestureProgress(event);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent event) {
    if (_trackingDownloadsBack) {
      _downloadsTransition.value = 1 - event.progress * 0.65;
    }
  }

  @override
  void handleCancelBackGesture() {
    if (!_trackingDownloadsBack) return;
    _trackingDownloadsBack = false;
    _animateDownloads();
  }

  @override
  void handleCommitBackGesture() {
    if (_trackingDownloadsBack) _closeDownloads();
  }

  void _showWebTab(int index) {
    setState(() {
      _useStartupHomepage = false;
      _selectedTabId = _tabs[index].id;
      _webCreated |= _current.url != null;
      _updateAddress();
    });
    _selectWeb();
    _refreshTabOverview();
  }

  void _openHome() {
    if (_homeDestination case final url?) {
      _navigate(url);
      return;
    }
    final index = _selected;
    final tab = _tabs[index];
    _tabs[index] = _Tab(_nextId++);
    unawaited(_command('close', tab));
    _showWebTab(index);
  }

  void _newTab({String? url}) {
    if (_tabs.length >= browserTabLimit) {
      _message(appText('最多可打开 {0} 个网页标签', [browserTabLimit]));
      return;
    }
    _tabs.add(_Tab(_nextId++));
    _showWebTab(_tabs.length - 1);
    final target = url ?? _homeDestination;
    if (target != null) _navigate(target);
  }

  Future<void> _linkOptions(
    String? url, {
    BrowserDownloadRequest? image,
    Future<void> Function()? onViewImage,
    Future<Uint8List> Function()? readPageImage,
  }) async {
    final link = browserWebAddress(url);
    if (link == null && image == null ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                readPageImage != null
                    ? appText('图片')
                    : image?.url ?? link.toString(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              titleTextStyle: Theme.of(context).textTheme.bodySmall,
            ),
            if (onViewImage != null)
              ListTile(
                title: Text(appText('查看图片')),
                leading: const Icon(Icons.image_outlined),
                onTap: () => Navigator.pop(context, 'viewImage'),
              ),
            if (image != null)
              ListTile(
                title: Text(appText('保存到相册')),
                leading: const Icon(Icons.photo_library_outlined),
                onTap: () => Navigator.pop(context, 'image'),
              ),
            if (link != null) ...[
              ListTile(
                title: Text(appText('在新标签页打开')),
                leading: const Icon(Icons.open_in_new),
                onTap: () => Navigator.pop(context, 'open'),
              ),
              ListTile(
                title: Text(appText('复制链接')),
                leading: const Icon(Icons.link),
                onTap: () => Navigator.pop(context, 'copy'),
              ),
            ],
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'viewImage') await onViewImage?.call();
    if (action == 'image' && image != null) {
      await _saveBrowserImage(image, readPageImage: readPageImage);
    }
    if (action == 'open' && link != null) _newTab(url: link.toString());
    if (action == 'copy' && link != null) {
      await Clipboard.setData(ClipboardData(text: link.toString()));
    }
  }

  Future<void> _openImageGallery(
    String source,
    Map<Object?, Object?> data,
  ) async {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final selected = _galleryImageAddress(source);
    if (selected == null) return;
    final page = browserWebAddress(data['page'] as String?)?.removeFragment();
    final userAgent = data['userAgent'] as String?;
    final document = data['document'] as String?;
    final tab = _current;
    final pageImages = <Uri, Future<Uint8List>>{};
    Future<Uint8List> readPageImage(Uri image) {
      final pending =
          pageImages.remove(image) ?? _readGalleryImage(tab, image, document);
      pageImages[image] = pending;
      if (pageImages.length > 3) pageImages.remove(pageImages.keys.first);
      return pending;
    }

    Uri? refererFor(Uri image) =>
        image.scheme == pageImageScheme ? null : _mediaReferer(page, image);
    final urls = data['images'];
    final images = urls is List
        ? urls
              .whereType<String>()
              .map(_galleryImageAddress)
              .nonNulls
              .toSet()
              .toList()
        : <Uri>[];
    final index = images.indexOf(selected);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => BrowserImageGallery(
          images: index < 0 ? [selected] : images,
          initialIndex: index < 0 ? 0 : index,
          readPageImage: readPageImage,
          headersFor: (image) => {
            if (refererFor(image) case final referer?)
              HttpHeaders.refererHeader: referer.toString(),
            if (userAgent != null) HttpHeaders.userAgentHeader: userAgent,
          },
          onSave: (image) => _saveBrowserImage(
            (
              url: image.toString(),
              filename: null,
              referer: refererFor(image),
              userAgent: userAgent,
              mimeType: 'image/*',
            ),
            readPageImage: image.scheme == pageImageScheme
                ? () => readPageImage(image)
                : null,
          ),
        ),
      ),
    );
  }

  Future<Uint8List> _readGalleryImage(
    _Tab tab,
    Uri image,
    String? document,
  ) async {
    final bytes = await _web?.invokeMethod<Uint8List>('readGalleryImage', {
      'id': tab.id,
      'url': image.toString(),
      'document': document,
    });
    if (bytes == null || bytes.isEmpty)
      throw PlatformException(code: 'image_unavailable');
    return bytes;
  }

  Future<void> _saveBrowserImage(
    BrowserDownloadRequest image, {
    Future<Uint8List> Function()? readPageImage,
  }) async {
    if (!_savingImages.add(image.url)) return;
    try {
      final payload = readPageImage == null
          ? {
              'url': image.url,
              'filename': image.filename,
              'referer': image.referer?.toString(),
              'userAgent': image.userAgent,
            }
          : {'bytes': await readPageImage()};
      await androidDownloads.invokeMethod<void>('saveBrowserImage', payload);
      _message(appText('已保存到相册'), aboveToolbar: true);
    } on PlatformException catch (error) {
      _message(
        appText(
          error.code == 'image_album_permission'
              ? '请允许存储权限后再保存图片'
              : '无法保存图片，请重试',
        ),
        aboveToolbar: true,
      );
    } on MissingPluginException {
      _message(appText('无法保存图片，请重试'), aboveToolbar: true);
    } finally {
      _savingImages.remove(image.url);
    }
  }

  bool _closeTab(int index) {
    if (_tabs.length == 1) {
      _closeAllTabs();
      return true;
    }
    final selected = _selected;
    final tab = _tabs.removeAt(index);
    unawaited(_command('close', tab));
    final next = (index < selected ? selected - 1 : selected).clamp(
      0,
      _tabs.length - 1,
    );
    _showWebTab(next);
    return _tabs.length == 1 && _current.url == null;
  }

  Future<void> _captureTabPreview() async {
    final tab = _current;
    if (tab.url == null || _sync?.clearingLocalData == true) return;
    try {
      await _web?.invokeMethod<void>('preview', {'id': tab.id});
    } on PlatformException {
      // A preview is optional during navigation.
    } on MissingPluginException {
      // The native view may still be starting.
    }
  }

  BrowserTabCardData _tabCardData(_Tab tab) {
    final url = browserWebAddress(tab.url);
    final preview = tab.preview;
    return BrowserTabCardData(
      id: tab.id,
      title: tab.label,
      host: url?.host,
      icon: _visitedIcons[url?.origin],
      preview: preview?.url == tab.url ? preview?.bytes : null,
      selected: _selectedTabId == tab.id,
    );
  }

  List<BrowserTabCardData> _tabCards() => _tabs.map(_tabCardData).toList();

  void _refreshTabOverview() {
    final overview = _tabOverview;
    if (overview != null) overview.value = _tabCards();
  }

  void _closeAllTabs() {
    for (final tab in _tabs) {
      unawaited(_command('close', tab));
    }
    _tabs
      ..clear()
      ..add(_Tab(_nextId++));
    _showWebTab(0);
  }

  Future<void> _chooseTab() async {
    if (_tabOverview != null) return;
    unawaited(_captureTabPreview());
    final cards = ValueNotifier(_tabCards());
    _tabOverview = cards;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final route = PageRouteBuilder<void>(
      transitionDuration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 340),
      reverseTransitionDuration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 290),
      pageBuilder: (_, animation, _) => BrowserTabOverview(
        cards: cards,
        animation: animation,
        onSelect: (id) {
          final index = _tabs.indexWhere((tab) => tab.id == id);
          if (index >= 0) _showWebTab(index);
        },
        onClose: (id) {
          final index = _tabs.indexWhere((tab) => tab.id == id);
          return index >= 0 && _closeTab(index);
        },
        onNewTab: _newTab,
        onCloseAll: _closeAllTabs,
      ),
      transitionsBuilder: (_, animation, _, child) =>
          FadeTransition(opacity: animation, child: child),
    );
    try {
      await Navigator.of(context).push(route);
      await route.completed;
    } finally {
      _tabOverview = null;
      cards.dispose();
    }
  }

  bool get _bookmarked => _bookmarks.any((page) => page.url == _current.url);

  Future<void> _bookmarkCurrentPage({
    bool removeIfSaved = true,
    bool aboveToolbar = false,
  }) async {
    final tab = _current;
    final url = tab.url;
    final uri = browserWebAddress(url);
    final profile = _profile;
    if (url == null ||
        uri == null ||
        profile == null ||
        _sync?.clearingLocalData == true) {
      return;
    }
    try {
      final library = profile.readLibrary();
      final existing = library.entries
          .where((page) => page.url == url)
          .firstOrNull;
      if (existing != null) {
        if (removeIfSaved) {
          profile.deleteBookmark(existing.id);
          _refreshProfile();
          _message(appText('已移除书签'), aboveToolbar: aboveToolbar);
        }
        return;
      }
      final destination = await chooseBookmarkFolder(
        context,
        folders: library.folders,
      );
      if (!mounted ||
          destination == null ||
          !identical(_current, tab) ||
          tab.url != url ||
          !identical(_profile, profile) ||
          _sync?.clearingLocalData == true) {
        return;
      }
      final bytes = _visitedIcons[uri.origin];
      final added = profile.addBookmark(
        url,
        tab.label,
        icon: bytes == null ? null : base64Encode(bytes),
        folder: destination.folder,
      );
      _refreshProfile();
      final folder = destination.folder;
      final message = switch ((added, folder)) {
        (false, _) => appText('此网页已加入书签'),
        (true, final String name) => appText('已保存到 {0}', [name]),
        (true, null) => appText('已添加书签'),
      };
      _message(message, aboveToolbar: aboveToolbar);
    } on FormatException catch (error) {
      if (mounted) _message(error.message, aboveToolbar: aboveToolbar);
    } on Exception {
      if (mounted) _message(appText('无法保存书签'), aboveToolbar: aboveToolbar);
    }
  }

  Future<void> _openLibrary({bool history = false}) async {
    final tab = _current;
    final url = tab.url;
    final address = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => BrowserLibraryPage(
          profile: _profile,
          fallback: AndroidBookmarkLibrary(
            entries: [
              for (final page in _bookmarks)
                (
                  id: page.url,
                  url: page.url,
                  title: page.title,
                  folder: page.folder,
                ),
            ],
          ),
          history: _history,
          onDeleteHistory: _deleteHistory,
          sync: _sync,
          showHistory: history,
          currentUrl: url,
          onToggleCurrent: url == null
              ? null
              : () async {
                  if (mounted && identical(_current, tab) && tab.url == url) {
                    await _bookmarkCurrentPage();
                  }
                },
          onBookmarksChanged: () {
            if (mounted && _profile != null) _refreshProfile();
          },
          visitedIcons: Map.of(_visitedIcons),
        ),
      ),
    );
    if (mounted && address != null) _navigate(address);
  }

  void _openSettings() {
    final sync = _sync;
    final profile = _profile;
    if (sync == null || profile == null) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageContext) => Scaffold(
          appBar: AppBar(title: Text(appText('浏览器设置'))),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: sync,
              builder: (_, _) => StatefulBuilder(
                builder: (_, refreshSettings) => BrowserSettingsPage(
                  preferences: _preferences,
                  sync: sync,
                  onSave: (preferences) {
                    if (sync.clearingLocalData) return false;
                    try {
                      preferences.save(profile.preferencesFile);
                      refreshSettings(() => _preferences = preferences);
                      return true;
                    } on FileSystemException {
                      _message(appText('无法保存浏览器设置'));
                      return false;
                    }
                  },
                  onOpenHistory: () {
                    Navigator.pop(pageContext);
                    unawaited(_openLibrary(history: true));
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _pickMedia() async {
    try {
      await androidDownloads.invokeMethod<void>('pickMedia');
    } on PlatformException {
      _message(appText('无法打开文件选择器'));
    }
  }

  Future<void> _scanCode() async {
    if (_scanning) return;
    _scanning = true;
    try {
      final scanned = await androidDownloads.invokeMethod<String>('scanQrCode');
      if (!mounted || scanned == null || scanned.trim().isEmpty) return;
      final address = browserWebAddress(scanned.trim());
      final action = await showDialog<_ScanAction>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(appText('扫描结果')),
          content: SingleChildScrollView(child: SelectableText(scanned)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, _ScanAction.copy),
              child: Text(appText('复制')),
            ),
            if (address != null)
              FilledButton(
                onPressed: () => Navigator.pop(context, _ScanAction.open),
                child: Text(appText('打开网页')),
              ),
          ],
        ),
      );
      if (!mounted) return;
      if (action == _ScanAction.open && address != null) {
        _openAddress(address);
      } else if (action == _ScanAction.copy) {
        await Clipboard.setData(ClipboardData(text: scanned));
        if (mounted) _message(appText('已复制扫描结果'));
      }
    } on PlatformException catch (error) {
      if (mounted) _message(error.message ?? appText('无法打开扫一扫'));
    } finally {
      _scanning = false;
    }
  }

  Future<void> _sharePage() async {
    try {
      await androidDownloads.invokeMethod<void>('sharePage', {
        'url': _current.url,
      });
    } on PlatformException {
      _message(appText('无法分享当前网页'));
    }
  }

  Widget _button(IconData icon, String label, VoidCallback? onPressed) =>
      IconButton(
        icon: Icon(icon),
        tooltip: label,
        color: BrowserChrome.ink,
        onPressed: onPressed,
      );

  Widget _tabsButton() => IconButton(
    tooltip: appText('标签页'),
    onPressed: _chooseTab,
    icon: Container(
      width: 22,
      height: 22,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(color: BrowserChrome.ink, width: 1.7),
        borderRadius: BorderRadius.circular(5),
      ),
      child: ExcludeSemantics(
        child: Text(
          '${_tabs.length}',
          style: const TextStyle(fontSize: 12, color: BrowserChrome.ink),
        ),
      ),
    ),
  );

  Widget _downloadsButton() {
    Widget button(int count) => BrowserActionButton(
      command: BrowserCommand.downloads,
      onPressed: _openDownloads,
      badgeCount: count,
    );

    final count = widget.unfinishedDownloads;
    if (count == null) return button(0);
    return ValueListenableBuilder<int>(
      valueListenable: count,
      builder: (_, count, _) => button(count),
    );
  }

  Widget _webToolbar(_Tab tab) {
    final colors = Theme.of(context).colorScheme;
    final host = browserWebAddress(tab.url)?.host ?? '';
    final title = tab.title.isEmpty ? host : tab.title;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(color: colors.outlineVariant),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: const Border(top: BorderSide(color: BrowserChrome.outline)),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
            child: Row(
              children: [
                BrowserActionButton(
                  command: BrowserCommand.home,
                  onPressed: _openHome,
                ),
                _tabsButton(),
                Expanded(
                  child: Semantics(
                    label: appText('地址栏'),
                    value: tab.url,
                    button: true,
                    hint: appText('轻点编辑，长按打开网页菜单'),
                    child: Material(
                      color: BrowserChrome.surface,
                      shape: shape,
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: _openSearch,
                        onLongPress: _openBrowserMenu,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 44),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: colors.onSurface,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (host.isNotEmpty && host != title)
                                  Text(
                                    host,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: colors.onSurfaceVariant,
                                      fontSize: 10,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                _downloadsButton(),
                BrowserActionButton(
                  command: BrowserCommand.menu,
                  onPressed: _openPageMenu,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _newTabPage() => Align(
    alignment: const Alignment(0, -0.32),
    child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Image.asset(
              'assets/red-pony-swallow.png',
              width: 64,
              height: 64,
              cacheWidth: 192,
              excludeFromSemantics: true,
            ),
            const SizedBox(height: 10),
            Text(
              appText('轻'),
              style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                color: BrowserChrome.ink,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 24),
            Opacity(opacity: _searchFromHome ? 0 : 1, child: _searchCard()),
          ],
        ),
      ),
    ),
  );

  Widget _searchCard() => Card(
    key: _homeSearchCard,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BrowserAddressField(
            controller: _address,
            onSubmitted: _submitAddress,
            onActivate: _openSearch,
            inSearchCard: true,
            trailing: IconButton(
              tooltip: appText('搜索或打开'),
              color: BrowserChrome.accent,
              icon: const Icon(Icons.arrow_forward),
              onPressed: _openSearch,
            ),
          ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              BrowserSearchEngineMenu(
                engine: _searchEngine,
                onSelected: _selectSearchEngine,
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _button(
                    Icons.history,
                    appText('浏览历史'),
                    () => _openLibrary(history: true),
                  ),
                  Tooltip(
                    message: appText('扫一扫'),
                    triggerMode: TooltipTriggerMode.manual,
                    child: Semantics(
                      label: appText('扫一扫'),
                      button: true,
                      hint: appText('长按打开浏览器菜单'),
                      child: InkResponse(
                        onTap: _scanCode,
                        onLongPress: _openBrowserMenu,
                        radius: 24,
                        child: const SizedBox(
                          width: 48,
                          height: 48,
                          child: Icon(
                            Icons.qr_code_scanner_rounded,
                            color: BrowserChrome.ink,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Future<void> _openAdFilter(_Tab tab) async {
    final uri = browserWebAddress(tab.url);
    final channel = _web;
    if (uri == null || channel == null) return;
    final args = {'id': tab.id, 'url': uri.toString()};
    try {
      final state = await channel.invokeMapMethod<String, Object?>(
        'adFilterState',
        args,
      );
      if (!mounted || state == null || !identical(tab, _current)) return;
      final enabled = state['enabled'] == true;
      final hidden = state['hidden'] as int? ?? 0;
      final action = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(appText('广告过滤')),
          contentPadding: const EdgeInsets.fromLTRB(12, 16, 12, 4),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SwitchListTile(
                  title: Text(appText('自动过滤此网站广告')),
                  subtitle: Text(uri.host),
                  value: enabled,
                  onChanged: (_) => Navigator.pop(context, 'adFilterEnable'),
                ),
                if (enabled && state['canSelect'] == true)
                  ListTile(
                    leading: const Icon(Icons.touch_app_outlined),
                    title: Text(appText('手动隐藏页面元素')),
                    onTap: () => Navigator.pop(context, 'adFilterSelect'),
                  ),
                if (hidden > 0)
                  ListTile(
                    leading: const Icon(Icons.restore_rounded),
                    title: Text(appText('恢复手动隐藏的元素')),
                    subtitle: Text(appText('已隐藏 {0} 项', [hidden])),
                    onTap: () => Navigator.pop(context, 'adFilterReset'),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(appText('完成')),
            ),
          ],
        ),
      );
      if (!mounted || action == null || !identical(tab, _current)) return;
      await channel.invokeMethod<void>(action, {
        ...args,
        if (action == 'adFilterEnable') 'enabled': !enabled,
      });
    } on PlatformException {
      if (mounted) _message(appText('无法修改此网页的广告过滤，请重试'));
    }
  }

  Widget _desktopSiteTile(BuildContext sheetContext, _Tab tab, String url) =>
      SwitchListTile(
        title: Text(appText('桌面版网站')),
        secondary: const Icon(Icons.desktop_windows_outlined),
        value: tab.desktopSite,
        onChanged: (enabled) => Navigator.pop(
          sheetContext,
          () => unawaited(_setDesktopSite(tab, url, enabled)),
        ),
      );

  Future<void> _setDesktopSite(_Tab tab, String url, bool enabled) async {
    final channel = _web;
    if (channel == null ||
        !identical(tab, _current) ||
        tab.url != url ||
        _sync?.clearingLocalData == true) {
      return;
    }
    try {
      final site = await channel.invokeMethod<String>('desktopSiteKey', {
        'id': tab.id,
        'url': url,
      });
      if (!mounted || site == null || _sync?.clearingLocalData == true) return;
      if (_profile case final profile?) {
        _desktopSites = BrowserPreferences.saveDesktopSite(
          profile.preferencesFile,
          site,
          enabled,
        );
      } else if (enabled) {
        _desktopSites.add(site);
      } else {
        _desktopSites.remove(site);
      }
      await _applyDesktopSites();
    } on PlatformException catch (error) {
      if (mounted) _message(error.message ?? appText('无法切换网页版本，请重试'));
    } on FileSystemException {
      if (mounted) _message(appText('无法保存桌面网站设置，请重试'));
    }
  }

  Future<void> _applyDesktopSites() async {
    try {
      await _web?.invokeMethod<void>('desktopSites', _desktopSites.toList());
    } on PlatformException catch (error) {
      if (mounted) _message(error.message ?? appText('无法应用桌面网站设置，请重试'));
    }
  }

  void _openQuickTransfer() {
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) =>
            QuickTransferPage(takeDownloads: widget.takeQuickTransferDownloads),
      ),
    );
  }

  void _openLiveTv() {
    Navigator.of(
      context,
    ).push<void>(MaterialPageRoute(builder: (_) => LiveTvPage(sync: _sync)));
  }

  Future<void> _openPageMenu() async {
    final tab = _current;
    final url = tab.url;
    final isWebPage = browserWebAddress(url) != null;
    final saved = _bookmarked;
    final canBookmark =
        !saved &&
        isWebPage &&
        _profile != null &&
        _sync?.clearingLocalData != true;
    final action = await showModalBottomSheet<VoidCallback>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 640),
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colors = Theme.of(sheetContext).colorScheme;
        Widget shortcut(
          String label,
          IconData icon,
          VoidCallback? run, {
          bool? toggled,
        }) {
          final active = toggled == true;
          return Semantics(
            toggled: toggled,
            child: TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(double.infinity, 84),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: run == null
                  ? null
                  : () => Navigator.pop(sheetContext, run),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Stack(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: active
                              ? colors.primaryContainer
                              : colors.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(
                          icon,
                          size: 24,
                          color: active ? colors.onPrimaryContainer : null,
                        ),
                      ),
                      if (active)
                        PositionedDirectional(
                          end: 0,
                          bottom: 0,
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: colors.primary,
                              shape: const CircleBorder(),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(2),
                              child: Icon(
                                Icons.check_rounded,
                                size: 11,
                                color: colors.onPrimary,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    appText(label),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13),
                  ),
                ],
              ),
            ),
          );
        }

        final shortcuts = [
          shortcut('书签管理', Icons.bookmarks_outlined, _openLibrary),
          if (url != null)
            shortcut(
              saved ? '已加入书签' : '加入书签',
              saved ? Icons.star_rounded : Icons.star_outline_rounded,
              canBookmark
                  ? () {
                      if (identical(tab, _current) &&
                          tab.url == url &&
                          !_bookmarked) {
                        unawaited(
                          _bookmarkCurrentPage(
                            removeIfSaved: false,
                            aboveToolbar: true,
                          ),
                        );
                      }
                    }
                  : null,
            ),
          if (isWebPage)
            shortcut('广告过滤', Icons.shield_outlined, () => _openAdFilter(tab)),
          if (url != null)
            shortcut('刷新', Icons.refresh_rounded, () {
              if (identical(tab, _current) && tab.url == url) {
                unawaited(_command('reload', tab));
              }
            }),
          if (url != null && isWebPage)
            shortcut(
              '桌面版网站',
              Icons.desktop_windows_outlined,
              () => unawaited(_setDesktopSite(tab, url, !tab.desktopSite)),
              toggled: tab.desktopSite,
            ),
          if (url != null) ...[
            shortcut('文件快传', Icons.bolt_rounded, _openQuickTransfer),
            shortcut('电视直播', Icons.live_tv_outlined, _openLiveTv),
          ],
          shortcut(
            '设置',
            Icons.settings_outlined,
            _sync == null ? null : _openSettings,
          ),
        ];

        return SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: SingleChildScrollView(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final minWidth =
                    MediaQuery.textScalerOf(context).scale(14) * (72 / 14);
                final columns = (constraints.maxWidth / minWidth)
                    .floor()
                    .clamp(1, shortcuts.length < 4 ? shortcuts.length : 4)
                    .toInt();
                return Column(
                  children: [
                    for (
                      var start = 0;
                      start < shortcuts.length;
                      start += columns
                    )
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (
                            var index = start;
                            index < start + columns;
                            index++
                          )
                            Expanded(
                              child: index < shortcuts.length
                                  ? shortcuts[index]
                                  : const SizedBox.shrink(),
                            ),
                        ],
                      ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
    if (mounted) action?.call();
  }

  Future<void> _openBrowserMenu() async {
    final tab = _current;
    final currentUrl = tab.url;
    final action = await showModalBottomSheet<VoidCallback>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (sheetContext) {
        Widget item(String label, IconData icon, VoidCallback run) => ListTile(
          leading: Icon(icon, color: BrowserChrome.ink),
          title: Text(label),
          onTap: () => Navigator.pop(sheetContext, run),
        );
        return FractionallySizedBox(
          heightFactor: .78,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
            children: [
              item(appText('新建标签页'), Icons.add, _newTab),
              item(
                appText('浏览历史'),
                Icons.history,
                () => _openLibrary(history: true),
              ),
              item(
                appText('打开本地 PDF 或视频'),
                Icons.folder_open_outlined,
                _pickMedia,
              ),
              if (currentUrl != null) ...[
                item(
                  appText('广告过滤'),
                  Icons.shield_outlined,
                  () => _openAdFilter(tab),
                ),
                item(
                  appText('刷新网页'),
                  Icons.refresh_rounded,
                  () => unawaited(_command('reload', tab)),
                ),
                if (browserWebAddress(currentUrl) != null)
                  _desktopSiteTile(sheetContext, tab, currentUrl),
                item(appText('复制网址'), Icons.link_rounded, () async {
                  await Clipboard.setData(ClipboardData(text: currentUrl));
                  if (mounted) _message(appText('已复制网址'));
                }),
                item(
                  _bookmarked ? appText('移除书签') : appText('添加书签'),
                  _bookmarked ? Icons.star : Icons.star_border,
                  () {
                    if (identical(tab, _current) && tab.url == currentUrl) {
                      unawaited(_bookmarkCurrentPage());
                    }
                  },
                ),
                item(appText('分享网页'), Icons.share_outlined, _sharePage),
                if (_profile != null)
                  item(
                    appText('浏览器设置'),
                    Icons.settings_outlined,
                    _openSettings,
                  ),
              ],
            ],
          ),
        );
      },
    );
    if (mounted) action?.call();
  }

  Widget _bottomBar() => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      border: const Border(top: BorderSide(color: BrowserChrome.outline)),
    ),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(child: _tabsButton()),
              Expanded(child: _downloadsButton()),
              Expanded(
                child: _button(
                  Icons.live_tv_outlined,
                  appText('电视直播'),
                  _openLiveTv,
                ),
              ),
              Expanded(
                child: _button(
                  Icons.bolt_rounded,
                  appText('文件快传'),
                  _openQuickTransfer,
                ),
              ),
              Expanded(
                child: _button(
                  Icons.menu_rounded,
                  appText('菜单'),
                  _openPageMenu,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _browser() {
    final tab = _current;
    return Column(
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_webCreated)
                Offstage(
                  offstage: tab.url == null,
                  child: AndroidView(
                    viewType: _viewType,
                    onPlatformViewCreated: _connectWeb,
                  ),
                ),
              if (tab.url == null) _newTabPage(),
              if (tab.url != null && (tab.waitingForPage || tab.loadFailed))
                ColoredBox(
                  color: Theme.of(context).colorScheme.surface,
                  child: Center(
                    child: tab.loadFailed
                        ? Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(appText('网页加载失败')),
                              const SizedBox(height: 12),
                              TextButton.icon(
                                onPressed: () {
                                  if (browserWebAddress(tab.url)
                                      case final uri?) {
                                    _openAddress(uri);
                                  }
                                },
                                icon: const Icon(Icons.refresh_rounded),
                                label: Text(appText('重新加载')),
                              ),
                            ],
                          )
                        : Text(appText('正在加载网页…')),
                  ),
                ),
            ],
          ),
        ),
        if (tab.url != null) ...[
          if (tab.progress < 100)
            SizedBox(
              height: 2,
              child: LinearProgressIndicator(
                color: BrowserChrome.accent,
                value: tab.progress == 0 ? null : tab.progress / 100,
              ),
            ),
          _webToolbar(tab),
        ] else
          _bottomBar(),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final surface = Theme.of(context).colorScheme.surface;
    final browser = SafeArea(child: _browser());
    final downloads = ColoredBox(
      color: surface,
      child: SafeArea(bottom: false, child: widget.downloads(_closeDownloads)),
    );
    return AnimatedBuilder(
      animation: _downloadsTransition,
      builder: (context, _) {
        final progress = _downloadsTransition.value;
        final browserActive = !_showDownloads && progress == 0;
        return PopScope(
          // The download screen uses the browser route and handles back while visible.
          canPop: browserActive && !_current.back,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_showDownloads) {
              if (ModalRoute.of(context)?.willHandlePopInternally == true) {
                Navigator.of(context).pop();
              } else {
                _closeDownloads();
              }
            } else if (browserActive && _current.back) {
              unawaited(_command('back', _current));
            }
          },
          child: Scaffold(
            resizeToAvoidBottomInset:
                _showDownloads || progress > 0 || _current.url != null,
            backgroundColor: _current.url == null
                ? BrowserChrome.surface
                : surface,
            body: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _pageLayer(
                    hidden: progress == 1,
                    interactive: browserActive,
                    child: browser,
                  ),
                  _pageLayer(
                    hidden: progress == 0,
                    interactive: _showDownloads && progress == 1,
                    child: FractionalTranslation(
                      translation: Offset(
                        (1 - progress) * _downloadsSlideDirection,
                        0,
                      ),
                      child: downloads,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _pageLayer({
    required bool hidden,
    required bool interactive,
    required Widget child,
  }) => Offstage(
    offstage: hidden,
    child: ExcludeFocus(
      excluding: !interactive,
      child: IgnorePointer(
        ignoring: !interactive,
        child: ExcludeSemantics(excluding: !interactive, child: child),
      ),
    ),
  );
}
