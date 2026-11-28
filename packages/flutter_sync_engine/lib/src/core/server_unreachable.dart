import 'dart:async';
import 'dart:io' show IOException;

import 'package:dio/dio.dart';

import 'package:sync_sphere_sdk/src/core/sync_exceptions.dart';

/// Whether [error] means the server could not be reached, or could not
/// answer, rather than that it gave a definitive refusal (`4xx`).
///
/// No signal, a timeout, a dropped socket, or a `5xx`/`408`/`429` says nothing
/// permanent about the request, so a read falls back to local cache and a
/// write is queued to send later. A `400`/`401`/`403`/`404`/`409`/`422` is a
/// definitive answer and is acted on immediately.
bool isServerUnreachable(Object? error) {
  if (error is TimeoutException) return true;
  final mapped = error is DioException ? error.error : error;
  if (mapped is OfflineException || mapped is ServerException) return true;
  if (mapped is IOException) return true;
  if (mapped is NetworkException) return _isTransientStatus(mapped.statusCode);
  if (error is DioException) {
    if (_noAnswerTypes.contains(error.type)) return true;
    final status = error.response?.statusCode;
    return _isTransientStatus(status);
  }
  return false;
}

const Set<DioExceptionType> _noAnswerTypes = <DioExceptionType>{
  DioExceptionType.connectionTimeout,
  DioExceptionType.sendTimeout,
  DioExceptionType.receiveTimeout,
  DioExceptionType.connectionError,
};

bool _isTransientStatus(int? status) =>
    status == null || status >= 500 || status == 408 || status == 429;
