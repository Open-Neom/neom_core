import 'dart:async';
import 'dart:ui';

import 'package:enum_to_string/enum_to_string.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_ce_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sint/sint.dart';

import '../../domain/model/app_release_item.dart';
import '../../domain/model/item_list.dart';
import '../../domain/use_cases/app_hive_service.dart';
import '../../domain/use_cases/user_service.dart';
import '../../utils/catalog_cache_policy.dart';
import '../../utils/constants/app_hive_constants.dart';
import '../../utils/constants/core_constants.dart';
import '../../utils/enums/app_hive_box.dart';
import '../../utils/enums/app_locale.dart';
import '../../utils/neom_error_logger.dart';
import '../../utils/neom_logger.dart';
import '../../utils/platform/core_io.dart';

class AppHiveController implements AppHiveService {
  static final RegExp _safeHiveBoxNamePattern = RegExp(
    r'^[A-Za-z0-9_-]{1,64}$',
  );
  static final RegExp _windowsReservedStemPattern = RegExp(
    r'^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$',
    caseSensitive: false,
  );
  static final RegExp _unsafeCacheKeyChars = RegExp(
    r'[\x00-\x1F\x7F-\x9F/\\:\u0085\u061C\u200B-\u200F\u2028-\u202E\u2060\u2066-\u2069\uFEFF]',
  );

  @visibleForTesting
  static bool isSafeHiveBoxName(String raw) {
    if (!_safeHiveBoxNamePattern.hasMatch(raw)) return false;
    final lower = raw.toLowerCase();
    if (lower == 'constructor' ||
        lower == 'prototype' ||
        lower == '__proto__' ||
        (raw.startsWith('__') && raw.endsWith('__'))) {
      return false;
    }
    return !_windowsReservedStemPattern.hasMatch(raw);
  }

  @visibleForTesting
  static bool isSafeCacheKey(String raw) {
    if (raw.isEmpty || raw.length > 200 || raw.trim() != raw) return false;
    if (raw == '.' || raw == '..' || raw.contains('..')) return false;
    final lower = raw.toLowerCase();
    if (lower == 'constructor' ||
        lower == 'prototype' ||
        lower == '__proto__' ||
        lower.contains('%00') ||
        lower.contains('%2e') ||
        lower.contains('%2f') ||
        lower.contains('%5c') ||
        (raw.startsWith('__') && raw.endsWith('__'))) {
      return false;
    }
    return !_unsafeCacheKeyChars.hasMatch(raw);
  }

  static final RegExp _androidUserRootBoundary = RegExp(
    r'^/(?:data/user(?:_de)?|storage/emulated)/\d+$',
  );

  /// OS-managed root/mount prefixes that are commonly system symlinks or
  /// SELinux-restricted directories (e.g., `/data/user/0` -> `/data/data` on
  /// Android, `/var` -> `/private/var` on macOS/iOS).
  static const Set<String> _osRootBoundaries = <String>{
    '/',
    '/tmp',
    '/var',
    '/etc',
    '/private/tmp',
    '/private/var',
    '/data/user/0',
    '/data/user',
    '/data/user_de/0',
    '/data/user_de',
    '/data/data',
    '/data',
    '/sdcard',
    '/storage/self/primary',
    '/storage/self',
    '/storage/emulated/0',
    '/storage/emulated',
    '/storage',
    '/mnt',
    '/mnt/sdcard',
  };

  static bool _isOsRootBoundary(String normalizedPath) =>
      _osRootBoundaries.contains(normalizedPath) ||
      _androidUserRootBoundary.hasMatch(normalizedPath);

  @visibleForTesting
  static bool hasSymlinkAncestor(
    String targetPath, {
    String? trustedRoot,
    @visibleForTesting FileSystemEntityType Function(String path)? typeProbe,
  }) {
    if (kIsWeb || targetPath.isEmpty) return false;
    final normalized = targetPath.replaceAll('\\', '/');
    final probe = typeProbe ??
        ((String path) => FileSystemEntity.typeSync(path, followLinks: false));

    if (trustedRoot != null) {
      if (trustedRoot.isEmpty || trustedRoot.contains('\x00')) return true;
      var root = trustedRoot.replaceAll('\\', '/');
      while (root.length > 1 && root.endsWith('/')) {
        if (root.length == 3 && root[1] == ':') break;
        root = root.substring(0, root.length - 1);
      }
      final rootPrefix = root.endsWith('/') ? root : '$root/';
      if (!normalized.startsWith(rootPrefix)) {
        return true;
      }
      final relative = normalized.substring(rootPrefix.length);
      if (relative.isEmpty) return false;
      final relSegments = relative.split('/');
      if (relSegments.any((seg) => seg == '..')) return true;
      var current = root;
      for (var i = 0; i < relSegments.length - 1; i++) {
        final seg = relSegments[i];
        if (seg.isEmpty) continue;
        current = current.endsWith('/') ? '$current$seg' : '$current/$seg';
        if (probe(current) == FileSystemEntityType.link) {
          return true;
        }
      }
      return false;
    }

    final segments = normalized.split('/');
    final bool isAbs = normalized.startsWith('/');
    final ancestors = <String>[];
    var current = isAbs ? '' : '.';
    for (var i = 0; i < segments.length - 1; i++) {
      final seg = segments[i];
      if (seg.isEmpty) continue;
      current = isAbs ? '$current/$seg' : (current == '.' ? seg : '$current/$seg');
      ancestors.add(current);
    }
    for (var i = ancestors.length - 1; i >= 0; i--) {
      final anc = ancestors[i];
      if (_isOsRootBoundary(anc)) {
        break;
      }
      if (probe(anc) == FileSystemEntityType.link) {
        return true;
      }
    }
    return false;
  }

  static Future<void> _deleteRegularFileIfSafe(String filePath) async {
    if (kIsWeb || filePath.isEmpty) return;
    try {
      if (hasSymlinkAncestor(filePath)) return;
      if (FileSystemEntity.typeSync(filePath, followLinks: false) ==
          FileSystemEntityType.file) {
        await File(filePath).delete();
      }
    } catch (_) {}
  }

  static final AppHiveController _instance = AppHiveController._internal();

  factory AppHiveController() {
    _instance.init();
    return _instance;
  }

  AppHiveController._internal() : _boxLoader = null;

  @visibleForTesting
  AppHiveController.withBoxLoader(Future<Box> Function(String) boxLoader)
      : _boxLoader = boxLoader;

  final Future<Box> Function(String)? _boxLoader;

  bool _isInitialized = false;

  UserService get userServiceImpl => Sint.find<UserService>();
  bool firstTime = false;
  int lastNotificationCheckDate = 0;

  //SEARCH Cache
  List searchedList = [];
  List searchQueries = [];

  //RELEASES CACHE
  Map<String, AppReleaseItem> mainItems = {};
  Map<String, AppReleaseItem> secondaryItems = {};
  Map<String, Itemlist> releaseItemlists = {};
  String _releaseLastUpdate = '';
  bool _bypassReleaseCatalogCache = false;
  String directoryLastUpdate = '';

  @override
  Future<void> init() async {
    if (_isInitialized) return;
    _isInitialized = true;

    neomLogger.t('AppHive Controller Initialization');

    try {
      // await Hive.initFlutter();
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'init');
    }
  }



  @override
  Future<Box> getBox(String boxName, {bool limit = false}) async {
    if (!isSafeHiveBoxName(boxName)) {
      throw ArgumentError.value(boxName, 'boxName', 'Unsafe Hive box name');
    }
    final loader = _boxLoader;
    if (loader != null) return loader(boxName);
    return Hive.isBoxOpen(boxName) ? Hive.box(boxName) : await openHiveBox(boxName, limit: limit);
  }

  @override
  Future<Box> openHiveBox(String boxName, {bool limit = false}) async {
    if (!isSafeHiveBoxName(boxName)) {
      throw ArgumentError.value(boxName, 'boxName', 'Unsafe Hive box name');
    }
    neomLogger.t('openHiveBox $boxName');
    final box = await Hive.openBox(boxName).onError((error, stackTrace) async {
      neomLogger.e('Failed to open $boxName Box');
      if (!kIsWeb) {
        final dir = await getApplicationDocumentsDirectory();
        final dirPath = dir.path;
        await _deleteRegularFileIfSafe('$dirPath/$boxName.hive');
        await _deleteRegularFileIfSafe('$dirPath/$boxName.lock');
      }
      await Hive.openBox(boxName);
      throw 'Failed to open $boxName Box\nError: $error';
    });

    if (limit && box.length > 500) {
      neomLogger.w("Box $boxName would be cleared as it exceeded the limit");
      box.clear();
    }

    return box;
  }

  @override
  Future<void> clearBox(String boxName) async {
    Box box = await getBox(boxName);
    box.clear();
  }

  @override
  Future<void> fetchProfileInfo() async {
    neomLogger.d('fetchProfileInfo');

    final profileBox = await getBox(AppHiveBox.profile.name);
    userServiceImpl.user.id = profileBox.get(AppHiveConstants.userId, defaultValue: '');
    userServiceImpl.user.name = profileBox.get(AppHiveConstants.username, defaultValue: '');
    userServiceImpl.profile.id = profileBox.get(AppHiveConstants.profileId, defaultValue: '');
    userServiceImpl.profile.aboutMe = profileBox.get(AppHiveConstants.aboutMe, defaultValue: '');
    userServiceImpl.profile.photoUrl = profileBox.get(AppHiveConstants.photoUrl, defaultValue: '');
    firstTime = profileBox.get(AppHiveConstants.firstTime, defaultValue: false);
    lastNotificationCheckDate = profileBox.get(AppHiveConstants.lastNotificationCheckDate, defaultValue: 0);

    await userServiceImpl.getProfiles();

    final savedLocale = profileBox.get(AppHiveConstants.appLocale, defaultValue: 'spanish');
    if(savedLocale is String && savedLocale.isNotEmpty) {
      setLocale(
        EnumToString.fromString(AppLocale.values, savedLocale) ??
            AppLocale.spanish,
      );
    } else {
      AppLocale appLocale = AppLocale.spanish;

      switch(Sint.locale?.languageCode ?? "") {
        case CoreConstants.en:
          appLocale = AppLocale.english;
          break;
        case CoreConstants.es:
          appLocale = AppLocale.spanish;
          break;
        case CoreConstants.fr:
          appLocale = AppLocale.french;
          break;
        case CoreConstants.de:
          appLocale = AppLocale.deutsch;
          break;
        default:
          break;
      }

      setLocale(appLocale);
      updateLocale(appLocale);
    }

  }

  @override
  Future<void> writeProfileInfo({bool overwrite = false, bool throwOnError = false}) async {
    neomLogger.d('writeProfileInfo');
    try {
      final service = userServiceImpl;
      final user = service.user;
      final profile = service.profile;
      final sourceUserId = user.id;
      final sourceProfileId = profile.id;
      // Read scalar values once. The account/profile models are mutable and a
      // different session may be published while opening the local box.
      final snapshot = Map<String, dynamic>.unmodifiable({
        AppHiveConstants.userId: sourceUserId,
        AppHiveConstants.username: user.name,
        AppHiveConstants.profileId: sourceProfileId,
        AppHiveConstants.photoUrl: user.photoUrl,
        AppHiveConstants.firstTime: false,
      });
      final box = await getBox(AppHiveBox.profile.name);
      final currentService = userServiceImpl;
      if (!identical(currentService, service) ||
          !identical(currentService.user, user) ||
          !identical(currentService.profile, profile) ||
          currentService.user.id != sourceUserId ||
          currentService.profile.id != sourceProfileId) {
        return;
      }

      String userId = box.get(AppHiveConstants.userId, defaultValue: '');

      if(userId.isEmpty || overwrite) {
        // No awaits between the identity check and submitting this single
        // snapshot. Do not mix fields from a session that changes mid-write.
        await box.putAll(snapshot);
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'writeProfileInfo');
      if (throwOnError) rethrow;
    }

  }

  @override
  Future<void> fetchCachedData() => fetchCachedDataForSession(
    hasAuthenticatedSession: true,
  );

  Future<void> fetchCachedDataForSession({
    required bool hasAuthenticatedSession,
  }) async {
    neomLogger.d('fetchCachedData');
    final bypassPersistentCache = CatalogCachePolicy.forCurrentSession(
      hasAuthenticatedSession: hasAuthenticatedSession,
    );
    _bypassReleaseCatalogCache = bypassPersistentCache;

    if (bypassPersistentCache) {
      // Do not clear the shared box. In particular, the releases box also
      // contains upload drafts that must survive guest/emulator sessions.
      mainItems = {};
      secondaryItems = {};
      releaseItemlists = {};
      releaseLastUpdate = '';
    } else {
      final releasesBox = await getBox(AppHiveBox.releases.name);

      mainItems = await compute<Map<String, dynamic>, Map<String, AppReleaseItem>>(
        _mapToReleaseItem,
        Map<String, dynamic>.from(
          releasesBox.get(AppHiveConstants.mainItems) ?? {},
        ),
      );

      secondaryItems =
          await compute<Map<String, dynamic>, Map<String, AppReleaseItem>>(
        _mapToReleaseItem,
        Map<String, dynamic>.from(
          releasesBox.get(AppHiveConstants.secondaryItems) ?? {},
        ),
      );

      final rawReleaseItemLists =
          releasesBox.get(AppHiveConstants.releaseItemLists)
              as Map<dynamic, dynamic>?;
      releaseItemlists = rawReleaseItemLists?.map(
        (key, value) => MapEntry(key, Itemlist.fromJSON(value)),
      ) ?? {};

      final rawReleaseLastUpdate =
          releasesBox.get(AppHiveConstants.lastUpdate) as String?;
      releaseLastUpdate = rawReleaseLastUpdate ?? '';
    }

    final directoryBox = await getBox(AppHiveBox.directory.name);
    final rawDirectoryLastUpdate = directoryBox.get(AppHiveConstants.lastUpdate) as String?;
    directoryLastUpdate = rawDirectoryLastUpdate ?? '';

  }

  Map<String, AppReleaseItem> _mapToReleaseItem(Map<dynamic, dynamic> rawItems) {
    return rawItems.map((key, value) => MapEntry(key.toString(), AppReleaseItem.fromJSON(value)));
  }

  @override
  Future<void> fetchSettingsData() async {
    neomLogger.d('fetchSettingsData');
    final settingsBox = await getBox(AppHiveBox.settings.name);
    searchQueries = settingsBox.get(AppHiveConstants.searchQueries, defaultValue: []) as List;
  }

  @override
  Future<void> setSearchQueries(List searchQueries) async {
    neomLogger.d('setSearchQueries');
    final settingsBox = await getBox(AppHiveBox.settings.name);
    await settingsBox.put(AppHiveConstants.searchQueries, searchQueries);
  }

  @override
  Future<void> addQuery(String query) async {
    try {
      final settingsBox = await getBox(AppHiveBox.settings.name);
      query = query.trim();
      List searchQueries = settingsBox.get(AppHiveConstants.search, defaultValue: [],) as List;
      final idx = searchQueries.indexOf(query);
      if (idx != -1) searchQueries.removeAt(idx);
      searchQueries.insert(0, query);
      if (searchQueries.length > 10) searchQueries = searchQueries.sublist(0, 10);
      await settingsBox.put(AppHiveConstants.search, searchQueries);
    } catch(e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'addQuery');
    }
  }

  @override
  Future<void> saveMainItem(AppReleaseItem item) async {
    mainItems[item.id] = item;
    final releaseBox = await getBox(AppHiveBox.releases.name);
    await releaseBox.put(AppHiveConstants.mainItems, mainItems);
    // await releaseBox.close();

  }

  @override
  Future<File?> getCachedPdf(String id) async {
    if (kIsWeb || !isSafeCacheKey(id)) return null;
    final pdfCacheBox = await getBox(AppHiveBox.pdfCache.name);
    final Object? rawPath = pdfCacheBox.get(id);
    if (rawPath is! String || rawPath.isEmpty || rawPath.length > 4096) {
      return null;
    }
    if (rawPath.contains('\x00') ||
        RegExp(r'(?:^|[/\\])\.\.(?:[/\\]|$)').hasMatch(rawPath) ||
        (rawPath.indexOf(':') > 1)) {
      return null;
    }
    if (hasSymlinkAncestor(rawPath)) return null;
    if (FileSystemEntity.typeSync(rawPath, followLinks: false) ==
        FileSystemEntityType.file) {
      return File(rawPath);
    }
    return null;
  }

  @override
  Future<void> cachePdf(String id, File file) async {
    if (kIsWeb || !isSafeCacheKey(id)) return;
    final path = file.path;
    if (path.isEmpty ||
        path.contains('\x00') ||
        RegExp(r'(?:^|[/\\])\.\.(?:[/\\]|$)').hasMatch(path) ||
        hasSymlinkAncestor(path) ||
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return;
    }
    final pdfCacheBox = await getBox(AppHiveBox.pdfCache.name);
    await pdfCacheBox.put(id, path);
  }

  @override
  Future<void> updateLocale(AppLocale appLocale) async {
    neomLogger.d("Setting locale preference to ${appLocale.name}");

    try {
      final profileBox = await getBox(AppHiveBox.profile.name);
      await profileBox.put(AppHiveConstants.appLocale, appLocale.name);
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'updateLocale');
    }

  }

  @override
  void setLocale(AppLocale appLocale) {
    neomLogger.d("Updating Sint locale to ${appLocale.name}");

    Locale locale = Sint.deviceLocale ?? const Locale('es');

    switch(appLocale) {
      case AppLocale.english:
        locale = const Locale('en');
        break;
      case AppLocale.spanish:
        locale = const Locale('es');
        break;
      case AppLocale.french:
        locale = const Locale('fr');
        break;
      case AppLocale.deutsch:
        locale = const Locale('de');
        break;
    }

    Sint.updateLocale(locale);
  }

  @override
  Future<void> setFirstTime(bool fTime) async {
    neomLogger.t("Setting firsTime to $firstTime");

    try {
      firstTime = fTime;
      final profileBox = await getBox(AppHiveBox.profile.name);
      await profileBox.put(AppHiveConstants.firstTime, fTime);
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'setFirstTime');
    }
  }

  @override
  Future<void> setLastNotificationCheckDate(int lastNotificationCheckDate) async {
    neomLogger.d("Setting last time notification were checked");

    try {
      final profileBox = await getBox(AppHiveBox.profile.name);
      await profileBox.put(AppHiveConstants.lastNotificationCheckDate, lastNotificationCheckDate);
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'setLastNotificationCheckDate');
    }
  }

  @override
  Future<void> setLastIndexPos({required int? lastIndex, required int lastPos}) async {
    neomLogger.d("Setting last time notification were checked");

    try {
      final playerBox = await getBox(AppHiveBox.player.name);
      await playerBox.put(AppHiveConstants.lastIndex, lastIndex);
      await playerBox.put(AppHiveConstants.lastPos, lastPos);
    } catch (e, st) {
      NeomErrorLogger.recordError(e, st, module: 'neom_core', operation: 'setLastIndexPos');
    }

  }

  @override
  String get releaseLastUpdate {
    if (_bypassReleaseCatalogCache) return '';

    if (_releaseLastUpdate.isEmpty && Hive.isBoxOpen(AppHiveBox.releases.name)) {
      try {
        final box = Hive.box(AppHiveBox.releases.name);
        _releaseLastUpdate = (box.get(AppHiveConstants.lastUpdate) as String?) ?? '';
      } catch (_) {}
    }
    return _releaseLastUpdate;
  }

  @override
  set releaseLastUpdate(String update) {
    _releaseLastUpdate = update;
  }

}
