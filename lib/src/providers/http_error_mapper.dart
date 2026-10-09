import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../failures/ai_exceptions.dart';

/// Human-readable error message of a provider error body: `error.message`,
/// a plain string `error`, or a top-level `message`; the raw body otherwise.
String safeError(String body) {
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map) {
      final error = decoded['error'];
      if (error is Map) {
        final message = error['message']?.toString();
        if (message != null && message.isNotEmpty) return message;
      }
      if (error is String && error.isNotEmpty) return error;
      final message = decoded['message']?.toString();
      if (message != null && message.isNotEmpty) return message;
    }
  } catch (_) {
    // Not JSON — the raw body is the best message we have.
  }
  return body;
}

/// Throws the typed failure for a non-2xx [statusCode]; returns for 2xx.
///
/// 401/403 -> UnauthorizedException, 429 -> RateLimitException,
/// 400 -> BadRequestException, 408 and >=500 -> retryable
/// UnexpectedResponseException, any other non-2xx -> non-retryable
/// UnexpectedResponseException.
void throwOnHttpError(
  int statusCode,
  String body, {
  required String providerLabel,
  required String detailsPrefix,
  String phase = 'request',
}) {
  if (statusCode >= 200 && statusCode < 300) return;

  final message = '$providerLabel HTTP $statusCode: ${safeError(body)}';

  if (statusCode == 401 || statusCode == 403) {
    throw UnauthorizedException(
      message,
      rawResponse: body,
      phase: phase,
      detailsCode: '${detailsPrefix}_HTTP_${statusCode}_UNAUTHORIZED',
    );
  }
  if (statusCode == 429) {
    throw RateLimitException(
      message,
      rawResponse: body,
      phase: phase,
      detailsCode: '${detailsPrefix}_HTTP_429_RATE_LIMIT',
    );
  }
  if (statusCode == 400) {
    throw BadRequestException(
      message,
      rawResponse: body,
      phase: phase,
      detailsCode: '${detailsPrefix}_HTTP_400_BAD_REQUEST',
    );
  }
  if (statusCode == 408) {
    throw UnexpectedResponseException(
      statusCode,
      message,
      rawResponse: body,
      failureCategory: AiFailureCategory.httpFailure,
      retryable: true,
      phase: phase,
      detailsCode: '${detailsPrefix}_HTTP_408_TIMEOUT',
    );
  }
  if (statusCode >= 500) {
    throw UnexpectedResponseException(
      statusCode,
      message,
      rawResponse: body,
      failureCategory: AiFailureCategory.httpFailure,
      retryable: true,
      phase: phase,
      detailsCode: '${detailsPrefix}_HTTP_${statusCode}_SERVER',
    );
  }
  throw UnexpectedResponseException(
    statusCode,
    message,
    rawResponse: body,
    failureCategory: AiFailureCategory.httpFailure,
    retryable: false,
    phase: phase,
    detailsCode: '${detailsPrefix}_HTTP_${statusCode}_CLIENT',
  );
}

/// One POST with [timeout]; timeout, socket and client errors become a
/// retryable NetworkException.
Future<http.Response> postWithTimeout({
  required http.Client client,
  required Uri uri,
  required Map<String, String> headers,
  required String body,
  required Duration timeout,
  required String providerLabel,
  required String detailsPrefix,
}) async {
  try {
    return await client.post(uri, headers: headers, body: body).timeout(timeout);
  } on TimeoutException {
    throw NetworkException(
      'Request timeout contacting $providerLabel after ${timeout.inMinutes} min.',
      statusCode: 408,
      retryable: true,
      phase: 'request_start',
      detailsCode: '${detailsPrefix}_TIMEOUT',
    );
  } on SocketException catch (e) {
    throw NetworkException(
      'Network error contacting $providerLabel: ${e.message}',
      statusCode: 0,
      retryable: true,
      phase: 'request_start',
      detailsCode: '${detailsPrefix}_SOCKET_EXCEPTION',
    );
  } on http.ClientException catch (e) {
    throw NetworkException(
      'HTTP client error contacting $providerLabel: ${e.message}',
      statusCode: 0,
      retryable: true,
      phase: 'request_start',
      detailsCode: '${detailsPrefix}_CLIENT_EXCEPTION',
    );
  }
}

/// The response [body] decoded as a JSON object; anything else is a
/// retryable ResponseParseException.
Map<String, dynamic> decodeJsonObject(
  String body, {
  required int statusCode,
  required String providerLabel,
  required String detailsPrefix,
}) {
  dynamic decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    decoded = null;
  }
  if (decoded is Map) return Map<String, dynamic>.from(decoded);
  throw ResponseParseException(
    'Invalid JSON response from $providerLabel',
    statusCode: statusCode,
    rawResponse: body,
    retryable: true,
    phase: 'response_parse',
    detailsCode: '${detailsPrefix}_INVALID_JSON_RESPONSE',
  );
}
