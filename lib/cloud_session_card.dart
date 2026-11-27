import 'package:flutter/material.dart';

enum CloudSessionAccent { primary, secondary, neutral }

/// Displays a cloud provider and the session actions available for it.
class CloudSessionCard extends StatelessWidget {
  const CloudSessionCard({
    super.key,
    required this.title,
    required this.icon,
    this.accent = CloudSessionAccent.primary,
    this.status,
    this.saved = false,
    this.subtitle,
    this.message,
    this.error,
    this.busy = false,
    this.actions = const [],
  });

  final String title;
  final IconData icon;
  final CloudSessionAccent accent;
  final String? status;
  final bool saved;
  final String? subtitle;
  final String? message;
  final String? error;
  final bool busy;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (iconBackground, iconColor) = switch (accent) {
      CloudSessionAccent.primary => (
        colors.primaryContainer,
        colors.onPrimaryContainer,
      ),
      CloudSessionAccent.secondary => (
        colors.secondaryContainer,
        colors.onSecondaryContainer,
      ),
      CloudSessionAccent.neutral => (
        colors.surfaceContainerHigh,
        colors.onSurfaceVariant,
      ),
    };
    final detailStyle = theme.textTheme.bodyMedium?.copyWith(
      color: colors.onSurfaceVariant,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: iconBackground,
                    borderRadius: BorderRadius.circular(13),
                  ),
                  child: Icon(icon, size: 23, color: iconColor),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 5,
                        children: [
                          Text(
                            title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (status case final label?)
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: saved
                                    ? colors.primaryContainer
                                    : colors.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                child: Text(
                                  label,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: saved
                                        ? colors.onPrimaryContainer
                                        : colors.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (subtitle case final label?) ...[
                        const SizedBox(height: 4),
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: detailStyle,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (message case final text?) ...[
              const SizedBox(height: 10),
              Text(text, style: detailStyle),
            ],
            if (error case final text?) ...[
              const SizedBox(height: 10),
              Text(text, style: detailStyle?.copyWith(color: colors.error)),
            ],
            if (busy) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(minHeight: 2),
            ],
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 12),
              Divider(height: 1, color: colors.outlineVariant),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 4, children: actions),
            ],
          ],
        ),
      ),
    );
  }
}
