import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';
import 'file_icon.dart';
import 'video_playlist.dart';

enum QuickTransferMedia {
  image(Icons.image_outlined, '查看图片'),
  video(Icons.play_circle_outline_rounded, '播放视频');

  const QuickTransferMedia(this.icon, this._label);
  final IconData icon;
  final String _label;
  String get label => appText(_label);

  static QuickTransferMedia? forFile(String name, [String? mime]) {
    if (mime?.startsWith('image/') == true) return image;
    if (mime?.startsWith('video/') == true) return video;
    if (isPlaylistVideo(name)) return video;
    return fileIconForName(name) == 'file-image' ? image : null;
  }
}

class QuickTransferMediaItem {
  const QuickTransferMediaItem({
    required this.key,
    required this.name,
    required this.media,
    required this.source,
  });

  final String key;
  final String name;
  final QuickTransferMedia media;
  final Map<String, Object?> source;
}

class _MediaCover {
  const _MediaCover(this.bytes, this.durationMs);

  final Uint8List? bytes;
  final int? durationMs;
}

class QuickTransferThumbnails {
  QuickTransferThumbnails(this.methods);

  final MethodChannel methods;
  final _cache = <String, Future<_MediaCover?>>{};

  Future<_MediaCover?> _cover(QuickTransferMediaItem item) {
    final cached = _cache.remove(item.key);
    final requested = cached ?? _readCover(item);
    if (cached == null) {
      requested.then((cover) {
        if (identical(_cache[item.key], requested)) {
          _cache[item.key] = SynchronousFuture(cover);
        }
      });
    }
    _cache[item.key] = requested;
    if (_cache.length > 96) _cache.remove(_cache.keys.first);
    return requested;
  }

  void retry(String key) => _cache.remove(key);

  Future<_MediaCover?> _readCover(
    QuickTransferMediaItem item, {
    bool large = false,
  }) async {
    try {
      final result = await methods
          .invokeMapMethod<String, Object?>('readTransferThumbnail', {
            ...item.source,
            if (item.media == QuickTransferMedia.video) 'video': true,
            if (large) 'large': true,
          });
      if (result == null) return null;
      return _MediaCover(
        result['bytes'] as Uint8List?,
        result['durationMs'] as int?,
      );
    } on PlatformException {
      return null;
    }
  }
}

class QuickTransferThumbnail extends StatelessWidget {
  const QuickTransferThumbnail({
    super.key,
    required this.item,
    required this.thumbnails,
    this.size,
  });

  final QuickTransferMediaItem item;
  final QuickTransferThumbnails thumbnails;
  final double? size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final cover = FutureBuilder<_MediaCover?>(
      key: ValueKey(item.key),
      future: thumbnails._cover(item),
      builder: (context, snapshot) => Stack(
        fit: StackFit.expand,
        children: [
          _coverImage(
            snapshot.data?.bytes,
            BoxFit.cover,
            Icon(item.media.icon, color: colors.onSurfaceVariant),
          ),
          if (item.media == QuickTransferMedia.video)
            PositionedDirectional(
              bottom: 4,
              end: 4,
              child: _VideoBadge(durationMs: snapshot.data?.durationMs),
            ),
        ],
      ),
    );
    final thumbnail = ColoredBox(
      color: colors.surfaceContainerHigh,
      child: cover,
    );
    return size == null
        ? thumbnail
        : ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox.square(dimension: size, child: thumbnail),
          );
  }
}

Widget _coverImage(Uint8List? bytes, BoxFit fit, Widget fallback) =>
    bytes == null
    ? Center(child: fallback)
    : Image.memory(
        bytes,
        fit: fit,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => Center(child: fallback),
      );

class _VideoBadge extends StatelessWidget {
  const _VideoBadge({required this.durationMs});

  final int? durationMs;

  @override
  Widget build(BuildContext context) {
    final seconds = (durationMs ?? 0) ~/ 1000;
    final hours = seconds ~/ 3600;
    final minutes = (seconds ~/ 60 % 60).toString().padLeft(2, '0');
    final remainder = (seconds % 60).toString().padLeft(2, '0');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xba171517),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: durationMs == null
            ? const Icon(
                Icons.play_arrow_rounded,
                color: Colors.white,
                size: 14,
              )
            : Text(
                hours == 0
                    ? '$minutes:$remainder'
                    : '$hours:$minutes:$remainder',
                style: const TextStyle(color: Colors.white, fontSize: 10),
              ),
      ),
    );
  }
}

Future<void> openQuickTransferGallery(
  BuildContext context,
  QuickTransferThumbnails thumbnails,
  Iterable<QuickTransferMediaItem> items,
  QuickTransferMediaItem selected,
) {
  final group = items.toList(growable: false);
  final index = group.indexWhere((item) => item.key == selected.key);
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => _QuickTransferGallery(
        thumbnails: thumbnails,
        items: index < 0 ? [selected] : group,
        start: index < 0 ? 0 : index,
      ),
    ),
  );
}

Future<void> _playVideo(
  BuildContext context,
  QuickTransferThumbnails thumbnails,
  QuickTransferMediaItem item,
  List<QuickTransferMediaItem> videos,
) async {
  try {
    await _readMedia<void>(context, thumbnails, 'playTransferVideo', item, {
      if (videos.length > 1)
        'playlist': [
          for (final video in videos)
            if (video.key != item.key) video.source,
        ],
    });
  } on PlatformException catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            appText(
              error.code == 'transfer_folder_mismatch'
                  ? '所选文件夹中找不到这次接收的文件'
                  : '无法打开此视频',
            ),
          ),
        ),
      );
    }
  }
}

Future<T?> _readMedia<T>(
  BuildContext context,
  QuickTransferThumbnails thumbnails,
  String action,
  QuickTransferMediaItem item, [
  Map<String, Object?> options = const {},
]) => openQuickTransferFile<T>(
  context,
  thumbnails.methods,
  action,
  item.source,
  options: options,
  onLocated: () => thumbnails.retry(item.key),
);

Future<T?> openQuickTransferFile<T>(
  BuildContext context,
  MethodChannel methods,
  String action,
  Map<String, Object?> source, {
  Map<String, Object?> options = const {},
  bool write = false,
  VoidCallback? onLocated,
}) async {
  final arguments = {...source, ...options};
  try {
    return await methods.invokeMethod<T>(action, arguments);
  } on PlatformException catch (error) {
    if (!context.mounted) return null;
    if (error.code != 'transfer_folder_required') rethrow;
    final locate = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(appText('选择接收文件夹')),
        content: Text(
          appText(write ? '请在系统中选中这次接收的保存位置。' : '请在系统中选中这次接收生成的文件夹。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(appText('选择文件夹')),
          ),
        ],
      ),
    );
    if (!context.mounted || locate != true) return null;
    final found = await methods.invokeMethod<bool>('locateTransferReceipt', {
      ...source,
      if (write) 'write': true,
    });
    if (!context.mounted || found != true) return null;
    onLocated?.call();
    return methods.invokeMethod<T>(action, arguments);
  }
}

class _QuickTransferGallery extends StatefulWidget {
  const _QuickTransferGallery({
    required this.thumbnails,
    required this.items,
    required this.start,
  });

  final QuickTransferThumbnails thumbnails;
  final List<QuickTransferMediaItem> items;
  final int start;

  @override
  State<_QuickTransferGallery> createState() => _QuickTransferGalleryState();
}

class _QuickTransferGalleryState extends State<_QuickTransferGallery> {
  late final _pages = PageController(initialPage: widget.start);
  late final _videos = widget.items
      .where((item) => item.media == QuickTransferMedia.video)
      .toList(growable: false);
  late int _position = widget.start;
  final _photos = <int, Future<MemoryImage?>>{};
  bool _zoomed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _prepareNearbyPhotos();
  }

  Future<MemoryImage?> _photo(int index) => _photos.putIfAbsent(index, () {
    final item = widget.items[index];
    final pending = _preparePhoto(
      context,
      widget.thumbnails.methods.invokeMethod<Uint8List>(
        'previewTransferImage',
        item.source,
      ),
    );
    pending.ignore(); // An adjacent photo may never enter the viewport.
    return pending;
  });

  void _prepareNearbyPhotos() {
    _photos.removeWhere((index, _) => (index - _position).abs() > 1);
    for (final index in [_position, _position - 1, _position + 1]) {
      if (index >= 0 &&
          index < widget.items.length &&
          widget.items[index].media == QuickTransferMedia.image) {
        _photo(index);
      }
    }
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const background = Color(0xff161316);
    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(
        centerTitle: true,
        backgroundColor: background,
        foregroundColor: Colors.white,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        title: Text('${_position + 1} / ${widget.items.length}'),
      ),
      body: SafeArea(
        top: false,
        child: PageView.builder(
          controller: _pages,
          itemCount: widget.items.length,
          physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
          onPageChanged: (index) => setState(() {
            _position = index;
            _zoomed = false;
            _prepareNearbyPhotos();
          }),
          itemBuilder: (context, index) {
            final slide = widget.items[index];
            return slide.media == QuickTransferMedia.video
                ? _VideoSlide(
                    key: ValueKey(slide.key),
                    thumbnails: widget.thumbnails,
                    item: slide,
                    videos: _videos,
                    active: index == _position,
                  )
                : _PhotoSlide(
                    key: ValueKey(slide.key),
                    thumbnails: widget.thumbnails,
                    item: slide,
                    preloaded: _photo(index),
                    active: index == _position,
                    zoomed: _zoomed && index == _position,
                    onZoom: (zoomed) {
                      if (index == _position && zoomed != _zoomed) {
                        setState(() => _zoomed = zoomed);
                      }
                    },
                    onSwipe: (direction) {
                      final target = index + direction;
                      if (index == _position &&
                          target >= 0 &&
                          target < widget.items.length) {
                        _pages.animateToPage(
                          target,
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                        );
                      }
                    },
                  );
          },
        ),
      ),
    );
  }
}

Future<MemoryImage?> _preparePhoto(
  BuildContext context,
  Future<Uint8List?> pending,
) async {
  final bytes = await pending;
  if (bytes == null || !context.mounted) return null;
  final image = MemoryImage(bytes);
  var failed = false;
  await precacheImage(image, context, onError: (_, _) => failed = true);
  return failed ? null : image;
}

class _PhotoSlide extends StatefulWidget {
  const _PhotoSlide({
    super.key,
    required this.thumbnails,
    required this.item,
    required this.preloaded,
    required this.active,
    required this.zoomed,
    required this.onZoom,
    required this.onSwipe,
  });

  final QuickTransferThumbnails thumbnails;
  final QuickTransferMediaItem item;
  final Future<MemoryImage?> preloaded;
  final bool active;
  final bool zoomed;
  final ValueChanged<bool> onZoom;
  final ValueChanged<int> onSwipe;

  @override
  State<_PhotoSlide> createState() => _PhotoSlideState();
}

class _PhotoSlideState extends State<_PhotoSlide> {
  final _transform = TransformationController();
  Future<MemoryImage?>? _image;
  Offset? _swipeStart;
  Offset _drag = Offset.zero;

  Future<MemoryImage?> _read() => _preparePhoto(
    context,
    _readMedia<Uint8List>(
      context,
      widget.thumbnails,
      'previewTransferImage',
      widget.item,
    ),
  );

  @override
  void didUpdateWidget(covariant _PhotoSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active)
      _transform.value = Matrix4.identity();
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.active) {
      _image ??= widget.preloaded.onError<PlatformException>((error, trace) {
        if (error.code == 'transfer_folder_required' &&
            mounted &&
            widget.active) {
          return _read();
        }
        Error.throwWithStackTrace(error, trace);
      });
    }
    return InteractiveViewer(
      transformationController: _transform,
      panEnabled: widget.zoomed,
      minScale: 1,
      maxScale: 5,
      onInteractionStart: (details) {
        _swipeStart = details.pointerCount == 1 && !widget.zoomed
            ? details.localFocalPoint
            : null;
        _drag = Offset.zero;
      },
      onInteractionUpdate: (details) {
        if (details.pointerCount != 1) _swipeStart = null;
        if (_swipeStart case final start?)
          _drag = details.localFocalPoint - start;
        widget.onZoom(_transform.value.getMaxScaleOnAxis() > 1.02);
      },
      onInteractionEnd: (details) {
        if (details.pointerCount == 0 &&
            _swipeStart != null &&
            !widget.zoomed &&
            _drag.dx.abs() > 64 &&
            _drag.dx.abs() > _drag.dy.abs() * 1.35) {
          widget.onSwipe(_drag.dx < 0 ? 1 : -1);
        }
        _swipeStart = null;
      },
      child: SizedBox.expand(
        child: FutureBuilder<_MediaCover?>(
          future: widget.thumbnails._cover(widget.item),
          builder: (context, cover) => FutureBuilder<MemoryImage?>(
            future: _image ?? widget.preloaded,
            builder: (context, snapshot) {
              final image = snapshot.data;
              final done = snapshot.connectionState == ConnectionState.done;
              final fallback = _coverImage(
                cover.data?.bytes,
                BoxFit.contain,
                done
                    ? const SizedBox.shrink()
                    : const CircularProgressIndicator(),
              );
              if (image != null) {
                return Image(
                  image: image,
                  fit: BoxFit.contain,
                  frameBuilder: (_, child, frame, _) =>
                      frame == null ? fallback : child,
                  errorBuilder: (_, _, _) => fallback,
                );
              }
              if (!done || !widget.active) return fallback;
              final error = snapshot.error;
              return Stack(
                fit: StackFit.expand,
                children: [
                  fallback,
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: TextButton.icon(
                      onPressed: () => setState(() => _image = _read()),
                      icon: const Icon(Icons.refresh_rounded),
                      label: Text(
                        appText(
                          error is PlatformException &&
                                  error.code == 'transfer_folder_mismatch'
                              ? '所选文件夹中找不到这次接收的文件'
                              : '无法加载图片',
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _VideoSlide extends StatefulWidget {
  const _VideoSlide({
    super.key,
    required this.thumbnails,
    required this.item,
    required this.videos,
    required this.active,
  });

  final QuickTransferThumbnails thumbnails;
  final QuickTransferMediaItem item;
  final List<QuickTransferMediaItem> videos;
  final bool active;

  @override
  State<_VideoSlide> createState() => _VideoSlideState();
}

class _VideoSlideState extends State<_VideoSlide> {
  Future<_MediaCover?>? _large;
  bool _launching = false;

  Future<void> _play() async {
    setState(() => _launching = true);
    try {
      await _playVideo(context, widget.thumbnails, widget.item, widget.videos);
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.active) {
      _large ??= widget.thumbnails._readCover(widget.item, large: true);
    }
    return FutureBuilder<_MediaCover?>(
      future: _large,
      builder: (context, large) => FutureBuilder<_MediaCover?>(
        future: widget.thumbnails._cover(widget.item),
        builder: (context, small) {
          final cover = large.data?.bytes ?? small.data?.bytes;
          final duration = large.data?.durationMs ?? small.data?.durationMs;
          return Stack(
            fit: StackFit.expand,
            children: [
              _coverImage(
                cover,
                BoxFit.contain,
                const Icon(
                  Icons.movie_outlined,
                  color: Colors.white30,
                  size: 48,
                ),
              ),
              Center(
                child: IconButton.filled(
                  tooltip: QuickTransferMedia.video.label,
                  onPressed: _launching ? null : _play,
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xc42d282c),
                    foregroundColor: Colors.white,
                    fixedSize: const Size.square(68),
                  ),
                  icon: const Icon(Icons.play_arrow_rounded, size: 40),
                ),
              ),
              if (duration != null)
                PositionedDirectional(
                  bottom: 12,
                  end: 16,
                  child: _VideoBadge(durationMs: duration),
                ),
            ],
          );
        },
      ),
    );
  }
}
