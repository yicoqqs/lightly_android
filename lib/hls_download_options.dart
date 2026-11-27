import 'package:flutter/material.dart';

import 'hls_download.dart';
import 'video_download_dialog.dart';
import 'app_language.dart';

typedef HlsDownloadSelection = ({String filename, HlsVariant? variant});

final _invalidFilename = RegExp(r'[\\/:*?"<>|\x00-\x1f]');
final _videoExtension = RegExp(r'\.(m3u8|mpd|mp4|ts)$', caseSensitive: false);
final _trailingDots = RegExp(r'[.\s]+$');

String _fileStem(String name) => name
    .trim()
    .replaceFirst(_videoExtension, '')
    .replaceFirst(_trailingDots, '');

String suggestedHlsName(String name) {
  final cleaned = _fileStem(name.replaceAll(_invalidFilename, ' ')).trim();
  final short = String.fromCharCodes(cleaned.runes.take(55)).trim();
  return short.isEmpty ? appText('网页视频') : short;
}

class HlsDownloadOptions extends StatefulWidget {
  const HlsDownloadOptions({
    super.key,
    required this.filename,
    required this.variants,
    required this.qualityUnavailable,
  });

  final String filename;
  final List<HlsVariant> variants;
  final bool qualityUnavailable;

  @override
  State<HlsDownloadOptions> createState() => _HlsDownloadOptionsState();
}

class _HlsDownloadOptionsState extends State<HlsDownloadOptions> {
  late final _filename = TextEditingController(text: widget.filename);
  String? _filenameError;
  int _quality = 0;

  @override
  void dispose() {
    _filename.dispose();
    super.dispose();
  }

  void _confirm() {
    final filename = _fileStem(_filename.text);
    final error = switch (filename) {
      '' => appText('请输入文件名'),
      _ when _invalidFilename.hasMatch(filename) => appText('文件名中含有不可用的字符'),
      _ when filename.runes.length > 60 => appText('文件名最多 60 个字符'),
      _ => null,
    };
    if (error != null) {
      setState(() => _filenameError = error);
      return;
    }
    Navigator.pop<HlsDownloadSelection>(context, (
      filename: filename,
      variant: widget.variants.isEmpty ? null : widget.variants[_quality],
    ));
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return AlertDialog(
      scrollable: true,
      title: Text(appText('下载选项')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.variants.length > 1) ...[
            VideoQualityField(
              value: _quality,
              options: {
                for (final (index, variant) in widget.variants.indexed)
                  index: variant.label,
              },
              onChanged: (value) => setState(() => _quality = value),
            ),
            const SizedBox(height: 16),
          ],
          if (widget.qualityUnavailable) ...[
            Text(appText('暂时无法读取清晰度，下载时将使用默认线路。')),
            const SizedBox(height: 12),
          ],
          TextField(
            controller: _filename,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _confirm(),
            onChanged: (_) {
              if (_filenameError != null) setState(() => _filenameError = null);
            },
            decoration: InputDecoration(
              labelText: appText('保存文件名'),
              helperText: appText('扩展名根据下载格式自动添加'),
              errorText: _filenameError,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(appText('取消')),
        ),
        FilledButton(onPressed: _confirm, child: Text(appText('开始下载'))),
      ],
    );
  }
}
