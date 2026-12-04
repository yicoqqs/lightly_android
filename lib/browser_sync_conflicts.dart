import 'dart:convert';

import 'browser_sync_merge.dart';
import 'browser_sync_state.dart';
import 'live_tv_playlist.dart';
import 'quark_session_sync.dart';
import 'app_language.dart';

class SyncConflictOption {
  const SyncConflictOption({
    required this.id,
    required this.label,
    required this.summary,
  });
  final String id;
  final String label;
  final String summary;
}

class SyncConflictItem {
  const SyncConflictItem({
    required this.key,
    required this.title,
    required this.subtitle,
    required this.options,
  });
  final String key;
  final String title;
  final String subtitle;
  final List<SyncConflictOption> options;
}

/// Only display-safe descriptions leave this class. Password values and review
/// signatures remain in memory, never in widget labels, logs or configuration.
class SyncConflictReview {
  SyncConflictReview._(this.items, this.signature, this._choices);
  final List<SyncConflictItem> items;
  final String signature;
  final Map<String, Map<String, Map<String, dynamic>>> _choices;

  factory SyncConflictReview(
    SyncState state,
    Map<String, dynamic> local,
    String device,
  ) {
    final keys = state.conflicts..sort();
    final items = <SyncConflictItem>[];
    final choices = <String, Map<String, Map<String, dynamic>>>{};
    for (final key in keys) {
      final path = (jsonDecode(key) as List).cast<String>();
      final here = <String, dynamic>{
        if (local.containsKey(key)) 'value': local[key] else 'deleted': true,
      };
      final options = <SyncConflictOption>[
        SyncConflictOption(
          id: 'local',
          label: appText('保留本机'),
          summary: _summary(path, here),
        ),
      ];
      final available = <String, Map<String, dynamic>>{'local': here};
      final seen = <String>{syncCanonical(here)};
      for (final version in state.records[key]!) {
        final value = <String, dynamic>{
          if (version['deleted'] == true)
            'deleted': true
          else
            'value': version['value'],
        };
        if (!seen.add(syncCanonical(value))) continue;
        final id = base64Url.encode(
          utf8.encode(syncCanonical(version['clock'])),
        );
        final author = version['author'] as String;
        final origin = author == 'legacy'
            ? appText('旧版数据')
            : author == device
            ? appText('此设备已上传版本')
            : appText('设备 {0}', [author.substring(0, 8)]);
        available[id] = value;
        options.add(
          SyncConflictOption(
            id: id,
            label: appText('{0} · 第 {1} 版', [
              origin,
              (version['clock'] as Map)[author],
            ]),
            summary: _summary(path, value),
          ),
        );
      }
      choices[key] = available;
      items.add(
        SyncConflictItem(
          key: key,
          title: _title(path),
          subtitle: _subtitle(path),
          options: options,
        ),
      );
    }
    final signature = syncCanonical({
      for (final key in keys)
        key: {
          'versions': state.records[key],
          'local': {
            if (local.containsKey(key))
              'value': local[key]
            else
              'deleted': true,
          },
        },
    });
    return SyncConflictReview._(items, signature, choices);
  }

  bool accepts(Map<String, String> selections) =>
      selections.length == _choices.length &&
      _choices.entries.every(
        (entry) => entry.value.containsKey(selections[entry.key]),
      );

  Map<String, dynamic> selectedValues(Map<String, String> selections) {
    if (!accepts(selections)) {
      throw StateError('Every conflict requires a reviewed choice');
    }
    return {
      for (final entry in selections.entries)
        if (_choices[entry.key]![entry.value]!['deleted'] != true)
          entry.key: _choices[entry.key]![entry.value]!['value'],
    };
  }

  static const _labels = {
    'homeUrl': '主页网址',
    'openHomeInNewTabs': '新标签页打开主页',
    'recordHistory': '保存浏览历史',
    'directory': '下载目录',
    'connections': '下载连接数',
    'httpLimitKiB': '下载限速',
    'taskLimit': '同时下载任务数',
    'sortByName': '书签按名称排序',
    'openInNewTab': '在新标签页打开书签',
  };

  static String _safe(Object? value) {
    final text = '$value'
        .replaceAll('\u0000', appText('书签顶层'))
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), '');
    return text.length > 240 ? '${text.substring(0, 240)}…' : text;
  }

  static String _title(List<String> path) {
    if (_isLiveTvSource(path)) return appText('直播源');
    if (path.first == quarkSessionSyncKey) return appText('网盘登录会话');
    if (path.first.startsWith('login:')) return appText('登录账号');
    if (path.first == 'file:bookmarks-bar.json') return appText('设置 · 显示书签栏');
    if (path.first == 'file:bookmarks.json') {
      return switch (path.length > 1 ? path[1] : '') {
        'entries' => appText('书签'),
        'folders' => appText('书签文件夹'),
        'order' => appText('书签排序'),
        'metadata' => appText('书签设置 · {0}', [
          appText(_labels[path.last] ?? _safe(path.last)),
        ]),
        _ => appText('书签'),
      };
    }
    return appText('设置 · {0}', [
      appText(_labels[path.last] ?? _safe(path.last)),
    ]);
  }

  static String _subtitle(List<String> path) {
    if (_isLiveTvSource(path)) return appText('已保存的 M3U 源');
    if (path.first == quarkSessionSyncKey) return appText('夸克网盘');
    if (path.first.startsWith('login:')) {
      final account = jsonDecode(path.first.substring(6)) as List;
      return '${_safe(account[0])} · ${account[1] == '' ? appText('未填写用户名') : _safe(account[1])}';
    }
    if (path.first == 'file:bookmarks.json' && path.length == 3) {
      return path.last.isEmpty ? appText('书签栏') : _safe(path.last);
    }
    return path.first == 'file:settings.json'
        ? appText('下载设置')
        : appText('浏览器设置');
  }

  static String _summary(List<String> path, Map value) {
    if (value['deleted'] == true) return appText('已删除');
    if (path.first == quarkSessionSyncKey) {
      final account = value['value'];
      final nickname = account is Map ? account['nickname'] : null;
      return nickname is String
          ? appText('{0}（会话内容已隐藏）', [_safe(nickname)])
          : appText('已保存的会话（内容已隐藏）');
    }
    if (path.first.startsWith('login:') ||
        RegExp(
          r'password|token|secret|key',
          caseSensitive: false,
        ).hasMatch(path.last)) {
      return appText('已保存的凭据（内容已隐藏）');
    }
    final item = value['value'];
    if (_isLiveTvSource(path) && item is Map && item['channels'] is List) {
      return '${_safe(item['name'])} · ${appText('{0} 个频道', [(item['channels'] as List).length])}';
    }
    if (path.length == 3 &&
        path.first == 'file:bookmarks.json' &&
        path[1] == 'entries' &&
        item is Map) {
      return appText('标题：{0}\n文件夹：{1}', [
        _safe(item['title']),
        _safe(item['location']),
      ]);
    }
    if (item is bool) return item ? appText('开启 / 存在') : appText('关闭');
    if (item is List) return appText('排序包含 {0} 项', [item.length]);
    if (item is Map) return appText('包含 {0} 项内容', [item.length]);
    if (item == null) return appText('未设置');
    return _safe(item);
  }

  static bool _isLiveTvSource(List<String> path) =>
      path.length == 2 &&
      path.first == 'file:browser-settings.json' &&
      path.last.startsWith(LiveTvProfile.sourcePrefix);
}
