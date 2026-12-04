import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'quick_transfer_file_view.dart';
import 'quick_transfer_media.dart';
import 'quick_transfer_selection_bar.dart';
import 'transfer_format.dart';

class QuickTransferHistoryPage extends StatefulWidget {
  const QuickTransferHistoryPage({super.key, required this.methods});

  final MethodChannel methods;

  @override
  State<QuickTransferHistoryPage> createState() => _QuickTransferHistoryState();
}

class _QuickTransferHistoryState extends State<QuickTransferHistoryPage> {
  late final _receipts = widget.methods.invokeListMethod<Map>('receiveHistory');
  final _selected = <int>{};
  List<Map>? _remainingReceipts;
  bool _selecting = false;
  bool _deleting = false;

  void _setSelecting(bool selecting) {
    setState(() {
      _selecting = selecting;
      _selected.clear();
    });
  }

  void _toggle(int id) => setState(() {
    if (!_selected.add(id)) _selected.remove(id);
  });

  Future<void> _deleteSelected() async {
    if (_deleting || _selected.isEmpty) return;
    setState(() => _deleting = true);
    try {
      final receipts = await widget.methods.invokeListMethod<Map>(
        'deleteReceiveHistory',
        {'ids': _selected.toList()},
      );
      if (!mounted) return;
      if (receipts == null) throw PlatformException(code: 'history_failed');
      setState(() {
        _remainingReceipts = receipts;
        _selected.clear();
        _selecting = false;
      });
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(appText('无法删除接收记录'))));
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<Map>?>(
    future: _receipts,
    builder: (context, snapshot) {
      final items = _remainingReceipts ?? snapshot.data ?? const <Map>[];
      final allSelected = items.isNotEmpty && _selected.length == items.length;
      return PopScope(
        canPop: !_selecting,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && !_deleting) _setSelecting(false);
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(
              _selecting
                  ? appText('已选 {0} 项', [_selected.length])
                  : appText('接收历史'),
            ),
            actions: [
              if (items.isNotEmpty)
                IconButton(
                  tooltip: appText(_selecting ? '退出批量选择' : '批量选择'),
                  isSelected: _selecting,
                  onPressed: _deleting
                      ? null
                      : () => _setSelecting(!_selecting),
                  icon: const Icon(Icons.checklist_rounded),
                  selectedIcon: const Icon(Icons.close_rounded),
                ),
            ],
          ),
          body: SafeArea(
            child: QuickTransferSelectionBar(
              visible: _selecting,
              allSelected: allSelected,
              onSelectAll: _deleting
                  ? null
                  : () => setState(() {
                      if (allSelected) {
                        _selected.clear();
                      } else {
                        _selected.addAll(
                          items.map((receipt) => receipt['id'] as int),
                        );
                      }
                    }),
              onDelete: _selected.isEmpty || _deleting ? null : _deleteSelected,
              child: snapshot.connectionState != ConnectionState.done
                  ? const Center(child: CircularProgressIndicator())
                  : snapshot.hasError
                  ? Center(child: Text(appText('无法读取接收历史')))
                  : items.isEmpty
                  ? Center(child: Text(appText('暂无接收记录')))
                  : ListView.builder(
                      padding: EdgeInsets.only(
                        bottom: QuickTransferSelectionBar.heightOf(context) + 8,
                      ),
                      itemCount: items.length,
                      itemBuilder: (context, index) =>
                          _receiptTile(context, items[index]),
                    ),
            ),
          ),
        ),
      );
    },
  );

  Widget _receiptTile(BuildContext context, Map receipt) {
    final id = receipt['id'] as int;
    final sender = receipt['sender'] as String;
    final date = DateTime.fromMillisecondsSinceEpoch(
      receipt['receivedAt'] as int,
    );
    final labels = MaterialLocalizations.of(context);
    final time =
        '${labels.formatShortDate(date)} ${labels.formatTimeOfDay(TimeOfDay.fromDateTime(date))}';
    final counts = [
      appText('{0} 个文件', [receipt['files']]),
      if ((receipt['folders'] as int) > 0)
        appText('{0} 个文件夹', [receipt['folders']]),
      formatTransferBytes(receipt['bytes'] as int),
    ].join(' · ');
    return ListTile(
      key: ValueKey(id),
      leading: const Icon(Icons.download_done_rounded),
      title: Text(sender),
      subtitle: Text('$time\n$counts\n${receipt['location']}'),
      selected: _selected.contains(id),
      trailing: SizedBox(
        width: 48,
        child: _selecting
            ? Checkbox(
                value: _selected.contains(id),
                shape: const CircleBorder(),
                onChanged: _deleting ? null : (_) => _toggle(id),
              )
            : const Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Icon(Icons.chevron_right_rounded),
              ),
      ),
      onLongPress: _deleting
          ? null
          : () => setState(() {
              _selecting = true;
              _selected.add(id);
            }),
      onTap: _deleting
          ? null
          : _selecting
          ? () => _toggle(id)
          : () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => QuickTransferReceiptPage(
                  methods: widget.methods,
                  id: id,
                  title: sender,
                  location: receipt['location'] as String,
                ),
              ),
            ),
    );
  }
}

class QuickTransferReceiptPage extends StatefulWidget {
  const QuickTransferReceiptPage({
    super.key,
    required this.methods,
    required this.id,
    required this.title,
    required this.location,
    this.path = const [],
    this.initialGrid = false,
  });

  final MethodChannel methods;
  final int id;
  final String title;
  final String location;
  final List<String> path;
  final bool initialGrid;

  @override
  State<QuickTransferReceiptPage> createState() => _ReceiptContentsState();
}

class _ReceiptContentsState extends State<QuickTransferReceiptPage> {
  late final _thumbnails = QuickTransferThumbnails(widget.methods);
  late var _contents = _loadContents();
  late bool _grid = widget.initialGrid;
  bool _extracting = false;

  static const _textExtensions = {
    'txt',
    'text',
    'md',
    'markdown',
    'yaml',
    'yml',
    'json',
    'jsonl',
    'xml',
    'csv',
    'tsv',
    'ini',
    'conf',
    'cfg',
    'config',
    'log',
    'toml',
    'properties',
    'html',
    'htm',
    'css',
    'js',
    'jsx',
    'tsx',
    'py',
    'dart',
    'java',
    'kt',
    'c',
    'cpp',
    'h',
    'cs',
    'go',
    'rs',
    'php',
    'sql',
    'sh',
    'bat',
    'ps1',
    'srt',
    'ass',
    'ssa',
    'vtt',
    'lrc',
    'cue',
  };

  Future<List<QuickTransferFileViewItem>> _loadContents() async {
    final entries = await widget.methods.invokeListMethod<Map>(
      'receiveHistoryContents',
      {'id': widget.id, 'path': widget.path},
    );
    return (entries ?? const <Map>[]).map((entry) {
      final path = [...widget.path, entry['name'] as String];
      return QuickTransferFileViewItem(
        path: path,
        folder: entry['folder'] == true,
        bytes: entry['bytes'] as int?,
        mime: entry['mime'] as String?,
        source: {'receiptId': widget.id, 'path': path},
      );
    }).toList();
  }

  Future<void> _preview(
    QuickTransferMediaItem item,
    List<QuickTransferFileViewItem> items,
  ) async {
    await openQuickTransferGallery(
      context,
      _thumbnails,
      items.map((entry) => entry.media).whereType<QuickTransferMediaItem>(),
      item,
    );
    if (mounted) setState(() {});
  }

  Future<void> _openFolder(List<String> path) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => QuickTransferReceiptPage(
            methods: widget.methods,
            id: widget.id,
            title: path.last,
            location: widget.location,
            path: path,
            initialGrid: _grid,
          ),
        ),
      );

  VoidCallback? _fileAction(
    QuickTransferFileViewItem item,
    List<QuickTransferFileViewItem> items,
  ) {
    if (_extracting) return null;
    if (item.folder) return () => _openFolder(item.path);
    if (item.extension == 'apk') return () => _installApk(item);
    if (item.extension == 'zip') return () => _extractZip(item);
    if (item.media case final media?) return () => _preview(media, items);
    if (_textExtensions.contains(item.extension) ||
        (item.mime?.startsWith('text/') ?? false)) {
      return () => Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => _ReceiptTextPage(methods: widget.methods, item: item),
        ),
      );
    }
    return null;
  }

  void _showFileError(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(appText(message))));
  }

  Future<void> _installApk(QuickTransferFileViewItem item) async {
    try {
      await openQuickTransferFile<void>(
        context,
        widget.methods,
        'installTransferApk',
        item.source!,
      );
    } on PlatformException {
      if (mounted) _showFileError('无法打开 APK 安装程序');
    }
  }

  Future<void> _extractZip(QuickTransferFileViewItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('解压 ZIP')),
        content: Text(item.name),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('解压到当前文件夹')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _extracting) return;
    setState(() => _extracting = true);
    String? folder;
    try {
      folder = await openQuickTransferFile<String>(
        context,
        widget.methods,
        'extractTransferZip',
        item.source!,
        write: true,
      );
    } on PlatformException catch (error) {
      if (mounted) {
        _showFileError(switch (error.code) {
          'archive_invalid' => 'ZIP 文件为空、损坏或需要密码',
          'archive_limit' => 'ZIP 解压内容超出限制',
          'cleanup_failed' => '解压失败，部分文件可能仍留在目标文件夹',
          'transfer_folder_mismatch' => '所选文件夹中找不到这次接收的文件',
          _ => '无法解压此 ZIP 文件',
        });
      }
    } finally {
      if (mounted) setState(() => _extracting = false);
    }
    if (!mounted || folder == null) return;
    final refreshed = _loadContents();
    setState(() {
      _contents = refreshed;
    });
    await _openFolder([...widget.path, folder]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      actions: [
        QuickTransferFileViewToggle(
          grid: _grid,
          onPressed: () => setState(() => _grid = !_grid),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SelectableText([widget.location, ...widget.path].join('/')),
          ),
          if (_extracting)
            LinearProgressIndicator(semanticsLabel: appText('正在解压 ZIP…')),
          Expanded(
            child: FutureBuilder<List<QuickTransferFileViewItem>>(
              future: _contents,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(child: Text(appText('无法读取接收历史')));
                }
                final items =
                    snapshot.data ?? const <QuickTransferFileViewItem>[];
                return CustomScrollView(
                  slivers: [
                    QuickTransferFileView(
                      items: items,
                      thumbnails: _thumbnails,
                      grid: _grid,
                      onOpen: (item) => _fileAction(item, items),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

class _ReceiptTextPage extends StatefulWidget {
  const _ReceiptTextPage({required this.methods, required this.item});

  final MethodChannel methods;
  final QuickTransferFileViewItem item;

  @override
  State<_ReceiptTextPage> createState() => _ReceiptTextPageState();
}

class _ReceiptTextPageState extends State<_ReceiptTextPage> {
  late final _preview = openQuickTransferFile<Map>(
    context,
    widget.methods,
    'previewTransferText',
    widget.item.source!,
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.item.name)),
    body: SafeArea(
      child: FutureBuilder<Map?>(
        future: _preview,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final text = snapshot.data?['text'] as String?;
          if (text == null || text.isEmpty) {
            return Center(
              child: Text(appText(text == null ? '无法预览此文本文件' : '文本文件为空')),
            );
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (snapshot.data?['truncated'] == true)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(appText('文件较大，仅预览开头内容')),
                  ),
                SelectableText(
                  text,
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}
