import 'package:flutter/material.dart';

import '../core/api/server_pool.dart';
import '../l10n/app_strings.dart';
import '../theme/app_theme.dart';
import 'mf_input.dart';

/// 服务器选择弹窗的固定返回值。
const String serverPickAuto = '__auto__';
const String serverPickCustom = '__custom__';
const String serverPickBackToPin = '__back_to_pin__';

/// 内置服务器按域名池顺序编号为「服务器1 / 服务器2 / …」，不暴露真实地址。
String serverLabelForBase(String base) {
  final idx = ServerPool.instance.builtinIndexOf(base);
  if (idx >= 0) return AppStrings.t('server_label_number', {'n': '${idx + 1}'});
  return AppStrings.t('server_label_custom');
}

String serverLabelForHost(String host) {
  final idx = ServerPool.instance.builtinIndexOfHost(host);
  if (idx != null) {
    return AppStrings.t('server_label_number', {'n': '${idx + 1}'});
  }
  return AppStrings.t('server_label_custom');
}

/// 界面展示用的服务器描述：名称 + 中间打码的地址。
String serverDisplayForBase(String base) {
  final masked = ServerPool.maskBase(base);
  final label = serverLabelForBase(base);
  return masked.isEmpty ? label : '$label · $masked';
}

String serverDisplayForHost(String host) {
  final masked = ServerPool.maskHost(host);
  final label = serverLabelForHost(host);
  return masked.isEmpty ? label : '$label · $masked';
}

/// 弹出一个统一的服务器选择器。
///
/// 返回内置服务器 base、[serverPickAuto]、[serverPickCustom]、
/// [serverPickBackToPin]，取消时返回 null。
Future<String?> showServerPickerDialog(
  BuildContext context, {
  String? message,
  String? selectedBase,
}) async {
  final pool = ServerPool.instance;
  await pool.ensureLoaded();
  if (!context.mounted) return null;
  final active = ServerPool.normalizeBase(selectedBase ?? pool.activeBase);
  final options = <Widget>[];

  if (pool.fellBackFromPin) {
    options.add(_ServerOption(
      title: AppStrings.t('settings_server_line_back_to_pin', {
        'host': serverDisplayForHost(pool.userPinnedHost),
      }),
      selected: false,
      onTap: () => Navigator.pop(context, serverPickBackToPin),
    ));
  }

  options.add(_ServerOption(
    title: AppStrings.t('server_picker_auto'),
    subtitle: AppStrings.t('server_picker_auto_desc'),
    selected: pool.isAuto,
    onTap: () => Navigator.pop(context, serverPickAuto),
  ));

  for (final base in pool.all) {
    options.add(_ServerOption(
      title: serverLabelForBase(base),
      subtitle: ServerPool.maskBase(base),
      selected: active == ServerPool.normalizeBase(base),
      onTap: () => Navigator.pop(context, base),
    ));
  }

  options.add(_ServerOption(
    title: pool.usingCustom
        ? serverDisplayForBase(pool.activeBase)
        : AppStrings.t('settings_server_line_custom'),
    subtitle: AppStrings.t('server_picker_custom_desc'),
    selected: pool.usingCustom,
    onTap: () => Navigator.pop(context, serverPickCustom),
  ));

  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: MFColors.card2,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(18))),
      titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 4),
      contentPadding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
      title: Text(AppStrings.t('server_picker_title'),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (message != null && message.trim().isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: Text(message,
                    style: TextStyle(
                        fontSize: 12, color: MFColors.txt2, height: 1.5)),
              ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: options),
              ),
            ),
          ],
        ),
      ),
      actionsAlignment: MainAxisAlignment.end,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(AppStrings.t('cancel_text')),
        ),
      ],
    ),
  );
}

/// 应用选择结果；返回是否真的切换了服务器。
Future<bool> applyServerPick(BuildContext context, String pick) async {
  final pool = ServerPool.instance;
  if (pick == serverPickAuto) {
    await pool.reset();
  } else if (pick == serverPickBackToPin) {
    await pool.retryUserPinnedLine();
  } else if (pick == serverPickCustom) {
    final normalized = await _showCustomServerDialog(context);
    if (normalized == null || normalized.isEmpty) return false;
    await pool.setCustom(normalized);
  } else {
    await pool.markWorking(pick, userInitiated: true);
  }
  ServerPool.clearFallbackNotice();
  return true;
}

Future<String?> _showCustomServerDialog(BuildContext context) async {
  final ctrl = TextEditingController();
  String? error;
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        backgroundColor: MFColors.card2,
        shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(18))),
        title: Text(AppStrings.t('settings_server_line_custom'),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: TextStyle(color: MFColors.txt),
          decoration: mfInput(
            hint: AppStrings.t('settings_server_line_custom_hint'),
            errorText: error,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(AppStrings.t('cancel_text')),
          ),
          TextButton(
            onPressed: () {
              final normalized = ServerPool.normalizeBase(ctrl.text);
              if (normalized.isEmpty) {
                setLocal(
                    () => error = AppStrings.t('settings_server_line_custom_bad'));
                return;
              }
              Navigator.pop(ctx, normalized);
            },
            child: Text(AppStrings.t('save'),
                style: TextStyle(color: MFColors.brandLight)),
          ),
        ],
      ),
    ),
  );
  ctrl.dispose();
  return result;
}

class _ServerOption extends StatelessWidget {
  const _ServerOption({
    required this.title,
    required this.selected,
    required this.onTap,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? MFColors.brandLight : MFColors.txt,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: MFColors.txt3,
                          fontFamily: kNumFont,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 8),
              Icon(Icons.check_circle, size: 18, color: MFColors.brandLight),
            ],
          ],
        ),
      ),
    );
  }
}
