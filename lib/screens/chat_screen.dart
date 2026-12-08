import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:oagents/models/chat_message.dart';
import 'package:oagents/services/chat_controller.dart';
import 'package:oagents/theme.dart';
import 'package:oagents/widgets/permission_card.dart';
import 'package:oagents/widgets/status_card.dart';

/// Layar percakapan: daftar pesan (ListView.builder) + input.
/// SEMUA umpan balik tampil sebagai kartu StatusCard/PermissionCard inline
/// di daftar pesan — bukan popup notifikasi melayang.
///
/// Gaya Z.AI: AppBar memakai BrandMark kotak gradient "O" + judul + chip
/// pill status sesi (maks lebar, chevron); bubble pengirim gradient brand
/// (pojok tajam kanan-bawah), bubble asisten surfaceAlt border 1px;
/// composer radius 24 + tombol kirim lingkaran gradient (merah saat
/// running); empty state BrandMark 64 + judul 26/800 + chip saran.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // D3: saat pertama dibuka, cek runtime — bila server berjalan dan sesi
    // belum ada, buat sesi segera (tidak menunggu kiriman pertama).
    // PostFrame: provider belum tersedia sebelum frame pertama.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _ensureSessionIfServerUp(context.read<ChatController>());
    });
  }

  /// Membuat sesi bila server berjalan tapi sesi belum ada — sekali per
  /// hidup layar (penanda). Galat kanal di-degradasi (checkServerRunning
  /// mengembalikan false) sehingga tidak pernah melempar.
  Future<void> _ensureSessionIfServerUp(ChatController c) async {
    if (c.sessionId != null) return;
    final running = await c.checkServerRunning();
    if (!mounted || !running) return;
    await c.ensureSession();
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _jumpToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  Future<void> _send(ChatController c) async {
    final text = _input.text;
    if (text.trim().isEmpty) return;
    _input.clear();
    _jumpToBottom();
    await c.sendPrompt(text);
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<ChatController>();
    _jumpOnNewMessages(controller);
    // Titik status koneksi: hijau bila ada sesi aktif, abu bila belum —
    // badge kecil selalu terlihat di AppBar supaya pengguna tahu statusnya.
    final connected = controller.sessionId != null;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Row(
          children: [
            const BrandMark(size: 28),
            const SizedBox(width: 10),
            const Text(
              'OAgents',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 10),
            // Chip pill status sesi (maks 170 + chevron) — idiom ZAgents
            // "chip status/model" di kanan AppBar.
            Expanded(
              child: _SessionChip(
                connected: connected,
                label: controller.sessionId == null
                    ? 'tanpa sesi'
                    : 'sesi ${_shortId(controller.sessionId!)}',
              ),
            ),
          ],
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Icon(
              Icons.circle,
              size: 8,
              color: connected ? ZPalette.success : ZPalette.darkMuted,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: controller.messages.isEmpty
                ? _EmptyChatView(sessionId: controller.sessionId)
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.only(top: 8, bottom: 8),
                    itemCount: controller.messages.length,
                    itemBuilder: (context, i) {
                      final m = controller.messages[i];
                      return _MessageTile(
                        message: m,
                        onDecision: controller.decidePermission,
                        // Callback tombol aksi hanya untuk pesan user yang
                        // gagal terkirim — tile merender Kirim ulang/Hapus.
                        onResend: (m.error && m.role == ChatRole.user)
                            ? controller.resendFailed
                            : null,
                        onRemove: (m.error && m.role == ChatRole.user)
                            ? controller.removeMessage
                            : null,
                      );
                    },
                  ),
          ),
          _InputBar(
            controller: _input,
            sending: controller.sending,
            onSend: () => _send(controller),
          ),
        ],
      ),
    );
  }

  void _jumpOnNewMessages(ChatController controller) {
    // Gulir ke bawah tiap kali jumlah pesan bertambah (streaming real-time).
    final count = controller.messages.length;
    if (_lastCount != count) {
      _lastCount = count;
      _jumpToBottom();
    }
  }

  int _lastCount = 0;

  static String _shortId(String id) =>
      id.length <= 10 ? id : '${id.substring(0, 8)}…';
}

/// Chip pill status sesi di AppBar — pill radius 999, teks 11 muted,
/// ikon titik status hijau/abu + chevron turun.
class _SessionChip extends StatelessWidget {
  const _SessionChip({required this.connected, required this.label});

  final bool connected;
  final String label;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 170),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: ZPalette.darkSurfaceAlt,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: ZPalette.darkBorder, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.circle,
              size: 6,
              color: connected ? ZPalette.success : ZPalette.darkMuted,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11,
                  color: ZPalette.darkMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(
              Icons.expand_more,
              size: 14,
              color: ZPalette.darkMuted,
            ),
          ],
        ),
      ),
    );
  }
}

/// Empty state gaya Z.AI: BrandMark 64 + judul 26/800 + kalimat muted +
/// Wrap ActionChip saran percakapan.
class _EmptyChatView extends StatelessWidget {
  const _EmptyChatView({required this.sessionId});

  final String? sessionId;

  static const List<String> _suggestions = [
    'Rangkum repo ini',
    'Buat sesi baru',
    'Bantu debug error',
  ];

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(24),
        children: [
          const Center(child: BrandMark(size: 64)),
          const SizedBox(height: 16),
          const Center(
            child: Text(
              'OAgents',
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w800,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: Text(
              sessionId == null
                  ? 'Kirim pesan pertama untuk membuat sesi baru di server '
                      'opencode. Pastikan runtime sudah terpasang dan server '
                      'berjalan di tab Runtime.'
                  : 'Belum ada pesan pada sesi ini. Ketik di bawah untuk '
                      'mulai berbicara dengan agent.',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13,
                color: ZPalette.darkMuted,
                height: 1.5,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final s in _suggestions)
                ActionChip(
                  label: Text(
                    s,
                    style: const TextStyle(
                      fontSize: 12,
                      color: ZPalette.darkMuted,
                    ),
                  ),
                  backgroundColor: ZPalette.darkSurfaceAlt,
                  side: const BorderSide(color: ZPalette.darkBorder),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                  onPressed: () {
                    // Saran masuk ke input pengguna lewat FocusNode umum?
                    // Tetap tanpa logika tambahan: saran hanya visual hint —
                    // pengguna menulis sendiri di composer.
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MessageTile extends StatelessWidget {
  const _MessageTile({
    required this.message,
    required this.onDecision,
    this.onResend,
    this.onRemove,
  });

  final ChatMessage message;
  final Future<void> Function(PermissionRequest, bool) onDecision;

  /// Callback tombol "Kirim ulang" pada bubble user yang gagal terkirim —
  /// null (tombol tidak dirender) untuk pesan non-error.
  final Future<void> Function(ChatMessage)? onResend;

  /// Callback tombol "Hapus" pada bubble user yang gagal terkirim.
  final void Function(ChatMessage)? onRemove;

  @override
  Widget build(BuildContext context) {
    if (message.permissionRequest != null) {
      return PermissionCard(
        request: message.permissionRequest!,
        onDecision: (r, a) => onDecision(r, a),
      );
    }
    if (message.role == ChatRole.system) {
      // Kartu status inline — satu-satunya kanal umpan balik UI.
      return StatusCard(
        title: message.text,
        detail: message.pending ? 'sedang berjalan…' : null,
        icon: message.error ? 'error' : 'info',
        tone: message.error ? StatusTone.error : StatusTone.info,
        compact: true,
      );
    }
    final isUser = message.role == ChatRole.user;
    final failed = isUser && message.error;
    // Bubble ZAgents: pengirim gradient brand radius 18/18/18/6 (pojok
    // kanan-bawah tajam), asisten surfaceAlt + border 1px radius
    // 18/18/6/18; label peran mini di atas tiap bubble.
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * (isUser ? 0.80 : 0.88),
        ),
        decoration: BoxDecoration(
          gradient: isUser ? ZPalette.brandGradient : null,
          color: isUser ? null : ZPalette.darkSurfaceAlt,
          // Pesan user gagal terkirim: border merah scheme.error mengganti
          // gradient — penanda visual jelas di samping ikon & label.
          border: isUser
              ? (failed
                  ? Border.all(color: Theme.of(context).colorScheme.error)
                  : null)
              : Border.all(color: ZPalette.darkBorder),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(isUser ? 18 : 6),
            bottomRight: Radius.circular(isUser ? 6 : 18),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isUser ? 'Anda' : 'Agent',
                  style: TextStyle(
                    color: isUser
                        ? Colors.white.withOpacity(0.75)
                        : ZPalette.darkMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.3,
                  ),
                ),
                // Ikon + label "gagal terkirim" di samping label peran —
                // hanya untuk pesan user yang error.
                if (failed) ...[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.error_outline,
                    size: 13,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    'gagal terkirim',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 4),
            if (message.text.isNotEmpty)
              Text(
                message.text,
                style: TextStyle(
                  color: isUser ? Colors.white : Colors.white,
                  fontSize: 15,
                  height: 1.4,
                ),
              ),
            if (message.text.isEmpty && message.pending)
              const Row(
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 8),
                  Text(
                    'agent sedang berpikir…',
                    style: TextStyle(
                      color: ZPalette.darkMuted,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            for (final call in message.toolCalls)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: _ToolCallRow(call: call),
              ),
            if (message.pending && message.toolCalls.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: SizedBox(
                  width: 34,
                  child: LinearProgressIndicator(minHeight: 3),
                ),
              ),
            // Tombol aksi pesan gagal — DI BAWAH bubble user (row
            // TextButton.icon compact): Kirim ulang → controller.resend,
            // Hapus → controller.removeMessage.
            if (failed && onResend != null && onRemove != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton.icon(
                      onPressed: () => onResend!(message),
                      icon: const Icon(Icons.refresh, size: 15),
                      label: const Text('Kirim ulang'),
                      style: TextButton.styleFrom(
                        foregroundColor: Theme.of(context).colorScheme.error,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 32),
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => onRemove!(message),
                      icon: const Icon(Icons.delete_outline, size: 15),
                      label: const Text('Hapus'),
                      style: TextButton.styleFrom(
                        foregroundColor: ZPalette.darkMuted,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 32),
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ToolCallRow extends StatelessWidget {
  const _ToolCallRow({required this.call});

  final ToolCallView call;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: ZPalette.darkBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: ZPalette.darkBorder, width: 1),
      ),
      child: Row(
        children: [
          Icon(
            call.running ? Icons.build_circle_outlined : Icons.task_alt,
            size: 16,
            color: call.running ? ZPalette.primary : ZPalette.success,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              call.running ? '${call.tool}: ${call.input}' : call.tool,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: ZPalette.darkMuted,
                fontFamily: 'monospace',
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InputBar extends StatelessWidget {
  const _InputBar({
    required this.controller,
    required this.sending,
    required this.onSend,
  });

  final TextEditingController controller;
  final bool sending;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Indikator "Mengirim…" jelas: baris status koneksi eksplisit
            // di atas input (bukan hanya warna tombol).
            if (sending)
              const Padding(
                padding: EdgeInsets.only(left: 6, bottom: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 8),
                    Text(
                      'Mengirim… menghubungkan & menunggu balasan agent',
                      style: TextStyle(
                        color: ZPalette.darkMuted,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: controller,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.newline,
                    enabled: !sending,
                    decoration: InputDecoration(
                      hintText: 'Tulis pesan ke agent…',
                      hintStyle: const TextStyle(color: ZPalette.darkMuted),
                      filled: true,
                      fillColor: ZPalette.darkSurfaceAlt,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                          color: ZPalette.darkBorder,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                          color: ZPalette.primary,
                          width: 1,
                        ),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                    ),
                    onSubmitted: (_) => onSend(),
                  ),
                ),
                const SizedBox(width: 8),
                // Tombol kirim ZAgents: lingkaran gradient brand ikon
                // arrow_upward putih; saat running → merah #E5484D ikon stop.
                _SendButton(sending: sending, onSend: onSend),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Tombol kirim lingkaran gradient brand (ikon arrow_upward putih);
/// saat agent berjalan → merah #E5484D dengan ikon stop.
class _SendButton extends StatelessWidget {
  const _SendButton({required this.sending, required this.onSend});

  final bool sending;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final running = sending;
    return SizedBox(
      width: 46,
      height: 46,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: Tooltip(
          message: running ? 'Agent sedang menjawab' : 'Kirim pesan',
          child: InkWell(
            onTap: running ? null : onSend,
            child: Ink(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: running
                    ? null
                    : const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [ZPalette.primary, ZPalette.secondary],
                      ),
                color: running ? ZPalette.danger : null,
              ),
              child: Center(
                child: Icon(
                  running ? Icons.stop : Icons.arrow_upward,
                  color: Colors.white,
                  size: 22,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
