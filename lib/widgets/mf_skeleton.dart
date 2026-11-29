import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class MFSkeletonBlock extends StatelessWidget {
  const MFSkeletonBlock({super.key, this.width, this.height = 12, this.radius = 8});

  final double? width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: MFColors.card2,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

class MFSkeletonRow extends StatelessWidget {
  const MFSkeletonRow({super.key, this.trailingWidth = 54});

  final double trailingWidth;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
      decoration: BoxDecoration(
        color: MFColors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: MFColors.line),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                MFSkeletonBlock(width: 120, height: 15),
                SizedBox(height: 8),
                MFSkeletonBlock(width: 180, height: 11),
              ],
            ),
          ),
          const SizedBox(width: 12),
          MFSkeletonBlock(width: 54, height: 22),
        ],
      ),
    );
  }
}

class MFListSkeleton extends StatelessWidget {
  const MFListSkeleton({super.key, this.rows = 4, this.padding = const EdgeInsets.fromLTRB(18, 12, 18, 24)});

  final int rows;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const NeverScrollableScrollPhysics(),
      padding: padding,
      children: [
        for (var i = 0; i < rows; i++) const MFSkeletonRow(),
      ],
    );
  }
}
