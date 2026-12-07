import 'package:flutter/material.dart';

import 'package:oagents/models/chat_message.dart';
import 'package:oagents/theme.dart';

/// Kartu izin tool inline: judul tool, ringkas perintah, tombol
/// Setuju/Tolak. Keputusan diteruskan lewat [onDecision] — tidak ada popup.
///
/// Gaya ZAgents: kartu flat bordered radius 16 di atas surface, aksen
/// warning #F59E0B; perintah dicetak mono di dalam kartu nested surfaceAlt.
class PermissionCard extends StatelessWidget {
  const PermissionCard({super.key, required this.request, this.onDecision});

  final PermissionRequest request;

  /// Callback keputusan pengguna: `true` = setuju, `false` = tolak.
  /// `null` saat keputusan sudah terkirim (kartu nonaktif).
  final void Function(PermissionRequest request, bool allowed)? onDecision;

  @override
  Widget build(BuildContext context) {
    final decided = request.decided;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
      elevation: 0,
      color: ZPalette.darkSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZPalette.cardRadius),
        side: const BorderSide(color: ZPalette.darkBorder, width: 1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Padding(
                  padding: EdgeInsets.only(right: 10),
                  child: Icon(
                    Icons.shield_outlined,
                    color: ZPalette.warning,
                    size: 22,
                  ),
                ),
                Expanded(
                  child: Text(
                    'Izin tool: ${request.tool}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Agent ingin menjalankan perintah berikut:',
              style: TextStyle(
                color: ZPalette.darkMuted,
                fontSize: 12,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: ZPalette.darkSurfaceAlt,
                borderRadius: BorderRadius.circular(ZPalette.smallRadius),
                border: Border.all(color: ZPalette.darkBorder, width: 1),
              ),
              child: Text(
                request.summary.isEmpty ? '—' : request.summary,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontFamily: 'monospace',
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (decided == null)
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onDecision == null
                          ? null
                          : () => onDecision!(request, true),
                      icon: const Icon(Icons.check, size: 18),
                      label: const Text('Setuju'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onDecision == null
                          ? null
                          : () => onDecision!(request, false),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ZPalette.danger,
                        side: const BorderSide(color: ZPalette.danger),
                      ),
                      icon: const Icon(Icons.block, size: 18),
                      label: const Text('Tolak'),
                    ),
                  ),
                ],
              )
            else
              Row(
                children: [
                  Icon(
                    decided ? Icons.check_circle_outline : Icons.block,
                    size: 18,
                    color: decided ? ZPalette.success : ZPalette.danger,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      decided
                          ? 'Disetujui — menunggu eksekusi lanjut.'
                          : 'Ditolak — eksekusi tool dibatalkan.',
                      style: const TextStyle(
                        color: ZPalette.darkMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
