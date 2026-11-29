import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'file_icon.dart';
import 'quick_transfer_media.dart';
import 'quick_transfer_selection_bar.dart';
import 'transfer_format.dart';

class QuickTransferSendEntry {
  QuickTransferSendEntry.fromMap(Map value)
    : path = (value['path'] as List).cast<String>(),
      folder = value['folder'] == true,
      bytes = value['bytes'] as int?,
      mime = value['mime'] as String?,
      mediaKey = value['mediaKey'] as String?;

  final List<String> path;
  final bool folder;
  final int? bytes;
  final String? mime;
  final String? mediaKey;

  String get name => path.last;
  String get key => path.join('/');
  String get parent => path.take(path.length - 1).join('/');
  QuickTransferMedia? get media =>
      folder ? null : QuickTransferMedia.forFile(name, mime);

  QuickTransferMediaItem? get mediaItem {
    final type = media;
    if (type == null) return null;
    return QuickTransferMediaItem(
      key: '$key\u0000${mediaKey ?? ''}',
      name: name,
      media: type,
      source: {'path': path, if (mediaKey != null) 'mediaKey': mediaKey},
    );
  }
}

class QuickTransferSendContents extends StatefulWidget {
  const QuickTransferSendContents({
    super.key,
    required this.header,
    required this.title,
    required this.entries,
    required this.methods,
    this.showEntries = true,
    this.summary,
    this.onRemove,
  });

  final Widget header;
  final String title;
  final List<QuickTransferSendEntry> entries;
  final MethodChannel methods;
  final bool showEntries;
  final String? summary;
  final ValueChanged<List<List<String>>>? onRemove;

  @override
  State<QuickTransferSendContents> createState() =>
      _QuickTransferSendContentsState();
}

class _QuickTransferSendContentsState extends State<QuickTransferSendContents> {
  final _expanded = <String>{};
  final _checked = <String>{};
  late final _thumbnails = QuickTransferThumbnails(widget.methods);
  late Map<String, List<QuickTransferSendEntry>> _children = _groupEntries();
  bool _grid = true;
  bool _selecting = false;

  Map<String, List<QuickTransferSendEntry>> _groupEntries() {
    final children = <String, List<QuickTransferSendEntry>>{};
    for (final entry in widget.entries) {
      (children[entry.parent] ??= []).add(entry);
    }
    return children;
  }

  @override
  void didUpdateWidget(covariant QuickTransferSendContents oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.entries, oldWidget.entries)) {
      _children = _groupEntries();
      _expanded.retainWhere(_children.containsKey);
      final keys = widget.entries.map((entry) => entry.key).toSet();
      _checked.retainAll(keys);
      if (keys.isEmpty) _selecting = false;
    }
    if (widget.onRemove == null) {
      _selecting = false;
      _checked.clear();
    }
  }

  void _toggleCheck(QuickTransferSendEntry entry) {
    setState(() {
      if (!_checked.add(entry.key)) _checked.remove(entry.key);
    });
  }

  void _toggleFolder(QuickTransferSendEntry entry) {
    setState(() {
      if (!_expanded.add(entry.key)) _expanded.remove(entry.key);
    });
  }

  void _toggleBatch() {
    setState(() {
      _selecting = !_selecting;
      _checked.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final visible = <QuickTransferSendEntry>[];
    void addChildren(String parent) {
      for (final child
          in _children[parent] ?? const <QuickTransferSendEntry>[]) {
        visible.add(child);
        if (_expanded.contains(child.key)) addChildren(child.key);
      }
    }

    if (widget.showEntries) addChildren('');
    final media = {
      for (final entry in visible)
        if (entry.mediaItem case final item?) entry.key: item,
    };
    final colors = Theme.of(context).colorScheme;
    final toolbarHeight = QuickTransferSelectionBar.heightOf(context);
    final pixel = 1 / MediaQuery.devicePixelRatioOf(context);
    final showContents =
        widget.showEntries && (widget.onRemove != null || visible.isNotEmpty);
    final canSelect = widget.onRemove != null && visible.isNotEmpty;
    final slivers = [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
        sliver: SliverToBoxAdapter(child: widget.header),
      ),
      if (showContents)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(start: 8),
                        child: Text(
                          _selecting
                              ? appText('已选 {0} 项', [_checked.length])
                              : appText(widget.title),
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ),
                    if (widget.entries.isNotEmpty) ...[
                      IconButton(
                        tooltip: appText(_grid ? '列表视图' : '表格视图'),
                        onPressed: () => setState(() => _grid = !_grid),
                        icon: Icon(
                          _grid
                              ? Icons.view_list_outlined
                              : Icons.grid_view_rounded,
                        ),
                      ),
                      if (widget.onRemove != null)
                        IconButton(
                          tooltip: appText(_selecting ? '退出批量选择' : '批量选择'),
                          isSelected: _selecting,
                          onPressed: _toggleBatch,
                          icon: const Icon(Icons.checklist_rounded),
                        ),
                    ],
                  ],
                ),
                if (widget.summary case final summary?)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: 8,
                      bottom: 8,
                    ),
                    child: Text(
                      summary,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ),
                if (widget.entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 12, 8, 24),
                    child: Text(
                      appText('尚未选择文件'),
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ),
              ],
            ),
          ),
        ),
      if (_grid)
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: pixel),
          sliver: SliverGrid.builder(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: pixel,
              crossAxisSpacing: pixel,
            ),
            itemCount: visible.length,
            itemBuilder: (_, index) {
              final entry = visible[index];
              final item = media[entry.key];
              return item == null
                  ? _gridItem(entry)
                  : _mediaTile(
                      entry,
                      item,
                      () => openQuickTransferGallery(
                        context,
                        _thumbnails,
                        media.values,
                        item,
                      ),
                    );
            },
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverList.separated(
            itemCount: visible.length,
            separatorBuilder: (_, _) => const Divider(height: 1, indent: 52),
            itemBuilder: (_, index) {
              final entry = visible[index];
              final item = media[entry.key];
              return _listItem(
                entry,
                item,
                item == null
                    ? null
                    : () => openQuickTransferGallery(
                        context,
                        _thumbnails,
                        media.values,
                        item,
                      ),
              );
            },
          ),
        ),
      SliverToBoxAdapter(
        child: SizedBox(height: canSelect ? toolbarHeight + 8 : 28),
      ),
    ];
    final allVisible =
        visible.isNotEmpty &&
        visible.every((entry) => _checked.contains(entry.key));
    final remove = widget.onRemove;
    return QuickTransferSelectionBar(
      visible: _selecting && widget.showEntries,
      allSelected: allVisible,
      onSelectAll: () => setState(() {
        if (allVisible) {
          _checked.clear();
        } else {
          _checked.addAll(visible.map((entry) => entry.key));
        }
      }),
      onDelete: _checked.isEmpty || remove == null
          ? null
          : () => remove([
              for (final entry in widget.entries)
                if (_checked.contains(entry.key)) entry.path,
            ]),
      child: CustomScrollView(slivers: slivers),
    );
  }

  Widget _icon(QuickTransferSendEntry entry) => fileIconTile(
    Theme.of(context).colorScheme,
    entry.folder ? 'folder' : fileIconForName(entry.name),
    warm: entry.folder,
  );

  Widget? _folderButton(QuickTransferSendEntry entry) {
    if (!_children.containsKey(entry.key)) return null;
    final expanded = _expanded.contains(entry.key);
    return IconButton(
      tooltip: appText(expanded ? '折叠 {0}' : '展开 {0}', [entry.name]),
      onPressed: () => _toggleFolder(entry),
      icon: Icon(
        expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
      ),
    );
  }

  Widget? _removeButton(QuickTransferSendEntry entry) => widget.onRemove == null
      ? null
      : IconButton(
          tooltip: appText('移除 {0}', [entry.name]),
          onPressed: () => widget.onRemove!([entry.path]),
          icon: const Icon(Icons.close_rounded, size: 19),
        );

  static const _overlayShape = ShapeDecoration(
    shape: CircleBorder(),
    color: Color(0xb3252125),
  );

  Widget _overlayIcon(IconData icon) => DecoratedBox(
    decoration: _overlayShape,
    child: Padding(
      padding: const EdgeInsets.all(5),
      child: Icon(icon, color: Colors.white, size: 16),
    ),
  );

  Widget _checkbox(QuickTransferSendEntry entry, {bool overMedia = false}) =>
      Checkbox(
        semanticLabel: entry.name,
        shape: const CircleBorder(),
        side: overMedia
            ? const BorderSide(color: Colors.white70, width: 2)
            : null,
        value: _checked.contains(entry.key),
        onChanged: (_) => _toggleCheck(entry),
      );

  VoidCallback? _entryTap(
    QuickTransferSendEntry entry, [
    VoidCallback? preview,
  ]) => _selecting
      ? () => _toggleCheck(entry)
      : _children.containsKey(entry.key)
      ? () => _toggleFolder(entry)
      : preview;

  VoidCallback? _entryHold(QuickTransferSendEntry entry) =>
      widget.onRemove == null
      ? null
      : () => setState(() {
          _selecting = true;
          _checked.add(entry.key);
        });

  Widget _listItem(
    QuickTransferSendEntry entry,
    QuickTransferMediaItem? item,
    VoidCallback? preview,
  ) {
    final actions = [
      ?_folderButton(entry),
      if (_selecting && preview != null)
        IconButton(
          tooltip: item!.media.label,
          onPressed: preview,
          icon: const Icon(Icons.open_in_full_rounded, size: 18),
        ),
      if (_selecting) _checkbox(entry) else ?_removeButton(entry),
    ];
    return ListTile(
      contentPadding: EdgeInsetsDirectional.only(
        start: 8 + (entry.path.length - 1).clamp(0, 5) * 10.0,
      ),
      leading: item == null
          ? _icon(entry)
          : QuickTransferThumbnail(
              item: item,
              thumbnails: _thumbnails,
              size: 46,
            ),
      title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: entry.bytes == null
          ? null
          : Text(formatTransferBytes(entry.bytes!)),
      trailing: actions.isEmpty
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: actions),
      onTap: _entryTap(entry, preview),
      onLongPress: _entryHold(entry),
    );
  }

  Widget _mediaTile(
    QuickTransferSendEntry entry,
    QuickTransferMediaItem item,
    VoidCallback preview,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      label: entry.name,
      child: Material(
        color: colors.surfaceContainerLow,
        clipBehavior: Clip.hardEdge,
        child: InkWell(
          onTap: _entryTap(entry, preview),
          onLongPress: _entryHold(entry),
          child: Stack(
            fit: StackFit.expand,
            children: [
              QuickTransferThumbnail(item: item, thumbnails: _thumbnails),
              if (_selecting) ...[
                PositionedDirectional(
                  top: 2,
                  start: 2,
                  child: IconButton(
                    tooltip: item.media.label,
                    onPressed: preview,
                    icon: _overlayIcon(Icons.open_in_full_rounded),
                  ),
                ),
                PositionedDirectional(
                  top: 2,
                  end: 2,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      const DecoratedBox(
                        decoration: _overlayShape,
                        child: SizedBox.square(dimension: 26),
                      ),
                      _checkbox(entry, overMedia: true),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _gridItem(QuickTransferSendEntry entry) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final detail = entry.parent.isNotEmpty
        ? entry.parent
        : entry.bytes == null
        ? null
        : formatTransferBytes(entry.bytes!);
    return Material(
      color: colors.surfaceContainerHigh,
      clipBehavior: Clip.hardEdge,
      child: InkWell(
        onTap: _entryTap(entry),
        onLongPress: _entryHold(entry),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(8, 0, 4, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                height: 48,
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: _icon(entry),
                      ),
                    ),
                    if (_selecting) _checkbox(entry) else ?_removeButton(entry),
                  ],
                ),
              ),
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Flexible(
                            child: Text(
                              entry.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          if (detail != null)
                            Flexible(
                              child: Text(
                                detail,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (_folderButton(entry) case final button?)
                      SizedBox(width: 40, child: button),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
