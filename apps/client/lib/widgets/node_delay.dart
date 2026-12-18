import 'package:flutter/material.dart';

import '../theme/orbit_theme.dart';

class NodeDelay extends StatelessWidget {
  const NodeDelay({super.key, required this.ms, this.probing = false});

  final int? ms;
  final bool probing;

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final color = switch (ms) {
      null => t.error,
      < 150 => t.success,
      < 350 => t.warning,
      _ => t.error,
    };
    return Text(
      probing
          ? '测速中…'
          : ms == null
          ? '不可达'
          : '$ms ms',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: OrbitFonts.mono(
        context,
        size: 12,
        weight: FontWeight.w600,
        color: probing ? t.accentPrimary : color,
      ),
    );
  }
}
