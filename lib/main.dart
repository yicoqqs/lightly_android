import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse, FontFeature;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'android_browser_home.dart';
import 'android_storage.dart';
import 'bilibili_video.dart';
import 'bilibili_video_dialog.dart';
import 'bt_file_dialog.dart';
import 'browser_navigation.dart';
import 'browser_profile_reset.dart';
import 'cast_dialog.dart';
import 'cast_server.dart';
import 'cloud_session_page.dart';
import 'cloud_share.dart';
import 'native_cloud_share.dart';
import 'dash_manifest.dart';
import 'dlna_cast.dart';
import 'download_engine.dart';
import 'download_directory_page.dart';
import 'download_link_history.dart';
import 'download_link_history_page.dart';
import 'download_rate.dart';
import 'download_settings.dart';
import 'douyin_video.dart';
import 'douyin_video_dialog.dart';
import 'file_action_menu.dart';
import 'github_download.dart';
import 'hls_download.dart';
import 'hls_download_options.dart';
import 'lightly_palette.dart';
import 'quark_login_platform.dart';
import 'quark_recovery.dart';
import 'quark_share.dart';
import 'quark_share_dialog.dart';
import 'quick_transfer_page.dart';
import 'storage_file_operations.dart';
import 'xunlei_share.dart';
import 'task_history.dart';
import 'task_folder.dart' show createDownloadSubdirectory;
import 'transfer_format.dart';
import 'video_download_dialog.dart' show VideoSelection;
import 'video_playlist.dart';
import 'video_positions.dart';
import 'app_language.dart';
import 'app_version.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AndroidStorage.initialize();
  runApp(const DownloadApp());
}

class DownloadApp extends StatefulWidget {
  const DownloadApp({super.key});

  @override
  State<DownloadApp> createState() => _DownloadAppState();
}

class _DownloadAppState extends State<DownloadApp> with WidgetsBindingObserver {
  static final _supportedLocales = [
    const Locale('en'),
    for (final language in kMaterialSupportedLanguages)
      if (language != 'en') Locale(language),
    const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    const Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hant',
      countryCode: 'HK',
    ),
    const Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hant',
      countryCode: 'MO',
    ),
    const Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hant',
      countryCode: 'TW',
    ),
  ];

  final _downloadsKey = GlobalKey<_DownloadHomeState>();
  final _unfinishedDownloads = ValueNotifier<int>(0);
  final _navigatorKey = GlobalKey<NavigatorState>();

  ThemeData _theme() {
    final colors = LightlyPalette.colors;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: colors.outlineVariant),
    );
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    return ThemeData(
      useMaterial3: true,
      splashFactory: InkRipple.splashFactory,
      colorScheme: colors,
      scaffoldBackgroundColor: colors.surfaceContainerLow,
      cardTheme: CardThemeData(
        color: colors.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: colors.outlineVariant),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        titleTextStyle: TextStyle(
          color: colors.onSurface,
          fontSize: 22,
          fontWeight: FontWeight.w500,
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: colors.surfaceContainerLow,
        border: border,
        enabledBorder: border,
        focusedBorder: border.copyWith(
          borderSide: BorderSide(color: colors.primary, width: 1.5),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(shape: buttonShape),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: buttonShape,
          side: BorderSide(color: colors.outlineVariant),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        linearMinHeight: 6,
        borderRadius: BorderRadius.circular(8),
        color: colors.primary,
        linearTrackColor: colors.secondaryContainer,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: colors.surface,
        indicatorColor: colors.primaryContainer,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    updateAppLanguage(binding.platformDispatcher.locales);
    binding.addObserver(this);
  }

  @override
  void didChangeLocales(List<Locale>? locales) => updateAppLanguage(locales);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unfinishedDownloads.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: _supportedLocales,
    onGenerateTitle: (_) => appText('轻'),
    debugShowCheckedModeBanner: false,
    theme: _theme(),
    navigatorKey: _navigatorKey,
    builder: (context, child) =>
        CastRemoteShortcut(navigatorKey: _navigatorKey, child: child!),
    home: AndroidBrowserHome(
      unfinishedDownloads: _unfinishedDownloads,
      downloads: (onBack) => DownloadHome(
        key: _downloadsKey,
        onBack: onBack,
        unfinishedDownloads: _unfinishedDownloads,
      ),
      onDownloadsOpened: () => _downloadsKey.currentState?.openTaskList(),
      takeQuickTransferDownloads: () async =>
          await _downloadsKey.currentState?._takeQuickTransferDownloads() ??
          const [],
      onDownloadNetworkChanged: () =>
          _downloadsKey.currentState?._networkChanged(),
      profileDirectory: Directory(AndroidStorage.files),
      onSyncedDownloadSettings: () {
        unawaited(_downloadsKey.currentState?.reloadSyncedSettings());
      },
      onSyncedQuarkSession: () async {
        await _downloadsKey.currentState?.engine.updateAndroidQuarkSession();
      },
      onDownload: (request) async {
        await _downloadsKey.currentState?.newBrowserTask(request);
      },
      onVideoDownload:
          (url, title, page, userAgent, {required showOptions}) async {
            final downloads = _downloadsKey.currentState;
            if (downloads == null) {
              return appText('下载队列正在启动，请稍后重试');
            }
            return downloads.newBrowserVideoTask(
              url,
              title,
              page,
              userAgent,
              showOptions: showOptions,
            );
          },
      onVideoWorkDownload: (work) async {
        await _downloadsKey.currentState?.downloadVideoWork(work);
      },
    ),
  );
}

class _TorrentFile {
  const _TorrentFile(this.index, this.path, this.length, this.completed);

  final int index;
  final String path;
  final int length;
  final int completed;

  String get name => File(path).uri.pathSegments.last;
  bool get isComplete => completed >= length;
  double get progress => length == 0 ? 1 : completed / length;
  (int, String, int) get identity => (index, path, length);

  static List<_TorrentFile> readList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item case {
          'index': final int index,
          'path': final String path,
        } when index >= 0 && path.isNotEmpty)
          if (int.tryParse('${item['length']}') case final int length
              when length >= 0)
            _TorrentFile(
              index,
              path,
              length,
              (int.tryParse('${item['completedLength']}') ?? 0).clamp(
                0,
                length,
              ),
            ),
    ];
  }

  Map<String, Object> toRecord() => {
    'index': index,
    'path': path,
    'length': length,
    'completedLength': completed,
  };
}

typedef _TorrentFileRow = ({DownloadTask task, _TorrentFile file});

typedef _NewDownloadInput = ({String id, String address});

class DownloadTask {
  DownloadTask(this.source, this.kind);
  static final _recordRandom = Random.secure();
  String recordId =
      '${DateTime.now().microsecondsSinceEpoch}:${_recordRandom.nextInt(1 << 32)}';
  static const _unsupportedShareSuffix = '分享下载尚未接入';
  String source;
  _NewDownloadInput? _newDownloadInput;
  final String kind;
  String? gid;
  List<int>? torrentBytes;
  List<int>? torrentFileIndices;
  ({String torrent, List<int> indices})? magnetSelection;
  String state = appText('正在提交');
  double progress = 0;
  bool checkingLocalFiles = false;
  bool verifyingSource = false;
  bool canSkipSourceVerification = false;
  int downloadBytesPerSecond = 0;
  final _downloadRate = DownloadRate();
  final _torrentFileRates = <int, DownloadRate>{};
  int downloadedBytes = 0;
  int? totalDownloadBytes;
  String progressDetail = '';
  String? pendingAction;
  ({double? fraction})? mp4Conversion;
  String? errorMessage;
  String? filename;
  String? outputPath;
  bool outputMissing = false;
  bool originalVideoAvailable = false;
  List<String>? relocatedTorrentFiles;
  List<_TorrentFile>? _torrentFileEntries;
  String? originalOutputPath;
  String? mp4SourcePath;
  String? downloadDirectory;
  ({String baseDirectory, List<String> folders})? _cloudLocation;
  int? connections;
  final speedSamples = <int>[];
  String? expectedSha256;
  String? bilibiliAudio;
  List<String> bilibiliAudioBackups = const [];
  String? videoReferer;
  String? videoUserAgent;
  bool isHlsDownload = false;
  bool hlsManifestReady = false;
  String? hlsVariantUrl;
  String? hlsAudioUrl;
  String? _hlsPackageFolder;
  Directory? _hlsPackageFolderFor(File manifest) => _hlsPackageFolder == null
      ? null
      : Directory('${manifest.parent.path}/$_hlsPackageFolder');
  HlsPlaylist? _initialHlsPlaylist;
  bool hlsPaused = false;
  bool hlsRunning = false;
  bool hlsDownloading = false;
  bool get isDownloading => state == 'active' || hlsDownloading;
  String get speed => isDownloading && !checkingLocalFiles && !verifyingSource
      ? '${formatTransferBytes(downloadBytesPerSecond)}/s'
      : '';

  String _speedForTorrentFile(_TorrentFile file) {
    if (file.isComplete || !isDownloading || checkingLocalFiles) return '';
    if (_torrentFileEntries?.length == 1) return speed;
    final rate = _torrentFileRates[file.index]?.bytesPerSecond ?? 0;
    return '${formatTransferBytes(rate)}/s';
  }

  void _resetDownloadRate() {
    _downloadRate.reset();
    _torrentFileRates.clear();
    speedSamples.clear();
    downloadBytesPerSecond = 0;
  }

  int? completedAt;
  int? createdAt = DateTime.now().millisecondsSinceEpoch;
  bool pausedForWifi = false;
  bool processesHls = false;
  bool? saveToPublicDownloads;
  DownloadFolder externalFolder = const DownloadFolder();
  bool savedToPublicDownloads = false;
  bool publicSaveFailed = false;
  bool get needsPublicSave =>
      saveToPublicDownloads == true &&
      !savedToPublicDownloads &&
      !publicSaveFailed;
  String get externalDestination => externalFolder.treeUri == null
      ? appText('手机 Download')
      : appText('所选文件夹');
  String get queueState {
    if (hlsPaused) return 'paused';
    if (state == 'complete' && processesHls) {
      return hlsRunning ? 'active' : 'waiting';
    }
    if (state == 'complete' && needsPublicSave) return 'active';
    return state;
  }

  int playbackPositionMs = 0;
  factory DownloadTask.fromRecord(Map<String, dynamic> record) {
    final task = DownloadTask(
      record['source'] as String? ?? '',
      record['kind'] as String? ?? '下载任务',
    );
    task.gid = record['gid'] as String?;
    task.recordId = record['recordId'] as String? ?? task.recordId;
    if (record case {
      'downloadInputId': final String id,
      'downloadInputAddress': final String address,
    } when id.isNotEmpty && address.isNotEmpty) {
      task._newDownloadInput = (id: id, address: address);
    }
    task.state = record['state'] as String? ?? 'waiting';
    task.progress = (record['progress'] as num?)?.toDouble() ?? 0;
    task.progressDetail = record['progressDetail'] as String? ?? '';
    task.errorMessage = record['errorMessage'] as String?;
    task.filename = record['filename'] as String?;
    task.outputPath = record['outputPath'] as String?;
    task.originalOutputPath = record['originalOutputPath'] as String?;
    task.mp4SourcePath = record['mp4SourcePath'] as String?;
    if (record['relocatedTorrentFiles'] case final List paths) {
      task.relocatedTorrentFiles = paths.whereType<String>().toList();
    }
    if (record['torrentFiles'] is List) {
      task._torrentFileEntries = _TorrentFile.readList(record['torrentFiles']);
    }
    task.downloadDirectory = record['downloadDirectory'] as String?;
    if (record
        case {
          'cloudFolderBase': final String baseDirectory,
          'cloudFolders': final List folders,
        }
        when isValidDownloadDirectory(baseDirectory) &&
            folders.every((folder) => folder is String)) {
      task._cloudLocation = (
        baseDirectory: baseDirectory,
        folders: List<String>.unmodifiable(folders),
      );
    }
    task.connections = record['connections'] as int?;
    task.expectedSha256 = record['expectedSha256'] as String?;
    task.bilibiliAudio = record['bilibiliAudio'] as String?;
    if (record['bilibiliAudioBackups'] case final List urls) {
      task.bilibiliAudioBackups = urls.whereType<String>().toList();
    }
    task.videoReferer = record['videoReferer'] as String?;
    task.videoUserAgent = record['videoUserAgent'] as String?;
    task.isHlsDownload =
        record['isHlsDownload'] == true || record['videoMp4'] is bool;
    task.hlsManifestReady = record['hlsManifestReady'] == true;
    task.hlsVariantUrl = record['hlsVariantUrl'] as String?;
    task.hlsAudioUrl = record['hlsAudioUrl'] as String?;
    if (record['hlsPackageFolder'] case final String folder
        when isDownloadFolderName(folder)) {
      task._hlsPackageFolder = folder;
    }
    task.hlsPaused = record['hlsPaused'] == true;
    task.completedAt = record['completedAt'] as int?;
    task.createdAt = record['createdAt'] as int?;
    task.pausedForWifi = record['pausedForWifi'] == true;
    task.processesHls =
        record['hlsPending'] == true ||
        record['convertHls'] == true ||
        record['saveHlsAsTs'] == true;
    final publicSave = record['saveToPublicDownloads'];
    task.saveToPublicDownloads = publicSave is bool
        ? publicSave
        : task.gid == null
        ? null
        : false;
    task.externalFolder = DownloadFolder.fromJson(record['externalFolder']);
    task.savedToPublicDownloads = record['savedToPublicDownloads'] == true;
    task.publicSaveFailed = record['publicSaveFailed'] == true;
    final playbackPosition = record['playbackPositionMs'];
    if (playbackPosition is int && playbackPosition > 0) {
      task.playbackPositionMs = playbackPosition;
    }
    return task;
  }

  Map<String, dynamic> toRecord() => {
    'recordId': recordId,
    'source': source,
    if (_newDownloadInput case final input?) ...{
      'downloadInputId': input.id,
      'downloadInputAddress': input.address,
    },
    'kind': kind,
    'gid': gid,
    'state': state,
    'progress': progress,
    'progressDetail': progressDetail,
    'errorMessage': errorMessage,
    'filename': filename,
    'outputPath': outputPath,
    if (originalOutputPath != null) 'originalOutputPath': originalOutputPath,
    if (mp4SourcePath != null) 'mp4SourcePath': mp4SourcePath,
    if (relocatedTorrentFiles != null)
      'relocatedTorrentFiles': relocatedTorrentFiles,
    if (_torrentFileEntries case final files?)
      'torrentFiles': files.map((file) => file.toRecord()).toList(),
    'downloadDirectory': downloadDirectory,
    if (_cloudLocation case final location?) ...{
      'cloudFolderBase': location.baseDirectory,
      'cloudFolders': location.folders,
    },
    'connections': connections,
    'expectedSha256': expectedSha256,
    if (bilibiliAudio != null) 'bilibiliAudio': bilibiliAudio,
    if (bilibiliAudioBackups.isNotEmpty)
      'bilibiliAudioBackups': bilibiliAudioBackups,
    if (videoReferer != null) 'videoReferer': videoReferer,
    if (videoUserAgent != null) 'videoUserAgent': videoUserAgent,
    if (isHlsDownload) 'isHlsDownload': true,
    if (hlsManifestReady) 'hlsManifestReady': true,
    if (hlsVariantUrl != null) 'hlsVariantUrl': hlsVariantUrl,
    if (hlsAudioUrl != null) 'hlsAudioUrl': hlsAudioUrl,
    if (_hlsPackageFolder != null) 'hlsPackageFolder': _hlsPackageFolder,
    if (hlsPaused) 'hlsPaused': true,
    'completedAt': completedAt,
    if (createdAt != null) 'createdAt': createdAt,
    if (pausedForWifi) 'pausedForWifi': true,
    if (processesHls) 'hlsPending': true,
    if (saveToPublicDownloads != null)
      'saveToPublicDownloads': saveToPublicDownloads,
    if (saveToPublicDownloads == true)
      'externalFolder': externalFolder.toJson(),
    if (savedToPublicDownloads) 'savedToPublicDownloads': true,
    if (publicSaveFailed) 'publicSaveFailed': true,
    if (playbackPositionMs > 0) 'playbackPositionMs': playbackPositionMs,
  };

  String? get downloadLink {
    final uri = Uri.tryParse(source);
    if (uri == null) return null;
    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      return source;
    }
    return uri.scheme == 'magnet' ? source : null;
  }

  bool get hasEngineTask =>
      gid?.startsWith('http-') == true || gid?.startsWith('bt-') == true;

  bool get isDash => kind == 'DASH 视频' || gid?.startsWith('dash-') == true;
  bool get hasDirectVideo =>
      gid?.startsWith('hls-') == true || gid?.startsWith('dash-') == true;

  bool get isTorrent =>
      source.startsWith('magnet:') ||
      kind == '种子文件' ||
      gid?.startsWith('bt-') == true;

  String get sourceLabel => isTorrent ? '磁力 / BT' : kind;

  static final _extensionPattern = RegExp(r'\.([a-zA-Z0-9]+)$');

  String get fileFormat {
    final name = outputPath ?? filename ?? Uri.tryParse(source)?.path ?? '';
    return _formatForName(name);
  }

  static String _formatForName(String name) {
    final extension = _extensionPattern
        .firstMatch(name)
        ?.group(1)
        ?.toLowerCase();
    return switch (extension) {
      'mp4' ||
      'm4v' ||
      'mkv' ||
      'webm' ||
      'mov' ||
      'ts' ||
      'avi' ||
      'm3u8' ||
      'mpd' ||
      'flv' ||
      'wmv' => '视频',
      'mp3' || 'm4a' || 'flac' || 'wav' || 'aac' || 'ogg' => '音频',
      'jpg' || 'jpeg' || 'png' || 'gif' || 'webp' || 'heic' => '图片',
      'zip' || 'rar' || '7z' || 'gz' || 'tar' => '压缩包',
      'pdf' || 'txt' || 'doc' || 'docx' || 'xlsx' || 'pptx' || 'epub' => '文档',
      _ => '其他',
    };
  }

  IconData get fileIcon => _iconForFormat(fileFormat);

  static IconData _iconForFormat(String format) => switch (format) {
    '视频' => Icons.play_circle_outline_rounded,
    '音频' => Icons.audio_file_outlined,
    '图片' => Icons.image_outlined,
    '压缩包' => Icons.folder_zip_outlined,
    '文档' => Icons.description_outlined,
    _ => Icons.insert_drive_file_outlined,
  };

  String get displayName {
    if (filename case final name? when name.isNotEmpty) {
      if (isDash && name.toLowerCase().endsWith('.mpd')) {
        return '${name.substring(0, name.length - 4)}.mp4';
      }
      return name;
    }
    if (kind == '种子文件') return source;
    if (kind == '磁力链接') return appText('正在获取磁力资源信息');
    final uri = Uri.tryParse(source);
    final name = uri?.pathSegments.where((part) => part.isNotEmpty).lastOrNull;
    return name == null || name.isEmpty
        ? appText(kind)
        : Uri.decodeComponent(name);
  }

  String get engineLabel {
    if (gid?.startsWith('http-') == true) return 'HTTP · Rust';
    if (gid?.startsWith('bt-') == true) return 'BT · Rust';
    if (gid != null) return appText('旧版任务');
    if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
      return 'BT · Rust';
    }
    return appText(kind);
  }

  static const _stateLabels = {
    'active': '下载中',
    'waiting': '排队中',
    'paused': '已暂停',
    'complete': '已完成',
    'error': '下载失败',
    'removed': '已移除',
  };

  static String _formatPercent(double fraction) {
    final percent = fraction >= 1 ? 100.0 : (fraction * 100).clamp(0.0, 99.99);
    return percent.toStringAsFixed(2);
  }

  String? get downloadAmounts {
    if (!isDownloading ||
        checkingLocalFiles ||
        verifyingSource ||
        (pendingAction != null && !hlsDownloading)) {
      return null;
    }
    final downloaded = formatTransferBytes(downloadedBytes);
    final total = totalDownloadBytes;
    final totalLabel = total == null ? '—' : formatTransferBytes(total);
    return '$downloaded/$totalLabel'.replaceAll(' ', '');
  }

  String get statusLabel {
    if (pendingAction != null) return pendingAction!;
    if (outputMissing && originalVideoAvailable) {
      return appText('MP4 已移除，可播放原视频');
    }
    if (outputMissing) return appText('找不到下载文件，可能已移动或删除');
    if (hlsPaused) return appText(_stateLabels['paused']!);
    if (state == 'complete' && processesHls) return appText('等待处理视频分片');
    if (state == 'complete' && needsPublicSave) {
      return appText('等待保存到{0}', [externalDestination]);
    }
    if (state == 'complete' && publicSaveFailed) {
      return appText('已下载 · 保存到{0}失败', [externalDestination]);
    }
    if (pausedForWifi && state == 'paused') return appText('等待 Wi-Fi');
    if (checkingLocalFiles && state == 'active') return appText('正在校验本地文件');
    if (verifyingSource && state == 'active') return appText('正在校验新下载源');
    if (state == 'error') {
      return errorMessage?.isNotEmpty == true
          ? appText('下载失败：{0}', [errorMessage])
          : appText('下载失败');
    }
    if (state == 'active' && progress == 0 && speed == '0 B/s') {
      if (kind == '磁力链接' || kind == '磁力 / BT' || kind == '种子文件') {
        return progressDetail.isEmpty
            ? appText('正在寻找节点或获取种子信息')
            : appText('等待节点数据');
      }
      return progressDetail.isEmpty ? appText('正在连接源站') : appText('等待源站数据');
    }
    if (state.endsWith(_unsupportedShareSuffix)) {
      final provider = state.substring(
        0,
        state.length - _unsupportedShareSuffix.length,
      );
      return appText('{0}分享下载尚未接入', [appText(provider)]);
    }
    return appText(_stateLabels[state] ?? state);
  }
}

typedef _QuarkTaskSnapshot = ({
  DownloadTask task,
  String gid,
  QuarkRecoveryInfo info,
});
typedef _QuarkMatchRow = ({
  String gid,
  String name,
  QuarkShareEntry file,
  bool sameId,
});

class DownloadHome extends StatefulWidget {
  const DownloadHome({
    super.key,
    this.onBack,
    this.downloadEngine,
    this.historyStore,
    this.settingsStore,
    this.unfinishedDownloads,
  });
  final VoidCallback? onBack;
  final DownloadEngine? downloadEngine;
  final TaskHistoryStore? historyStore;
  final DownloadSettingsStore? settingsStore;
  final ValueNotifier<int>? unfinishedDownloads;
  @override
  State<DownloadHome> createState() => _DownloadHomeState();
}

enum _DownloadPage { tasks, settings }

class _HlsDownloadJob {
  final transfer = HlsTransfer();
  Future<void>? running;
  bool merging = false;
}

class _CompletedDownloadFolder {
  _CompletedDownloadFolder(this.id, this.name);

  final String id;
  final String name;
  final tasks = <DownloadTask>[];
  final children = <Object>[];
  int fileCount = 0;
}

class _DownloadHomeState extends State<DownloadHome> {
  _DownloadPage _page = _DownloadPage.tasks;
  LocalHistoryEntry? _subpage;
  final taskSearchController = TextEditingController();
  final _downloadClock = Stopwatch()..start();
  bool _showTaskSearch = false;
  String? _taskFormat;
  String? _taskSource;
  String? _taskStatus;
  ({int free, int total})? _downloadStorage;
  final tasks = <DownloadTask>[];
  final _expandedDownloadFolders = <String>{};
  final _collapsedSearchFolders = <String>{};
  final _quickTransferDownloads = <DownloadTask>{};
  final _quickTransferFiles = <String>{};
  final batchSelection = <DownloadTask>{};
  bool batchMode = false;
  bool batchBusy = false;
  late final DownloadEngine engine = widget.downloadEngine ?? DownloadEngine();
  late final TaskHistoryStore history =
      widget.historyStore ?? TaskHistoryStore.forCurrentUser();
  late final _videoPositions = VideoPositions(
    Platform.isAndroid
        ? File('${AndroidStorage.files}/video-positions.json')
        : null,
  );
  late final DownloadSettingsStore settingsStore =
      widget.settingsStore ?? DownloadSettingsStore.forCurrentUser();
  late DownloadSettings settings;
  String? settingsError;
  bool _savingDownloadSettings = false;
  final _hlsJobs = <DownloadTask, _HlsDownloadJob>{};
  final _videoPlaylists = <int, VideoPlaylistSession>{};
  int _nextVideoPlaylist = 0;
  bool _readingVideoRequests = false;
  Timer? poller;
  bool _pollerTracksActive = false;
  late final AppLifecycleListener _historyLifecycle;
  bool polling = false;
  final _quarkSharePasscodes = <String, String>{};
  bool restoring = true;
  bool _pendingRestored = false;
  bool _retryPendingOnce = true;
  bool _refreshAfterNetworkChange = false;
  DateTime? _pendingRetryAt;
  bool historyLoaded = false;
  String? historyError;
  String? appVersion;

  bool get _usePublicDownloads =>
      AndroidStorage.directPublicDownloads != null ||
      (AndroidStorage.publicDownloads != null &&
          settings.saveToPublicDownloads);

  DownloadFolder get _selectedDownloadFolder =>
      AndroidStorage.directPublicDownloads != null &&
          settings.folder.treeUri != null
      ? const DownloadFolder()
      : settings.folder;

  String get _workingDownloadDirectory {
    final direct = AndroidStorage.directPublicDownloads;
    final relative = _selectedDownloadFolder.relative;
    final root = direct ?? settings.directory;
    if (relative.isEmpty || (direct == null && _usePublicDownloads))
      return root;
    return '$root/$relative';
  }

  bool _writesDirectlyToPublic(String? directory) {
    final root = AndroidStorage.directPublicDownloads;
    return root != null &&
        directory != null &&
        Directory(directory).absolute.uri.normalizePath().toString().startsWith(
          Directory(root).absolute.uri.normalizePath().toString(),
        );
  }

  String get _displayDownloadDirectory =>
      AndroidStorage.directPublicDownloads == null && _usePublicDownloads
      ? settings.folder.label ??
            [
              AndroidStorage.publicDownloads!,
              if (settings.folder.relative.isNotEmpty) settings.folder.relative,
            ].join('/')
      : _workingDownloadDirectory;

  @override
  void initState() {
    super.initState();
    videoPlaylistChannel.setMethodCallHandler((call) async {
      if (call.method == 'videoAvailable') {
        unawaited(_readVideoRequests());
        return null;
      }
      final id = (call.arguments as Map?)?['id'];
      return _videoPlaylists[id]?.handle(call);
    });
    if (Platform.isAndroid) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_readVideoRequests());
      });
    }
    _historyLifecycle = AppLifecycleListener(
      onResume: () {
        unawaited(_readDownloadStorage());
        unawaited(_refreshCompletedAvailability());
        if (!_pendingRestored || _needsDownloadPolling) unawaited(refresh());
      },
      onExitRequested: () async {
        await persistHistory();
        return AppExitResponse.exit;
      },
    );
    loadAppVersion();
    unawaited(_readDownloadStorage());
    try {
      settings = settingsStore.load();
    } catch (_) {
      settings = DownloadSettings.defaults();
      settingsError = appText('下载设置读取失败，请重新保存设置');
    }
    browserProfileResets.addListener(_onLocalProfileReset);
    restoreHistoryAndPending();
  }

  bool _androidBackgroundActive = false;
  bool _updatingAndroidBackground = false;

  Future<void> _readDownloadStorage() async {
    if (!Platform.isAndroid) return;
    try {
      final stats = await androidDownloads.invokeMapMethod<String, int>(
        'downloadStorage',
      );
      final free = stats?['free'];
      final total = stats?['total'];
      if (!mounted || free == null || total == null) return;
      if (_downloadStorage != (free: free, total: total)) {
        setState(() => _downloadStorage = (free: free, total: total));
      }
    } on PlatformException {
      // Storage information can be temporarily unavailable.
    } on MissingPluginException {
      // The app can still manage downloads without volume statistics.
    }
  }

  bool get _needsDownloadService => tasks.any(
    (task) =>
        task.state == 'active' ||
        task.state == 'waiting' ||
        ((task.processesHls || task.needsPublicSave) &&
            task.pendingAction != null),
  );

  Future<void> _syncAndroidBackground() async {
    if (!Platform.isAndroid || _updatingAndroidBackground || !mounted) return;
    final active = _needsDownloadService;
    if (active == _androidBackgroundActive) return;
    _updatingAndroidBackground = true;
    try {
      await androidDownloads.invokeMethod<void>('setBackgroundDownload', {
        'active': active,
      });
      _androidBackgroundActive = active;
    } on PlatformException {
      // The foreground service can start the next time this activity is visible.
    } finally {
      _updatingAndroidBackground = false;
    }
    if (_androidBackgroundActive == active && active != _needsDownloadService) {
      unawaited(_syncAndroidBackground());
    }
  }

  void _mobileMessage(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message), action: action));
  }

  Future<bool> _wifiAllowsTransfer() async {
    if (!Platform.isAndroid || !settings.wifiOnly) return true;
    try {
      return await androidDownloads.invokeMethod<bool>('downloadOnWifi') ==
          true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> _requireDownloadNetwork() async {
    final allowed = await _wifiAllowsTransfer();
    if (!allowed) _mobileMessage(appText('仅 Wi-Fi 下载已开启，请连接 Wi-Fi 后再试'));
    return allowed;
  }

  void _networkChanged() {
    if (!settings.wifiOnly) return;
    if (polling) {
      _refreshAfterNetworkChange = true;
    } else {
      unawaited(refresh());
    }
  }

  bool get _needsDownloadPolling => tasks.any(
    (task) =>
        (task.gid != null &&
            (task.state == 'waiting' || task.state == 'active')) ||
        (task.state == 'complete' &&
            task.pendingAction == null &&
            ((task.processesHls && !task.hlsPaused) || task.needsPublicSave)),
  );

  void _scheduleDownloadRefresh() {
    if (!mounted || restoring || polling) return;
    final tracking = _needsDownloadPolling;
    final retry = !_pendingRestored && _retryPendingOnce;
    if (!tracking && !retry) {
      poller?.cancel();
      poller = null;
      return;
    }
    if (poller != null && tracking == _pollerTracksActive) return;
    poller?.cancel();
    _pollerTracksActive = tracking;
    final delay = tracking
        ? const Duration(seconds: 1)
        : _pendingRetryAt?.difference(DateTime.now()) ?? Duration.zero;
    poller = Timer(delay, () {
      poller = null;
      unawaited(refresh());
    });
  }

  Future<bool> _applyWifiPolicy(bool allowed) async {
    var changed = false;
    for (final task in List.of(tasks)) {
      if (!mounted) break;
      if (!tasks.contains(task) ||
          task.pendingAction != null ||
          !task.hasEngineTask) {
        continue;
      }
      final resume = allowed && task.pausedForWifi && task.state == 'paused';
      final pause =
          !allowed && (task.state == 'active' || task.state == 'waiting');
      if (!resume && !pause) continue;
      task.pendingAction = resume ? appText('正在继续…') : appText('正在暂停…');
      try {
        if (resume) {
          await engine.resume(task.gid!);
        } else {
          await engine.pause(task.gid!);
        }
        task.pausedForWifi = pause;
        task.state = pause ? 'paused' : 'waiting';
        task._resetDownloadRate();
        changed = true;
      } on Exception {
        // A task can finish while the engine applies the network rule.
      } finally {
        task.pendingAction = null;
      }
    }
    return changed;
  }

  Future<void> _requestDownloadNotifications({bool explicit = false}) async {
    if (!Platform.isAndroid || !settings.notifyOnCompletion || !mounted) return;
    try {
      await androidDownloads.invokeMethod<void>(
        'requestDownloadNotifications',
        {'explicit': explicit},
      );
    } on PlatformException {
      // The in-app notification remains available.
    } on MissingPluginException {
      // The in-app notification remains available.
    }
  }

  Future<void> _notifyCompletion(
    DownloadTask task, {
    Iterable<String>? files,
  }) async {
    if (_writesDirectlyToPublic(task.downloadDirectory)) {
      try {
        await androidDownloads.invokeMethod<void>('indexPublicDownloads', {
          'paths': [
            for (final path
                in files ?? [if (task.outputPath case final path?) path])
              if (path.isNotEmpty) _taskFile(task, path).path,
          ],
        });
      } on PlatformException {
        // The files are already in Download if indexing is unavailable.
      } on MissingPluginException {
        // Desktop tests do not have the Android bridge.
      }
    }
    if (!mounted || !settings.notifyOnCompletion || !Platform.isAndroid) return;
    try {
      if (await androidDownloads.invokeMethod<bool>('notifyDownloadComplete', {
            'id': task.gid ?? task.source,
            'name': task.displayName,
          }) ==
          true) {
        return;
      }
    } on PlatformException {
      // Use the in-app notification if the system cannot post it.
    } on MissingPluginException {
      // Use the in-app notification if the system cannot post it.
    }
    if (mounted &&
        settings.notifyOnCompletion &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _mobileMessage(appText('已下载 {0}', [task.displayName]));
    }
  }

  Future<void> _savePublicDownload(DownloadTask task) async {
    final id = task.gid;
    if (!mounted || task.pendingAction != null || !tasks.contains(task)) return;
    setState(
      () =>
          task.pendingAction = appText('正在保存到{0}…', [task.externalDestination]),
    );
    try {
      if (id == null) throw StateError(appText('无法读取下载任务'));
      final package = await _offlineVideo(task);
      final packageFiles = await package?.files();
      final paths = task.isTorrent
          ? ((await engine.status(id))['files'] as List? ?? [])
                .whereType<Map>()
                .map((file) => file['path'])
                .whereType<String>()
          : [
              if (packageFiles != null)
                for (final file in packageFiles.reversed) file.path,
              if (task.outputPath case final path?
                  when package == null || task.mp4SourcePath != null)
                path,
            ];
      final directory = task.downloadDirectory ?? settings.directory;
      await androidDownloads.invokeMethod<void>('savePublicDownloads', {
        'task': id,
        'relative': task.externalFolder.relative,
        'treeUri': task.externalFolder.treeUri,
        'paths': [
          for (final path in paths.where((value) => value.isNotEmpty))
            if (File(path).isAbsolute) path else '$directory/$path',
        ],
      });
      task.savedToPublicDownloads = true;
      task.publicSaveFailed = false;
      unawaited(_notifyCompletion(task));
    } catch (_) {
      task.publicSaveFailed = true;
      if (mounted)
        _mobileMessage(
          appText('已下载到应用目录，保存到{0}失败', [task.externalDestination]),
        );
    } finally {
      task.pendingAction = null;
      if (mounted) setState(() {});
      await persistHistory();
      unawaited(_syncAndroidBackground());
    }
  }

  bool _isHlsTask(DownloadTask task) {
    final source = Uri.tryParse(task.source);
    return task.outputPath?.toLowerCase().endsWith('.m3u8') == true ||
        (source != null && isHlsVideo(source));
  }

  File _taskFile(DownloadTask task, String path) {
    final file = File(path);
    return file.isAbsolute
        ? file
        : File('${task.downloadDirectory ?? settings.directory}/$path');
  }

  Future<OfflineHlsVideo?> _offlineVideo(DownloadTask task) async {
    final path = task.mp4SourcePath ?? task.outputPath;
    return path == null ? null : OfflineHlsVideo.open(_taskFile(task, path));
  }

  Future<List<String>> _torrentFiles(DownloadTask task) async {
    if (task.relocatedTorrentFiles case final paths?) return paths;
    if (task._torrentFileEntries case final files?) {
      return files
          .map((file) => _taskFile(task, file.path).absolute.path)
          .toList();
    }
    final id = task.gid;
    if (id == null) return const [];
    final status = await engine.status(id);
    return [
      for (final item in (status['files'] as List? ?? const []))
        if ((item is Map ? item['path'] : null) case final String path
            when path.isNotEmpty)
          _taskFile(task, path).absolute.path,
    ];
  }

  Future<void> _refreshCompletedAvailability() async {
    var changed = false;
    for (final task in tasks.where(_hasFinalFile).toList()) {
      final path = _taskFile(task, task.outputPath!).path;
      final original = task.mp4SourcePath;
      final missing = !await _completedFileExists(task, path);
      final fallback =
          missing &&
          original != null &&
          await _completedFileExists(task, _taskFile(task, original).path);
      if (!mounted) return;
      if (!tasks.contains(task) ||
          !_hasFinalFile(task) ||
          _taskFile(task, task.outputPath!).path != path ||
          task.mp4SourcePath != original) {
        continue;
      }
      if (task.outputMissing != missing ||
          task.originalVideoAvailable != fallback) {
        task.outputMissing = missing;
        task.originalVideoAvailable = fallback;
        changed = true;
      }
    }
    if (mounted && changed) setState(() {});
  }

  Future<void> _storageChanged(List<StorageEntryChange> changes) async {
    var tasksChanged = false;
    for (final change in changes) {
      for (final source in _quickTransferFiles.toList()) {
        final updated = change.apply(source);
        if (updated == source) continue;
        _quickTransferFiles.remove(source);
        if (updated != null) _quickTransferFiles.add(updated);
      }
      try {
        _videoPositions.relocate(change);
      } on Exception {
        _mobileMessage(appText('无法保存播放进度'));
      }
      for (final task in tasks.where(_hasFinalFile).toList()) {
        final output = _taskFile(task, task.outputPath!).absolute.path;
        final original = task.mp4SourcePath == null
            ? null
            : _taskFile(task, task.mp4SourcePath!).absolute.path;
        final directory = task.downloadDirectory ?? settings.directory;
        var updated = change.apply(output);
        final updatedOriginal = original == null
            ? null
            : change.apply(original);
        final updatedDirectory = change.apply(directory);
        if (task.isTorrent &&
            (updated != output ||
                updatedDirectory != directory ||
                StorageEntryChange(
                      directory,
                      null,
                      folder: true,
                    ).apply(change.source) ==
                    null ||
                task.relocatedTorrentFiles?.any(
                      (path) => change.apply(path) != path,
                    ) ==
                    true)) {
          try {
            final files = await _torrentFiles(task);
            final updatedFiles = [
              for (final path in files)
                if (change.apply(path) case final next?) next,
            ];
            if (files.length != updatedFiles.length ||
                files.indexed.any((item) => item.$2 != updatedFiles[item.$1])) {
              task.relocatedTorrentFiles = updatedFiles;
              if (task._torrentFileEntries case final entries?) {
                task._torrentFileEntries = [
                  for (final file in entries)
                    if (change.apply(_taskFile(task, file.path).absolute.path)
                        case final path?)
                      _TorrentFile(
                        file.index,
                        path,
                        file.length,
                        file.completed,
                      ),
                ];
              }
              tasksChanged = true;
              updated ??= updatedFiles.firstOrNull;
            }
          } on Exception {
            // Keep the known output usable even if the engine no longer lists the other files.
          }
        }
        if (updated != null && updated != output) {
          task.originalOutputPath ??= output;
          task.outputPath = updated;
          if (!task.isTorrent)
            task.filename = File(updated).uri.pathSegments.last;
          tasksChanged = true;
        }
        if (updatedOriginal != null && updatedOriginal != original) {
          task.mp4SourcePath = updatedOriginal;
          tasksChanged = true;
        }
        if (change.folder &&
            updatedDirectory != null &&
            updatedDirectory != directory) {
          task.downloadDirectory = updatedDirectory;
          tasksChanged = true;
        }
      }
    }
    if (mounted && tasksChanged) setState(() {});
    if (tasksChanged) await persistHistory();
    await _refreshCompletedAvailability();
  }

  void _queueHlsDownload(DownloadTask task) {
    if (_hlsJobs.containsKey(task)) return;
    _hlsJobs[task] = _HlsDownloadJob();
    final resuming = task.hlsManifestReady;
    task.hlsManifestReady = true;
    if (!resuming) task.progress = 0;
    if (!task.hlsPaused) task.progressDetail = '';
    task.hlsPaused = false;
    task._resetDownloadRate();
    task.pendingAction = appText('等待下载视频分片…');
    unawaited(persistHistory());
    _startQueuedHlsDownloads();
  }

  void _startQueuedHlsDownloads() {
    if (!mounted || batchBusy) return;
    final running = _hlsJobs.values.where((job) => job.running != null).length;
    var slots = settings.taskLimit - running;
    for (final entry in _hlsJobs.entries) {
      if (slots <= 0) break;
      final task = entry.key;
      final job = entry.value;
      if (job.running != null || job.transfer.cancelled) continue;
      slots--;
      job.running = Future<void>.microtask(() async {
        try {
          if (!mounted || job.transfer.cancelled || !tasks.contains(task)) {
            return;
          }
          setState(() {
            task.hlsRunning = true;
            task.pendingAction = appText('正在准备视频下载…');
          });
          await _downloadHlsTask(task, job);
        } finally {
          _startQueuedHlsDownloads();
          unawaited(_syncAndroidBackground());
        }
      });
    }
  }

  Future<void> _downloadHlsTask(DownloadTask task, _HlsDownloadJob job) async {
    final webVideo = task.hasDirectVideo || task.kind == '网页视频';
    var retryOnWifi = false;
    try {
      final source = Uri.tryParse(task.hlsVariantUrl ?? task.source);
      final initialPlaylist = task._initialHlsPlaylist;
      task._initialHlsPlaylist = null;
      final path = task.outputPath;
      if (source == null || path == null) {
        throw FormatException(appText('找不到下载的播放列表'));
      }
      final manifest = _taskFile(task, path);
      var packageFolder = task._hlsPackageFolderFor(manifest);
      final id = task.gid;
      if (packageFolder == null &&
          !task.isDash &&
          id != null &&
          await FileSystemEntity.type(
                hlsTransferDirectory(manifest, id).path,
                followLinks: false,
              ) ==
              FileSystemEntityType.notFound) {
        await manifest.parent.create(recursive: true);
        if (job.transfer.cancelled) return;
        packageFolder = reserveHlsPackageFolder(manifest, task.filename);
        task._hlsPackageFolder = packageFolder.uri.pathSegments
            .where((name) => name.isNotEmpty)
            .last;
        try {
          // Store the folder before receiving any bytes so restart can reuse it.
          await persistHistory(requireWrite: true);
        } catch (_) {
          task._hlsPackageFolder = null;
          await discardHlsPackageDraft(packageFolder, deletePublished: false);
          rethrow;
        }
      }
      final inPlace = packageFolder != null;
      final output = await downloadHlsVideo(
        source: source,
        manifest: manifest,
        suggestedName: task.filename,
        canDownload: _wifiAllowsTransfer,
        dash: task.isDash,
        referer: task.videoReferer,
        userAgent: task.videoUserAgent,
        taskId: id,
        packageFolder: packageFolder,
        connections: task.connections ?? settings.connections,
        transfer: job.transfer,
        initialPlaylist: initialPlaylist,
        audioSource: task.hlsAudioUrl == null
            ? null
            : Uri.tryParse(task.hlsAudioUrl!),
        onProgress: (progress) {
          if (!mounted || job.transfer.cancelled || !tasks.contains(task)) {
            return;
          }
          setState(() {
            task.hlsDownloading = progress.completed < progress.total;
            task.pendingAction = task.hlsDownloading
                ? appText('正在下载视频分片')
                : inPlace
                ? appText('正在完成下载…')
                : appText('分片已下载，正在准备保存…');
            task.progress = progress.completed / progress.total;
            task.progressDetail = appText('{0}/{1} 个分片（{2}）', [
              progress.completed,
              progress.total,
              formatTransferBytes(progress.bytes),
            ]);
            task.downloadBytesPerSecond = progress.bytesPerSecond;
            task.downloadedBytes = progress.bytes;
            task.totalDownloadBytes = progress.estimatedTotalBytes;
          });
        },
        onFinalize: () {
          job.merging = true;
          if (!mounted || job.transfer.cancelled || !tasks.contains(task)) {
            return;
          }
          setState(() {
            task.hlsDownloading = false;
            task.progress = 1;
            task.pendingAction = task.isDash
                ? appText('正在合并 MP4…')
                : inPlace
                ? appText('正在完成下载…')
                : appText('正在保存播放清单…');
            if (task.isDash) task.mp4Conversion = (fraction: null);
            task._resetDownloadRate();
          });
        },
        onMp4Progress: (fraction) {
          if (mounted && !job.transfer.cancelled && tasks.contains(task)) {
            setState(() => task.mp4Conversion = (fraction: fraction));
          }
        },
        onCopyProgress: (completed, total) {
          if (!mounted || job.transfer.cancelled || !tasks.contains(task)) {
            return;
          }
          setState(() {
            task.pendingAction = appText('正在保存分片 {0}/{1}…', [completed, total]);
          });
        },
      );
      final size = job.transfer.publishedPackageBytes ?? await output.length();
      task.outputPath = output.path;
      task._hlsPackageFolder = null;
      task.filename = output.uri.pathSegments.last;
      task.processesHls = false;
      task.progress = 1;
      task.progressDetail = formatTransferBytes(size);
      task.completedAt = DateTime.now().millisecondsSinceEpoch;
    } catch (error) {
      if (job.transfer.cancelled) return;
      retryOnWifi =
          !job.merging && settings.wifiOnly && !await _wifiAllowsTransfer();
      if (job.transfer.cancelled) return;
      if (error is FileSystemException) {
        debugPrint(
          'HLS storage failure (${job.merging ? 'finalizing' : 'downloading'}): '
          '${error.message} (${error.osError?.errorCode ?? 'unknown'})',
        );
      }
      final reason = switch (error) {
        FormatException(:final message) => message,
        PlatformException(:final message?) => message,
        TimeoutException() => appText('视频分片下载超时，可重试'),
        SocketException() || HttpException() => appText('视频连接中断，可重试'),
        FileSystemException(:final osError)
            when Platform.isAndroid && osError?.errorCode == 28 =>
          appText('存储空间不足，腾出空间后可重试'),
        FileSystemException() when job.merging && !task.isDash => appText(
          '无法保存播放清单或分片，请检查下载目录权限后重试',
        ),
        FileSystemException() => appText('无法写入视频分片，请检查下载目录和存储空间'),
        _ => appText('无法处理视频分片'),
      };
      task.progressDetail = retryOnWifi ? appText('等待 Wi-Fi 继续处理视频') : reason;
      if (!retryOnWifi && webVideo) {
        task.state = 'error';
        task.errorMessage = reason;
        task.completedAt = null;
      } else if (mounted && !retryOnWifi) {
        _mobileMessage(appText('视频分片处理失败，已保留原播放清单'));
      }
    } finally {
      task.hlsRunning = false;
      task.hlsDownloading = false;
      task.mp4Conversion = null;
      task._resetDownloadRate();
      if (!job.transfer.cancelled) {
        _hlsJobs.remove(task);
        task.processesHls = retryOnWifi;
        task.pendingAction = null;
        if (mounted) {
          setState(() {});
          unawaited(persistHistory());
          if (!retryOnWifi && task.state == 'complete') {
            if (task.needsPublicSave) {
              unawaited(_savePublicDownload(task));
            } else {
              unawaited(_notifyCompletion(task));
            }
          }
        }
      }
    }
  }

  Future<CastSession?> _castVideo(
    String source,
    String name,
    List<VideoPlaylistItem>? documents, {
    DownloadTask? task,
    String? positionSource,
  }) async {
    final file = File(source);
    if (file.isAbsolute) {
      final exists = await file.exists().onError<FileSystemException>(
        (_, _) => false,
      );
      if (!mounted) return null;
      if (!exists) {
        _mobileMessage(appText('找不到下载的视频'));
        return null;
      }
    }
    if (!mounted) return null;
    CastSession? started;
    final result = await showAndroidCast(
      context,
      media: source,
      title: name,
      position: Duration(
        milliseconds:
            task?.playbackPositionMs ??
            _resumeVideoPosition(positionSource ?? source),
      ),
      playlistSession: _newVideoPlaylist(documents: documents),
      onStarted: () async {
        started = CastManager.instance.session;
      },
    );
    if (result != null) {
      await _saveLocalVideoPosition(
        result.media == source ? positionSource ?? source : result.media,
        result.position.inMilliseconds,
        result.media == source ? task : null,
      );
    }
    return started;
  }

  Future<void> showTaskDiagnostics(DownloadTask task) async {
    try {
      final data = await engine.status(task.gid!);
      final report = const JsonEncoder.withIndent('  ').convert({
        'capturedAt': DateTime.now().toIso8601String(),
        'status': data['status'],
        'sourceUrl': data['sourceUrl'],
        'expectedSha256': data['expectedSha256'],
        'integrityStatus': data['integrityStatus'],
        'addressSpeedStats': data['addressStats'],
        'speedUnits':
            'bytes/second; average_connection_bps = bytes / summed request durations (includes response wait); peak = observed per-request sample, not aggregate bandwidth',
        'speedBytesPerSecond': data['downloadSpeed'],
        'connections': data['configuredConnections'],
        'active': data['activeConnections'],
        'retries': data['retryCount'],
        'rangeSupported': data['rangeSupported'],
        'liveRequests': data['connectionDiagnostics'],
        'recentRequests': data['recentRequests'],
      });
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        useRootNavigator: false,
        builder: (dialogContext) => AlertDialog(
          title: Text(appText('HTTP 下载诊断（当前快照）')),
          content: SizedBox(
            width: 760,
            height: 460,
            child: SingleChildScrollView(child: SelectableText(report)),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: report));
                if (dialogContext.mounted) {
                  ScaffoldMessenger.of(
                    dialogContext,
                  ).showSnackBar(SnackBar(content: Text(appText('诊断信息已复制'))));
                }
              },
              child: Text(appText('复制诊断信息')),
            ),
            TextButton(
              onPressed: () async {
                try {
                  final directory = Directory(
                    task.downloadDirectory ?? settings.directory,
                  );
                  await directory.create(recursive: true);
                  final file = File(
                    '${directory.path}${Platform.pathSeparator}http-diagnostics-${task.gid}-${DateTime.now().millisecondsSinceEpoch}.json',
                  );
                  await file.writeAsString(report, flush: true);
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(dialogContext).showSnackBar(
                      SnackBar(content: Text(appText('已导出：{0}', [file.path]))),
                    );
                  }
                } catch (error) {
                  if (dialogContext.mounted) {
                    ScaffoldMessenger.of(dialogContext).showSnackBar(
                      SnackBar(content: Text(appText('导出失败：{0}', [error]))),
                    );
                  }
                }
              },
              child: Text(appText('导出地址测速记录')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('关闭')),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('读取诊断失败：{0}', [error]))));
      }
    }
  }

  void _onLocalProfileReset() {
    final notice = browserProfileResets.value;
    final file = settingsStore.file;
    if (!mounted ||
        notice == null ||
        file == null ||
        !sameProfileDirectory(notice.directory, file.parent.path)) {
      return;
    }
    final updated = DownloadSettings.defaults();
    setState(() {
      settings = updated;
      settingsError = null;
    });
    _startQueuedHlsDownloads();
    unawaited(
      engine.resetConfiguredLimits().catchError((Object _) {
        if (mounted)
          setState(() => settingsError = appText('设置已恢复默认，下载引擎限制将在下次启动时重置'));
      }),
    );
  }

  Future<void> reloadSyncedSettings() async {
    if (!mounted) return;
    try {
      final updated = settingsStore.load();
      final before = settings;
      if (updated.directory == before.directory &&
          updated.connections == before.connections &&
          updated.taskLimit == before.taskLimit &&
          updated.httpLimitKiB == before.httpLimitKiB &&
          updated.wifiOnly == before.wifiOnly &&
          updated.saveToPublicDownloads == before.saveToPublicDownloads &&
          updated.folder.relative == before.folder.relative &&
          updated.folder.treeUri == before.folder.treeUri &&
          updated.folder.label == before.folder.label &&
          updated.notifyOnCompletion == before.notifyOnCompletion) {
        return;
      }
      setState(() {
        settings = updated;
        settingsError = null;
      });
      if (before.taskLimit != updated.taskLimit) _startQueuedHlsDownloads();
      if (before.httpLimitKiB != updated.httpLimitKiB) {
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if (before.taskLimit != updated.taskLimit) {
        await engine.setDownloadTaskLimit(updated.taskLimit);
      }
    } catch (_) {
      if (mounted) {
        setState(() => settingsError = appText('无法应用同步的下载设置，请重新保存设置'));
      }
    }
  }

  Future<void> changeTaskConnections(DownloadTask task, int count) async {
    setState(() => task.pendingAction = appText('正在调整连接...'));
    try {
      await engine.changeConnections(task.gid!, count);
      if (!mounted) return;
      setState(() {
        task.connections = count;
        task._resetDownloadRate();
        task.pendingAction = null;
      });
      persistHistory();
      await refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => task.pendingAction = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(appText('调整失败：{0}', [error]))));
    }
  }

  Future<void> confirmRemoveTask(
    DownloadTask task, {
    required bool withFiles,
  }) => confirmRemoveTasks([task], withFiles: withFiles);

  Future<void> confirmRemoveTasks(
    List<DownloadTask> targets, {
    required bool withFiles,
    bool batch = false,
  }) async {
    if (batchBusy) return;
    var deleteFiles = withFiles;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => AlertDialog(
          title: Row(
            children: [
              Expanded(
                child: Text(
                  targets.length == 1
                      ? appText('确定要删除吗？')
                      : appText('删除这 {0} 个任务？', [targets.length]),
                ),
              ),
              IconButton(
                tooltip: appText('关闭'),
                onPressed: () => Navigator.pop(dialogContext, false),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          content: CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(appText('同时删除本地文件')),
            value: deleteFiles,
            onChanged: (value) =>
                updateDialog(() => deleteFiles = value ?? false),
          ),
          actions: [
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(appText('删除')),
            ),
            OutlinedButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(appText('取消')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted || batchBusy) return;
    if (batch) {
      await _removeTaskBatch(targets, deleteFiles);
    } else {
      await removeTask(targets.single, deleteFiles);
    }
  }

  bool _canRemoveTask(DownloadTask task) =>
      task.pendingAction == null || _hlsJobs[task]?.transfer.cancelled == false;

  Future<void> _removeTaskBatch(
    List<DownloadTask> targets,
    bool deleteFiles,
  ) async {
    const parallelism = 4;
    final files = <DownloadTask>[];
    final videoPackages = <DownloadTask>[];
    for (final task in targets.toSet()) {
      final path = task.mp4SourcePath ?? task.outputPath;
      final usesVideoPackage =
          _hlsJobs.containsKey(task) ||
          task.hlsManifestReady ||
          (deleteFiles && path?.toLowerCase().endsWith('.m3u8') == true);
      (usesVideoPackage ? videoPackages : files).add(task);
    }

    Future<void> removeGroups(
      List<DownloadTask> selected, {
      required bool concurrent,
    }) async {
      for (
        var start = 0;
        mounted && start < selected.length;
        start += parallelism
      ) {
        final group = selected.getRange(
          start,
          min(start + parallelism, selected.length),
        );
        final fileDeletions = <Uri, Future<void>>{};
        Future<void> remove(DownloadTask task) => removeTask(
          task,
          deleteFiles,
          updateAfter: false,
          fileDeletions: fileDeletions,
        );
        if (concurrent) {
          await Future.wait(group.map(remove));
        } else {
          for (final task in group) {
            if (!mounted) break;
            await remove(task);
          }
        }
        await persistHistory();
      }
    }

    setState(() => batchBusy = true);
    try {
      await removeGroups(files, concurrent: true);
      // Package records can refer to a shared playlist or companion directory.
      await removeGroups(videoPackages, concurrent: false);
    } finally {
      if (mounted) {
        setState(() => batchBusy = false);
        _startQueuedHlsDownloads();
        unawaited(_syncAndroidBackground());
        await refresh();
      }
    }
  }

  Future<void> removeTask(
    DownloadTask task,
    bool deleteFiles, {
    bool updateAfter = true,
    Map<Uri, Future<void>>? fileDeletions,
  }) async {
    if (!tasks.contains(task) || !_canRemoveTask(task)) return;
    setState(() => task.pendingAction = appText('正在删除...'));
    try {
      if (_hlsJobs[task] case final job?) {
        job.transfer.cancel();
        await job.running;
        _hlsJobs.remove(task);
        await job.transfer.closePreview();
      }
      final paths = <String>{};
      if (deleteFiles) {
        if (task.outputPath?.isNotEmpty == true) paths.add(task.outputPath!);
        if (task.mp4SourcePath case final original?) paths.add(original);
        if (task.relocatedTorrentFiles case final files?) {
          paths.addAll(files);
        } else if (task.gid != null && !task.hasDirectVideo) {
          try {
            final status = await engine.status(task.gid!);
            final original = task.originalOutputPath;
            for (final file in (status['files'] as List? ?? [])) {
              final path = (file as Map)['path'] as String?;
              if (path == null || path.isEmpty) continue;
              if (original != null &&
                  _taskFile(task, path).absolute.uri.normalizePath() ==
                      _taskFile(task, original).absolute.uri.normalizePath()) {
                continue;
              }
              paths.add(path);
            }
          } on DownloadTaskNotFound {
            // The engine already discarded this task; use recorded file paths.
          } catch (_) {
            if (paths.isEmpty) rethrow;
          }
        }
      }
      final gid = task.gid;
      final deletePartial =
          deleteFiles &&
          gid?.startsWith('http-') == true &&
          task.state != 'complete';
      if (gid != null &&
          task.hasEngineTask &&
          (deletePartial ||
              !['complete', 'error', 'removed'].contains(task.state))) {
        try {
          await engine.remove(gid, deletePartial: deletePartial);
        } on DownloadTaskNotFound {
          // Removing an already absent task is successful.
        }
        task.state = 'removed';
      }
      if (deleteFiles) {
        final package = await _offlineVideo(task);
        for (final path in paths) {
          final resolved = _taskFile(task, path);
          if (resolved.path == package?.manifest.path) continue;
          for (final file in [resolved, File('${resolved.path}.aria2')]) {
            final removal = fileDeletions?.putIfAbsent(
              file.absolute.uri.normalizePath(),
              () => _deleteTaskFile(file),
            );
            await (removal ?? _deleteTaskFile(file));
          }
        }
        await package?.delete();
      }
      if (task.saveToPublicDownloads == true && task.gid != null) {
        await androidDownloads.invokeMethod<void>('forgetPublicDownloads', {
          'task': task.gid,
          'delete': deleteFiles,
        });
      }
      if (task.outputPath case final String path
          when task.hlsManifestReady && task.gid != null) {
        final manifest = _taskFile(task, path);
        if (task._hlsPackageFolderFor(manifest) case final folder?) {
          await discardHlsPackageDraft(folder, deletePublished: deleteFiles);
        }
        await clearHlsTransfer(hlsTransferDirectory(manifest, task.gid!));
      }
      void forgetTask() {
        tasks.remove(task);
        batchSelection.remove(task);
        _quickTransferDownloads.remove(task);
      }
      if (mounted) {
        setState(forgetTask);
      } else {
        forgetTask();
      }
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(appText('删除失败，任务已保留：{0}', [error]))),
        );
      }
    } finally {
      if (updateAfter) {
        await persistHistory();
        _startQueuedHlsDownloads();
        unawaited(_syncAndroidBackground());
      }
    }
  }

  Future<void> _deleteTaskFile(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // The file may not have been created or may already be gone.
    }
  }

  Future<void> loadAppVersion() async {
    final version = await loadBundledAppVersion();
    if (mounted) setState(() => appVersion = version ?? appText('未知'));
  }

  Future<void> restoreHistoryAndPending() async {
    try {
      for (final record in history.load()) {
        final task = DownloadTask.fromRecord(record);
        _restoreCloudFolder(task);
        tasks.add(task);
      }
      historyLoaded = true;
      try {
        history.migrateDownloadLinks({
          for (final task in tasks) task.recordId: task.source,
          for (final task in tasks)
            if (task._newDownloadInput case final input?)
              input.id: input.address,
        });
      } on Exception {
        // The link history is stored separately from the task list.
      }
      if (mounted) setState(() {});
      unawaited(_refreshCompletedAvailability());
    } catch (_) {
      historyError = '任务历史读取失败，请检查本地数据文件';
      if (mounted) setState(() {});
    }
    _pendingRestored = await restorePending();
    if (_pendingRestored) await _restoreCompletedTorrentFiles();
    restoring = false;
    if (historyLoaded) persistHistory();
    await refresh();
  }

  Future<void> _restoreCompletedTorrentFiles() async {
    var changed = false;
    for (final task in tasks.toList()) {
      final id = task.gid;
      if (id == null ||
          !id.startsWith('bt-') ||
          task.state != 'complete' ||
          task._torrentFileEntries != null) {
        continue;
      }
      try {
        final status = await engine.status(id);
        if (!mounted) return;
        if (!tasks.contains(task) ||
            task.gid != id ||
            task._torrentFileEntries != null)
          continue;
        final files = _TorrentFile.readList(status['files']);
        if (files.isEmpty) continue;
        final relocated = task.relocatedTorrentFiles;
        if (relocated != null && relocated.length != files.length) continue;
        task.downloadDirectory ??= status['dir'] as String?;
        task._torrentFileEntries = relocated == null
            ? files
            : [
                for (final (index, file) in files.indexed)
                  _TorrentFile(
                    file.index,
                    relocated[index],
                    file.length,
                    file.completed,
                  ),
              ];
        changed = true;
      } on Exception {
        // An older entry can remain usable through its saved output path.
      }
    }
    if (mounted && changed) setState(() {});
  }

  void _restoreCloudFolder(DownloadTask task) {
    if (task._cloudLocation != null ||
        !CloudPlatform.values.any(
          (platform) =>
              platform.hasDirectSharePreview && task.kind == platform.label,
        )) {
      return;
    }
    final directory = task.downloadDirectory;
    if (directory == null || !isValidDownloadDirectory(directory)) return;
    // Older cloud tasks saved the final subdirectory as the engine's directory.
    final base = task.saveToPublicDownloads == true
        ? settings.directory
        : _workingDownloadDirectory;
    final baseUri = Directory(base).absolute.uri.normalizePath();
    final directoryUri = Directory(directory).absolute.uri.normalizePath();
    if (!directoryUri.toString().startsWith(baseUri.toString())) return;
    task._cloudLocation = (
      baseDirectory: base,
      folders: List<String>.unmodifiable(
        directoryUri.pathSegments
            .skip(baseUri.pathSegments.length - 1)
            .where((part) => part.isNotEmpty),
      ),
    );
  }

  Future<void> persistHistory({bool requireWrite = false}) async {
    _scheduleDownloadRefresh();
    if (!historyLoaded) {
      if (requireWrite) throw StateError('Download history unavailable');
      return;
    }
    _rememberCompletedDownloadLinks();
    try {
      await history.save(tasks.map((task) => task.toRecord()).toList());
      if (mounted && historyError == '任务历史保存失败，请检查本地数据目录') {
        setState(() => historyError = null);
      }
    } catch (_) {
      historyError = '任务历史保存失败，请检查本地数据目录';
      if (mounted) setState(() {});
      if (requireWrite) rethrow;
    }
  }

  bool _isSuccessfulDownload(DownloadTask task) =>
      task.queueState == 'complete' &&
      !task.publicSaveFailed &&
      task.outputPath != null;

  DownloadLinkEntry _downloadLinkEntry(DownloadTask task, String address) => (
    address: address,
    name: task.filename ?? '',
    completedAt: task.completedAt ?? task.createdAt ?? 0,
  );

  ValueChanged<String>? _rememberPreview(_NewDownloadInput? input) {
    if (input == null) return null;
    final links = history.downloadLinks;
    return (name) {
      try {
        links.remember([
          MapEntry(input.id, (
            address: input.address,
            name: name,
            completedAt: DateTime.now().millisecondsSinceEpoch,
          )),
        ]);
      } on Exception {
        if (mounted) _mobileMessage(appText('无法保存历史下载，请重试'));
      }
    };
  }

  void _rememberCompletedDownloadLinks() {
    final completed = [
      for (final task in tasks)
        if (task._newDownloadInput case final input?
            when _isSuccessfulDownload(task))
          MapEntry(input.id, _downloadLinkEntry(task, input.address)),
    ];
    if (completed.isEmpty) return;
    try {
      history.downloadLinks.remember(completed);
    } on Exception {
      // Keep the original input attached to the task so saving can be retried.
      return;
    }
    final recorded = completed.map((item) => item.key).toSet();
    for (final task in tasks) {
      if (recorded.contains(task._newDownloadInput?.id)) {
        task._newDownloadInput = null;
      }
    }
  }

  Future<bool> restorePending() async {
    try {
      await engine.setDownloadTaskLimit(settings.taskLimit);
      await engine.ensureReady();
      if (settings.httpLimitKiB > 0) {
        await engine.setHttpDownloadLimit(settings.httpLimitKiB);
      }
      final knownIds = tasks.map((task) => task.gid).toSet();
      final pending = await engine.pending();
      if (!mounted) return true;
      for (final item in pending) {
        final gid = item['gid'] as String?;
        if (gid == null) continue;
        final existing = tasks.where((task) => task.gid == gid).firstOrNull;
        if (existing != null) {
          if (restoring && existing.pendingAction == null) {
            existing.state = '${item['status']}';
            existing.downloadDirectory ??= item['dir'] as String?;
          }
          continue;
        }
        // A task removed or replaced while the query was running stays gone.
        if (knownIds.contains(gid)) continue;
        final files = item['files'] as List?;
        final first = files?.isNotEmpty == true ? files!.first as Map : null;
        final uris = first?['uris'] as List?;
        final source =
            item['source'] is String && (item['source'] as String).isNotEmpty
            ? item['source'] as String
            : uris?.isNotEmpty == true
            ? '${(uris!.first as Map)['uri']}'
            : '${first?['path'] ?? gid}';
        final kind = item['bittorrent'] != null
            ? '磁力 / BT'
            : switch (item['provider']) {
                'quark' => CloudPlatform.quark.label,
                'uc' => CloudPlatform.uc.label,
                'lanzou' => CloudPlatform.lanzou.label,
                'baidu' => '百度网盘',
                'douyin' => '抖音视频',
                'bilibili' => 'B 站视频',
                _ => 'HTTP 文件',
              };
        final task = DownloadTask(source, kind)
          ..recordId = 'engine:$gid'
          ..createdAt = null
          ..gid = gid
          ..state = '${item['status']}'
          ..downloadDirectory = item['dir'] as String?
          ..outputPath = first?['path'] as String?;
        _restoreCloudFolder(task);
        tasks.add(task);
      }
      setState(() {});
      return true;
    } catch (_) {
      _pendingRetryAt = DateTime.now().add(const Duration(seconds: 6));
      return false;
    }
  }

  Future<void> refresh() async {
    if (!mounted || polling || restoring) return;
    poller?.cancel();
    poller = null;
    polling = true;
    var historyChanged = false;
    var displayChanged = false;
    try {
      historyChanged |= await _applyWifiPolicy(await _wifiAllowsTransfer());
      if (!_pendingRestored &&
          !(_pendingRetryAt?.isAfter(DateTime.now()) ?? false)) {
        _retryPendingOnce = false;
        _pendingRestored = await restorePending();
        if (!mounted) return;
        if (_pendingRestored) await persistHistory();
      }
      Future<void> refreshTask(DownloadTask task) async {
        if (task.pendingAction != null ||
            task.gid == null ||
            task.state == 'complete' ||
            task.state == 'error') {
          return;
        }
        if (!task.hasEngineTask) {
          task.state = 'error';
          task.errorMessage = task.kind == '种子文件'
              ? appText('旧版种子任务请重新选择 .torrent 文件')
              : appText('旧版任务请点击重试，使用 Rust 引擎重新下载');
          historyChanged = true;
          displayChanged = true;
          return;
        }
        final before = (
          task.gid,
          task.state,
          task.filename,
          task.outputPath,
          task.downloadDirectory,
          task.errorMessage,
        );
        final displayBefore = (
          task.progress,
          task.progressDetail,
          task.checkingLocalFiles,
          task.verifyingSource,
          task.canSkipSourceVerification,
          task.downloadBytesPerSecond,
          task.downloadedBytes,
          task.totalDownloadBytes,
          task.connections,
        );
        try {
          final originalId = task.gid!;
          var data = await engine.status(originalId);
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != originalId) {
            return;
          }
          final directory = data['dir'];
          final followed = data['followedBy'] as List?;
          if (followed != null && followed.isNotEmpty) {
            final nextId = followed.first as String;
            data = await engine.status(nextId);
            if (!mounted ||
                !tasks.contains(task) ||
                task.pendingAction != null ||
                task.gid != originalId) {
              return;
            }
            task.gid = nextId;
            task._resetDownloadRate();
          }
          if (directory is String && directory.isNotEmpty) {
            task.downloadDirectory = directory;
          }
          final files = data['files'] as List?;
          final bt = data['bittorrent'] as Map?;
          if (task.isTorrent) {
            final entries = _TorrentFile.readList(files);
            if (entries.isNotEmpty) {
              final previous =
                  task._torrentFileEntries ?? const <_TorrentFile>[];
              final sameFiles = listEquals(
                previous.map((file) => file.identity).toList(),
                entries.map((file) => file.identity).toList(),
              );
              if (!sameFiles) task._torrentFileRates.clear();
              historyChanged |= !sameFiles;
              displayChanged |=
                  !sameFiles ||
                  !listEquals(
                    previous.map((file) => file.completed).toList(),
                    entries.map((file) => file.completed).toList(),
                  );
              task._torrentFileEntries = entries;
            }
          }
          final info = bt?['info'] as Map?;
          if (info?['name'] is String) task.filename = info!['name'] as String;
          if (files != null && files.isNotEmpty) {
            final path = '${files.first['path']}';
            if (path.isNotEmpty) {
              task.outputPath = path;
              task.filename ??= path.replaceAll('\\', '/').split('/').last;
            }
          }
          final total = int.tryParse('${data['totalLength']}') ?? 0;
          final done = int.tryParse('${data['completedLength']}') ?? 0;
          task.verifyingSource = data['verifyingSource'] == true;
          task.canSkipSourceVerification = data['canSkipSourceVerification'] == true;
          if (data['sourceUrl'] case final String source
              when task.kind == CloudPlatform.quark.label &&
                  source != task.source) {
            task.source = source;
            historyChanged = true;
          }
          task.checkingLocalFiles = data['checkingLocalFiles'] == true;
          task.downloadedBytes = max(0, done);
          task.totalDownloadBytes = total > 0 ? total : null;
          if (task.checkingLocalFiles) {
            final checked = int.tryParse('${data['checkedLength']}') ?? 0;
            task.progressDetail = total > 0 && data['status'] == 'active'
                ? appText('校验进度 {0}%', [
                    DownloadTask._formatPercent(checked / total),
                  ])
                : '';
          } else {
            task.progress = total > 0
                ? (done / total).clamp(0.0, 1.0).toDouble()
                : 0;
            task.progressDetail = total > 0
                ? '${formatTransferBytes(done)} / ${formatTransferBytes(total)} · ${DownloadTask._formatPercent(task.progress)}%'
                : done > 0
                ? appText('已下载 {0}', [formatTransferBytes(done)])
                : '';
          }
          if (bt != null &&
              !task.checkingLocalFiles &&
              total > 0 &&
              data['status'] == 'active') {
            final connected = int.tryParse('${data['peersConnected']}') ?? 0;
            final seen = int.tryParse('${data['peersSeen']}') ?? 0;
            task.progressDetail = appText('已下载 {0} · 已连接 {1} / 已发现 {2} 节点', [
              task.progressDetail,
              connected,
              seen,
            ]);
            if (data['receivedBytes'] case final int received) {
              task.progressDetail += appText(' · 本轮接收 {0}', [
                formatTransferBytes(received),
              ]);
            }
            if (data['peersReceiving'] case final int receiving) {
              task.progressDetail += appText(' · 近 10 秒供数 {0} 个节点', [
                receiving,
              ]);
            }
            if (data['pieceCoverage'] case {
              'covered': final int covered,
              'missing': final int missing,
            } when missing > 0) {
              task.progressDetail += appText(' · 已连接节点覆盖剩余分片 {0}/{1}', [
                covered,
                missing,
              ]);
            }
            if (data['lastReceivedSeconds'] case final int seconds
                when seconds >= 10) {
              task.progressDetail += appText(' · {0}s 未收到数据', [seconds]);
            }
          }
          task.state = '${data['status']}';
          if (task.state == 'complete') {
            task.completedAt ??= DateTime.now().millisecondsSinceEpoch;
            batchSelection.remove(task);
            if (!task.processesHls || !_isHlsTask(task)) {
              task.processesHls = false;
              if (!task.needsPublicSave) {
                unawaited(
                  _notifyCompletion(
                    task,
                    files: files
                        ?.whereType<Map>()
                        .map((file) => file['path'])
                        .whereType<String>(),
                  ),
                );
              }
            }
          }
          task.errorMessage = task.state == 'error'
              ? '${data['errorMessage'] ?? ''}'
              : null;
          if (data['configuredConnections'] is int) {
            task.connections = data['configuredConnections'] as int;
          }
          if (task.verifyingSource) {
            final checked = int.tryParse('${data['verifiedSourceBytes']}');
            task.progressDetail = done > 0 && checked != null
                ? appText('校验进度 {0}%', [
                    DownloadTask._formatPercent((checked / done).clamp(0.0, 1.0)),
                  ])
                : '';
          } else if (data['activeConnections'] != null) {
            final active = data['activeConnections'];
            final configured = data['configuredConnections'];
            final retries = data['retryCount'];
            final mode = data['rangeSupported'] == true
                ? appText('分段')
                : appText('单连接');
            task.progressDetail += appText(' · {0} · 连接 {1}/{2} · 重试 {3}', [
              mode,
              active,
              configured,
              retries,
            ]);
          }
          final integrity = data['integrityStatus'] as String? ?? '';
          if (integrity.isNotEmpty) task.progressDetail += ' · $integrity';
          if (task.state == 'active' &&
              !task.checkingLocalFiles &&
              !task.verifyingSource) {
            final instantRate = int.tryParse('${data['downloadSpeed']}') ?? 0;
            final received = data['receivedBytes'];
            final elapsed = _downloadClock.elapsed;
            task.downloadBytesPerSecond = task._downloadRate.sample(
              received is int ? received : done,
              elapsed,
              initialRate: instantRate,
            );
            if (task._torrentFileEntries case final entries?
                when entries.length > 1) {
              // BT reports received bytes for the torrent and verified bytes per file.
              for (final file in entries) {
                if (file.isComplete) {
                  task._torrentFileRates.remove(file.index);
                  continue;
                }
                final rate = task._torrentFileRates.putIfAbsent(
                  file.index,
                  DownloadRate.new,
                );
                final previous = rate.bytesPerSecond;
                displayChanged |=
                    rate.sample(file.completed, elapsed) != previous;
              }
            }
            if (task.gid!.startsWith('http-')) {
              task.speedSamples.add(instantRate);
              if (task.speedSamples.length > 30) task.speedSamples.removeAt(0);
              final average =
                  task.speedSamples.reduce((a, b) => a + b) ~/
                  task.speedSamples.length;
              task.progressDetail += appText(' · 近{0}次均速 {1}/s', [
                task.speedSamples.length,
                formatTransferBytes(average),
              ]);
            }
          } else {
            task._resetDownloadRate();
          }
        } on DownloadTaskNotFound {
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != before.$1) {
            return;
          }
          task.state = '连接中断';
        } catch (_) {
          if (!mounted ||
              !tasks.contains(task) ||
              task.pendingAction != null ||
              task.gid != before.$1) {
            return;
          }
          task.state = '连接中断';
        }
        if (task.state == '连接中断' || task.state == 'error') {
          task._resetDownloadRate();
        }
        displayChanged |=
            displayBefore !=
            (
              task.progress,
              task.progressDetail,
              task.checkingLocalFiles,
              task.verifyingSource,
              task.canSkipSourceVerification,
              task.downloadBytesPerSecond,
              task.downloadedBytes,
              task.totalDownloadBytes,
              task.connections,
            );
        if (before !=
            (
              task.gid,
              task.state,
              task.filename,
              task.outputPath,
              task.downloadDirectory,
              task.errorMessage,
            )) {
          historyChanged = true;
        }
      }

      final pending = List<DownloadTask>.of(tasks).iterator;
      Future<void> refreshNext() async {
        while (mounted && pending.moveNext()) {
          await refreshTask(pending.current);
        }
      }

      await Future.wait(List.generate(4, (_) => refreshNext()));
      if (!mounted) return;
      final allowTransfers = await _wifiAllowsTransfer();
      historyChanged |= await _applyWifiPolicy(allowTransfers);
      if (allowTransfers) {
        for (final task in tasks.where(
          (task) =>
              task.state == 'complete' &&
              task.processesHls &&
              !task.hlsPaused &&
              task.pendingAction == null,
        )) {
          _queueHlsDownload(task);
          displayChanged = true;
        }
      }
      for (final task in tasks.where(
        (task) =>
            task.state == 'complete' &&
            task.needsPublicSave &&
            !task.processesHls &&
            task.pendingAction == null,
      )) {
        unawaited(_savePublicDownload(task));
      }
      if (historyChanged) persistHistory();
      if (mounted && (historyChanged || displayChanged)) setState(() {});
    } finally {
      polling = false;
      unawaited(_syncAndroidBackground());
      if (_refreshAfterNetworkChange) {
        _refreshAfterNetworkChange = false;
        unawaited(refresh());
      } else {
        _scheduleDownloadRefresh();
      }
    }
  }

  @override
  void dispose() {
    _page = _DownloadPage.tasks;
    _subpage?.remove();
    browserProfileResets.removeListener(_onLocalProfileReset);
    _historyLifecycle.dispose();
    poller?.cancel();
    for (final job in _hlsJobs.values) {
      job.transfer.cancel();
      unawaited(job.transfer.closePreview());
    }
    taskSearchController.dispose();
    videoPlaylistChannel.setMethodCallHandler(null);
    _videoPlaylists.clear();
    if (Platform.isAndroid && _androidBackgroundActive) {
      unawaited(
        androidDownloads
            .invokeMethod<void>('setBackgroundDownload', {'active': false})
            .catchError((Object _) {}),
      );
    }
    engine.dispose();
    super.dispose();
  }

  Future<void> submit(
    DownloadTask task, {
    ({QuarkShareSession? session, QuarkShareEntry file, List<String> folders})?
    quark,
  }) async {
    task.downloadDirectory ??= _workingDownloadDirectory;
    task.connections ??= settings.connections;
    final source = browserWebAddress(task.source);
    final webVideo = task.kind == '网页视频';
    final httpFile = task.kind == 'HTTP 文件';
    final directVideo =
        source != null &&
        quark == null &&
        task.torrentBytes == null &&
        task.expectedSha256 == null &&
        (httpFile || webVideo || task.isDash) &&
        (task.isDash ||
            isDashVideo(source, filename: task.filename) ||
            (webVideo && task.isHlsDownload) ||
            isHlsVideo(source, filename: task.filename));
    final dash =
        directVideo &&
        (task.isDash || isDashVideo(source, filename: task.filename));
    task.processesHls = directVideo;
    final cloudShare = CloudShare.parse(task.source);
    if (quark == null && (cloudShare != null || task.kind == '夸克网盘')) {
      task.state =
          '${cloudShare?.platform.label ?? task.kind}${DownloadTask._unsupportedShareSuffix}';
    } else {
      try {
        if (!await _wifiAllowsTransfer())
          throw StateError(appText('请连接 Wi-Fi 后重试'));
        if (!isValidDownloadDirectory(task.downloadDirectory!)) {
          throw StateError(appText('下载目录必须是绝对路径'));
        }
        final destination = Directory(task.downloadDirectory!);
        if (!destination.existsSync()) {
          await destination.create(recursive: true);
        }
        if (task.saveToPublicDownloads == null) {
          final directly = _writesDirectlyToPublic(task.downloadDirectory);
          if (directly && task.isTorrent) {
            // Torrent storage can reuse existing filenames while checking pieces.
            final name = task.filename?.replaceFirst(
              RegExp(r'\.torrent$', caseSensitive: false),
              '',
            );
            final prefix = name != null && isDownloadFolderName(name)
                ? String.fromCharCodes(name.runes.take(40))
                : appText('种子下载');
            task.downloadDirectory = (await destination.createTemp(
              '$prefix-',
            )).path;
          }
          task.saveToPublicDownloads = _usePublicDownloads && !directly;
          if (task.saveToPublicDownloads == true)
            task.externalFolder = settings.folder;
        }
        final folders = quark?.folders;
        if (folders != null && folders.isNotEmpty) {
          task.downloadDirectory = (await createDownloadSubdirectory(
            destination,
            folders,
          )).path;
        }
        if (directVideo) {
          if (!mounted || !tasks.contains(task)) return;
          final random = Random.secure();
          final suffix = List.generate(
            12,
            (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
          ).join();
          setState(() {
            task.gid = '${dash ? 'dash' : 'hls'}-$suffix';
            task.filename ??= source.pathSegments.lastOrNull ?? '网页视频';
            task.videoReferer ??= '${source.origin}/';
            // The HLS downloader uses this path to locate its cache and output.
            // It reads the source directly and never writes this placeholder.
            task.outputPath = '.${task.gid}.${dash ? 'mpd' : 'm3u8'}';
            task.state = 'complete';
            task.errorMessage = null;
            _queueHlsDownload(task);
          });
          unawaited(_syncAndroidBackground());
          unawaited(_requestDownloadNotifications());
          return;
        }
        await engine.ensureReady();
        if (quark != null) {
          final provider = cloudShare?.platform;
          task.gid = provider?.hasNativeSharePreview == true
              ? await engine.addCloudShareFile(
                  task.source,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  passcode: quark.session!.token,
                  file: quark.file,
                )
              : await engine.addQuarkFile(
                  task.source,
                  directory: task.downloadDirectory!,
                  connections: task.connections!,
                  session: quark.session,
                  file: quark.file,
                );
        } else if (task.kind == '抖音视频') {
          task.gid = await engine.addDouyinVideo(
            task.source,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? '抖音视频',
          );
        } else if (task.kind == 'B 站视频') {
          task.gid = await engine.addBilibiliVideo(
            task.source,
            directory: task.downloadDirectory!,
            connections: task.connections!,
            title: task.filename ?? 'B 站视频',
            audio: task.bilibiliAudio,
            audioBackups: task.bilibiliAudioBackups,
          );
        } else if (Uri.tryParse(task.source)?.scheme == 'magnet') {
          final selection =
              task.magnetSelection ?? await selectMagnetFiles(task.source);
          if (selection == null) return;
          task.gid = await engine.addSelectedMagnet(
            task.source,
            directory: task.downloadDirectory!,
            torrent: selection.torrent,
            fileIndices: selection.indices,
          );
          task.magnetSelection = null;
        } else {
          task.gid = task.torrentBytes == null
              ? await engine.add(
                  resolveGitHubDownload(task.source),
                  directory: task.downloadDirectory,
                  connections: task.connections!,
                  sha256: task.expectedSha256,
                  filename: task.filename,
                  referer: task.videoReferer,
                  userAgent: task.videoUserAgent,
                )
              : await engine.addTorrent(
                  task.torrentBytes!,
                  directory: task.downloadDirectory,
                  fileIndices: task.torrentFileIndices,
                );
        }
        task.torrentBytes = null;
        task.torrentFileIndices = null;
        task.state = 'waiting';
        unawaited(_syncAndroidBackground());
        unawaited(_requestDownloadNotifications());
      } catch (error) {
        task.state = 'error';
        task.errorMessage = error is StateError
            ? error.message.toString()
            : error is FileSystemException
            ? appText('无法创建下载目录')
            : appText('无法创建下载，请重试');
      }
    }
    persistHistory();
    if (mounted) setState(() {});
  }

  bool showsTaskPlayback(DownloadTask task, [_TorrentFile? file]) {
    if (!Platform.isWindows && !Platform.isAndroid) return false;
    if (file != null) {
      return isPlaylistVideo(file.name) &&
          (file.isComplete || !file.name.toLowerCase().endsWith('.m3u8'));
    }
    if (_hlsJobs[task]?.transfer.canPreview == true) return true;
    final name =
        task.outputPath ??
        task.filename ??
        Uri.tryParse(task.source)?.path ??
        '';
    if (_hasFinalFile(task)) return isPlaylistVideo(name);
    final isVideo = RegExp(
      r'\.(mp4|m4v|mkv|webm|mov|ts|avi)$',
      caseSensitive: false,
    ).hasMatch(name);
    return isVideo &&
        !_isHlsTask(task) &&
        task.gid?.startsWith('http-') == true &&
        task.bilibiliAudio == null;
  }

  bool _hasFinalFile(DownloadTask task) =>
      task.state == 'complete' && !task.processesHls && task.outputPath != null;

  bool _canPlayTask(DownloadTask task) =>
      (task.pendingAction == null ||
          _hlsJobs[task]?.transfer.canPreview == true) &&
      !_startingPlayback.contains(task);

  bool _canPlayTorrentFile(DownloadTask task, _TorrentFile file) =>
      _canPlayTask(task) && (file.isComplete || task.state == 'active');

  _TorrentFile? _currentTorrentFile(DownloadTask task, int index) => task
      ._torrentFileEntries
      ?.where((file) => file.index == index)
      .firstOrNull;

  Future<String> _torrentVideoSource(
    DownloadTask task,
    _TorrentFile file,
  ) async {
    final current = _currentTorrentFile(task, file.index);
    if (current == null) {
      throw FormatException(appText('找不到下载的视频'));
    }
    if (current.isComplete) {
      final path = _taskFile(task, current.path).path;
      if (await _completedFileExists(task, path)) return path;
      throw FormatException(appText('找不到下载的视频'));
    }
    final id = task.gid;
    if (task.state == 'active' && id != null) {
      final wait = Stopwatch()..start();
      // Selected files can be listed before the torrent handle is ready.
      while (mounted &&
          tasks.contains(task) &&
          task.gid == id &&
          task.state == 'active') {
        if (task.totalDownloadBytes != null) {
          return (await engine.btPreviewUri(
            id,
            current.index,
            current.name,
          )).toString();
        }
        if (wait.elapsed >= const Duration(seconds: 15)) break;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (_currentTorrentFile(task, file.index)?.isComplete == true) {
        return _torrentVideoSource(task, file);
      }
    }
    throw FormatException(appText('视频分片尚未就绪'));
  }

  List<VideoPlaylistItem> _torrentPlaylist(DownloadTask task) => [
    for (final file in task._torrentFileEntries ?? const <_TorrentFile>[])
      if (file.isComplete && isPlaylistVideo(file.name))
        (path: _taskFile(task, file.path).path, name: file.name),
  ];

  Future<void> _openTorrentVideo(
    DownloadTask task,
    _TorrentFile file, {
    bool cast = false,
  }) async {
    if (!_canPlayTorrentFile(task, file) || !_startingPlayback.add(task))
      return;
    setState(() {});
    bool canContinue() =>
        mounted &&
        tasks.contains(task) &&
        _currentTorrentFile(task, file.index) != null;
    try {
      final source = await _torrentVideoSource(task, file);
      if (!canContinue()) return;
      final path = _taskFile(task, file.path).path;
      final local = File(source).isAbsolute;
      final documents = local ? _torrentPlaylist(task) : null;
      if (cast) {
        await _castVideo(
          source,
          file.name,
          documents,
          positionSource: local ? null : path,
        );
      } else {
        await _playVideo(
          source,
          file.name,
          position: _resumeVideoPosition(path),
          canContinue: canContinue,
          documents: documents,
          positionSource: local ? null : path,
          completedPath: () {
            final current = _currentTorrentFile(task, file.index);
            return current?.isComplete == true
                ? _taskFile(task, current!.path).path
                : null;
          },
        );
      }
    } catch (error) {
      if (canContinue()) _mobileMessage(appText('无法开始播放：{0}', [error]));
    } finally {
      _startingPlayback.remove(task);
      if (mounted) setState(() {});
    }
  }

  final _startingPlayback = <DownloadTask>{};

  DownloadTask? _taskForLocalVideo(String path) {
    final key = _videoPositionKey(path);
    return tasks
        .where(_hasFinalFile)
        .where(
          (task) => [
            _taskFile(task, task.outputPath!).path,
            if (task.mp4SourcePath case final original?)
              _taskFile(task, original).path,
          ].any((path) => videoPathKey(path) == key),
        )
        .firstOrNull;
  }

  String _videoPositionKey(String path) => videoPathKey(
    primaryDocumentPath(path, AndroidStorage.publicDownloads) ?? path,
  );

  int _resumeVideoPosition(String path) =>
      _taskForLocalVideo(path)?.playbackPositionMs ??
      _videoPositions.read(_videoPositionKey(path));

  Future<void> _saveLocalVideoPosition(
    String path,
    int position, [
    DownloadTask? task,
  ]) async {
    final matched = task ?? _taskForLocalVideo(path);
    if (matched != null) {
      await _saveVideoPosition(matched, position);
    } else if (File(path).isAbsolute ||
        Uri.tryParse(path)?.scheme == 'content') {
      try {
        _videoPositions.save(_videoPositionKey(path), position);
      } on Exception {
        _mobileMessage(appText('无法保存播放进度'));
      }
    }
  }

  Map<String, String> _convertedVideoPaths() => {
    for (final task in tasks.where(_hasFinalFile))
      if (task.mp4SourcePath case final original?)
        _taskFile(task, original).path: _taskFile(task, task.outputPath!).path,
  };

  Future<String> _completedVideoPath(DownloadTask task) async {
    final output = _taskFile(task, task.outputPath!).path;
    if (await _completedFileExists(task, output)) return output;
    if (task.mp4SourcePath case final original?) {
      final file = _taskFile(task, original);
      if (await _completedFileExists(task, file.path)) return file.path;
    }
    throw FormatException(appText('找不到下载文件，可能已移动或删除'));
  }

  Future<bool> _completedFileExists(DownloadTask task, String path) async {
    final file = File(path);
    try {
      if (task.hlsManifestReady && path.toLowerCase().endsWith('.m3u8')) {
        return await OfflineHlsVideo.open(file) != null;
      }
      return await file.exists();
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _saveVideoPosition(DownloadTask? task, int position) async {
    if (task == null ||
        !tasks.contains(task) ||
        task.playbackPositionMs == position) {
      return;
    }
    task.playbackPositionMs = position;
    await persistHistory();
  }

  VideoPlaylistSession _newVideoPlaylist({
    List<VideoPlaylistItem>? documents,
    Future<String?> Function(String path)? playbackUrl,
  }) => VideoPlaylistSession(
    documents: documents,
    playbackUrl: playbackUrl,
    preferredPaths: _convertedVideoPaths,
    resumePosition: _resumeVideoPosition,
    savePosition: (path, value) =>
        unawaited(_saveLocalVideoPosition(path, value)),
  );

  Future<void> playTask(
    DownloadTask task, {
    bool Function()? stillRequested,
    bool startOver = false,
    bool cast = false,
  }) async {
    final hlsJob = _hlsJobs[task];
    bool canContinue() =>
        mounted &&
        tasks.contains(task) &&
        hlsJob?.transfer.cancelled != true &&
        (stillRequested?.call() ?? true);
    if (!canContinue() || !_canPlayTask(task) || !_startingPlayback.add(task)) {
      return;
    }
    setState(() {});
    Uri? hlsPreview;
    CastSession? castUsingPreview;
    try {
      String media;
      if (hlsJob != null) {
        hlsPreview = await hlsJob.transfer.openPreview();
        if (hlsPreview == null) {
          await hlsJob.running;
          if (!canContinue()) return;
          if (!_hasFinalFile(task)) throw FormatException(appText('视频分片尚未就绪'));
        }
        media = hlsPreview?.toString() ?? await _completedVideoPath(task);
      } else {
        if (task.state == 'paused' || task.state == 'error') {
          await toggleTask(task);
        }
        DateTime? activeSince;
        while (canContinue()) {
          if (_hasFinalFile(task)) break;
          if (task.state == 'active') {
            activeSince ??= DateTime.now();
            final status = await engine.status(task.gid!);
            if ((int.tryParse('${status['totalLength']}') ?? 0) > 0 ||
                DateTime.now().difference(activeSince) >=
                    const Duration(seconds: 15)) {
              break;
            }
          } else if (task.state != 'waiting') {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        if (!canContinue() || task.pendingAction != null) return;
        media = _hasFinalFile(task)
            ? await _completedVideoPath(task)
            : (await engine.previewUri(task.gid!)).toString();
      }
      if (!canContinue() || (hlsJob == null && task.pendingAction != null)) {
        return;
      }
      if (cast) {
        castUsingPreview = await _castVideo(
          media,
          task.displayName,
          null,
          task: task,
        );
      } else {
        castUsingPreview = await _playVideo(
          media,
          task.filename ?? appText('视频播放'),
          position: startOver ? 0 : task.playbackPositionMs,
          canContinue: canContinue,
          playingTask: task,
          hlsPreview: hlsPreview,
          completedPath: () =>
              _hasFinalFile(task) ? _taskFile(task, task.outputPath!).path : null,
        );
      }
    } catch (error) {
      if (canContinue()) _mobileMessage(appText('无法开始播放：{0}', [error]));
    } finally {
      if (hlsPreview != null) {
        final transfer = hlsJob!.transfer;
        if (castUsingPreview case final session?) {
          unawaited(session.stopped.then((_) => transfer.closePreview()));
        } else {
          await transfer.closePreview();
        }
      }
      _startingPlayback.remove(task);
      if (mounted) setState(() {});
    }
  }

  Future<CastSession?> _playVideo(
    String media,
    String title, {
    required int position,
    required bool Function() canContinue,
    DownloadTask? playingTask,
    Uri? hlsPreview,
    String? Function()? completedPath,
    List<VideoPlaylistItem>? documents,
    String? positionSource,
  }) async {
    int? playlistId;
    final initialMedia = media;
    final localServers = <String, CastServer>{};
    Future<String?> playbackUrl(String path) async {
      final file = File(path);
      if (!file.isAbsolute || !file.path.toLowerCase().endsWith('.m3u8')) {
        return null;
      }
      if (localServers[path] case final existing?) return existing.playUrl;
      if (await OfflineHlsVideo.open(file) == null) {
        throw PlatformException(
          code: 'file_unavailable',
          message: appText('找不到本地播放清单或视频分片'),
        );
      }
      final server = await CastServer.start(
        media: path,
        page: '',
        title: file.uri.pathSegments.last,
        host: '127.0.0.1',
      );
      localServers[path] = server;
      return server.playUrl;
    }

    var playing = true;
    try {
      while (mounted && canContinue()) {
        if (playlistId == null &&
            (documents != null ||
                (File(media).isAbsolute && isPlaylistVideo(media)))) {
          playlistId = _nextVideoPlaylist++;
          _videoPlaylists[playlistId] = _newVideoPlaylist(
            documents: documents,
            playbackUrl: playbackUrl,
          );
        }
        final url = await playbackUrl(media);
        final playlistDirectory =
            url != null && playlistId != null && documents == null
            ? await VideoPlaylist.directoryFor(File(media))
            : null;
        if (!canContinue()) break;
        final playback = await androidDownloads
            .invokeMapMethod<String, Object>('playMedia', {
              'source': media,
              if (url != null) 'playbackUrl': url,
              'title': title,
              'positionMs': position,
              'playing': playing,
              if (playlistId != null) 'playlistId': playlistId,
              if (playlistDirectory != null)
                'playlistDirectory': playlistDirectory.path,
            });
        if (playback == null || !canContinue()) break;
        final source = playback['source'];
        if (playlistId != null && source is String) {
          final changed = videoPathKey(source) != videoPathKey(media);
          media = source;
          if (changed) {
            playingTask = _taskForLocalVideo(source);
            title =
                documents
                    ?.where((item) => item.path == source)
                    .firstOrNull
                    ?.name ??
                File(source).uri.pathSegments.last;
          }
        }
        position = playback['positionMs'] as int;
        await _saveLocalVideoPosition(
          media == initialMedia ? positionSource ?? media : media,
          position,
          playingTask,
        );
        if (!mounted || playback['cast'] != true || !canContinue()) break;

        final usesHlsPreview = media == hlsPreview?.toString();
        CastSession? started;
        final resume = await showAndroidCast(
          context,
          media: media,
          title: usesHlsPreview
              ? '${title.replaceFirst(RegExp(r'\.[a-zA-Z0-9]+$'), '')}.m3u8'
              : playingTask?.displayName ?? title,
          position: Duration(milliseconds: position),
          playlistSession: _videoPlaylists[playlistId],
          onStarted: () async {
            started = CastManager.instance.session;
          },
        );
        if (started != null &&
            identical(started, CastManager.instance.session)) {
          return usesHlsPreview ? started : null;
        }
        if (!canContinue()) break;
        if (started != null && resume != null) {
          if (media != resume.media) {
            media = resume.media;
            title = resume.title;
            playingTask = _taskForLocalVideo(media);
          }
          position = resume.position.inMilliseconds;
          await _saveLocalVideoPosition(
            media == initialMedia ? positionSource ?? media : media,
            position,
            playingTask,
          );
        }
        if (!File(media).isAbsolute) {
          media = completedPath?.call() ?? media;
        }
        playing = playback['playing'] == true;
      }
      return null;
    } finally {
      if (playlistId != null) _videoPlaylists.remove(playlistId);
      await Future.wait(localServers.values.map((server) => server.close()));
    }
  }

  Future<void> openTaskFile(DownloadTask task) =>
      Platform.isAndroid && _hasFinalFile(task) && showsTaskPlayback(task)
      ? playTask(task)
      : _openDownloadFile(task.outputPath);

  Future<void> _openDownloadFile(String? path) async {
    try {
      await androidDownloads.invokeMethod<void>('openDownload', {'path': path});
    } on PlatformException {
      _mobileMessage(appText('无法打开下载文件'));
    }
  }

  Future<void> _openTaskFolder(DownloadTask task, [_TorrentFile? entry]) async {
    final path = entry?.path ?? task.outputPath;
    if (path == null || path.isEmpty) return;
    final folder = _taskFile(task, path).absolute.parent;
    if (!await folder.exists().onError<FileSystemException>((_, _) => false)) {
      if (mounted) _mobileMessage(appText('找不到下载文件夹'));
      return;
    }
    if (!mounted || !tasks.contains(task)) return;

    final folderUri = folder.uri.normalizePath();
    String? relativeTo(Directory root) {
      final base = root.absolute.uri.normalizePath();
      if (!folderUri.toString().startsWith(base.toString())) return null;
      return folderUri.pathSegments
          .skip(base.pathSegments.where((part) => part.isNotEmpty).length)
          .where((part) => part.isNotEmpty)
          .join('/');
    }

    final publicPath = AndroidStorage.directPublicDownloads;
    final public = publicPath == null ? null : Directory(publicPath);
    final publicRelative = public == null ? null : relativeTo(public);
    final app = Directory(settings.directory);
    final appRelative = relativeTo(app);
    await Navigator.of(context).push<DownloadDirectorySelection>(
      MaterialPageRoute(
        builder: (_) => DownloadDirectoryPage(
          directory: appRelative != null || publicRelative != null
              ? app
              : folder,
          publicDirectory: public,
          publicStorage: publicRelative != null,
          folder: DownloadFolder(relative: publicRelative ?? appRelative ?? ''),
          selectFolder: false,
          onOpenFile: _openDownloadFile,
          onPlayVideo: _playLocalVideo,
          onCastVideo: _castVideo,
          onAddToQuickTransfer: _addStorageFilesToQuickTransfer,
          onStorageChanged: _storageChanged,
          isInUse: _storageEntryInUse,
        ),
      ),
    );
  }

  Future<void> _showTaskFileDetails(
    DownloadTask task, [
    _TorrentFile? entry,
  ]) async {
    final path = entry?.path ?? task.outputPath;
    if (path == null || path.isEmpty) return;
    final file = _taskFile(task, path).absolute;
    final stat = await file.stat();
    final package = entry == null && task.mp4SourcePath == null
        ? await _offlineVideo(task)
        : null;
    final size = package == null ? stat.size : await package.size();
    if (!mounted || !tasks.contains(task)) return;
    if (stat.type != FileSystemEntityType.file) {
      _mobileMessage(appText('找不到下载文件，可能已移动或删除'));
      return;
    }
    await showStorageDetails(
      context,
      title: appText('文件详情'),
      name: file.uri.pathSegments.last,
      location: file.path,
      size: size,
      modified: stat.modified,
    );
  }

  Future<void> _showLocalVideos() async {
    final publicPath = AndroidStorage.publicDownloads;
    final lastLocation = settings.localVideoFolder;
    await Navigator.of(context).push<DownloadDirectorySelection>(
      MaterialPageRoute(
        builder: (_) => DownloadDirectoryPage(
          directory: Directory(settings.directory),
          folder: lastLocation?.folder ?? _selectedDownloadFolder,
          publicStorage: lastLocation?.publicStorage ?? _usePublicDownloads,
          publicDirectory: publicPath == null ? null : Directory(publicPath),
          onPlayVideo: _playLocalVideo,
          onCastVideo: _castVideo,
          onAddToQuickTransfer: _addStorageFilesToQuickTransfer,
          onStorageChanged: _storageChanged,
          isInUse: _storageEntryInUse,
          videoOnly: true,
          onBrowseOtherVideos: _browseOtherVideos,
          onVideoFolderChanged: (selection) => unawaited(
            _saveDownloadSettings(
              settings.copyWith(localVideoFolder: selection),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _playLocalVideo(
    String source,
    String name,
    List<VideoPlaylistItem>? documents,
  ) async {
    final task = _taskForLocalVideo(source);
    if (task != null) {
      await playTask(task);
      return;
    }
    try {
      await _playVideo(
        source,
        name,
        position: _resumeVideoPosition(source),
        canContinue: () => mounted,
        documents:
            documents ??
            (File(source).isAbsolute && isPlaylistVideo(name)
                ? null
                : [(path: source, name: name)]),
      );
    } on PlatformException {
      _mobileMessage(appText('无法打开此视频'));
    }
  }

  Future<void> _readVideoRequests() async {
    if (!mounted || _readingVideoRequests) return;
    _readingVideoRequests = true;
    try {
      while (mounted) {
        final request = await videoPlaylistChannel
            .invokeMapMethod<String, Object?>('takeVideoRequest');
        if (!mounted || request == null) return;
        final documents = (request['documents'] as List?)?.map((item) {
          final video = item as Map;
          return (path: video['uri'] as String, name: video['name'] as String);
        }).toList();
        await _playLocalVideo(
          request['source'] as String,
          request['name'] as String,
          documents,
        );
      }
    } on PlatformException {
      _mobileMessage(appText('无法打开此视频'));
    } finally {
      _readingVideoRequests = false;
    }
  }

  Future<void> _browseOtherVideos() async {
    try {
      final selected = await androidDownloads
          .invokeListMethod<Map<Object?, Object?>>('pickLocalVideos');
      if (!mounted || selected == null || selected.isEmpty) return;
      final videos = [
        for (final item in selected)
          (path: item['uri'] as String, name: item['name'] as String),
      ];
      final first = videos.first;
      await _playLocalVideo(first.path, first.name, videos);
    } on PlatformException {
      _mobileMessage(appText('无法打开文件选择器'));
    }
  }

  Future<void> copyTaskLink(DownloadTask task) async {
    final link = task.downloadLink;
    if (link == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: link));
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('下载链接已复制'))));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('复制下载链接失败'))));
      }
    }
  }

  Future<void> _saveDownloadSettings(DownloadSettings updated) async {
    if (_savingDownloadSettings) return;
    final before = settings;
    setState(() => _savingDownloadSettings = true);
    try {
      if (updated.httpLimitKiB != before.httpLimitKiB) {
        await engine.setHttpDownloadLimit(updated.httpLimitKiB);
      }
      if (updated.taskLimit != before.taskLimit) {
        await engine.setDownloadTaskLimit(updated.taskLimit);
      }
      if (!mounted || !identical(settings, before)) return;
      settingsStore.save(updated);
      setState(() {
        settings = updated;
        settingsError = null;
      });
      if (before.taskLimit != updated.taskLimit) _startQueuedHlsDownloads();
      if (updated.notifyOnCompletion && !before.notifyOnCompletion) {
        unawaited(_requestDownloadNotifications(explicit: true));
      }
      if (updated.wifiOnly != before.wifiOnly) unawaited(refresh());
    } catch (_) {
      if (mounted) setState(() => settingsError = appText('无法保存下载设置，请重试'));
    } finally {
      if (mounted) setState(() => _savingDownloadSettings = false);
    }
  }

  bool _storageEntryInUse(FileSystemEntity entry) {
    final path = entry.absolute.path.replaceAll('\\', '/');
    bool within(String candidate, String parent) =>
        candidate == parent || candidate.startsWith('$parent/');
    for (final task in tasks) {
      if (task.state == 'complete' && task.pendingAction == null) continue;
      final directory = (task.downloadDirectory ?? settings.directory)
          .replaceAll('\\', '/');
      if (entry is Directory &&
          (within(directory, path) ||
              (task.isTorrent && within(path, directory)))) {
        return true;
      }
      if (task.outputPath case final output?) {
        final outputPath = File(output).isAbsolute
            ? output
            : '$directory/$output';
        if (outputPath.replaceAll('\\', '/') == path) return true;
      }
    }
    return false;
  }

  Future<void> _showDownloadDirectory() async {
    final publicPath = AndroidStorage.publicDownloads;
    final selection = await Navigator.of(context)
        .push<DownloadDirectorySelection>(
          MaterialPageRoute(
            builder: (_) => DownloadDirectoryPage(
              directory: Directory(settings.directory),
              folder: _selectedDownloadFolder,
              publicStorage: _usePublicDownloads,
              publicOnly: AndroidStorage.directPublicDownloads != null,
              publicDirectory: publicPath == null
                  ? null
                  : Directory(publicPath),
              onOpenFile: _openDownloadFile,
              onPlayVideo: _playLocalVideo,
              onCastVideo: _castVideo,
              onAddToQuickTransfer: _addStorageFilesToQuickTransfer,
              onStorageChanged: _storageChanged,
              isInUse: _storageEntryInUse,
            ),
          ),
        );
    if (!mounted || selection == null) return;
    await _saveDownloadSettings(
      settings.copyWith(
        folder: selection.folder,
        saveToPublicDownloads: selection.publicStorage,
      ),
    );
  }

  Future<int?> _chooseDownloadCount(String title, int value, List<int> choices) =>
      showModalBottomSheet<int>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (sheet) => FractionallySizedBox(
          heightFactor: .66,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  title,
                  style: Theme.of(sheet).textTheme.titleMedium,
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: choices.length,
                  itemBuilder: (context, index) {
                    final count = choices[index];
                    return ListTile(
                      title: Text(count.toString()),
                      selected: count == value,
                      trailing: count == value
                          ? const Icon(Icons.check_rounded)
                          : null,
                      onTap: () => Navigator.pop(sheet, count),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );

  Future<void> _editHttpLimit() async {
    var input = settings.httpLimitKiB.toString();
    String? error;
    final limit = await showDialog<int>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(appText('全局 HTTP 限速')),
          content: TextFormField(
            initialValue: input,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(7),
            ],
            onChanged: (value) => input = value,
            decoration: InputDecoration(
              suffixText: 'KiB/s',
              helperText: appText('所有 HTTP 任务共享，0 表示不限速'),
              helperMaxLines: 2,
              errorText: error,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('取消')),
            ),
            FilledButton(
              onPressed: () {
                final value = int.tryParse(input);
                if (value != null && value >= 0 && value <= 1048576) {
                  Navigator.pop(dialogContext, value);
                } else {
                  update(() => error = appText('请输入 0 到 1048576 之间的整数'));
                }
              },
              child: Text(appText('保存')),
            ),
          ],
        ),
      ),
    );
    if (mounted && limit != null) {
      await _saveDownloadSettings(settings.copyWith(httpLimitKiB: limit));
    }
  }

  Widget buildSettingsPanel() {
    final colors = Theme.of(context).colorScheme;
    Widget separator() => Divider(height: 1, color: colors.outlineVariant);
    Widget option(
      String label,
      String value,
      VoidCallback onTap, {
      String? detail,
    }) => ListTile(
      minVerticalPadding: 16,
      title: Text(label),
      subtitle: detail == null ? null : Text(detail),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value, style: TextStyle(color: colors.onSurfaceVariant)),
          const SizedBox(width: 8),
          const Icon(Icons.chevron_right_rounded),
        ],
      ),
      onTap: _savingDownloadSettings ? null : onTap,
    );
    Widget toggle(
      String label,
      bool value,
      ValueChanged<bool> onChanged, {
      String? detail,
    }) => SwitchListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      title: Text(label),
      subtitle: detail == null ? null : Text(detail),
      value: value,
      onChanged: _savingDownloadSettings ? null : onChanged,
    );

    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        ListTile(
          minVerticalPadding: 16,
          title: Text(appText('网盘登录会话')),
          subtitle: Text(appText('管理夸克和 UC 网盘的登录会话')),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  CloudSessionPage(quark: QuarkLoginPlatform(engine)),
            ),
          ),
        ),
        separator(),
        ListTile(
          minVerticalPadding: 16,
          title: Text(appText('下载目录')),
          subtitle: Text(
            _displayDownloadDirectory,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _showDownloadDirectory,
        ),
        separator(),
        if (AndroidStorage.publicDownloads != null &&
            AndroidStorage.directPublicDownloads == null) ...[
          toggle(
            settings.folder.treeUri == null
                ? appText('保存到手机 Download')
                : appText('保存到所选手机文件夹'),
            settings.saveToPublicDownloads,
            (value) => _saveDownloadSettings(
              settings.copyWith(
                saveToPublicDownloads: value,
                folder: const DownloadFolder(),
              ),
            ),
            detail: appText('新下载完成后可在系统文件管理器中查看'),
          ),
          separator(),
        ],
        toggle(
          appText('仅 Wi-Fi 下载'),
          settings.wifiOnly,
          (value) => _saveDownloadSettings(settings.copyWith(wifiOnly: value)),
        ),
        separator(),
        option(appText('下载线程数'), settings.connections.toString(), () async {
          final count = await _chooseDownloadCount(
            appText('下载线程数'),
            settings.connections,
            DownloadSettings.connectionChoices(settings.connections),
          );
          if (mounted && count != null) {
            await _saveDownloadSettings(settings.copyWith(connections: count));
          }
        }),
        separator(),
        toggle(
          appText('下载完成提示'),
          settings.notifyOnCompletion,
          (value) => _saveDownloadSettings(
            settings.copyWith(notifyOnCompletion: value),
          ),
        ),
        separator(),
        ExpansionTile(
          title: Text(appText('高级下载设置')),
          shape: const Border(),
          collapsedShape: const Border(),
          children: [
            option(
              appText('全局 HTTP 限速'),
              settings.httpLimitKiB == 0
                  ? appText('不限速')
                  : '${settings.httpLimitKiB} KiB/s',
              _editHttpLimit,
            ),
            option(
              appText('最大同时下载任务数'),
              settings.taskLimit.toString(),
              () async {
                final count = await _chooseDownloadCount(
                  appText('最大同时下载任务数'),
                  settings.taskLimit,
                  List.generate(DownloadSettings.maxTaskLimit, (index) => index + 1),
                );
                if (mounted && count != null) {
                  await _saveDownloadSettings(
                    settings.copyWith(taskLimit: count),
                  );
                }
              },
              detail: appText('普通下载和分片视频队列各自使用此上限'),
            ),
          ],
        ),
        if (appVersion case final version?) ...[
          separator(),
          ListTile(title: Text(appText('版本')), subtitle: Text(version)),
        ],
        if (settingsError case final message?)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(message, style: TextStyle(color: colors.error)),
          ),
      ],
    );
  }

  Future<void> pickTorrent() async {
    if (!await _requireDownloadNetwork() || !mounted) return;
    try {
      final chosen = await androidDownloads.invokeMapMethod<String, Object>(
        'pickTorrent',
      );
      if (chosen == null || !mounted) return;
      final name = chosen['name'] as String;
      final bytes = chosen['bytes'] as List<int>;
      final directory = _workingDownloadDirectory;
      final selection = await selectBtFiles(
        engine.inspectTorrent(bytes),
        title: appText('选择种子文件中的内容'),
        loading: appText('正在读取种子文件…'),
      );
      if (selection == null || !mounted) return;
      final task = DownloadTask(name, '种子文件')
        ..torrentBytes = bytes
        ..torrentFileIndices = selection.indices
        ..downloadDirectory = directory
        ..connections = settings.connections;
      setState(() {
        tasks.add(task);
        _returnToTasks();
      });
      persistHistory();
      await submit(task);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法读取种子文件'))));
      }
    }
  }

  Future<void> downloadDouyin(
    DouyinLink link, {
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
  }) async {
    final selection = await showDialog<VideoSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => DouyinVideoDialog(
        link: link,
        onPreviewReady: _rememberPreview(downloadInput),
      ),
    );
    await _enqueueVideoWork(
      selection,
      '抖音视频',
      directory,
      connections,
      downloadInput,
    );
  }

  Future<void> downloadBilibili(
    BilibiliLink link, {
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
  }) async {
    final selection = await showDialog<VideoSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => BilibiliVideoDialog(
        link: link,
        onPreviewReady: _rememberPreview(downloadInput),
      ),
    );
    await _enqueueVideoWork(
      selection,
      'B 站视频',
      directory,
      connections,
      downloadInput,
    );
  }

  Future<void> _enqueueVideoWork(
    VideoSelection? selection,
    String kind,
    String? directory,
    int? connections,
    _NewDownloadInput? downloadInput,
  ) async {
    if (!mounted || selection == null) return;
    final download = DownloadTask(selection.url.toString(), kind)
      ..filename = selection.title
      ..bilibiliAudio = selection.audioUrl?.toString()
      ..bilibiliAudioBackups = selection.audioBackups
          .map((url) => url.toString())
          .toList()
      ..downloadDirectory = directory
      ..connections = connections
      .._newDownloadInput = downloadInput;
    setState(() {
      tasks.add(download);
      _returnToTasks();
    });
    persistHistory();
    await submit(download);
    if (download.state == 'error') {
      _mobileMessage(download.errorMessage ?? appText('无法创建下载'));
    }
  }

  Future<void> downloadVideoWork(String url) async {
    if (!await _requireDownloadNetwork() || !mounted) return;
    if (DouyinLink.parse(url) case final link?) {
      await downloadDouyin(link);
    } else if (BilibiliLink.parse(url) case final link?) {
      await downloadBilibili(link);
    }
  }

  Future<void> newBrowserTask(BrowserDownloadRequest request) async {
    _closeSubpage();
    final url = request.url;
    if (DouyinLink.parse(url) != null || BilibiliLink.parse(url) != null) {
      await downloadVideoWork(url);
    } else {
      await newTask(request: request);
    }
  }

  Future<String?> newBrowserVideoTask(
    Uri url,
    String title,
    Uri? page,
    String? userAgent, {
    required bool showOptions,
  }) async {
    if (!await _wifiAllowsTransfer()) {
      return appText('请连接 Wi-Fi 后重试');
    }
    if (!mounted) return appText('下载队列已关闭，请重试');
    if (tasks.any(
      (task) =>
          (task.kind == '网页视频' || task.isDash) &&
          task.source == url.toString() &&
          (task.pendingAction != null ||
              task.processesHls ||
              (task.state != 'complete' && task.state != 'error')),
    )) {
      return appText('此视频已在下载队列中');
    }
    final sourceName = url.pathSegments.lastOrNull ?? '';
    final extension =
        RegExp(
          r'\.(mp4|m4v|webm|mov|mkv|avi|ts|m3u8|mpd)$',
          caseSensitive: false,
        ).firstMatch(sourceName)?.group(1)?.toLowerCase() ??
        'mp4';
    final cleanTitle = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), ' ')
        .trim();
    final stem = String.fromCharCodes(cleanTitle.runes.take(55)).trim();
    final suffix = '.$extension';
    final name = stem.isEmpty
        ? appText('网页视频{0}', [suffix])
        : stem.toLowerCase().endsWith(suffix)
        ? stem
        : '$stem$suffix';
    final task =
        DownloadTask(url.toString(), isDashVideo(url) ? 'DASH 视频' : '网页视频')
          ..filename = name
          ..videoReferer = page?.toString()
          ..videoUserAgent = userAgent
          ..isHlsDownload = isHlsVideo(url);
    if (!await _configureVideoDownload(task, showOptions: showOptions)) {
      return null;
    }
    setState(() {
      tasks.add(task);
      _returnToTasks();
    });
    await submit(task);
    return task.state == 'error'
        ? task.errorMessage ?? appText('无法创建下载')
        : null;
  }

  Future<bool> _configureVideoDownload(
    DownloadTask task, {
    required bool showOptions,
  }) async {
    if (!task.isHlsDownload && !task.isDash) return mounted;
    final source = browserWebAddress(task.source);
    if (source == null) return false;
    HlsPlaylist? playlist;
    try {
      if (!task.isDash) {
        playlist = await inspectHlsPlaylist(
          source,
          canDownload: _wifiAllowsTransfer,
          referer: task.videoReferer ?? '${source.origin}/',
          userAgent: task.videoUserAgent,
        );
      }
    } on Exception {
      // The download can retry the playlist if inspection is unavailable.
    }
    if (!mounted) return false;
    final variants = playlist?.variants ?? const <HlsVariant>[];
    final filename = suggestedHlsName(
      task.filename ?? source.pathSegments.lastOrNull ?? '',
    );
    final extension = task.isDash ? 'mpd' : 'm3u8';
    if (showOptions || variants.length > 1) {
      if (playlist != null) {
        _rememberPreview(task._newDownloadInput)?.call(filename);
      }
      final selected = await showDialog<HlsDownloadSelection>(
        context: context,
        useRootNavigator: false,
        builder: (_) => HlsDownloadOptions(
          filename: filename,
          variants: variants,
          qualityUnavailable: !task.isDash && playlist == null,
        ),
      );
      if (!mounted || selected == null) return false;
      task.filename = '${selected.filename}.$extension';
      task.hlsVariantUrl = selected.variant?.url.toString();
      task.hlsAudioUrl = selected.variant?.audio?.toString();
    } else {
      task.filename = '$filename.$extension';
      final variant = variants.singleOrNull;
      task.hlsVariantUrl = variant?.url.toString();
      task.hlsAudioUrl = variant?.audio?.toString();
    }
    if (task.hlsVariantUrl == null) task._initialHlsPlaylist = playlist;
    return true;
  }

  String? _downloadStreamKind(String source, BrowserDownloadRequest? request) {
    final uri = browserWebAddress(source);
    if (uri == null) return null;
    final metadata = source == request?.url ? request : null;
    final filename = metadata?.filename;
    final mime = metadata?.mimeType;
    if (isDashVideo(uri, filename: filename, mimeType: mime)) return 'DASH 视频';
    if (isHlsVideo(uri, filename: filename, mimeType: mime)) return '网页视频';
    return null;
  }

  List<DownloadTask> _parseNewDownloads(
    String text, {
    required String directory,
    required int connections,
    required bool recordInput,
    BrowserDownloadRequest? request,
  }) {
    if (CloudShare.singleXunleiPaste(text) case final share?) {
      return [DownloadTask(text, share.platform.label)];
    }
    if (!isValidDownloadDirectory(directory)) {
      throw FormatException(appText('请输入完整的下载目录路径'));
    }

    DownloadTask create(String source, String kind, String input) {
      final task = DownloadTask(source, kind)
        ..downloadDirectory = directory
        ..connections = connections;
      if (recordInput) {
        task._newDownloadInput = (id: task.recordId, address: input);
      }
      return task;
    }

    final batch = <DownloadTask>[];
    final seen = <String>{};
    final lines = CloudShare.singlePreviewPaste(text) == null
        ? const LineSplitter().convert(text)
        : [text];
    final hasVideo = lines.any(
      (line) =>
          DouyinLink.parse(line) != null ||
          BilibiliLink.parse(line) != null,
    );
    final sourcePattern = RegExp(
      r'https?://|magnet:|ed2k:',
      caseSensitive: false,
    );
    for (final (index, line) in lines.indexed) {
      final source = line.trim();
      if (source.isEmpty) continue;
      if (CloudShare.singlePreviewPaste(source) case final share?) {
        if (seen.add(share.uri.toString())) {
          batch.add(create(source, share.platform.label, source));
        }
        continue;
      }
      final douyin = DouyinLink.parse(source);
      final bilibili = BilibiliLink.parse(source);
      if (douyin != null || bilibili != null) {
        final url = (douyin?.uri ?? bilibili!.uri).toString();
        if (seen.add(url)) {
          batch.add(create(url, douyin != null ? '抖音视频' : 'B 站视频', source));
        }
        continue;
      }
      if (hasVideo && !sourcePattern.hasMatch(source)) continue;
      if (!seen.add(source)) continue;
      if (source.toLowerCase().startsWith('ed2k:')) {
        throw FormatException(appText('第 {0} 行暂不支持 ED2K', [index + 1]));
      }
      if (CloudShare.parse(source) case final share?) {
        batch.add(create(source, share.platform.label, source));
        continue;
      }
      final uri = Uri.tryParse(source);
      if (uri != null && BilibiliLink.isUnsupportedWork(uri)) {
        throw FormatException(appText('当前支持普通 B 站视频，番剧和课程暂未接入'));
      }
      if (uri == null ||
          !(const ['http', 'https'].contains(uri.scheme) &&
                  uri.host.isNotEmpty ||
              uri.scheme == 'magnet' &&
                  uri.queryParameters.containsKey('xt'))) {
        throw FormatException(appText('第 {0} 行请输入有效的 HTTP 或磁力链接', [index + 1]));
      }
      final host = uri.host.toLowerCase();
      final sharePath = uri.pathSegments.firstOrNull;
      if ((host == 'pan.baidu.com' && sharePath == 's') ||
          (const {
                'alipan.com',
                'www.alipan.com',
                'aliyundrive.com',
                'www.aliyundrive.com',
              }.contains(host) &&
              (sharePath == 's' || sharePath == 't'))) {
        throw FormatException(appText('此版本不再支持此网盘的分享链接'));
      }
      final metadata = source == request?.url ? request : null;
      final stream = _downloadStreamKind(source, metadata);
      final kind =
          stream ??
          (uri.scheme == 'magnet'
              ? '磁力链接'
              : host == 'pan.quark.cn'
              ? '夸克网盘'
              : 'HTTP 文件');
      batch.add(
        create(source, kind, source)
          ..filename = stream != null || kind == 'HTTP 文件'
              ? metadata?.filename
              : null
          ..isHlsDownload = stream == '网页视频'
          ..videoReferer = stream != null ? metadata?.referer?.toString() : null
          ..videoUserAgent = stream != null ? metadata?.userAgent : null,
      );
    }
    return batch;
  }

  Future<void> _openDownloadLinkHistory() async {
    _rememberCompletedDownloadLinks();
    final address = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => DownloadLinkHistoryPage(history: history.downloadLinks),
      ),
    );
    if (address == null ||
        !mounted ||
        !await _requireDownloadNetwork() ||
        !mounted) {
      return;
    }
    final List<DownloadTask> batch;
    try {
      batch = _parseNewDownloads(
        address,
        directory: _workingDownloadDirectory,
        connections: settings.connections,
        recordInput: false,
      );
    } on FormatException catch (error) {
      _mobileMessage(error.message);
      return;
    }
    await _submitNewDownloads(batch);
  }

  Future<void> newTask({BrowserDownloadRequest? request}) async {
    if (!await _requireDownloadNetwork() || !mounted) return;
    final url = request?.url;
    final suggestedName = request?.filename;
    final controller = TextEditingController(text: url);
    final directory = _workingDownloadDirectory;
    final directoryController = TextEditingController(
      text: _displayDownloadDirectory,
    );
    var connections = settings.connections;
    final colors = Theme.of(context).colorScheme;
    final textColor = colors.onSurface;
    final muted = colors.onSurfaceVariant;
    final inputBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: BorderSide(color: colors.outlineVariant),
    );
    String? error;
    String? directoryError;
    var showHlsOptions = false;
    final result = await showDialog<List<DownloadTask>>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => Dialog(
          backgroundColor: colors.surface,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: SizedBox(
              width: 560,
              child: Theme(
                data: Theme.of(context).copyWith(
                  inputDecorationTheme: InputDecorationThemeData(
                    filled: false,
                    enabledBorder: inputBorder,
                    border: inputBorder,
                    focusedBorder: inputBorder.copyWith(
                      borderSide: BorderSide(color: colors.primary),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    hintStyle: TextStyle(color: muted, fontSize: 13),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (suggestedName != null && suggestedName.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          suggestedName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            appText('添加下载链接'),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                              color: textColor,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () async {
                            try {
                              final data = await Clipboard.getData(
                                Clipboard.kTextPlain,
                              );
                              if (!context.mounted) return;
                              final pasted = data?.text?.trim() ?? '';
                              if (pasted.isEmpty) {
                                update(() => error = appText('剪贴板没有文本'));
                                return;
                              }
                              final current = controller.text.trimRight();
                              final text = current.isEmpty
                                  ? pasted
                                  : '$current\n$pasted';
                              controller.value = TextEditingValue(
                                text: text,
                                selection: TextSelection.collapsed(
                                  offset: text.length,
                                ),
                              );
                              update(() => error = null);
                            } on PlatformException {
                              if (context.mounted) {
                                update(() => error = appText('无法读取剪贴板'));
                              }
                            }
                          },
                          child: Text(appText('粘贴')),
                        ),
                        IconButton(
                          tooltip: appText('关闭'),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.pop(context),
                          icon: Icon(Icons.close, size: 18, color: muted),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: controller,
                      autofocus: true,
                      maxLines: 5,
                      style: TextStyle(
                        fontSize: 13,
                        color: textColor,
                        height: 1.45,
                      ),
                      decoration: InputDecoration(
                        hintText: appText('粘贴下载链接，每行一个。'),
                        errorText: error,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      appText('下载到'),
                      style: TextStyle(fontSize: 13, color: textColor),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: directoryController,
                      readOnly: true,
                      style: TextStyle(fontSize: 13, color: textColor),
                      decoration: InputDecoration(
                        hintText: appText('本次下载目录'),
                        errorText: directoryError,
                        prefixIcon: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Text(
                            appText('手机'),
                            style: TextStyle(fontSize: 13, color: muted),
                          ),
                        ),
                        prefixIconConstraints: const BoxConstraints(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            appText('本次 HTTP 连接数'),
                            style: TextStyle(fontSize: 13, color: textColor),
                          ),
                        ),
                        DropdownButton<int>(
                          value: connections,
                          menuMaxHeight: 320,
                          isDense: true,
                          items: [
                            for (final count in DownloadSettings.connectionChoices(connections))
                              DropdownMenuItem(
                                value: count,
                                child: Text(appText('{0} 条', [count])),
                              ),
                          ],
                          onChanged: (value) {
                            if (value != null) {
                              update(() => connections = value);
                            }
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    ValueListenableBuilder(
                      valueListenable: controller,
                      builder: (context, value, _) {
                        final input = value.text.trim();
                        final xunlei = CloudShare.singleXunleiPaste(value.text);
                        void confirm({bool editOptions = false}) {
                          if (xunlei != null) {
                            Navigator.pop(context, [
                              DownloadTask(value.text, xunlei.platform.label),
                            ]);
                            return;
                          }
                          if (!isValidDownloadDirectory(directory)) {
                            update(
                              () => directoryError = appText('请输入完整的下载目录路径'),
                            );
                            return;
                          }
                          try {
                            final batch = _parseNewDownloads(
                              value.text,
                              directory: directory,
                              connections: connections,
                              recordInput: true,
                              request: request,
                            );
                            showHlsOptions = editOptions;
                            Navigator.pop(context, batch);
                          } on FormatException catch (exception) {
                            update(() => error = exception.message);
                          }
                        }

                        final singleStream =
                            !input.contains('\n') &&
                            _downloadStreamKind(input, request) != null;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (singleStream)
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton.icon(
                                  onPressed: () => confirm(editOptions: true),
                                  icon: const Icon(Icons.tune),
                                  label: Text(appText('下载选项')),
                                ),
                              ),
                            SizedBox(
                              height: 48,
                              child: FilledButton(
                                style: FilledButton.styleFrom(
                                  disabledBackgroundColor:
                                      colors.surfaceContainerHigh,
                                  disabledForegroundColor:
                                      colors.onSurfaceVariant,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(7),
                                  ),
                                  textStyle: const TextStyle(fontSize: 16),
                                ),
                                onPressed: input.isEmpty ? null : confirm,
                                child: Text(
                                  DouyinLink.parse(value.text) != null
                                      ? appText('解析抖音视频')
                                      : BilibiliLink.parse(value.text) != null
                                      ? appText('解析 B 站视频')
                                      : xunlei != null
                                      ? appText('预览迅雷分享')
                                      : CloudShare.singlePreviewPaste(
                                              value.text,
                                            ) !=
                                            null
                                      ? appText('预览分享')
                                      : appText('立即下载'),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (result != null) {
      await _submitNewDownloads(result, showHlsOptions: showHlsOptions);
    }
  }

  Future<void> _submitNewDownloads(
    List<DownloadTask> result, {
    bool showHlsOptions = false,
  }) async {
    for (final task in result) {
      if (!mounted) return;
      if (BilibiliLink.parse(task.source) case final link?
          when task.kind == 'B 站视频') {
        await downloadBilibili(
          link,
          directory: task.downloadDirectory,
          connections: task.connections,
          downloadInput: task._newDownloadInput,
        );
        continue;
      }
      final douyin = DouyinLink.parse(task.source);
      if (douyin != null) {
        await downloadDouyin(
          douyin,
          directory: task.downloadDirectory,
          connections: task.connections,
          downloadInput: task._newDownloadInput,
        );
        if (!mounted) return;
        continue;
      }
      final share = CloudShare.parse(task.source);
      if (share != null && share.platform == CloudPlatform.xunlei) {
        await showXunleiShare(context, share);
        continue;
      }
      if (share != null && share.platform.hasNativeSharePreview) {
        final client = NativeCloudShareClient(engine, share);
        final selection = await showDialog<QuarkSelection>(
          context: context,
          useRootNavigator: false,
          builder: (_) => QuarkShareDialog(
            share: share,
            client: client,
            onPreviewReady: _rememberPreview(task._newDownloadInput),
          ),
        );
        client.close();
        if (!mounted) return;
        if (selection != null) {
          await enqueueCloudFiles(
            selection,
            platform: share.platform,
            shareSource: NativeCloudShareClient.source(share),
            directory: task.downloadDirectory,
            connections: task.connections,
            downloadInput: task._newDownloadInput,
          );
        }
        continue;
      }
      if (share != null && share.platform == CloudPlatform.quark) {
        String? cookie;
        if (Platform.isWindows || Platform.isAndroid) {
          try {
            cookie = await QuarkLoginPlatform(engine).previewCookie();
          } catch (_) {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(appText('无法读取夸克会话，本次以游客身份预览'))),
            );
          }
        }
        if (!mounted) return;
        final selection = await showDialog<QuarkSelection>(
          context: context,
          useRootNavigator: false,
          builder: (_) => QuarkShareDialog(
            share: share,
            cookie: cookie,
            onPreviewReady: _rememberPreview(task._newDownloadInput),
            resolveLink: (Platform.isWindows || Platform.isAndroid)
                ? (session, file) => engine.resolveQuarkShareLink(
                    Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
                    session,
                    file,
                  )
                : null,
          ),
        );
        if (selection == null) continue;
        await enqueueCloudFiles(
          selection,
          shareSource: Uri.https('pan.quark.cn', '/s/${share.id}').toString(),
          directory: task.downloadDirectory,
          connections: task.connections,
          matchUnfinished: true,
          downloadInput: task._newDownloadInput,
        );
        continue;
      }
      if (Uri.tryParse(task.source)?.scheme == 'magnet' &&
          (Platform.isWindows || Platform.isAndroid)) {
        final remember = _rememberPreview(task._newDownloadInput);
        task.magnetSelection = await selectMagnetFiles(
          task.source,
          onPreviewReady: remember == null
              ? null
              : () => remember(appText('磁力链接')),
        );
        if (!mounted) return;
        if (task.magnetSelection == null) continue;
      }
      if ((task.isHlsDownload || task.isDash) &&
          !await _configureVideoDownload(task, showOptions: showHlsOptions)) {
        continue;
      }
      setState(() {
        tasks.add(task);
        _returnToTasks();
      });
      persistHistory();
      await submit(task);
    }
  }

  Future<({String torrent, List<int> indices})?> selectMagnetFiles(
    String source, {
    VoidCallback? onPreviewReady,
  }) => selectBtFiles(
    engine.resolveMagnet(source),
    title: appText('选择磁力链接中的文件'),
    loading: appText('正在向节点获取文件列表…'),
    onPreviewReady: onPreviewReady,
  );

  Future<void> enqueueCloudFiles(
    QuarkSelection selection, {
    CloudPlatform platform = CloudPlatform.quark,
    required String shareSource,
    String? directory,
    int? connections,
    bool matchUnfinished = false,
    _NewDownloadInput? downloadInput,
  }) async {
    if (!await _requireDownloadNetwork() || !mounted) return;
    if (platform == CloudPlatform.quark && selection.passcode.isNotEmpty) {
      if (selection.session case final session?) {
        _quarkSharePasscodes[session.id] = selection.passcode;
      }
    }
    final files = matchUnfinished && selection.session != null
        ? await _resumeMatchingQuarkFiles(selection, shareSource)
        : selection.files;
    if (files == null || !mounted) return;
    final baseDirectory = directory ?? _workingDownloadDirectory;
    for (final item in files) {
      if (!mounted) return;
      final file = item.entry;
      final download = DownloadTask(shareSource, platform.label)
        ..filename = file.name
        .._newDownloadInput = downloadInput
        ..downloadDirectory = baseDirectory
        .._cloudLocation = (
          baseDirectory: baseDirectory,
          folders: List<String>.unmodifiable(item.folders),
        )
        ..connections = connections;
      setState(() {
        tasks.add(download);
        _returnToTasks();
      });
      await submit(
        download,
        quark: (session: selection.session, file: file, folders: item.folders),
      );
    }
    if (mounted && selection.skipped > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(appText('{0} 个文件暂无下载凭证，未加入队列', [selection.skipped])),
        ),
      );
    }
  }

  Future<({String torrent, List<int> indices})?> selectBtFiles(
    Future<Map<String, dynamic>> preview, {
    required String title,
    required String loading,
    VoidCallback? onPreviewReady,
  }) {
    if (!mounted) return Future.value();
    return showDialog<BtFileSelection>(
      context: context,
      useRootNavigator: false,
      builder: (_) => BtFileDialog(
        preview: preview,
        title: title,
        loading: loading,
        onPreviewReady: onPreviewReady,
      ),
    );
  }

  bool canToggleTask(DownloadTask task) =>
      _canToggleHls(task) ||
      (task.gid != null &&
          ['active', 'waiting', 'paused', 'error'].contains(task.state)) ||
      ((task.kind == '网页视频' || task.isDash) && task.state == 'error');

  bool _canToggleHls(DownloadTask task) {
    if (task.state != 'complete' || !task.processesHls) return false;
    final job = _hlsJobs[task];
    return job == null
        ? task.pendingAction == null
        : !job.merging && !job.transfer.cancelled;
  }

  Future<bool> _resumeDownloadAllowed(DownloadTask task) async {
    final id = task.gid;
    final path = task.outputPath;
    if (task.hlsManifestReady && !task.isDash && id != null && path != null) {
      final manifest = _taskFile(task, path);
      if (await hasCachedHlsPublication(
        manifest,
        id,
        packageFolder: task._hlsPackageFolderFor(manifest),
      ))
        return true;
    }
    return _requireDownloadNetwork();
  }

  Future<void> _toggleHlsTask(DownloadTask task) async {
    if (task.hlsPaused) {
      if (!await _resumeDownloadAllowed(task) ||
          !mounted ||
          !tasks.contains(task) ||
          !task.hlsPaused ||
          !_canToggleHls(task)) {
        return;
      }
      setState(() => _queueHlsDownload(task));
      unawaited(_syncAndroidBackground());
      return;
    }

    final job = _hlsJobs[task];
    setState(() {
      task.hlsPaused = true;
      task.hlsDownloading = false;
      task._resetDownloadRate();
      task.pendingAction = appText('正在暂停…');
    });
    unawaited(persistHistory());
    try {
      if (job != null) {
        job.transfer.cancel();
        await job.transfer.closePreview();
        await job.running;
      }
    } finally {
      _hlsJobs.remove(task);
      task.pendingAction = null;
      if (mounted) setState(() {});
      _startQueuedHlsDownloads();
      unawaited(_syncAndroidBackground());
    }
  }

  String taskActionLabel(DownloadTask task) => switch (task.queueState) {
    'error' => appText('重试'),
    'paused' => appText('继续'),
    _ => appText('暂停'),
  };

  bool _canRecoverQuarkTask(DownloadTask task) =>
      task.kind == CloudPlatform.quark.label &&
      task.gid?.startsWith('http-') == true &&
      (task.state == 'error' || task.state == 'paused') &&
      CloudShare.parse(task.source)?.platform == CloudPlatform.quark;

  Future<String?> _askQuarkPasscode() {
    var input = '';
    return showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => AlertDialog(
        title: Text(appText('输入夸克提取码')),
        content: TextField(
          autofocus: true,
          obscureText: true,
          decoration: InputDecoration(labelText: appText('提取码')),
          onChanged: (value) => input = value.trim(),
          onSubmitted: (_) => Navigator.pop(context, input),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, input),
            child: Text(appText('继续')),
          ),
        ],
      ),
    );
  }

  Future<QuarkRecoveryIndex?> _openQuarkRecoveryShare(CloudShare share) async {
    final cookie = await QuarkLoginPlatform(engine).previewCookie();
    if (!mounted) return null;
    final client = QuarkShareClient(cookie: cookie);
    var passcode = _quarkSharePasscodes[share.id] ?? share.passcode ?? '';
    var opened = false;
    try {
      QuarkShareSession session;
      try {
        session = await client.open(share, passcode: passcode);
      } on QuarkShareException catch (error) {
        if (!requiresQuarkSharePasscode(error)) rethrow;
        if (!mounted) return null;
        final entered = await _askQuarkPasscode();
        if (entered == null || entered.isEmpty || !mounted) return null;
        passcode = entered;
        session = await client.open(share, passcode: passcode);
      }
      if (passcode.isNotEmpty) _quarkSharePasscodes[share.id] = passcode;
      opened = true;
      return QuarkRecoveryIndex(client, session);
    } finally {
      if (!opened) client.close();
    }
  }

  Future<void> _recoverQuarkTask(
    DownloadTask task, {
    QuarkRecoveryBatch? batch,
  }) async {
    if (!_canRecoverQuarkTask(task) ||
        task.pendingAction != null ||
        !await _resumeDownloadAllowed(task) ||
        !mounted ||
        !tasks.contains(task) ||
        task.pendingAction != null) {
      return;
    }
    final recovery = batch ?? QuarkRecoveryBatch(_openQuarkRecoveryShare);
    final previousState = task.state;
    final previousError = task.errorMessage;
    setState(() => task.pendingAction = appText('正在刷新凭证…'));
    try {
      final gid = task.gid!;
      final info = await engine.quarkRecoveryInfo(gid);
      if (!mounted || !tasks.contains(task)) return;
      final share = CloudShare.parse(info.source)!;
      final index = await recovery.open(share);
      if (index == null || !mounted || !tasks.contains(task)) return;
      final file = await index.find(info.id, directory: info.directory);
      if (!mounted || !tasks.contains(task)) return;
      if (file == null) {
        await engine.markQuarkShareFileMissing(gid, info.revision);
        recovery.missing++;
        if (mounted) setState(() => task.errorMessage = quarkMissingSource);
      } else {
        if (file.token.isEmpty) {
          throw QuarkShareException(appText('该文件暂无下载凭证'));
        }
        await _submitQuarkRecovery(
          task,
          gid,
          info.revision,
          info.source,
          index.session,
          file,
        );
        recovery.resumed++;
      }
    } catch (error) {
      recovery.failed++;
      recovery.lastError = error.toString();
      if (batch == null && mounted) {
        _mobileMessage(appText('操作失败：{0}', [error]));
      }
    } finally {
      if (batch == null) await recovery.close();
      if (mounted) {
        setState(() => task.pendingAction = null);
        if (previousState != task.state || previousError != task.errorMessage) {
          unawaited(persistHistory());
        }
        if (batch == null) await refresh();
      }
    }
  }

  Future<void> _submitQuarkRecovery(
    DownloadTask task,
    String gid,
    int revision,
    String source,
    QuarkShareSession session,
    QuarkShareEntry file, {
    bool skipContentVerification = false,
  }) async {
    await engine.recoverQuarkShareFile(
      gid,
      revision,
      source,
      session,
      file,
      skipContentVerification: skipContentVerification,
    );
    _showQuarkQueued(task, gid);
  }

  void _showQuarkQueued(DownloadTask task, String gid) {
    if (!mounted || !tasks.contains(task) || task.gid != gid) return;
    setState(() {
      task.state = 'waiting';
      task.errorMessage = null;
      task.pausedForWifi = false;
      task.verifyingSource = false;
      task.canSkipSourceVerification = false;
      task.progressDetail = '';
      task._resetDownloadRate();
    });
  }

  Future<bool> _confirmQuarkDirectResume(int count) async =>
      await showDialog<bool>(
        context: context,
        useRootNavigator: false,
        builder: (context) => AlertDialog(
          title: Text(appText('直接续传 {0} 项', [count])),
          content: Text(appText('直接续传会保留已下载的数据。新旧文件需为同一版本，否则下载完成后可能无法播放。')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(appText('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(appText('直接续传')),
            ),
          ],
        ),
      ) ==
      true;

  Future<List<_QuarkTaskSnapshot>> _quarkRecoverySnapshots(
    Iterable<DownloadTask> candidates,
  ) async {
    final snapshots = <_QuarkTaskSnapshot>[];
    for (final task in candidates.toList(growable: false)) {
      if (!mounted) break;
      if (!tasks.contains(task) ||
          !_canRecoverQuarkTask(task) ||
          task.pendingAction != null)
        continue;
      final gid = task.gid!;
      try {
        snapshots.add((
          task: task,
          gid: gid,
          info: await engine.quarkRecoveryInfo(gid),
        ));
      } catch (_) {
        // The task can disappear or change state while the match is being prepared.
        continue;
      }
    }
    return snapshots;
  }

  Map<String, QuarkReplacementMatch> _matchQuarkSnapshots(
    List<_QuarkTaskSnapshot> snapshots,
    List<QuarkShareEntry> files,
  ) => matchQuarkReplacementFiles([
    for (final snapshot in snapshots)
      (
        gid: snapshot.gid,
        id: snapshot.info.id,
        name: snapshot.info.name ?? snapshot.task.displayName,
        size: snapshot.info.size,
      ),
  ], files);

  Future<int> _queueQuarkReplacements(
    List<_QuarkTaskSnapshot> snapshots,
    Map<String, QuarkReplacementMatch> matches,
    Set<String> checked,
    String source,
    QuarkShareSession session, {
    bool skipContentVerification = false,
  }) async {
    var queued = 0;
    for (final (:task, :gid, :info) in snapshots) {
      if (!mounted) break;
      final file = matches[gid]?.file;
      if (!checked.contains(gid) ||
          file == null ||
          !tasks.contains(task) ||
          task.gid != gid ||
          task.pendingAction != null)
        continue;
      task.pendingAction = appText('正在继续…');
      try {
        await _submitQuarkRecovery(
          task,
          gid,
          info.revision,
          source,
          session,
          file,
          skipContentVerification: skipContentVerification,
        );
        queued++;
      } catch (_) {
        continue;
      } finally {
        task.pendingAction = null;
      }
    }
    if (mounted && queued > 0) unawaited(persistHistory());
    return queued;
  }

  void _reportQuarkBatch(int queued, int matched, int selected, {required bool direct}) {
    _mobileMessage(appText(
      direct
          ? '已排队直接续传 {0} 项，待处理 {1} 项，提交失败 {2} 项'
          : '已排队校验续传 {0} 项，待处理 {1} 项，提交失败 {2} 项',
      [queued, matched - selected, selected - queued],
    ));
  }

  Future<List<QuarkDownloadFile>?> _resumeMatchingQuarkFiles(
    QuarkSelection selection,
    String source,
  ) async {
    final snapshots = await _quarkRecoverySnapshots(tasks);
    if (!mounted) return null;
    if (snapshots.isEmpty) return selection.files;
    final matches = _matchQuarkSnapshots(
      snapshots,
      selection.files.map((item) => item.entry).toList(),
    );
    final claims = <String, int>{};
    for (final match in matches.values) {
      if (match.file case final file?) {
        claims.update(file.id, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    final rows = <_QuarkMatchRow>[];
    final matchedFiles = <String>{};
    for (final (:task, :gid, info: _) in snapshots) {
      final match = matches[gid];
      if (match == null) continue;
      if (match.file case final file? when claims[file.id] == 1) {
        rows.add((
          gid: gid,
          name: task.displayName,
          file: file,
          sameId: match.kind == QuarkReplacementKind.fileId,
        ));
        matchedFiles.add(file.id);
      }
    }
    if (rows.isEmpty) return selection.files;

    final newFiles = selection.files
        .where((item) => !matchedFiles.contains(item.entry.id))
        .toList();
    final choice = await _confirmQuarkSourceBatch(
      rows,
      newCount: newFiles.length,
    );
    if (choice == null || !mounted) return null;
    final (:ids, :direct) = choice;
    if (direct && !await _confirmQuarkDirectResume(ids.length)) return null;
    final queued = await _queueQuarkReplacements(
      snapshots,
      matches,
      ids,
      source,
      selection.session!,
      skipContentVerification: direct,
    );
    if (!mounted) return null;
    if (ids.isNotEmpty) {
      _reportQuarkBatch(queued, rows.length, ids.length, direct: direct);
      await refresh();
    }
    return newFiles;
  }

  Future<({Set<String> ids, bool direct})?> _confirmQuarkSourceBatch(
    List<_QuarkMatchRow> rows, {
    required int newCount,
  }) {
    final checked = rows.map((row) => row.gid).toSet();
    return showDialog<({Set<String> ids, bool direct})>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(appText('匹配到未完成任务')),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  appText('替换 {0} 项，新增 {1} 项', [checked.length, newCount]),
                ),
                Text(appText('取消勾选会跳过该匹配文件。')),
                const SizedBox(height: 8),
                Flexible(
                  child: SizedBox(
                    height: min(360.0, rows.length * 64.0),
                    child: ListView.builder(
                      itemCount: rows.length,
                      itemBuilder: (_, index) {
                        final row = rows[index];
                        final message = appText(
                          row.sameId ? '文件 ID 一致' : '文件名和大小一致',
                        );
                        final replacement = row.file.name;
                        final title = Text(
                          row.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        );
                        final subtitle = Text(
                          replacement == row.name ? message : '$message\n$replacement',
                        );
                        return CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: title,
                          subtitle: subtitle,
                          value: checked.contains(row.gid),
                          onChanged: (value) => update(() {
                            if (value == true) {
                              checked.add(row.gid);
                            } else {
                              checked.remove(row.gid);
                            }
                          }),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(appText('取消')),
            ),
            TextButton(
              onPressed: checked.isEmpty
                  ? null
                  : () => Navigator.pop(context, (ids: checked, direct: true)),
              child: Text(appText('直接续传')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, (ids: checked, direct: false)),
              child: Text(appText('继续下载')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> toggleTask(
    DownloadTask task, {
    bool refreshAfter = true,
    QuarkRecoveryBatch? quarkRecovery,
  }) async {
    if (_canToggleHls(task)) {
      await _toggleHlsTask(task);
      return;
    }
    if (!canToggleTask(task) || task.pendingAction != null) return;
    if (_canRecoverQuarkTask(task) &&
        shouldRefreshQuarkShare(task.errorMessage)) {
      await _recoverQuarkTask(task, batch: quarkRecovery);
      return;
    }
    final resuming = task.state == 'paused' || task.state == 'error';
    if (resuming &&
        (!await _resumeDownloadAllowed(task) ||
            !mounted ||
            !tasks.contains(task))) {
      return;
    }
    if (task.pendingAction != null) return;
    if (task.state == 'error' &&
        (task.hasDirectVideo ||
            (task.kind == '网页视频' &&
                task.outputPath?.toLowerCase().endsWith('.m3u8') == true)) &&
        (task.hlsManifestReady || task.progress >= 1)) {
      setState(() {
        task.state = 'complete';
        task.errorMessage = null;
        task.processesHls = true;
        _queueHlsDownload(task);
      });
      unawaited(persistHistory());
      return;
    }
    setState(
      () => task.pendingAction = resuming
          ? appText('正在继续...')
          : appText('正在暂停...'),
    );
    try {
      if (resuming) {
        if (!task.hasEngineTask) {
          if (task.source.startsWith('magnet:') ||
              task.source.startsWith('http://') ||
              task.source.startsWith('https://')) {
            await submit(task);
            if (task.hasDirectVideo) return;
            if (!task.hasEngineTask) {
              throw StateError(task.errorMessage ?? task.state);
            }
          } else {
            throw StateError(appText('请重新选择原始 .torrent 文件'));
          }
        } else {
          await engine.resume(task.gid!);
        }
      } else {
        await engine.pause(task.gid!);
      }
      if (mounted) {
        setState(() {
          task.state = resuming ? 'waiting' : 'paused';
          task.pausedForWifi = false;
          task.pendingAction = null;
          task._resetDownloadRate();
        });
      }
      persistHistory();
      if (refreshAfter) await refresh();
    } catch (error) {
      if (mounted) {
        setState(() => task.pendingAction = null);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('操作失败：{0}', [error]))));
      }
    }
  }

  Future<void> runTaskBatch(
    List<DownloadTask> targets,
    Future<void> Function(DownloadTask) action,
  ) async {
    if (batchBusy) return;
    setState(() => batchBusy = true);
    try {
      for (final task in targets) {
        if (!mounted) return;
        if (tasks.contains(task)) {
          await action(task);
        }
      }
    } finally {
      if (mounted) {
        setState(() => batchBusy = false);
        _startQueuedHlsDownloads();
        await refresh();
      }
    }
  }

  Future<void> _runDownloadBatch(
    List<DownloadTask> targets,
    bool running,
  ) async {
    final recovery = QuarkRecoveryBatch(_openQuarkRecoveryShare);
    try {
      await runTaskBatch(targets, (task) async {
        if (canSetTaskRunning(task, running)) {
          await toggleTask(task, refreshAfter: false, quarkRecovery: recovery);
        }
      });
    } finally {
      await recovery.close();
    }
    if (mounted && recovery.resumed + recovery.missing + recovery.failed > 0) {
      _mobileMessage(
        appText('已加入续传 {0} 项，原文件失效 {1} 项，刷新失败 {2} 项', [
              recovery.resumed,
              recovery.missing,
              recovery.failed,
            ]) +
            (recovery.lastError == null ? '' : '\n${recovery.lastError}'),
      );
    }
  }

  bool _canSkipQuarkVerification(DownloadTask task) =>
      task.canSkipSourceVerification &&
      task.pendingAction == null &&
      (task.state == 'waiting' || task.state == 'active');

  Future<void> _skipQuarkVerification(List<DownloadTask> targets) async {
    if (batchBusy || !await _requireDownloadNetwork() || !mounted) return;
    final selected = targets.where(_canSkipQuarkVerification).toList();
    if (selected.isEmpty || !await _confirmQuarkDirectResume(selected.length)) return;
    if (!mounted || batchBusy) return;
    var queued = 0;
    await runTaskBatch(selected, (task) async {
      final gid = task.gid;
      if (gid == null || !_canSkipQuarkVerification(task)) return;
      task.pendingAction = appText('正在继续…');
      try {
        if (await engine.skipQuarkSourceVerification(gid)) {
          _showQuarkQueued(task, gid);
          queued++;
        }
      } catch (error) {
        if (selected.length == 1) _mobileMessage(appText('操作失败：{0}', [error]));
      } finally {
        task.pendingAction = null;
      }
    });
    if (mounted) {
      if (queued > 0) unawaited(persistHistory());
      _reportQuarkBatch(queued, selected.length, selected.length, direct: true);
    }
  }

  bool canSetTaskRunning(DownloadTask task, bool running) =>
      canToggleTask(task) &&
      (task.pendingAction == null || _canToggleHls(task)) &&
      (running
          ? task.queueState == 'paused' || task.queueState == 'error'
          : task.queueState == 'active' || task.queueState == 'waiting');

  void _selectTasks(Iterable<DownloadTask> tasks, {required bool selected}) {
    if (batchBusy) return;
    final selectable = tasks.where(_canRemoveTask).toList();
    if (selectable.isEmpty) return;
    setState(() {
      batchMode = true;
      if (selected) {
        batchSelection.addAll(selectable);
      } else {
        batchSelection.removeAll(selectable);
      }
    });
  }

  Widget buildBatchToolbar(List<DownloadTask> visibleTasks) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final selectable = visibleTasks.where(_canRemoveTask).toList();
    final targets = selectable.where(batchSelection.contains).toList();
    final verifyingTargets = targets.where(_canSkipQuarkVerification).toList();
    final allSelected =
        targets.isNotEmpty && targets.length == selectable.length;
    final resumable = targets
        .where((task) => canSetTaskRunning(task, true))
        .toList();
    final pausable = targets
        .where((task) => canSetTaskRunning(task, false))
        .toList();
    final actions = <({String label, IconData icon, VoidCallback run})>[
      if (resumable.isNotEmpty)
        (
          label: appText('开始下载'),
          icon: Icons.play_arrow_outlined,
          run: () => _runDownloadBatch(resumable, true),
        ),
      if (pausable.isNotEmpty)
        (
          label: appText('暂停'),
          icon: Icons.pause_rounded,
          run: () => _runDownloadBatch(pausable, false),
        ),
      if (verifyingTargets.isNotEmpty)
        (
          label: appText('直接续传'),
          icon: Icons.fast_forward_outlined,
          run: () => _skipQuarkVerification(verifyingTargets),
        ),
    ];
    final inlineActions = actions.length <= 2 ? actions.length : 1;

    return Material(
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                IconButton(
                  tooltip: allSelected ? appText('取消全选') : appText('全选'),
                  onPressed: batchBusy || selectable.isEmpty
                      ? null
                      : () => _selectTasks(selectable, selected: !allSelected),
                  icon: Icon(
                    allSelected
                        ? Icons.deselect_rounded
                        : Icons.select_all_rounded,
                    size: 21,
                  ),
                  color: colors.primary,
                ),
                Expanded(
                  child: Text(
                    appText('已选 {0} 项', [
                      visibleTasks.where(batchSelection.contains).length,
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: colors.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                for (final action in actions.take(inlineActions))
                  IconButton(
                    tooltip: action.label,
                    onPressed: batchBusy ? null : action.run,
                    icon: Icon(action.icon, size: 22),
                  ),
                if (actions.length > inlineActions)
                  PopupMenuButton<VoidCallback>(
                    tooltip: appText('更多操作'),
                    enabled: !batchBusy,
                    icon: const Icon(Icons.more_horiz_rounded, size: 22),
                    position: PopupMenuPosition.under,
                    shape: fileActionMenuShape,
                    color: colors.surface,
                    surfaceTintColor: Colors.transparent,
                    onSelected: (run) => run(),
                    itemBuilder: (_) => [
                      for (final action in actions.skip(inlineActions))
                        fileActionMenuItem(action.run, action.label, action.icon),
                    ],
                  ),
                if (actions.isNotEmpty)
                  SizedBox(
                    height: 20,
                    child: VerticalDivider(width: 1, color: colors.outlineVariant),
                  ),
                IconButton(
                  tooltip: appText('删除'),
                  onPressed: batchBusy || targets.isEmpty
                      ? null
                      : () => confirmRemoveTasks(
                          targets,
                          withFiles: false,
                          batch: true,
                        ),
                  icon: const Icon(Icons.delete_outline_rounded, size: 21),
                  color: colors.error,
                ),
              ],
            ),
          ),
          if (batchBusy) const LinearProgressIndicator(minHeight: 2),
        ],
      ),
    );
  }

  bool _canMergeVideo(DownloadTask task) {
    if (!_hasFinalFile(task) || task.outputMissing) return false;
    final path = task.outputPath!.toLowerCase();
    return path.endsWith('.ts') ||
        (path.endsWith('.m3u8') &&
            (task.hlsManifestReady || task.hasDirectVideo));
  }

  Future<void> _mergeVideo(DownloadTask task) async {
    if (!_canMergeVideo(task) || task.pendingAction != null) return;
    final original = _taskFile(task, task.outputPath!);
    setState(() {
      task.pendingAction = appText('正在合并 MP4…');
      task.mp4Conversion = (fraction: null);
    });
    var merged = false;
    try {
      final output = await mergeDownloadedVideoToMp4(
        original,
        onProgress: (fraction) {
          if (mounted)
            setState(() => task.mp4Conversion = (fraction: fraction));
        },
      );
      task.mp4SourcePath = original.path;
      task.outputPath = output.path;
      task.filename = output.uri.pathSegments.last;
      merged = true;
      try {
        task.progressDetail = formatTransferBytes(await output.length());
      } on FileSystemException {
        task.progressDetail = '';
      }
      if (task.saveToPublicDownloads == true) {
        task.savedToPublicDownloads = false;
        task.publicSaveFailed = false;
      }
      await persistHistory();
      if (mounted) _mobileMessage(appText('已合并成 MP4，原视频已保留'));
    } on FormatException catch (error) {
      if (mounted) _mobileMessage(error.message);
    } on FileSystemException {
      if (mounted) _mobileMessage(appText('无法合并为 MP4，请检查下载目录和剩余空间'));
    } finally {
      task.pendingAction = null;
      task.mp4Conversion = null;
      if (mounted) setState(() {});
    }
    if (!merged || !mounted) return;
    if (task.needsPublicSave) {
      await _savePublicDownload(task);
    } else if (_writesDirectlyToPublic(task.downloadDirectory)) {
      try {
        await androidDownloads.invokeMethod<void>('indexPublicDownloads', {
          'paths': [task.outputPath],
        });
      } on PlatformException {
        // The MP4 is already saved in the download folder.
      }
    }
  }

  bool _canManageCompletedTask(DownloadTask task) =>
      _hasFinalFile(task) &&
      !task.outputMissing &&
      task.queueState == 'complete' &&
      task.pendingAction == null &&
      !_startingPlayback.contains(task);

  Future<void> _renameCompletedTask(DownloadTask task) async {
    if (!_canManageCompletedTask(task)) return;
    final file = _taskFile(task, task.outputPath!).absolute;
    final fileName = file.uri.pathSegments.last;
    final dot = task.isTorrent ? -1 : fileName.lastIndexOf('.');
    final name = task.isTorrent
        ? task.displayName
        : dot > 0
        ? fileName.substring(0, dot)
        : fileName;
    final next = await showStorageRenameDialog(
      context,
      name,
      extension: dot > 0 ? fileName.substring(dot) : '',
      description: task.isTorrent ? appText('种子任务仅修改列表名称') : null,
    );
    if (next == null ||
        next == (task.isTorrent ? task.displayName : fileName) ||
        !mounted ||
        !tasks.contains(task) ||
        !_canManageCompletedTask(task)) {
      return;
    }
    setState(() => task.pendingAction = appText('正在重命名…'));
    final old = (task.filename, task.outputPath, task.originalOutputPath);
    final operations = StorageFileOperations(file.parent);
    FileSystemEntity? renamed;
    try {
      if (!task.isTorrent) {
        renamed = await operations.rename(file, next);
        task.originalOutputPath ??= task.outputPath;
        task.outputPath = renamed.path;
      }
      task.filename = next;
      try {
        await persistHistory(requireWrite: true);
      } catch (_) {
        final restored =
            renamed == null ||
            await operations
                .rename(renamed, fileName)
                .then((_) => true, onError: (Object _) => false);
        if (restored) {
          task
            ..filename = old.$1
            ..outputPath = old.$2
            ..originalOutputPath = old.$3;
        }
        await persistHistory();
        if (mounted) {
          _mobileMessage(
            appText(restored ? '无法保存新名称，已恢复原名' : '任务历史保存失败，请检查本地数据目录'),
          );
        }
        return;
      }
      if (renamed != null && _writesDirectlyToPublic(task.downloadDirectory)) {
        try {
          await androidDownloads.invokeMethod<void>('indexPublicDownloads', {
            'paths': [renamed.path],
          });
        } on PlatformException {
          // The file is already present under its new name.
        } on MissingPluginException {
          // Desktop tests do not have the Android bridge.
        }
      }
    } on FileSystemException catch (error) {
      if (mounted) {
        final duplicate = appText('目标位置已有同名项目');
        _mobileMessage(
          error.message == duplicate ? duplicate : appText('无法重命名下载文件'),
        );
      }
    } finally {
      task.pendingAction = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _addCompletedTaskToQuickTransfer(DownloadTask task) async {
    if (!_canManageCompletedTask(task)) return;
    final file = _taskFile(task, task.outputPath!).absolute;
    final available = await file.exists().onError<FileSystemException>(
      (_, _) => false,
    );
    if (!mounted || !tasks.contains(task) || !_canManageCompletedTask(task)) {
      return;
    }
    if (!available) {
      _mobileMessage(appText('找不到下载文件，可能已移动或删除'));
      return;
    }
    _quickTransferDownloads.add(task);
    _showQuickTransferAdded(context);
  }

  void _addStorageFilesToQuickTransfer(
    BuildContext origin,
    List<String> files,
  ) {
    _quickTransferFiles.addAll(files);
    _showQuickTransferAdded(origin);
  }

  void _showQuickTransferAdded(BuildContext origin) {
    _mobileMessage(
      appText('已添加到快传发送清单'),
      action: SnackBarAction(
        label: appText('去发送'),
        onPressed: () {
          if (!mounted ||
              !origin.mounted ||
              ModalRoute.of(origin)?.isCurrent != true) {
            return;
          }
          Navigator.of(origin).push<void>(
            MaterialPageRoute(
              builder: (_) => QuickTransferPage(
                startInSendMode: true,
                takeDownloads: _takeQuickTransferDownloads,
              ),
            ),
          );
        },
      ),
    );
  }

  Future<List<Map<String, Object?>>> _takeQuickTransferDownloads() async {
    final selected = _quickTransferDownloads.toList();
    _quickTransferDownloads.clear();
    final files = _quickTransferFiles.toList();
    _quickTransferFiles.clear();
    final entries = <Map<String, Object?>>[];
    var unavailable = false;
    for (final source in files) {
      if (Uri.tryParse(source)?.scheme == 'content') {
        entries.add({'uri': source});
      } else {
        final file = File(source).absolute;
        if (await file.exists().onError<FileSystemException>((_, _) => false)) {
          entries.add({'path': file.path});
        } else {
          unavailable = true;
        }
      }
    }
    for (final task in selected) {
      if (!tasks.contains(task) || !_hasFinalFile(task)) continue;
      final file = _taskFile(task, task.outputPath!).absolute;
      if (!await file.exists().onError<FileSystemException>((_, _) => false)) {
        unavailable = true;
        continue;
      }
      try {
        if (task.isTorrent && task.gid != null) {
          final files = (await _torrentFiles(task)).toSet();
          if (files.length > 1) {
            final directory = Directory(
              task.downloadDirectory ?? settings.directory,
            ).absolute.path;
            final includes = StorageEntryChange(directory, null, folder: true);
            if (files.every((path) => includes.apply(path) == null)) {
              entries.add({'path': directory, 'files': files.toList()});
            } else {
              entries.addAll(files.map((path) => {'path': path}));
            }
            continue;
          }
        }
        final playlist = await OfflineHlsVideo.open(file);
        if (playlist != null) {
          entries.add({
            'path': file.parent.path,
            'files': (await playlist.files()).map((part) => part.path).toList(),
          });
          continue;
        }
      } on Exception {
        unavailable = true;
        continue;
      }
      entries.add({'path': file.path});
    }
    if (mounted && unavailable) {
      _mobileMessage(appText('无法读取所选文件，请重新选择'));
    }
    return entries;
  }

  Future<void> showTaskMenu(
    DownloadTask task,
    Offset anchor, {
    _TorrentFile? file,
  }) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final point = overlay.globalToLocal(anchor);
    final position = RelativeRect.fromSize(point & Size.zero, overlay.size);
    final available = task.pendingAction == null;
    final canRemove = !batchBusy && _canRemoveTask(task);
    final completed = file?.isComplete ?? _hasFinalFile(task);
    final playable = showsTaskPlayback(task, file);
    final canPlay = file == null
        ? _canPlayTask(task)
        : _canPlayTorrentFile(task, file);
    final http = task.gid?.startsWith('http-') == true;
    PopupMenuItem<String> item(
      String action,
      String label,
      IconData icon, {
      bool enabled = true,
    }) => fileActionMenuItem(action, label, icon, enabled: enabled);
    final action = await showMenu<String>(
      context: context,
      position: position,
      color: Theme.of(context).colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: fileActionMenuShape,
      items: [
        if (playable)
          item(
            'play',
            _startingPlayback.contains(task)
                ? appText('等待播放…')
                : completed
                ? appText('播放视频')
                : appText('边下边看'),
            Icons.play_circle_outline,
            enabled: canPlay,
          ),
        if (playable)
          item('cast', appText('投屏到电视'), Icons.cast, enabled: canPlay),
        if (file == null && Platform.isAndroid && _canMergeVideo(task))
          item(
            'mergeMp4',
            appText('合并成 MP4'),
            Icons.video_file_outlined,
            enabled: available,
          ),
        if (canToggleTask(task))
          item(
            'toggle',
            taskActionLabel(task),
            task.queueState == 'error' || task.queueState == 'paused'
                ? Icons.play_arrow
                : Icons.pause,
            enabled: !batchBusy && (available || _canToggleHls(task)),
          ),
        if (file == null && _canRecoverQuarkTask(task))
          item(
            'refreshQuark',
            appText('刷新凭证并继续'),
            Icons.refresh,
            enabled: !batchBusy && available,
          ),
        if (file == null && _canSkipQuarkVerification(task))
          item(
            'skipQuarkVerification',
            appText('直接续传'),
            Icons.fast_forward_outlined,
            enabled: !batchBusy,
          ),
        item(
          'folder',
          appText('打开下载文件夹'),
          Icons.folder_open_outlined,
          enabled: completed && (Platform.isWindows || Platform.isAndroid),
        ),
        if (completed) item('details', appText('查看文件详情'), Icons.info_outline),
        if (completed && task.queueState == 'complete') ...[
          if (file == null)
            item(
              'rename',
              appText('重命名'),
              Icons.edit_outlined,
              enabled: _canManageCompletedTask(task),
            ),
          item(
            'quickTransfer',
            appText('添加到快传'),
            Icons.bolt_rounded,
            enabled: file == null ? _canManageCompletedTask(task) : available,
          ),
        ],
        if (task.publicSaveFailed)
          item(
            'savePublic',
            appText('重试保存到{0}', [task.externalDestination]),
            Icons.download_outlined,
            enabled: available,
          ),
        item(
          'copy',
          appText('复制下载链接'),
          Icons.link,
          enabled: task.downloadLink != null,
        ),
        if (http) ...[
          const PopupMenuDivider(),
          item('diagnostics', appText('下载诊断'), Icons.monitor_heart_outlined),
          if (canToggleTask(task) && task.state != 'complete')
            item(
              'connections',
              appText('调整连接数'),
              Icons.tune,
              enabled: available,
            ),
        ],
        const PopupMenuDivider(),
        item(
          'remove',
          appText('移除任务'),
          Icons.delete_outline,
          enabled: canRemove,
        ),
        item('delete', appText('删除任务和文件'), Icons.close, enabled: canRemove),
      ],
    );
    if (!mounted || !tasks.contains(task)) return;
    switch (action) {
      case 'play':
        if (file == null) {
          await playTask(task);
        } else {
          await _openTorrentVideo(task, file);
        }
      case 'cast':
        if (file == null) {
          await playTask(task, cast: true);
        } else {
          await _openTorrentVideo(task, file, cast: true);
        }
      case 'mergeMp4':
        await _mergeVideo(task);
      case 'toggle':
        if (!batchBusy) await toggleTask(task);
      case 'refreshQuark':
        if (!batchBusy) await _recoverQuarkTask(task);
      case 'skipQuarkVerification':
        await _skipQuarkVerification([task]);
      case 'folder':
        await _openTaskFolder(task, file);
      case 'details':
        await _showTaskFileDetails(task, file);
      case 'rename':
        await _renameCompletedTask(task);
      case 'quickTransfer':
        if (file == null) {
          await _addCompletedTaskToQuickTransfer(task);
        } else {
          final path = _taskFile(task, file.path).absolute;
          final exists = await path.exists().onError<FileSystemException>(
            (_, _) => false,
          );
          if (!mounted || !tasks.contains(task)) return;
          if (exists) {
            _addStorageFilesToQuickTransfer(context, [path.path]);
          } else {
            _mobileMessage(appText('找不到下载文件，可能已移动或删除'));
          }
        }
      case 'savePublic':
        await _savePublicDownload(task);
      case 'copy':
        await copyTaskLink(task);
      case 'diagnostics':
        await showTaskDiagnostics(task);
      case 'connections':
        final count = await showMenu<int>(
          context: context,
          position: position,
          color: Theme.of(context).colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: fileActionMenuShape,
          items: [
            for (final count in DownloadSettings.connectionPresets)
              fileActionMenuItem(
                count,
                appText('{0} 个连接', [count]),
                Icons.lan_outlined,
                selected: task.connections == count,
              ),
          ],
        );
        if (count != null &&
            mounted &&
            tasks.contains(task) &&
            task.pendingAction == null) {
          await changeTaskConnections(task, count);
        }
      case 'remove':
      case 'delete':
        if (_canRemoveTask(task)) {
          await confirmRemoveTask(task, withFiles: action == 'delete');
        }
    }
  }

  static const _downloadRowIconSize = 38.0;
  static const _downloadRowIconGap = 8.0;
  static const _downloadRowPadding = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 6,
  );
  static const _downloadRowTitleStyle = TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.w600,
    height: 1.2,
  );

  Widget buildTaskRow(DownloadTask task, {_TorrentFile? file}) {
    final colors = Theme.of(context).colorScheme;
    final muted = colors.onSurfaceVariant;
    final selected = batchMode && batchSelection.contains(task);
    final canSelect = !batchBusy && _canRemoveTask(task);
    final bt = task.isTorrent && file == null;
    final complete = file?.isComplete ?? (task.queueState == 'complete');
    final playable = showsTaskPlayback(task, file);
    final canPlay =
        playable &&
        (file == null ? _canPlayTask(task) : _canPlayTorrentFile(task, file));
    final title = file?.name ?? task.displayName;
    final status = file != null && complete ? appText('已完成') : task.statusLabel;
    final speed = file == null ? task.speed : task._speedForTorrentFile(file);
    final transfer = file == null
        ? task.progressDetail.split(' · ').first
        : complete
        ? formatTransferBytes(file.length)
        : '';
    final amounts = file == null
        ? task.downloadAmounts
        : complete
        ? null
        : '${formatTransferBytes(file.completed)}/${formatTransferBytes(file.length)}'
              .replaceAll(' ', '');
    final conversion = file == null ? task.mp4Conversion : null;
    final conversionPercent = switch (conversion?.fraction) {
      final double fraction => '${DownloadTask._formatPercent(fraction)}%',
      null => null,
    };
    final detailStyle = TextStyle(
      fontSize: 12,
      height: 1.2,
      color: task.state == 'error' ? colors.error : muted,
    );
    return Material(
      color: selected ? colors.primaryContainer : colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: batchMode
            ? (canSelect
                  ? () => _selectTasks([task], selected: !selected)
                  : null)
            : canPlay
            ? () =>
                  file == null ? playTask(task) : _openTorrentVideo(task, file)
            : !playable && complete && task.pendingAction == null
            ? () => file == null
                  ? openTaskFile(task)
                  : _openDownloadFile(_taskFile(task, file.path).path)
            : null,
        onLongPress: canSelect
            ? () => _selectTasks([task], selected: true)
            : null,
        onDoubleTap:
            !batchMode &&
                !batchBusy &&
                canToggleTask(task) &&
                task.state != 'error'
            ? () => toggleTask(task)
            : null,
        onSecondaryTapDown: batchMode
            ? null
            : (details) => showTaskMenu(task, details.globalPosition, file: file),
        child: Padding(
          padding: _downloadRowPadding,
          child: Row(
            children: [
              if (batchMode)
                Checkbox(
                  semanticLabel: appText('选择 {0}', [title]),
                  value: selected,
                  onChanged: canSelect
                      ? (checked) => _selectTasks([task], selected: checked == true)
                      : null,
                ),
              Container(
                width: _downloadRowIconSize,
                height: _downloadRowIconSize,
                decoration: BoxDecoration(
                  color: bt
                      ? colors.secondaryContainer
                      : colors.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: bt
                    ? Text(
                        'BT',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colors.onSecondaryContainer,
                        ),
                      )
                    : Icon(
                        file == null
                            ? task.fileIcon
                            : DownloadTask._iconForFormat(
                                DownloadTask._formatForName(file.name),
                              ),
                        color: colors.primary,
                        size: 20,
                      ),
              ),
              const SizedBox(width: _downloadRowIconGap),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: file?.path ?? title,
                      triggerMode: TooltipTriggerMode.manual,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _downloadRowTitleStyle,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Tooltip(
                      triggerMode: TooltipTriggerMode.manual,
                      message: [
                        status,
                        task.engineLabel,
                        if (conversionPercent != null) conversionPercent,
                        if (amounts != null) amounts,
                        if (speed.isNotEmpty) speed,
                        if (task.progressDetail.isNotEmpty) task.progressDetail,
                      ].join(' · '),
                      child: conversion != null
                          ? _downloadMetricsRow([
                              (status, 8),
                              (conversionPercent ?? '', 3),
                            ], detailStyle)
                          : amounts == null
                          ? Text(
                              [
                                status,
                                if (transfer.isNotEmpty) transfer,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            )
                          : _downloadMetricsRow(
                              [
                                (amounts, 11),
                                (
                                  file != null && speed.isEmpty
                                      ? status
                                      : speed,
                                  5,
                                ),
                              ],
                              detailStyle,
                              alignLastEnd: true,
                            ),
                    ),
                    if (conversion != null || !complete) ...[
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        value: conversion != null
                            ? conversion.fraction
                            : file != null
                            ? file.progress
                            : task.state == 'complete' &&
                                  task.queueState == 'active' &&
                                  !task.hlsDownloading &&
                                  task.progress < 1
                            ? null
                            : task.progress.clamp(0.0, 1.0),
                        semanticsLabel: conversion == null
                            ? null
                            : task.statusLabel,
                        semanticsValue: conversionPercent,
                        minHeight: 3,
                        borderRadius: BorderRadius.circular(4),
                        backgroundColor: colors.surfaceContainerHighest,
                      ),
                    ],
                  ],
                ),
              ),
              if (!batchMode) ...[
                const SizedBox(width: 2),
                SizedBox(
                  width: 36,
                  height: 44,
                  child: Builder(
                    builder: (buttonContext) => IconButton(
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      tooltip: appText('更多操作'),
                      icon: Icon(
                        Icons.more_vert_rounded,
                        color: muted,
                        size: 18,
                      ),
                      onPressed: () {
                        final button =
                            buttonContext.findRenderObject()! as RenderBox;
                        showTaskMenu(
                          task,
                          button.localToGlobal(Offset(0, button.size.height)),
                          file: file,
                        );
                      },
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void openTaskList() {
    _closeSubpage();
    unawaited(_readDownloadStorage());
    unawaited(_refreshCompletedAvailability());
    if (!_pendingRestored || _needsDownloadPolling) unawaited(refresh());
  }

  void _openSubpage(_DownloadPage page) {
    final entry = LocalHistoryEntry(
      impliesAppBarDismissal: false,
      onRemove: () {
        _subpage = null;
        if (mounted && _page != _DownloadPage.tasks) {
          setState(() => _page = _DownloadPage.tasks);
        }
      },
    );
    if (ModalRoute.of(context) case final route?) {
      _subpage = entry;
      route.addLocalHistoryEntry(entry);
    }
    setState(() {
      _resetTaskControls();
      _page = page;
    });
  }

  void _closeSubpage() {
    _subpage?.remove();
    if (_page != _DownloadPage.tasks) {
      setState(() => _page = _DownloadPage.tasks);
    }
  }

  void _returnToTasks() {
    _page = _DownloadPage.tasks;
    _subpage?.remove();
    _resetTaskControls();
  }

  void _resetTaskControls() {
    batchMode = false;
    batchSelection.clear();
    _showTaskSearch = false;
    _taskFormat = null;
    _taskSource = null;
    _taskStatus = null;
    taskSearchController.clear();
    _collapsedSearchFolders.clear();
  }

  Widget _downloadHeader(bool hasTasks) {
    final inTasks = _page == _DownloadPage.tasks;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
      child: Row(
        children: [
          if (!inTasks || widget.onBack != null)
            IconButton(
              tooltip: inTasks ? appText('返回网页') : appText('返回下载'),
              onPressed: inTasks ? widget.onBack : _closeSubpage,
              icon: const Icon(Icons.arrow_back_rounded),
            )
          else
            const SizedBox(width: 48),
          Expanded(
            child: Text(
              switch (_page) {
                _DownloadPage.tasks => appText('下载'),
                _DownloadPage.settings => appText('下载设置'),
              },
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          if (inTasks)
            IconButton(
              tooltip: batchMode ? appText('完成编辑') : appText('编辑下载任务'),
              icon: Icon(batchMode ? Icons.check_rounded : Icons.edit_outlined),
              onPressed: batchBusy || (!batchMode && !hasTasks)
                  ? null
                  : () => setState(() {
                      batchMode = !batchMode;
                      batchSelection.clear();
                    }),
            )
          else
            const SizedBox(width: 48),
        ],
      ),
    );
  }

  Widget _downloadActions() {
    final theme = Theme.of(context);
    Widget action(IconData icon, String label, VoidCallback onPressed) =>
        Expanded(
          child: TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 8),
              minimumSize: const Size(0, 56),
            ),
            onPressed: onPressed,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 24),
                const SizedBox(height: 4),
                Text(label, textAlign: TextAlign.center),
              ],
            ),
          ),
        );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(8, 4, 8, 9),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    action(Icons.add_rounded, appText('新建下载'), newTask),
                    action(
                      Icons.history_rounded,
                      appText('历史下载'),
                      _openDownloadLinkHistory,
                    ),
                    action(
                      Icons.upload_file_outlined,
                      appText('打开种子'),
                      pickTorrent,
                    ),
                    action(
                      Icons.play_circle_outline,
                      appText('本地播放'),
                      _showLocalVideos,
                    ),
                    action(
                      Icons.settings_outlined,
                      appText('下载设置'),
                      () => _openSubpage(_DownloadPage.settings),
                    ),
                  ],
                ),
                if (_downloadStorage case final volume?)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      appText('可用 {0} / 共 {1}', [
                        formatTransferBytes(volume.free),
                        formatTransferBytes(volume.total),
                      ]),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _taskFilter(
    String label,
    String? selectedValue,
    Map<String, ({String label, IconData icon})> options,
    ValueChanged<String?> onSelect,
  ) {
    final colors = Theme.of(context).colorScheme;
    final itemStyle = MenuItemButton.styleFrom(
      minimumSize: const Size(0, fileActionMenuItemHeight),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: fileActionMenuTextStyle,
    );
    Widget item(String? value, String title, IconData icon) {
      final selected = value == selectedValue;
      return MenuItemButton(
        style: itemStyle,
        leadingIcon: Icon(icon, size: fileActionMenuIconSize),
        trailingIcon: SizedBox.square(
          dimension: fileActionMenuIconSize,
          child: selected
              ? Icon(
                  Icons.check_rounded,
                  size: fileActionMenuIconSize,
                  color: colors.primary,
                )
              : null,
        ),
        onPressed: () => setState(() => onSelect(value)),
        child: Semantics(selected: selected, child: Text(title)),
      );
    }

    return MenuAnchor(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(colors.surface),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: const WidgetStatePropertyAll(fileActionMenuShape),
      ),
      menuChildren: [
        item(null, appText('全部{0}', [label]), Icons.filter_list_rounded),
        for (final option in options.entries)
          item(option.key, option.value.label, option.value.icon),
      ],
      builder: (context, controller, _) => TextButton(
        onPressed: options.isEmpty && selectedValue == null
            ? null
            : () => controller.isOpen ? controller.close() : controller.open(),
        style: TextButton.styleFrom(
          backgroundColor: selectedValue == null
              ? colors.surfaceContainerLow
              : colors.primaryContainer,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          minimumSize: const Size(0, 40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              selectedValue == null
                  ? label
                  : options[selectedValue]?.label ?? selectedValue,
            ),
            const Icon(Icons.arrow_drop_down_rounded, size: 18),
          ],
        ),
      ),
    );
  }

  Widget _allTasksAction() {
    final active = tasks
        .where((task) => canSetTaskRunning(task, false))
        .toList();
    final paused = tasks
        .where(
          (task) =>
              task.queueState == 'paused' && canSetTaskRunning(task, true),
        )
        .toList();
    final resume = active.isEmpty && paused.isNotEmpty;
    final targets = resume ? paused : active;
    return TextButton(
      onPressed: targets.isEmpty || batchBusy
          ? null
          : () => _runDownloadBatch(targets, resume),
      child: Text(resume ? appText('全部继续') : appText('全部暂停')),
    );
  }

  Widget _taskFilters() {
    final formats = {
      for (final task in tasks)
        task.fileFormat: (label: appText(task.fileFormat), icon: task.fileIcon),
    };
    final sources = {
      for (final task in tasks)
        task.sourceLabel: (
          label: appText(task.sourceLabel),
          icon: switch (task.sourceLabel) {
            '磁力 / BT' => Icons.hub_outlined,
            'HTTP 文件' => Icons.link_rounded,
            'DASH 视频' || '网页视频' => Icons.video_file_outlined,
            _ => Icons.cloud_download_outlined,
          },
        ),
    };
    final states = {
      'active',
      'waiting',
      'paused',
      'error',
      'complete',
      for (final task in tasks) task.queueState,
    };
    final statuses = {
      for (final state in states)
        state: (
          label: appText(DownloadTask._stateLabels[state] ?? state),
          icon: switch (state) {
            'active' => Icons.downloading_rounded,
            'waiting' => Icons.schedule_rounded,
            'paused' => Icons.pause_circle_outline_rounded,
            'error' => Icons.error_outline_rounded,
            'complete' => Icons.check_circle_outline_rounded,
            'removed' => Icons.remove_circle_outline_rounded,
            _ => Icons.info_outline_rounded,
          },
        ),
    };
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _taskFilter(
                appText('格式'),
                _taskFormat,
                formats,
                (value) => _taskFormat = value,
              ),
              _taskFilter(
                appText('来源'),
                _taskSource,
                sources,
                (value) => _taskSource = value,
              ),
              _taskFilter(
                appText('状态'),
                _taskStatus,
                statuses,
                (value) => _taskStatus = value,
              ),
            ],
          ),
          _allTasksAction(),
        ],
      ),
    );
  }

  String _taskDateLabel(DateTime today, int? milliseconds) {
    if (milliseconds == null) return appText('较早的任务');
    final timestamp = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    final day = DateTime(timestamp.year, timestamp.month, timestamp.day);
    if (day == today) return appText('今天');
    if (day == DateTime(today.year, today.month, today.day - 1))
      return appText('昨天');
    return appText('{0}年{1}月{2}日', [day.year, day.month, day.day]);
  }

  List<String> _torrentFolders(DownloadTask task, _TorrentFile file) {
    final directory = task.downloadDirectory;
    if (directory == null) return const [];
    final base = Directory(directory).absolute.uri.normalizePath();
    final parent = _taskFile(
      task,
      file.path,
    ).absolute.parent.uri.normalizePath();
    if (!parent.toString().startsWith(base.toString())) return const [];
    return parent.pathSegments
        .skip(base.pathSegments.length - 1)
        .where((part) => part.isNotEmpty)
        .toList();
  }

  List<_TorrentFile> _visibleTorrentFiles(DownloadTask task) {
    final search = taskSearchController.text.trim().toLowerCase();
    final matchesTask =
        task.displayName.toLowerCase().contains(search) ||
        (task.downloadLink?.toLowerCase().contains(search) ?? false);
    return [
      for (final file in task._torrentFileEntries ?? const <_TorrentFile>[])
        if ((_taskFormat == null ||
                DownloadTask._formatForName(file.name) == _taskFormat) &&
            (matchesTask ||
                file.name.toLowerCase().contains(search) ||
                _torrentFolders(
                  task,
                  file,
                ).any((name) => name.toLowerCase().contains(search))))
          file,
    ];
  }

  List<Object> _groupCompletedTasks(Iterable<DownloadTask> completed) {
    final rows = <Object>[];
    final folders = <String, _CompletedDownloadFolder>{};

    void addInFolders(
      DownloadTask task,
      Object row,
      List<String?> path,
      List<String> names,
    ) {
      var children = rows;
      for (final name in names) {
        path.add(name);
        final id = jsonEncode(path);
        final folder = folders.putIfAbsent(id, () {
          final folder = _CompletedDownloadFolder(id, name);
          children.add(folder);
          return folder;
        });
        if (!folder.tasks.contains(task)) folder.tasks.add(task);
        folder.fileCount++;
        children = folder.children;
      }
      children.add(row);
    }

    for (final task in completed) {
      if (task._torrentFileEntries?.isNotEmpty == true) {
        for (final file in _visibleTorrentFiles(task)) {
          addInFolders(
            task,
            (task: task, file: file),
            ['bt', task.recordId],
            _torrentFolders(task, file),
          );
        }
      } else if (task._cloudLocation case final location?) {
        addInFolders(task, task, [
          task.kind,
          task.source,
          Directory(
            location.baseDirectory,
          ).absolute.uri.normalizePath().toString(),
          task.externalFolder.relative,
          task.externalFolder.treeUri,
        ], location.folders);
      } else {
        rows.add(task);
      }
    }
    return rows;
  }

  Widget _buildCompletedFolderRow(
    _CompletedDownloadFolder folder, {
    required bool expanded,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    final selectable = folder.tasks.where(_canRemoveTask).toList();
    final selected = selectable.where(batchSelection.contains).length;
    final allSelected = selected > 0 && selected == selectable.length;
    final canSelect = !batchBusy && selectable.isNotEmpty;
    return Material(
      color: selected > 0 ? colors.primaryContainer : colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        onLongPress: canSelect
            ? () => _selectTasks(selectable, selected: true)
            : null,
        child: Padding(
          padding: _downloadRowPadding,
          child: Row(
            children: [
              if (batchMode)
                Checkbox(
                  semanticLabel: appText('选择 {0}', [folder.name]),
                  tristate: true,
                  value: allSelected
                      ? true
                      : selected == 0
                      ? false
                      : null,
                  onChanged: canSelect
                      ? (_) => _selectTasks(selectable, selected: !allSelected)
                      : null,
                ),
              Container(
                width: _downloadRowIconSize,
                height: _downloadRowIconSize,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: colors.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  expanded ? Icons.folder_open_rounded : Icons.folder_rounded,
                  color: colors.onSecondaryContainer,
                  size: 20,
                ),
              ),
              const SizedBox(width: _downloadRowIconGap),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: folder.name,
                      triggerMode: TooltipTriggerMode.manual,
                      child: Text(
                        folder.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _downloadRowTitleStyle,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      appText('{0} 个文件', [folder.fileCount]),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.2,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                expanded
                    ? Icons.expand_less_rounded
                    : Icons.chevron_right_rounded,
                color: colors.onSurfaceVariant,
                size: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _taskList(List<DownloadTask> visibleTasks) {
    if (visibleTasks.isEmpty) {
      final filtered =
          taskSearchController.text.trim().isNotEmpty ||
          _taskFormat != null ||
          _taskSource != null ||
          _taskStatus != null;
      final theme = Theme.of(context);
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.downloading_rounded,
                color: theme.colorScheme.primary,
                size: 40,
              ),
              const SizedBox(height: 12),
              Text(
                filtered ? appText('没有匹配的下载任务') : appText('暂无下载任务'),
                style: theme.textTheme.titleMedium,
              ),
            ],
          ),
        ),
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final searching = taskSearchController.text.trim().isNotEmpty;
    final toggledFolders = searching
        ? _collapsedSearchFolders
        : _expandedDownloadFolders;
    final rows = <({Object value, int depth})>[];
    final unfinished = <DownloadTask>[];
    final finished = <DownloadTask>[];
    for (final task in visibleTasks) {
      (task.queueState == 'complete' ? finished : unfinished).add(task);
    }

    bool isExpanded(_CompletedDownloadFolder folder) =>
        toggledFolders.contains(folder.id) != searching;

    void addRow(Object value, [int depth = 0]) {
      rows.add((value: value, depth: depth));
      if (value is _CompletedDownloadFolder && isExpanded(value)) {
        for (final child in value.children) {
          addRow(child, depth + 1);
        }
      }
    }

    void addDatedRows(
      Iterable<Object> group,
      int? Function(DownloadTask) timestamp,
    ) {
      String? previous;
      for (final row in group) {
        final task = switch (row) {
          final _CompletedDownloadFolder folder => folder.tasks.first,
          final _TorrentFileRow file => file.task,
          _ => row as DownloadTask,
        };
        final label = _taskDateLabel(today, timestamp(task));
        if (label != previous) {
          addRow((title: label, section: false));
          previous = label;
        }
        addRow(row);
      }
    }

    final mixed = unfinished.isNotEmpty && finished.isNotEmpty;
    if (unfinished.isNotEmpty) {
      if (mixed) addRow((title: appText('未完成'), section: true));
      addDatedRows([
        for (final task in unfinished)
          if (task._torrentFileEntries?.isNotEmpty == true)
            for (final file in _visibleTorrentFiles(task))
              (task: task, file: file)
          else
            task,
      ], (task) => task.createdAt);
    }
    if (finished.isNotEmpty) {
      if (mixed) addRow((title: appText('已下载'), section: true));
      final indexed = finished.indexed.toList()
        ..sort((a, b) {
          final date = (b.$2.completedAt ?? b.$2.createdAt ?? 0).compareTo(
            a.$2.completedAt ?? a.$2.createdAt ?? 0,
          );
          return date == 0 ? b.$1.compareTo(a.$1) : date;
        });
      addDatedRows(
        _groupCompletedTasks(indexed.map((entry) => entry.$2)),
        (task) => task.completedAt ?? task.createdAt,
      );
    }
    return ListView.builder(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        final Widget child;
        switch (row.value) {
          case final DownloadTask task:
            child = buildTaskRow(task);
          case final _TorrentFileRow entry:
            child = buildTaskRow(entry.task, file: entry.file);
          case final _CompletedDownloadFolder folder:
            child = _buildCompletedFolderRow(
              folder,
              expanded: isExpanded(folder),
              onTap: () => setState(() {
                if (!toggledFolders.remove(folder.id))
                  toggledFolders.add(folder.id);
              }),
            );
          case final ({String title, bool section}) heading:
            final theme = Theme.of(context);
            return Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 3),
              child: Text(
                heading.title,
                style: heading.section
                    ? theme.textTheme.titleSmall
                    : theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
              ),
            );
          default:
            throw StateError('Unknown download task row');
        }
        return Padding(
          padding: EdgeInsetsDirectional.only(
            start: min(row.depth, 3) * 12.0,
            bottom: 4,
          ),
          child: child,
        );
      },
    );
  }

  Widget _downloadTasks(List<DownloadTask> visibleTasks) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final totalSpeed = tasks.fold<int>(
      0,
      (total, task) => task.isDownloading && !task.checkingLocalFiles
          ? total + task.downloadBytesPerSecond
          : total,
    );
    final running = tasks.where((task) => task.isDownloading).length;
    final completed = tasks
        .where((task) => task.queueState == 'complete')
        .length;
    final speedLabel = '${formatTransferBytes(totalSpeed)}/s';
    final runningLabel = appText('{0} 项下载中', [running]);
    final completedLabel = appText('{0} 项已完成', [completed]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(13, 5, 4, 5),
            child: Row(
              children: [
                Icon(Icons.speed_rounded, color: colors.primary, size: 21),
                const SizedBox(width: 9),
                Expanded(
                  child: Tooltip(
                    message: '$speedLabel · $runningLabel · $completedLabel',
                    child: _downloadMetricsRow([
                      (speedLabel, 4),
                      (runningLabel, 4),
                      (completedLabel, 4),
                    ], theme.textTheme.titleSmall?.copyWith(fontSize: 13)),
                  ),
                ),
                IconButton(
                  tooltip: _showTaskSearch
                      ? appText('关闭搜索')
                      : appText('搜索下载任务'),
                  icon: Icon(
                    _showTaskSearch
                        ? Icons.close_rounded
                        : Icons.search_rounded,
                  ),
                  onPressed: () => setState(() {
                    _showTaskSearch = !_showTaskSearch;
                    if (!_showTaskSearch) {
                      taskSearchController.clear();
                      _collapsedSearchFolders.clear();
                    }
                  }),
                ),
              ],
            ),
          ),
        ),
        if (_showTaskSearch) ...[
          const SizedBox(height: 8),
          TextField(
            controller: taskSearchController,
            autofocus: true,
            onChanged: (_) => setState(_collapsedSearchFolders.clear),
            decoration: InputDecoration(
              isDense: true,
              hintText: appText('搜索任务名称或链接'),
              prefixIcon: Icon(Icons.search_rounded, size: 18),
            ),
          ),
        ],
        const SizedBox(height: 8),
        _taskFilters(),
        if (batchMode) ...[
          const SizedBox(height: 6),
          buildBatchToolbar(visibleTasks),
        ],
        if (historyError case final message?)
          Text(appText(message), style: TextStyle(color: colors.error)),
        Expanded(child: _taskList(visibleTasks)),
      ],
    );
  }

  Widget _downloadMetricsRow(
    List<(String, int)> fields,
    TextStyle? style, {
    bool alignLastEnd = false,
  }) {
    final metricStyle = (style ?? const TextStyle()).copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Row(
      children: [
        for (final (index, (label, flex)) in fields.indexed) ...[
          if (index != 0) const SizedBox(width: 6),
          Expanded(
            flex: flex,
            child: Text(
              label,
              textAlign: alignLastEnd && index == fields.length - 1
                  ? TextAlign.end
                  : null,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: metricStyle,
            ),
          ),
        ],
      ],
    );
  }

  void _publishUnfinishedDownloadCount() {
    final count = widget.unfinishedDownloads;
    if (count == null) return;
    final unfinished = tasks.where((task) {
      final state = task.queueState;
      return state != 'complete' && state != 'removed';
    }).length;
    if (count.value == unfinished) return;
    // The browser toolbar can only rebuild after the download pane's build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(widget.unfinishedDownloads, count)) {
        count.value = unfinished;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    _publishUnfinishedDownloadCount();
    final colors = Theme.of(context).colorScheme;
    final search = taskSearchController.text.trim().toLowerCase();
    final visibleTasks = tasks
        .where(
          (task) =>
              (_taskSource == null || task.sourceLabel == _taskSource) &&
              (_taskStatus == null || task.queueState == _taskStatus) &&
              (task._torrentFileEntries?.isNotEmpty == true
                  ? _visibleTorrentFiles(task).isNotEmpty
                  : (_taskFormat == null || task.fileFormat == _taskFormat) &&
                        (search.isEmpty ||
                            task.displayName.toLowerCase().contains(search) ||
                            (task.queueState == 'complete' &&
                                task._cloudLocation?.folders.any(
                                      (name) =>
                                          name.toLowerCase().contains(search),
                                    ) ==
                                    true) ||
                            (task.downloadLink?.toLowerCase().contains(
                                  search,
                                ) ??
                                false))),
        )
        .toList();
    return Scaffold(
      backgroundColor: colors.surface,
      body: SafeArea(
        bottom: _page != _DownloadPage.tasks,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              children: [
                _downloadHeader(visibleTasks.isNotEmpty),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 5, 16, 0),
                    child: switch (_page) {
                      _DownloadPage.settings => buildSettingsPanel(),
                      _DownloadPage.tasks => _downloadTasks(visibleTasks),
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar:
          _page != _DownloadPage.tasks ||
              MediaQuery.viewInsetsOf(context).bottom > 0
          ? null
          : _downloadActions(),
    );
  }
}
