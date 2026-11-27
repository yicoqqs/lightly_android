import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_language.dart';

enum _RadarConnection {
  direct('可直接接收'),
  hotspot('需连接热点'),
  pairing('输入配对码');

  const _RadarConnection(this.statusText);

  factory _RadarConnection.fromOffer(Map<Object?, Object?> offer) {
    if (offer['requiresCode'] == true) return pairing;
    return offer['kind'] == 'hotspot' ? hotspot : direct;
  }

  final String statusText;

  String get label => appText(statusText);

  Color borderColor(ColorScheme colors) {
    final dark = colors.brightness == Brightness.dark;
    return switch (this) {
      direct => dark ? const Color(0xff77d49a) : const Color(0xff25834f),
      hotspot => dark ? const Color(0xfff3c34f) : const Color(0xffb48312),
      pairing => colors.error,
    };
  }
}

final _desktopName = RegExp(
  r'(?:^|[\s_.-])(?:computer|desktop|laptop|pc|windows|macbook|imac)(?=$|[\s_.-])|电脑$',
  caseSensitive: false,
);
final _mobileName = RegExp(r'手机$|(?:^|[\s_.-])iphone\b', caseSensitive: false);

IconData _deviceIcon(Map<Object?, Object?> offer) {
  switch (offer['deviceType']) {
    case 'desktop':
      return Icons.computer_rounded;
    case 'mobile':
      return Icons.smartphone_rounded;
  }
  if (offer['kind'] == 'hotspot') return Icons.wifi_rounded;
  final name = offer['name'] as String;
  if (_desktopName.hasMatch(name)) return Icons.computer_rounded;
  if (_mobileName.hasMatch(name)) return Icons.smartphone_rounded;
  return Icons.devices_rounded;
}

class QuickTransferRadar extends StatefulWidget {
  const QuickTransferRadar({
    super.key,
    required this.offers,
    required this.scanning,
    required this.onSelected,
  });

  final List<Map<Object?, Object?>> offers;
  final bool scanning;
  final ValueChanged<Map<Object?, Object?>> onSelected;

  @override
  State<QuickTransferRadar> createState() => _QuickTransferRadarState();
}

class _QuickTransferRadarState extends State<QuickTransferRadar>
    with SingleTickerProviderStateMixin {
  static const _period = Duration(seconds: 9);
  static const _fullTurn = 2 * math.pi;
  static const _angleSpacing = math.pi / 7;
  final _random = math.Random();
  final _paths = <Object?, _RadarAvatarPath>{};
  double _turnAtStart = 0.55;
  late final _animation = AnimationController(vsync: this, duration: _period);

  bool get _moving =>
      widget.scanning && !MediaQuery.disableAnimationsOf(context);

  double get _elapsedTurns =>
      _turnAtStart +
      (_animation.lastElapsedDuration?.inMicroseconds ?? 0) /
          _period.inMicroseconds;

  void _updateMotion() {
    if (_moving) {
      if (!_animation.isAnimating) _animation.repeat();
    } else if (_animation.isAnimating) {
      _turnAtStart = _elapsedTurns;
      _animation.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateMotion();
  }

  @override
  void didUpdateWidget(covariant QuickTransferRadar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scanning != oldWidget.scanning) _updateMotion();
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final active = _moving;
    final visible = widget.offers.take(6).toList();
    final visibleIds = visible.map(_offerKey).toSet();
    _paths.removeWhere((id, _) => !visibleIds.contains(id));
    return Column(
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: AspectRatio(
            aspectRatio: 1,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final size = constraints.maxWidth;
                final radius = size * 0.47;
                final tileWidth = math.min(106.0, size / 3);
                final tileHeight =
                    48 + MediaQuery.textScalerOf(context).scale(15);
                return AnimatedBuilder(
                  animation: _animation,
                  builder: (context, _) {
                    final turns = _elapsedTurns;
                    return Stack(
                      alignment: Alignment.center,
                      children: [
                        Positioned.fill(
                          child: ExcludeSemantics(
                            child: CustomPaint(
                              painter: _RadarGrid(colors, turns % 1, active),
                            ),
                          ),
                        ),
                        ExcludeSemantics(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.primaryContainer,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colors.surface,
                                width: 2,
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(11),
                              child: Icon(
                                Icons.wifi_tethering_rounded,
                                color: colors.onPrimaryContainer,
                                size: 23,
                              ),
                            ),
                          ),
                        ),
                        for (var i = 0; i < visible.length; i++)
                          _deviceAt(
                            visible[i],
                            i,
                            visible.length,
                            turns,
                            size,
                            radius,
                            tileWidth,
                            tileHeight,
                            active,
                          ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
        ),
        if (widget.offers.length > visible.length)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final offer in widget.offers.skip(visible.length))
                _deviceChip(offer, colors),
            ],
          ),
      ],
    );
  }

  Widget _deviceChip(Map<Object?, Object?> offer, ColorScheme colors) {
    final name = offer['name'] as String;
    final connection = _RadarConnection.fromOffer(offer);
    void select() => widget.onSelected(offer);
    return Semantics(
      button: true,
      label: '$name · ${connection.label}',
      onTap: select,
      excludeSemantics: true,
      child: ActionChip(
        avatar: Icon(_deviceIcon(offer), size: 16),
        label: Text(name, overflow: TextOverflow.ellipsis),
        side: BorderSide(color: connection.borderColor(colors)),
        onPressed: select,
      ),
    );
  }

  Object? _offerKey(Map<Object?, Object?> offer) =>
      offer['id'] ?? offer['ticket'] ?? offer['name'];

  double _randomDirection() {
    if (_paths.isEmpty) return _random.nextDouble() * _fullTurn;
    final angles = _paths.values.map((path) => path.angle).toList()..sort();
    final gaps = <({double start, double length})>[];
    for (var i = 0; i < angles.length; i++) {
      final next = i + 1 < angles.length
          ? angles[i + 1]
          : angles.first + _fullTurn;
      final start = angles[i] + _angleSpacing;
      final length = next - _angleSpacing - start;
      if (length > 0) gaps.add((start: start, length: length));
    }
    // Six avatars leave room for another direction at this spacing.
    var sample =
        _random.nextDouble() *
        gaps.fold(0.0, (total, gap) => total + gap.length);
    for (final gap in gaps) {
      if (sample < gap.length) return (gap.start + sample) % _fullTurn;
      sample -= gap.length;
    }
    return gaps.last.start % _fullTurn;
  }

  ({double angle, double phase}) _avatarPosition(
    Object? id,
    int index,
    int count,
    double turns,
    bool active,
  ) {
    if (!active) {
      return (angle: -math.pi / 3 + _fullTurn * index / count, phase: 0.6);
    }
    final path = _paths.putIfAbsent(id, () {
      final offset = index * 0.19;
      return _RadarAvatarPath(
        offset,
        (turns + offset).floor(),
        _randomDirection(),
      );
    });
    final progress = turns + path.offset;
    final cycle = progress.floor();
    if (cycle != path.cycle) {
      // Change direction only on the wrap, after this avatar has faded out.
      path.angle = _randomDirection();
      path.cycle = cycle;
    }
    return (angle: path.angle, phase: progress - cycle);
  }

  Widget _deviceAt(
    Map<Object?, Object?> offer,
    int index,
    int count,
    double turns,
    double size,
    double radius,
    double width,
    double height,
    bool active,
  ) {
    final key = _offerKey(offer);
    final (angle: angle, phase: phase) = _avatarPosition(
      key,
      index,
      count,
      turns,
      active,
    );
    final maxDistance = math.max(
      0.0,
      math.min(radius, (size - math.max(width, height)) / 2),
    );
    final distance = maxDistance * (0.12 + 0.88 * phase);
    final opacity = active
        ? math
              .min(
                (phase / 0.17).clamp(0.0, 1.0),
                ((1 - phase) / 0.2).clamp(0.0, 1.0),
              )
              .toDouble()
        : 1.0;
    final name = offer['name'] as String;
    return Positioned(
      key: ValueKey(key),
      left: (size - width) / 2 + math.cos(angle) * distance,
      top: (size - height) / 2 + math.sin(angle) * distance,
      width: width,
      height: height,
      child: ExcludeSemantics(
        excluding: opacity < 0.15,
        child: IgnorePointer(
          ignoring: opacity < 0.15,
          child: Opacity(
            opacity: opacity,
            child: _DeviceAvatar(
              name: name,
              icon: _deviceIcon(offer),
              connection: _RadarConnection.fromOffer(offer),
              onTap: () => widget.onSelected(offer),
            ),
          ),
        ),
      ),
    );
  }
}

class _RadarAvatarPath {
  _RadarAvatarPath(this.offset, this.cycle, this.angle);

  final double offset;
  int cycle;
  double angle;
}

class _DeviceAvatar extends StatelessWidget {
  const _DeviceAvatar({
    required this.name,
    required this.icon,
    required this.connection,
    required this.onTap,
  });

  final String name;
  final IconData icon;
  final _RadarConnection connection;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      button: true,
      label: '$name · ${connection.label}',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: colors.surface,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: connection.borderColor(colors),
                    width: 2,
                  ),
                ),
                child: Icon(icon, color: colors.onSurface, size: 20),
              ),
              const SizedBox(height: 3),
              Flexible(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RadarGrid extends CustomPainter {
  _RadarGrid(this.colors, this.turn, this.scanning);

  final ColorScheme colors;
  final double turn;
  final bool scanning;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide * 0.47;
    final bounds = Rect.fromCircle(center: center, radius: radius);
    final paint = Paint();
    paint.shader = RadialGradient(
      colors: [
        colors.primaryContainer.withValues(alpha: 0.46),
        colors.surfaceContainerLow,
      ],
    ).createShader(bounds);
    canvas.drawCircle(center, radius, paint);
    paint.shader = null;
    paint.style = PaintingStyle.stroke;
    paint.strokeWidth = 1;
    paint.color = colors.outlineVariant.withValues(alpha: 0.83);
    for (var ring = 1; ring <= 4; ring++) {
      canvas.drawCircle(center, radius * ring / 4, paint);
    }
    paint.color = colors.outlineVariant.withValues(alpha: 0.48);
    canvas.drawLine(
      center - Offset(radius, 0),
      center + Offset(radius, 0),
      paint,
    );
    canvas.drawLine(
      center - Offset(0, radius),
      center + Offset(0, radius),
      paint,
    );
    if (!scanning) return;

    final angle = turn * 2 * math.pi * 2;
    paint.style = PaintingStyle.fill;
    paint.shader = SweepGradient(
      colors: [
        Colors.transparent,
        colors.primary.withValues(alpha: 0.26),
        Colors.transparent,
      ],
      stops: const [0, 0.19, 0.192],
      transform: GradientRotation(angle - 0.19 * 2 * math.pi),
    ).createShader(bounds);
    canvas.drawCircle(center, radius, paint);
    paint.shader = null;
    paint.style = PaintingStyle.stroke;
    final pulse = (turn * 2) % 1;
    paint.color = colors.primary.withValues(alpha: (1 - pulse) * 0.24);
    canvas.drawCircle(center, radius * pulse, paint);
  }

  @override
  bool shouldRepaint(covariant _RadarGrid oldDelegate) =>
      turn != oldDelegate.turn ||
      colors != oldDelegate.colors ||
      scanning != oldDelegate.scanning;
}
