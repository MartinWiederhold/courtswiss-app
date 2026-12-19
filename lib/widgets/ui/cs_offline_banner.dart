import 'package:flutter/material.dart';

/// Dezenter Banner: "Offline – Stand: 14:32". Wird eingeblendet, wenn die
/// aktuelle Screen-Ansicht aus [OfflineCache] stammt.
class CsOfflineBanner extends StatelessWidget {
  final DateTime cachedAt;
  final String labelPrefix;

  const CsOfflineBanner({
    super.key,
    required this.cachedAt,
    this.labelPrefix = 'Offline – Stand',
  });

  String _format(DateTime dt) {
    final local = dt.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: const Color(0xFFFFF7ED), // amber-50
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.cloud_off_rounded,
              size: 14, color: Color(0xFFB45309)), // amber-700
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              '$labelPrefix: ${_format(cachedAt)}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Color(0xFFB45309),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
