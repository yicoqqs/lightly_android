import 'package:flutter/material.dart';

import 'file_icon.dart';
import 'file_preview_list.dart';
import 'transfer_format.dart';
import 'app_language.dart';

typedef BtFileSelection = ({String torrent, List<int> indices});

class BtFileDialog extends StatefulWidget {
  const BtFileDialog({
    super.key,
    required this.preview,
    required this.title,
    required this.loading,
    this.onPreviewReady,
  });

  final Future<Map<String, dynamic>> preview;
  final String title;
  final String loading;
  final VoidCallback? onPreviewReady;

  @override
  State<BtFileDialog> createState() => _BtFileDialogState();
}

class _BtFileDialogState extends State<BtFileDialog> {
  final _scroll = ScrollController();
  final _selected = <int>{};
  late final _preview = widget.preview.then((result) {
    if (result case {'torrent': final String torrent, 'files': final List files}
        when mounted &&
            torrent.isNotEmpty &&
            files.isNotEmpty &&
            (ModalRoute.of(context)?.isCurrent ?? true)) {
      widget.onPreviewReady?.call();
    }
    return result;
  });

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return FutureBuilder(
      future: _preview,
      builder: (context, snapshot) {
        final loading = snapshot.connectionState != ConnectionState.done;
        final files = snapshot.data?['files'] as List? ?? const [];
        final torrent = snapshot.data?['torrent'] as String?;
        return Dialog(
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            width: 640,
            height: 540,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 10, 8),
                  child: Row(
                    children: [
                      fileIconTile(colors, 'magnet', highlighted: true),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          widget.title,
                          style: theme.textTheme.titleMedium,
                        ),
                      ),
                      IconButton(
                        tooltip: appText('关闭预览'),
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                if (!loading && !snapshot.hasError)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Row(
                          children: [
                            const Icon(Icons.folder_open_outlined, size: 18),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                appText('文件列表'),
                                style: theme.textTheme.titleSmall,
                              ),
                            ),
                            Text(
                              appText('{0} 项', [files.length]),
                              style: theme.textTheme.labelMedium,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (loading) const LinearProgressIndicator(minHeight: 2),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                    child: Material(
                      color: colors.surface,
                      shape: RoundedRectangleBorder(
                        side: BorderSide(color: colors.outlineVariant),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: loading || snapshot.hasError || files.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text(
                                  loading
                                      ? widget.loading
                                      : snapshot.error?.toString() ??
                                            appText('没有可下载的文件'),
                                  textAlign: TextAlign.center,
                                  maxLines: 4,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                          : FilePreviewList(
                              controller: _scroll,
                              itemCount: files.length,
                              itemBuilder: (_, index) =>
                                  _fileRow(files[index] as Map, colors),
                            ),
                    ),
                  ),
                ),
                Divider(height: 1, color: colors.outlineVariant),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 16, 6),
                  child: OverflowBar(
                    alignment: MainAxisAlignment.end,
                    spacing: 8,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(appText('取消')),
                      ),
                      FilledButton(
                        onPressed: torrent == null || _selected.isEmpty
                            ? null
                            : () => Navigator.pop(context, (
                                torrent: torrent,
                                indices: _selected.toList()..sort(),
                              )),
                        child: Text(appText('下载已选文件（{0}）', [_selected.length])),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _fileRow(Map file, ColorScheme colors) {
    final path = file['path'] as String;
    final id = file['index'] as int;
    final icon = fileIconForName(path);
    final selected = _selected.contains(id);
    void select(bool? checked) => setState(() {
      if (checked == true) {
        _selected.add(id);
      } else {
        _selected.remove(id);
      }
    });

    return ListTile(
      contentPadding: const EdgeInsets.only(left: 12, right: 2),
      visualDensity: VisualDensity.compact,
      selected: selected,
      selectedTileColor: colors.primaryContainer.withValues(alpha: 0.55),
      hoverColor: colors.surfaceContainerHigh.withValues(alpha: 0.65),
      leading: fileIconTile(
        colors,
        icon,
        highlighted: icon != 'file',
        warm: icon == 'file-archive',
      ),
      title: Tooltip(
        message: path,
        child: Text(path, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      subtitle: Text(formatTransferBytes(file['length'] as int)),
      onTap: () => select(!selected),
      trailing: Checkbox(
        semanticLabel: appText('选择 {0}', [path]),
        value: selected,
        onChanged: select,
      ),
    );
  }
}
