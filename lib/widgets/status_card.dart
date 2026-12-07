import 'package:flutter/material.dart';

/// Kartu status inline reusable — SEMUA umpan balik UI OAgents memakai
/// kartu ini di dalam daftar pesan atau halaman runtime; tidak ada
/// popup notifikasi melayang.
class StatusCard extends StatelessWidget {
  const StatusCard({
    super.key,
    required this.title,
    this.detail,
    this.info,
    this.icon,
    this.progress,
    this.tone = StatusTone.info,
    this.trailing,
    this.onTap,
    this.compact = false,
    this.indeterminate = false,
    this.emphasized = false,
  });

  final String title;
  final String? detail;

  /// Baris info sekunder SEMANTIK (ukuran/kecepatan/uptime) — dicetak
  /// lebih menonjol dari [detail] (ukuran 13/12, warna penuh) supaya
  /// angka penting seperti "12,4 MB / 73,2 MB (1,8 MB/s)" selalu jelas
  /// terbaca, bukan tenggelam di kalimat panjang. Kosong/null → baris
  /// tidak dirender (pemanggil memutuskan fallback, mis. "—").
  final String? info;

  /// Simbol singkat (`ok`, `warn`, `run`, `info`) → ikon Material.
  final String? icon;

  /// 0..100 — bila non-null, tampil bar progres determinate + teks persen
  /// besar di sampingnya (`42%`), bukan cuma log.
  final int? progress;

  /// true → bar indeterminate (animasi mengalir, tanpa persen) untuk proses
  /// tanpa angka kemajuan (mis. "Menjalankan…").
  final bool indeterminate;

  /// true → judul & persen dicetak lebih besar (kartu progress instalasi).
  final bool emphasized;

  final StatusTone tone;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = _toneColor(scheme);
    final showProgress = progress != null || indeterminate;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: color.withOpacity(0.45), width: 1),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: EdgeInsets.all(compact ? 10 : 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (icon != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: Icon(
                        _iconData(icon!),
                        color: color,
                        size: emphasized ? 26 : 22,
                      ),
                    ),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        color: color,
                        fontWeight: FontWeight.w700,
                        fontSize: emphasized
                            ? 20
                            : compact
                                ? 13
                                : 15,
                      ),
                    ),
                  ),
                  // Persen besar di kanan judul (hanya progres determinate).
                  if (progress != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Text(
                        '$progress%',
                        style: TextStyle(
                          color: color,
                          fontWeight: FontWeight.w800,
                          fontFeatures: emphasized
                              ? const [FontFeature.tabularFigures()]
                              : null,
                          fontSize: emphasized ? 34 : 20,
                          height: 1,
                        ),
                      ),
                    ),
                  if (indeterminate && progress == null && trailing != null)
                    trailing!,
                ],
              ),
              // Baris info sekunder (angka penting: MB, kecepatan, uptime) —
              // selalu dengan ikon data agar mudah dibedakan dari kalimat
              // detail; dirender hanya bila tidak kosong.
              if (info != null && info!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Icon(
                      Icons.straighten_outlined,
                      size: 14,
                      color: color.withOpacity(0.8),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        info!,
                        style: TextStyle(
                          color: color,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          fontSize: compact ? 12 : 13,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (detail != null && detail!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  detail!,
                  style: TextStyle(
                    color: scheme.onSurface.withOpacity(0.75),
                    fontSize: compact ? 12 : 13,
                    height: 1.35,
                  ),
                ),
              ],
              if (showProgress) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    // Determinate bila ada angka; indeterminate (null value)
                    // saat mode berjalan tanpa persen — progress tetap tampil.
                    value: indeterminate || progress == null
                        ? null
                        : (progress! / 100),
                    minHeight: emphasized ? 10 : 6,
                    backgroundColor: scheme.surfaceContainerHighest,
                    color: color,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Color _toneColor(ColorScheme scheme) {
    switch (tone) {
      case StatusTone.info:
        return scheme.primary;
      case StatusTone.ok:
        return const Color(0xFF6FBF8B);
      case StatusTone.warn:
        return const Color(0xFFE0B25A);
      case StatusTone.error:
        return scheme.error;
      case StatusTone.run:
        return const Color(0xFFD4875A);
    }
  }

  static IconData _iconData(String icon) {
    switch (icon) {
      case 'ok':
        return Icons.check_circle_outline;
      case 'warn':
        return Icons.warning_amber_outlined;
      case 'error':
        return Icons.error_outline;
      case 'run':
        return Icons.play_circle_outline;
      case 'download':
        return Icons.download_outlined;
      case 'server':
        return Icons.dns_outlined;
      case 'chat':
        return Icons.chat_bubble_outline;
      case 'runtime':
        return Icons.memory_outlined;
      case 'session':
        return Icons.folder_open_outlined;
      default:
        return Icons.info_outline;
    }
  }
}

enum StatusTone { info, ok, warn, error, run }
