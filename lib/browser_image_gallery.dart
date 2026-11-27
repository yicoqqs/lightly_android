import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';

const pageImageScheme = 'lightly-page-image';

class BrowserImageGallery extends StatefulWidget {
  const BrowserImageGallery({
    super.key,
    required this.images,
    required this.initialIndex,
    required this.headersFor,
    required this.readPageImage,
    required this.onSave,
  });

  final List<Uri> images;
  final int initialIndex;
  final Map<String, String> Function(Uri) headersFor;
  final Future<Uint8List> Function(Uri) readPageImage;
  final Future<void> Function(Uri) onSave;

  @override
  State<BrowserImageGallery> createState() => _BrowserImageGalleryState();
}

class _BrowserImageGalleryState extends State<BrowserImageGallery>
    with SingleTickerProviderStateMixin {
  static const _maxScale = 4.0;
  static const _doubleTapScale = 2.5;
  static const _headerShadows = [
    Shadow(color: Colors.black54, blurRadius: 4, offset: Offset(0, 1)),
  ];
  static const _saveButtonBackground = Color(0x99000000);
  static final _saveButtonStyle = IconButton.styleFrom(
    backgroundColor: _saveButtonBackground,
    foregroundColor: Colors.white,
    disabledBackgroundColor: _saveButtonBackground,
    disabledForegroundColor: Colors.white70,
    fixedSize: const Size.square(48),
    shape: const CircleBorder(),
  );
  late final _pages = PageController(initialPage: widget.initialIndex);
  final _transform = TransformationController();
  late final _zoomAnimation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  )..addListener(_stepZoom);
  Matrix4Tween? _zoomTween;
  final _touches = <int>{};
  Drag? _pageDrag;
  int? _swipeStartPage;
  Offset _swipeMotion = Offset.zero;
  Offset _doubleTapPosition = Offset.zero;
  Offset _scaleAnchor = Offset.zero;
  double _gestureScale = 1;
  bool _pinching = false;
  late int _index = widget.initialIndex;
  bool _zoomed = false;
  bool _saving = false;

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await widget.onSave(widget.images[_index]);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  double get _scale => _transform.value.getMaxScaleOnAxis();

  void _setTransform(Matrix4 value) {
    _transform.value = value;
    final zoomed = _scale > 1.001;
    if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
  }

  Matrix4 _transformAt(
    Size viewport,
    double scale,
    Offset focalPoint,
    Offset anchor,
  ) {
    final x = (focalPoint.dx - anchor.dx * scale).clamp(
      viewport.width * (1 - scale),
      0.0,
    );
    final y = (focalPoint.dy - anchor.dy * scale).clamp(
      viewport.height * (1 - scale),
      0.0,
    );
    return Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
  }

  void _animateZoom(Matrix4 target) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _setTransform(target);
      return;
    }
    _zoomTween = Matrix4Tween(begin: _transform.value, end: target);
    _zoomAnimation.forward(from: 0);
  }

  void _stepZoom() {
    final t = Curves.easeOutCubic.transform(_zoomAnimation.value);
    _setTransform(_zoomTween!.lerp(t));
  }

  void _startGesture(ScaleStartDetails details) {
    _zoomAnimation.stop();
    _gestureScale = 1;
    _scaleAnchor = _transform.toScene(details.localFocalPoint);
    _pinching = _pinching || details.pointerCount > 1;
    _swipeMotion = Offset.zero;
    _swipeStartPage = !_pinching && !_zoomed && widget.images.length > 1
        ? _pages.page?.round()
        : null;
  }

  void _updateGesture(ScaleUpdateDetails details, Size viewport) {
    _pinching = _pinching || details.pointerCount > 1;
    if (_pinching || _zoomed) {
      final gestureScale = details.scale.clamp(0.01, double.infinity);
      final scale = (_scale * gestureScale / _gestureScale).clamp(
        1.0,
        _maxScale,
      );
      _gestureScale = gestureScale;
      _setTransform(
        _transformAt(viewport, scale, details.localFocalPoint, _scaleAnchor),
      );
      // Keep a reversal responsive after reaching a pan or zoom boundary.
      _scaleAnchor = _transform.toScene(details.localFocalPoint);
      return;
    }
    if (_swipeStartPage == null) return;

    var delta = details.focalPointDelta.dx;
    if (_pageDrag == null) {
      _swipeMotion += details.focalPointDelta;
      if (_swipeMotion.dx.abs() <= _swipeMotion.dy.abs()) return;
      delta = _swipeMotion.dx;
      _pageDrag = _pages.position.drag(
        DragStartDetails(
          globalPosition: details.focalPoint,
          localPosition: details.localFocalPoint,
          sourceTimeStamp: details.sourceTimeStamp,
        ),
        () => _pageDrag = null,
      );
    }
    _pageDrag?.update(
      DragUpdateDetails(
        delta: Offset(delta, 0),
        primaryDelta: delta,
        globalPosition: details.focalPoint,
        localPosition: details.localFocalPoint,
        sourceTimeStamp: details.sourceTimeStamp,
      ),
    );
  }

  void _endGesture(ScaleEndDetails details) {
    final drag = _pageDrag;
    final startPage = _swipeStartPage;
    _pinching = details.pointerCount > 0;
    _swipeStartPage = null;
    if (drag == null) return;
    if (_pinching) {
      // A second finger turns the current swipe into a pinch on the same photo.
      drag.cancel();
      if (startPage != null) _pages.jumpToPage(startPage);
      return;
    }
    final velocity = details.velocity.pixelsPerSecond.dx;
    drag.end(
      DragEndDetails(
        velocity: Velocity(pixelsPerSecond: Offset(velocity, 0)),
        primaryVelocity: velocity,
      ),
    );
  }

  void _pointerDown(PointerDownEvent event) {
    if (_touches.isEmpty) _pinching = false;
    _touches.add(event.pointer);
  }

  void _pointerReleased(PointerEvent event) => _touches.remove(event.pointer);

  Widget _buildViewer(BuildContext context, BoxConstraints constraints) {
    final viewport = constraints.biggest;
    final pager = PageView.builder(
      controller: _pages,
      itemCount: widget.images.length,
      physics: _zoomed
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      // The gallery's scale recognizer also drives page drags.
      scrollBehavior: ScrollConfiguration.of(
        context,
      ).copyWith(dragDevices: const {}),
      onPageChanged: (index) => setState(() => _index = index),
      itemBuilder: (context, index) {
        final image = widget.images[index];
        return _GalleryImage(
          key: ValueKey(image),
          image: image,
          headers: widget.headersFor(image),
          readPageImage: widget.readPageImage,
        );
      },
    );
    return MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(gestureSettings: const DeviceGestureSettings(touchSlop: 8)),
      child: Listener(
        onPointerDown: _pointerDown,
        onPointerUp: _pointerReleased,
        onPointerCancel: _pointerReleased,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onScaleStart: _startGesture,
          onScaleUpdate: (details) => _updateGesture(details, viewport),
          onScaleEnd: _endGesture,
          onTap: _zoomed ? () => _animateZoom(Matrix4.identity()) : null,
          onDoubleTapDown: _zoomed
              ? null
              : (details) => _doubleTapPosition = details.localPosition,
          onDoubleTap: _zoomed
              ? null
              : () => _animateZoom(
                  _transformAt(
                    viewport,
                    _doubleTapScale,
                    _doubleTapPosition,
                    _transform.toScene(_doubleTapPosition),
                  ),
                ),
          child: ClipRect(
            child: ValueListenableBuilder<Matrix4>(
              valueListenable: _transform,
              builder: (context, transform, child) => Transform(
                alignment: Alignment.topLeft,
                transform: transform,
                transformHitTests: false,
                child: child,
              ),
              child: pager,
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _zoomAnimation.dispose();
    _transform.dispose();
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const background = Color(0xff141313);
    final count = widget.images.length;
    return Scaffold(
      backgroundColor: background,
      extendBody: true,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: const Center(child: BackButton()),
        centerTitle: true,
        forceMaterialTransparency: true,
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        iconTheme: const IconThemeData(
          color: Colors.white,
          shadows: _headerShadows,
        ),
        systemOverlayStyle: SystemUiOverlayStyle.light.copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarDividerColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.light,
        ),
        title: Semantics(
          label: appText('第 {0} 张，共 {1} 张', [_index + 1, count]),
          excludeSemantics: true,
          child: Text(
            '${_index + 1} / $count',
            style: const TextStyle(shadows: _headerShadows),
          ),
        ),
      ),
      body: LayoutBuilder(builder: _buildViewer),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.fromLTRB(24, 8, 24, 12),
        child: Center(
          heightFactor: 1,
          child: IconButton.filled(
            tooltip: appText(_saving ? '正在保存图片…' : '保存到相册'),
            style: _saveButtonStyle,
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(
                      color: Colors.white,
                      strokeWidth: 2,
                    ),
                  )
                : const Icon(Icons.download_rounded, size: 26),
          ),
        ),
      ),
    );
  }
}

class _GalleryImage extends StatefulWidget {
  const _GalleryImage({
    super.key,
    required this.image,
    required this.headers,
    required this.readPageImage,
  });

  final Uri image;
  final Map<String, String> headers;
  final Future<Uint8List> Function(Uri) readPageImage;

  @override
  State<_GalleryImage> createState() => _GalleryImageState();
}

class _GalleryImageState extends State<_GalleryImage> {
  late final _pageBytes = widget.image.scheme == pageImageScheme
      ? widget.readPageImage(widget.image)
      : null;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final scale = MediaQuery.devicePixelRatioOf(context) * 2;
    Widget unavailable() => Center(
      child: Text(
        appText('无法加载图片'),
        style: const TextStyle(color: Colors.white70),
      ),
    );
    Widget photo(ImageProvider provider) => Image(
      image: ResizeImage(
        provider,
        width: (screen.width * scale).round().clamp(1, 4096),
        height: (screen.height * scale).round().clamp(1, 4096),
        policy: ResizeImagePolicy.fit,
      ),
      fit: BoxFit.cover,
      loadingBuilder: (context, child, progress) => progress == null
          ? child
          : const Center(child: CircularProgressIndicator()),
      errorBuilder: (_, _, _) => unavailable(),
    );
    return SizedBox.expand(
      child: _pageBytes == null
          ? photo(
              NetworkImage(widget.image.toString(), headers: widget.headers),
            )
          : FutureBuilder<Uint8List>(
              future: _pageBytes,
              builder: (_, snapshot) {
                if (snapshot.data case final bytes?)
                  return photo(MemoryImage(bytes));
                return snapshot.hasError
                    ? unavailable()
                    : const Center(child: CircularProgressIndicator());
              },
            ),
    );
  }
}
