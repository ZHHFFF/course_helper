import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../utils/ppt_exporter.dart';

Future<PptPdfResult> buildPptWithProgressDialog(
  BuildContext context,
  List<String> paths,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final theme = MiuixTheme.of(context);
  final progress = ValueNotifier<PptExportProgress?>(null);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (dialogContext) => MiuixTheme(
      data: MiuixTheme.maybeOf(dialogContext) ?? theme,
      child: PopScope(
        canPop: false,
        child: _PptExportProgressPanel(progress: progress),
      ),
    ),
  );

  navigator.push(route);
  try {
    return await PptExporter.build(
      paths,
      onProgress: (value) {
        progress.value = value;
      },
    );
  } finally {
    // 只关闭本次导出的弹窗，即使其上方已经出现了另一条路由。
    if (navigator.mounted && route.isActive) {
      if (route.isCurrent) {
        navigator.pop();
      } else {
        navigator.removeRoute(route);
      }
    }
    await route.completed;
    progress.dispose();
  }
}

class _PptExportProgressPanel extends StatelessWidget {
  const _PptExportProgressPanel({required this.progress});

  final ValueListenable<PptExportProgress?> progress;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: MiuixSurface(
            color: theme.colors.surfaceContainer,
            cornerRadius: MiuixDialogDefaults.cornerRadius,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: SingleChildScrollView(
                child: ValueListenableBuilder<PptExportProgress?>(
                  valueListenable: progress,
                  builder: (context, value, _) {
                    final percent = ((value?.progress ?? 0) * 100).floor();
                    final message = value?.message ?? '正在准备导出…';
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(child: MiuixCircularProgressIndicator(size: 36)),
                        const SizedBox(height: 16),
                        MiuixText(
                          '正在导出 PDF',
                          style: theme.textStyles.title4,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        MiuixLinearProgressIndicator(
                          progress: value?.progress ?? 0,
                        ),
                        const SizedBox(height: 8),
                        Semantics(
                          liveRegion: true,
                          child: MiuixText(
                            '$message $percent%',
                            color: theme.colors.onSurfaceVariantSummary,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
