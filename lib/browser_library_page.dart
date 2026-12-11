import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_browser_profile.dart';
import 'bookmark_html.dart';
import 'browser_chrome.dart';
import 'browser_navigation.dart';
import 'browser_sync.dart';
import 'browser_sync_page.dart';
import 'app_language.dart';
import 'file_action_menu.dart';

String _folderLabel(String? path) => path ?? appText('书签顶层');

Future<({String? folder})?> chooseBookmarkFolder(
  BuildContext context, {
  required List<String> folders,
  String? current,
  String? movingFolder,
  bool moveImmediately = false,
}) => showDialog<({String? folder})>(
  context: context,
  builder: (_) => _BookmarkFolderPicker(
    folders: folders,
    current: current,
    movingFolder: movingFolder,
    moveImmediately: moveImmediately,
  ),
);

enum _BookmarkAction { edit, move, createFolder, delete }

class BrowserLibraryPage extends StatefulWidget {
  const BrowserLibraryPage({
    super.key,
    required this.profile,
    required this.fallback,
    required this.history,
    required this.sync,
    required this.onBookmarksChanged,
    this.onDeleteHistory,
    this.showHistory = false,
    this.currentUrl,
    this.onToggleCurrent,
    this.visitedIcons = const {},
  });

  final AndroidBrowserProfile? profile;
  final AndroidBookmarkLibrary fallback;
  final ValueListenable<List<AndroidBookmark>> history;
  final Future<void> Function({String? url})? onDeleteHistory;
  final BrowserSync? sync;
  final VoidCallback onBookmarksChanged;
  final bool showHistory;
  final String? currentUrl;
  final Future<void> Function()? onToggleCurrent;
  final Map<String, Uint8List> visitedIcons;

  @override
  State<BrowserLibraryPage> createState() => _BrowserLibraryPageState();
}

class _BrowserLibraryPageState extends State<BrowserLibraryPage> {
  final _search = TextEditingController();
  final _expandedFolders = <String>{};
  late AndroidBookmarkLibrary _library = widget.fallback;
  late bool _history = widget.showHistory;
  late int? _appliedRevision;
  late int? _resetRevision;
  bool _editing = false;
  bool _readFailed = false;
  bool _savingHistory = false;

  bool get _canEdit =>
      widget.profile != null &&
      !_readFailed &&
      widget.sync?.clearingLocalData != true;

  bool get _canDeleteHistory =>
      widget.onDeleteHistory != null &&
      !_savingHistory &&
      widget.history.value.isNotEmpty &&
      widget.sync?.clearingLocalData != true;

  @override
  void initState() {
    super.initState();
    _loadLibrary();
    _appliedRevision = widget.sync?.appliedDataRevision;
    _resetRevision = widget.sync?.localDataRevision;
    widget.sync?.addListener(_onSync);
    widget.history.addListener(_onHistoryChanged);
  }

  @override
  void didUpdateWidget(covariant BrowserLibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.history != widget.history) {
      oldWidget.history.removeListener(_onHistoryChanged);
      widget.history.addListener(_onHistoryChanged);
    }
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_onSync);
    widget.history.removeListener(_onHistoryChanged);
    _search.dispose();
    super.dispose();
  }

  void _onHistoryChanged() {
    if (_history) setState(() {});
  }

  Future<void> _deleteHistory({String? url}) async {
    if (!_canDeleteHistory) return;
    setState(() => _savingHistory = true);
    try {
      await widget.onDeleteHistory!(url: url);
      if (mounted && url == null) _search.clear();
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法保存浏览历史'))));
      }
    } finally {
      if (mounted) setState(() => _savingHistory = false);
    }
  }

  Future<void> _clearHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(appText('清除浏览历史？')),
        content: Text(appText('将删除全部浏览历史。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(appText('清空')),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) await _deleteHistory();
  }

  void _loadLibrary() {
    try {
      _library = widget.profile?.readLibrary() ?? widget.fallback;
      _readFailed = false;
      final folders = _library.folders.toSet();
      _expandedFolders.removeWhere((path) => !folders.contains(path));
    } on Exception {
      _readFailed = true;
    }
  }

  void _onSync() {
    final sync = widget.sync!;
    setState(() {
      if (sync.appliedDataRevision != _appliedRevision ||
          sync.localDataRevision != _resetRevision) {
        _appliedRevision = sync.appliedDataRevision;
        _resetRevision = sync.localDataRevision;
        _loadLibrary();
      }
    });
  }

  void _changed() {
    setState(_loadLibrary);
    widget.onBookmarksChanged();
  }

  void _back() {
    if (_editing) {
      setState(() => _editing = false);
    } else {
      Navigator.pop(context);
    }
  }

  void _openSyncSettings() {
    final sync = widget.sync;
    if (sync == null) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text(appText('同步设置'))),
          body: BrowserSyncPage(sync: sync),
        ),
      ),
    );
  }

  Future<void> _syncNow() async {
    final sync = widget.sync;
    if (sync == null || sync.busy) return;
    if (!sync.configured) {
      _openSyncSettings();
      return;
    }
    await sync.synchronize();
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(sync.status)));
    }
  }

  Future<void> _editFolder(String? folder, {String? parent}) async {
    if (!_canEdit) return;
    final profile = widget.profile!;
    var name = folder == null ? '' : bookmarkFolderName(folder);
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (_, refresh) {
          void save() {
            if (!_canEdit) return;
            try {
              if (folder == null) {
                profile.createFolder(name, parent);
              } else {
                final target = profile.renameFolder(folder, name);
                _followFolder(folder, target);
              }
              Navigator.pop(dialogContext);
              _changed();
            } on FormatException catch (exception) {
              refresh(() => error = exception.message);
            } on Exception {
              refresh(() => error = appText('无法保存文件夹'));
            }
          }

          return AlertDialog(
            title: Text(folder == null ? appText('新建文件夹') : appText('重命名文件夹')),
            content: TextFormField(
              initialValue: name,
              autofocus: true,
              decoration: InputDecoration(
                labelText: appText('名称'),
                errorText: error,
              ),
              onChanged: (value) => name = value,
              onFieldSubmitted: (_) => save(),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(appText('取消')),
              ),
              FilledButton(onPressed: save, child: Text(appText('保存'))),
            ],
          );
        },
      ),
    );
  }

  Future<void> _editBookmark(AndroidSavedBookmark entry) async {
    if (!_canEdit) return;
    final profile = widget.profile!;
    var title = entry.title;
    var url = entry.url;
    var folder = entry.folder;
    String? error;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (_, refresh) => AlertDialog(
          title: Text(appText('编辑书签')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  initialValue: title,
                  decoration: InputDecoration(labelText: appText('名称')),
                  textInputAction: TextInputAction.next,
                  onChanged: (value) => title = value,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  initialValue: url,
                  decoration: InputDecoration(labelText: appText('网址')),
                  autocorrect: false,
                  onChanged: (value) => url = value,
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(appText('存放位置')),
                  subtitle: Text(_folderLabel(folder)),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    FocusScope.of(dialogContext).unfocus();
                    final destination = await chooseBookmarkFolder(
                      dialogContext,
                      folders: _library.folders,
                      current: folder,
                    );
                    if (destination != null && dialogContext.mounted) {
                      refresh(() {
                        folder = destination.folder;
                        error = null;
                      });
                    }
                  },
                ),
                if (error case final message?)
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      message,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('取消')),
            ),
            FilledButton(
              onPressed: () {
                if (!_canEdit) return;
                try {
                  profile.updateBookmark(entry.id, title, url.trim(), folder);
                  Navigator.pop(dialogContext);
                  _changed();
                } on FormatException catch (exception) {
                  refresh(() => error = exception.message);
                } on Exception {
                  refresh(() => error = appText('无法保存书签'));
                }
              },
              child: Text(appText('保存')),
            ),
          ],
        ),
      ),
    );
  }

  void _followFolder(String previous, String target) {
    final open = _expandedFolders
        .where(
          (path) =>
              path == previous ||
              path.startsWith('$previous$bookmarkFolderSeparator'),
        )
        .toList();
    _expandedFolders.removeAll(open);
    _expandedFolders.addAll(
      open.map((path) => '$target${path.substring(previous.length)}'),
    );
  }

  Future<void> _moveToFolder(
    String? current,
    void Function(String? destination) move, {
    String? movingFolder,
  }) async {
    if (!_canEdit) return;
    final destination = await chooseBookmarkFolder(
      context,
      folders: _library.folders,
      current: current,
      movingFolder: movingFolder,
      moveImmediately: true,
    );
    if (!mounted || destination == null || !_canEdit) return;
    final snackbar = ScaffoldMessenger.of(context);
    String message;
    try {
      move(destination.folder);
      _changed();
      message = appText('已移动到 {0}', [_folderLabel(destination.folder)]);
    } on FormatException catch (exception) {
      message = exception.message;
    } on Exception {
      message = appText('无法移动，请重试');
    }
    snackbar.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _delete(
    String title,
    VoidCallback delete, {
    bool folder = false,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('删除「{0}」？', [title])),
        content: folder ? Text(appText('文件夹内的书签会移到上一级。')) : null,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('删除')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || !_canEdit) return;
    try {
      delete();
      _changed();
    } on Exception {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(appText('无法删除，请重试'))));
    }
  }

  Widget _editMenu({
    required bool folder,
    required ValueChanged<_BookmarkAction> onSelected,
  }) => PopupMenuButton<_BookmarkAction>(
    tooltip: appText('书签操作'),
    color: Theme.of(context).colorScheme.surface,
    surfaceTintColor: Colors.transparent,
    shape: fileActionMenuShape,
    onSelected: onSelected,
    itemBuilder: (_) => _menuItems(folder),
  );

  List<PopupMenuEntry<_BookmarkAction>> _menuItems(bool folder) => [
    fileActionMenuItem(
      _BookmarkAction.edit,
      folder ? appText('重命名') : appText('编辑名称和网址'),
      Icons.edit_outlined,
    ),
    fileActionMenuItem(
      _BookmarkAction.move,
      appText('移动到…'),
      Icons.drive_file_move_outlined,
    ),
    if (folder)
      fileActionMenuItem(
        _BookmarkAction.createFolder,
        appText('新建文件夹'),
        Icons.create_new_folder_outlined,
      ),
    fileActionMenuItem(
      _BookmarkAction.delete,
      appText('删除'),
      Icons.delete_outline,
    ),
  ];

  Future<void> _openEditMenu(
    BuildContext rowContext, {
    required bool folder,
    required ValueChanged<_BookmarkAction> onSelected,
  }) async {
    if (!_canEdit) return;
    final overlay =
        Navigator.of(rowContext).overlay!.context.findRenderObject()!
            as RenderBox;
    final row = rowContext.findRenderObject()! as RenderBox;
    final anchor = row.localToGlobal(
      row.size.center(Offset.zero),
      ancestor: overlay,
    );
    final action = await showMenu<_BookmarkAction>(
      context: rowContext,
      position: RelativeRect.fromSize(anchor & Size.zero, overlay.size),
      color: Theme.of(rowContext).colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: fileActionMenuShape,
      items: _menuItems(folder),
    );
    if (mounted && _canEdit && action != null) onSelected(action);
  }

  Future<void> _folderAction(String path, _BookmarkAction action) =>
      switch (action) {
        _BookmarkAction.edit => _editFolder(path),
        _BookmarkAction.move => _moveToFolder(
          bookmarkFolderParent(path),
          (destination) => _followFolder(
            path,
            widget.profile!.moveFolder(path, destination),
          ),
          movingFolder: path,
        ),
        _BookmarkAction.createFolder => _editFolder(null, parent: path),
        _BookmarkAction.delete => _delete(
          bookmarkFolderName(path),
          () => widget.profile!.deleteFolder(path),
          folder: true,
        ),
      };

  Future<void> _bookmarkAction(
    AndroidSavedBookmark item,
    _BookmarkAction action,
  ) => switch (action) {
    _BookmarkAction.edit => _editBookmark(item),
    _BookmarkAction.move => _moveToFolder(
      item.folder,
      (destination) => widget.profile!.moveBookmark(item.id, destination),
    ),
    _BookmarkAction.createFolder => _editFolder(null, parent: item.folder),
    _BookmarkAction.delete => _delete(
      item.title,
      () => widget.profile!.deleteBookmark(item.id),
    ),
  };

  Uint8List? _icon(String url) {
    final origin = browserWebAddress(url)?.origin;
    if (origin == null) return null;
    if (_library.icons[origin] case final encoded?
        when encoded.length <= 131072) {
      try {
        return base64Decode(encoded);
      } on FormatException {
        return widget.visitedIcons[origin];
      }
    }
    return widget.visitedIcons[origin];
  }

  Widget _siteIcon(String url, ColorScheme colors) {
    final data = _icon(url);
    return CircleAvatar(
      radius: 20,
      backgroundColor: colors.surfaceContainerHighest,
      foregroundColor: colors.onSurfaceVariant,
      child: data != null
          ? ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Image.memory(
                data,
                width: 22,
                height: 22,
                cacheWidth: 64,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) =>
                    const Icon(Icons.language_rounded, size: 20),
              ),
            )
          : const Icon(Icons.language_rounded, size: 20),
    );
  }

  Widget _siteRow(
    String url,
    String title, {
    Widget? trailing,
    VoidCallback? edit,
    VoidCallback? onLongPress,
  }) {
    final host = browserWebAddress(url)?.host ?? url;
    return ListTile(
      leading: _siteIcon(url, Theme.of(context).colorScheme),
      title: Text(
        title.isEmpty ? host : title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(host, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: trailing,
      onTap: edit ?? () => Navigator.pop(context, url),
      onLongPress: onLongPress,
    );
  }

  Widget _rowDivider(ColorScheme colors, {double indent = 0}) => Divider(
    height: 1,
    indent: 70 + indent,
    endIndent: 12,
    color: colors.outlineVariant,
  );

  Widget _contentList(
    ColorScheme colors,
    String query,
    int count,
    IndexedWidgetBuilder itemBuilder,
  ) {
    if (count == 0) {
      return Center(
        child: Text(
          _readFailed && !_history
              ? appText('无法读取书签')
              : query.isNotEmpty
              ? appText('没有匹配的记录')
              : _history
              ? appText('暂无浏览历史')
              : appText('暂无书签'),
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      itemCount: count,
      separatorBuilder: (_, _) => _rowDivider(colors),
      itemBuilder: itemBuilder,
    );
  }

  Widget _bookmarkRow(AndroidSavedBookmark item, double indent) {
    final editing = _editing && _canEdit;
    void onSelected(_BookmarkAction action) => _bookmarkAction(item, action);
    return Padding(
      padding: EdgeInsetsDirectional.only(start: indent),
      child: Builder(
        builder: (rowContext) => _siteRow(
          item.url,
          item.title,
          edit: editing ? () => _editBookmark(item) : null,
          trailing: editing
              ? _editMenu(folder: false, onSelected: onSelected)
              : null,
          onLongPress: _canEdit
              ? () => _openEditMenu(
                  rowContext,
                  folder: false,
                  onSelected: onSelected,
                )
              : null,
        ),
      ),
    );
  }

  Widget _content(ColorScheme colors) {
    final query = _search.text.trim().toLowerCase();
    bool matches(String title, String url) =>
        title.toLowerCase().contains(query) ||
        url.toLowerCase().contains(query);
    if (_history) {
      final entries = widget.history.value
          .where((item) => matches(item.title, item.url))
          .toList();
      return _contentList(colors, query, entries.length, (_, index) {
        final item = entries[index];
        return _siteRow(
          item.url,
          item.title,
          trailing: widget.onDeleteHistory == null
              ? null
              : IconButton(
                  tooltip: appText('删除此记录'),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: _canDeleteHistory
                      ? () => _deleteHistory(url: item.url)
                      : null,
                ),
        );
      });
    }

    final foldersByParent = <String?, List<String>>{};
    for (final path in _library.folders) {
      foldersByParent
          .putIfAbsent(bookmarkFolderParent(path), () => [])
          .add(path);
    }
    final entriesByFolder = <String?, List<AndroidSavedBookmark>>{};
    for (final entry in _library.entries) {
      entriesByFolder.putIfAbsent(entry.folder, () => []).add(entry);
    }
    final editing = _editing && _canEdit;

    Widget folderRow(String path, int depth) {
      final indent = 12.0 * depth.clamp(0, 4);
      final name = bookmarkFolderName(path);
      final children = foldersByParent[path] ?? const <String>[];
      final entries = entriesByFolder[path] ?? const <AndroidSavedBookmark>[];
      void onSelected(_BookmarkAction action) => _folderAction(path, action);
      return _BookmarkFolderRow(
        key: ValueKey((path, depth)),
        initiallyExpanded: _expandedFolders.contains(path),
        onExpansionChanged: (expanded) {
          if (expanded) {
            _expandedFolders.add(path);
          } else {
            _expandedFolders.remove(path);
          }
        },
        header: (rowContext, expanded, animation, toggle) {
          final arrow = RotationTransition(
            turns: animation.drive(Tween<double>(begin: 0, end: 0.5)),
            child: const Icon(Icons.expand_more_rounded),
          );
          return Padding(
            padding: EdgeInsetsDirectional.only(start: indent),
            child: Semantics(
              expanded: expanded,
              child: ListTile(
                leading: CircleAvatar(
                  radius: 20,
                  backgroundColor: colors.primaryContainer,
                  foregroundColor: colors.primary,
                  child: Icon(
                    expanded ? Icons.folder_open_rounded : Icons.folder_rounded,
                    size: 22,
                  ),
                ),
                title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(appText('{0} 个书签', [entries.length])),
                trailing: editing
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          arrow,
                          _editMenu(folder: true, onSelected: onSelected),
                        ],
                      )
                    : arrow,
                onTap: toggle,
                onLongPress: _canEdit
                    ? () => _openEditMenu(
                        rowContext,
                        folder: true,
                        onSelected: onSelected,
                      )
                    : null,
              ),
            ),
          );
        },
        body: (_) {
          final childIndent = 12.0 * (depth + 1).clamp(0, 4);
          if (children.isEmpty && entries.isEmpty) {
            return Padding(
              padding: EdgeInsetsDirectional.fromSTEB(70 + indent, 4, 16, 12),
              child: Text(
                appText('暂无书签'),
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final child in children) ...[
                _rowDivider(colors, indent: childIndent),
                folderRow(child, depth + 1),
              ],
              for (final item in entries) ...[
                _rowDivider(colors, indent: childIndent),
                _bookmarkRow(item, childIndent),
              ],
            ],
          );
        },
      );
    }

    final folders = query.isEmpty
        ? foldersByParent[null] ?? const <String>[]
        : _library.folders
              .where(
                (path) =>
                    bookmarkFolderName(path).toLowerCase().contains(query),
              )
              .toList();
    final entries = query.isEmpty
        ? entriesByFolder[null] ?? const <AndroidSavedBookmark>[]
        : _library.entries
              .where((item) => matches(item.title, item.url))
              .toList();
    return _contentList(
      colors,
      query,
      folders.length + entries.length,
      (_, index) => index < folders.length
          ? folderRow(folders[index], 0)
          : _bookmarkRow(entries[index - folders.length], 0),
    );
  }

  Widget _footer(ColorScheme colors) {
    final sync = widget.sync;
    final lastSync = sync?.lastSync;
    Widget action(String label, VoidCallback? onTap, {String? detail}) =>
        Expanded(
          child: TextButton(
            onPressed: onTap,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label, maxLines: 1),
                if (detail != null)
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        border: Border(top: BorderSide(color: colors.outlineVariant)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: _history
              ? Center(
                  heightFactor: 1,
                  child: TextButton.icon(
                    onPressed: _canDeleteHistory ? _clearHistory : null,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: Text(appText('清除浏览历史')),
                  ),
                )
              : Row(
                  children: [
                    action(
                      appText('新建文件夹'),
                      _canEdit ? () => _editFolder(null) : null,
                    ),
                    action(
                      sync?.busy == true ? appText('同步中…') : appText('立即同步'),
                      sync == null || sync.busy ? null : _syncNow,
                      detail: lastSync == null
                          ? null
                          : formatSyncTime(lastSync),
                    ),
                    action(
                      _editing ? appText('完成') : appText('编辑'),
                      _canEdit
                          ? () => setState(() => _editing = !_editing)
                          : null,
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final saved = _library.entries.any((item) => item.url == widget.currentUrl);
    return PopScope<String>(
      canPop: !_editing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: colors.surface,
        appBar: AppBar(
          backgroundColor: colors.surface,
          surfaceTintColor: Colors.transparent,
          leading: BackButton(onPressed: _back),
          centerTitle: true,
          title: SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(
                value: false,
                label: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Text(appText('书签')),
                ),
              ),
              ButtonSegment(
                value: true,
                label: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Text(appText('历史')),
                ),
              ),
            ],
            selected: {_history},
            style: ButtonStyle(
              backgroundColor: WidgetStateProperty.resolveWith(
                (states) => states.contains(WidgetState.selected)
                    ? colors.primaryContainer
                    : colors.surfaceContainerLow,
              ),
              side: const WidgetStatePropertyAll(
                BorderSide(color: BrowserChrome.outline),
              ),
            ),
            onSelectionChanged: (selected) => setState(() {
              _history = selected.single;
              _editing = false;
              _search.clear();
            }),
          ),
          actions: [
            if (!_history && widget.onToggleCurrent != null)
              IconButton(
                tooltip: saved ? appText('移除当前网页书签') : appText('添加当前网页书签'),
                icon: Icon(
                  saved ? Icons.star_rounded : Icons.star_outline_rounded,
                ),
                onPressed: _canEdit
                    ? () async {
                        await widget.onToggleCurrent!();
                        if (mounted) setState(_loadLibrary);
                      }
                    : null,
              )
            else if (widget.sync != null)
              IconButton(
                tooltip: appText('同步设置'),
                onPressed: _openSyncSettings,
                icon: const Icon(Icons.cloud_sync_outlined),
              ),
          ],
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                  child: TextField(
                    controller: _search,
                    decoration: InputDecoration(
                      hintText: _history ? appText('搜索历史') : appText('搜索书签'),
                      prefixIcon: const Icon(Icons.search_rounded),
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: appText('清除搜索'),
                              icon: const Icon(Icons.close_rounded),
                              onPressed: () => setState(_search.clear),
                            ),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                Expanded(child: _content(colors)),
              ],
            ),
          ),
        ),
        bottomNavigationBar: _footer(colors),
      ),
    );
  }
}

class _BookmarkFolderRow extends StatefulWidget {
  const _BookmarkFolderRow({
    super.key,
    required this.initiallyExpanded,
    required this.onExpansionChanged,
    required this.header,
    required this.body,
  });

  final bool initiallyExpanded;
  final ValueChanged<bool> onExpansionChanged;
  final Widget Function(
    BuildContext context,
    bool expanded,
    Animation<double> animation,
    VoidCallback toggle,
  )
  header;
  final WidgetBuilder body;

  @override
  State<_BookmarkFolderRow> createState() => _BookmarkFolderRowState();
}

class _BookmarkFolderRowState extends State<_BookmarkFolderRow> {
  final _controller = ExpansibleController();

  @override
  void initState() {
    super.initState();
    if (widget.initiallyExpanded) _controller.expand();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _toggle() {
    final expanded = !_controller.isExpanded;
    widget.onExpansionChanged(expanded);
    if (expanded) {
      _controller.expand();
    } else {
      _controller.collapse();
    }
  }

  @override
  Widget build(BuildContext context) => Expansible(
    controller: _controller,
    maintainState: false,
    duration: const Duration(milliseconds: 240),
    curve: Curves.easeInOut,
    headerBuilder: (_, animation) => Builder(
      builder: (context) =>
          widget.header(context, _controller.isExpanded, animation, _toggle),
    ),
    bodyBuilder: (_, _) => IgnorePointer(
      ignoring: !_controller.isExpanded,
      child: Builder(builder: widget.body),
    ),
  );
}

class _BookmarkFolderPicker extends StatefulWidget {
  const _BookmarkFolderPicker({
    required this.folders,
    required this.current,
    required this.movingFolder,
    required this.moveImmediately,
  });

  final List<String> folders;
  final String? current;
  final String? movingFolder;
  final bool moveImmediately;

  @override
  State<_BookmarkFolderPicker> createState() => _BookmarkFolderPickerState();
}

class _BookmarkFolderPickerState extends State<_BookmarkFolderPicker> {
  final _children = <String?, List<String>>{};
  final _expanded = <String>{};
  String? _selected;

  @override
  void initState() {
    super.initState();
    for (final path in widget.folders) {
      if (path == widget.movingFolder) continue;
      _children.putIfAbsent(bookmarkFolderParent(path), () => []).add(path);
    }
    _selected = widget.folders.contains(widget.current) ? widget.current : null;
    var path = _selected;
    while (path != null) {
      _expanded.add(path);
      path = bookmarkFolderParent(path);
    }
  }

  Widget _row(String? path, int depth, ColorScheme colors) {
    final name = path == null ? _folderLabel(null) : bookmarkFolderName(path);
    final expandable = path != null && _children.containsKey(path);
    final expanded = _expanded.contains(path);
    final selected = _selected == path;
    return Padding(
      padding: EdgeInsetsDirectional.only(start: 12.0 * depth.clamp(0, 4)),
      child: ListTile(
        dense: true,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        contentPadding: const EdgeInsetsDirectional.only(end: 12),
        horizontalTitleGap: 4,
        leading: SizedBox(
          width: 44,
          child: expandable
              ? IconButton(
                  tooltip: expanded
                      ? appText('收起 {0}', [name])
                      : appText('展开 {0}', [name]),
                  icon: Icon(
                    expanded ? Icons.expand_more : Icons.chevron_right,
                  ),
                  onPressed: () => setState(() {
                    if (!_expanded.remove(path)) _expanded.add(path);
                  }),
                )
              : null,
        ),
        title: Row(
          children: [
            Icon(
              path == null ? Icons.bookmarks_outlined : Icons.folder_rounded,
              size: 19,
              color: colors.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
        trailing: selected ? const Icon(Icons.check_rounded, size: 20) : null,
        selected: selected,
        selectedTileColor: colors.primaryContainer,
        onTap: () => setState(() => _selected = path),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    final rows = <(String?, int)>[(null, 0)];
    void addChildren(String? parent, int depth) {
      for (final child in _children[parent] ?? const <String>[]) {
        rows.add((child, depth));
        if (_expanded.contains(child)) addChildren(child, depth + 1);
      }
    }

    addChildren(null, 1);
    return AlertDialog(
      title: Text(
        widget.moveImmediately ? appText('移动到文件夹') : appText('选择文件夹'),
      ),
      content: SizedBox(
        width: 400,
        height: (MediaQuery.sizeOf(context).height * 0.44).clamp(120.0, 360.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView.builder(
                itemCount: rows.length,
                itemBuilder: (_, index) =>
                    _row(rows[index].$1, rows[index].$2, theme.colorScheme),
              ),
            ),
            const Divider(),
            Text(
              _folderLabel(_selected),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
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
        FilledButton(
          onPressed: widget.moveImmediately && _selected == widget.current
              ? null
              : () => Navigator.pop(context, (folder: _selected)),
          child: Text(
            widget.moveImmediately ? appText('移动到这里') : appText('选择此文件夹'),
          ),
        ),
      ],
    );
  }
}
