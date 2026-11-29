import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class MFRow extends StatelessWidget {
  const MFRow({
    super.key,
    required this.icon,
    required this.title,
    this.desc,
    this.value,
    this.trailing,
    this.danger = false,
    this.showDot = false,
    this.onTap,
    this.valueMaxWidth = 150,
  });

  final String icon;

  final String title;

  final String? desc;

  final String? value;

  final Widget? trailing;

  final bool danger;

  final bool showDot;

  final VoidCallback? onTap;

  final double valueMaxWidth;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(14);
    final hasDesc = desc != null && desc!.isNotEmpty;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: MFColors.card,
        borderRadius: radius,
        border: Border.all(color: MFColors.line),
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
          child: LayoutBuilder(builder: (context, c) {
            // 行尾控件（分段开关等）必须能被压缩：旧实现里 trailing 是非 flex 子项，
            // 会被按「无限宽」测量 —— 英文标签下它实测占 284px，把标题挤成 **0 宽**
            // （整行溢出 19px，标题完全看不见）。这里给出上限：最多吃 55%，
            // 标题永远至少留 45%。
            final maxTrailing = (c.maxWidth - 39) * .55;
            return ConstrainedBox(
              // 单行行 = 24 + 28 = 52（与旧版视觉一致）；有描述时自然长高，不再溢出
              constraints: const BoxConstraints(minHeight: 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                            color: danger
                                ? MFColors.red.withValues(alpha: .12)
                                : MFColors.card2,
                            borderRadius: BorderRadius.circular(9)),
                        alignment: Alignment.center,
                        child: Text(icon, style: const TextStyle(fontSize: 12)),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Text(title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            softWrap: false,
                            style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: danger ? MFColors.red : MFColors.txt)),
                      ),
                      if (value != null) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                                maxWidth:
                                    hasDesc ? valueMaxWidth * .73 : valueMaxWidth),
                            child: Text(value!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                softWrap: false,
                                textAlign: TextAlign.end,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: MFColors.txt3,
                                    fontFamily: kNumFont)),
                          ),
                        ),
                      ],
                      if (showDot) ...[
                        const SizedBox(width: 5),
                        const RedDot(size: 7),
                      ],
                      if (value != null || onTap != null) ...[
                        const SizedBox(width: 4),
                        Icon(Icons.chevron_right, size: 17, color: MFColors.txt3),
                      ],
                      if (trailing != null) ...[
                        const SizedBox(width: 8),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxTrailing),
                          child: trailing!,
                        ),
                      ],
                    ],
                  ),
                  if (hasDesc)
                    Padding(
                      // 左对齐到标题（图标 28 + 间距 11）
                      padding: const EdgeInsets.only(left: 39, top: 4),
                      child: Text(desc!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 10, height: 1.35, color: MFColors.txt3)),
                    ),
                ],
              ),
            );
          }),
        ),
      ),
    );
  }
}
