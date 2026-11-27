import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'app_language.dart';

/// The app-wide shortcut for a minimized cast remote. A null action hides it.
class CastShortcutButton extends StatefulWidget {
  const CastShortcutButton({super.key, required this.onPressed});

  final VoidCallback? onPressed;

  @override
  State<CastShortcutButton> createState() => _CastShortcutButtonState();
}

class _CastShortcutButtonState extends State<CastShortcutButton>
    with SingleTickerProviderStateMixin {
  static const _size = 40.0;
  static const _margin = 16.0;
  static const _bottomMargin = 80.0;
  static const _initialPosition = Offset(1, 1);

  late final _snap = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    value: 1,
  );
  Offset _dock = _initialPosition;
  Offset _snapFrom = _initialPosition;
  Offset? _dragPosition;

  // Fractions of the movement area also keep the dock valid after rotation.
  Offset get _position =>
      _dragPosition ??
      Offset.lerp(
        _snapFrom,
        _dock,
        Curves.easeOutCubic.transform(_snap.value),
      )!;

  @override
  void didUpdateWidget(CastShortcutButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onPressed == null) _dragPosition = null;
  }

  @override
  void dispose() {
    _snap.dispose();
    super.dispose();
  }

  void _startDrag(DragStartDetails _) {
    final position = _position;
    _snap.stop();
    setState(() => _dragPosition = position);
  }

  void _updateDrag(Offset delta, Rect bounds) {
    final position = _dragPosition;
    if (position == null) return;
    setState(() {
      _dragPosition = Offset(
        (position.dx + delta.dx / math.max(1.0, bounds.width))
            .clamp(0.0, 1.0)
            .toDouble(),
        (position.dy + delta.dy / math.max(1.0, bounds.height))
            .clamp(0.0, 1.0)
            .toDouble(),
      );
    });
  }

  void _dockAtEdge() {
    final position = _dragPosition;
    if (position == null) return;
    final target = Offset(position.dx < 0.5 ? 0 : 1, position.dy);
    setState(() {
      _dragPosition = null;
      _snapFrom = position;
      _dock = target;
    });
    if (position == target || MediaQuery.disableAnimationsOf(context)) {
      _snap.value = 1;
    } else {
      _snap.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final onPressed = widget.onPressed;
    if (onPressed == null) return const SizedBox.shrink();
    final safe = MediaQuery.viewPaddingOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final bounds = Rect.fromLTRB(
          safe.left + _margin,
          safe.top + _margin,
          math.max(
            safe.left + _margin,
            constraints.maxWidth - safe.right - _margin - _size,
          ),
          math.max(
            safe.top + _margin,
            constraints.maxHeight - safe.bottom - _bottomMargin - _size,
          ),
        );
        return AnimatedBuilder(
          animation: _snap,
          child: GestureDetector(
            dragStartBehavior: DragStartBehavior.down,
            excludeFromSemantics: true,
            onPanStart: _startDrag,
            onPanUpdate: (details) => _updateDrag(details.delta, bounds),
            onPanEnd: (_) => _dockAtEdge(),
            onPanCancel: _dockAtEdge,
            child: Semantics(
              container: true,
              label: appText('打开投屏遥控'),
              child: FloatingActionButton.small(
                heroTag: null,
                shape: const CircleBorder(),
                onPressed: onPressed,
                child: const Icon(Icons.cast_connected),
              ),
            ),
          ),
          builder: (context, button) {
            final position = _position;
            return Stack(
              children: [
                Positioned(
                  left: bounds.left + bounds.width * position.dx,
                  top: bounds.top + bounds.height * position.dy,
                  width: _size,
                  height: _size,
                  child: button!,
                ),
              ],
            );
          },
        );
      },
    );
  }
}
