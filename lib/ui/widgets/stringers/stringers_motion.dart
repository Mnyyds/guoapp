import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/motion.dart';
import '../../theme/stringers_tokens.dart';

/// Flutter ports of Stringers motions. Every parameter below was read from
/// the published Expo source at `https://stringers.io/motion/code/expo/SLUG.tsx`
/// (see CHANGES.md for the per-motion source URL). Colours are neutral iOS
/// colours only: no rainbow, no aurora, no decorative gradients.

/// Spring presets lifted from the Stringers sources.
abstract final class StringersSprings {
  /// shared-element-card-expand PRESS 0.22/0.80.
  static const press = IOSSpringCurve(0.22, 0.80, seconds: 0.34);

  /// multi-detent-spring-sheet: SNAP 0.42/0.84, DROP 0.44/0.86, PRESS 0.34/0.82.
  static const sheetSnap = IOSSpringCurve(0.42, 0.84, seconds: 0.62);
  static const sheetDrop = IOSSpringCurve(0.44, 0.86, seconds: 0.65);

  /// contextual-quick-action-popover pop 0.36/0.80.
  static const pop = IOSSpringCurve(0.36, 0.80, seconds: 0.52);

  /// gooey-search-bar lead edge 0.34/0.80.
  static const gooeyLead = IOSSpringCurve(0.34, 0.80, seconds: 0.5);

  /// living-posters-carousel headline 0.80/0.85.
  static const posterIn = IOSSpringCurve(0.80, 0.85, seconds: 1.1);
}

bool _reduced(BuildContext context) => Motion.reduced(context);

/// iOS press feedback (HIG): opacity dip + slight scale on the
/// shared-element press spring (response 0.22/0.80, from
/// shared-element-card-expand). No Material ink ripple, no expanding
/// water ripple: the touch-ripple-scene-transition source was read, but
/// its diffusion effect is not iOS behaviour and is intentionally not
/// reproduced. Gestures pass through; this only observes pointers.
class RipplePressable extends StatefulWidget {
  const RipplePressable({
    super.key,
    required this.child,
    this.radius = StringersTokens.radiusThumb,
    this.enabled = true,
  });

  final Widget child;
  final double radius;
  final bool enabled;

  @override
  State<RipplePressable> createState() => _RipplePressableState();
}

class _RipplePressableState extends State<RipplePressable> {
  bool _down = false;

  void _set(bool down) {
    if (!widget.enabled || _down == down) return;
    setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final reduced = _reduced(context);
    final pressed = _down && widget.enabled;
    return Listener(
      onPointerDown: (_) => _set(true),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: pressed && !reduced ? 0.97 : 1,
        duration: reduced ? Duration.zero : const Duration(milliseconds: 340),
        curve: StringersSprings.press,
        child: AnimatedOpacity(
          opacity: pressed ? 0.82 : 1,
          duration: reduced ? Duration.zero : const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(widget.radius),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// metallic-glare-sweep: a soft strip of light sweeps the surface every
/// 3.6s (source loop period). Neutral white only, very low alpha.
class GlareSweep extends StatefulWidget {
  const GlareSweep({super.key, required this.child, this.radius = 0});

  final Widget child;
  final double radius;

  @override
  State<GlareSweep> createState() => _GlareSweepState();
}

class _GlareSweepState extends State<GlareSweep>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3600),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduced(context)) return widget.child;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          // 反光层独立 RepaintBoundary：3.6s 循环只重绘这一层，
          // 不连带整张大框封面/整页图层每帧重栅格化。
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) =>
                      CustomPaint(painter: _GlarePainter(_controller.value)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GlarePainter extends CustomPainter {
  _GlarePainter(this.phase);
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    // Sweep occupies the middle of the loop, rest is quiet.
    final t = ((phase - 0.35) / 0.4).clamp(0.0, 1.0);
    if (t <= 0 || t >= 1) return;
    final x = -size.width * 0.4 + t * size.width * 1.8;
    final rect = Rect.fromLTWH(x, 0, size.width * 0.45, size.height);
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(-0.32);
    canvas.translate(-size.width / 2, -size.height / 2);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          colors: [Color(0x00FFFFFF), Color(0x2EFFFFFF), Color(0x00FFFFFF)],
        ).createShader(rect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlarePainter old) => old.phase != phase;
}

/// living-posters-carousel entrance: staggered spring rise
/// (title delay 100ms, sub 180ms, CTA 260ms in the source; here a single
/// element with a configurable delay, spring 0.80/0.85).
class PosterEntrance extends StatefulWidget {
  const PosterEntrance({
    super.key,
    required this.child,
    this.delay = Duration.zero,
  });

  final Widget child;
  final Duration delay;

  @override
  State<PosterEntrance> createState() => _PosterEntranceState();
}

class _PosterEntranceState extends State<PosterEntrance>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () {
      if (mounted && !_reduced(context)) _controller.forward();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduced(context)) return widget.child;
    final animation = CurvedAnimation(
      parent: _controller,
      curve: StringersSprings.posterIn,
    );
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final v = animation.value;
        return Opacity(
          opacity: v.clamp(0.0, 1.0),
          child: Transform.translate(
            offset: Offset(0, 18 * (1 - v)),
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// heart-particle-spray-burst: 26 particles fan upward with drag 3.3,
/// gravity and sway (source constants), plus an expanding ring.
/// Fires when [trigger] flips to true. Neutral red hearts/dots only.
class HeartBurst extends StatefulWidget {
  const HeartBurst({super.key, required this.child, required this.trigger});

  final Widget child;
  final bool trigger;

  @override
  State<HeartBurst> createState() => _HeartBurstState();
}

class _HeartBurstState extends State<HeartBurst>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void didUpdateWidget(HeartBurst oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trigger && !oldWidget.trigger && !_reduced(context)) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.center,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                if (!_controller.isAnimating) return const SizedBox.shrink();
                return CustomPaint(
                  painter: _HeartBurstPainter(_controller.value),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _HeartBurstPainter extends CustomPainter {
  _HeartBurstPainter(this.t);
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final age = t * 1.1; // seconds
    // Expanding ring.
    final ringR = 10 + age * 46;
    canvas.drawCircle(
      center,
      ringR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..color = StringersTokens.accent.withValues(
          alpha: (0.45 * math.exp(-age * 3)).clamp(0, 0.45),
        ),
    );
    // 26 seeded particles, drag 3.3, gravity, sway — source model.
    const count = 26;
    const drag = 3.3;
    final random = math.Random(137);
    for (var i = 0; i < count; i++) {
      final angle = -math.pi / 2 + (random.nextDouble() - 0.5) * 1.9;
      final speed = 60 + random.nextDouble() * 90;
      final vx = math.cos(angle) * speed;
      final vy = math.sin(angle) * speed;
      final swayA = 2 + random.nextDouble() * 5;
      final swayF = 4 + random.nextDouble() * 4;
      final swayP = random.nextDouble() * math.pi * 2;
      final e = 1 - math.exp(-drag * age);
      var x = vx / drag * e;
      final y = vy / drag * e + 150 * (age / drag - e / (drag * drag));
      x += math.sin(age * swayF + swayP) * swayA * (age / 0.8).clamp(0, 1);
      final fade = (1 - t).clamp(0.0, 1.0);
      final r = (i.isEven ? 3.2 : 2.0) * (1 - t * 0.5);
      canvas.drawCircle(
        center + Offset(x, y),
        r,
        Paint()..color = StringersTokens.accent.withValues(alpha: 0.85 * fade),
      );
    }
  }

  @override
  bool shouldRepaint(_HeartBurstPainter old) => old.t != t;
}

/// concentric-pulse-ring-morph / dynamic-island-drip-refresh indicator:
/// rings pulse outward with the source timing (flip duration 0.42s,
/// per-ring delay 0.085s). Neutral accent on a soft disc.
class ConcentricPulse extends StatefulWidget {
  const ConcentricPulse({super.key, this.size = 40, this.progress});

  final double size;

  /// 0..1 pull progress; null means refreshing (loops).
  final double? progress;

  @override
  State<ConcentricPulse> createState() => _ConcentricPulseState();
}

class _ConcentricPulseState extends State<ConcentricPulse>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1260),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.progress == null && !_reduced(context)) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox.square(
      dimension: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => CustomPaint(
          painter: _PulsePainter(
            phase: widget.progress ?? _controller.value,
            refreshing: widget.progress == null,
            dark: dark,
          ),
        ),
      ),
    );
  }
}

class _PulsePainter extends CustomPainter {
  _PulsePainter({
    required this.phase,
    required this.refreshing,
    required this.dark,
  });

  final double phase;
  final bool refreshing;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = size.width / 2;
    // Soft disc behind, like the island drop settling into a pill.
    canvas.drawCircle(
      center,
      maxR * 0.92,
      Paint()
        ..color =
            (dark ? StringersTokens.darkPanel : StringersTokens.lightGround)
                .withValues(alpha: 0.92),
    );
    canvas.drawCircle(
      center,
      maxR * 0.92,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = StringersTokens.hairline(
          dark ? Brightness.dark : Brightness.light,
        ),
    );
    for (var i = 0; i < 3; i++) {
      final local = refreshing
          ? ((phase * 1.26 - i * 0.085) / 0.42) % 1.0
          : (phase - i * 0.18).clamp(0.0, 1.0);
      if (local <= 0) continue;
      final eased = 1 - math.pow(1 - local, 3).toDouble();
      final r = maxR * (0.18 + 0.62 * eased);
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = StringersTokens.accent.withValues(
            alpha: (0.9 * (1 - eased * 0.75)).clamp(0, 0.9),
          ),
      );
    }
    canvas.drawCircle(
      center,
      maxR * 0.14,
      Paint()..color = StringersTokens.accent,
    );
  }

  @override
  bool shouldRepaint(_PulsePainter old) =>
      old.phase != phase || old.refreshing != refreshing || old.dark != dark;
}

/// contextual-quick-action-popover: long-press lifts the card and a charcoal
/// capsule pops above it with staggered spring actions
/// (pop 0.36/0.80, stagger 70ms + 50ms per action, from the source).
class QuickAction {
  const QuickAction({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
}

Future<void> showQuickActions(
  BuildContext context, {
  required List<QuickAction> actions,
}) async {
  if (actions.isEmpty) return;
  HapticFeedback.mediumImpact();
  final box = context.findRenderObject() as RenderBox?;
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  if (box == null || overlay == null || !box.hasSize) return;
  final anchor = box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
  await showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'quick-actions',
    barrierColor: Colors.black.withValues(alpha: 0.18),
    transitionDuration: const Duration(milliseconds: 520),
    pageBuilder: (context, animation, secondary) =>
        _QuickActionOverlay(anchor: anchor, actions: actions),
    transitionBuilder: (context, animation, secondary, child) => child,
  );
}

class _QuickActionOverlay extends StatelessWidget {
  const _QuickActionOverlay({required this.anchor, required this.actions});

  final Rect anchor;
  final List<QuickAction> actions;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final width = math.min(screen.width - 32, actions.length * 76.0 + 16);
    final left = (anchor.center.dx - width / 2).clamp(
      16.0,
      screen.width - width - 16,
    );
    final above = anchor.top > 150;
    final top = above ? anchor.top - 96 : anchor.bottom + 12;
    return SizedBox.expand(
      child: Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            width: width,
            child: Material(
              color: Colors.transparent,
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: 1),
                duration: Motion.reduced(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 520),
                curve: StringersSprings.pop,
                builder: (context, v, child) => Opacity(
                  opacity: v.clamp(0.0, 1.0),
                  child: Transform.translate(
                    offset: Offset(0, 10 * (1 - v)),
                    child: Transform.scale(
                      scale: 0.92 + 0.08 * v,
                      alignment: above
                          ? Alignment.bottomCenter
                          : Alignment.topCenter,
                      child: child,
                    ),
                  ),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xF21D2025),
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x33000000),
                        blurRadius: 24,
                        offset: Offset(0, 10),
                      ),
                    ],
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        for (final (index, action) in actions.indexed)
                          _StaggeredAction(action: action, index: index),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StaggeredAction extends StatelessWidget {
  const _StaggeredAction({required this.action, required this.index});

  final QuickAction action;
  final int index;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Motion.reduced(context)
          ? Duration.zero
          : Duration(milliseconds: 520 + index * 50),
      curve: Interval(
        (70 + index * 50) / (520 + index * 50),
        1,
        curve: StringersSprings.pop,
      ),
      builder: (context, v, child) => Opacity(
        opacity: v.clamp(0.0, 1.0),
        child: Transform.translate(
          offset: Offset(0, 8 * (1 - v)),
          child: Transform.scale(scale: 0.8 + 0.2 * v, child: child),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          Navigator.of(context).pop();
          action.onPressed();
        },
        child: SizedBox(
          width: 68,
          height: 62,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(action.icon, color: Colors.white, size: 22),
              const SizedBox(height: 5),
              Text(
                action.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// multi-detent-spring-sheet: bottom sheet snapping between detents with
/// the source springs (SNAP 0.42/0.84). Grabber bends visually via the
/// standard iOS handle; scrim follows the sheet.
Future<T?> showDetentSheet<T>(
  BuildContext context, {
  required Widget Function(BuildContext, ScrollController) builder,
  List<double> detents = const [0.42, 0.68, 0.94],
}) {
  final reduced = Motion.reduced(context);
  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    // 只留自定义 grabber，关主题手柄防双横杠。
    showDragHandle: false,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: 0.32),
    sheetAnimationStyle: reduced
        ? AnimationStyle.noAnimation
        : const AnimationStyle(
            duration: Duration(milliseconds: 420),
            reverseDuration: Duration(milliseconds: 340),
            curve: ClampedCurve(StringersSprings.sheetSnap),
            reverseCurve: ClampedCurve(StringersSprings.sheetDrop),
          ),
    builder: (context) {
      final colors = Theme.of(context).colorScheme;
      return DraggableScrollableSheet(
        initialChildSize: detents[1],
        minChildSize: detents.first,
        maxChildSize: detents.last,
        snap: true,
        snapSizes: detents,
        expand: false,
        builder: (context, controller) => DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(StringersTokens.radiusSheet),
            ),
          ),
          child: Column(
            children: [
              const SizedBox(height: 10),
              Container(
                width: 38,
                height: 5,
                decoration: BoxDecoration(
                  color: colors.onSurfaceVariant.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              Expanded(child: builder(context, controller)),
            ],
          ),
        ),
      );
    },
  );
}
