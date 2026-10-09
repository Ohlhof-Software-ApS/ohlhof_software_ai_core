import '../call/structured_call.dart';

/// The Shaper Claude/Lyceum file-marker format, byte for byte.
class FileMarkerAssembler {
  FileMarkerAssembler._();

  /// One file block, with the read-only note when [readOnly].
  static String fileBlock(String path, String content, {bool readOnly = false}) {
    final note = readOnly ? '### USER NOTE: THIS FILE $path IS READ ONLY! DO NOT OUTPUT CHANGES TO IT. ###\n\n' : '';
    return '###BEGINNING OF NEW FILE ### $note### file name: $path ###\n\n ### file content: ###\n\n$content ### END OF FILE ###';
  }

  /// All [files] as blocks, separated by a blank line.
  static String snapshot(List<FileAttachment> files) => files.map((f) => f.toMarkerText()).join('\n\n');
}
