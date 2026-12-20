import 'package:course_helper/navigation/miuix_page_route.dart';
// ============================================================================
// 课件离线浏览
// ============================================================================
//
// 「离线」的含义：图片全部走 `SlideImageStore` 的磁盘缓存
// （`lessons/<lessonId>/ppt/images/<digest>.bin`），缺页时通过历史 HTTP 接口补齐。
// 所以断网也能翻页 —— 这正是它与课堂内 `PresentationPage` 的根本区别
// （后者是实时跟随老师进度 + 收题答题的）。
//
// ⚠️ 它**不是**一个路由，而是 `CoursewarePage` 内部的第三层（由 `_stage` 切）。
// 为什么不用 `Navigator.push`：push 出来的路由会盖住玻璃底栏，而用户明确要求
// 「课件如果打开了，就要保活，切回去还是那个页面」—— 底栏被盖住就没法切 Tab 了。
// 代价是全屏看课件时底栏仍在（可用高度少 ~80dp），用户已确认接受。
// ============================================================================

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../cache/cached_image.dart';
import '../../cache/ppt_cache.dart';
import '../../cache/slide_scanner.dart';
import '../../models/presentation.dart';
import '../../utils/app_logger.dart';
import '../widget/miuix_nav_metrics.dart';
import '../widget/ppt_export_progress_dialog.dart';

/// 离线浏览一份已缓存的课件。
class CoursewareViewer extends StatefulWidget {
  const CoursewareViewer({
    super.key,
    required this.lessonId,
    required this.presentationId,
    required this.title,
    required this.topInset,
    this.cacheLessonId,
    this.prepare,
    this.onMessage,
  });

  /// 缓存目录身份（`lessons/<lessonId>/`）
  final String lessonId;

  final String presentationId;
  final String? cacheLessonId;
  final Future<void> Function(bool refresh)? prepare;
  final ValueChanged<String>? onMessage;

  /// 导出 PDF 时的文件名主体
  final String title;
  final double topInset;

  @override
  State<CoursewareViewer> createState() => CoursewareViewerState();
}

class CoursewareViewerState extends State<CoursewareViewer> {
  static const String _tag = 'CoursewareViewer';

  final PageController _pageController = PageController();
  final ScrollController _listController = ScrollController();
  int _index = 0;
  bool _singlePage = false;
  bool _zoomed = false;
  double _listOffset = 0;
  int _openedIndex = 0;
  bool _exporting = false;
  late Future<Presentation?> _future;
  Presentation? _cachedPresentation;
  late String _imageLessonId = widget.lessonId;
  Object? _loadIssue;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<Presentation?> _load({bool refresh = false}) async {
    _loading = true;
    _loadIssue = null;
    try {
      final local = await PptCache.load(_imageLessonId, widget.presentationId);
      if (widget.prepare == null ||
          (!refresh &&
              local != null &&
              local.hasEverySlide &&
              await SlideImageStore.hasAllSlides(
                _imageLessonId,
                local.slides,
              ))) {
        return local;
      }
      try {
        await widget.prepare!(refresh);
      } catch (e) {
        _loadIssue = e;
      }
      final onlineLessonId = widget.cacheLessonId ?? widget.lessonId;
      final online = await PptCache.load(onlineLessonId, widget.presentationId);
      if (online != null &&
          online.slides.isNotEmpty &&
          (local == null ||
              _loadIssue == null ||
              _imageLessonId == onlineLessonId)) {
        _imageLessonId = onlineLessonId;
        return online;
      }
      return local;
    } finally {
      _loading = false;
    }
  }

  void reload() {
    if (_loading || _exporting || widget.prepare == null) return;
    setState(() => _future = _load(refresh: true));
  }

  @override
  void dispose() {
    _pageController.dispose();
    _listController.dispose();
    super.dispose();
  }

  bool exitSinglePage() {
    if (!_singlePage) return false;
    if (_index != _openedIndex && _cachedPresentation != null) {
      final presentation = _cachedPresentation!;
      final ratio = presentation.width > 0 && presentation.height > 0
          ? presentation.width / presentation.height
          : 4 / 3;
      _listOffset =
          widget.topInset +
          _index * (MediaQuery.sizeOf(context).width / ratio + 10);
    }
    setState(() {
      _singlePage = false;
      _zoomed = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _listController.hasClients) {
        _listController.jumpTo(
          _listOffset.clamp(0.0, _listController.position.maxScrollExtent),
        );
      }
    });
    return true;
  }

  /// 供外部顶栏 actions 调用的全屏入口
  void openFullscreen() {
    final pres = _cachedPresentation;
    if (pres != null && pres.slides.isNotEmpty) {
      _openFullscreen(pres);
    }
  }

  /// 供外部顶栏 actions 调用的导出入口
  void exportPdfAction() {
    final pres = _cachedPresentation;
    if (pres != null && !_exporting) {
      _exportPdf(pres);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    if (widget.onMessage case final messageHandler?) {
      messageHandler(message);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Presentation?>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        final presentation = snapshot.data;
        if (presentation == null || presentation.slides.isEmpty) {
          return _buildEmpty(context);
        }
        _cachedPresentation = presentation;
        return _buildViewer(context, presentation);
      },
    );
  }

  Widget _buildEmpty(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            MiuixIcon(
              icon: Icons.cloud_off_outlined,
              size: 44,
              tint: colors.onSurfaceVariantSummary,
            ),
            const SizedBox(height: 12),
            MiuixText(
              '这份课件没有本地缓存',
              fontSize: 16,
              color: colors.onSurfaceSecondary,
            ),
            const SizedBox(height: 6),
            MiuixText(
              _loadIssue?.toString() ?? '可以重新加载在线课件',
              fontSize: 13,
              color: colors.onSurfaceVariantSummary,
            ),
            if (widget.prepare != null)
              MiuixTextButton('重新加载', onPressed: reload),
          ],
        ),
      ),
    );
  }

  Widget _buildViewer(BuildContext context, Presentation presentation) {
    final total = presentation.slides.length;
    if (_singlePage) {
      return Padding(
        padding: EdgeInsets.only(
          top: widget.topInset,
          bottom: miuixNavBarOccupied(context),
        ),
        child: Stack(
          children: [
            PageView.builder(
              controller: _pageController,
              physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
              itemCount: total,
              onPageChanged: (i) => setState(() {
                _index = i;
                _zoomed = false;
              }),
              itemBuilder: (context, i) => _ZoomableSlide(
                key: ValueKey(i),
                onZoomChanged: (zoomed) {
                  if (i == _index && _zoomed != zoomed) {
                    setState(() => _zoomed = zoomed);
                  }
                },
                child: _buildSlide(context, presentation.slides[i]),
              ),
            ),
            Positioned(
              top: 8,
              right: 16,
              child: Text('${_index + 1} / $total'),
            ),
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final ratio = presentation.width > 0 && presentation.height > 0
            ? presentation.width / presentation.height
            : 4 / 3;
        final itemHeight = width / ratio + 10;
        return ListView.builder(
          controller: _listController,
          padding: EdgeInsets.only(
            top: widget.topInset,
            bottom: miuixNavBarOccupied(context) + 12,
          ),
          itemExtent: itemHeight,
          itemCount: total,
          itemBuilder: (context, i) => Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GestureDetector(
              onTap: () {
                _listOffset = _listController.offset;
                _openedIndex = i;
                setState(() {
                  _index = i;
                  _singlePage = true;
                });
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _pageController.hasClients) {
                    _pageController.jumpToPage(i);
                  }
                });
              },
              child: AspectRatio(
                aspectRatio: ratio,
                child: _buildSlide(context, presentation.slides[i]),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _openFullscreen(Presentation presentation) async {
    final result = await Navigator.of(context).push<int>(
      MiuixPageRoute(
        builder: (context) => CoursewareFullscreenViewer(
          presentation: presentation,
          lessonId: _imageLessonId,
          title: widget.title,
          initialIndex: _index,
        ),
      ),
    );
    if (result != null && mounted) {
      setState(() => _index = result);
      if (_singlePage && _pageController.hasClients) {
        _pageController.jumpToPage(result);
      }
      if (!_singlePage && _listController.hasClients) {
        final ratio = presentation.width > 0 && presentation.height > 0
            ? presentation.width / presentation.height
            : 4 / 3;
        final itemHeight = MediaQuery.sizeOf(context).width / ratio + 10;
        _listController.jumpTo(
          (widget.topInset + result * itemHeight).clamp(
            0.0,
            _listController.position.maxScrollExtent,
          ),
        );
      }
    }
  }

  Widget _buildSlide(BuildContext context, PresentationSlide slide) {
    final url = SlideScanner.slideImageOf(slide);
    if (url.isEmpty) {
      return Center(
        child: MiuixText(
          '第 ${slide.index + 1} 页没有图片',
          color: MiuixTheme.of(context).colors.onSurfaceVariantSummary,
        ),
      );
    }

    return Image(
      // `SlideImage` 是走磁盘缓存的 ImageProvider：命中磁盘直接解码，
      // 没命中才下载。离线时没缓存会走 errorBuilder，不会白屏。
      image: SlideImage(_imageLessonId, url),
      fit: BoxFit.contain,
      loadingBuilder: (context, child, loadingProgress) {
        if (loadingProgress == null) return child;
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 12),
              MiuixText(
                '正在读取第 ${slide.index + 1} 页…',
                fontSize: 13,
                color: MiuixTheme.of(context).colors.onSurfaceVariantSummary,
              ),
            ],
          ),
        );
      },
      errorBuilder: (context, error, stack) => Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MiuixIcon(
                icon: Icons.broken_image_outlined,
                size: 40,
                tint: MiuixTheme.of(context).colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
              MiuixText(
                '第 ${slide.index + 1} 页暂未缓存到本地',
                fontSize: 14,
                color: MiuixTheme.of(context).colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 6),
              MiuixText(
                '可继续滑动翻看其他页',
                fontSize: 12,
                color: MiuixTheme.of(context).colors.onSurfaceVariantSummary,
              ),
              if (widget.prepare != null)
                MiuixTextButton('重新加载此课件', onPressed: reload),
            ],
          ),
        ),
      ),
    );
  }

  /// 把整份课件合成 PDF 并调起系统分享。
  ///
  /// 与 `PresentationPage._exportPresentationPdf` 同源，但**拒绝缺页**这一条
  /// 在这里更关键：离线浏览时图片可能只缓存了一部分，缺页导出会得到一个
  /// 页码错乱的文件，用户拿到才发现 —— 不如当场说清楚。
  Future<void> _exportPdf(Presentation presentation) async {
    if (_exporting) return;
    setState(() => _exporting = true);

    try {
      var data = presentation;
      if (widget.prepare != null &&
          _loadIssue == null &&
          (!data.hasEverySlide ||
              !await SlideImageStore.hasAllSlides(
                _imageLessonId,
                data.slides,
              ))) {
        final repaired = await _load();
        if (repaired != null) {
          data = repaired;
          if (mounted) setState(() => _future = Future.value(repaired));
        }
      }
      if (!mounted) return;
      if (!data.hasEverySlide) {
        throw const FormatException('课件页数不完整，请重新加载后再导出');
      }
      await exportAndShareCoursewarePdf(context, widget.title, [
        for (final url in SlideScanner.exportPageUrlsOf(data.slides))
          (_imageLessonId, url),
      ]);
    } catch (e) {
      AppLogger.e(_tag, '导出失败：$e');
      _toast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }
}

class _ZoomableSlide extends StatefulWidget {
  const _ZoomableSlide({
    super.key,
    required this.child,
    required this.onZoomChanged,
  });

  final Widget child;
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_ZoomableSlide> createState() => _ZoomableSlideState();
}

class _ZoomableSlideState extends State<_ZoomableSlide> {
  final TransformationController _transform = TransformationController();
  bool _zoomed = false;

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _syncZoom() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
    if (zoomed == _zoomed) return;
    setState(() => _zoomed = zoomed);
    widget.onZoomChanged(zoomed);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => GestureDetector(
      onDoubleTap: () {
        if (_zoomed) {
          _transform.value = Matrix4.identity();
        } else {
          final center = Offset(
            constraints.maxWidth / 2,
            constraints.maxHeight / 2,
          );
          _transform.value = Matrix4.identity()
            ..setEntry(0, 0, 2)
            ..setEntry(1, 1, 2)
            ..setTranslationRaw(-center.dx, -center.dy, 0);
        }
        _syncZoom();
      },
      child: InteractiveViewer(
        transformationController: _transform,
        minScale: 1,
        maxScale: 4,
        panEnabled: _zoomed,
        onInteractionUpdate: (_) => _syncZoom(),
        onInteractionEnd: (_) => _syncZoom(),
        child: widget.child,
      ),
    ),
  );
}

/// 课件全屏横屏沉浸浏览路由
class CoursewareFullscreenViewer extends StatefulWidget {
  const CoursewareFullscreenViewer({
    super.key,
    required this.presentation,
    required this.lessonId,
    required this.title,
    required this.initialIndex,
  });

  final Presentation presentation;
  final String lessonId;
  final String title;
  final int initialIndex;

  @override
  State<CoursewareFullscreenViewer> createState() =>
      _CoursewareFullscreenViewerState();
}

class _CoursewareFullscreenViewerState
    extends State<CoursewareFullscreenViewer> {
  late final PageController _controller;
  late int _currentIndex;
  bool _showControls = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _controller = PageController(initialPage: widget.initialIndex);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _startHideTimer();
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) {
      _startHideTimer();
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _controller.dispose();
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slides = widget.presentation.slides;
    final total = slides.length;

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        // dispose will safely restore orientations
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          onTap: _toggleControls,
          behavior: HitTestBehavior.opaque,
          child: Stack(
            children: [
              PageView.builder(
                controller: _controller,
                itemCount: total,
                onPageChanged: (i) {
                  setState(() => _currentIndex = i);
                  _startHideTimer();
                },
                itemBuilder: (context, i) {
                  final slide = slides[i];
                  final url = SlideScanner.slideImageOf(slide);
                  if (url.isEmpty) {
                    return const Center(
                      child: Text(
                        '无图片',
                        style: TextStyle(color: Colors.white70),
                      ),
                    );
                  }
                  return InteractiveViewer(
                    maxScale: 5,
                    child: Center(
                      child: Image(
                        image: SlideImage(widget.lessonId, url),
                        fit: BoxFit.contain,
                        errorBuilder: (context, err, stack) => Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.broken_image_outlined,
                                color: Colors.white54,
                                size: 48,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '第 ${i + 1} 页未缓存到本地',
                                style: const TextStyle(color: Colors.white54),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
              // 上一页箭头
              if (_currentIndex > 0)
                Positioned(
                  left: 16,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: AnimatedOpacity(
                      opacity: _showControls ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 200),
                      child: IconButton(
                        icon: const Icon(
                          Icons.chevron_left,
                          color: Colors.white,
                          size: 36,
                        ),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black45,
                        ),
                        onPressed: _showControls
                            ? () {
                                _controller.previousPage(
                                  duration: const Duration(milliseconds: 250),
                                  curve: Curves.easeOutCubic,
                                );
                                _startHideTimer();
                              }
                            : null,
                      ),
                    ),
                  ),
                ),
              // 下一页箭头
              if (_currentIndex < total - 1)
                Positioned(
                  right: 16,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: AnimatedOpacity(
                      opacity: _showControls ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 200),
                      child: IconButton(
                        icon: const Icon(
                          Icons.chevron_right,
                          color: Colors.white,
                          size: 36,
                        ),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black45,
                        ),
                        onPressed: _showControls
                            ? () {
                                _controller.nextPage(
                                  duration: const Duration(milliseconds: 250),
                                  curve: Curves.easeOutCubic,
                                );
                                _startHideTimer();
                              }
                            : null,
                      ),
                    ),
                  ),
                ),
              // 顶栏浮动控件
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: AnimatedOpacity(
                  opacity: _showControls ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 200),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.black87, Colors.transparent],
                      ),
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          icon: const Icon(
                            Icons.arrow_back,
                            color: Colors.white,
                          ),
                          onPressed: () =>
                              Navigator.of(context).pop(_currentIndex),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            widget.title,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '${_currentIndex + 1} / $total',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          icon: const Icon(
                            Icons.fullscreen_exit,
                            color: Colors.white,
                          ),
                          onPressed: () =>
                              Navigator.of(context).pop(_currentIndex),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
