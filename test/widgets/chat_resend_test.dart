// Uji: pesan pengguna yang gagal terkirim (error:true) dirender dengan
// penanda "gagal terkirim" + tombol "Kirim ulang" dan "Hapus"; menekan
// tombol memanggil resendFailed/removeMessage pada ChatController.
// Controller asli disubclass fake — pola test/screens/chat_screen_test.dart.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/models/chat_message.dart';
import 'package:oagents/screens/chat_screen.dart';
import 'package:oagents/services/chat_controller.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:provider/provider.dart';

/// Bridge dummy — semua metode controller yang dipakai layar sudah
/// di-override oleh [_FakeController], jadi bridge tak pernah dipanggil.
class _DummyBridge extends RuntimeBridge {
  @override
  Future<ProxyResponse> httpProxy({
    required String method,
    required String path,
    Map<String, String> headers = const {},
    String? body,
  }) async =>
      const ProxyResponse(status: 500, body: '{}');
}

class _FakeController extends ChatController {
  _FakeController() : super(client: OpencodeClient(bridge: _DummyBridge()));

  final List<ChatMessage> _msgs = <ChatMessage>[];
  int resendCalls = 0;
  int removeCalls = 0;

  @override
  List<ChatMessage> get messages => List.unmodifiable(_msgs);

  @override
  void seed(ChatMessage message) {
    _msgs.add(message);
    notifyListeners();
  }

  @override
  Future<void> resendFailed(ChatMessage message) async {
    resendCalls++;
    _msgs.removeWhere((m) => identical(m, message));
    notifyListeners();
  }

  @override
  void removeMessage(ChatMessage message) {
    removeCalls++;
    _msgs.removeWhere((m) => identical(m, message));
    notifyListeners();
  }
}

Widget _app(_FakeController c) => ChangeNotifierProvider<ChatController>.value(
      value: c,
      child: const MaterialApp(home: ChatScreen()),
    );

void main() {
  testWidgets('pesan gagal: penanda + tombol Kirim ulang/Hapus tampil',
      (tester) async {
    final controller = _FakeController();
    controller.seed(ChatMessage(
      role: ChatRole.user,
      text: 'tolong perbaiki bug',
      error: true,
      timestamp: DateTime.now(),
    ));
    controller.seed(ChatMessage(
      role: ChatRole.user,
      text: 'pesan normal',
      timestamp: DateTime.now(),
    ));
    await tester.pumpWidget(_app(controller));
    await tester.pump();

    expect(find.text('gagal terkirim'), findsOneWidget);
    expect(find.text('Kirim ulang'), findsOneWidget);
    expect(find.text('Hapus'), findsOneWidget);
    // Pesan normal tidak menampilkan tombol/tanda gagal.
    expect(find.text('tolong perbaiki bug'), findsOneWidget);
  });

  testWidgets('tekan Kirim ulang → resendFailed; tekan Hapus → removeMessage',
      (tester) async {
    final controller = _FakeController();
    controller.seed(ChatMessage(
      role: ChatRole.user,
      text: 'coba lagi dong',
      error: true,
      timestamp: DateTime.now(),
    ));
    await tester.pumpWidget(_app(controller));
    await tester.pump();

    await tester.tap(find.text('Kirim ulang'));
    await tester.pump();
    expect(controller.resendCalls, 1);
    expect(find.text('coba lagi dong'), findsNothing);

    // Seed ulang pesan gagal untuk tombol Hapus.
    controller.seed(ChatMessage(
      role: ChatRole.user,
      text: 'coba lagi dong',
      error: true,
      timestamp: DateTime.now(),
    ));
    await tester.pump();
    await tester.tap(find.text('Hapus'));
    await tester.pump();
    expect(controller.removeCalls, 1);
    expect(find.text('coba lagi dong'), findsNothing);
  });
}
