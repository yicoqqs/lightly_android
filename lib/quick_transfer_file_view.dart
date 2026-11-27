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
    required String? mime,
    required Map<String, Object?>? source,
  }) : media = _media(path, folder, mime, source);

  final List<String> path;
  final bool folder;
  final int? bytes;
  final QuickTransferMediaItem? media;

  String get name => path.last;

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
  });

  final List<QuickTransferFileViewItem> items;
  final QuickTransferThumbnails thumbnails;
  final bool grid;
  final VoidCallback? Function(QuickTransferFileViewItem) onOpen;
  final bool showListCovers;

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
                ? const Icon(Icons.chevron_right_rounded)
                : null,
            onTap: onOpen(item),
          );
        },
      );
    }
    final pixel = 1 / MediaQuery.devicePixelRatioOf(context);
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
          return Material(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            child: InkWell(
              onTap: onOpen(item),
              child: media == null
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
                    ),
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

class QuickTransferIncomingContents extends StatefulWidget {
  const QuickTransferIncomingContents({
    super.key,
    required this.entries,
    required this.methods,
    this.incomingId,
  });

  final List<Map> entries;
  final MethodChannel methods;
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
    for (final (index, entry) in widget.entries.indexed) {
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
                child: Text(
                  _path.isEmpty ? appText('待接收文件') : _path.last,
                  style: Theme.of(context).textTheme.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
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
        onOpen: (item) => item.folder ? () => _openFolder(item.path) : null,
      ),
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ],
  );
}
