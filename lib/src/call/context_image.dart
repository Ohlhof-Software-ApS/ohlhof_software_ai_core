/// A base64 image attached to a call as context, with a guiding description.
class ContextImage {
  /// Text that tells the model what the image is and how to use it.
  final String description;

  /// Base64 image data.
  final String base64;

  /// Declared mime type (may be wrong; strict providers sniff it).
  final String mimeType;

  /// Creates a context image.
  ContextImage({required this.description, required this.base64, this.mimeType = 'image/jpeg'});

  /// Returns a copy with the given fields replaced.
  ContextImage copyWith({String? description, String? base64, String? mimeType}) {
    return ContextImage(
      description: description ?? this.description,
      base64: base64 ?? this.base64,
      mimeType: mimeType ?? this.mimeType,
    );
  }
}
