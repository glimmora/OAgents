import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:oagents/screens/home_screen.dart';
import 'package:oagents/screens/self_test_screen.dart';
import 'package:oagents/services/chat_controller.dart';
import 'package:oagents/services/credential_store.dart';
import 'package:oagents/services/opencode_client.dart';
import 'package:oagents/services/runtime_bridge.dart';
import 'package:oagents/theme.dart';

/// Mode uji mandiri untuk CI (emulator arm64): bila E2E_SELF_TEST=true,
/// app membuka SelfTestScreen yang menjalankan alur fake-bridge penuh
/// dan menampilkan hasil PASS/FAIL di layar (dibaca via uiautomator).
/// Build APK uji: --dart-define=E2E_SELF_TEST=true (lihat ci.yml job e2e).
const _selfTest = bool.fromEnvironment('E2E_SELF_TEST');

/// Crash diagnostik: engine Flutter release-AOT TIDAK meneruskan stdout/
/// uncaught error ke logcat (bukti run d0035ac: 0 baris 'flutter:').
/// Semua crash Dart dikirim via E2ELogPlugin native (Log.i tag
/// 'OAgentsE2E', prefix CRASH:) sehingga bisa dibaca:
///   adb logcat -d -s OAgentsE2E AndroidRuntime
final MethodChannel _crashChannel = const MethodChannel('oagents/e2elog');

void _logCrash(String line) {
  try {
    _crashChannel.invokeMethod<void>('log', 'CRASH: $line').catchError((_) {});
  } catch (_) {
    // Channel belum siap / tidak terdaftar — jangan pernah melempar dari
    // handler error (bahaya recursive crash).
  }
}

void main() {
  FlutterError.onError = (details) {
    _logCrash('FlutterError: ${details.exceptionAsString()}');
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    _logCrash('Uncaught: $error');
    return true;
  };
  runApp(_selfTest
      ? const MaterialApp(
          title: 'OAgents E2E',
          debugShowCheckedModeBanner: false,
          home: SelfTestScreen(),
        )
      : const OAgentsApp());
}

/// MaterialApp OAgents: tema gelap ZAgents, Provider setup, home =
/// HomeScreen.
class OAgentsApp extends StatelessWidget {
  const OAgentsApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<CredentialStore>(create: (_) => CredentialStore()),
        Provider<RuntimeBridge>(
          create: (context) {
            final bridge = RuntimeBridge()
              ..credentials = context.read<CredentialStore>();
            return bridge;
          },
        ),
        Provider<OpencodeClient>(
          create: (context) => OpencodeClient(
            bridge: context.read<RuntimeBridge>(),
          ),
        ),
        ChangeNotifierProvider<ChatController>(
          create: (context) => ChatController(
            client: context.read<OpencodeClient>(),
            runtimeBridge: context.read<RuntimeBridge>(),
          ),
        ),
        FutureProvider<SharedPreferences?>(
          initialData: null,
          create: (_) => SharedPreferences.getInstance(),
        ),
      ],
      child: Consumer<SharedPreferences?>(
        builder: (context, prefs, _) {
          final controller = context.read<ChatController>();
          if (prefs != null && !controller.ready) {
            // Muat sesi terakhir sekali setelah prefs tersedia.
            Future<void>(() async {
              await controller.ensurePrefsLoaded(prefs);
              await controller.loadLastSession();
            });
          }
          return MaterialApp(
            title: 'OAgents',
            debugShowCheckedModeBanner: false,
            theme: buildZAgentsTheme(),
            home: const HomeScreen(),
          );
        },
      ),
    );
  }
}
