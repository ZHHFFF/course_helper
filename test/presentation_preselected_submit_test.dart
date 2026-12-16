import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:course_helper/api/api_service.dart';
import 'package:course_helper/api/course.dart';
import 'package:course_helper/cache/answer_draft_store.dart';
import 'package:course_helper/cache/course_cache.dart';
import 'package:course_helper/models/user.dart';
import 'package:course_helper/pages/presentation.dart';
import 'package:course_helper/session/account.dart';
import 'package:course_helper/setting/auto_answer_setting.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import 'support/classroom_test_env.dart';
import 'support/json_http_adapter.dart';

class _TestImagePicker extends ImagePickerPlatform {
  var selection = Completer<List<XFile>>();

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) => selection.future;
}

void main() {
  late ClassroomTestEnv env;
  late List<Map<String, dynamic>> submissions;
  late Map<String, dynamic> slide;
  late bool rejectSubmission;
  Completer<void>? uploadStarted;
  Completer<void>? allowUpload;
  Completer<void>? allowSubmission;

  setUp(() async {
    env = await ClassroomTestEnv.create();
    RCCourseApi.debugClearTokens();
    await AutoAnswerSetting.ensureLoaded();
    await AutoAnswerSetting.setAutoSearch(false);
    await AutoAnswerSetting.setAutoSelect(false);
    await AutoAnswerSetting.setAutoSubmit(true);
    AutoAnswerSetting.delayMinMs.value = 0;
    AutoAnswerSetting.delayMaxMs.value = 0;
    submissions = [];
    rejectSubmission = false;
    uploadStarted = null;
    allowUpload = null;
    allowSubmission = null;
    slide = {
      'index': 1,
      'problem': {
        'problemId': 'p1',
        'problemType': 1,
        'body': '题目一',
        'options': [
          {'key': 'A', 'value': '选项一'},
          {'key': 'B', 'value': '选项二'},
        ],
      },
    };
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((options) async {
        if (options.path.contains('/problem/answer') ||
            options.path.contains('/problem/retry')) {
          final body = Map<String, dynamic>.from(options.data as Map);
          submissions.add(
            body['problems'] is List
                ? Map<String, dynamic>.from(
                    (body['problems'] as List).single as Map,
                  )
                : body,
          );
          await allowSubmission?.future;
          return {'code': rejectSubmission ? 1 : 0};
        }
        if (options.path.contains('generate_qiniu_token')) {
          return {
            'success': true,
            'data': {'token': 'test-token'},
          };
        }
        if (options.uri.host == 'upload.qiniup.com') {
          uploadStarted?.complete();
          await allowUpload?.future;
          return {'success': true, 'key': 'answer.png'};
        }
        if (options.uri.queryParameters.containsKey('presentation_id')) {
          return {
            'code': 0,
            'data': {
              'slides': [
                slide,
                {
                  'index': 2,
                  'problem': {
                    'problemId': 'p2',
                    'problemType': 1,
                    'body': '题目二',
                    'options': [
                      {'key': 'A', 'value': '另一题选项'},
                    ],
                  },
                },
              ],
            },
          };
        }
        return {'code': 0};
      }),
    );
  });

  tearDown(() async {
    AccountManager.allAccounts.clear();
    RCCourseApi.debugClearTokens();
    AutoAnswerSetting.delayMinMs.value = AutoAnswerSetting.defaultSubmitDelayMs;
    AutoAnswerSetting.delayMaxMs.value = AutoAnswerSetting.defaultSubmitDelayMs;
    await env.dispose();
  });

  dynamic state(WidgetTester tester) =>
      tester.state(find.byType(PresentationPage));

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      classroomTestApp(const PresentationPage(lessonId: 'lesson', title: '课堂')),
    );
    await flushClassroomTasks(tester);
    final Future<void> loading = state(tester).debugHandleMessage({
      'op': 'hello',
      'presentation': 'ppt',
      'slideindex': 1,
    });
    await flushClassroomTasks(tester);
    await loading;
    await tester.pump(const Duration(milliseconds: 400));
    // 课件加载后才加入提交账号，避免测试触发真实签到和 WebSocket。
    final user = User.fromJson({
      'uid': 'test-user',
      'platform': 'rainClassroom',
    });
    AccountManager.allAccounts.add(user);
    RCCourseApi(
      user,
    ).debugStoreTokensForLesson('lesson', 'bearer', 'lesson-token');
  }

  /// Dio schedules request work on the fake timer queue. Pump it while waiting
  /// so a widget test never blocks the queue by awaiting the request directly.
  Future<void> waitForRequest(WidgetTester tester, Future<void> pending) async {
    var completed = false;
    final completion = pending.whenComplete(() => completed = true);
    for (var i = 0; i < 200 && !completed; i++) {
      // A null pump duration flushes microtasks but does not elapse zero timers.
      await tester.pump(const Duration(milliseconds: 1));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
    }
    expect(completed, isTrue, reason: '请求应在推进虚拟时间后完成');
    await completion;
  }

  Future<void> submit(WidgetTester tester) =>
      waitForRequest(tester, state(tester).debugSubmitAnswer() as Future<void>);

  Future<void> select(WidgetTester tester, String value) async {
    tester
        .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
        .onChanged(value);
    await tester.pump();
  }

  Future<void> publish(WidgetTester tester) async {
    await state(tester).debugHandleMessage({
      'op': 'unlockproblem',
      'problem': {'prob': 'p1', 'limit': 60},
    });
    await flushClassroomTasks(tester);
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 500));
    await flushClassroomTasks(tester);
    expect(tester.takeException(), isNull);
  }

  Future<void> reenter(WidgetTester tester) async {
    await finish(tester);
    AccountManager.allAccounts.clear();
    await mount(tester);
  }

  for (final problemType in [1, 2]) {
    testWidgets('题型 $problemType 长按复制，轻点切换答案且仍保存草稿', (tester) async {
      (slide['problem'] as Map)['problemType'] = problemType;
      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      await mount(tester);
      Finder copyableText(String text) => find.byWidgetPredicate(
        (widget) =>
            widget is GestureDetector &&
            widget.onLongPress != null &&
            (widget.child is Text && (widget.child as Text).data == text),
      );
      final stem = copyableText('题目一');
      final first = copyableText('A. 选项一');
      final second = copyableText('B. 选项二');
      Object? selected() => problemType == 1
          ? tester
                .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
                .groupValue
          : tester
                .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
                .map((tile) => tile.value)
                .toList();
      final empty = problemType == 1 ? null : [false, false];
      final answer = problemType == 1 ? 'A' : [true, false];

      await tester.ensureVisible(stem);
      await tester.longPress(stem);
      await tester.pump();
      expect(copied, ['题目一']);
      expect(selected(), empty);

      await tester.ensureVisible(first);
      await tester.tap(first);
      await flushClassroomTasks(tester);
      expect(selected(), answer);

      await tester.ensureVisible(second);
      await tester.longPress(second);
      await flushClassroomTasks(tester);
      expect(copied, ['题目一', 'B. 选项二']);
      expect(selected(), answer);

      await reenter(tester);
      expect(selected(), answer);
      await finish(tester);
    });
  }

  testWidgets('退出重进恢复预选答案，普通退出不标记课堂结束，恢复后可自动提交', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    await reenter(tester);
    expect(
      await tester.runAsync(() => CourseCache.finishedAt('lesson')),
      isNull,
    );
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      'B',
    );
    await publish(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  });

  testWidgets('同一次发布重放不重复提交，更新发布时间后可以提交', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    final publishedAt = DateTime.now().millisecondsSinceEpoch;
    Future<void> publishAt(int dt) async {
      await state(tester).debugHandleMessage({
        'op': 'unlockproblem',
        'problem': {'prob': 'p1', 'limit': 60, 'dt': dt},
      });
      await flushClassroomTasks(tester);
    }

    await publishAt(publishedAt);
    await publishAt(publishedAt);
    expect(submissions, hasLength(1));

    await select(tester, 'A');
    await publishAt(publishedAt + 1000);
    await publishAt(publishedAt);
    expect(submissions, hasLength(2));
    expect(submissions.last['result'], ['A']);
    await finish(tester);
  });

  testWidgets('选图和上传期间翻页均归原题，失败保留附件，成功只清理本次提交', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await AutoAnswerSetting.setAutoSubmit(false);
    (slide['problem'] as Map)['problemType'] = 5;
    final picker = _TestImagePicker();
    final previousPicker = ImagePickerPlatform.instance;
    ImagePickerPlatform.instance = picker;
    addTearDown(() => ImagePickerPlatform.instance = previousPicker);

    final temp = Directory.systemTemp.createTempSync();
    addTearDown(() => temp.deleteSync(recursive: true));
    final image = File('${temp.path}/answer.png')
      ..writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
        ),
      );

    await mount(tester);
    await publish(tester);
    Future<void> pickImage() async {
      final button = find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == '添加图片（最多 9 张）',
      );
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
    }

    await pickImage();
    await tester.pump();
    await state(tester).debugHandleMessage({'op': 'slide', 'slideindex': 2});
    await tester.pumpAndSettle();
    picker.selection.complete([XFile(image.path)]);
    await flushClassroomTasks(tester);

    Finder attachmentFor(File file) => find.byWidgetPredicate(
      (widget) =>
          widget is Image &&
          widget.image is FileImage &&
          (widget.image as FileImage).file.path == file.path,
    );
    final attachment = attachmentFor(image);
    expect(attachment, findsNothing);
    await state(tester).debugHandleMessage({'op': 'slide', 'slideindex': 1});
    await tester.pumpAndSettle();
    expect(attachment, findsOneWidget);

    rejectSubmission = true;
    await submit(tester);
    expect(attachment, findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    rejectSubmission = false;
    allowSubmission = Completer<void>();
    final Future<void> retry = state(tester).debugSubmitAnswer();
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(2));
    expect(submissions.last['result'], submissions.first['result']);
    expect((submissions.last['result'] as Map)['pics'], hasLength(1));

    final addedImage = image.copySync('${temp.path}/new-answer.png');
    picker.selection = Completer<List<XFile>>();
    uploadStarted = Completer<void>();
    allowUpload = Completer<void>();
    await pickImage();
    picker.selection.complete([XFile(addedImage.path)]);
    await waitForRequest(tester, uploadStarted!.future);
    await state(tester).debugHandleMessage({'op': 'slide', 'slideindex': 2});
    await tester.pumpAndSettle();
    allowUpload!.complete();
    await flushClassroomTasks(tester);
    expect(attachment, findsNothing);
    expect(attachmentFor(addedImage), findsNothing);
    await state(tester).debugHandleMessage({'op': 'slide', 'slideindex': 1});
    await tester.pumpAndSettle();
    expect(attachment, findsOneWidget);
    expect(attachmentFor(addedImage), findsOneWidget);

    allowSubmission!.complete();
    await waitForRequest(tester, retry);
    expect(attachment, findsNothing);
    expect(attachmentFor(addedImage), findsOneWidget);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('取消预选后退出重进，旧选项不能重新出现', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    tester
        .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
        .onChanged(null);
    await tester.pump();
    await reenter(tester);
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      isNull,
    );
    await finish(tester);
  });

  testWidgets('简答题重进恢复输入框和实际提交内容', (tester) async {
    (slide['problem'] as Map)['problemType'] = 5;
    await mount(tester);
    await tester.enterText(find.byType(TextField), '我核对后的答案');
    await reenter(tester);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '我核对后的答案',
    );
    await publish(tester);
    expect(submissions.single['result']['content'], '我核对后的答案');
    await finish(tester);
  });

  testWidgets('多空填空题重进后各空按原顺序恢复', (tester) async {
    (slide['problem'] as Map)['problemType'] = 4;
    (slide['problem'] as Map)['body'] = '第一空[填空1]，第二空[填空2]';
    await mount(tester);
    await tester.enterText(find.byType(TextField).at(0), '答案一');
    await tester.enterText(find.byType(TextField).at(1), '答案二');
    await reenter(tester);
    expect(
      tester.widget<TextField>(find.byType(TextField).at(0)).controller!.text,
      '答案一',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).at(1)).controller!.text,
      '答案二',
    );
    await finish(tester);
  });

  testWidgets('服务端确认下课才清理草稿，退出重进不会写回旧答案', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    final Future<void> ending = state(
      tester,
    ).debugHandleMessage({'op': 'hello', 'message': 'lesson finished'});
    await flushClassroomTasks(tester);
    await completeClassroomIo(tester, ending);
    final saved = await tester.runAsync(
      () => AnswerDraftStore.readLesson('lesson'),
    );
    expect(saved!.finished, isTrue);
    expect(saved.answers, isEmpty);
    await reenter(tester);
    expect(
      tester
          .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
          .groupValue,
      isNull,
    );
    await publish(tester);
    expect(submissions, isEmpty);
    await finish(tester);
  });

  testWidgets('无搜索缓存时直接提交预选答案，不等待搜索也不覆盖选项', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    await publish(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['problemId'], 'p1');
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  });

  testWidgets('扫描未收录的空题干题仍提交已选答案', (tester) async {
    (slide['problem'] as Map)['body'] = '';
    await mount(tester);
    await select(tester, 'B');
    await publish(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  });

  testWidgets('翻到另一题后发布原题，恢复并提交原题预选答案', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    await state(tester).debugHandleMessage({'op': 'slide', 'slideindex': 2});
    await tester.pump(const Duration(milliseconds: 400));
    await select(tester, 'A');
    await publish(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['problemId'], 'p1');
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  });

  testWidgets('等待搜索期间手动选择答案，无缓存也能继续提交', (tester) async {
    await mount(tester);
    await publish(tester);
    expect(submissions, isEmpty);
    await select(tester, 'B');
    await tester.pump(const Duration(milliseconds: 500));
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  });

  testWidgets('自动提交关闭时预选答案不触发请求', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    await AutoAnswerSetting.setAutoSubmit(false);
    await publish(tester);
    expect(submissions, isEmpty);
    await finish(tester);
  });
  testWidgets('提前翻到题目并预选，不发出请求且提交入口拒绝未发布题', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    await submit(tester);
    await flushClassroomTasks(tester);
    expect(submissions, isEmpty);
    expect(find.text('提交'), findsNothing);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('时间轴 A 的发布状态不能授权翻页后的 B', (tester) async {
    await mount(tester);
    final Future<void> message = state(tester).debugHandleMessage({
      'op': 'showpresentation',
      'presentation': 'ppt',
      'slideindex': 1,
      'timeline': [
        {
          'type': 'problem',
          'prob': 'p1',
          'pres': 'ppt',
          'si': 0,
          'dt': DateTime.now().millisecondsSinceEpoch,
          'limit': 60,
        },
      ],
    });
    await flushClassroomTasks(tester);
    await message;
    await tester.tap(find.textContaining('题目发布（作答时间：60秒）'));
    await tester.pump(const Duration(milliseconds: 400));
    // Use the real PageView callback: this used to retain A's timeline ID.
    tester.widget<PageView>(find.byType(PageView).first).onPageChanged!(1);
    await tester.pump();
    await select(tester, 'A');
    expect(find.text('提交'), findsNothing);
    await submit(tester);
    await flushClassroomTasks(tester);
    expect(submissions, isEmpty);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('同页号切换课件，不继承上一课件的发布记录', (tester) async {
    await mount(tester);
    await AutoAnswerSetting.setAutoSubmit(false);
    await publish(tester);
    final Future<void> message = state(tester).debugHandleMessage({
      'op': 'showpresentation',
      'presentation': 'another-ppt',
      'slideindex': 1,
    });
    await flushClassroomTasks(tester);
    await message;
    await tester.pump(const Duration(milliseconds: 400));
    await select(tester, 'B');
    expect(find.text('提交'), findsNothing);
    await submit(tester);
    await flushClassroomTasks(tester);
    expect(submissions, isEmpty);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('手机时间落后发题一分钟时，请求 dt 不早于该题发题时间', (tester) async {
    await mount(tester);
    await select(tester, 'B');
    final publishedAt = DateTime.now().millisecondsSinceEpoch + 60000;
    await state(tester).debugHandleMessage({
      'op': 'unlockproblem',
      'problem': {'prob': 'p1', 'limit': 60, 'dt': publishedAt},
    });
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['dt'], greaterThanOrEqualTo(publishedAt));
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('发布另一题后切回原题，保留原题倒计时和发题时间', (tester) async {
    await mount(tester);
    await AutoAnswerSetting.setAutoSubmit(false);
    final publishedAt = DateTime.now().millisecondsSinceEpoch;
    await state(tester).debugHandleMessage({
      'op': 'unlockproblem',
      'problem': {'prob': 'p1', 'limit': 60, 'dt': publishedAt},
    });
    await flushClassroomTasks(tester);
    await state(tester).debugHandleMessage({
      'op': 'unlockproblem',
      'problem': {'prob': 'p2', 'limit': 0, 'dt': publishedAt + 60000},
    });
    await flushClassroomTasks(tester);
    await select(tester, 'B');
    await submit(tester);
    await flushClassroomTasks(tester);
    expect(submissions.single['problemId'], 'p1');
    expect(submissions.single['dt'], lessThan(publishedAt + 60000));
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('已过期历史题补交使用当前时间，不回填发题 dt', (tester) async {
    await mount(tester);
    final publishedAt = DateTime.now().millisecondsSinceEpoch - 120000;
    final Future<void> message = state(tester).debugHandleMessage({
      'op': 'showpresentation',
      'presentation': 'ppt',
      'slideindex': 1,
      'timeline': [
        {
          'type': 'problem',
          'prob': 'p1',
          'pres': 'ppt',
          'si': 0,
          'dt': publishedAt,
          'limit': 60,
        },
      ],
    });
    await flushClassroomTasks(tester);
    await message;
    await select(tester, 'B');
    await submit(tester);
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(1));
    expect(
      submissions.single['dt'],
      greaterThanOrEqualTo(publishedAt + 120000),
    );
    expect(submissions.single.containsKey('retry_times'), isTrue);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));
  testWidgets('真实协议：si=0 且 prob 为别名时，按 sid 提交第一页题', (tester) async {
    slide['id'] = 'slide-p1';
    await mount(tester);
    await select(tester, 'B');
    await state(tester).debugHandleMessage({
      'op': 'unlockproblem',
      'problem': {
        'prob': 'wire-p1',
        'pres': 'ppt',
        'sid': 'slide-p1',
        'si': 0,
        'limit': 30,
      },
    });
    await flushClassroomTasks(tester);
    expect(submissions, hasLength(1));
    expect(submissions.single['problemId'], 'wire-p1');
    expect(submissions.single['result'], ['B']);
    await finish(tester);
  }, timeout: const Timeout(Duration(seconds: 20)));
}
