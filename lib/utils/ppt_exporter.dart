import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

class PptExportProgress {
  const PptExportProgress({
    required this.progress,
    required this.current,
    required this.total,
    required this.message,
    this.isSaving = false,
  });

  final double progress;

  /// 相同路径只处理一次，因此这里统计的是去重后的图片数。
  final int current;
  final int total;
  final String message;
  final bool isSaving;
}

/// PPT 导出为 PDF
///
/// 设计要点：
/// 1. JPEG 和 PNG 保留原始字节；其他图片无损转为 PNG。
/// 2. 图片并行预处理，PDF 在后台 isolate 合成。
/// 3. 任一页失败时拒绝导出，避免分享缺页的课件
class PptExporter {
  PptExporter._();

  /// 每页随图片比例变化；长边采用 A4 长边，避免额外留白或拉伸。
  static PdfPageFormat pageFormatFor(int width, int height) {
    if (width <= 0 || height <= 0) {
      throw const FormatException('图片尺寸无效');
    }
    final scale = PdfPageFormat.a4.height / (width > height ? width : height);
    return PdfPageFormat(width * scale, height * scale, marginAll: 0);
  }

  /// 合成 PDF。入参是逐页的本地图片路径，重复路径仍代表不同页。
  static Future<PptPdfResult> build(
    List<String> imagePaths, {
    void Function(PptExportProgress progress)? onProgress,
  }) async {
    final paths = List<String>.of(imagePaths);
    if (paths.isEmpty) {
      return const PptPdfResult(
        bytes: null,
        total: 0,
        written: 0,
        skipped: [],
        error: '没有可导出的 PPT 图片',
      );
    }

    final stopwatch = Stopwatch()..start();
    final uniquePaths = paths.toSet().toList();
    final total = uniquePaths.length;
    final images = <String, TransferableTypedData>{};
    var next = 0;
    var processed = 0;

    void reportPreparation() {
      onProgress?.call(
        PptExportProgress(
          progress: 0.4 * processed / total,
          current: processed,
          total: total,
          message: '正在处理幻灯片 ($processed/$total)…',
        ),
      );
    }

    reportPreparation();

    Future<void> worker() async {
      while (next < uniquePaths.length) {
        final path = uniquePaths[next++];
        try {
          final (bytes, webp) = await _prepareImage(path);
          final normalized = webp ? await _convertWebp(bytes) : bytes;
          images[path] = TransferableTypedData.fromList([normalized]);
        } catch (e) {
          debugPrint('导出 PDF：跳过 $path（$e）');
        }
        processed++;
        reportPreparation();
      }
    }

    const concurrency = 4;
    await Future.wait([
      for (var i = 0; i < concurrency && i < uniquePaths.length; i++) worker(),
    ]);
    stopwatch.stop();
    debugPrint(
      '导出 PDF：图片预处理耗时 ${stopwatch.elapsedMilliseconds}ms'
      '（${uniquePaths.length} 张图片，${paths.length} 页）',
    );

    final port = onProgress == null ? null : ReceivePort();
    try {
      final resultFuture = compute(_assembleWithProgress, (
        paths,
        images,
        total,
        port?.sendPort,
      ));
      if (port != null) {
        await Future.wait([
          resultFuture,
          port
              .takeWhile((event) => event != null)
              .cast<PptExportProgress>()
              .forEach(onProgress!),
        ], eagerError: true);
      }
      final result = await resultFuture;
      if (result.ok) {
        onProgress?.call(
          PptExportProgress(
            progress: 1,
            current: total,
            total: total,
            message: 'PDF 生成完成',
          ),
        );
      }
      return result;
    } finally {
      port?.close();
      images.clear();
    }
  }
}

/// 导出结果
class PptPdfResult {
  final Uint8List? bytes;

  /// 总页数（调用方传入的页面数，允许重复图片）
  final int total;

  /// 实际写入 PDF 的页数
  final int written;

  /// 跳过的图片（读取或解码失败）
  final List<String> skipped;

  /// 整体失败原因（bytes 为 null 时有值）
  final String? error;

  const PptPdfResult({
    required this.bytes,
    required this.total,
    required this.written,
    required this.skipped,
    this.error,
  });

  bool get ok =>
      bytes != null && written > 0 && written == total && skipped.isEmpty;
}

Future<PptPdfResult> _assembleWithProgress(
  (List<String>, Map<String, TransferableTypedData>, int, SendPort?) input,
) async {
  final (paths, images, total, port) = input;
  try {
    return await _assemblePdf(paths, images, total, port);
  } finally {
    port?.send(null);
  }
}

Future<PptPdfResult> _assemblePdf(
  List<String> imagePaths,
  Map<String, TransferableTypedData> prepared,
  int total,
  SendPort? progressPort,
) async {
  final doc = pw.Document();
  final imageContext = pw.Context(document: doc.document);
  final skipped = <String>[];
  var written = 0;
  // 重复幻灯片复用图片资源，PDF 页数和顺序仍按原始输入保留。
  final images = <String, pw.ImageProxy>{};
  final failed = <String>{};

  for (var index = 0; index < imagePaths.length; index++) {
    final path = imagePaths[index];
    try {
      if (failed.contains(path)) {
        skipped.add(path);
        continue;
      }
      var image = images[path];
      if (image == null) {
        final bytes = prepared.remove(path);
        if (bytes == null) {
          failed.add(path);
          skipped.add(path);
          continue;
        }
        final source = pw.MemoryImage(bytes.materialize().asUint8List());
        // 提前解码一次，让坏图能计入 skipped；后续页面直接复用 PDF 资源。
        image = pw.ImageProxy(source.resolve(imageContext, PdfPoint.zero));
        images[path] = image;
      }

      final pageImage = image;
      doc.addPage(
        pw.Page(
          pageFormat: PptExporter.pageFormatFor(
            pageImage.width!,
            pageImage.height!,
          ),
          margin: pw.EdgeInsets.zero,
          build: (context) =>
              pw.Center(child: pw.Image(pageImage, fit: pw.BoxFit.contain)),
        ),
      );
      written++;
    } catch (e) {
      failed.add(path);
      images.remove(path);
      skipped.add(path);
      debugPrint('导出 PDF：跳过 $path（$e）');
    } finally {
      final pages = index + 1;
      progressPort?.send(
        PptExportProgress(
          progress: 0.4 + 0.55 * pages / imagePaths.length,
          current: total,
          total: total,
          message: '正在组装 PDF 页面 ($pages/${imagePaths.length})…',
        ),
      );
    }
  }

  images.clear();
  prepared.clear();
  if (skipped.isNotEmpty) {
    return PptPdfResult(
      bytes: null,
      total: imagePaths.length,
      written: written,
      skipped: skipped,
      error: '${skipped.length}/${imagePaths.length} 页无法读取或解码，导出失败',
    );
  }

  final stopwatch = Stopwatch()..start();
  try {
    progressPort?.send(
      PptExportProgress(
        progress: 0.97,
        current: total,
        total: total,
        message: '正在合成 PDF 文件…',
        isSaving: true,
      ),
    );
    final bytes = await doc.save();
    return PptPdfResult(
      bytes: bytes,
      total: imagePaths.length,
      written: written,
      skipped: skipped,
    );
  } catch (e) {
    return PptPdfResult(
      bytes: null,
      total: imagePaths.length,
      written: written,
      skipped: skipped,
      error: '生成 PDF 失败：$e',
    );
  } finally {
    stopwatch.stop();
    debugPrint('导出 PDF：doc.save() 合成耗时 ${stopwatch.elapsedMilliseconds}ms');
  }
}

// 单独构造闭包，避免把预处理池中的其他图片一起发给 worker。
Future<(Uint8List, bool)> _prepareImage(String path) =>
    Isolate.run(() => _loadAndNormalize(path));

(Uint8List, bool) _loadAndNormalize(String path) {
  final raw = File(path).readAsBytesSync();
  if (raw.length > 3 && raw[0] == 0xff && raw[1] == 0xd8) {
    // PDF 库只读 JPEG 尺寸就会接受半文件。
    if (!_hasCompleteJpeg(raw)) throw const FormatException('JPEG 数据不完整');
    return (raw, false);
  }

  final data = ByteData.sublistView(raw);
  if (raw.length >= 8 &&
      data.getUint32(0) == 0x89504e47 &&
      data.getUint32(4) == 0x0d0a1a0a) {
    if (!_isCompletePng(data)) throw const FormatException('PNG 数据不完整');
    return (raw, false);
  }

  // 缓存文件使用 .bin 扩展名，按 RIFF/WEBP 签名识别。
  if (raw.length >= 12 &&
      data.getUint32(0) == 0x52494646 &&
      data.getUint32(8) == 0x57454250) {
    final riffSize = data.getUint32(4, Endian.little);
    if (riffSize < 4 || riffSize + 8 > raw.length) {
      throw const FormatException('WebP 数据不完整');
    }
    return (raw, true);
  }

  final decoded = img.decodeImage(raw);
  if (decoded == null) throw const FormatException('无法解码图片');
  return (img.encodePng(decoded), false);
}

/// 调用方已检查 8 字节 PNG 签名。IEND 块长度为零，CRC 为固定值。
/// 其余数据块与像素由 PDF 库解码并校验。
bool _isCompletePng(ByteData data) {
  final end = data.lengthInBytes - 12;
  return end >= 8 &&
      data.getUint32(end) == 0 &&
      data.getUint32(end + 4) == 0x49454e44 &&
      data.getUint32(end + 8) == 0xae426082;
}

/// 从根 isolate 调用 Flutter 引擎解码，保留第一帧及透明通道。
Future<Uint8List> _convertWebp(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final frame = await codec.getNextFrame();
    try {
      final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) throw const FormatException('无法转换 WebP 图片');
      return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

bool _hasCompleteJpeg(Uint8List raw) {
  var end = raw.length;
  while (end > 2 && raw[end - 1] == 0) {
    end--;
  }
  final hasTerminalEoi =
      end >= 4 && raw[end - 2] == 0xff && raw[end - 1] == 0xd9;

  var offset = 2; // SOI
  while (offset + 1 < raw.length) {
    // 和现有 JPEG 解码器一样，容忍数据段之间的额外填充字节。
    while (offset < raw.length && raw[offset] != 0xff) {
      offset++;
    }
    if (++offset >= raw.length) return false;
    while (offset < raw.length && raw[offset] == 0xff) {
      offset++;
    }
    if (offset >= raw.length) return false;
    final marker = raw[offset++];
    if (marker == 0xd9) return true; // EOI；允许结束块之后有尾随数据。
    if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
    if (offset + 2 > raw.length) return false;
    final length = (raw[offset] << 8) | raw[offset + 1];
    if (length < 2 || offset + length > raw.length) return false;
    offset += length; // 跳过 APP/EXIF 等段，不能把缩略图 EOI 当作主图结束。
    if (marker == 0xda) {
      // 查到主图扫描头后，才能用尾部 EOI，避免误认 APP 缩略图。
      if (hasTerminalEoi && offset <= end - 2) return true;
      // SOS：熵编码数据到下一个非转义、非重启标记为止。
      while (offset + 1 < raw.length) {
        final next = raw[offset + 1];
        if (raw[offset] == 0xff &&
            next != 0 &&
            !(next >= 0xd0 && next <= 0xd7)) {
          break;
        }
        offset++;
      }
    }
  }
  return false;
}
