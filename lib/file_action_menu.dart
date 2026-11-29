import 'package:flutter/material.dart';

const fileActionMenuShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(8)),
);
const fileActionMenuItemHeight = 34.0;
const fileActionMenuIconSize = 16.0;
const fileActionMenuTextStyle = TextStyle(fontSize: 13);

PopupMenuItem<T> fileActionMenuItem<T>(
  T value,
  String label,
  IconData icon, {
  bool enabled = true,
}) => PopupMenuItem(
  value: value,
  enabled: enabled,
  height: fileActionMenuItemHeight,
  child: Row(
    children: [
      Icon(icon, size: fileActionMenuIconSize),
      const SizedBox(width: 10),
      Flexible(child: Text(label, style: fileActionMenuTextStyle)),
    ],
  ),
);
