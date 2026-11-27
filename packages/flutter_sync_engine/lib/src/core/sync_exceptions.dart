import 'package:dio/dio.dart';

/// Raised by a pre-flight connectivity interceptor when the device is known to
/// be offline before any bytes leave the socket.
///
/// Distinct from ambiguous socket drops: an [OfflineException] proves the
/// server never saw the request, so `NoResponseMutationHandler.onNoResponse`
/// does not need to fire.
class OfflineException implements Exception {
  const OfflineException([this.message = 'No internet connection']);

  final String message;

  @override
  String toString() => 'OfflineException: $message';
}

/// Raised when the server returns a 5xx response.
class ServerException implements Exception {
  const ServerException({this.message = 'Server error', this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'ServerException($statusCode): $message';
}

/// Raised for generic network/HTTP errors mapped by an interceptor.
class NetworkException implements Exception {
  const NetworkException({this.message = 'Network error', this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'NetworkException($statusCode): $message';
}

/// Dio interceptor that checks [isConnected] before sending a request and
/// rejects immediately with [OfflineException] when the device has no signal.
///
/// This allows `SyncService` to distinguish pre-flight offline states (where
/// no bytes left the device) from mid-flight socket drops.
class OfflineGuardInterceptor extends Interceptor {
  OfflineGuardInterceptor({required this.isConnected});

  final Future<bool> Function() isConnected;

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (!await isConnected()) {
      handler.reject(
        DioException(
          requestOptions: options,
          error: const OfflineException(),
        ),
      );
      return;
    }
    handler.next(options);
  }
}

/// Extracts `error.code` (or top-level `code`) from a structured backend
/// error response body (`{ success: false, error: { code, message } }`).
String? extractBackendErrorCode(DioException err) {
  final data = err.response?.data;
  if (data is Map) {
    final nested = data['error'];
    if (nested is Map && nested['code'] is String) {
      return nested['code'] as String;
    }
    if (data['code'] is String) {
      return data['code'] as String;
    }
  }
  return null;
}

/// Extracts `error.message` (or first validation detail message) from a
/// structured backend error response body.
String? extractBackendErrorMessage(DioException err) {
  final data = err.response?.data;
  if (data is Map) {
    final nested = data['error'];
    if (nested is Map) {
      final details = nested['details'];
      if (details is List && details.isNotEmpty) {
        final first = details.first;
        if (first is Map && first['message'] is String) {
          return first['message'] as String;
        }
      }
      if (nested['message'] is String) {
        return nested['message'] as String;
      }
    }
    if (data['message'] is String) {
      return data['message'] as String;
    }
  }
  return null;
}
