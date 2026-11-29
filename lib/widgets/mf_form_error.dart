import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class MFFormError extends StatelessWidget {
  const MFFormError({super.key, required this.message, this.margin});

  final String message;

  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: margin ?? const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('⚠',
              style: TextStyle(fontSize: 12, color: MFColors.red)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(message,
                style: TextStyle(
                    fontSize: 12,
                    color: MFColors.red,
                    height: 1.5,
                    fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
