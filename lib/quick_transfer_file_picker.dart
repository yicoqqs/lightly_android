import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'file_icon.dart';
import 'quick_transfer_media.dart';
import 'transfer_format.dart';

class QuickTransferFilePicker extends StatefulWidget {
  const QuickTransferFilePicker({super.key, required this.methods});

  final MethodChannel methods;

  @override
  State<QuickTransferFilePicker> createState() =>
      _QuickTransferFilePickerState();
}

class _QuickTransferFilePickerState extends State<QuickTransferFilePicker> {
  final _folders = <Map<Object?, Object?>>[];
  final _selected =
      <String, ({Map<Object?, Object?> entry, Set<String> ancestors})>{};
  late final _thumbnails = QuickTransferThumbnails(widget.methods);
  List<Map<Object?, Object?>> _entries = const [];
  bool _busy = true;
  bool _readFailed = false;

  String _uri(Map<Object?, Object?> entry) => entry['uri'] as String;
  String _name(Map<Object?, Object?> entry) {
    final name = entry['name'] as String;
    return name.isEmpty ? appText('手机存储') : name;
  }

  QuickTransferMediaItem? _mediaItem(Map<Object?, Object?> entry) {
    if (entry['folder'] == true) return null;
    final uri = _uri(entry);
    final name = _name(entry);
    final media = QuickTransferMedia.forFile(name, entry['mime'] as String?);
    return media == null
        ? null
        : QuickTransferMediaItem(
            key: uri,
            name: name,
            media: media,
            source: {'entryUri': uri, 'name': name},
          );
  }

  @override
  void initState() {
    super.initState();
    _restoreFolder();
  }

  Future<void> _restoreFolder() async {
    try {
      final folder = await widget.methods.invokeMapMethod<Object?, Object?>(
        'currentSendFolder',
      );
      if (mounted && folder != null) {
        final subfolders = (folder['subfolders'] as List?)
            ?.cast<Map<Object?, Object?>>();
        _folders.addAll([folder, ...?subfolders]);
        while (mounted && _folders.isNotEmpty) {
          await _loadFolder();
          if (!mounted || !_readFailed) return;
          _folders.removeLast();
        }
        _readFailed = false;
      }
    } on PlatformException {
      // The selection page can still open a new location.
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickFolder({int? ancestor, bool downloads = false}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final root = await widget.methods.invokeMapMethod<Object?, Object?>(
        downloads ? 'openSendDownloads' : 'pickSendFolder',
        ancestor == null ? null : {'ancestor': ancestor},
      );
      if (!mounted || root == null) return;
      _folders
        ..clear()
        ..add(root);
      await _loadFolder();
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法读取所选文件，请重新选择'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickFiles() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final files = await widget.methods.invokeListMethod<String>(
        'pickDownloadFiles',
      );
      if (!mounted || files == null || files.isEmpty) return;
      for (final uri in files) {
        _select({'uri': uri, 'folder': false}, {});
      }
    } on PlatformException {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法读取所选文件，请重新选择'))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadFolder() async {
    setState(() {
      _busy = true;
      _readFailed = false;
      _entries = const [];
    });
    try {
      final entries = await widget.methods
          .invokeListMethod<Map<Object?, Object?>>('listSendFolder', {
            'uri': _uri(_folders.last),
            if (_folders.length > 1)
              'ancestors': _folders
                  .take(_folders.length - 1)
                  .map(_uri)
                  .toList(),
          });
      if (!mounted) return;
      final sorted = [...?entries]
        ..sort((a, b) {
          return _name(a).toLowerCase().compareTo(_name(b).toLowerCase());
        });
      setState(() => _entries = sorted);
    } on PlatformException {
      if (mounted) setState(() => _readFailed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _select(Map<Object?, Object?> entry, Set<String> ancestors) {
    final uri = _uri(entry);
    if (entry['folder'] == true) {
      _selected.removeWhere((_, file) => file.ancestors.contains(uri));
    }
    _selected[uri] = (entry: entry, ancestors: ancestors);
  }

  void _toggle(Map<Object?, Object?> entry, Set<String> ancestors) {
    final uri = _uri(entry);
    setState(() {
      if (_selected.remove(uri) == null) _select(entry, ancestors);
    });
  }

  void _addSelection() {
    Navigator.pop(context, [
      for (final selection in _selected.values)
        <String, Object?>{
          'uri': _uri(selection.entry),
          'folder': selection.entry['folder'] == true,
        },
    ]);
  }

  void _back() {
    if (_busy) return;
    if (_folders.length <= 1) {
      Navigator.pop(context);
    } else {
      _goToFolder(_folders.length - 2);
    }
  }

  void _goToFolder(int index) {
    if (_busy || (index == _folders.length - 1 && !_readFailed)) return;
    _folders.removeRange(index + 1, _folders.length);
    _loadFolder();
  }

  Widget _addressBar(Map<Object?, Object?> folder, bool covered) {
    final parents = (_folders.first['parentNames'] as List?)?.cast<String>();
    final prefix = [
      if (parents != null) ...[appText('手机存储'), ...parents],
    ];
    return _FolderAddressBar(
      names: [...prefix, ..._folders.map(_name)],
      onNavigate: _busy
          ? null
          : (index) {
              if (index == 1 && prefix.length > 1 && prefix[1] == 'Download') {
                _pickFolder(downloads: true);
              } else if (index < prefix.length) {
                _pickFolder(ancestor: index);
              } else {
                _goToFolder(index - prefix.length);
              }
            },
      onAdd: _busy || _readFailed
          ? null
          : () {
              if (!covered) {
                _select(
                  folder,
                  _folders.take(_folders.length - 1).map(_uri).toSet(),
                );
              }
              _addSelection();
            },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final folder = _folders.lastOrNull;
    final parents = _folders.map(_uri).toSet();
    final covered = parents.any(_selected.containsKey);
    final media = {
      for (final entry in _entries)
        if (_mediaItem(entry) case final item?) item.key: item,
    };
    return PopScope(
      canPop: !_busy && _folders.length <= 1,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _folders.length > 1) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          centerTitle: true,
          title: Text(appText('选择文件或文件夹')),
          leading: BackButton(onPressed: _back),
          actions: [
            if (folder != null)
              PopupMenuButton<String>(
                tooltip: appText('打开其他文件夹'),
                enabled: !_busy,
                onSelected: (choice) =>
                    _pickFolder(downloads: choice == 'downloads'),
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'downloads',
                    child: Text('Download'),
                  ),
                  PopupMenuItem(
                    value: 'folder',
                    child: Text(appText('打开其他文件夹')),
                  ),
                ],
                icon: const Icon(Icons.drive_folder_upload_outlined),
              ),
          ],
        ),
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (folder != null) _addressBar(folder, covered),
              if (folder != null &&
                  _uri(folder).startsWith('lightly-download:'))
                TextButton.icon(
                  onPressed: _busy ? null : _pickFiles,
                  icon: const Icon(Icons.note_add_outlined),
                  label: Text(appText('找不到文件？从系统选择文件')),
                ),
              Expanded(
                child: _readFailed
                    ? Center(
                        child: TextButton(
                          onPressed: _loadFolder,
                          child: Text(appText('无法读取目录，点击重试')),
                        ),
                      )
                    : _entries.isEmpty && !_busy
                    ? folder == null
                          ? _emptyLocation()
                          : _folderMessage(
                              icon: Icons.folder_outlined,
                              title: '此目录为空',
                            )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                        itemCount: _entries.length,
                        separatorBuilder: (_, _) => ColoredBox(
                          color: colors.surface,
                          child: Divider(
                            height: 1,
                            indent: 68,
                            endIndent: 16,
                            color: colors.outlineVariant,
                          ),
                        ),
                        itemBuilder: (context, index) {
                          final entry = _entries[index];
                          final name = _name(entry);
                          final directory = entry['folder'] == true;
                          final size = entry['size'] as int?;
                          final item = media[_uri(entry)];
                          final VoidCallback? preview = item == null || _busy
                              ? null
                              : () => openQuickTransferGallery(
                                  this.context,
                                  _thumbnails,
                                  media.values,
                                  item,
                                );
                          final selected =
                              covered || _selected.containsKey(_uri(entry));
                          const corner = Radius.circular(16);
                          return Material(
                            color: colors.surface,
                            borderRadius: BorderRadius.vertical(
                              top: index == 0 ? corner : Radius.zero,
                              bottom: index == _entries.length - 1
                                  ? corner
                                  : Radius.zero,
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: ListTile(
                              contentPadding: const EdgeInsetsDirectional.only(
                                start: 16,
                                end: 8,
                              ),
                              minTileHeight: 64,
                              selected: selected,
                              selectedTileColor: colors.primaryContainer,
                              leading: item == null
                                  ? fileIconTile(
                                      colors,
                                      directory
                                          ? 'folder'
                                          : fileIconForName(name),
                                      warm: directory,
                                    )
                                  : QuickTransferThumbnail(
                                      item: item,
                                      thumbnails: _thumbnails,
                                      size: 46,
                                    ),
                              title: Text(name),
                              subtitle: directory || size == null
                                  ? null
                                  : Text(formatTransferBytes(size)),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (directory)
                                    const Icon(Icons.chevron_right_rounded),
                                  Checkbox(
                                    semanticLabel: name,
                                    value: selected,
                                    onChanged: _busy || covered
                                        ? null
                                        : (_) => _toggle(entry, parents),
                                  ),
                                ],
                              ),
                              onTap: _busy
                                  ? null
                                  : directory
                                  ? () {
                                      _folders.add(entry);
                                      _loadFolder();
                                    }
                                  : preview ??
                                        (covered
                                            ? null
                                            : () => _toggle(entry, parents)),
                              onLongPress: _busy || covered
                                  ? null
                                  : () => _toggle(entry, parents),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: folder == null && _selected.isEmpty
            ? null
            : Material(
                color: colors.surface,
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(appText('已选 {0} 项', [_selected.length])),
                        ),
                        if (_selected.isNotEmpty)
                          IconButton(
                            tooltip: appText('取消全选'),
                            onPressed: _busy
                                ? null
                                : () => setState(_selected.clear),
                            icon: const Icon(Icons.clear_all_rounded),
                          ),
                        FilledButton(
                          onPressed: _busy || _selected.isEmpty
                              ? null
                              : _addSelection,
                          child: Text(appText('添加所选项目')),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _emptyLocation() => _folderMessage(
    icon: Icons.folder_open_outlined,
    title: '尚未打开文件夹',
    detail: '在 Android 系统界面授权后，即可在「轻」里浏览并选择文件。',
    action: FilledButton.icon(
      onPressed: _pickFolder,
      icon: const Icon(Icons.folder_open_outlined),
      label: Text(appText('打开文件夹')),
    ),
  );

  Widget _folderMessage({
    required IconData icon,
    required String title,
    String? detail,
    Widget? action,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 36, color: colors.primary),
                  const SizedBox(height: 12),
                  Text(
                    appText(title),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium,
                  ),
                  if (detail != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      appText(detail),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ],
                  if (action != null) ...[const SizedBox(height: 16), action],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FolderAddressBar extends StatelessWidget {
  const _FolderAddressBar({
    required this.names,
    required this.onNavigate,
    required this.onAdd,
  });

  final List<String> names;
  final ValueChanged<int>? onNavigate;
  final VoidCallback? onAdd;

  static const _segmentPadding = 7.0;
  static const _separatorWidth = 14.0;
  static const _overflowWidth = 40.0;

  int _firstVisible(BuildContext context, TextStyle style, double available) {
    if (names.length == 1) return 0;
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    final widths = [
      for (final name in names) _segmentWidth(painter, name, style),
    ];
    painter.dispose();
    final fullWidth =
        widths.fold<double>(0, (total, width) => total + width) +
        _separatorWidth * (names.length - 1);
    if (fullWidth <= available) return 0;

    var index = names.length - 1;
    var used = _overflowWidth + _separatorWidth + widths.last;
    while (index > 1 &&
        used + _separatorWidth + widths[index - 1] <= available) {
      used += _separatorWidth + widths[--index];
    }
    return index;
  }

  double _segmentWidth(TextPainter painter, String name, TextStyle style) {
    painter.text = TextSpan(text: name, style: style);
    painter.layout();
    return painter.width.ceilToDouble() + _segmentPadding * 2;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final style = theme.textTheme.bodyMedium ?? const TextStyle(fontSize: 14);
    final currentStyle = style.copyWith(
      color: colors.onSurface,
      fontWeight: FontWeight.w600,
    );
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Material(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 4, end: 2),
          child: Row(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final first = _firstVisible(
                      context,
                      currentStyle,
                      constraints.maxWidth,
                    );
                    final separator = SizedBox(
                      width: _separatorWidth,
                      child: Icon(
                        Icons.chevron_right_rounded,
                        size: 14,
                        color: colors.onSurfaceVariant,
                      ),
                    );
                    return Row(
                      children: [
                        if (first > 0)
                          SizedBox(
                            width: _overflowWidth,
                            height: 48,
                            child: PopupMenuButton<int>(
                              tooltip: appText('跳转到文件夹'),
                              padding: EdgeInsets.zero,
                              enabled: onNavigate != null,
                              onSelected: onNavigate,
                              icon: const Icon(
                                Icons.more_horiz_rounded,
                                size: 20,
                              ),
                              itemBuilder: (_) => [
                                for (var index = 0; index < first; index++)
                                  PopupMenuItem(
                                    value: index,
                                    child: Text(
                                      names[index],
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        for (
                          var index = first;
                          index < names.length;
                          index++
                        ) ...[
                          if (index > 0) separator,
                          if (index == names.length - 1)
                            Flexible(child: _segment(index, currentStyle))
                          else
                            _segment(
                              index,
                              style.copyWith(color: colors.primary),
                            ),
                        ],
                      ],
                    );
                  },
                ),
              ),
              IconButton(
                tooltip: appText('添加整个文件夹'),
                onPressed: onAdd,
                color: colors.primary,
                icon: const Icon(Icons.create_new_folder_outlined),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _segment(int index, TextStyle style) => Tooltip(
    message: names[index],
    excludeFromSemantics: true,
    child: InkWell(
      onTap: onNavigate == null ? null : () => onNavigate!(index),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: _segmentPadding),
        child: SizedBox(
          height: 48,
          child: Align(
            widthFactor: 1,
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              names[index],
              style: style,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
    ),
  );
}
