// Uji widget StatusCard — kontrak progress hasil commit c57e814:
// persen besar saat determinate, bar indeterminate (value null) tanpa persen,
// judul lebih besar saat emphasized, dan trailing tetap dirender.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oagents/widgets/status_card.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

double? _titleFontSize(WidgetTester tester) =>
    tester.widget<Text>(find.byType(Text).first).style?.fontSize;

void main() {
  testWidgets('progress=45 → teks "45%" tampil + bar determinate 0.45',
      (tester) async {
    await tester.pumpWidget(_wrap(const StatusCard(
      title: 'Mengunduh rootfs',
      detail: 'rootfs 12/28 MB',
      icon: 'download',
      tone: StatusTone.run,
      progress: 45,
      emphasized: true,
    )));
    expect(find.text('45%'), findsOneWidget);
    expect(find.text('Mengunduh rootfs'), findsOneWidget);
    expect(find.text('rootfs 12/28 MB'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, 0.45);
  });

  testWidgets(
      'progress=null + indeterminate=true → LinearProgressIndicator value null '
      '(tanpa teks persen)', (tester) async {
    await tester.pumpWidget(_wrap(const StatusCard(
      title: 'Menjalankan…',
      detail: 'Menunggu proot + opencode serve siap…',
      icon: 'run',
      tone: StatusTone.run,
      indeterminate: true,
    )));
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, isNull);
    // Tidak ada teks persen apa pun di kartu indeterminate.
    final pctTexts = find.byWidgetPredicate(
      (w) => w is Text && w.data != null && w.data!.endsWith('%'),
    );
    expect(pctTexts, findsNothing);
  });

  testWidgets(
      'emphasized=true → ukuran font judul lebih besar dari kartu biasa '
      '(bukan error)', (tester) async {
    // Kartu biasa (progress tanpa emphasized) sebagai pembanding.
    await tester.pumpWidget(_wrap(const StatusCard(
      title: 'Mengunduh rootfs',
      progress: 45,
    )));
    final biasa = _titleFontSize(tester);
    expect(biasa, isNotNull);
    // Kartu emphasized.
    await tester.pumpWidget(_wrap(const StatusCard(
      title: 'Mengunduh rootfs',
      progress: 45,
      emphasized: true,
    )));
    final besar = _titleFontSize(tester);
    expect(besar, isNotNull);
    expect(besar!, greaterThan(biasa!));
    // Persen emphasized dicetak 34px dengan angka tabular.
    final pct = tester.widget<Text>(find.text('45%'));
    expect(pct.style?.fontSize, 34);
    expect(
        pct.style?.fontFeatures, contains(const FontFeature.tabularFigures()));
  });

  testWidgets('trailing tetap dirender di kartu indeterminate', (tester) async {
    await tester.pumpWidget(_wrap(const StatusCard(
      title: 'Menjalankan…',
      icon: 'run',
      tone: StatusTone.run,
      indeterminate: true,
      trailing: Text('PID 1234'),
    )));
    expect(find.text('PID 1234'), findsOneWidget);
    expect(
        tester
            .widget<LinearProgressIndicator>(find.byType(
              LinearProgressIndicator,
            ))
            .value,
        isNull);
  });
}
