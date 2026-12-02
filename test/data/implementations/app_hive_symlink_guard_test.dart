import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/data/implementations/app_hive_controller.dart';
import 'package:neom_core/utils/platform/core_io.dart' show FileSystemEntityType;

void main() {
  group('AppHiveController.hasSymlinkAncestor', () {
    test('allows Android /data/user/0 and iOS /var system symlink boundaries', () {
      FileSystemEntityType mobileProbe(String path) {
        if (path == '/data/user/0' ||
            path == '/data/user/10' ||
            path == '/var') {
          return FileSystemEntityType.link;
        }
        return FileSystemEntityType.directory;
      }

      const androidRoot = '/data/user/0/org.emxi.app/app_flutter';
      expect(
        AppHiveController.hasSymlinkAncestor(
          '$androidRoot/releaseItems_ARDE.pdf',
          typeProbe: mobileProbe,
        ),
        isFalse,
      );
      expect(
        AppHiveController.hasSymlinkAncestor(
          '$androidRoot/releases.hive',
          trustedRoot: androidRoot,
          typeProbe: mobileProbe,
        ),
        isFalse,
      );
      expect(
        AppHiveController.hasSymlinkAncestor(
          '/data/user/10/org.emxi.app/app_flutter/book.pdf',
          typeProbe: mobileProbe,
        ),
        isFalse,
      );
      expect(
        AppHiveController.hasSymlinkAncestor(
          '/var/mobile/Containers/Data/Application/UUID/Documents/book.pdf',
          typeProbe: mobileProbe,
        ),
        isFalse,
      );
    });

    test('still rejects untrusted symlink ancestors below OS boundaries or trustedRoot', () {
      const androidRoot = '/data/user/0/org.emxi.app/app_flutter';
      expect(
        AppHiveController.hasSymlinkAncestor(
          '$androidRoot/linked_dir/book.pdf',
          typeProbe: (p) => p == '$androidRoot/linked_dir'
              ? FileSystemEntityType.link
              : FileSystemEntityType.directory,
        ),
        isTrue,
      );
      expect(
        AppHiveController.hasSymlinkAncestor(
          '$androidRoot/linked_dir/book.pdf',
          trustedRoot: androidRoot,
          typeProbe: (p) => p == '$androidRoot/linked_dir'
              ? FileSystemEntityType.link
              : FileSystemEntityType.directory,
        ),
        isTrue,
      );
      expect(
        AppHiveController.hasSymlinkAncestor(
          '/data/user/0/other.app/book.pdf',
          trustedRoot: androidRoot,
          typeProbe: (_) => FileSystemEntityType.directory,
        ),
        isTrue,
      );
    });
  });
}
