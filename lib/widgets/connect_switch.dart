import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import '../theme/app_theme.dart';

/// 首页的主连接开关（设计方案 A）。
///
/// 为什么重做：旧实现是 108px 深色圆 + 44px 电源图标，用户（尤其新客户）
/// 根本看不出这是「开关」——需求方反馈「很多客户不知道这是按钮」。新设计：
///
///  · **更大**：直径 108 → 176（窄屏 132），成为页面视觉中心；
///  · **动作写进按钮**：「点击连接 / 点击断开 / 重试连接」直接显示，
///    不依赖用户理解电源图标的含义；
///  · **颜色即状态**：蓝=可连接、绿=已连接、红=失败。色弱用户也能靠
///    「文字」区分（颜色只是辅助，不是唯一信息通道）；
///  · **呼吸光环**：已连接时外圈光晕随动画呼吸，强化「这是个可以点的开关」。
class ConnectSwitch extends StatelessWidget {
  const ConnectSwitch({
    super.key,
    required this.connected,
    required this.busy,
    required this.failed,
    required this.compact,
    required this.pulse,
    required this.onTap,
    this.subOverride,
  });

  /// 副标题覆盖（已连接时传「00:12:34 · 58.0 MB」，把时长/累计并入按钮，
  /// 省掉卡片里额外一行、避免为「固定高度」多占 20px）
  final String? subOverride;

  /// 已连接（绿色态）
  final bool connected;

  /// 正在连接/断开/重连/测速中（转圈态，禁止重复点击）
  final bool busy;

  /// 连接失败（红色态，按钮变为「重试连接」）
  final bool failed;

  /// 窄屏/紧凑布局（小尺寸手机、窗口被压窄）
  final bool compact;

  /// 呼吸动画（仅已连接时驱动光晕）
  final Animation<double> pulse;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final size = compact ? 132.0 : 176.0;
    final iconSize = compact ? 46.0 : 64.0;
    final labelSize = compact ? 12.5 : 16.0;
    final subSize = compact ? 9.0 : 10.5;

    // 颜色一律取主题令牌（MFColors.brand/green/red）—— 写死浅色模式的值会让
    // 深色/暖色等其它外观下按钮颜色和整体不搭（ui_theme_consistency_test 兜底）。
    final gradient = failed
        ? LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              MFColors.red.withValues(alpha: .82),
              MFColors.red,
              MFColors.red.withValues(alpha: .72),
            ],
            stops: const [0, .55, 1],
          )
        : connected
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  MFColors.green.withValues(alpha: .82),
                  MFColors.green,
                  MFColors.greenDeep,
                ],
                stops: const [0, .55, 1],
              )
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  MFColors.brandLight,
                  MFColors.brand,
                  MFColors.brandDeep,
                ],
                stops: const [0, .52, 1],
              );

    final glowColor = failed
        ? MFColors.red
        : (connected ? MFColors.green : MFColors.brand);

    final label = busy
        ? AppStrings.t('connecting')
        : connected
            ? AppStrings.t('disconnect_now')
            : failed
                ? AppStrings.t('retry_connect')
                : AppStrings.t('connect_now');
    final sub = subOverride ??
        (busy
            ? AppStrings.t('connecting_wait')
            : connected
                ? AppStrings.t('accelerated')
                : failed
                    ? AppStrings.t('retry_hint')
                    : AppStrings.t('connect_hint'));

    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: pulse,
          builder: (context, _) {
            // 只有「已连接」时呼吸；其余状态常亮 —— 避免「看起来没反应」
            final glow = connected ? pulse.value : 1.0;
            return SizedBox(
              width: size + 22,
              height: size + 22,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // 1) 外圈柔光
                  Container(
                    width: size + 22,
                    height: size + 22,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          glowColor.withValues(alpha: .18 * glow),
                          glowColor.withValues(alpha: 0),
                        ],
                        stops: const [0, .72],
                      ),
                    ),
                  ),
                  // 2) 外圈细环（明确「这是一个按钮轮廓」，不是装饰图标）
                  Container(
                    width: size + 8,
                    height: size + 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: glowColor.withValues(alpha: .22),
                        width: 2,
                      ),
                    ),
                  ),
                  // 3) 主圆
                  Container(
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: gradient,
                      boxShadow: [
                        BoxShadow(
                          color: glowColor.withValues(alpha: .38 * glow),
                          blurRadius: 34,
                          offset: const Offset(0, 14),
                        ),
                        // 顶部 1px 高光：让按钮有「立体可按」的质感
                        const BoxShadow(
                          color: Color(0x59FFFFFF),
                          blurRadius: 1,
                          offset: Offset(0, 1),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (busy)
                          SizedBox(
                            width: iconSize * .82,
                            height: iconSize * .82,
                            child: const CircularProgressIndicator(
                              strokeWidth: 3.6,
                              valueColor: AlwaysStoppedAnimation(Colors.white),
                              backgroundColor: Color(0x52FFFFFF),
                            ),
                          )
                        else
                          Icon(
                            Icons.power_settings_new_rounded,
                            size: iconSize,
                            color: Colors.white,
                          ),
                        SizedBox(height: compact ? 2 : 4),
                        Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            fontSize: labelSize,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            letterSpacing: .5,
                            height: 1.1,
                          ),
                        ),
                        SizedBox(height: compact ? 1 : 3),
                        Text(
                          sub,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            fontSize: subSize,
                            color: Colors.white.withValues(alpha: .82),
                            fontWeight: FontWeight.w500,
                            height: 1.1,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
