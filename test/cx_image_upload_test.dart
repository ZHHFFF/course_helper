import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:course_helper/api/api_service.dart';
import 'package:course_helper/api/image.dart';
import 'package:course_helper/models/active.dart';
import 'package:course_helper/models/user.dart';
import 'package:course_helper/pages/actives/quiz.dart';
import 'package:course_helper/pages/courses/settings.dart';
import 'package:course_helper/session/account.dart';
import 'package:course_helper/session/cookie.dart';
import 'package:course_helper/setting/auto_answer_setting.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import 'support/cache_test_env.dart';
import 'support/classroom_test_env.dart';
import 'support/json_http_adapter.dart';

class _ImagePicker extends ImagePickerPlatform {
  final opened = Completer<void>();
  final selection = Completer<List<XFile>>();

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) {
    opened.complete();
    return selection.future;
  }
}

class _UploadAdapter extends JsonHttpAdapter {
  _UploadAdapter(super.respond);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/quiz') {
      return ResponseBody.fromString(
        '<script>var questionList = [{"id":1,"type":4,"title":"问题"}];'
        'var active = {};</script>',
        200,
      );
    }
    return super.fetch(options, requestStream, cancelFuture);
  }
}

void main() {
  final alice = User.fromJson({'uid': 'alice'});
  final bob = User.fromJson({'uid': 'bob'});

  late CacheTestEnv env;
  late File image;
  late List<RequestOptions> requests;

  setUp(() async {
    env = await CacheTestEnv.create();
    await AccountManager.initialize();
    await ApiService.initialize();
    for (final user in [alice, bob]) {
      await CookieManager.tempCookieJar.saveFromResponse(
        CookieManager.domainUri,
        [Cookie('mock_session', user.uid)..domain = '.chaoxing.com'],
      );
      await AccountManager.addAccount(user);
    }
    AccountManager.setCurrentSessionTemp(alice.uid);
    image = await File(
      '${env.root.path}/local.png',
    ).writeAsBytes(img.encodePng(img.Image(width: 1, height: 1)));
    requests = [];
  });

  tearDown(() async {
    AccountManager.setCurrentSessionTemp(null);
    AccountManager.allAccounts.clear();
    await CookieManager.clearCookiesForUser(alice.uid);
    await CookieManager.clearCookiesForUser(bob.uid);
    await env.dispose();
  });

  void mockUpload({required bool exists, required User switchTo}) {
    ApiService.debugSetHttpClientAdapter(
      JsonHttpAdapter((request) async {
        requests.add(request);
        switch (request.uri.path) {
          case '/api/token/uservalid':
            AccountManager.setCurrentSessionTemp(switchTo.uid);
            return {'_token': 'mock-token'};
          case '/api/crcStorageStatus':
            return {
              'result': true,
              'exist': exists,
              'data': {'objectid': 'existing-image'},
            };
          case '/upload':
            return {
              'data': {'objectId': 'new-image'},
            };
          default:
            fail('Unexpected request: ${request.uri.path}');
        }
      }),
    );
  }

  void expectAccount(User user) {
    for (final request in requests) {
      expect(request.extra['userId'], user.uid);
      expect(request.headers['Cookie'], 'mock_session=${user.uid}');
    }
    expect(requests[1].uri.queryParameters['puid'], user.uid);
    expect(requests[1].uri.queryParameters['_token'], 'mock-token');
  }

  test(
    'default upload keeps its original account after token lookup',
    () async {
      mockUpload(exists: false, switchTo: bob);

      expect(await CXImageApi().uploadImage(image), 'new-image');
      expect(requests.map((request) => request.uri.path), [
        '/api/token/uservalid',
        '/api/crcStorageStatus',
        '/upload',
      ]);
      expectAccount(alice);
      expect(requests.last.uri.queryParameters['_token'], 'mock-token');
      expect(
        Map.fromEntries((requests.last.data as FormData).fields)['puid'],
        alice.uid,
      );
    },
  );

  test(
    'explicit user owns token and CRC even with another active account',
    () async {
      mockUpload(exists: true, switchTo: alice);

      expect(await CXImageApi(bob).uploadImage(image), 'existing-image');
      expect(requests.map((request) => request.uri.path), [
        '/api/token/uservalid',
        '/api/crcStorageStatus',
      ]);
      expectAccount(bob);
    },
  );

  test('no selected account sends no request', () async {
    AccountManager.setCurrentSessionTemp(null);
    mockUpload(exists: false, switchTo: bob);

    expect(await CXImageApi().uploadImage(image), isNull);
    expect(requests, isEmpty);
  });
  final pages = <String, ({Widget page, Finder pickerButton})>{
    '课程设置': (
      page: const CourseSettingsPage(courseId: 'course'),
      pickerButton: find.text('相册'),
    ),
    '随堂测验': (
      page: QuizPage(
        active: Active.fromJson({
          'activeType': 42,
          'id': 'quiz',
          'url': 'https://example.test/quiz',
        }),
        courseId: 'course',
        classId: 'class',
      ),
      pickerButton: find.byTooltip('添加图片'),
    ),
  };
  for (final entry in pages.entries) {
    testWidgets('${entry.key}在打开选图前固定上传账号', (tester) async {
      await AutoAnswerSetting.setAutoSearch(false);
      await AutoAnswerSetting.setAutoSelect(false);
      await AutoAnswerSetting.setAutoSubmit(false);
      final originalPicker = ImagePickerPlatform.instance;
      final picker = _ImagePicker();
      ImagePickerPlatform.instance = picker;
      addTearDown(() => ImagePickerPlatform.instance = originalPicker);

      final crcSeen = Completer<void>();
      ApiService.debugSetHttpClientAdapter(
        _UploadAdapter((request) async {
          requests.add(request);
          switch (request.uri.path) {
            case '/api/token/uservalid':
              return {'_token': 'mock-token'};
            case '/api/crcStorageStatus':
              crcSeen.complete();
              // End the mocked upload before either screen requests an image preview.
              throw const SocketException('Mock upload stopped after CRC');
            default:
              fail('Unexpected request: ${request.uri.path}');
          }
        }),
      );

      await tester.pumpWidget(classroomTestApp(entry.value.page));
      await flushClassroomTasks(tester);
      final button = entry.value.pickerButton;
      expect(button, findsOneWidget);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(picker.opened.isCompleted, isTrue);

      AccountManager.setCurrentSessionTemp(bob.uid);
      picker.selection.complete([XFile(image.path)]);
      for (var i = 0; i < 20 && !crcSeen.isCompleted; i++) {
        await flushClassroomTasks(tester);
      }
      expect(crcSeen.isCompleted, isTrue);
      expectAccount(alice);
      await tester.pumpWidget(const SizedBox());
      await flushClassroomTasks(tester);
    });
  }
}
