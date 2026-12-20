import 'dart:convert';
import 'dart:io';

import 'package:course_helper/api/api_service.dart';
import 'package:course_helper/api/rc_crawler.dart';
import 'package:course_helper/session/account.dart';
import 'package:dio/dio.dart';
import 'package:course_helper/cache/cached_image.dart';
import 'package:image/image.dart' as img;

import 'package:course_helper/cache/course_cache.dart';
import 'package:course_helper/cache/ppt_cache.dart';
import 'package:course_helper/main.dart';
import 'package:course_helper/pages/courseware/list.dart';
import 'package:course_helper/pages/courseware/viewer.dart';
import 'package:course_helper/platform.dart';
import 'package:course_helper/setting/theme_setting.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_miuix/miuix.dart';

import 'support/classroom_test_env.dart';
import 'support/json_http_adapter.dart';

class _Images implements HttpClientAdapter {
  final urls = <String>[];
  bool rejectMissing = false;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    urls.add(options.path);
    if (rejectMissing && options.uri.path.endsWith('/missing.png')) {
      return ResponseBody.fromString('', 404);
    }
    return ResponseBody.fromBytes(
      img.encodePng(img.Image(width: 100, height: 75)),
      200,
    );
  }

  @override
  void close({bool force = false}) {}
}

const _cachedPpt = {
  'title': '导航课件',
  'width': 800,
  'height': 600,
  'slides': [
    {'index': 0},
    {'index': 1},
    {'index': 2},
  ],
};

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  // File and directory streams need real event-loop turns as well as frames.
  // A loading spinner alone cannot be resolved by pumpAndSettle's fake clock.
  for (var i = 0; i < 30 && finder.evaluate().isEmpty; i++) {
    await flushClassroomTasks(tester);
  }
  expect(finder, findsAtLeastNWidgets(1));
  await tester.pumpAndSettle();
}

Future<Object?> _backEvent(
  WidgetTester tester,
  String method, {
  double progress = 0,
}) async {
  const codec = StandardMethodCodec();
  Object? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/backgesture',
    codec.encodeMethodCall(
      MethodCall(method, {
        'touchOffset': [5.0, 300.0],
        'progress': progress,
        'swipeEdge': 0,
      }),
    ),
    (data) => response = data == null ? null : codec.decodeEnvelope(data),
  );
  return response;
}

Future<void> _mountCourseware(WidgetTester tester) async {
  await tester.pumpWidget(const MyApp());
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tap(find.text('课件').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await _waitFor(tester, find.text('导航课程'));
  expect(find.text('导航课程'), findsOneWidget);
}

Future<void> _openPpt(WidgetTester tester) async {
  await tester.tap(find.text('导航课程').last);
  await _waitFor(tester, find.text('已缓存课件 (1)'));
  await tester.tap(find.text('导航课件').last);
  await _waitFor(tester, find.text('第 1 页没有图片'));
  expect(find.byType(CoursewareViewer), findsOneWidget);
}

void main() {
  late ClassroomTestEnv env;
  setUp(() async {
    env = await ClassroomTestEnv.create();
    await PlatformManager().setPlatform(PlatformType.rainClassroom);
    ThemeSetting.predictiveBack.value = true;
    ThemeSetting.blurEnabled.value = false;
    ThemeSetting.floatingNavBar.value = false;
    await PptCache.save(
      'navigation-lesson',
      'navigation-ppt',
      _cachedPpt,
      courseName: '导航课程',
    );
  });
  tearDown(() async {
    ThemeSetting.mode.value = ThemeMode.system;
    ThemeSetting.blurEnabled.value = true;
    await env.dispose();
  });

  for (final scenario in ['零缓存', '部分失败重试', '已有首份检查更新']) {
    testWidgets('底栏抓取同名课件并分别导出 · $scenario', (tester) async {
      await tester.binding.setSurfaceSize(const Size(480, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      AccountManager.setCurrentSessionTemp('mock-student');
      final images = _Images();
      final old = SlideImageStore.debugSwapAdapter(images);
      addTearDown(() => SlideImageStore.debugSwapAdapter(old));
      final requests = <String>[];
      final shared = <String>[];
      final partial = scenario == '部分失败重试';
      var onlyA = scenario == '已有首份检查更新';
      var rejectB = partial;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/share'),
        (call) async {
          shared.add((call.arguments['paths'] as List).single as String);
          return 'success';
        },
      );
      ApiService.debugSetHttpClientAdapter(
        JsonHttpAdapter((options) async {
          final path = options.uri.path;
          Object data = [];
          if (path.endsWith('/learning_list/')) {
            data = [
              {
                'course_id': 'course',
                'classroom_id': 'class',
                'course_name': '零缓存课程',
              },
            ];
          } else if (path.endsWith('/logs/learn/class')) {
            data = [
              {
                'id': 'log',
                'type': 14,
                'title': '第七讲',
                'lesson_id': 'lesson',
                'presentations': [
                  {'id': 'resource', 'presentation_id': 'A'},
                ],
              },
            ];
          } else if (path.endsWith('/lesson/checkin')) {
            data = {};
          } else if (path.endsWith('/student/review')) {
            data = {
              'timelineList': [
                {'type': 'slide', 'presentationId': 'A'},
                if (!onlyA) {'type': 'slide', 'presentationId': 'B'},
              ],
            };
          } else if (path.endsWith('/lesson-summary/student')) {
            data = {
              'presentations': [
                {'id': 'A'},
                {'id': 'other', 'lesson_id': 'wrong'},
              ],
            };
          } else if (path.endsWith('/lessonafter/lesson/presentation')) {
            data = [
              if (!onlyA) {'presentation_id': 'B'},
              {'id': 'A'},
            ];
          } else if (path.endsWith('/student/lesson-info')) {
            data = {
              'presentationIds': [if (!onlyA) 'B'],
            };
          } else if (path.endsWith('/presentation/fetch')) {
            final id = options.uri.queryParameters['presentation_id']!;
            requests.add(id);
            if (id == 'B' && rejectB) return {'code': 403};
            data = {
              ..._cachedPpt,
              'title': '同名课件',
              'slides': [
                for (int i = 0; i < (id == 'A' ? 1 : 2); i++)
                  {'index': i, 'cover': 'https://mock.invalid/$id/$i.png'},
              ],
            };
          } else if (path.contains('/lesson-summary/student/presentation') ||
              path.endsWith('/student/ppt') ||
              path.contains('/lessonafter/presentation/')) {
            return {'code': 404};
          }
          return {'code': 0, 'data': data};
        }),
      );
      await _mountCourseware(tester);
      await tester.tap(find.text('零缓存课程'));
      await _waitFor(tester, find.text('抓取课件'));
      await tester.tap(find.text('抓取课件'));
      if (onlyA) {
        await _waitFor(tester, find.text('检查更新'));
        expect(requests, ['A']);
        onlyA = false;
        await tester.tap(find.text('检查更新'));
        await tester.pump();
      }
      if (partial) {
        await _waitFor(tester, find.text('继续抓取'));
        expect(find.text('查看课件'), findsOneWidget);
        expect(requests, ['A', 'B']);
        rejectB = false;
        await tester.tap(find.text('继续抓取'));
      }
      await _waitFor(tester, find.text('展开课件'));
      expect(find.text('2 份课件 · 2 份完整'), findsOneWidget);
      expect(requests, ['A', 'B', if (partial) 'B']);
      expect(images.urls, hasLength(3));
      await tester.tap(find.text('展开课件'));
      await tester.pumpAndSettle();
      for (final id in ['A', 'B']) {
        await tester.tap(find.text('同名课件 · $id'));
        await _waitFor(tester, find.byType(CoursewareViewer));
        await flushClassroomTasks(tester);
        final viewer = tester.widget<CoursewareViewer>(
          find.byType(CoursewareViewer),
        );
        expect((viewer.lessonId, viewer.presentationId), ('lesson', id));
        await tester.tap(find.byIcon(Icons.picture_as_pdf_outlined));
        final count = id == 'A' ? 1 : 2;
        for (var i = 0; i < 55 && shared.length < count; i++) {
          await flushClassroomTasks(tester);
        }
        expect(shared, hasLength(count));
        final pdf = latin1.decode(File(shared.last).readAsBytesSync());
        expect(RegExp(r'/Type\s*/Page\b').allMatches(pdf), hasLength(count));
        await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('检查更新'));
      await tester.pump();
      await _waitFor(tester, find.text('检查更新'));
      expect(requests, ['A', 'B', if (partial) 'B']);
      await tester.ensureVisible(find.text('选择课件并合并 PDF'));
      await tester.tap(find.text('选择课件并合并 PDF'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出').last);
      for (var i = 0; i < 55 && shared.length < 3; i++) {
        await flushClassroomTasks(tester);
      }
      expect(shared, hasLength(3));
      final merged = latin1.decode(File(shared.last).readAsBytesSync());
      expect(RegExp(r'/Type\s*/Page\b').allMatches(merged), hasLength(3));
      await tester.pumpWidget(const SizedBox.shrink());
      await flushClassroomTasks(tester);
    });
  }

  test('切换账号后不继续读取另一账号的课堂', () async {
    AccountManager.setCurrentSessionTemp('one');
    final owners = <Object?>[];
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        owners.add(options.extra['userId']);
        AccountManager.setCurrentSessionTemp('two');
        return {'code': 0, 'data': {}};
      }),
    );
    await expectLater(
      RCCrawler.crawlLessonPresentations(
        lessonId: 'L',
        classroomId: 'C',
        courseId: 'course',
        courseName: '课',
      ),
      throwsStateError,
    );
    expect(owners, isNotEmpty);
    expect(owners, everyElement('one'));
  });

  testWidgets('课件入口按课堂展开并只导出当前课件，缺页拒绝导出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(480, 1300));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final old = SlideImageStore.debugSwapAdapter(
      _Images()..rejectMissing = true,
    );
    addTearDown(() => SlideImageStore.debugSwapAdapter(old));
    final shared = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/share'),
      (call) async {
        shared.add((call.arguments['paths'] as List).single as String);
        return 'success';
      },
    );
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter(
        (options) async => {
          'code': 0,
          'data': options.uri.path.contains('/logs/learn/')
              ? [
                  {
                    'id': 'act2',
                    'type': 14,
                    'title': '另一课堂',
                    'courseware_id': 'L2',
                    'presentations': ['A'],
                  },
                  {
                    'id': 'act1',
                    'type': 14,
                    'title': '第一课堂',
                    'courseware_id': 'L1',
                    'presentations': ['A', 'B'],
                  },
                ]
              : [],
        },
      ),
    );
    await tester.runAsync(() async {
      final image = img.encodePng(img.Image(width: 100, height: 75));
      for (final (lesson, id, count) in [
        ('L1', 'A', 1),
        ('L1', 'B', 2),
        ('L1', 'C', 3),
        ('L2', 'A', 4),
        ('old', 'other', 1),
      ]) {
        final url = 'https://example.invalid/$lesson/$id.png';
        await PptCache.save(
          lesson,
          id,
          {
            ..._cachedPpt,
            'title': '讲义$lesson$id',
            'slides': [
              for (var i = 0; i < count; i++)
                {
                  'index': i,
                  'cover': id == 'C' && i == 2
                      ? 'https://example.invalid/missing.png'
                      : url,
                },
            ],
          },
          courseId: 'test-course',
          courseName: '多课件课程',
        );
        await (await SlideImageStore.fileFor(lesson, url)).writeAsBytes(image);
      }
    });
    await _mountCourseware(tester);
    await tester.tap(find.text('多课件课程'));
    await _waitFor(tester, find.text('展开课件'));
    expect(find.text('3 份课件 · 2 份完整'), findsOneWidget);
    expect(find.text('其他本地已缓存课件 (1)'), findsOneWidget);
    expect(find.text('讲义oldother'), findsOneWidget);
    expect(find.text('讲义L1A'), findsNothing);
    await tester.tap(find.text('展开课件'));
    await tester.pumpAndSettle();
    for (final id in ['A', 'B', 'C']) {
      final title = '讲义L1$id';
      expect(find.text(title), findsOneWidget);
      await tester.ensureVisible(find.text(title));
      await tester.tap(find.text(title));
      await _waitFor(
        tester,
        find.descendant(
          of: find.byType(CoursewareViewer),
          matching: find.byType(Image),
        ),
      );
      await flushClassroomTasks(tester);
      final viewer = tester.widget<CoursewareViewer>(
        find.byType(CoursewareViewer),
      );
      expect((viewer.lessonId, viewer.presentationId), ('L1', id));
      if (id == 'C') {
        await _waitFor(tester, find.textContaining('暂未缓存到本地'));
      }
      await tester.tap(find.byIcon(Icons.picture_as_pdf_outlined));
      if (id == 'C') {
        final missing = find.textContaining('页无法获取');
        for (var i = 0; i < 60 && missing.evaluate().isEmpty; i++) {
          await flushClassroomTasks(tester);
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(missing, findsOneWidget);
        expect(shared, hasLength(2));
      } else {
        final pages = id == 'A' ? 1 : 2;
        for (var i = 0; i < 40 && shared.length < pages; i++) {
          await flushClassroomTasks(tester);
        }
        expect(shared, hasLength(pages));
        expect(shared.last, contains(title));
        final pdf = latin1.decode(File(shared.last).readAsBytesSync());
        expect(RegExp(r'/Type\s*/Page\b').allMatches(pdf), hasLength(pages));
      }
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.text('选择课件并合并 PDF'));
    await tester.tap(find.text('选择课件并合并 PDF'));
    await tester.pumpAndSettle();
    final excluded = find.ancestor(
      of: find.text('讲义L1C').last,
      matching: find.byType(ListTile),
    );
    await tester.tap(
      find.descendant(of: excluded, matching: find.byType(MiuixCheckbox)),
    );
    await tester.tap(find.text('导出').last);
    for (var i = 0; i < 55 && shared.length < 3; i++) {
      await flushClassroomTasks(tester);
    }
    expect(shared, hasLength(3));
    final merged = latin1.decode(File(shared.last).readAsBytesSync());
    expect(RegExp(r'/Type\s*/Page\b').allMatches(merged), hasLength(3));
    await tester.tap(find.text('收起课件'));
    await tester.pumpAndSettle();
    expect(find.text('讲义L1A'), findsNothing);
    await tester.tap(find.text('另一课堂'));
    await _waitFor(tester, find.byType(CoursewareViewer));
    final single = tester.widget<CoursewareViewer>(
      find.byType(CoursewareViewer),
    );
    expect((single.lessonId, single.presentationId), ('L2', 'A'));
    await flushClassroomTasks(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await flushClassroomTasks(tester);
  });

  for (final dark in [false, true]) {
    testWidgets(
      'courseware stage back, theme and real tab retention, dark=$dark',
      (tester) async {
        ThemeSetting.mode.value = dark ? ThemeMode.dark : ThemeMode.light;
        await _mountCourseware(tester);
        final courseState = tester.state(find.byType(CoursewarePage));
        final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
        expect(
          app.theme!.pageTransitionsTheme,
          same(app.darkTheme!.pageTransitionsTheme),
        );

        // Internal stages do not create routes or support a route-pop preview.
        await tester.tap(find.text('导航课程').last);
        await _waitFor(tester, find.text('已缓存课件 (1)'));
        expect(navigatorKey.currentState!.canPop(), isFalse);
        expect(await _backEvent(tester, 'startBackGesture'), isFalse);
        await _backEvent(tester, 'cancelBackGesture');
        await tester.pumpAndSettle();
        expect(find.text('已缓存课件 (1)'), findsOneWidget);
        expect(await _backEvent(tester, 'startBackGesture'), isFalse);
        await _backEvent(tester, 'commitBackGesture');
        await tester.pumpAndSettle();
        expect(find.text('已缓存课件 (1)'), findsNothing);
        expect(find.text('导航课程'), findsOneWidget);

        await _openPpt(tester);
        final viewerState = tester.state(find.byType(CoursewareViewer));
        await tester.tap(find.text('第 1 页没有图片'));
        await tester.pumpAndSettle();
        final viewerPages = find.descendant(
          of: find.byType(CoursewareViewer),
          matching: find.byType(PageView),
        );
        expect(viewerPages, findsOneWidget);
        await tester.drag(viewerPages, const Offset(-600, 0));
        await tester.pumpAndSettle();
        expect(find.text('2 / 3'), findsOneWidget);

        ThemeSetting.mode.value = dark ? ThemeMode.light : ThemeMode.dark;
        await tester.pumpAndSettle();
        expect(tester.state(find.byType(CoursewareViewer)), same(viewerState));
        await tester.tap(find.text('设置').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('课件').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.state(find.byType(CoursewarePage)), same(courseState));
        expect(tester.state(find.byType(CoursewareViewer)), same(viewerState));
        expect(find.text('2 / 3'), findsOneWidget);

        // One return exits single-page mode; the next returns to the PPT list.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(viewerPages, findsNothing);
        expect(tester.state(find.byType(CoursewareViewer)), same(viewerState));
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byType(CoursewareViewer), findsNothing);
        expect(find.text('已缓存课件 (1)'), findsOneWidget);
        await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
        await tester.pumpAndSettle();
        expect(find.text('已缓存课件 (1)'), findsNothing);
        expect(tester.state(find.byType(CoursewarePage)), same(courseState));
        expect(navigatorKey.currentState!.canPop(), isFalse);
        final saved = await tester.runAsync(() async {
          final dir = await CourseCache.pptDir('navigation-lesson');
          return CourseCache.readJson(File('${dir.path}/navigation-ppt.json'));
        });
        expect(saved!['data'], _cachedPpt);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await flushClassroomTasks(tester);
      },
    );
  }

  testWidgets(
    'fullscreen route predictive cancel/commit preserves the internal viewer',
    (tester) async {
      ThemeSetting.mode.value = ThemeMode.dark;
      await _mountCourseware(tester);
      await _openPpt(tester);
      final viewerState = tester.state<CoursewareViewerState>(
        find.byType(CoursewareViewer),
      );
      viewerState.openFullscreen();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final fullscreenScaffold = find.descendant(
        of: find.byType(CoursewareFullscreenViewer),
        matching: find.byType(Scaffold),
      );
      expect(tester.getRect(fullscreenScaffold).left, greaterThan(0));
      await tester.pumpAndSettle();
      final fullscreenState = tester.state(
        find.byType(CoursewareFullscreenViewer),
      );
      expect(await _backEvent(tester, 'startBackGesture'), isTrue);
      await _backEvent(tester, 'updateBackGestureProgress', progress: 0.5);
      await tester.pump();
      await _backEvent(tester, 'cancelBackGesture');
      await tester.pumpAndSettle();
      expect(
        tester.state(find.byType(CoursewareFullscreenViewer)),
        same(fullscreenState),
      );
      expect(await _backEvent(tester, 'startBackGesture'), isTrue);
      await _backEvent(tester, 'updateBackGestureProgress', progress: 0.5);
      await tester.pump();
      await _backEvent(tester, 'commitBackGesture');
      await tester.pumpAndSettle();
      expect(find.byType(CoursewareFullscreenViewer), findsNothing);
      expect(tester.state(find.byType(CoursewareViewer)), same(viewerState));
      expect(navigatorKey.currentState!.canPop(), isFalse);
      expect(navigatorKey.currentState!.userGestureInProgress, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await flushClassroomTasks(tester);
    },
  );
}
