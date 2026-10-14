import '../usage/call_usage.dart';

/// High-level failure category used by retry/orchestration logic.
enum AiFailureCategory {
  /// The provider answered with an HTTP error.
  httpFailure,

  /// The response could not be parsed.
  parseFailure,

  /// Network/transport failure (timeout, socket, client).
  networkFailure,

  /// Anything else.
  unknownFailure,
}

/// Base exception for every AI provider failure.
class AiApiException implements Exception {
  /// HTTP status code; 0 when no HTTP status exists.
  final int statusCode;

  /// Human-readable message.
  final String message;

  /// Raw response body, when available.
  final String? rawResponse;

  /// High-level failure category used by retry/orchestration logic.
  final AiFailureCategory failureCategory;

  /// Whether retry orchestration is allowed to retry this failure.
  final bool retryable;

  /// Optional phase marker (request_start, poll, response_parse, download, ...).
  final String phase;

  /// Optional machine-readable code used for badges/logging.
  final String? detailsCode;

  /// The provider's finish signal (e.g. `length`, `max_tokens`, `MAX_TOKENS`), when known.
  final String? finishReason;

  /// Token usage the provider reported for the failed call, when available.
  final CallUsage? usage;

  /// Creates an AI API exception.
  AiApiException(
    this.statusCode,
    this.message, {
    this.rawResponse,
    this.failureCategory = AiFailureCategory.unknownFailure,
    this.retryable = false,
    this.phase = 'request',
    this.detailsCode,
    this.finishReason,
    this.usage,
  });

  @override
  String toString() {
    final code = (detailsCode ?? '').trim();
    final status = statusCode > 0 ? 'HTTP $statusCode' : 'NO_HTTP_STATUS';
    final codePart = code.isEmpty ? '' : ' [$code]';
    final base = 'AiApiException($status$codePart, phase=$phase, retryable=$retryable): $message';
    final extras = <String>[];
    final fr = finishReason;
    if (fr != null && fr.isNotEmpty) extras.add('finishReason=$fr');
    final u = usage;
    if (u != null) {
      extras.add('usage=input ${u.inputTokens}/output ${u.outputTokens}/thoughts ${u.thoughtsTokens}');
    }
    return extras.isEmpty ? base : '$base (${extras.join(', ')})';
  }
}

/// HTTP 401/403: credentials rejected, never retried.
class UnauthorizedException extends AiApiException {
  /// Creates an unauthorized exception.
  UnauthorizedException(String message, {String? rawResponse, String phase = 'request', String? detailsCode})
    : super(
        401,
        message,
        rawResponse: rawResponse,
        failureCategory: AiFailureCategory.httpFailure,
        retryable: false,
        phase: phase,
        detailsCode: detailsCode ?? 'HTTP_401_UNAUTHORIZED',
      );
}

/// HTTP 429: rate limited, retryable.
class RateLimitException extends AiApiException {
  /// Creates a rate-limit exception.
  RateLimitException(String message, {String? rawResponse, String phase = 'request', String? detailsCode})
    : super(
        429,
        message,
        rawResponse: rawResponse,
        failureCategory: AiFailureCategory.httpFailure,
        retryable: true,
        phase: phase,
        detailsCode: detailsCode ?? 'HTTP_429_RATE_LIMIT',
      );
}

/// HTTP 400: malformed request, never retried.
class BadRequestException extends AiApiException {
  /// Creates a bad-request exception.
  BadRequestException(String message, {String? rawResponse, String phase = 'request', String? detailsCode})
    : super(
        400,
        message,
        rawResponse: rawResponse,
        failureCategory: AiFailureCategory.httpFailure,
        retryable: false,
        phase: phase,
        detailsCode: detailsCode ?? 'HTTP_400_BAD_REQUEST',
      );
}

/// Transport failure (timeout, socket, client), retryable by default.
class NetworkException extends AiApiException {
  /// Creates a network exception.
  NetworkException(
    String message, {
    int statusCode = 0,
    String? rawResponse,
    bool retryable = true,
    String phase = 'request',
    String? detailsCode,
  }) : super(
         statusCode,
         message,
         rawResponse: rawResponse,
         failureCategory: AiFailureCategory.networkFailure,
         retryable: retryable,
         phase: phase,
         detailsCode: detailsCode ?? 'NETWORK_FAILURE',
       );
}

/// The response could not be parsed into the expected shape.
class ResponseParseException extends AiApiException {
  /// Creates a response-parse exception.
  ResponseParseException(
    String message, {
    int statusCode = 200,
    String? rawResponse,
    bool retryable = true,
    String phase = 'response_parse',
    String? detailsCode,
    String? finishReason,
    CallUsage? usage,
  }) : super(
         statusCode,
         message,
         rawResponse: rawResponse,
         failureCategory: AiFailureCategory.parseFailure,
         retryable: retryable,
         phase: phase,
         detailsCode: detailsCode ?? 'RESPONSE_PARSE_FAILURE',
         finishReason: finishReason,
         usage: usage,
       );
}

/// Any other unexpected response; retryable for 5xx/408/429 by default.
class UnexpectedResponseException extends AiApiException {
  /// Creates an unexpected-response exception.
  UnexpectedResponseException(
    super.statusCode,
    super.message, {
    super.rawResponse,
    AiFailureCategory? failureCategory,
    bool? retryable,
    super.phase,
    String? detailsCode,
  }) : super(
         failureCategory:
             failureCategory ??
             (statusCode >= 400 ? AiFailureCategory.httpFailure : AiFailureCategory.unknownFailure),
         retryable: retryable ?? (statusCode >= 500 || statusCode == 408 || statusCode == 429),
         detailsCode:
             detailsCode ?? (statusCode > 0 ? 'HTTP_${statusCode}_UNEXPECTED' : 'UNEXPECTED_RESPONSE'),
       );
}
