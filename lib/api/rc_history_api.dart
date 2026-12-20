import 'package:dio/dio.dart';

import '../platform.dart';
import 'api_service.dart';

enum HistoryIssue {
  offline('网络连接异常'),
  login('雨课堂登录已失效，请重新登录'),
  forbidden('没有权限访问此资源'),
  missing('服务器上没有此资源'),
  invalid('无法解析雨课堂返回的数据'),
  images('部分图片未下载，可重新加载'),
  server('雨课堂服务暂不可用');

  const HistoryIssue(this.message);
  final String message;

  static HistoryIssue prefer(HistoryIssue? previous, HistoryIssue next) {
    const priority = [
      missing,
      server,
      invalid,
      offline,
      images,
      forbidden,
      login,
    ];
    return previous == null ||
            priority.indexOf(next) > priority.indexOf(previous)
        ? next
        : previous;
  }
}

class HistoryException implements Exception {
  const HistoryException(this.issue);
  final HistoryIssue issue;

  @override
  String toString() => issue.message;
}

class RCHistoryApi {
  RCHistoryApi(this.classroomId, this.userId)
    : origin = ApiService.serverBaseUrlMap[PlatformManager().currentServer]!;

  final String classroomId;
  final String? userId;
  final String origin;

  Future<Object?> read(
    String path, {
    Map<String, String>? params,
    String? refererPath,
  }) async {
    final Object? payload;
    try {
      final response = await ApiService.sendRequest(
        '$origin$path',
        params: params,
        headers: {
          'xtbz': 'ykt',
          if (classroomId.isNotEmpty) 'classroom-id': classroomId,
          if (refererPath != null) 'referer': '$origin$refererPath',
        },
        allowRedirects: false,
        userId: userId,
        throwOnError: true,
      );
      final status = response?.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        final location = response?.headers.value('location') ?? '';
        throw HistoryException(
          RegExp(
                r'login|signin|passport|wechat',
                caseSensitive: false,
              ).hasMatch(location)
              ? HistoryIssue.login
              : HistoryIssue.server,
        );
      }
      payload = response?.data;
    } on DioException catch (e) {
      throw HistoryException(switch (e.response?.statusCode ?? 0) {
        401 => HistoryIssue.login,
        403 => HistoryIssue.forbidden,
        404 || 410 => HistoryIssue.missing,
        > 0 => HistoryIssue.server,
        _ =>
          e.error is FormatException
              ? HistoryIssue.invalid
              : HistoryIssue.offline,
      });
    } on FormatException {
      throw const HistoryException(HistoryIssue.invalid);
    }

    if (payload is List) return payload;
    if (payload is! Map) throw const HistoryException(HistoryIssue.invalid);
    final code = (payload['errcode'] ?? payload['code'])?.toString();
    switch (code) {
      case null:
      case '0':
        return payload['data'] ?? payload;
      case '401':
      case '1001':
        throw const HistoryException(HistoryIssue.login);
      case '403':
        throw const HistoryException(HistoryIssue.forbidden);
      case '404':
      case '410':
        throw const HistoryException(HistoryIssue.missing);
      default:
        throw const HistoryException(HistoryIssue.server);
    }
  }
}
