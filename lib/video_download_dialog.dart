import 'package:flutter/material.dart';
import 'app_language.dart';

typedef VideoSelection = ({
  Uri url,
  Uri? audioUrl,
  List<Uri> audioBackups,
  String title,
});

class VideoDownloadDialog extends StatelessWidget {
  const VideoDownloadDialog({
    super.key,
    required this.site,
    required this.children,
    this.selection,
    this.forCasting = false,
  });

  final String site;
  final List<Widget> children;
  final VideoSelection? selection;
  final bool forCasting;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return AlertDialog(
      scrollable: true,
      icon: const Icon(Icons.video_file_outlined),
      title: Text(appText('{0}视频解析', [site])),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(appText('取消')),
        ),
        if (selection != null)
          FilledButton.icon(
            onPressed: () => Navigator.pop(context, selection),
            icon: Icon(forCasting ? Icons.cast : Icons.download),
            label: Text(forCasting ? appText('开始投屏') : appText('下载视频')),
          ),
      ],
    );
  }
}

class VideoQualityField extends StatelessWidget {
  const VideoQualityField({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final int? value;
  final Map<int, String> options;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return DropdownButtonFormField<int>(
      key: ValueKey(value),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: appText('清晰度')),
      items: [
        for (final entry in options.entries)
          DropdownMenuItem(value: entry.key, child: Text(entry.value)),
      ],
      onChanged: options.length < 2
          ? null
          : (code) {
              if (code != null && code != value) onChanged(code);
            },
    );
  }
}

class VideoWorkInfo extends StatelessWidget {
  const VideoWorkInfo({super.key, required this.title, required this.author});

  final String title;
  final String author;

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, maxLines: 3, overflow: TextOverflow.ellipsis),
        if (author.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(author, style: Theme.of(context).textTheme.bodySmall),
        ],
      ],
    );
  }
}
