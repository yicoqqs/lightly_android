import 'package:flutter/material.dart';

const fileActionMenuShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(8)),
);

PopupMenuItem<T> fileActionMenuItem<T>(
  T value,
  String label,
  IconData icon, {
  bool enabled = true,
}) => PopupMenuItem(
  value: value,
  enabled: enabled,
  height: 34,
  child: Row(
    children: [
      Icon(icon, size: 16),
      const SizedBox(width: 10),
      Flexible(child: Text(label, style: const TextStyle(fontSize: 13))),
    ],
  ),
);
