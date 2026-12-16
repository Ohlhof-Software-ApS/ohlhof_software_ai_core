import 'dart:convert';

import 'package:http/http.dart' as http;

import '../call/context_image.dart';
import '../failures/ai_exceptions.dart';
import '../usage/call_usage.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// Base class for typed questions evaluated by [GeminiDecisionsClient].
sealed class DecisionQuestion {
  /// Instructions telling the decision model what to evaluate against the shared input.
  final String instructions;

  /// Creates a decision question.
  const DecisionQuestion(this.instructions);

  /// Serializes this question for the `v1beta/decisions` request JSON.
  Map<String, dynamic> toJson();
}

/// Yes/no probability question (`type: "noul"`).
class NoulQuestion extends DecisionQuestion {
  /// Creates a yes/no (`noul`) question.
  const NoulQuestion(super.instructions);

  @override
  Map<String, dynamic> toJson() => {'type': 'noul', 'instructions': instructions};
}

/// Closed-set multi-class question (`type: "choice"`).
class ChoiceQuestion extends DecisionQuestion {
  /// Map of choice label -> rubric description.
  final Map<String, String> criteria;

  /// Creates a choice question.
  const ChoiceQuestion(super.instructions, {required this.criteria});

  @override
  Map<String, dynamic> toJson() => {
        'type': 'choice',
        'instructions': instructions,
        'criteria': criteria,
      };
}

/// Ordered rubric rating question (`type: "score"`).
class ScoreQuestion extends DecisionQuestion {
  /// Ordered rubric levels from lowest (index 0) to highest.
  final List<String> criteria;

  /// Creates a rubric score question.
  const ScoreQuestion(super.instructions, {required this.criteria});

  @override
  Map<String, dynamic> toJson() => {
        'type': 'score',
        'instructions': instructions,
        'criteria': criteria,
      };
}

/// One typed answer returned by `POST /v1beta/decisions`.
class DecisionAnswer {
  /// Question type (`noul`, `choice`, or `score`).
  final String type;

  /// Model confidence in the top answer (0..1).
  final double confidence;

  /// Probability of "yes" when [type] is `noul`.
  final double? noul;

  /// Selected option key when [type] is `choice`.
  final String? choice;

  /// Expected weighted score when [type] is `score`.
  final double? score;

  /// Option/level probabilities when returned (`choice` / `score`).
  final Map<String, double> probabilities;

  /// Level legend mapping index string -> label (`score`).
  final Map<String, String> legend;

  /// Raw decoded answer JSON map.
  final Map<String, dynamic> raw;

  /// Creates a parsed decision answer.
  const DecisionAnswer({
    required this.type,
    required this.confidence,
    this.noul,
    this.choice,
    this.score,
    this.probabilities = const {},
    this.legend = const {},
    this.raw = const {},
  });

  /// Parses one entry from `response['answers']`.
  factory DecisionAnswer.fromJson(Map<String, dynamic> json) {
    final rawProbs = json['probabilities'];
    final probs = <String, double>{};
    if (rawProbs is Map) {
      rawProbs.forEach((k, v) {
        if (v is num) probs[k.toString()] = v.toDouble();
      });
    }
    final rawLegend = json['legend'];
    final legend = <String, String>{};
    if (rawLegend is Map) {
      rawLegend.forEach((k, v) {
        legend[k.toString()] = v.toString();
      });
    }
    return DecisionAnswer(
      type: (json['type'] ?? '').toString(),
      confidence: json['confidence'] is num ? (json['confidence'] as num).toDouble() : 0.0,
      noul: json['noul'] is num ? (json['noul'] as num).toDouble() : null,
      choice: json['choice']?.toString(),
      score: json['score'] is num ? (json['score'] as num).toDouble() : null,
      probabilities: Map.unmodifiable(probs),
      legend: Map.unmodifiable(legend),
      raw: Map.unmodifiable(json),
    );
  }

  /// JSON representation for audit logs.
  Map<String, dynamic> toJson() => {
        'type': type,
        'confidence': confidence,
        if (noul != null) 'noul': noul,
        if (choice != null) 'choice': choice,
        if (score != null) 'score': score,
        if (probabilities.isNotEmpty) 'probabilities': probabilities,
        if (legend.isNotEmpty) 'legend': legend,
      };
}

/// Complete outcome of one `POST /v1beta/decisions` evaluation.
class GeminiDecisionsResult {
  /// Model id executed (`gemini-decision-1` or `gemini-decision-2`).
  final String model;

  /// Answers keyed by the caller's question IDs.
  final Map<String, DecisionAnswer> answers;

  /// Token and wall-clock usage (`outputTokens` is always 0).
  final CallUsage usage;

  /// Raw response JSON string.
  final String rawResponse;

  /// Creates a decisions result.
  const GeminiDecisionsResult({
    required this.model,
    required this.answers,
    required this.usage,
    required this.rawResponse,
  });

  /// Probability of yes for a `noul` question, or [fallback] when absent.
  double noul(String key, {double fallback = 0.0}) => answers[key]?.noul ?? fallback;

  /// Selected label for a `choice` question, or null when absent.
  String? choice(String key) => answers[key]?.choice;

  /// Weighted rubric score for a `score` question, or [fallback] when absent.
  double score(String key, {double fallback = 0.0}) => answers[key]?.score ?? fallback;

  /// Confidence for question [key], or [fallback] when absent.
  double confidence(String key, {double fallback = 0.0}) => answers[key]?.confidence ?? fallback;
}

/// Single-attempt REST client for the Google Gemini Decisions API (`POST {baseUrl}/decisions`).
///
/// Supports `gemini-decision-1` and `gemini-decision-2`, shared text or multimodal
/// inputs, up to 1,000 independent `noul` / `choice` / `score` questions in one
/// forward pass, and typed [AiApiException] failure mapping for use with `StructuredCallRetry`.
class GeminiDecisionsClient {
  /// Default Gemini API base URL.
  static const String defaultBaseUrl = 'https://generativelanguage.googleapis.com/v1beta';

  /// Default Decisions model id.
  static const String defaultModel = 'gemini-decision-2';

  /// Default timeout for a decisions call.
  static const Duration defaultTimeout = Duration(seconds: 30);

  static const String _label = 'Gemini Decisions';
  static const String _prefix = 'GEMINI_DECISIONS';

  /// Gemini API key.
  final String apiKey;

  /// API base without trailing slash.
  final String baseUrl;

  /// Default single-attempt timeout.
  final Duration timeout;

  final http.Client _http;

  /// Creates a Gemini Decisions API client.
  GeminiDecisionsClient({
    required this.apiKey,
    http.Client? httpClient,
    String? baseUrl,
    Duration? timeout,
  }) : _http = httpClient ?? http.Client(),
       baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
       timeout = timeout ?? defaultTimeout;

  /// Evaluates [questions] against [input] (and optional [images]) in one forward pass.
  Future<GeminiDecisionsResult> evaluate({
    required String input,
    required Map<String, DecisionQuestion> questions,
    String model = defaultModel,
    List<ContextImage> images = const [],
  }) async {
    if (questions.isEmpty) {
      throw ArgumentError.value(questions, 'questions', 'must contain at least one question');
    }
    final sw = Stopwatch()..start();
    final payload = buildPayload(model: model, input: input, questions: questions, images: images);

    final res = await postWithTimeout(
      client: _http,
      uri: Uri.parse('$baseUrl/decisions'),
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
      body: jsonEncode(payload),
      timeout: timeout,
      providerLabel: _label,
      detailsPrefix: _prefix,
    );
    throwOnHttpError(res.statusCode, res.body, providerLabel: _label, detailsPrefix: _prefix);
    final decoded = decodeJsonObject(
      res.body,
      statusCode: res.statusCode,
      providerLabel: _label,
      detailsPrefix: _prefix,
    );
    sw.stop();

    final rawAnswers = decoded['answers'];
    if (rawAnswers is! Map) {
      throw ResponseParseException(
        '$_label response missing "answers" object.',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_MISSING_ANSWERS',
      );
    }

    final answers = <String, DecisionAnswer>{};
    rawAnswers.forEach((k, v) {
      if (v is Map) {
        answers[k.toString()] = DecisionAnswer.fromJson(Map<String, dynamic>.from(v));
      }
    });

    final rawUsage = decoded['usage'];
    final inputTokens = rawUsage is Map
        ? jsonInt(rawUsage['total_input_tokens'] ?? rawUsage['total_tokens'])
        : 0;
    final outputTokens = rawUsage is Map ? jsonInt(rawUsage['total_output_tokens']) : 0;

    return GeminiDecisionsResult(
      model: model,
      answers: Map.unmodifiable(answers),
      usage: CallUsage(
        provider: 'gemini',
        model: model,
        inputTokens: inputTokens,
        outputTokens: outputTokens,
        thoughtsTokens: 0,
        cachedTokens: 0,
        durationMs: sw.elapsedMilliseconds,
      ),
      rawResponse: res.body,
    );
  }

  /// Builds the `POST /v1beta/decisions` request JSON body.
  Map<String, dynamic> buildPayload({
    required String model,
    required String input,
    required Map<String, DecisionQuestion> questions,
    List<ContextImage> images = const [],
  }) {
    final validImages = images.where((img) => img.base64.trim().isNotEmpty).take(kMaxContextImages).toList();
    final Object inputField;
    if (validImages.isEmpty) {
      inputField = input;
    } else {
      final blocks = <Map<String, dynamic>>[
        {'type': 'text', 'text': input},
      ];
      for (final img in validImages) {
        if (img.description.trim().isNotEmpty) {
          blocks.add({'type': 'text', 'text': '[Image: ${img.description}]'});
        }
        blocks.add({
          'type': 'image',
          'data': img.base64.trim(),
          'mime_type': img.mimeType,
        });
      }
      inputField = blocks;
    }

    return <String, dynamic>{
      'model': model,
      'input': inputField,
      'questions': questions.map((k, v) => MapEntry(k, v.toJson())),
    };
  }
}
