import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import '../workspace/file_marker_assembler.dart';
import 'context_image.dart';

/// One AI stage: instructions plus output schema. Providers are dumb
/// executors; every capability is just a new part.
abstract class StructuredCallPart {
  /// The system instructions of the stage.
  String get systemInstructions;

  /// The output properties (the root schema is built from them).
  List<JsonProperty> get properties;

  /// JSON-schema name (OpenAI strict mode); harmless for other providers.
  String get outputName;

  /// Short description of the output object (OpenAI strict mode).
  String get outputDescription;
}

/// A project file attached to a call in the file-marker format.
class FileAttachment {
  /// Project-relative path.
  final String path;

  /// Full file content.
  final String content;

  /// True when the model must not output changes to this file.
  final bool readOnly;

  /// Creates a file attachment.
  const FileAttachment({required this.path, required this.content, this.readOnly = false});

  /// Renders this file as one marker block (see FileMarkerAssembler).
  String toMarkerText() => FileMarkerAssembler.fileBlock(path, content, readOnly: readOnly);
}

/// Everything one structured call needs, provider-agnostic.
class StructuredRequest {
  /// The stage part (instructions + schema).
  final StructuredCallPart part;

  /// The input text of the user turn.
  final String input;

  /// Provider model id.
  final String model;

  /// Output token budget; 0 = provider default.
  final int maxTokens;

  /// Context images.
  final List<ContextImage> images;

  /// Attached project files.
  final List<FileAttachment> files;

  /// Extra textual context sections.
  final List<String> contextSections;

  /// Optional reasoning effort hint for providers that support it.
  final String? reasoningEffort;

  /// Extra provider request parameters merged into the payload last; null = payload unchanged.
  ///
  /// Only the OpenAI-compatible provider merges it (reserved keys such as
  /// model, messages, stream, tools, tool_choice, response_format and
  /// max_tokens are skipped). Claude, Gemini and the OpenAI Responses provider
  /// ignore it in this version.
  final Map<String, Object?>? extraBody;

  /// Creates a structured request.
  const StructuredRequest({
    required this.part,
    required this.input,
    required this.model,
    this.maxTokens = 0,
    this.images = const [],
    this.files = const [],
    this.contextSections = const [],
    this.reasoningEffort,
    this.extraBody,
  });
}

/// The outcome of one structured call.
class StructuredResult {
  /// The decoded output JSON object.
  final Map<String, dynamic> json;

  /// Token/duration accounting.
  final CallUsage usage;

  /// The raw provider response body.
  final String rawResponse;

  /// The provider that executed the call.
  final String providerId;

  /// Creates a structured result.
  const StructuredResult({
    required this.json,
    required this.usage,
    required this.rawResponse,
    required this.providerId,
  });
}
