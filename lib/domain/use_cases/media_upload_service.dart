import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';

import '../../utils/enums/app_file_from.dart';
import '../../utils/enums/media_type.dart';
import '../../utils/enums/media_upload_destination.dart';
import '../../utils/platform/core_io.dart';

abstract class MediaUploadService {

  /// Maximum number of images allowed in a single post album.
  static const int maxPostAlbumImages = 10;

  Future<File> pickMedia({MediaType type = MediaType.media});
  Future<File> pickMultipleMedia({MediaType type = MediaType.media});

  Future<void> handleMedia(File file);
  Future<void> handleImage({AppFileFrom appFileFrom = AppFileFrom.gallery,
    MediaUploadDestination uploadDestination = MediaUploadDestination.post, File? imageFile,
    double ratioX = 1, double ratioY = 1, bool crop = true, BuildContext? context});
  Future<void> handleVideo({AppFileFrom appFileFrom = AppFileFrom.gallery, File? videoFile});

  Future<String?> uploadFile(MediaUploadDestination uploadDestination);
  Future<String> uploadThumbnail();
  Future<void> deleteFileFromUrl(String fileUrl);

  File getMediaFile();
  void setMediaFile(File file);

  String getMediaId();
  Future<void> setProcessedVideo(File videoFile);

  void clearMedia();

  bool mediaFileExists();

  String getReleaseFilePath();
  List<File> get releaseFiles;
  String get mediaUrl;
  MediaType get mediaType;

  /// Bytes del archivo seleccionado — usado en web donde dart:io File no funciona.
  /// Retorna null en mobile (que usa File nativo).
  Uint8List? get mediaBytes;

  /// Bytes de un archivo de release específico por índice.
  /// Usado en web para subir tracks individuales de un álbum.
  Uint8List? getReleaseFileBytes(int index);

  /// Nombre del archivo de release por índice.
  String getReleaseFileName(int index);

  /// Add release file bytes from external source (web modal).
  void addWebReleaseFileBytes(String fileName, Uint8List bytes) {}

  /// Reemplaza los bytes del media seleccionado (usado después de crop en web).
  void setMediaBytes(Uint8List bytes) {}

  /// Staged image files for multi-photo post albums (mobile/IO).
  List<File> get postGalleryFiles => const [];

  /// Staged image byte buffers for multi-photo post albums (web).
  List<Uint8List> get postGalleryBytes => const [];

  /// Staged file names matching [postGalleryBytes] (web).
  List<String> get postGalleryFileNames => const [];

  /// Number of staged images in the current post album across mobile & web.
  int get postGalleryCount =>
      postGalleryBytes.isNotEmpty ? postGalleryBytes.length : postGalleryFiles.length;

  /// Whether the staged post contains multiple gallery images.
  bool get isPostAlbum => postGalleryCount > 1;

  /// Replace staged album image files (mobile/IO).
  void setPostGalleryFiles(List<File> files) {}

  /// Append a staged image buffer to the post album (web).
  void addPostGalleryWebImage(String fileName, Uint8List bytes) {}

  /// Update one staged album image by index (after cropping/editing).
  void updatePostGalleryImageAt(
    int index, {
    File? file,
    Uint8List? bytes,
    String? fileName,
  }) {}

  /// Remove one staged album image by index.
  void removePostGalleryImageAt(int index) {}

  /// Reorder staged album images.
  void reorderPostGalleryImages(int oldIndex, int newIndex) {}

  /// Clear all staged album images without resetting non-album state unless needed.
  void clearPostGallery() {}

  /// Upload all staged post gallery images and return their public download URLs.
  Future<List<String>> uploadPostGalleryFiles(
    MediaUploadDestination uploadDestination,
  ) async =>
      const [];

}
