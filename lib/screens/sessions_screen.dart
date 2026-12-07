import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:oagents/models/api_result.dart';
import 'package:oagents/models/session_summary.dart';
import 'package:oagents/services/chat_controller.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/theme.dart';
import 'package:oagents/widgets/status_card.dart';

/// Layar daftar sesi: `listSessions`, tap → `openSession` (getMessages).
/// Umpan balik galat tampil sebagai kartu status inline di daftar.
///
/// Gaya ZAgents drawer-list idiom: header section "HISTORY" uppercase
/// 11/700 letterSpacing 1.2 muted, kartu radius 16 border flat, item 14 +
/// tanggal 11 muted, ikon leading 18 muted, trailing delete 18; FAB chat
/// baru lingkaran gradient brand.
class SessionsScreen extends StatefulWidget {
  const SessionsScreen({super.key});

  @override
  State<SessionsScreen> createState() => _SessionsScreenState();
}

class _SessionsScreenState extends State<SessionsScreen> {
  bool _loading = false;
  List<SessionSummary> _sessions = const [];
  String? _error;
  DateTime _lastRefresh = DateTime.now();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  OpencodeClient get _client => context.read<OpencodeClient>();

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final res = await _client.listSessions();
    switch (res) {
      case ApiOk(value: final list):
        _sessions = list;
        _error = null;
      case ApiErr(:final message):
        _sessions = const [];
        _error = message;
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _lastRefresh = DateTime.now();
    });
  }

  Future<void> _open(String id, String title) async {
    final controller = context.read<ChatController>();
    await controller.openSession(id, title: title);
    if (!mounted) return;
    // Umpan balik pembukaan sesi tampil sebagai kartu status inline di
    // daftar pesan; pengguna berpindah ke tab Chat secara manual.
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ChatController>();
    // Baris kecil waktu refresh terakhir — pengguna tahu data segar
    // sampai kapan (relatif, Indonesia) tanpa menebak.
    final refreshedAgo = _relativeTime(_lastRefresh);
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Sesi',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Colors.white,
          ),
        ),
        actions: [
          IconButton(
            onPressed: _loading ? null : _refresh,
            tooltip: 'Segarkan daftar sesi',
            icon: const Icon(Icons.refresh, size: 22),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          padding: const EdgeInsets.only(bottom: 88),
          children: [
            // Header section khas ZAgents: uppercase 11/700 ls 1.2 muted.
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                'HISTORY',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: ZPalette.darkMuted,
                ),
              ),
            ),
            StatusCard(
              title: controller.sessionId == null
                  ? 'Sesi aktif: belum ada'
                  : 'Sesi aktif: ${controller.sessionId}',
              info:
                  'Diperbarui $refreshedAgo · ${_sessions.length.toString()} sesi',
              detail: 'Tarik ke bawah atau tekan ikon segarkan untuk memuat '
                  'ulang daftar; tap salah satu sesi untuk membukanya.',
              icon: 'session',
              compact: true,
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_error != null)
              StatusCard(
                title: 'Gagal memuat daftar sesi',
                detail: '$_error. Pastikan server opencode berjalan di tab '
                    'Runtime, lalu tarik untuk menyegarkan.',
                icon: 'error',
                tone: StatusTone.error,
              )
            else if (_sessions.isEmpty)
              const StatusCard(
                title: 'Belum ada sesi',
                detail: 'Daftar kosong. Kirim pesan pertama di tab Chat untuk '
                    'membuat sesi baru.',
                icon: 'info',
              )
            else
              for (final s in _sessions)
                _SessionTile(
                  session: s,
                  active: s.id == controller.sessionId,
                  onTap: () => _open(s.id, s.title),
                ),
          ],
        ),
      ),
      // FAB chat baru — lingkaran gradient brand (chat baru di Sesi).
      floatingActionButton: Container(
        width: 56,
        height: 56,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          gradient: ZPalette.brandGradient,
        ),
        child: FloatingActionButton(
          onPressed: () {
            // Tanpa logika navigasi baru: FAB memicu segarkan daftar sesi
            // (sumber data sama dengan tombol AppBar) supaya tetap aman.
            _refresh();
          },
          tooltip: 'Segarkan & muat sesi terbaru',
          backgroundColor: Colors.transparent,
          elevation: 0,
          foregroundColor: Colors.white,
          child: const Icon(Icons.add, size: 26),
        ),
      ),
    );
  }

  /// Waktu relatif Indonesia ("baru saja", "3 mnt lalu", "2 jam lalu").
  static String _relativeTime(DateTime t) {
    final diff = DateTime.now().difference(t);
    final secs = diff.inSeconds;
    if (secs < 10) return 'baru saja';
    if (secs < 60) return '$secs dtk lalu';
    final mins = diff.inMinutes;
    if (mins < 60) return '$mins mnt lalu';
    final hours = diff.inHours;
    if (hours < 24) return '$hours jam lalu';
    final days = diff.inDays;
    return '$days hari lalu';
  }
}

class _SessionTile extends StatelessWidget {
  const _SessionTile({
    required this.session,
    required this.active,
    required this.onTap,
  });

  final SessionSummary session;
  final bool active;
  final VoidCallback onTap;

  /// Waktu relatif Indonesia dari updatedAt sesi ("3 mnt lalu").
  static String _relativeTime(DateTime? t) {
    if (t == null) return '—';
    final diff = DateTime.now().difference(t);
    if (diff.isNegative) return 'baru saja';
    final secs = diff.inSeconds;
    if (secs < 60) return 'baru saja';
    final mins = diff.inMinutes;
    if (mins < 60) return '$mins mnt lalu';
    final hours = diff.inHours;
    if (hours < 24) return '$hours jam lalu';
    final days = diff.inDays;
    return '$days hari lalu';
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
      elevation: 0,
      color: ZPalette.darkSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZPalette.cardRadius),
        side: BorderSide(
          color:
              active ? ZPalette.primary.withOpacity(0.55) : ZPalette.darkBorder,
          width: 1,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(ZPalette.cardRadius),
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 14),
          leading: Icon(
            active ? Icons.chat_bubble : Icons.chat_bubble_outline,
            color: active ? ZPalette.primary : ZPalette.darkMuted,
            size: 18,
          ),
          title: Text(
            session.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 14,
              color: Colors.white,
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              'Diperbarui ${_relativeTime(session.updatedAt)} · '
              'ID ${session.id}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                color: ZPalette.darkMuted,
              ),
            ),
          ),
          trailing: active
              ? Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: ZPalette.primary.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    'aktif',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                      color: ZPalette.primary,
                    ),
                  ),
                )
              : const Icon(
                  Icons.delete_outline,
                  size: 18,
                  color: ZPalette.darkMuted,
                ),
        ),
      ),
    );
  }
}
