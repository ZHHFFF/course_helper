import 'dart:async';

import '../cache/cached_image.dart';
import '../cache/ppt_cache.dart';
import '../cache/course_cache.dart';
import '../models/course.dart';
import '../models/presentation.dart';
import '../models/rc_activity.dart';
import '../models/user.dart';
import '../platform.dart';
import '../session/account.dart';
import '../utils/app_logger.dart';
import 'rc_history_api.dart';

/// 以课件 ID 统计下载结果，缺图或无元数据都需要重试。
class LessonDownload {
  const LessonDownload(
    this.complete,
    this.failed, {
    this.presentations = const {},
    this.issues = const {},
    this.pageCounts = const {},
    this.discoveryIssue,
  });

  final Set<String> complete;
  final Set<String> failed;
  final Map<String, String> presentations;
  final Map<String, HistoryIssue> issues;
  final Map<String, int> pageCounts;
  final HistoryIssue? discoveryIssue;
}

/// 雨课堂爬虫模块
///
/// 核心参考：
/// - Ajax's Blog: 雨课堂全量活动 `/v2/api/web/logs/learn/{classroom_id}`
/// - 结课归档接口 `/v2/api/web/classroom_archive` 与 Web 课程 `/v2/api/web/courses/list?identity=2`
/// - 课堂回放与全量课件 PPT 元数据拉取
class RCCrawler {
  static const String _tag = 'RCCrawler';

  /// 纯函数：从响应数据中提取课程列表
  static List<Map<String, dynamic>> extractCoursesList(dynamic responseData) {
    if (responseData == null) return const [];
    dynamic listData;
    if (responseData is Map) {
      final data = responseData['data'];
      if (data is Map) {
        listData = data['list'] ?? data['courses'] ?? data['classroom_list'];
      } else if (data is List) {
        listData = data;
      } else {
        listData = responseData['list'] ?? responseData['courses'];
      }
    } else if (responseData is List) {
      listData = responseData;
    }

    if (listData is! List) return const [];

    final result = <Map<String, dynamic>>[];
    for (final item in listData) {
      if (item is Map) {
        result.add(Map<String, dynamic>.from(item));
      }
    }
    return result;
  }

  /// 纯函数：合并三路来源的雨课堂课程（去重并保留结课标记）
  ///
  /// 来源 1：移动端学习列表 [learningList]（`/v/course_meta/learning_list/`）
  /// 来源 2：Web 端在修课程 [webCourses]（`/v2/api/web/courses/list?identity=2`）
  /// 来源 3：已归档历史课程 [archivedCourses]（`/v2/api/web/classroom_archive`）
  static List<Course> mergeCourses({
    List<dynamic>? learningList,
    List<Map<String, dynamic>>? webCourses,
    List<Map<String, dynamic>>? archivedCourses,
    Map<String, String>? onLessonMap, // courseId -> lessonId
  }) {
    final Map<String, Course> courseMap = {};

    Course? findExisting(String classId, String courseId) {
      if (classId.isNotEmpty && courseMap.containsKey(classId)) {
        return courseMap[classId];
      }
      for (final c in courseMap.values) {
        if (classId.isNotEmpty && c.classId == classId) return c;
        if (courseId.isNotEmpty &&
            c.courseId == courseId &&
            (classId.isEmpty || c.classId.isEmpty)) {
          return c;
        }
      }
      return null;
    }

    // 1. 先录入移动端学习列表（信息最完整）
    if (learningList != null) {
      for (final item in learningList) {
        if (item is! Map) continue;
        try {
          final c = Course.fromRCJson(Map<String, dynamic>.from(item));
          final key = c.classId.isNotEmpty ? c.classId : c.courseId;
          if (key.isNotEmpty) {
            courseMap[key] = c;
          }
        } catch (_) {}
      }
    }

    // 2. 补入 Web 端在修课程
    if (webCourses != null) {
      for (final item in webCourses) {
        try {
          final classId =
              (item['classroom_id'] ??
                      item['classroomId'] ??
                      item['class_id'] ??
                      item['id'] ??
                      '')
                  .toString();
          final course = item['course'] is Map
              ? item['course'] as Map
              : const {};
          final courseId =
              (item['course_id'] ?? item['courseId'] ?? course['id'] ?? '')
                  .toString();
          final key = classId.isNotEmpty ? classId : courseId;
          if (key.isEmpty) continue;

          final existing = findExisting(classId, courseId);
          if (existing == null) {
            final teacherName = item['teacher'] is Map
                ? (item['teacher']['name'] ?? '未知教师').toString()
                : (item['teacher_name'] ?? item['teacher'] ?? '未知教师')
                      .toString();
            final teacherAvatar = item['teacher'] is Map
                ? (item['teacher']['avatar'] ?? '').toString()
                : (item['teacher_avatar'] ?? '').toString();

            courseMap[key] = Course(
              courseId: courseId,
              classId: classId,
              image: teacherAvatar,
              name:
                  (item['course_name'] ??
                          course['name'] ??
                          item['name'] ??
                          '未知课程')
                      .toString(),
              teacher: teacherName,
              note: (item['classroom_name'] ?? '').toString(),
              state: true,
            );
          } else if (existing.classId.isEmpty && classId.isNotEmpty) {
            courseMap.remove(existing.courseId);
            courseMap[key] = Course(
              courseId: existing.courseId,
              classId: classId,
              image: existing.image,
              name: existing.name,
              teacher: existing.teacher,
              note: existing.note,
              state: existing.state,
              lessonId: existing.lessonId,
            );
          }
        } catch (_) {}
      }
    }

    // 3. 补入已归档/已结课历史课程
    if (archivedCourses != null) {
      for (final item in archivedCourses) {
        try {
          final classId =
              (item['classroom_id'] ??
                      item['classroomId'] ??
                      item['class_id'] ??
                      item['id'] ??
                      '')
                  .toString();
          final course = item['course'] is Map
              ? item['course'] as Map
              : const {};
          final courseId =
              (item['course_id'] ?? item['courseId'] ?? course['id'] ?? '')
                  .toString();
          final key = classId.isNotEmpty ? classId : courseId;
          if (key.isEmpty) continue;

          final rawName =
              (item['course_name'] ?? course['name'] ?? item['name'] ?? '未知课程')
                  .toString();
          final teacherName = item['teacher'] is Map
              ? (item['teacher']['name'] ?? '未知教师').toString()
              : (item['teacher_name'] ?? item['teacher'] ?? '未知教师').toString();
          final teacherAvatar = item['teacher'] is Map
              ? (item['teacher']['avatar'] ?? '').toString()
              : (item['teacher_avatar'] ?? '').toString();

          final note = item['classroom_name']?.toString() ?? '';
          final displayNote = note.isNotEmpty ? '$note [已结课]' : '已结课';

          final existing = findExisting(classId, courseId);
          if (existing == null) {
            courseMap[key] = Course(
              courseId: courseId,
              classId: classId,
              image: teacherAvatar,
              name: rawName,
              teacher: teacherName,
              note: displayNote,
              state: false, // 标记为已结课
            );
          } else {
            // 找到对应的已有课程条目，原地更新为已结课（同时补齐缺失的 classId/courseId）
            final existingKey =
                existing.classId.isNotEmpty &&
                    courseMap.containsKey(existing.classId)
                ? existing.classId
                : (existing.courseId.isNotEmpty &&
                          courseMap.containsKey(existing.courseId)
                      ? existing.courseId
                      : key);
            if (existing.classId.isEmpty &&
                classId.isNotEmpty &&
                existingKey != key) {
              courseMap.remove(existingKey);
            }
            courseMap[existing.classId.isEmpty && classId.isNotEmpty
                ? key
                : existingKey] = Course(
              courseId: existing.courseId.isNotEmpty
                  ? existing.courseId
                  : courseId,
              classId: existing.classId.isNotEmpty ? existing.classId : classId,
              image: existing.image.isNotEmpty ? existing.image : teacherAvatar,
              name: existing.name.isNotEmpty ? existing.name : rawName,
              teacher: existing.teacher.isNotEmpty
                  ? existing.teacher
                  : teacherName,
              note: displayNote,
              state: false,
              lessonId: existing.lessonId,
            );
          }
        } catch (_) {}
      }
    }

    // 4. 挂接正在上课的 lessonId（若有）
    if (onLessonMap != null && onLessonMap.isNotEmpty) {
      for (final entry in onLessonMap.entries) {
        for (final key in courseMap.keys) {
          final c = courseMap[key]!;
          if (c.courseId == entry.key || c.classId == entry.key) {
            courseMap[key] = Course(
              courseId: c.courseId,
              classId: c.classId,
              image: c.image,
              name: c.name,
              teacher: c.teacher,
              note: c.note,
              state: c.state,
              lessonId: entry.value,
              settings: c.settings,
            );
          }
        }
      }
    }

    final list = courseMap.values.toList();
    // 排序：进行中正在上课排最前，进行中排中，已结课排后
    list.sort((a, b) {
      final aLive = a.lessonId != null && a.lessonId!.isNotEmpty;
      final bLive = b.lessonId != null && b.lessonId!.isNotEmpty;
      if (aLive && !bLive) return -1;
      if (!aLive && bLive) return 1;
      if (a.state && !b.state) return -1;
      if (!a.state && b.state) return 1;
      return a.name.compareTo(b.name);
    });

    return list;
  }

  /// 获取 Web 端未归档课程列表
  static Future<List<Map<String, dynamic>>?> getWebCourses({
    String? userId,
  }) async {
    return _readWebCourses(
      '/v2/api/web/courses/list',
      userId,
      params: {'identity': '2'},
    );
  }

  /// 获取 Web 端已归档/已结课历史课程列表
  static Future<List<Map<String, dynamic>>?> getArchivedCourses({
    String? userId,
  }) async {
    return _readWebCourses('/v2/api/web/classroom_archive', userId);
  }

  static Future<List<Map<String, dynamic>>?> _readWebCourses(
    String path,
    String? userId, {
    Map<String, String>? params,
  }) async {
    try {
      final api = RCHistoryApi('', userId ?? AccountManager.currentSessionId);
      final data = await api.read(
        path,
        params: params,
        refererPath: '/v2/web/index',
      );
      return extractCoursesList({'data': data});
    } on HistoryException catch (e) {
      AppLogger.d(_tag, '历史课程目录：${e.issue.name}');
      return null;
    }
  }

  /// 拉取指定班级/课程的教学活动与课件日志
  static Future<List<RCActivity>?> getCourseActivities(
    String classroomId, {
    String? userId,
  }) async {
    if (classroomId.trim().isEmpty) return null;
    final api = RCHistoryApi(
      classroomId,
      userId ?? AccountManager.currentSessionId,
    );
    final activities = <(String, int, String), RCActivity>{};
    for (var page = 0; ; page++) {
      final data = await api.read(
        '/v2/api/web/logs/learn/${Uri.encodeComponent(classroomId)}',
        refererPath: '/v2/web/studentLog/${Uri.encodeComponent(classroomId)}',
        params: {
          'actype': '-1',
          'page': '$page',
          'offset': '100',
          'sort': '-1',
        },
      );
      final rows = data is Map ? data['activities'] ?? data['list'] : data;
      if (rows is! List ||
          (rows.isNotEmpty && rows.every((row) => row is! Map))) {
        throw const HistoryException(HistoryIssue.invalid);
      }
      final previousCount = activities.length;
      final parsed = RCActivity.parseActivitiesJson(
        rows,
        classroomId: classroomId,
      );
      for (final activity in parsed) {
        activities[(activity.id, activity.type, activity.coursewareId)] =
            activity;
      }
      final more = data is Map ? data['has_more'] ?? data['hasMore'] : null;
      if (more != true && more != 1 && more != '1') break;
      if (activities.length == previousCount) {
        throw const HistoryException(HistoryIssue.invalid);
      }
    }
    return activities.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  /// Discover the lesson's presentations and prepare their independent caches.
  /// A viewer repairing one presentation passes its exact ID as [onlyPresentation].
  static Future<LessonDownload> crawlLessonPresentations({
    required String lessonId,
    required String courseId,
    required String courseName,
    String? classroomId,
    String? presentationId,
    List<String>? presentationIds,
    RCActivity? activity,
    User? user,
    String? onlyPresentation,
    bool refresh = false,
  }) async {
    final session = AccountManager.currentSessionId;
    final server = PlatformManager().currentServer;
    final platform = PlatformManager().currentPlatform;
    final classId =
        (classroomId?.isNotEmpty == true
                ? classroomId!
                : activity?.classroomId ?? '')
            .trim();
    final api = RCHistoryApi(classId, user?.uid ?? session);
    final l = Uri.encodeComponent(lessonId);
    final c = Uri.encodeComponent(classId);
    final a = Uri.encodeComponent(activity?.id ?? lessonId);
    final overview = '/m/v2/lesson/student/$l/overview';
    final student = classId.isEmpty ? overview : '/v2/web/student-v3/$c/$l/$a';
    final summaryParams = {'lesson_id': lessonId};
    final reportParams = {
      ...summaryParams,
      'front_time': '${DateTime.now().millisecondsSinceEpoch}',
    };
    final titles = <String, String>{};
    final pageCounts = <String, int>{};
    final complete = <String>{};
    final issues = <String, HistoryIssue>{};
    HistoryIssue? discoveryIssue;
    var catalogRead = false;
    var discoveryFailed = false;

    void checkSession() {
      if (session != AccountManager.currentSessionId ||
          platform != PlatformManager().currentPlatform ||
          server != PlatformManager().currentServer) {
        throw const HistoryException(HistoryIssue.login);
      }
    }

    Future<Object?> read(
      String path,
      Map<String, String> params,
      String referer,
    ) async {
      checkSession();
      final result = await api.read(path, params: params, refererPath: referer);
      checkSession();
      return result;
    }

    // Explicitly scoped to presentation lists. Generic activity, timeline and
    // slide IDs are never interpreted as presentation IDs.
    void collect(Object? items, {bool entry = false}) {
      if (items is List) {
        for (final item in items) {
          collect(item, entry: true);
        }
      } else if (items is Map) {
        final returnedLesson = items['lesson_id'] ?? items['lessonId'];
        if (returnedLesson != null && '$returnedLesson' != lessonId) return;
        for (final key in const [
          'presentations',
          'presentationIds',
          'presentation_ids',
          'presentation_list',
          'presentationList',
          'presentation',
          'list',
        ]) {
          collect(items[key], entry: key == 'presentation');
        }
        final id =
            items['presentation_id'] ??
            items['presentationId'] ??
            (entry ? items['id'] : null);
        final title = (items['title'] ?? items['name'] ?? '').toString();
        if (id is String || id is int) {
          collect(id);
          final key = id.toString().trim();
          if (title.isNotEmpty && titles[key]?.isEmpty == true) {
            titles[key] = title;
          }
          final count = int.tryParse(
            '${items['totalCount'] ?? items['slideCount']}',
          );
          if (count != null && count > 0)
            pageCounts.putIfAbsent(key, () => count);
        }
      } else if (items is String || items is int) {
        final id = items.toString().trim();
        if (!const {'', '0', 'null', 'undefined'}.contains(id)) {
          titles.putIfAbsent(id, () => '');
        }
      }
    }

    // Prefer explicit authentication and transport failures to ambiguous
    // legacy-endpoint 404s when every alternative failed.
    HistoryIssue prioritize(HistoryIssue? previous, HistoryIssue next) {
      const priority = [
        HistoryIssue.missing,
        HistoryIssue.server,
        HistoryIssue.invalid,
        HistoryIssue.offline,
        HistoryIssue.images,
        HistoryIssue.forbidden,
        HistoryIssue.login,
      ];
      return previous == null ||
              priority.indexOf(next) > priority.indexOf(previous)
          ? next
          : previous;
    }

    Future<Object?> probe(
      Future<Object?> Function() fetch,
      String source,
    ) async {
      try {
        final data = await fetch();
        if (data is! Map && data is! List) {
          throw const HistoryException(HistoryIssue.invalid);
        }
        catalogRead = true;
        return data;
      } on HistoryException catch (e) {
        if (e.issue != HistoryIssue.missing) discoveryFailed = true;
        discoveryIssue = prioritize(discoveryIssue, e.issue);
        AppLogger.d(_tag, '历史课件目录 $source: ${e.issue.name}');
        return null;
      }
    }

    final knownId =
        onlyPresentation ??
        (activity == null && (presentationIds?.isEmpty ?? true)
            ? presentationId
            : null);
    if (knownId != null) {
      collect(knownId);
    } else if (activity?.isCourseware == true) {
      collect([
        ...activity!.presentationIds,
        presentationId,
        ...?presentationIds,
      ]);
      if (titles.isEmpty) collect(lessonId);
    } else {
      final results = await Future.wait([
        probe(
          () => read(
            '/api/v3/classroom-report/student/review',
            reportParams,
            overview,
          ),
          'review',
        ),
        probe(
          () => read('/api/v3/lesson-summary/student', summaryParams, student),
          'summary',
        ),
        probe(
          () => read('/api/v3/classroom-report/student/lesson-info', {
            ...summaryParams,
            'lessonId': lessonId,
          }, overview),
          'report',
        ),
        probe(
          () => read(
            '/api/v3/classroom-report/student/detail',
            reportParams,
            overview,
          ),
          'detail',
        ),
        if (classId.isNotEmpty)
          probe(
            () => read('/v2/api/web/lessonafter/$l/presentation', {
              'classroom_id': classId,
            }, student),
            'lessonafter',
          ),
      ]);
      final review = results[0];
      if (review is Map) {
        final rawTimeline = review['timelineList'];
        final timeline = rawTimeline is Map ? rawTimeline['list'] : rawTimeline;
        if (timeline is List) {
          for (final item in timeline.whereType<Map>()) {
            if (item['type'] == 'slide') {
              collect(item['presentationId'] ?? item['pres']);
            }
          }
        }
      }
      for (final data in results.skip(1)) {
        collect(data);
      }
      collect(activity?.presentationIds);
      collect(presentationId);
      collect(presentationIds);
      checkSession();
      final oldOrder = await CourseCache.readPresentationOrder(lessonId);
      if (titles.isNotEmpty && catalogRead) {
        try {
          await CourseCache.writePresentationOrder(lessonId, [
            ...titles.keys,
            for (final id in oldOrder)
              if (!titles.containsKey(id)) id,
          ]);
        } catch (e) {
          AppLogger.w(_tag, '保存课件顺序失败：${e.runtimeType}');
        }
      }
    }

    if (titles.isEmpty) {
      return LessonDownload(
        complete,
        {},
        discoveryIssue: !catalogRead || discoveryFailed
            ? discoveryIssue
            : HistoryIssue.missing,
      );
    }

    for (final id in titles.keys) {
      checkSession();
      final cached = await PptCache.load(lessonId, id);
      if (cached != null &&
          cached.slides.isNotEmpty &&
          cached.slides.length >= (pageCounts[id] ?? 0)) {
        if (await SlideImageStore.hasAllSlides(lessonId, cached.slides)) {
          complete.add(id);
          if (!refresh) continue;
        } else if (!refresh &&
            await SlideImageStore.ensureAllSlides(lessonId, cached.slides)) {
          complete.add(id);
          continue;
        }
      }

      final p = Uri.encodeComponent(id);
      final sources = [
        () => read('/api/v3/lesson-summary/student/presentation', {
          ...summaryParams,
          'presentation_id': id,
        }, student),
        () => read('/api/v3/classroom-report/student/ppt', {
          ...reportParams,
          'presentationId': id,
        }, overview),
        if (classId.isNotEmpty)
          () => read('/v2/api/web/lessonafter/presentation/$p', {
            'classroom_id': classId,
          }, student),
        () => read('/api/v3/lesson/presentation/fetch', {
          'presentation_id': id,
        }, student),
        if (activity?.isCourseware == true &&
            classId.isNotEmpty &&
            titles.length == 1)
          () async {
            final data = await read('/v2/api/web/cards/detlist/$l', {
              'classroom_id': classId,
            }, student);
            return _cardPresentation(data, activity!.title);
          },
      ];
      HistoryIssue? issue;
      var hasMetadata = cached?.slides.isNotEmpty == true;
      for (final fetch in sources) {
        try {
          final result = await fetch();
          if (result is! Map)
            throw const HistoryException(HistoryIssue.invalid);
          final returnedLesson = result['lesson_id'] ?? result['lessonId'];
          final returnedId =
              result['presentation_id'] ?? result['presentationId'];
          if ((returnedLesson != null && '$returnedLesson' != lessonId) ||
              (returnedId != null && '$returnedId' != id)) {
            throw const HistoryException(HistoryIssue.invalid);
          }
          final data = Map<String, dynamic>.from(result);
          final rawSlides = Presentation.rawSlidesOf(data);
          if (rawSlides == null || rawSlides.isEmpty) {
            throw const HistoryException(HistoryIssue.invalid);
          }
          final reportSlides = data.containsKey('slideList');
          if (reportSlides) {
            final visible = rawSlides
                .whereType<Map>()
                .where((slide) => slide['visible'] != false)
                .indexed
                .toList();
            visible.sort((a, b) {
              final x = int.tryParse('${a.$2['index']}');
              final y = int.tryParse('${b.$2['index']}');
              return x != null && y != null && x != y
                  ? x.compareTo(y)
                  : (x == null) != (y == null)
                  ? (x == null ? 1 : -1)
                  : a.$1.compareTo(b.$1);
            });
            data['slides'] = [for (final item in visible) item.$2];
          }
          if (titles[id]?.isNotEmpty == true) {
            data.putIfAbsent('title', () => titles[id]);
          }
          final parsed = Presentation.fromJson(data);
          if (parsed.slides.isEmpty ||
              parsed.slides.length != Presentation.rawSlidesOf(data)?.length ||
              (cached != null && parsed.slides.length < cached.slides.length)) {
            throw const HistoryException(HistoryIssue.invalid);
          }
          checkSession();
          final ready =
              await SlideImageStore.ensureAllSlides(lessonId, parsed.slides) &&
              parsed.slides.length >= (pageCounts[id] ?? 0);
          checkSession();
          if (ready || !hasMetadata) {
            await PptCache.save(
              lessonId,
              id,
              data,
              courseId: courseId,
              courseName: courseName,
              verifyDisk: true,
            );
            hasMetadata = true;
          }
          if (ready) {
            complete.add(id);
            break;
          }
          issue = prioritize(issue, HistoryIssue.images);
        } on HistoryException catch (e) {
          issue = prioritize(issue, e.issue);
        } catch (_) {
          issue = prioritize(issue, HistoryIssue.invalid);
        }
      }
      if (!complete.contains(id)) issues[id] = issue ?? HistoryIssue.missing;
    }
    checkSession();
    AppLogger.d(
      _tag,
      '历史课件：发现 ${titles.length}，完整 ${complete.length}，'
      '失败类型 ${issues.values.map((issue) => issue.name).toSet()}',
    );
    return LessonDownload(
      complete,
      issues.keys.toSet(),
      presentations: titles,
      issues: issues,
      pageCounts: pageCounts,
      discoveryIssue: catalogRead ? null : discoveryIssue,
    );
  }

  static Map<String, dynamic> _cardPresentation(Object? data, String title) {
    if (data is! Map) throw const HistoryException(HistoryIssue.invalid);
    final slides =
        data['Slides'] ??
        data['slides'] ??
        data['Cards'] ??
        data['cards'] ??
        data['det_list'];
    if (slides is! List) throw const HistoryException(HistoryIssue.invalid);
    return {
      'title': data['Title'] ?? data['title'] ?? title,
      'slides': [
        for (final (index, item) in slides.whereType<Map>().indexed)
          {
            'id': (item['id'] ?? item['Index'] ?? index + 1).toString(),
            'index': index + 1,
            'cover':
                item['Cover'] ??
                item['cover'] ??
                item['url'] ??
                item['image'] ??
                '',
            'note': item['text'] ?? item['desc'] ?? '',
          },
      ],
    };
  }
}
