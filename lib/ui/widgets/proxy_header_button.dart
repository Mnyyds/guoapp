import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../vpn/subscription_manager.dart';
import '../app_scope.dart';

enum ProxyHeaderStyle { plain, compact, standard }

class ProxyHeaderButton extends StatelessWidget {
  const ProxyHeaderButton({super.key, this.style = ProxyHeaderStyle.compact});

  final ProxyHeaderStyle style;

  @override
  Widget build(BuildContext context) {
    final controller = VpnController.instance;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final on = controller.running;
        final television = AppScope.of(context).television;
        final size = television ? 24.0 : 28.0;
        final iconColor =
            IconTheme.of(context).color ??
            Theme.of(context).colorScheme.onSurface;
        return IconButton(
          tooltip: on ? tr('关闭节点代理') : tr('开启节点代理'),
          onPressed: controller.busy ? null : () => _toggle(context, !on),
          style: switch (style) {
            ProxyHeaderStyle.compact => IconButton.styleFrom(
              padding: EdgeInsets.zero,
              minimumSize: const Size(40, 40),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              backgroundColor: Colors.transparent,
              splashFactory: NoSplash.splashFactory,
            ),
            ProxyHeaderStyle.plain => IconButton.styleFrom(
              backgroundColor: Colors.transparent,
              foregroundColor: iconColor,
              splashFactory: NoSplash.splashFactory,
              shape: const CircleBorder(),
            ),
            ProxyHeaderStyle.standard => IconButton.styleFrom(
              backgroundColor: Colors.transparent,
              foregroundColor: iconColor,
              splashFactory: NoSplash.splashFactory,
            ),
          },
          icon: SizedBox(
            width: size,
            height: size,
            child: CustomPaint(
              painter: _PaperPlanePainter(on: on, offColor: iconColor),
            ),
          ),
        );
      },
    );
  }

  Future<void> _toggle(BuildContext context, bool enable) async {
    final controller = VpnController.instance;
    try {
      await controller.ensureLoaded();
      await controller.setRunning(enable);
    } catch (e) {
      if (!context.mounted) return;
      final message = controller.actionError.isNotEmpty
          ? controller.actionError
          : '$e';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }
}

class _PaperPlanePainter extends CustomPainter {
  const _PaperPlanePainter({required this.on, required this.offColor});

  final bool on;
  final Color offColor;

  static const _gradient = LinearGradient(
    begin: Alignment(-0.833, 0.833),
    end: Alignment(0.833, -0.833),
    colors: [Color(0xFFF59E0B), Color(0xFFEC4899), Color(0xFF8B5CF6)],
    stops: [0, 0.55, 1],
  );

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / 48;
    canvas.save();
    canvas.scale(scale);
    final body = Path()
      ..moveTo(40, 8)
      ..lineTo(14, 20)
      ..lineTo(24, 25)
      ..lineTo(27, 37)
      ..lineTo(32, 28)
      ..lineTo(39, 32)
      ..close();
    final fold = Path()
      ..moveTo(24, 25)
      ..lineTo(40, 8);
    final trail = Path()
      ..moveTo(6, 42)
      ..cubicTo(12, 35, 19, 43, 26, 37);
    final shader = _gradient.createShader(const Rect.fromLTWH(0, 0, 48, 48));
    if (on) {
      canvas.drawPath(
        body,
        Paint()
          ..style = PaintingStyle.fill
          ..color = const Color.fromRGBO(236, 72, 153, 0.14),
      );
    }
    final strokeColor = on ? const Color(0xFF1E293B) : offColor;
    final bodyStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = strokeColor;
    canvas.drawPath(body, bodyStroke);
    final foldStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = on ? 3.4 : 3
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    if (on) {
      foldStroke.shader = shader;
    } else {
      foldStroke.color = offColor;
    }
    canvas.drawPath(fold, foldStroke);
    final trailStroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.8
      ..strokeCap = StrokeCap.round;
    if (on) {
      trailStroke.shader = shader;
    } else {
      trailStroke.color = offColor;
    }
    _drawDashed(canvas, trail, trailStroke, 0.5, 5.5);
    canvas.restore();
  }

  void _drawDashed(
    Canvas canvas,
    Path path,
    Paint paint,
    double dash,
    double gap,
  ) {
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final next = math.min(dist + dash, metric.length);
        canvas.drawPath(metric.extractPath(dist, next), paint);
        dist += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PaperPlanePainter oldDelegate) =>
      oldDelegate.on != on || oldDelegate.offColor != offColor;
}
