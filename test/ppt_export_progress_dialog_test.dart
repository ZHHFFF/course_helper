import 'dart:async';
import 'dart:io';

import 'package:course_helper/pages/widget/ppt_export_progress_dialog.dart';
import 'package:course_helper/utils/ppt_exporter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  for (final succeeds in [true, false]) {
    testWidgets('Miuix 导出弹窗阻止手动关闭，并在结束时清理（成功 $succeeds）', (tester) async {
      final dir = Directory.systemTemp.createTempSync('ppt_progress_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/slide.png');
      if (succeeds) {
        file.writeAsBytesSync(img.encodePng(img.Image(width: 80, height: 45)));
      }
      final navigator = GlobalKey<NavigatorState>();
      final theme = MiuixThemeData.dark();
      final completion = Completer<PptPdfResult>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          home: MiuixTheme(
            data: theme,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => completion.complete(
                    buildPptWithProgressDialog(context, [file.path]),
                  ),
                  child: const Text('导出'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('导出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(MiuixCircularProgressIndicator), findsOneWidget);
      expect(find.byType(MiuixLinearProgressIndicator), findsOneWidget);
      final surface = tester.widget<MiuixSurface>(find.byType(MiuixSurface));
      expect(surface.color, theme.colors.surfaceContainer);
      await navigator.currentState!.maybePop();
      await tester.tapAt(const Offset(10, 10));
      expect(find.text('正在导出 PDF'), findsOneWidget);

      var done = false;
      final result = completion.future.then((value) {
        done = true;
        return value;
      });
      for (var i = 0; i < 200 && !done; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done, isTrue);
      expect((await result).ok, succeeds);
      expect(find.text('正在导出 PDF'), findsNothing);
      expect(find.text('导出'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
