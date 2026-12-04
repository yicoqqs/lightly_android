import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'file_icon.dart';
import 'quick_transfer_media.dart';
import 'transfer_format.dart';

class QuickTransferFileViewItem {
  QuickTransferFileViewItem({
    required this.path,
    required this.folder,
    required this.bytes,
    required this.mime,
    required this.source,
  }) : media = _media(path, folder, mime, source);

  final List<String> path;
  final bool folder;
  final int? bytes;
  final String? mime;
  final Map<String, Object?>? source;
  final QuickTransferMediaItem? media;

  String get name => path.last;
  String get extension {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  }

  static QuickTransferMediaItem? _media(
    List<String> path,
    bool folder,
    String? mime,
    Map<String, Object?>? source,
  ) {
    if (folder || source == null) return null;
    final media = QuickTransferMedia.forFile(path.last, mime);
    return media == null
        ? null
        : QuickTransferMediaItem(
            key: path.join('/'),
            name: path.last,
            media: media,
            source: source,
          );
  }
}

class QuickTransferFileViewToggle extends StatelessWidget {
  const QuickTransferFileViewToggle({
    super.key,
    required this.grid,
    required this.onPressed,
  });

  final bool grid;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: appText(grid ? '列表视图' : '缩略图视图'),
    onPressed: onPressed,
    icon: Icon(grid ? Icons.view_list_outlined : Icons.grid_view_rounded),
  );
}

class QuickTransferFileView extends StatelessWidget {
  const QuickTransferFileView({
    super.key,
    required this.items,
    required this.thumbnails,
    required this.grid,
    required this.onOpen,
    this.showListCovers = true,
    this.selectionControl,
  });

  final List<QuickTransferFileViewItem> items;
  final QuickTransferThumbnails thumbnails;
  final bool grid;
  final VoidCallback? Function(QuickTransferFileViewItem) onOpen;
  final bool showListCovers;
  final Widget Function(QuickTransferFileViewItem)? selectionControl;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Center(child: Text(appText('此目录为空'))),
        ),
      );
    }
    if (!grid) {
      return SliverList.builder(
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          final media = item.media;
          final control = selectionControl?.call(item);
          return ListTile(
            leading: showListCovers && media != null
                ? QuickTransferThumbnail(
                    item: media,
                    thumbnails: thumbnails,
                    size: 46,
                  )
                : _icon(context, item),
            title: Text(
              item.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: item.bytes == null
                ? null
                : Text(formatTransferBytes(item.bytes!)),
            trailing: item.folder
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.chevron_right_rounded),
                      if (control != null) control,
                    ],
                  )
                : control,
            onTap: onOpen(item),
          );
        },
      );
    }
    final pixel = 1 / MediaQuery.devicePixelRatioOf(context);
    final colors = Theme.of(context).colorScheme;
    return SliverPadding(
      padding: EdgeInsets.symmetric(horizontal: pixel),
      sliver: SliverGrid.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: pixel,
          mainAxisSpacing: pixel,
        ),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          final media = item.media;
          final content = media == null
              ? Padding(
                  padding: const EdgeInsets.all(6),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _icon(context, item),
                      const SizedBox(height: 4),
                      Flexible(
                        child: Text(
                          item.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ],
                  ),
                )
              : Semantics(
                  label: item.name,
                  child: QuickTransferThumbnail(
                    item: media,
                    thumbnails: thumbnails,
                  ),
                );
          return Material(
            color: colors.surfaceContainerHigh,
            child: Stack(
              fit: StackFit.expand,
              children: [
                InkWell(onTap: onOpen(item), child: content),
                if (selectionControl?.call(item) case final control?)
                  PositionedDirectional(top: 0, end: 0, child: control),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _icon(BuildContext context, QuickTransferFileViewItem item) =>
      fileIconTile(
        Theme.of(context).colorScheme,
        item.folder ? 'folder' : fileIconForName(item.name),
        warm: item.folder,
      );
}

class QuickTransferIncomingManifest {
  QuickTransferIncomingManifest(this.entries);

  final List<Map> entries;
  late final _byPath = _indexSelectableItems();

  List<int> indicesFor(List<String> path) =>
      _byPath[path.join('/')] ?? const [];
  List<int> get all => indicesFor(const []);

  Map<String, List<int>> _indexSelectableItems() {
    final paths = [
      for (final entry in entries) (entry['path'] as List).cast<String>(),
    ];
    final parents = {
      for (final path in paths) path.take(path.length - 1).join('/'),
    };
    final indexed = <String, List<int>>{};
    for (final (index, path) in paths.indexed) {
      // A folder checkbox selects its descendants. Empty folders are selectable items.
      if (parents.contains(path.join('/'))) continue;
      for (var depth = 0; depth <= path.length; depth++) {
        (indexed[path.take(depth).join('/')] ??= []).add(index);
      }
    }
    return indexed;
  }
}

class QuickTransferIncomingContents extends StatefulWidget {
  const QuickTransferIncomingContents({
    super.key,
    required this.manifest,
    required this.methods,
    required this.selected,
    required this.onSelectionChanged,
    required this.selectionEnabled,
    this.incomingId,
  });

  final QuickTransferIncomingManifest manifest;
  final MethodChannel methods;
  final Set<int> selected;
  final ValueChanged<Set<int>> onSelectionChanged;
  final bool selectionEnabled;
  final String? incomingId;

  @override
  State<QuickTransferIncomingContents> createState() =>
      _IncomingContentsState();
}

class _IncomingContentsState extends State<QuickTransferIncomingContents> {
  late final _thumbnails = QuickTransferThumbnails(widget.methods);
  late final _folders = _groupEntries();
  List<String> _path = const [];
  bool _grid = false;

  Map<String, List<QuickTransferFileViewItem>> _groupEntries() {
    final folders = <String, List<QuickTransferFileViewItem>>{};
    for (final (index, entry) in widget.manifest.entries.indexed) {
      final path = (entry['path'] as List).cast<String>();
      final parent = path.take(path.length - 1).join('/');
      final source = widget.incomingId == null
          ? null
          : {'incomingId': widget.incomingId, 'index': index};
      (folders[parent] ??= []).add(
        QuickTransferFileViewItem(
          path: path,
          folder: entry['folder'] == true,
          bytes: entry['bytes'] as int?,
          mime: entry['mime'] as String?,
          source: source,
        ),
      );
    }
    return folders;
  }

  void _toggle(List<int> indices) {
    final selected = {...widget.selected};
    if (indices.every(selected.contains)) {
      selected.removeAll(indices);
    } else {
      selected.addAll(indices);
    }
    widget.onSelectionChanged(selected);
  }

  Widget _checkItem(QuickTransferFileViewItem item) {
    final indices = widget.manifest.indicesFor(item.path);
    final checked = indices.every(widget.selected.contains);
    final partial = !checked && indices.any(widget.selected.contains);
    final overMedia = _grid && item.media != null;
    final colors = Theme.of(context).colorScheme;
    return Checkbox(
      value: partial ? null : checked,
      tristate: item.folder,
      semanticLabel: item.name,
      shape: const CircleBorder(),
      side: overMedia
          ? const WidgetStateBorderSide.fromMap({
              WidgetState.disabled: BorderSide(
                color: Colors.white54,
                width: 1.5,
              ),
              WidgetState.any: BorderSide(color: Colors.white, width: 1.5),
            })
          : null,
      fillColor: overMedia
          ? WidgetStateProperty.resolveWith(
              (states) =>
                  states.contains(WidgetState.selected) &&
                      !states.contains(WidgetState.disabled)
                  ? colors.primary
                  : const Color(0x99252125),
            )
          : null,
      checkColor: overMedia
          ? (widget.selectionEnabled ? colors.onPrimary : Colors.white70)
          : null,
      onChanged: widget.selectionEnabled ? (_) => _toggle(indices) : null,
    );
  }

  void _openFolder(List<String> path) {
    Scrollable.of(context).position.jumpTo(0);
    setState(() => _path = path);
  }

  @override
  Widget build(BuildContext context) => SliverMainAxisGroup(
    slivers: [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              if (_path.isNotEmpty)
                IconButton(
                  tooltip: appText('返回上级文件夹'),
                  onPressed: () =>
                      _openFolder(_path.sublist(0, _path.length - 1)),
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _path.isEmpty ? appText('待接收文件') : _path.last,
                      style: Theme.of(context).textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (widget.selected.isNotEmpty)
                      Text(
                        appText('已选择 {0} / {1} 项', [
                          widget.selected.length,
                          widget.manifest.all.length,
                        ]),
                      ),
                  ],
                ),
              ),
              TextButton(
                onPressed:
                    widget.selectionEnabled && widget.manifest.all.isNotEmpty
                    ? () => _toggle(widget.manifest.all)
                    : null,
                child: Text(
                  appText(
                    widget.selected.isNotEmpty &&
                            widget.selected.length == widget.manifest.all.length
                        ? '取消全选'
                        : '全选',
                  ),
                ),
              ),
              QuickTransferFileViewToggle(
                grid: _grid,
                onPressed: () => setState(() => _grid = !_grid),
              ),
            ],
          ),
        ),
      ),
      QuickTransferFileView(
        items: _folders[_path.join('/')] ?? const [],
        thumbnails: _thumbnails,
        grid: _grid,
        showListCovers: false,
        onOpen: (item) => item.folder
            ? () => _openFolder(item.path)
            : widget.selectionEnabled
            ? () => _toggle(widget.manifest.indicesFor(item.path))
            : null,
        selectionControl: _checkItem,
      ),
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ],
  );
}
