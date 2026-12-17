import 'enums/app_media_type.dart';
import 'enums/media_type.dart';

/// Pure resolver for upload file naming and MIME metadata.
///
/// Previously every upload was stored with a hard-coded extension per
/// [MediaType] (an `.m4a` became `<id>.mp3`) and without any `contentType`,
/// so Firebase Storage served everything as `application/octet-stream` —
/// browsers downloaded instead of streaming and some players refused the
/// file. These helpers are pure and unit-testable; `AppUploadFirestore`
/// wires them into the upload calls.
class UploadMetadataResolver {

  static const Map<String, String> _mimeByExtension = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'heic': 'image/heic',
    'mp3': 'audio/mpeg',
    'm4a': 'audio/mp4',
    'aac': 'audio/aac',
    'wav': 'audio/wav',
    'ogg': 'audio/ogg',
    'oga': 'audio/ogg',
    'flac': 'audio/flac',
    'opus': 'audio/ogg',
    'mp4': 'video/mp4',
    'mov': 'video/quicktime',
    'webm': 'video/webm',
    'm4v': 'video/x-m4v',
    'pdf': 'application/pdf',
    'txt': 'text/plain',
    'csv': 'text/csv',
    'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls': 'application/vnd.ms-excel',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt': 'application/vnd.ms-powerpoint',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'zip': 'application/zip',
  };

  /// Historical default extension per [MediaType] (kept for storage-path
  /// backwards compatibility when the source file extension is unknown).
  static String defaultExtensionFor(MediaType mediaType) {
    switch (mediaType) {
      case MediaType.image:
        return '.jpg';
      case MediaType.video:
        return '.mp4';
      case MediaType.audio:
        return '.mp3';
      case MediaType.document:
        return '.pdf';
      case MediaType.media:
      case MediaType.unknown:
        return '';
    }
  }

  /// Extracts the extension (with dot, lower-cased) from [path] when it is a
  /// known media extension; returns null otherwise.
  static String? extensionFromPath(String path) {
    final dotIndex = path.lastIndexOf('.');
    if (dotIndex < 0 || dotIndex == path.length - 1) return null;
    final ext = path.substring(dotIndex + 1).toLowerCase();
    // Reject anything that does not look like a plain extension (e.g. paths
    // with query params or trailing slashes).
    if (ext.length > 5 || ext.contains('/') || ext.contains('?')) return null;
    return _mimeByExtension.containsKey(ext) ? '.$ext' : null;
  }

  /// Extension to store the file under: the real one from [filePath] when it
  /// is a known media type, otherwise the historical default for [mediaType].
  static String resolveExtension({String? filePath, required MediaType mediaType}) {
    if (filePath != null) {
      final fromPath = extensionFromPath(filePath);
      if (fromPath != null) return fromPath;
    }
    return defaultExtensionFor(mediaType);
  }

  /// Binary uploads have no source path. Sniffs PNG/GIF/WebP images and common
  /// audio/video containers (WAV, FLAC, OGG, M4A, WebM) so cloud players and
  /// browsers receive accurate extensions and MIME types while preserving
  /// legacy defaults for unknown bytes.
  static String resolveBytesExtension(List<int> bytes, MediaType mediaType) {
    if (mediaType == MediaType.image) {
      // GIF87a / GIF89a -> .gif (preserves animated GIFs!)
      if (bytes.length >= 6 &&
          bytes[0] == 0x47 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x38 &&
          (bytes[4] == 0x37 || bytes[4] == 0x39) &&
          bytes[5] == 0x61) {
        return '.gif';
      }
      // RIFF....WEBP -> .webp
      if (bytes.length >= 12 &&
          bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50) {
        return '.webp';
      }
      const png = [137, 80, 78, 71, 13, 10, 26, 10];
      if (bytes.length >= png.length) {
        var matches = true;
        for (var i = 0; i < png.length; i++) {
          if (bytes[i] != png[i]) matches = false;
        }
        if (matches) return '.png';
      }
    }
    if (mediaType == MediaType.audio && bytes.length >= 4) {
      // EBML (WebM / Matroska — Chrome/Edge/Firefox web voice recordings)
      if (bytes[0] == 0x1A &&
          bytes[1] == 0x45 &&
          bytes[2] == 0xDF &&
          bytes[3] == 0xA3) {
        return '.webm';
      }
    }
    if (mediaType == MediaType.video && bytes.length >= 4) {
      if (bytes[0] == 0x1A &&
          bytes[1] == 0x45 &&
          bytes[2] == 0xDF &&
          bytes[3] == 0xA3) {
        return '.webm';
      }
    }
    if (mediaType == MediaType.audio && bytes.length >= 12) {
      // RIFF....WAVE -> WAV
      if (bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x41 &&
          bytes[10] == 0x56 &&
          bytes[11] == 0x45) {
        return '.wav';
      }
      // fLaC -> FLAC
      if (bytes[0] == 0x66 &&
          bytes[1] == 0x4C &&
          bytes[2] == 0x61 &&
          bytes[3] == 0x43) {
        return '.flac';
      }
      // OggS -> OGG
      if (bytes[0] == 0x4F &&
          bytes[1] == 0x67 &&
          bytes[2] == 0x67 &&
          bytes[3] == 0x53) {
        return '.ogg';
      }
      // ....ftyp -> M4A / MP4 audio
      if (bytes[4] == 0x66 &&
          bytes[5] == 0x74 &&
          bytes[6] == 0x79 &&
          bytes[7] == 0x70) {
        return '.m4a';
      }
    }
    return defaultExtensionFor(mediaType);
  }

  /// MIME type for [extension] (with or without leading dot, any case).
  /// Falls back to `application/octet-stream` so metadata is never null.
  static String contentTypeForExtension(
    String extension, {
    MediaType? mediaType,
  }) {
    final ext = (extension.startsWith('.') ? extension.substring(1) : extension)
        .toLowerCase();
    if (ext == 'webm' && mediaType == MediaType.audio) {
      return 'audio/webm';
    }
    return _mimeByExtension[ext] ?? 'application/octet-stream';
  }

  /// MIME type for a release item of [type]. Non-file kinds (posts, polls,
  /// youtube references) also fall back to octet-stream.
  static String contentTypeForAppMediaType(AppMediaType type) =>
      contentTypeForExtension(type.value);
}
