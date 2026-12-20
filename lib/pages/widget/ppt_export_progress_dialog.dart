import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../cache/cached_image.dart';

import '../../utils/ppt_exporter.dart';

Future<PptPdfResult> buildPptWithProgressDialog(
  BuildContext context,
  List<String> paths, {
  List<(String, String)>? pages,
}) async {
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
    if (pages != null) {
      paths = await SlideImageStore.preparePagePaths(
        pages,
        onProgress: (done, total) {
          progress.value = PptExportProgress(
            progress: total == 0 ? 0 : 0.25 * done / total,
            current: done,
            total: total,
            message: '正在准备图片 ($done/$total)…',
          );
        },
      );
      if (paths.length != pages.length) {
        return PptPdfResult(
          bytes: null,
          total: pages.length,
          written: 0,
          skipped: [],
          error: '还有 ${pages.length - paths.length} 页无法获取，请重新加载课件后再导出',
        );
      }
    }
    return await PptExporter.build(
      paths,
      onProgress: (value) {
        progress.value = pages == null
            ? value
            : PptExportProgress(
                progress: 0.25 + 0.75 * value.progress,
                current: value.current,
                total: value.total,
                message: value.message,
                isSaving: value.isSaving,
              );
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

Future<int?> exportAndShareCoursewarePdf(
  BuildContext context,
  String title,
  List<(String, String)> pages,
) async {
  final result = await buildPptWithProgressDialog(
    context,
    const [],
    pages: pages,
  );
  if (!context.mounted) return null;
  if (!result.ok) throw FormatException(result.error ?? '生成 PDF 失败');

  final dir = await getApplicationDocumentsDirectory();
  final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_');
  final file = File(
    '${dir.path}/课件_${safe}_${DateTime.now().microsecondsSinceEpoch}.pdf',
  );
  await file.writeAsBytes(result.bytes!);
  if (!context.mounted) return null;
  final box = context.findRenderObject() as RenderBox?;
  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(file.path, mimeType: 'application/pdf')],
      subject: title,
      text: '共 ${result.written} 页',
      sharePositionOrigin: box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size,
    ),
  );
  return result.written;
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
