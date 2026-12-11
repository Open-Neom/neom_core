import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sint/sint.dart';
import 'package:sint_sentinel/sint_sentinel_core.dart';

import 'app_properties.dart';
import 'cloud_properties.dart';
import 'data/firestore/app_info_firestore.dart';
import 'data/implementations/app_hive_controller.dart';
import 'domain/model/app_info.dart';
import 'domain/model/item_list.dart';
import 'domain/use_cases/login_service.dart';
import 'domain/use_cases/user_service.dart';
import 'utils/enums/app_in_use.dart';
import 'utils/enums/auth_status.dart';
import 'utils/enums/itemlist_type.dart';
import 'utils/neom_error_logger.dart';
import 'utils/neom_logger.dart';

class AppConfig {

  static final logger = neomLogger;

  static final AppConfig _instance = AppConfig._internal();
  static AppConfig get instance => _instance;
  AppConfig._internal();

  bool _isInitialized = false;

  final AppProperties appProperties = AppProperties();

  AppInUse appInUse = AppInUse.o;
  String appVersion = '';
  int buildNumber = 0;

  AppInfo appInfo = AppInfo();
  String lastStableVersion = '';
  int lastStableBuild = 0;

  AuthStatus authStatus = AuthStatus.notDetermined;
  bool isGuestMode = true;
  bool isAdminMode = false;

  /// True ONLY when the active host application is **Admineom** (`AppInUse.a`).
  ///
  /// Admineom binds [appInUse] to the managed tenant's brand (e.g. `AppInUse.e`
  /// on `admin.emxi.org`) so theme colors, ERP context, and copy match the
  /// managed product. Shared modules inspect [isAdminConsoleHost] to decide
  /// whether admin actions navigate locally (inside Admineom) or launch
  /// Admineom via cross-subdomain SSO (from consumer apps like EMXI, Gigmeout,
  /// or Cyberneom).
  bool isAdminConsoleHost = false;

  /// Canonical ERP / POS tenant identifier for the active application or BYOF
  /// company.
  ///
  /// Preserves 100% backward compatibility with EMXI (`'emxi_lecturas'`) and
  /// Gigmeout (`'gigmeout'`), while honoring `AppProperties.getHubName()` for
  /// every other Open Neom brand and external BYOF company onboarded into
  /// Admineom (so ERP, POS, requisitions, and analytics stay cleanly scoped).
  String get currentErpId {
    switch (appInUse) {
      case AppInUse.e:
      case AppInUse.o:
        return 'emxi_lecturas';
      case AppInUse.g:
        return 'gigmeout';
      default:
        try {
          final hub = AppProperties.getHubName().trim().toLowerCase();
          if (hub.isNotEmpty) return hub;
        } catch (_) {}
        return '${appInUse.name}_erp';
    }
  }

  /// Whether the current client may persist user-attributed activity.
  ///
  /// Guest mode is intentionally read-only. Requiring a loaded user as well
  /// prevents the login/onboarding transition from writing analytics before
  /// an account exists, even if guest mode has already been dismissed.
  bool get canPersistUserActivity {
    if (isGuestMode ||
        !Sint.isRegistered<LoginService>() ||
        !Sint.isRegistered<UserService>()) {
      return false;
    }

    try {
      final login = Sint.find<LoginService>();
      return login.getAuthStatus() == AuthStatus.loggedIn &&
          login.fbaUser != null &&
          Sint.find<UserService>().user.id.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------------
  // Itzli launch gates
  // ------------------------------------------------------------------
  // showBetaFeatures : master switch global. Con `false` ocultamos en
  //   producción funciones que aún no tienen el pulido de lanzamiento
  //   (InterComm, Booking, VST, DAW, etc.).
  // hasEarlyAccess   : habilita el concepto de "early access" a nivel
  //   de app. Cuando es `true`, las funciones marcadas como earlyAccess
  //   se muestran a usuarios con el nivel de suscripción suficiente
  //   (ver SubscriptionResolver.hasEarlyAccess). Cuando es `false`,
  //   quedan completamente ocultas para todos, útil como kill switch.
  // ------------------------------------------------------------------
  bool showBetaFeatures = false;
  bool hasEarlyAccess = true;

  Map<String, Itemlist> releaseItemlists = {};
  ItemlistType defaultItemlistType = ItemlistType.playlist;

  // Release upload modal is now handled via ReleaseUploadService.showUploadModal()

  // Cross-Promo Properties
  List<AppInUse> promoSources = [];
  int timelinePromoFrequency = 10;
  Map<AppInUse, String> promoEndpoints = {};

  bool appInfoLoaded = false;
  final List<void Function(AppInfo)> _appInfoListeners = [];

  void addAppInfoListener(void Function(AppInfo) listener) {
    if (!_appInfoListeners.contains(listener)) {
      _appInfoListeners.add(listener);
    }
    if (appInfoLoaded) {
      listener(appInfo);
    }
  }

  void removeAppInfoListener(void Function(AppInfo) listener) {
    _appInfoListeners.remove(listener);
  }


  /// Inicialización manual para controlar mejor el ciclo de vida

  Future<void> initialize({
    required AppInUse app,
  }) async {
    logger.t("AppConfig Initialization");

    if (_isInitialized) return;
    _isInitialized = true;

    try {
      appInUse = app;
      CloudProperties.appInUse = app;
      NeomErrorLogger.appInUseName = app.name;
      if (!SintSentinel.isInitialized) {
        unawaited(
          SintSentinel.init(
            config: kDebugMode
                ? SentinelConfig.development()
                : SentinelConfig.ecosystem(),
          ),
        );
      }
      _initCrashlytics();
      _initFirestoreSettings();
      // _getAppInfo() does a Firestore round-trip and is only used by
      // selectRootPage() to detect outdated client builds — it does NOT
      // need to block the first frame. Fire it in the background so the
      // splash can show immediately; selectRootPage() falls through to
      // the home page if the data has not arrived yet.
      unawaited(_getAppInfo());
      await _loadPackageInfo();
      NeomErrorLogger.appVersion = appVersion;
      if (app == AppInUse.e) {
        defaultItemlistType = ItemlistType.readlist;
      }
    } catch (e) {
      logger.e(e.toString());
    }
  }

  void _initFirestoreSettings() {
    try {
      if (Firebase.apps.isNotEmpty) {
        FirebaseFirestore.instance.settings = const Settings(
          persistenceEnabled: true,
          cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
          webPersistentTabManager: WebPersistentMultipleTabManager(),
        );
        logger.d("Firestore offline persistence & multi-tab web cache enabled");
      }
    } catch (e) {
      logger.d("Firestore settings already configured or skipped: $e");
    }
  }

  void _initCrashlytics() {
    try {
      if (Firebase.apps.isEmpty || kIsWeb) return;

      FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;

      PlatformDispatcher.instance.onError = (error, stack) {
        FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
        return true;
      };

      FirebaseCrashlytics.instance.setCustomKey('app', appInUse.name);
      logger.d("Crashlytics initialized for ${appInUse.name}");
    } catch (e) {
      logger.w("Crashlytics init skipped: $e");
    }
  }

  Future<void> _getAppInfo() async {
    AppConfig.logger.d("Retrieving App Info from Firestore...");
    if(appInfo.version.isNotEmpty) {
      AppConfig.logger.d("AppInfo already loaded: ${appInfo.toString()}}");
      return;
    } else if(Firebase.apps.isNotEmpty) {
      AppConfig.logger.d("Firebase initialized, retrieving app info...");
      appInfo = await AppInfoFirestore().retrieve();
      lastStableVersion = appInfo.version;
      lastStableBuild = appInfo.build;
      appInfoLoaded = true;
      AppConfig.logger.d(appInfo.toString());
      for (final listener in List<void Function(AppInfo)>.from(_appInfoListeners)) {
        try {
          listener(appInfo);
        } catch (e) {
          logger.w("AppInfo listener error: $e");
        }
      }
    } else {
      AppConfig.logger.w("Firebase not initialized, cannot retrieve app info.");
      lastStableVersion = "0.0.0";
      lastStableBuild = 0;
    }

  }

  Future<void> _loadPackageInfo() async {
    try {
      AppConfig.logger.d("Loading Package Info...");
      PackageInfo info = await PackageInfo.fromPlatform();
      appVersion = info.version;
      buildNumber = int.tryParse(info.buildNumber) ?? 0;

      logger.d("App Version: $appVersion (Build: $buildNumber)");
    } catch (e) {
      logger.w("Failed to load PackageInfo: $e");
    }
  }

  Widget selectRootPage({required Widget rootPage, required  Widget? homePage,
    required  Widget splashPage, required  previousVersionPage, required  Widget onGoingPage}) {

    if(!Sint.isRegistered<LoginService>() || !Sint.isRegistered<UserService>()) {
      return rootPage;
    }

    final loginServiceImpl = Sint.find<LoginService>();

    authStatus = loginServiceImpl.getAuthStatus();
    if(authStatus == AuthStatus.waiting || authStatus == AuthStatus.notDetermined) {
      return splashPage;
    } else if (!kIsWeb && buildNumber > 0 && lastStableBuild > buildNumber) {
      rootPage = previousVersionPage;
    } else if(AppHiveController().firstTime) {
      rootPage = onGoingPage;
      AppHiveController().setFirstTime(false);
    } else if(authStatus == AuthStatus.loggingIn) {
      rootPage = splashPage;
    } else if (homePage != null
        && (authStatus == AuthStatus.loggedIn || isGuestMode)) {
      rootPage = homePage;
    }

    return rootPage;
  }

  Future<void> setPromoSources({
    List<AppInUse> promoSources = const [],
    int timelinePromoFrequency = 5,
  }) async {
    logger.t("Setting Promo Sources");

    this.promoSources = promoSources;
    this.timelinePromoFrequency = timelinePromoFrequency;

    try {
      for (var appInUse in promoSources) {
        promoEndpoints[appInUse] = AppProperties.getAppSourceUrl(appInUse);
      }
    } catch (e) {
      logger.e(e.toString());
    }
  }

}
