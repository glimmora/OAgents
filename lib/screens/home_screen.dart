import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:oagents/screens/chat_screen.dart';
import 'package:oagents/screens/runtime_screen.dart';
import 'package:oagents/screens/sessions_screen.dart';
import 'package:oagents/services/runtime_bridge.dart';

/// Home dengan NavigationBar 3 tab: Chat, Sesi, Runtime.
/// Tab Runtime membawa badge titik status server (hijau = berjalan,
/// merah = berhenti) yang di-refresh berkala supaya pengguna tahu
/// kondisi server tanpa membuka tab Runtime.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tabIndex = 0;

  /// null = belum diketahui (titik abu); true/false = hidup/mati.
  bool? _serverRunning;
  Timer? _serverPoll;

  static const List<Widget> _tabs = <Widget>[
    ChatScreen(),
    SessionsScreen(),
    RuntimeScreen(),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshServer());
    // Poll status server ringan tiap 5 dtk — sumber yang sama dengan
    // RuntimeScreen (serverStatus) dan tidak menampilkan umpan balik apa
    // pun di sini, hanya titik badge.
    _serverPoll = Timer.periodic(const Duration(seconds: 5), (_) {
      _refreshServer();
    });
  }

  @override
  void dispose() {
    _serverPoll?.cancel();
    super.dispose();
  }

  Future<void> _refreshServer() async {
    if (!mounted) return;
    final bridge = context.read<RuntimeBridge?>();
    if (bridge == null) return;
    try {
      final s = await bridge.serverStatus();
      if (!mounted) return;
      setState(() => _serverRunning = s.running);
    } catch (_) {
      // Galat polling tidak mengganggu navigasi; titik kembali abu.
      if (mounted) setState(() => _serverRunning = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: _tabIndex, children: _tabs),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            selectedIcon: Icon(Icons.chat_bubble),
            label: 'Chat',
          ),
          const NavigationDestination(
            icon: Icon(Icons.folder_open_outlined),
            selectedIcon: Icon(Icons.folder_open),
            label: 'Sesi',
          ),
          // Titik status server di pojok ikon Runtime: hijau berjalan,
          // merah berhenti, abu belum diketahui — tidak const karena
          // warna badge mengikuti hasil polling status server.
          NavigationDestination(
            icon: _RuntimeIcon(serverRunning: _serverRunning),
            selectedIcon: _RuntimeIcon(
              serverRunning: _serverRunning,
              selected: true,
            ),
            label: 'Runtime',
          ),
        ],
      ),
    );
  }
}

/// Ikon Runtime + badge titik status server (hijau/merah/abu) di pojoknya.
class _RuntimeIcon extends StatelessWidget {
  const _RuntimeIcon({required this.serverRunning, this.selected = false});

  final bool? serverRunning;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final Color badgeColor;
    switch (serverRunning) {
      case true:
        badgeColor = const Color(0xFF6FBF8B);
      case false:
        badgeColor = scheme.error;
      case null:
        badgeColor = scheme.onSurface.withOpacity(0.35);
    }
    return SizedBox(
      width: 26,
      height: 26,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Center(
            child: Icon(
              selected ? Icons.memory : Icons.memory_outlined,
              size: 24,
            ),
          ),
          Positioned(
            right: -2,
            top: -2,
            child: Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: badgeColor,
                border: Border.all(
                  color: Theme.of(context).canvasColor,
                  width: 1.5,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
