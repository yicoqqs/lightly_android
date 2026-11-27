import 'dart:convert';
import 'dart:io';

import 'bookmark_html.dart';
import 'bookmark_store.dart';
import 'browser_navigation.dart';
import 'browser_settings.dart';
import 'app_language.dart';

typedef AndroidBookmark = ({String url, String title, String? folder});
typedef AndroidSavedBookmark = ({
  String id,
  String url,
  String title,
  String? folder,
});

const _rootFolder = '\u0000';

String bookmarkFolderName(String path) =>
    path.split(bookmarkFolderSeparator).last;

String? bookmarkFolderParent(String path) {
  final split = path.lastIndexOf(bookmarkFolderSeparator);
  return split < 0 ? null : path.substring(0, split);
}

bool _insideFolder(String path, String folder) =>
    path == folder || path.startsWith('$folder$bookmarkFolderSeparator');

class AndroidBookmarkLibrary {
  const AndroidBookmarkLibrary({
    this.entries = const [],
    this.folders = const [],
    this.icons = const {},
  });

  final List<AndroidSavedBookmark> entries;
  final List<String> folders;
  final Map<String, String> icons;
}

class AndroidBrowserProfile {
  AndroidBrowserProfile(this.directory);

  final Directory directory;

  File get _bookmarks => File('${directory.path}/bookmarks.json');
  File get _bar => File('${directory.path}/bookmarks-bar.json');
  File get preferencesFile => File('${directory.path}/browser-settings.json');

  _BookmarkDocument _document() => _BookmarkDocument(
    _bookmarks.existsSync()
        ? Map<String, dynamic>.from(
            jsonDecode(_bookmarks.readAsStringSync()) as Map,
          )
        : {},
  );

  bool get bookmarkBar =>
      _bar.existsSync() && jsonDecode(_bar.readAsStringSync()) == true;

  set bookmarkBar(bool visible) =>
      withProfileFileWriteLock(_bar, () => _write(_bar, visible));

  BrowserPreferences get preferences =>
      BrowserPreferences.load(preferencesFile);

  AndroidBookmarkLibrary readLibrary() {
    final doc = _document();
    final ordered = doc.order.values.expand((items) => items);
    final keys = {
      for (final item in ordered)
        if (item.startsWith('url:') &&
            doc.entries.containsKey(item.substring(4)))
          item.substring(4),
      ...doc.entries.keys,
    };
    final folders = {
      for (final item in ordered)
        if (item.startsWith('folder:') &&
            doc.folders.contains(item.substring(7)))
          item.substring(7),
      ...doc.folders,
    }..remove(_rootFolder);
    final entries = [
      for (final key in keys)
        if (browserWebAddress(_url(key)) != null)
          (
            id: key,
            url: _url(key),
            title: doc.entries[key]!,
            folder: doc.locations[key] == _rootFolder
                ? null
                : doc.locations[key],
          ),
    ];
    if (doc.raw['sortByName'] == true) {
      entries.sort(
        (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      );
    }
    return AndroidBookmarkLibrary(
      entries: entries,
      folders: folders.toList(),
      icons: doc.icons,
    );
  }

  List<AndroidBookmark> readBookmarks() => [
    for (final page in readLibrary().entries)
      (title: page.title, url: page.url, folder: page.folder),
  ];

  void importLegacyBookmarks(Iterable<AndroidBookmark> bookmarks) {
    withProfileFileWriteLock(_bookmarks, () {
      final doc = _document();
      final existingUrls = doc.entries.keys.map(_url).toSet();
      var added = false;
      for (final bookmark in bookmarks) {
        if (existingUrls.add(bookmark.url)) {
          doc.entries[bookmark.url] = bookmark.title;
          doc.locations[bookmark.url] = _rootFolder;
          doc.append('', 'url:${bookmark.url}');
          added = true;
        }
      }
      if (added) _write(_bookmarks, doc.toJson());
    });
  }

  bool toggleBookmark(String url, String title, {String? icon}) => _edit((doc) {
    final matching = _bookmarkId(doc, url);
    if (matching != null) {
      doc.removeBookmark(matching);
      return false;
    }
    _insertBookmark(doc, url, title, icon, null);
    return true;
  });

  bool addBookmark(String url, String title, {String? icon, String? folder}) =>
      _edit((doc) {
        if (_bookmarkId(doc, url) != null) return false;
        _insertBookmark(doc, url, title, icon, folder);
        return true;
      });

  String? _bookmarkId(_BookmarkDocument doc, String url) =>
      doc.entries.containsKey(url)
      ? url
      : doc.entries.keys.where((key) => _url(key) == url).firstOrNull;

  void _insertBookmark(
    _BookmarkDocument doc,
    String url,
    String title,
    String? icon,
    String? folder,
  ) {
    if (folder != null && !doc.folders.contains(folder)) {
      throw FormatException(appText('此文件夹已删除，请重新选择'));
    }
    doc.entries[url] = title;
    doc.locations[url] = folder ?? _rootFolder;
    doc.append(folder ?? '', 'url:$url');
    final uri = browserWebAddress(url);
    if (icon != null && uri != null) {
      doc.icons[uri.origin] = icon;
    }
  }

  void updateBookmark(String id, String title, String url, String? folder) {
    if (title.trim().isEmpty || browserWebAddress(url) == null) {
      throw FormatException(appText('请输入有效的名称和 HTTP 或 HTTPS 网址'));
    }
    _edit((doc) => _updateBookmark(doc, id, title.trim(), url, folder));
  }

  void moveBookmark(String id, String? folder) => _edit((doc) {
    final title = doc.entries[id];
    if (title == null) throw FormatException(appText('此书签已删除'));
    _updateBookmark(doc, id, title, _url(id), folder);
  });

  void _updateBookmark(
    _BookmarkDocument doc,
    String id,
    String title,
    String url,
    String? folder,
  ) {
    if (!doc.entries.containsKey(id)) throw FormatException(appText('此书签已删除'));
    if (folder != null && !doc.folders.contains(folder)) {
      throw FormatException(appText('此文件夹已删除'));
    }
    var key = id;
    if (_url(id) != url) {
      key = url;
      for (var index = 1; doc.entries.containsKey(key); index++) {
        key = '$url$_rootFolder$index';
      }
    }
    final destination = folder ?? _rootFolder;
    if ((doc.locations[id] ?? _rootFolder) != destination) {
      doc.removeBookmark(id);
      doc.append(folder ?? '', 'url:$key');
    } else if (key != id) {
      for (final items in doc.order.values) {
        final index = items.indexOf('url:$id');
        if (index >= 0) items[index] = 'url:$key';
      }
      doc.entries.remove(id);
      doc.locations.remove(id);
    }
    doc.entries[key] = title;
    doc.locations[key] = destination;
  }

  void deleteBookmark(String id) => _edit((doc) => doc.removeBookmark(id));

  String createFolder(String name, String? parent) {
    final path = _folderPath(name, parent);
    return _edit((doc) {
      if (parent != null && !doc.folders.contains(parent)) {
        throw FormatException(appText('上级文件夹已删除'));
      }
      if (!doc.folders.add(path)) throw FormatException(appText('已有同名文件夹'));
      doc.append(parent ?? '', 'folder:$path');
      return path;
    });
  }

  String renameFolder(String folder, String name) =>
      _relocateFolder(folder, _folderPath(name, bookmarkFolderParent(folder)));

  String moveFolder(String folder, String? parent) {
    final name = bookmarkFolderName(folder);
    final target = parent == null
        ? name
        : '$parent$bookmarkFolderSeparator$name';
    return _relocateFolder(folder, target);
  }

  String _relocateFolder(String folder, String target) {
    final parent = bookmarkFolderParent(target);
    return _edit((doc) {
      if (folder == _rootFolder || !doc.folders.contains(folder)) {
        throw FormatException(appText('文件夹已删除'));
      }
      if (parent != null) {
        if (!doc.folders.contains(parent)) {
          throw FormatException(appText('目标文件夹已删除'));
        }
        if (_insideFolder(parent, folder)) {
          throw FormatException(appText('不能移动到文件夹自身或它的子文件夹'));
        }
      }
      if (target == folder) return target;
      if (doc.folders.contains(target))
        throw FormatException(appText('已有同名文件夹'));
      final changesParent = parent != bookmarkFolderParent(folder);
      String rename(String path) => _insideFolder(path, folder)
          ? '$target${path.substring(folder.length)}'
          : path;
      final folders = doc.folders.map(rename).toList();
      final order = {
        for (final item in doc.order.entries)
          rename(item.key): [
            for (final token in item.value)
              if (!changesParent || token != 'folder:$folder')
                token.startsWith('folder:')
                    ? 'folder:${rename(token.substring(7))}'
                    : token,
          ],
      };
      doc.folders
        ..clear()
        ..addAll(folders);
      doc.order
        ..clear()
        ..addAll(order);
      if (changesParent) doc.append(parent ?? '', 'folder:$target');
      doc.locations.updateAll((_, path) => rename(path));
      return target;
    });
  }

  void deleteFolder(String folder) => _edit((doc) {
    final parent = bookmarkFolderParent(folder);
    doc.folders.removeWhere((path) => _insideFolder(path, folder));
    doc.order.removeWhere((path, _) => _insideFolder(path, folder));
    for (final items in doc.order.values) {
      items.removeWhere(
        (item) =>
            item.startsWith('folder:') &&
            _insideFolder(item.substring(7), folder),
      );
    }
    doc.locations.updateAll((id, path) {
      if (!_insideFolder(path, folder)) return path;
      doc.append(parent ?? '', 'url:$id');
      return parent ?? _rootFolder;
    });
  });

  String _folderPath(String name, String? parent) {
    final value = name.trim();
    if (value.isEmpty || value.contains('／') || value.contains(_rootFolder)) {
      throw FormatException(appText('请输入文件夹名称，名称不能包含全角斜杠'));
    }
    return parent == null ? value : '$parent$bookmarkFolderSeparator$value';
  }

  T _edit<T>(T Function(_BookmarkDocument) change) =>
      withProfileFileWriteLock(_bookmarks, () {
        final doc = _document();
        final result = change(doc);
        _write(_bookmarks, doc.toJson());
        return result;
      });

  static String _url(String key) => key.split(_rootFolder).first;

  void _write(File file, Object data) {
    final temporary = File('${file.path}.android.tmp');
    temporary.writeAsStringSync(jsonEncode(data), flush: true);
    temporary.renameSync(file.path);
  }
}

class _BookmarkDocument {
  _BookmarkDocument(Map<String, dynamic> document)
    : raw = document['bookmarks'] is Map
          ? document
          : {
              for (final key in ['openInNewTab', 'sortByName'])
                if (document[key] is bool) key: document[key],
            } {
    final structured = document['bookmarks'] is Map;
    final source = structured ? document['bookmarks'] as Map : document;
    entries = {
      for (final entry in source.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
    final legacy = raw['defaultFolderId'] != _rootFolder;
    String canonical(String name) =>
        name.isEmpty || (legacy && name == '收藏夹') ? _rootFolder : name;
    folders = {
      _rootFolder,
      for (final name in (raw['folders'] as List? ?? []).whereType<String>())
        canonical(name),
    };
    locations = {
      for (final item in (raw['locations'] as Map? ?? {}).entries)
        if (entries.containsKey(item.key) && item.value is String)
          item.key as String: canonical(item.value as String),
    };
    folders.addAll(locations.values);
    for (final path in folders.toList()) {
      var parent = bookmarkFolderParent(path);
      while (parent != null && folders.add(parent)) {
        parent = bookmarkFolderParent(parent);
      }
    }
    order = {
      for (final item in (raw['order'] as Map? ?? {}).entries)
        if (item.key is String && item.value is List)
          canonical(item.key as String): (item.value as List)
              .whereType<String>()
              .toList(),
    };
    final oldRoot = order.remove(_rootFolder);
    if (oldRoot != null) order.putIfAbsent('', () => oldRoot);
    icons = {
      for (final item in (raw['icons'] as Map? ?? {}).entries)
        if (item.key is String && item.value is String)
          item.key as String: item.value as String,
    };
  }

  final Map<String, dynamic> raw;
  late final Map<String, String> entries;
  late final Map<String, String> locations;
  late final Set<String> folders;
  late final Map<String, List<String>> order;
  late final Map<String, String> icons;

  void append(String folder, String token) {
    final items = order.putIfAbsent(folder, () => []);
    if (!items.contains(token)) items.add(token);
  }

  void removeBookmark(String id) {
    entries.remove(id);
    locations.remove(id);
    for (final items in order.values) {
      items.remove('url:$id');
    }
  }

  Map<String, dynamic> toJson() => {
    ...raw,
    'bookmarks': entries,
    'defaultFolderId': _rootFolder,
    'folders': folders.toList(),
    'locations': locations,
    'order': order,
    'icons': icons,
  };
}
