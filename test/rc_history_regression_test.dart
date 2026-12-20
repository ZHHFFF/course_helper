import 'dart:io';
import 'dart:typed_data';

import 'package:course_helper/api/api_service.dart';
import 'package:course_helper/api/rc_crawler.dart';
import 'package:course_helper/api/rc_history_api.dart';
import 'package:course_helper/cache/cached_image.dart';
import 'package:course_helper/cache/course_cache.dart';
import 'package:course_helper/cache/ppt_cache.dart';
import 'package:course_helper/models/rc_activity.dart';
import 'package:course_helper/platform.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'support/classroom_test_env.dart';
import 'support/json_http_adapter.dart';

class _Images implements HttpClientAdapter {
  final requests = <String>[];
  final png = img.encodePng(img.Image(width: 3, height: 2));
  var available = true;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    requests.add(options.uri.toString());
    if (!available || options.uri.queryParameters['token'] == 'old') {
      return ResponseBody.fromString('', 403);
    }
    return ResponseBody.fromBytes(png, 200);
  }

  @override
  void close({bool force = false}) {}
}

const _activity = RCActivity(
  id: 'log',
  type: 14,
  title: '课堂',
  coursewareId: 'lesson',
  classroomId: 'class',
  createdAt: 0,
);

Map<String, dynamic> _deck(String id, String token) => {
  'presentationId': id,
  'title': '同名',
  'slides': [
    {'index': 1, 'cover': 'https://images.invalid/$id/one.png?token=$token'},
    {'index': 2, 'cover': 'https://images.invalid/$id/two.png?token=$token'},
  ],
};

void main() {
  late ClassroomTestEnv env;
  late _Images images;

  setUp(() async {
    env = await ClassroomTestEnv.create();
    await PlatformManager().setPlatform(PlatformType.rainClassroom);
    images = _Images();
    final adapter = SlideImageStore.debugSwapAdapter(images);
    addTearDown(() => SlideImageStore.debugSwapAdapter(adapter));
  });
  tearDown(() async => env.dispose());

  Future<LessonDownload> open({String? only}) =>
      RCCrawler.crawlLessonPresentations(
        lessonId: 'lesson',
        courseId: 'course',
        courseName: '课程',
        activity: _activity,
        onlyPresentation: only,
      );

  test('读取课程目录的嵌套名称，翻页找全从未访问的课堂', () async {
    final listing = <String>[];
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        switch (options.uri.path) {
          case '/v/course_meta/learning_list/':
          case '/v2/api/web/classroom_archive':
            return {'code': 0, 'data': []};
          case '/v2/api/web/courses/list':
            return {
              'data': {
                'list': [
                  {
                    'classroom_id': 'class',
                    'name': '班级',
                    'course': {'id': 'course', 'name': '课程'},
                  },
                ],
              },
            };
          case '/v2/api/web/logs/learn/class':
            expect(options.headers['classroom-id'], 'class');
            expect(
              options.headers['referer'],
              endsWith('/v2/web/studentLog/class'),
            );
            final page = options.uri.queryParameters['page']!;
            listing.add(page);
            return {
              'data': {
                'has_more': page == '0',
                'activities': [
                  {
                    'id': 'act$page',
                    'type': '14',
                    'courseware_id': 'lesson$page',
                    'create_time': '2026-10-0${page == '0' ? 2 : 1}T10:00:00Z',
                  },
                ],
              },
            };
        }
        return {'code': 404};
      }),
    );

    final courses = await RCCrawler.getWebCourses();
    final course = RCCrawler.mergeCourses(webCourses: courses).single;
    expect(
      (course.courseId, course.classId, course.name),
      ('course', 'class', '课程'),
    );
    final activities = await RCCrawler.getCourseActivities(course.classId);
    expect(activities!.map((item) => item.coursewareId), [
      'lesson0',
      'lesson1',
    ]);
    expect(listing, ['0', '1']);
  });

  test('三份同名课件按时间线保存，首份失败不影响其余，单独重试', () async {
    var failFirst = true;
    final requested = <String>[];
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        expect(options.method, 'GET');
        expect(options.headers['classroom-id'], 'class');
        switch (options.uri.path) {
          case '/api/v3/classroom-report/student/review':
            return {
              'data': {
                'timelineList': {
                  'list': [
                    {'type': 'slide', 'presentationId': 'B'},
                    {'type': 'slide', 'pres': 'A'},
                    {'type': 'slide', 'pres': 'B'},
                  ],
                },
              },
            };
          case '/api/v3/classroom-report/student/lesson-info':
            return {
              'code': 0,
              'data': {
                'presentationIds': ['A', 'C', 'B'],
              },
            };
          case '/api/v3/lesson-summary/student':
            expect(
              options.headers['referer'],
              endsWith('/student-v3/class/lesson/log'),
            );
            return {
              'data': {
                'presentations': [
                  {'id': 'A', 'title': '同名'},
                  {'id': 'B', 'title': '同名'},
                  {'id': 'C', 'title': '同名'},
                  {'id': 'unrelated', 'lesson_id': 'elsewhere'},
                ],
              },
            };
          case '/api/v3/lesson-summary/student/presentation':
            final id = options.uri.queryParameters['presentation_id']!;
            requested.add(id);
            if (id == 'B' && failFirst) return {'code': 403};
            if (id != 'A') return {'code': 0, 'data': _deck(id, 'fresh')};
            return {'code': 404};
          case '/api/v3/classroom-report/student/ppt':
            final id = options.uri.queryParameters['presentationId']!;
            if (id != 'A') return {'code': 404};
            return {
              'data': {
                'slideList': [
                  {'index': 2, 'cover': 'https://images.invalid/A/two.png'},
                  {'index': 1, 'cover': 'https://images.invalid/A/one.png'},
                  {
                    'index': 3,
                    'cover': 'https://images.invalid/A/hidden.png',
                    'visible': false,
                  },
                ],
              },
            };
        }
        return {'code': 404};
      }),
    );

    final result = await open();
    expect(result.presentations.keys, ['B', 'A', 'C']);
    expect(result.complete, {'A', 'C'});
    expect(result.issues, {'B': HistoryIssue.forbidden});
    expect(
      (await PptCache.load('lesson', 'A'))!.slides.map((slide) => slide.index),
      [1, 2],
    );
    expect(images.requests, hasLength(4));

    failFirst = false;
    expect((await open(only: 'B')).complete, {'B'});
    expect(requested, ['B', 'A', 'C', 'B']);
    expect(images.requests, hasLength(6));
    PptCache.clearMemory();
    expect(
      (await CourseCache.listPresentations(
        'lesson',
      )).map((ppt) => ppt.presentationId),
      ['B', 'A', 'C'],
    );
    expect(
      (await CourseCache.listPresentations('lesson')).map((ppt) => ppt.title),
      ['同名', '同名', '同名'],
    );
  });

  test('旧缓存保留，缺页链接过期时改用在线详情且不重下已缓存页', () async {
    final raw = _deck('A', 'old');
    await PptCache.save('lesson', 'A', raw);
    final existing = await SlideImageStore.fileFor(
      'lesson',
      'https://images.invalid/A/one.png?token=old',
    );
    await existing.writeAsBytes(images.png);
    PptCache.clearMemory();
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        expect(options.uri.path, '/api/v3/lesson-summary/student/presentation');
        return {'data': _deck('A', 'fresh')};
      }),
    );
    expect((await open(only: 'A')).complete, {'A'});
    expect(images.requests, [
      'https://images.invalid/A/two.png?token=old',
      'https://images.invalid/A/two.png?token=fresh',
    ]);

    PptCache.clearMemory();
    images.available = false;
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((_) async {
        fail('完整的历史课件应离线打开');
      }),
    );
    expect((await open(only: 'A')).complete, {'A'});
    expect(images.requests, hasLength(2));
  });

  test('仅返回部分页时可保留已访问的页面，但重启后仍判定未完整', () async {
    var full = false;
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        switch (options.uri.path) {
          case '/api/v3/classroom-report/student/detail':
            return {
              'data': {
                'presentation': [
                  {'id': 'A', 'title': '同名', 'totalCount': 2},
                ],
              },
            };
          case '/api/v3/lesson-summary/student/presentation':
            final raw = _deck('A', 'fresh');
            if (!full) (raw['slides'] as List).removeLast();
            return {'data': raw};
        }
        return {'code': 404};
      }),
    );
    final partial = await open();
    expect(partial.pageCounts, {'A': 2});
    expect(partial.failed, {'A'});
    PptCache.clearMemory();
    expect((await PptCache.load('lesson', 'A'))!.hasEverySlide, isFalse);
    full = true;
    expect((await open(only: 'A')).complete, {'A'});
    expect(images.requests, hasLength(2));
    expect((await PptCache.load('lesson', 'A'))!.hasEverySlide, isTrue);
  });

  for (final (label, issue, payload) in [
    ('登录过期', HistoryIssue.login, {'errcode': 1001}),
    ('权限限制', HistoryIssue.forbidden, {'code': 403}),
    ('资源不存在', HistoryIssue.missing, {'code': 404}),
    ('解析失败', HistoryIssue.invalid, {'data': 'bad response'}),
  ]) {
    test('历史活动请求区分$label', () async {
      ApiService.debugSetHttpClientAdapter(
        JsonHttpAdapter((_) async => payload),
      );
      await expectLater(
        RCCrawler.getCourseActivities('class'),
        throwsA(isA<HistoryException>().having((e) => e.issue, 'issue', issue)),
      );
    });
  }

  test('历史活动请求区分断网', () async {
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
          error: const SocketException('offline'),
        );
      }),
    );
    await expectLater(
      RCCrawler.getCourseActivities('class'),
      throwsA(
        isA<HistoryException>().having(
          (e) => e.issue,
          'issue',
          HistoryIssue.offline,
        ),
      ),
    );
  });
}
