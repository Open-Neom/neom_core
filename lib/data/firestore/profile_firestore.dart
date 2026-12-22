import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:geolocator/geolocator.dart';
import 'package:sint/sint.dart';

import '../../app_config.dart';
import '../../domain/model/app_profile.dart';
import '../../domain/model/app_user.dart';
import '../../domain/model/facility.dart';
import '../../domain/model/influence.dart';
import '../../domain/model/place.dart';
import '../../domain/model/post.dart';
import '../../domain/repository/chamber_repository.dart';
import '../../domain/repository/profile_directory_repository.dart';
import '../../utils/constants/core_constants.dart';
import '../../utils/core_utilities.dart';
import '../../utils/enums/app_in_use.dart';
import '../../utils/enums/event_action.dart';
import '../../utils/enums/facilitator_type.dart';
import '../../utils/enums/place_type.dart';
import '../../utils/enums/profile_type.dart';
import '../../utils/enums/request_type.dart';
import '../../utils/enums/usage_reason.dart';
import '../../utils/enums/verification_level.dart';
import '../../utils/neom_error_logger.dart';
import '../../utils/position_utilities.dart';
import '../../utils/profile_directory_policy.dart';
import 'constants/app_firestore_collection_constants.dart';
import 'constants/app_firestore_constants.dart';
import 'core_firestore_guard.dart';
import 'facility_firestore.dart';
import 'genre_firestore.dart';
import 'instrument_firestore.dart';
import 'itemlist_firestore.dart';
import 'mate_firestore.dart';
import 'place_firestore.dart';
import 'post_firestore.dart';
import 'public_catalog_read_policy.dart';

class ProfileFirestore implements ProfileDirectoryRepository {
  final FirebaseFirestore? _injectedFirestore;
  ProfileFirestore({FirebaseFirestore? firestore})
    : _injectedFirestore = firestore;
  FirebaseFirestore get _firestore =>
      _injectedFirestore ?? FirebaseFirestore.instance;
  CollectionReference<Map<String, dynamic>> get usersReference =>
      _firestore.collection(AppFirestoreCollectionConstants.users);
  Query<Map<String, dynamic>> get profileReference =>
      PublicCatalogReadPolicy.enabled
      ? PublicCatalogReadPolicy.query(
          PublicCatalogReadPolicy.collection(
            _firestore,
            AppFirestoreCollectionConstants.profiles,
          ),
        )
      : _firestore.collectionGroup(AppFirestoreCollectionConstants.profiles);

  List<QueryDocumentSnapshot> _profileDocuments = [];
  Map<dynamic, AppProfile> sortedProfiles = {};
  List<String> currentProfileIds = [];
  Map<String, AppProfile> profiles = <String, AppProfile>{};

  static Map<String, AppProfile> _cachedAllProfiles = {};
  static DateTime? _lastAllProfilesFetchTime;
  static Map<String, AppProfile> _cachedPublicProfiles = {};
  static DateTime? _lastPublicProfilesFetchTime;
  static const Duration _allProfilesCacheTtl = Duration(minutes: 10);
  static bool? _publicCacheUsesProjection;

  static void invalidateAllProfilesCache() {
    _cachedAllProfiles.clear();
    _lastAllProfilesFetchTime = null;
    _cachedPublicProfiles.clear();
    _lastPublicProfilesFetchTime = null;
  }

  AppProfile? _applyCurrentReadPolicy(AppProfile profile) {
    final isPublicReader =
        PublicCatalogReadPolicy.enabled ||
        !AppConfig.instance.canPersistUserActivity;
    if (!ProfileDirectoryPolicy.canList(
      profile,
      isPublicReader: isPublicReader,
    )) {
      return null;
    }

    return isPublicReader
        ? ProfileDirectoryPolicy.publicProjection(profile)
        : ProfileDirectoryPolicy.applyFieldRedactions(
            profile,
            isPublicReader: false,
          );
  }

  Future<AppProfile?> _retrievePublicProfile(String idOrSlug) async {
    if (idOrSlug.isEmpty || idOrSlug.contains('/')) return null;
    try {
      // A direct get for a slug-shaped, nonexistent document is denied by
      // resource-based rules. An empty, constrained public query is allowed
      // and lets vanity-URL resolution continue without touching legacy data.
      final snapshot = await CoreFirestoreGuard.guardRead(
        () => profileReference.where('id', isEqualTo: idOrSlug).limit(1).get(),
        tag: 'ProfileFirestore.retrievePublic',
      );
      if (snapshot.docs.isNotEmpty) {
        final doc = snapshot.docs.first;
        final profile = AppProfile.fromJSON(doc.data())..id = doc.id;
        return _applyCurrentReadPolicy(profile);
      }
      // Only the public collection is consulted, including vanity URLs.
      return await getBySlug(idOrSlug);
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrievePublicProfile',
      );
      return null;
    }
  }

  /// OPTIMIZED: Helper method to get a profile document reference by ID
  /// Uses the 'id' field stored in the document instead of FieldPath.documentId
  /// (collectionGroup queries don't support FieldPath.documentId with simple IDs)
  ///
  /// NOTE: Legacy fallback now uses limited scan instead of full collection scan
  Future<DocumentReference?> _getProfileDocumentReference(
    String profileId, {
    String? userId,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return null;
    // Validate profileId is not empty to avoid Firestore error
    if (profileId.isEmpty) {
      AppConfig.logger.w('Cannot get profile reference: profileId is empty');
      return null;
    }

    // Fast direct owner path: avoids collectionGroup permission/index issues
    // and works even for legacy profile documents without a stored `id` field.
    try {
      String? ownerUid = userId?.trim();
      if (ownerUid == null || ownerUid.isEmpty) {
        try {
          ownerUid = fb_auth.FirebaseAuth.instance.currentUser?.uid;
        } catch (_) {}
      }
      if (ownerUid != null && ownerUid.isNotEmpty) {
        final directRef = usersReference
            .doc(ownerUid)
            .collection(AppFirestoreCollectionConstants.profiles)
            .doc(profileId);
        final directSnap = await directRef.get();
        if (directSnap.exists) {
          return directRef;
        }
      }
    } catch (e) {
      AppConfig.logger.d(
        'Direct owner profile lookup skipped for $profileId: $e',
      );
    }

    try {
      // First try: Query by 'id' field (for profiles that have this field stored)
      final querySnapshot = await profileReference
          .where('id', isEqualTo: profileId)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        return querySnapshot.docs.first.reference;
      }

      // OPTIMIZED Fallback: Query by 'name' prefix to limit results instead of full scan
      // This assumes profileId format or searches limited recent profiles
      AppConfig.logger.w(
        'Profile $profileId not found by id field - legacy profile without id field stored',
      );

      // Try limited recent profiles only (avoid full collection scan)
      final limitedSnapshot = await profileReference
          .orderBy('createdTime', descending: true)
          .limit(100) // Only check last 100 profiles
          .get();

      for (var doc in limitedSnapshot.docs) {
        if (doc.id == profileId) {
          AppConfig.logger.d('Profile found in recent profiles: ${doc.id}');
          // Update the profile to store 'id' field for future queries
          await doc.reference.update({'id': profileId});
          return doc.reference;
        }
      }

      AppConfig.logger.w(
        'Profile $profileId not found - may be very old legacy profile',
      );
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: '_getProfileDocumentReference',
      );
    }
    return null;
  }

  /// OPTIMIZED: Helper method to update a single profile field
  Future<bool> _updateProfileField(
    String profileId,
    Map<String, dynamic> data, {
    String? userId,
  }) async {
    try {
      final docRef = await _getProfileDocumentReference(
        profileId,
        userId: userId,
      );
      if (docRef != null) {
        await docRef.update(data);
        return true;
      }
      AppConfig.logger.w('Profile $profileId not found for update');
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: '_updateProfileField',
      );
    }
    return false;
  }

  @override
  Future<String> insert(String userId, AppProfile profile) async {
    if (PublicCatalogReadPolicy.enabled) return '';
    AppConfig.logger.d("Inserting profile ${profile.id} to Firestore");
    String profileId = "";

    try {
      // 1. Creamos la referencia del documento VACÍO primero (esto genera el ID)
      DocumentReference documentReference = usersReference
          .doc(userId)
          .collection(AppFirestoreCollectionConstants.profiles)
          .doc(); // <- .doc() sin parámetros autogenera un ID

      // 2. Le inyectamos ese ID al objeto profile ANTES de guardarlo
      profile.id = documentReference.id;
      profileId = documentReference.id;

      // 2b. Generate slug from profile name if not already set
      if (profile.slug.isEmpty && profile.name.isNotEmpty) {
        profile.slug = AppProfile.generateSlug(profile.name);
      }

      // 3. Guardamos el perfil en Firestore (ahora el JSON SÍ incluye el campo 'id')
      await documentReference.set(profile.toJSON());

      // FIXED: Use for-loop with await instead of forEach with async (fire-and-forget)
      if (profile.instruments != null) {
        for (final entry in profile.instruments!.entries) {
          await InstrumentFirestore().addInstrument(
            profileId: profileId,
            instrumentId: entry.key,
          );
        }
      }

      if (profile.genres != null) {
        for (final entry in profile.genres!.entries) {
          await GenreFirestore().addGenre(
            profileId: profileId,
            genreId: entry.key,
          );
        }
      }

      if (profile.places != null) {
        for (final entry in profile.places!.entries) {
          await PlaceFirestore().addPlace(
            profileId: profileId,
            placeType: entry.value.type,
          );
        }
      }

      if (profile.facilities != null) {
        for (final entry in profile.facilities!.entries) {
          await FacilityFirestore().addFacility(
            profileId: profileId,
            facilityType: entry.value.type,
          );
        }
      }
    } catch (e, st) {
      // Never report a successful ID after a rejected write, and never delete
      // data as compensation for a failed or ambiguous network operation.
      profileId = '';
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'insert',
      );
    }

    return profileId;
  }

  @override
  Future<AppProfile> retrieve(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) {
      return await _retrievePublicProfile(profileId) ?? AppProfile();
    }
    AppConfig.logger.d("Retrieving Profile $profileId");
    AppProfile profile = AppProfile();

    // Validate profileId is not empty
    if (profileId.isEmpty) {
      AppConfig.logger.w('Cannot retrieve profile: profileId is empty');
      return profile;
    }

    try {
      // First try: Query by 'id' field via collectionGroup
      // (profiles live as subcollections under users/{email}/profiles/{profileId})
      final querySnapshot = await profileReference
          .where(AppFirestoreConstants.id, isEqualTo: profileId)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        final profileSnapshot = querySnapshot.docs.first;
        profile = AppProfile.fromJSON(profileSnapshot.data());
        profile.id = profileSnapshot.id;
        AppConfig.logger.d("Profile found by 'id' field: ${profile.name}");
        return _applyCurrentReadPolicy(profile) ?? AppProfile();
      }

      // Slug fallback
      final slugProfile = await getBySlug(profileId);
      if (slugProfile != null && slugProfile.id.isNotEmpty) {
        profile = slugProfile;
        AppConfig.logger.d("Profile found by 'slug' field: ${profile.name}");
        return profile;
      }

      // Fallback: Check recent profiles
      try {
        final recentProfilesSnapshot = await profileReference
            .orderBy(AppFirestoreConstants.createdTime, descending: true)
            .limit(100)
            .get();

        for (var doc in recentProfilesSnapshot.docs) {
          if (doc.id == profileId) {
            profile = AppProfile.fromJSON(doc.data());
            profile.id = doc.id;
            AppConfig.logger.d(
              "Profile found in recent profiles: ${profile.name}",
            );
            if (AppConfig.instance.canPersistUserActivity) {
              await doc.reference.update({'id': profileId});
            } else {
              AppConfig.logger.d(
                'Skipping legacy profile migration during guest read',
              );
            }
            break;
          }
        }
      } catch (_) {
        AppConfig.logger.w("Recent profiles fallback also failed");
      }

      if (profile.id.isEmpty) {
        AppConfig.logger.w("Profile $profileId not found");
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieve',
      );
      rethrow;
    }

    return _applyCurrentReadPolicy(profile) ?? AppProfile();
  }

  @override
  Future<AppProfile?> retrieveSimple(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) {
      return _retrievePublicProfile(profileId);
    }
    AppConfig.logger.d("Retrieving Profile $profileId");
    AppProfile? profile;

    // Validate profileId is not empty
    if (profileId.isEmpty) {
      AppConfig.logger.w('Cannot retrieve profile: profileId is empty');
      return null;
    }

    try {
      // OPTIMIZED: Query by 'id' field instead of FieldPath.documentId
      // (collectionGroup queries don't support FieldPath.documentId with simple IDs)
      final querySnapshot = await profileReference
          .where('id', isEqualTo: profileId)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        final profileDocument = querySnapshot.docs.first;
        profile = AppProfile.fromJSON(profileDocument.data());
        profile.id = profileDocument.id;
        AppConfig.logger.d("Profile ${profile.toString()}");
      } else {
        // Slug fallback: try resolving by slug field for web vanity URLs
        final slugProfile = await getBySlug(profileId);
        if (slugProfile != null && slugProfile.id.isNotEmpty) {
          AppConfig.logger.d(
            "Profile found by 'slug' field: ${slugProfile.name}",
          );
          return slugProfile;
        }
        AppConfig.logger.d("Profile not found by id or slug: $profileId");
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveSimple',
      );
      rethrow;
    }

    return profile == null ? null : _applyCurrentReadPolicy(profile);
  }

  @override
  Future<List<AppProfile>> getWithParameters({
    bool needsPhone = false,
    bool needsPosts = false,
    List<ProfileType>? profileTypes,
    FacilityType? facilityType,
    PlaceType? placeType,
    List<UsageReason>? usageReasons,
    Position? currentPosition,
    int maxDistance = 150,
    int? limit,
    bool isFirstCall = true,
  }) async {
    if (PublicCatalogReadPolicy.enabled) {
      final publicProfiles = await retrieveAllProfiles(limit: limit ?? 100);
      return publicProfiles.values
          .where(
            (profile) =>
                !needsPhone &&
                (profileTypes == null || profileTypes.contains(profile.type)) &&
                (usageReasons == null ||
                    usageReasons.contains(profile.usageReason)),
          )
          .toList();
    }
    AppConfig.logger.d("Get profiles by parameters");

    List<AppProfile> profiles = [];

    Map<String, AppProfile> facilityProfiles = <String, AppProfile>{};
    Map<String, AppProfile> placeProfiles = <String, AppProfile>{};
    Map<String, AppProfile> noMainFacilityProfiles = <String, AppProfile>{};
    Map<String, AppProfile> noMainPlaceProfiles = <String, AppProfile>{};

    try {
      List<Post> posts = [];
      if (needsPosts) posts = await PostFirestore().retrievePosts();

      if (isFirstCall) {
        // OPTIMIZED: If profileTypes is specified and has a single type, use Firestore filter
        // If multiple types, use whereIn query (Firestore supports up to 30 values)
        QuerySnapshot profileQuerySnapshot;
        if (profileTypes != null && profileTypes.length == 1) {
          profileQuerySnapshot = await profileReference
              .where(
                AppFirestoreConstants.type,
                isEqualTo: profileTypes.first.name,
              )
              .get();
        } else if (profileTypes != null && profileTypes.length <= 30) {
          profileQuerySnapshot = await profileReference
              .where(
                AppFirestoreConstants.type,
                whereIn: profileTypes.map((t) => t.name).toList(),
              )
              .get();
        } else {
          // Fallback: get all profiles when no type filter or too many types
          profileQuerySnapshot = await profileReference.get();
        }

        _profileDocuments = profileQuerySnapshot.docs;
        List<AppProfile> unsortedProfiles = [];
        for (var queryDocumentSnapshot in _profileDocuments) {
          if (!queryDocumentSnapshot.exists) continue;
          AppProfile profile = AppProfile.fromJSON(
            queryDocumentSnapshot.data(),
          );
          profile.id = queryDocumentSnapshot.id;
          unsortedProfiles.add(profile);
        }

        if (currentPosition != null) {
          sortedProfiles = CoreUtilities.sortProfilesByLocation(
            currentPosition,
            unsortedProfiles,
          );
        } else {
          sortedProfiles = CoreUtilities.sortProfilesByName(unsortedProfiles);
        }
      }

      for (var profile in sortedProfiles.values) {
        if (currentProfileIds.contains(profile.id)) continue;
        if (needsPhone && profile.phoneNumber.isEmpty) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} - ${profile.type.name} has no phoneNumber",
          );
          continue;
        }

        if (profileTypes != null && !profileTypes.contains(profile.type)) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} - ${profile.type.name} is not profile type ${profileTypes.toString()} required",
          );
          continue;
        }

        if (usageReasons != null &&
            (!usageReasons.contains(profile.usageReason) &&
                profile.usageReason != UsageReason.any)) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} - ${profile.usageReason.name} has not the usage reason ${usageReasons.toString()} required",
          );
          continue;
        }

        if (needsPosts && (profile.posts?.isEmpty ?? true)) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} has not posts",
          );
          continue;
        }

        if (currentPosition != null &&
            (profile.position != null &&
                PositionUtilities.distanceBetweenPositionsRounded(
                      profile.position!,
                      currentPosition,
                    ) >
                    maxDistance)) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} is out of max distance",
          );
          continue;
        }

        List<String> postImgUrls = [];
        if (needsPosts && (profile.posts?.isNotEmpty ?? false)) {
          for (String postId in profile.posts!) {
            try {
              final post = posts.firstWhere((p) => p.id == postId);
              if (post.mediaUrl.isNotEmpty && post.mediaUrl.contains('.jpg')) {
                postImgUrls.add(post.mediaUrl);
              }
            } catch (_) {
              // Post not found in list, skip it
              continue;
            }
          }
        }

        if (facilityType != null) {
          AppConfig.logger.d(
            "Retrieving Facility for ${profile.name} - ${profile.id}",
          );
          profile.facilities = await FacilityFirestore().retrieveFacilities(
            profile.id,
          );
          if (profile.facilities!.keys.contains(facilityType.value)) {
            if ((profile.facilities?[facilityType.value]?.isMain == true)) {
              facilityProfiles[profile.id] = profile;
            } else {
              noMainFacilityProfiles[profile.id] = profile;
            }
          }
        } else {
          profile.facilities = {};
          profile.facilities![profile.id] = Facility();
          profile.facilities!.values.first.galleryImgUrls = postImgUrls;
          facilityProfiles[profile.id] = profile;
        }

        if (placeType != null) {
          AppConfig.logger.d(
            "Retrieving Places for ${profile.name} - ${profile.id}",
          );
          profile.places = await PlaceFirestore().retrievePlaces(profile.id);
          if (profile.places!.keys.contains(placeType.value)) {
            if ((profile.places?[placeType.value]?.isMain == true)) {
              placeProfiles[profile.id] = profile;
            } else {
              noMainPlaceProfiles[profile.id] = profile;
            }
          }
        } else {
          profile.places = {};
          profile.places![profile.id] = Place();
          profile.places!.values.first.galleryImgUrls = postImgUrls;
          placeProfiles[profile.id] = profile;
        }

        if (profile.address.isEmpty) {
          profile.address =
              await PositionUtilities.getFormattedAddressFromPosition(
                profile.position!,
              );
          if (profile.address.isNotEmpty) {
            ProfileFirestore().updateAddress(profile.id, profile.address);
          }
        }

        currentProfileIds.add(profile.id);
        profiles.add(profile);
        if (limit != null && profiles.length >= limit) break;
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getWithParameters',
      );
    }

    return profiles;
  }

  @override
  Future<bool> remove({
    required String userId,
    required String profileId,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return false;
    AppConfig.logger.d("Removing profile $profileId from Firestore");

    try {
      await usersReference
          .doc(userId)
          .collection(AppFirestoreCollectionConstants.profiles)
          .doc(profileId)
          .delete();
      AppConfig.logger.d(
        "Profile $profileId removed successfully from User $userId.",
      );
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'remove',
      );
      return false;
    }

    return true;
  }

  @override
  Future<AppProfile> retrieveFull(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) return retrieve(profileId);
    AppConfig.logger.d("Retrieving Profile $profileId");
    AppProfile profile = AppProfile();

    // Validate profileId is not empty
    if (profileId.isEmpty) {
      AppConfig.logger.w('Cannot retrieve profile: profileId is empty');
      return profile;
    }

    try {
      // OPTIMIZED: Query by 'id' field instead of FieldPath.documentId
      // (collectionGroup queries don't support FieldPath.documentId with simple IDs)
      final querySnapshot = await profileReference
          .where('id', isEqualTo: profileId)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        final profileSnapshot = querySnapshot.docs.first;
        profile = AppProfile.fromJSON(profileSnapshot.data());
        profile.id = profileId;
      }

      if (profile.id.isNotEmpty) {
        profile = await getProfileFeatures(profile);
      } else {
        AppConfig.logger.d("Profile not found");
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveFull',
      );
      rethrow;
    }

    return profile;
  }

  @override
  Future<List<AppProfile>> retrieveByUserId(
    String userId, {
    ProfileType? profileType,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return [];
    AppConfig.logger.d("RetrievingProfiles for $userId");
    List<AppProfile> profiles = <AppProfile>[];

    try {
      QuerySnapshot querySnapshot = await usersReference
          .doc(userId)
          .collection(AppFirestoreCollectionConstants.profiles)
          .get();

      AppConfig.logger.d(
        "Profiles query returned ${querySnapshot.docs.length} documents",
      );

      if (querySnapshot.docs.isNotEmpty) {
        for (var profileSnapshot in querySnapshot.docs) {
          AppProfile profile = AppProfile.fromJSON(profileSnapshot.data());
          if (profileType == null || profile.type == profileType) {
            profile.id = profileSnapshot.id;
            AppConfig.logger.d(
              "Found profile: ${profile.id} - ${profile.name}",
            );
            profiles.add(profile);
          }
        }
      } else {
        AppConfig.logger.w("No profiles found in users/$userId/profiles");
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveByUserId',
      );
    }

    AppConfig.logger.d("${profiles.length} profiles found for userId $userId");
    return profiles;
  }

  @override
  Future<Map<String, AppProfile>> retrieveProfilesByInstrument({
    String selfProfileId = "",
    Position? currentPosition,
    String instrumentId = "",
    int maxDistance = 20,
    int maxProfiles = 10,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return {};
    AppConfig.logger.d("RetrievingProfiles by instrument");

    Map<String, AppProfile> mainInstrumentProfiles = <String, AppProfile>{};
    Map<String, AppProfile> noMainInstrumentProfiles = <String, AppProfile>{};

    try {
      // OPTIMIZED: Query only appArtist profiles instead of all profiles
      final querySnapshot = await profileReference
          .where(
            AppFirestoreConstants.type,
            isEqualTo: ProfileType.appArtist.name,
          )
          .get();

      for (var document in querySnapshot.docs) {
        if (mainInstrumentProfiles.length >= maxProfiles) break;

        AppProfile profile = AppProfile.fromJSON(document.data());
        profile.id = document.id;

        if (profile.id == selfProfileId) continue;

        // Check distance - skip if position is null
        if (profile.position == null || currentPosition == null) continue;

        if (PositionUtilities.distanceBetweenPositionsRounded(
              profile.position!,
              currentPosition,
            ) >=
            maxDistance) {
          AppConfig.logger.t("Profile ${profile.id} is out of max distance");
          continue;
        }

        profile.instruments = await InstrumentFirestore().retrieveInstruments(
          profile.id,
        );
        if (profile.instruments!.keys.contains(instrumentId)) {
          if (profile.instruments?[instrumentId]?.isMain == true) {
            mainInstrumentProfiles[profile.id] = profile;
          } else {
            noMainInstrumentProfiles[profile.id] = profile;
          }
        }
      }

      // Fill remaining slots with non-main instrument profiles
      if (mainInstrumentProfiles.length < maxProfiles &&
          noMainInstrumentProfiles.isNotEmpty) {
        for (var entry in noMainInstrumentProfiles.entries) {
          if (mainInstrumentProfiles.length >= maxProfiles) break;
          mainInstrumentProfiles[entry.key] = entry.value;
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveProfilesByInstrument',
      );
    }

    AppConfig.logger.d("${mainInstrumentProfiles.length} Profiles found");
    return mainInstrumentProfiles;
  }

  @override
  Future<Map<String, AppProfile>> retrieveFromList(
    List<String> profileIds,
  ) async {
    AppConfig.logger.t(
      "RetrievingProfiles from list of ${profileIds.length} IDs",
    );

    // Filter out empty IDs
    final validIds = profileIds.where((id) => id.isNotEmpty).toList();
    if (validIds.isEmpty) {
      AppConfig.logger.w('No valid profile IDs provided');
      return profiles;
    }

    try {
      // OPTIMIZED: Query by 'id' field using whereIn
      // (collectionGroup queries don't support FieldPath.documentId with simple IDs)
      // Firestore limits whereIn to 30 items, so we batch if needed
      const batchSize = 30;
      for (var i = 0; i < validIds.length; i += batchSize) {
        final batch = validIds.skip(i).take(batchSize).toList();
        final querySnapshot = await profileReference
            .where('id', whereIn: batch)
            .get();

        for (var profileSnapshot in querySnapshot.docs) {
          AppProfile profile = AppProfile.fromJSON(profileSnapshot.data());
          profile.id = profileSnapshot.id;
          profile.email = profileSnapshot.reference.parent.parent?.id ?? "";
          profiles[profile.id] = profile;
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveFromList',
      );
    }

    AppConfig.logger.d("${profiles.length} profiles found");
    return profiles;
  }

  @override
  Future<bool> followProfile({
    required String profileId,
    required String followedProfileId,
  }) async {
    AppConfig.logger.t("$profileId would be following $followedProfileId");

    try {
      // OPTIMIZED: Query only the 2 profiles we need instead of ALL profiles
      final results = await Future.wait([
        _updateProfileField(profileId, {
          AppFirestoreConstants.following: FieldValue.arrayUnion([
            followedProfileId,
          ]),
        }),
        _updateProfileField(followedProfileId, {
          AppFirestoreConstants.followers: FieldValue.arrayUnion([profileId]),
        }),
      ]);

      if (results.every((success) => success)) {
        AppConfig.logger.d("$profileId is now following $followedProfileId");
        return true;
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'followProfile',
      );
    }
    return false;
  }

  @override
  Future<bool> unfollowProfile({
    required String profileId,
    required String unfollowProfileId,
  }) async {
    AppConfig.logger.t("$profileId would be unfollowing $unfollowProfileId");

    try {
      // OPTIMIZED: Query only the 2 profiles we need instead of ALL profiles
      final results = await Future.wait([
        _updateProfileField(profileId, {
          AppFirestoreConstants.following: FieldValue.arrayRemove([
            unfollowProfileId,
          ]),
        }),
        _updateProfileField(unfollowProfileId, {
          AppFirestoreConstants.followers: FieldValue.arrayRemove([profileId]),
        }),
      ]);

      if (results.every((success) => success)) {
        AppConfig.logger.d("$profileId is now unfollowing $unfollowProfileId");
        return true;
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'unfollowProfile',
      );
    }
    return false;
  }

  @override
  Future<bool> blockProfile({
    required String profileId,
    required String profileToBlock,
  }) async {
    AppConfig.logger.d("$profileId would be blocking $profileToBlock");

    try {
      // OPTIMIZED: Query only the 2 profiles we need instead of ALL profiles
      final results = await Future.wait([
        _updateProfileField(profileId, {
          AppFirestoreConstants.following: FieldValue.arrayRemove([
            profileToBlock,
          ]),
          AppFirestoreConstants.blockTo: FieldValue.arrayUnion([
            profileToBlock,
          ]),
        }),
        _updateProfileField(profileToBlock, {
          AppFirestoreConstants.followers: FieldValue.arrayRemove([profileId]),
          AppFirestoreConstants.blockedBy: FieldValue.arrayUnion([profileId]),
        }),
      ]);

      if (results.every((success) => success)) {
        AppConfig.logger.d("$profileId has blocked $profileToBlock");
        return true;
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'blockProfile',
      );
    }
    return false;
  }

  @override
  Future<bool> unblockProfile({
    required String profileId,
    required String profileToUnblock,
  }) async {
    AppConfig.logger.d("$profileId would unblock $profileToUnblock");

    try {
      // OPTIMIZED: Query only the 2 profiles we need instead of ALL profiles
      final results = await Future.wait([
        _updateProfileField(profileId, {
          AppFirestoreConstants.blockTo: FieldValue.arrayRemove([
            profileToUnblock,
          ]),
        }),
        _updateProfileField(profileToUnblock, {
          AppFirestoreConstants.blockedBy: FieldValue.arrayRemove([profileId]),
        }),
      ]);

      if (results.every((success) => success)) {
        AppConfig.logger.d("$profileId has unblocked $profileToUnblock");
        return true;
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'unblockProfile',
      );
    }
    return false;
  }

  @override
  Future<bool> updatePosition(
    String profileId,
    Position newPosition, {
    String? userId,
  }) async {
    AppConfig.logger.d("$profileId updating location");

    String address = await PositionUtilities.getFormattedAddressFromPosition(
      newPosition,
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    // Only include address if geocoding succeeded — don't overwrite with empty string
    final data = <String, dynamic>{
      AppFirestoreConstants.position: jsonEncode(newPosition),
    };
    if (address.isNotEmpty) {
      data[AppFirestoreConstants.address] = address;
    }
    final success = await _updateProfileField(
      profileId,
      data,
      userId: userId,
    );

    if (success) {
      AppConfig.logger.d("$profileId location updated");
    }
    return success;
  }

  @override
  Future<bool> addPost(String profileId, String postId) async {
    AppConfig.logger.d("$profileId would add $postId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.posts: FieldValue.arrayUnion([postId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has post $postId");
    }
    return success;
  }

  @override
  Future<bool> removePost(String profileId, String postId) async {
    AppConfig.logger.t("$profileId would remove $postId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.posts: FieldValue.arrayRemove([postId]),
    });

    if (success) {
      AppConfig.logger.d("$profileId has removed post $postId");
    }
    return success;
  }

  @override
  Future<bool> hidePost(String profileId, String postId) async {
    AppConfig.logger.d("$profileId would hide $postId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.hiddenPosts: FieldValue.arrayUnion([postId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has hidden $postId");
    }
    return success;
  }

  @override
  Future<bool> addComment(String profileId, String commentId) async {
    AppConfig.logger.d("$profileId would add $commentId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.comments: FieldValue.arrayUnion([commentId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has added $commentId");
    }
    return success;
  }

  @override
  Future<bool> removeComment(String profileId, String commentId) async {
    AppConfig.logger.d("$profileId would remove $commentId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.comments: FieldValue.arrayRemove([commentId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has removed $commentId");
    }
    return success;
  }

  @override
  Future<bool> hideComment(String profileId, String commentId) async {
    AppConfig.logger.d("$profileId would hide $commentId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.hiddenComments: FieldValue.arrayUnion([commentId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has hidden $commentId");
    }
    return success;
  }

  @override
  Future<bool> updateName(String profileId, String profileName) async {
    AppConfig.logger.d("Updating profile $profileId to name $profileName}");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.name: profileName,
      AppFirestoreConstants.lastNameUpdate:
          DateTime.now().millisecondsSinceEpoch,
    });
  }

  @override
  Future<bool> updateSlug(String profileId, String slug) async {
    AppConfig.logger.d("Updating profile $profileId slug to $slug");
    return await _updateProfileField(profileId, {'slug': slug});
  }

  @override
  Future<bool> isAvailableSlug(String slug) async {
    if (slug.isEmpty) return false;
    try {
      final querySnapshot = await profileReference
          .where('slug', isEqualTo: slug)
          .limit(1)
          .get();
      return querySnapshot.docs.isEmpty;
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'isAvailableSlug',
      );
      return false;
    }
  }

  @override
  Future<bool> updateAboutMe(String profileId, String aboutMe) async {
    AppConfig.logger.d("Updating profile $profileId to description $aboutMe}");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.aboutMe: aboutMe,
    });
  }

  @override
  Future<bool> updateAddress(
    String profileId,
    String address, {
    String? userId,
  }) async {
    AppConfig.logger.i(
      "Updating Profile $profileId with new address as $address",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(
      profileId,
      {AppFirestoreConstants.address: address},
      userId: userId,
    );
  }

  @override
  Future<bool> updatePhoneNumber(String profileId, String phoneNumber) async {
    AppConfig.logger.i(
      "Updating Profile $profileId with new phoneNumber as $phoneNumber",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.phoneNumber: phoneNumber,
    });
  }

  @override
  Future<bool> updateType(String profileId, ProfileType type) async {
    AppConfig.logger.i(
      "Updating Profile $profileId with new type as ${type.name}",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.type: type.value,
    });
  }

  Future<bool> updateInfluences(
    String profileId,
    List<Influence> influences,
  ) async {
    AppConfig.logger.d("Updating influences for profile $profileId");
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.influences: influences
          .map((i) => i.toJSON())
          .toList(),
    });
  }

  Future<bool> updateSkills(
    String profileId,
    Map<String, dynamic> skillsMap,
  ) async {
    AppConfig.logger.d("Updating skills for profile $profileId");
    return await _updateProfileField(profileId, {'skills': skillsMap});
  }

  Future<bool> updatePortfolioUrl(String profileId, String url) async {
    return await _updateProfileField(profileId, {'portfolioUrl': url});
  }

  Future<bool> updateUsageReason(String profileId, UsageReason reason) async {
    AppConfig.logger.i(
      "Updating Profile $profileId with new usage reason as ${reason.name}",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.usageReason: reason.name,
    });
  }

  @override
  Future<bool> updateVerificationLevel(
    String profileId,
    VerificationLevel verificationLevel,
  ) async {
    AppConfig.logger.i(
      "Updating Profile $profileId with VerificationLevel as ${verificationLevel.name}",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.verificationLevel: verificationLevel.name,
    });
  }

  @override
  Future<bool> addEvent(
    String profileId,
    String eventId,
    EventAction eventAction,
  ) async {
    AppConfig.logger.t("$profileId would add $eventId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    String eventListToUpdate = switch (eventAction) {
      EventAction.organize => AppFirestoreConstants.events,
      EventAction.watch => AppFirestoreConstants.watchingEvents,
      EventAction.assist => AppFirestoreConstants.goingEvents,
      EventAction.play => AppFirestoreConstants.playingEvents,
    };

    final success = await _updateProfileField(profileId, {
      eventListToUpdate: FieldValue.arrayUnion([eventId]),
    });

    if (success) {
      AppConfig.logger.d("$profileId has added event $eventId");
    }
    return success;
  }

  @override
  Future<bool> removeEvent(
    String profileId,
    String eventId,
    EventAction eventAction,
  ) async {
    AppConfig.logger.t("$profileId would remove $eventId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    String eventListToUpdate = switch (eventAction) {
      EventAction.organize => AppFirestoreConstants.events,
      EventAction.watch => AppFirestoreConstants.watchingEvents,
      EventAction.assist => AppFirestoreConstants.goingEvents,
      EventAction.play => AppFirestoreConstants.playingEvents,
    };

    final success = await _updateProfileField(profileId, {
      eventListToUpdate: FieldValue.arrayRemove([eventId]),
    });

    if (success) {
      AppConfig.logger.t("$profileId has removed event $eventId");
    }
    return success;
  }

  @override
  Future<bool> addFavoriteItem(String profileId, String itemId) async {
    AppConfig.logger.t("Adding item $itemId to Profile $profileId favorites");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.favoriteItems: FieldValue.arrayUnion([itemId]),
    });
  }

  @override
  Future<bool> addFavoriteItems(String profileId, List<String> itemIds) async {
    AppConfig.logger.t(
      "Adding ${itemIds.length} items to Profile $profileId favorites",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.favoriteItems: FieldValue.arrayUnion(itemIds),
    });
  }

  @override
  Future<bool> removeFavoriteItem(String profileId, String itemId) async {
    AppConfig.logger.t(
      "Removing item $itemId from Profile $profileId favorites",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.favoriteItems: FieldValue.arrayRemove([itemId]),
    });
  }

  @override
  Future<bool> removeFavoriteItems(
    String profileId,
    List<String> itemIds,
  ) async {
    AppConfig.logger.t(
      "Removing ${itemIds.length} items from Profile $profileId favorites",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.favoriteItems: FieldValue.arrayRemove(itemIds),
    });
  }

  /// Saves another user's playlist to this profile's library.
  @override
  Future<bool> saveItemlist(String profileId, String itemlistId) async {
    AppConfig.logger.t(
      "Saving itemlist $itemlistId to Profile $profileId library",
    );
    return await _updateProfileField(profileId, {
      'savedItemlistIds': FieldValue.arrayUnion([itemlistId]),
    });
  }

  /// Removes a saved playlist from this profile's library.
  @override
  Future<bool> unsaveItemlist(String profileId, String itemlistId) async {
    AppConfig.logger.t(
      "Unsaving itemlist $itemlistId from Profile $profileId library",
    );
    return await _updateProfileField(profileId, {
      'savedItemlistIds': FieldValue.arrayRemove([itemlistId]),
    });
  }

  @override
  Future<bool> addChamberPreset({
    required String profileId,
    required String chamberPresetId,
  }) async {
    AppConfig.logger.d("Adding preset $chamberPresetId to Profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.chamberPresets: FieldValue.arrayUnion([
        chamberPresetId,
      ]),
    });
  }

  @override
  Future<bool> addCollective({
    required String profileId,
    required String collectiveId,
  }) async {
    AppConfig.logger.t("Add collective $collectiveId for profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.collectives: FieldValue.arrayUnion([collectiveId]),
    });
  }

  @override
  Future<bool> removeCollective({
    required String profileId,
    required String collectiveId,
  }) async {
    AppConfig.logger.t(
      "Remove collective $collectiveId for profile $profileId",
    );

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.collectives: FieldValue.arrayRemove([collectiveId]),
    });
  }

  @override
  Future<Map<String, AppProfile>> retrieveAllProfiles({
    int limit = 0,
    bool forceRefresh = false,
  }) async {
    if (_publicCacheUsesProjection != PublicCatalogReadPolicy.enabled) {
      _cachedPublicProfiles.clear();
      _lastPublicProfilesFetchTime = null;
      _publicCacheUsesProjection = PublicCatalogReadPolicy.enabled;
    }
    final isPublicReader =
        PublicCatalogReadPolicy.enabled ||
        !AppConfig.instance.canPersistUserActivity;
    final cachedProfiles = isPublicReader
        ? _cachedPublicProfiles
        : _cachedAllProfiles;
    final lastFetchTime = isPublicReader
        ? _lastPublicProfilesFetchTime
        : _lastAllProfilesFetchTime;

    if (!forceRefresh &&
        cachedProfiles.isNotEmpty &&
        lastFetchTime != null &&
        DateTime.now().difference(lastFetchTime) < _allProfilesCacheTtl) {
      AppConfig.logger.d(
        "retrieveAllProfiles returned from ${isPublicReader ? 'public' : 'authenticated'} cache: "
        "${cachedProfiles.length} profiles",
      );
      profiles = {
        for (final entry in cachedProfiles.entries)
          if (ProfileDirectoryPolicy.canList(
            entry.value,
            isPublicReader: isPublicReader,
          ))
            entry.key: isPublicReader
                ? ProfileDirectoryPolicy.publicProjection(entry.value)
                : ProfileDirectoryPolicy.applyFieldRedactions(
                    entry.value,
                    isPublicReader: false,
                  ),
      };
      return profiles;
    }

    AppConfig.logger.d("retrieveAllProfiles from Firestore");
    profiles = <String, AppProfile>{};

    try {
      if (limit <= 0) limit = CoreConstants.profilesLimit;
      Query<Map<String, dynamic>> query = profileReference;
      if (isPublicReader) {
        query = query.where('directoryVisible', isEqualTo: true);
      }
      final querySnapshot = await query.limit(limit).get();

      // If auth changed while the query was in flight, prefer the stricter
      // public projection rather than returning a now-stale private result.
      final requiresPublicProjection =
          isPublicReader ||
          PublicCatalogReadPolicy.enabled ||
          !AppConfig.instance.canPersistUserActivity;
      profiles = {};
      for (final document in querySnapshot.docs) {
        final data = document.data();
        if (!data.containsKey('name')) continue;

        final profile = AppProfile.fromJSON(data)..id = document.id;
        if (!ProfileDirectoryPolicy.canList(
          profile,
          isPublicReader: requiresPublicProjection,
        )) {
          continue;
        }

        if (!requiresPublicProjection) {
          profile.email = document.reference.parent.parent?.id ?? '';
        }
        profiles[document.id] = requiresPublicProjection
            ? ProfileDirectoryPolicy.publicProjection(profile)
            : ProfileDirectoryPolicy.applyFieldRedactions(
                profile,
                isPublicReader: false,
              );
      }

      if (requiresPublicProjection) {
        _cachedPublicProfiles = Map<String, AppProfile>.from(profiles);
        _lastPublicProfilesFetchTime = DateTime.now();
      } else {
        _cachedAllProfiles = Map<String, AppProfile>.from(profiles);
        _lastAllProfilesFetchTime = DateTime.now();
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveAllProfiles',
      );
    }

    AppConfig.logger.t("${profiles.length} profiles found");
    return profiles;
  }

  @override
  Future<bool> addRequest(
    String profileId,
    String requestId,
    RequestType requestType,
  ) async {
    AppConfig.logger.t("$profileId would add $requestId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    String requestsToUpdate = switch (requestType) {
      RequestType.sent => AppFirestoreConstants.sentRequests,
      RequestType.invitation => AppFirestoreConstants.invitationRequests,
      // received + all semantic kinds map to the default received mailbox.
      _ => AppFirestoreConstants.requests,
    };

    final success = await _updateProfileField(profileId, {
      requestsToUpdate: FieldValue.arrayUnion([requestId]),
    });

    if (success) {
      AppConfig.logger.d(
        "Profile $profileId has added request $requestId as type ${requestType.name}",
      );
    }
    return success;
  }

  @override
  Future<bool> removeRequest(
    String profileId,
    String requestId,
    RequestType requestType,
  ) async {
    AppConfig.logger.d("$profileId would remove $requestId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    String requestsToRemove = switch (requestType) {
      RequestType.sent => AppFirestoreConstants.sentRequests,
      RequestType.invitation => AppFirestoreConstants.invitationRequests,
      // received + all semantic kinds map to the default received mailbox.
      _ => AppFirestoreConstants.requests,
    };

    final success = await _updateProfileField(profileId, {
      requestsToRemove: FieldValue.arrayRemove([requestId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has removed request $requestId");
    }
    return success;
  }

  @override
  Future<Map<String, AppProfile>> getFollowers(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) return {};
    AppConfig.logger.d("Start getFollowers for $profileId");

    Map<String, AppProfile> followersMap = {};
    try {
      // OPTIMIZED: Use retrieve() instead of fetching ALL profiles
      final profile = await retrieve(profileId);

      if (profile.followers != null) {
        for (var followerId in profile.followers!) {
          AppProfile? follower = await MateFirestore().getMateSimple(
            followerId,
          );
          if (follower != null) {
            follower.instruments = await InstrumentFirestore()
                .retrieveInstruments(followerId);
            followersMap[followerId] = follower;
          }
        }
      }

      AppConfig.logger.d("${followersMap.length} Followers found");
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getFollowers',
      );
      rethrow;
    }
    return followersMap;
  }

  @override
  Future<Map<String, AppProfile>> getFollowed(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) return {};
    AppConfig.logger.d("Start getFollowed for $profileId");

    Map<String, AppProfile> followedMap = {};
    try {
      // OPTIMIZED: Use retrieve() instead of fetching ALL profiles
      final profile = await retrieve(profileId);

      if (profile.following != null) {
        for (var followedId in profile.following!) {
          AppProfile? followed = await MateFirestore().getMateSimple(
            followedId,
          );
          if (followed != null) {
            followed.instruments = await InstrumentFirestore()
                .retrieveInstruments(followedId);
            followedMap[followedId] = followed;
          }
        }
      }

      AppConfig.logger.d("${followedMap.length} Followed found");
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getFollowed',
      );
      rethrow;
    }
    return followedMap;
  }

  @override
  Future<bool> updatePhotoUrl(String profileId, String photoUrl) async {
    AppConfig.logger.d("Updating photo URL for profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.photoUrl: photoUrl,
    });
  }

  @override
  Future<bool> updateCoverImgUrl(String profileId, String coverImgUrl) async {
    AppConfig.logger.d("Updating cover image URL for profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.coverImgUrl: coverImgUrl,
    });
  }

  @override
  Future<QuerySnapshot<Object?>> handleSearch(String query) {
    // TODO: implement handleSearch
    throw UnimplementedError();
  }

  /// Retrieves the FCM token for a profile by looking up the associated user.
  /// Returns empty string if profile or user not found, or if no FCM token is registered.
  Future<String> retrievedFcmToken(String profileId) async {
    if (PublicCatalogReadPolicy.enabled) return '';
    AppConfig.logger.t("Retrieving FCM Token for Profile $profileId");

    if (profileId.isEmpty) {
      AppConfig.logger.w('Cannot retrieve FCM token: profileId is empty');
      return "";
    }

    try {
      DocumentSnapshot? profileDoc;

      // First try: Query by 'id' field (for profiles that have this field stored)
      final querySnapshot = await profileReference
          .where('id', isEqualTo: profileId)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        profileDoc = querySnapshot.docs.first;
        AppConfig.logger.t("Profile found by 'id' field");
      } else {
        // OPTIMIZED Fallback: Check recent profiles only instead of full collection scan
        AppConfig.logger.w(
          "Profile $profileId not found by 'id' field - checking recent profiles",
        );
        final recentProfilesSnapshot = await profileReference
            .orderBy('createdTime', descending: true)
            .limit(100)
            .get();

        for (var doc in recentProfilesSnapshot.docs) {
          if (doc.id == profileId) {
            profileDoc = doc;
            AppConfig.logger.t("Profile found in recent profiles");
            // Update legacy profile with 'id' field
            await doc.reference.update({'id': profileId});
            break;
          }
        }
      }

      if (profileDoc == null) {
        AppConfig.logger.w("Profile $profileId not found in Firestore");
        return "";
      }

      // Get userId from document path: users/{userId}/profiles/{profileId}
      final userId = profileDoc.reference.parent.parent?.id ?? "";

      if (userId.isEmpty) {
        AppConfig.logger.w("Could not determine userId for profile $profileId");
        return "";
      }

      AppConfig.logger.t("Found userId: $userId for profile $profileId");

      // Get user document to retrieve FCM token
      final userDoc = await usersReference.doc(userId).get();

      if (!userDoc.exists || userDoc.data() == null) {
        AppConfig.logger.w("User document $userId not found");
        return "";
      }

      final fcmToken = AppUser.fromJSON(userDoc.data()!).fcmToken;

      if (fcmToken.isEmpty) {
        AppConfig.logger.w(
          "User $userId has no FCM token registered (device may not have notifications enabled)",
        );
      } else {
        AppConfig.logger.t("FCM Token found: ${fcmToken.substring(0, 20)}...");
      }

      return fcmToken;
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrievedFcmToken',
      );
      return "";
    }
  }

  @override
  Future<bool> isAvailableName(String profileName) async {
    AppConfig.logger.d(
      "Verify if name $profileName is available to create this profile",
    );

    try {
      QuerySnapshot querySnapshot = await profileReference
          .where(AppFirestoreConstants.name, isEqualTo: profileName.trim())
          .limit(
            1,
          ) // Limitar a 1 resultado ya que solo necesitamos saber si existe
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        AppConfig.logger.w("Profile Name '$profileName' already in use");
        return false; // No disponible
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'isAvailableName',
      );
      return false;
    }

    AppConfig.logger.d("No profiles found");
    return true;
  }

  /// Retrieve a profile by its URL slug (normalized lowercase name without spaces).
  /// Used for vanity URL resolution: emxi.org/serzenmontoya → profile
  @override
  Future<AppProfile?> getBySlug(String slug) async {
    if (slug.isEmpty) return null;

    try {
      final querySnapshot = await profileReference
          .where('slug', isEqualTo: slug)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        final doc = querySnapshot.docs.first;
        final profile = AppProfile.fromJSON(doc.data());
        profile.id = doc.id;
        return _applyCurrentReadPolicy(profile);
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getBySlug',
      );
    }
    return null;
  }

  Future<AppProfile> getProfileFeatures(AppProfile profile) async {
    if (PublicCatalogReadPolicy.enabled) {
      return await _retrievePublicProfile(profile.id) ?? AppProfile();
    }
    try {
      if (profile.type == ProfileType.appArtist) {
        profile.instruments = await InstrumentFirestore().retrieveInstruments(
          profile.id,
        );
        if (profile.instruments!.isEmpty) {
          AppConfig.logger.w("Instruments not found");
        }
      }

      if (profile.type == ProfileType.host) {
        profile.places = await PlaceFirestore().retrievePlaces(profile.id);
        if (profile.places!.isEmpty) {
          AppConfig.logger.t("Places not found");
        }
      }

      if (profile.type == ProfileType.facilitator) {
        profile.facilities = await FacilityFirestore().retrieveFacilities(
          profile.id,
        );
        if (profile.facilities!.isEmpty) {
          AppConfig.logger.w("Facilities not found");
        }
      }

      if (AppConfig.instance.appInUse == AppInUse.c) {
        profile.chambers = await Sint.find<ChamberRepository>().fetchAll(
          ownerId: profile.id,
        );
        profile.chamberPresets?.clear();

        CoreUtilities.getTotalPresets(profile.chambers!).forEach((key, value) {
          profile.chamberPresets!.add(key);
        });
      }

      profile.genres = await GenreFirestore().retrieveGenres(profile.id);
      profile.itemlists = await ItemlistFirestore().getByOwnerId(profile.id);
      if (profile.genres!.isEmpty) AppConfig.logger.t("Genres not found");
      if (profile.itemlists!.isEmpty) {
        AppConfig.logger.t("Itemlists not found");
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getProfileFeatures',
      );
    }

    return profile;
  }

  @override
  Future<bool> updateLastSpotifySync(String profileId) async {
    AppConfig.logger.d("Updating Spotify Last Sync for profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.lastSpotifySync:
          DateTime.now().millisecondsSinceEpoch,
    });
  }

  @override
  Future<bool> addBlogEntry(String profileId, String blogEntryId) async {
    AppConfig.logger.d("$profileId would add $blogEntryId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.blogEntries: FieldValue.arrayUnion([blogEntryId]),
    });

    if (success) {
      AppConfig.logger.d("Profile $profileId has blogEntry $blogEntryId");
    }
    return success;
  }

  @override
  Future<bool> removeBlogEntry(String profileId, String blogEntryId) async {
    AppConfig.logger.d("$profileId would remove $blogEntryId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    final success = await _updateProfileField(profileId, {
      AppFirestoreConstants.blogEntries: FieldValue.arrayRemove([blogEntryId]),
    });

    if (success) {
      AppConfig.logger.d("$profileId has removed blogEntry $blogEntryId");
    }
    return success;
  }

  @override
  Future<bool> removeAllFavoriteItems(String profileId) async {
    AppConfig.logger.d("Removing all favorite items for profile $profileId");

    // OPTIMIZED: Use helper method instead of fetching ALL profiles
    // Note: Original code had a bug - it was updating ALL profiles instead of just the specified one
    return await _updateProfileField(profileId, {
      AppFirestoreConstants.favoriteItems: FieldValue.delete(),
    });
  }

  @override
  Future<Map<String, AppProfile>> retrieveProfilesByFacility({
    required String selfProfileId,
    required Position? currentPosition,

    FacilityType? facilityType,
    int maxDistance = 30,
    int maxProfiles = 30,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return {};
    AppConfig.logger.d("RetrievingProfiles by facility");

    Map<String, AppProfile> facilityProfiles = <String, AppProfile>{};
    Map<String, AppProfile> noMainFacilityProfiles = <String, AppProfile>{};

    try {
      // OPTIMIZED: Query only facilitator profiles instead of all profiles
      final querySnapshot = await profileReference
          .where(
            AppFirestoreConstants.type,
            isEqualTo: ProfileType.facilitator.name,
          )
          .get();

      for (var document in querySnapshot.docs) {
        if (facilityProfiles.length >= maxProfiles) break;

        AppProfile profile = AppProfile.fromJSON(document.data());
        profile.id = document.id;

        if (profile.id == selfProfileId) continue;

        // Check distance - skip if position is null
        if (profile.position == null || currentPosition == null) continue;

        if (PositionUtilities.distanceBetweenPositionsRounded(
              profile.position!,
              currentPosition,
            ) >=
            maxDistance) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} is out of max distance",
          );
          continue;
        }

        if (profile.address.isEmpty && profile.position != null) {
          profile.address =
              await PositionUtilities.getFormattedAddressFromPosition(
                profile.position!,
              );
        }

        if (profile.posts?.isEmpty ?? true) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} has no posts",
          );
          continue;
        }

        List<Post> profilePosts = await PostFirestore().getProfilePosts(
          profile.id,
        );
        List<String> postImgUrls = [];
        for (var element in profilePosts) {
          if (postImgUrls.length < 6) {
            postImgUrls.add(element.mediaUrl);
          }
        }

        if (facilityType != null) {
          profile.facilities = await FacilityFirestore().retrieveFacilities(
            profile.id,
          );
          if (profile.facilities!.keys.contains(facilityType.value)) {
            if (profile.facilities?[facilityType.value]?.isMain == true) {
              facilityProfiles[profile.id] = profile;
            } else {
              noMainFacilityProfiles[profile.id] = profile;
            }
          }
        } else {
          profile.facilities = {};
          profile.facilities![profile.id] = Facility();
          profile.facilities!.values.first.galleryImgUrls = postImgUrls;
          facilityProfiles[profile.id] = profile;
        }
      }

      // Fill remaining slots with non-main facility profiles
      if (facilityProfiles.length < maxProfiles &&
          noMainFacilityProfiles.isNotEmpty) {
        for (var entry in noMainFacilityProfiles.entries) {
          if (facilityProfiles.length >= maxProfiles) break;
          facilityProfiles[entry.key] = entry.value;
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveProfilesByFacility',
      );
    }

    AppConfig.logger.d("${facilityProfiles.length} Profiles found");
    return facilityProfiles;
  }

  @override
  Future<Map<String, AppProfile>> retrieveProfilesByPlace({
    required String selfProfileId,
    required Position? currentPosition,
    PlaceType? placeType,
    int maxDistance = 30,
    int maxProfiles = 30,
  }) async {
    if (PublicCatalogReadPolicy.enabled) return {};
    AppConfig.logger.d("RetrievingProfiles by place");

    Map<String, AppProfile> hostProfiles = <String, AppProfile>{};
    Map<String, AppProfile> noMainPlaceProfiles = <String, AppProfile>{};

    try {
      // OPTIMIZED: Query only host profiles instead of all profiles
      final querySnapshot = await profileReference
          .where(AppFirestoreConstants.type, isEqualTo: ProfileType.host.name)
          .get();

      for (var document in querySnapshot.docs) {
        if (hostProfiles.length >= maxProfiles) break;

        AppProfile profile = AppProfile.fromJSON(document.data());
        profile.id = document.id;

        if (profile.id == selfProfileId) continue;

        // Check distance - skip if position is null
        if (profile.position == null || currentPosition == null) continue;

        if (PositionUtilities.distanceBetweenPositionsRounded(
              profile.position!,
              currentPosition,
            ) >=
            maxDistance) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} is out of max distance",
          );
          continue;
        }

        if (profile.address.isEmpty && profile.position != null) {
          profile.address =
              await PositionUtilities.getFormattedAddressFromPosition(
                profile.position!,
              );
        }

        if (profile.posts?.isEmpty ?? true) {
          AppConfig.logger.t(
            "Profile ${profile.id} ${profile.name} has no posts",
          );
          continue;
        }

        List<Post> profilePosts = await PostFirestore().getProfilePosts(
          profile.id,
        );
        List<String> postImgUrls = [];
        for (var element in profilePosts) {
          if (postImgUrls.length < 6) {
            postImgUrls.add(element.mediaUrl);
          }
        }

        if (placeType != null) {
          profile.facilities = await FacilityFirestore().retrieveFacilities(
            profile.id,
          );
          if (profile.facilities!.keys.contains(placeType.value)) {
            if (profile.facilities?[placeType.value]?.isMain == true) {
              hostProfiles[profile.id] = profile;
            } else {
              noMainPlaceProfiles[profile.id] = profile;
            }
          }
        } else {
          profile.facilities = {};
          profile.facilities![profile.id] = Facility();
          profile.facilities!.values.first.galleryImgUrls = postImgUrls;
          hostProfiles[profile.id] = profile;
        }
      }

      // Fill remaining slots with non-main place profiles
      if (hostProfiles.length < maxProfiles && noMainPlaceProfiles.isNotEmpty) {
        for (var entry in noMainPlaceProfiles.entries) {
          if (hostProfiles.length >= maxProfiles) break;
          hostProfiles[entry.key] = entry.value;
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'retrieveProfilesByPlace',
      );
    }

    AppConfig.logger.d("${hostProfiles.length} Profiles found");
    return hostProfiles;
  }

  @override
  Future<AppProfile?> getByEmail(String email) async {
    if (PublicCatalogReadPolicy.enabled) return null;
    AppConfig.logger.d("Retrieving profile by email $email");

    AppUser? user;
    AppProfile? profile;
    if (email.isEmpty) {
      AppConfig.logger.w("Email is empty");
      return null;
    }

    try {
      user = await _getUserByEmail(email.toLowerCase());

      if (user?.currentProfileId.isNotEmpty ?? false) {
        profile = await retrieve(user!.currentProfileId);
        if (profile.id.isNotEmpty) {
          return profile;
        } else {
          AppConfig.logger.d("Profile for userId ${user.id} not found");
        }
      } else {
        user?.profiles = await retrieveByUserId(user.id);
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'getByEmail',
      );
    }

    return (user?.profiles.isNotEmpty ?? false) ? user!.profiles.first : null;
  }

  Future<AppUser?> _getUserByEmail(String email) async {
    if (PublicCatalogReadPolicy.enabled) return null;
    try {
      QuerySnapshot querySnapshot = await usersReference
          .where(AppFirestoreConstants.email, isEqualTo: email)
          .limit(1)
          .get();

      if (querySnapshot.docs.isNotEmpty) {
        var queryDocumentSnapshot = querySnapshot.docs.first;
        if (queryDocumentSnapshot.exists) {
          AppUser user = AppUser.fromJSON(queryDocumentSnapshot.data());
          user.id = queryDocumentSnapshot.id;
          return user;
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: '_getUserByEmail',
      );
    }
    return null;
  }

  /// Search profiles by name (case-insensitive partial match)
  /// OPTIMIZED: Removed expensive fallback that was fetching ALL profiles
  /// NOTE: Requires 'searchName' field to be set on profiles for search to work
  @override
  Future<List<AppProfile>> searchByName(String query, {int limit = 20}) async {
    AppConfig.logger.d("Searching profiles by name: $query");

    List<AppProfile> results = [];

    if (query.trim().isEmpty) {
      return results;
    }

    try {
      // Firestore doesn't support native case-insensitive search,
      // so we use a range query with lowercased searchName field
      final searchKey = query.toLowerCase().trim();
      final endKey = '$searchKey\uf8ff'; // Unicode high character for range end

      QuerySnapshot querySnapshot = await profileReference
          .where('searchName', isGreaterThanOrEqualTo: searchKey)
          .where('searchName', isLessThanOrEqualTo: endKey)
          .limit(limit)
          .get();

      for (var doc in querySnapshot.docs) {
        if (!doc.exists) continue;
        AppProfile profile = AppProfile.fromJSON(doc.data());
        profile.id = doc.id;
        results.add(profile);
      }

      // OPTIMIZED: Also try name field with range query as secondary search
      // Try both original case and capitalized version for better matching
      if (results.isEmpty) {
        final trimmedQuery = query.trim();

        // Try with original input case first
        var nameQuerySnapshot = await profileReference
            .where(
              AppFirestoreConstants.name,
              isGreaterThanOrEqualTo: trimmedQuery,
            )
            .where(
              AppFirestoreConstants.name,
              isLessThanOrEqualTo: '$trimmedQuery\uf8ff',
            )
            .limit(limit)
            .get();

        for (var doc in nameQuerySnapshot.docs) {
          if (!doc.exists) continue;
          AppProfile profile = AppProfile.fromJSON(doc.data());
          profile.id = doc.id;
          results.add(profile);
        }

        // If no results, try with capitalized first letter (e.g., "yori" -> "Yori")
        if (results.isEmpty && trimmedQuery.isNotEmpty) {
          final capitalizedQuery =
              trimmedQuery[0].toUpperCase() +
              trimmedQuery.substring(1).toLowerCase();
          if (capitalizedQuery != trimmedQuery) {
            nameQuerySnapshot = await profileReference
                .where(
                  AppFirestoreConstants.name,
                  isGreaterThanOrEqualTo: capitalizedQuery,
                )
                .where(
                  AppFirestoreConstants.name,
                  isLessThanOrEqualTo: '$capitalizedQuery\uf8ff',
                )
                .limit(limit)
                .get();

            for (var doc in nameQuerySnapshot.docs) {
              if (!doc.exists) continue;
              AppProfile profile = AppProfile.fromJSON(doc.data());
              profile.id = doc.id;
              results.add(profile);
            }
          }
        }

        // Also try all uppercase (e.g., "yori" -> "YORI")
        if (results.isEmpty && trimmedQuery.isNotEmpty) {
          final upperQuery = trimmedQuery.toUpperCase();
          if (upperQuery != trimmedQuery) {
            nameQuerySnapshot = await profileReference
                .where(
                  AppFirestoreConstants.name,
                  isGreaterThanOrEqualTo: upperQuery,
                )
                .where(
                  AppFirestoreConstants.name,
                  isLessThanOrEqualTo: '$upperQuery\uf8ff',
                )
                .limit(limit)
                .get();

            for (var doc in nameQuerySnapshot.docs) {
              if (!doc.exists) continue;
              AppProfile profile = AppProfile.fromJSON(doc.data());
              profile.id = doc.id;
              results.add(profile);
            }
          }
        }
      }

      AppConfig.logger.d("Found ${results.length} profiles matching '$query'");
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'searchByName',
      );
    }

    return results;
  }

  /// SCRIPT DE MIGRACIÓN: Ejecutar UNA SOLA VEZ para curar los perfiles legacy.
  Future<void> backfillAllProfileIds() async {
    if (PublicCatalogReadPolicy.enabled) return;
    AppConfig.logger.i("Iniciando script de migración de IDs para perfiles...");

    try {
      // 1. Obtener TODOS los perfiles usando collectionGroup
      final querySnapshot = await FirebaseFirestore.instance
          .collectionGroup(AppFirestoreCollectionConstants.profiles)
          .get();

      final docs = querySnapshot.docs;
      AppConfig.logger.i(
        "Se encontraron ${docs.length} perfiles en la base de datos.",
      );

      // 2. Preparar el Batch (Lotes de máximo 500 operaciones permitidas por Firebase)
      var batch = FirebaseFirestore.instance.batch();
      int operationCount = 0;
      int totalUpdated = 0;

      for (var doc in docs) {
        final data = doc.data();
        final docId = doc.id;

        // 3. OPTIMIZACIÓN DE COSTOS: Solo actualizar si NO tiene el ID o está mal
        if (!data.containsKey('id') || data['id'] != docId) {
          batch.update(doc.reference, {'id': docId});
          operationCount++;
          totalUpdated++;

          // 4. Si llegamos a 500 operaciones, hacemos commit y creamos un nuevo batch
          if (operationCount == 500) {
            await batch.commit();
            AppConfig.logger.i("Lote de 500 perfiles actualizado...");

            // Reiniciar el batch para los siguientes 500
            batch = FirebaseFirestore.instance.batch();
            operationCount = 0;
          }
        }
      }

      // 5. Hacer commit de los documentos restantes (si quedaron menos de 500 al final)
      if (operationCount > 0) {
        await batch.commit();
      }

      AppConfig.logger.i(
        "¡Migración completada! Se corrigieron $totalUpdated perfiles legacy.",
      );
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'backfillAllProfileIds',
      );
    }
  }
}
