import 'package:flutter/material.dart';

import 'transfer_format.dart';

class CloudAccountCard extends StatelessWidget {
  const CloudAccountCard({super.key, required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topLeft,
    child: SizedBox(
      width: 540,
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              child,
            ],
          ),
        ),
      ),
    ),
  );
}

class CloudQuotaView extends StatelessWidget {
  const CloudQuotaView({
    super.key,
    required this.platform,
    required this.snapshot,
    required this.onRetry,
  });

  final String platform;
  final AsyncSnapshot<({int used, int total})?> snapshot;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    if (snapshot.connectionState != ConnectionState.done) {
      return const Text('正在读取网盘容量…');
    }
    final quota = snapshot.data;
    if (quota == null) {
      return Row(
        children: [
          const Flexible(child: Text('暂时无法读取网盘容量')),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      );
    }
    final used = formatTransferBytes(quota.used);
    final total = formatTransferBytes(quota.total);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('已使用 $used / 总容量 $total'),
        const SizedBox(height: 7),
        LinearProgressIndicator(
          value: (quota.used / quota.total).clamp(0.0, 1.0).toDouble(),
          minHeight: 6,
          borderRadius: BorderRadius.circular(3),
          semanticsLabel: '$platform容量使用进度',
        ),
      ],
    );
  }
}
