import 'package:flutter/material.dart';

import '../models/client_models.dart';
import '../theme/orbit_theme.dart';

class NodeTitle extends StatelessWidget {
  const NodeTitle({
    super.key,
    required this.tag,
    required this.style,
    required this.measurement,
  });

  final String tag;
  final TextStyle style;
  final NodeMeasurement? measurement;

  @override
  Widget build(BuildContext context) {
    final title = Text(
      tag,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    if (measurement == null) return title;
    final country = measurement!.country;
    final t = context.orbit;
    return LayoutBuilder(
      builder: (context, constraints) => Row(
        children: [
          Flexible(
            child: Tooltip(message: tag, child: title),
          ),
          const SizedBox(width: 5),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.45),
            child: Tooltip(
              message: country == null
                  ? '未能确定节点服务器 IP 的归属地'
                  : '节点服务器 IP 归属地 · $country\n可能与实际出口不同\nIP Geolocation by DB-IP (https://db-ip.com)',
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: country == null ? t.surface2 : t.accentPrimarySoft,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  country ?? '未知',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: country == null ? t.textMuted : t.accentPrimary,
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
