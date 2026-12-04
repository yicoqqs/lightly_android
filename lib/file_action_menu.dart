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
  bool? selected,
}) => PopupMenuItem(
  value: value,
  enabled: enabled,
  height: fileActionMenuItemHeight,
  child: Semantics(
    selected: selected,
    child: Row(
      children: [
        Icon(icon, size: fileActionMenuIconSize),
        const SizedBox(width: 10),
        Flexible(
          fit: selected == null ? FlexFit.loose : FlexFit.tight,
          child: Text(label, style: fileActionMenuTextStyle),
        ),
        if (selected != null) ...[
          const SizedBox(width: 10),
          SizedBox.square(
            dimension: fileActionMenuIconSize,
            child: selected
                ? Builder(
                    builder: (context) => Icon(
                      Icons.check_rounded,
                      size: fileActionMenuIconSize,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  )
                : null,
          ),
        ],
      ],
    ),
  ),
);
