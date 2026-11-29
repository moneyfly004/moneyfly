import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class MFChip extends StatelessWidget {
  const MFChip({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.selected = false,
    this.enabled = true,
    this.dense = false,
    this.color,
    this.tooltip,
    this.busy = false,
  });

  final String label;

  final IconData? icon;

  final VoidCallback? onTap;

  final bool selected;

  final bool enabled;

  final bool dense;

  final Color? color;

  final String? tooltip;

  final bool busy;

  @override
  Widget build(BuildContext context) {
    final c = color ?? MFColors.brand;
    final active = enabled && selected;
    final fg = !enabled
        ? MFColors.txt3
        : (active ? c : MFColors.txt2);
    final visual = Container(
      padding: EdgeInsets.symmetric(horizontal: dense ? 9 : 11, vertical: dense ? 5 : 7),
      decoration: BoxDecoration(
        color: active ? c.withValues(alpha: .18) : (enabled ? MFColors.card2 : MFColors.card2.withValues(alpha: .5)),
        borderRadius: BorderRadius.circular(dense ? 9 : 11),
        border: Border.all(
            color: active ? c.withValues(alpha: .65) : MFColors.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (busy) ...[
            SizedBox(
              width: dense ? 13 : 15,
              height: dense ? 13 : 15,
              child: CircularProgressIndicator(strokeWidth: 1.6, color: fg),
            ),
            const SizedBox(width: 5),
          ] else if (icon != null) ...[
            Icon(icon, size: dense ? 13 : 15, color: fg),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: dense ? 11.5 : 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg)),
          ),
        ],
      ),
    );
    // 命中区撑到 40px 高（视觉不变）；InkWell 提供按压反馈
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Center(widthFactor: 1, heightFactor: 1, child: visual),
    );
    final tappable = Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(dense ? 9 : 11),
        onTap: enabled ? onTap : null,
        child: content,
      ),
    );
    return tooltip == null ? tappable : Tooltip(message: tooltip!, child: tappable);
  }
}

class MFActionButton extends StatelessWidget {
  const MFActionButton({
    super.key,
    required this.label,
    this.onTap,
    this.enabled = true,
    this.filled = false,
    this.color,
  });

  final String label;
  final VoidCallback? onTap;
  final bool enabled;

  final bool filled;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? MFColors.brand;
    final fg = enabled ? (filled ? Colors.white : c) : MFColors.txt3;
    final visual = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        gradient: filled && enabled ? MFColors.brandGradient : null,
        // 非实心：用主色的极淡底（原「取消订单」按钮就是这个观感）；禁用时置灰
        color: filled && enabled
            ? null
            : (enabled ? c.withValues(alpha: .08) : MFColors.card2),
        borderRadius: BorderRadius.circular(10),
        border: filled
            ? null
            : Border.all(
                color: enabled ? c.withValues(alpha: .3) : MFColors.line),
      ),
      child: Text(label,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: fg)),
    );
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: enabled ? onTap : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Center(widthFactor: 1, heightFactor: 1, child: visual),
        ),
      ),
    );
  }
}
