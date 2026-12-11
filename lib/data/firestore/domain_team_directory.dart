import 'package:cloud_firestore/cloud_firestore.dart';

import '../../app_properties.dart';
import '../../domain/model/domain_team_member.dart';
import '../../utils/enums/user_role.dart';
import '../../utils/neom_error_logger.dart';
import 'constants/app_firestore_collection_constants.dart';
import 'core_firestore_guard.dart';

/// Shared automatic corporate-domain team directory across Open Neom modules.
///
/// Discovers every active (`isBanned != true`) account in Firestore `users`
/// whose email belongs to the active administrative domain (`@emxi.org`,
/// `@gigmeout.com`, `@itzli.mx`, `@blup.mx`, etc.) so teammates are
/// automatically eligible for:
/// - Administrative roles (`UserRole`) without manual roster duplication.
/// - Kanban task assignments (`neom_kanban`).
/// - Corporate domain mailboxes & supervisory hierarchy (`neom_mail`).
/// - Internal Team Chat directory & `@mentions` (`neom_inbox`).
class DomainTeamDirectory {
  DomainTeamDirectory._();

  /// Active administrative domain set by host apps (e.g. `emxi.org`).
  static String activeDomain = '';

  static const List<String> _staffRoleQueryValues = <String>[
    'superAdmin',
    'admin',
    'developer',
    'erp',
    'pos',
    'support',
    'editor',
  ];

  static final Map<String, List<DomainTeamMember>> _cache =
      <String, List<DomainTeamMember>>{};

  /// Normalizes a raw domain, `@domain`, `admin.domain`, or URL into its bare
  /// lowercase root corporate domain (e.g. `https://admin.emxi.org/` -> `emxi.org`).
  static String normalizeDomain(String raw) {
    var clean = raw.trim().toLowerCase();
    if (clean.isEmpty) return '';
    if (clean.startsWith('http://') || clean.startsWith('https://')) {
      final parsed = Uri.tryParse(clean);
      clean = (parsed?.host ?? clean).trim().toLowerCase();
    }
    if (clean.startsWith('@')) {
      clean = clean.substring(1).trim();
    }
    final slashIdx = clean.indexOf('/');
    if (slashIdx > 0) clean = clean.substring(0, slashIdx);
    if (clean.startsWith('www.')) clean = clean.substring(4);
    if (clean.startsWith('admin.')) clean = clean.substring(6);
    return clean;
  }

  /// Resolves the active corporate domain from [explicitDomain], [activeDomain],
  /// or `AppProperties.getSiteUrl()` as fallback.
  static String resolveEffectiveDomain({String? explicitDomain}) {
    final fromExplicit = normalizeDomain(explicitDomain ?? '');
    if (fromExplicit.isNotEmpty) return fromExplicit;
    final fromActive = normalizeDomain(activeDomain);
    if (fromActive.isNotEmpty) return fromActive;
    try {
      return normalizeDomain(AppProperties.getSiteUrl());
    } catch (_) {
      return '';
    }
  }

  /// Strict `@<domain>` anchor check (immune to lookalike domains such as
  /// `fake@evil-emxi.org`).
  static bool matchesDomainEmail(String email, String domain) {
    final cleanEmail = email.trim().toLowerCase();
    final cleanDomain = normalizeDomain(domain);
    if (cleanEmail.isEmpty || cleanDomain.isEmpty) return false;
    final atIdx = cleanEmail.indexOf('@');
    if (atIdx <= 0) return false;
    return cleanEmail.substring(atIdx + 1) == cleanDomain;
  }

  /// Clears cached team members (e.g. on sign-out or tenant switch).
  static void clearCache({String? domain}) {
    if (domain == null || domain.trim().isEmpty) {
      _cache.clear();
    } else {
      _cache.remove(normalizeDomain(domain));
    }
  }

  /// Filters, deduplicates, tags [isCurrentUser], and orders raw members for a
  /// given corporate [domain]. Pure function for unit testing & offline reuse.
  static List<DomainTeamMember> normalizeMembers(
    Iterable<DomainTeamMember> raw, {
    required String domain,
    bool includeBanned = false,
    String currentUserId = '',
    String currentProfileId = '',
    String currentUserEmail = '',
  }) {
    final cleanDomain = normalizeDomain(domain);
    if (cleanDomain.isEmpty) return const <DomainTeamMember>[];

    final myUid = currentUserId.trim();
    final myPid = currentProfileId.trim();
    final myEmail = currentUserEmail.trim().toLowerCase();
    final byEmail = <String, DomainTeamMember>{};

    for (final m in raw) {
      if (!includeBanned && m.isBanned) continue;
      final email = m.email.trim().toLowerCase();
      if (!matchesDomainEmail(email, cleanDomain)) continue;

      final isSelf = m.isCurrentUser ||
          (myEmail.isNotEmpty && email == myEmail) ||
          (myUid.isNotEmpty && m.userId == myUid) ||
          (myPid.isNotEmpty && m.profileId == myPid);
      final normalized = m.copyWith(email: email, isCurrentUser: isSelf);
      final existing = byEmail[email];
      if (existing == null ||
          (!existing.hasStaffRole && normalized.hasStaffRole) ||
          (existing.profileId.isEmpty && normalized.profileId.isNotEmpty)) {
        byEmail[email] = normalized;
      }
    }

    final list = byEmail.values.toList()
      ..sort((a, b) {
        if (a.hasStaffRole != b.hasStaffRole) {
          return a.hasStaffRole ? -1 : 1;
        }
        if (a.role.value != b.role.value) {
          return b.role.value.compareTo(a.role.value);
        }
        return a.displayName
            .toLowerCase()
            .compareTo(b.displayName.toLowerCase());
      });
    return list;
  }

  /// Loads all active `@<domain>` accounts directly from Firestore `users`
  /// (session-cached per domain unless [forceRefresh] is true).
  static Future<List<DomainTeamMember>> loadForDomain(
    String domain, {
    bool forceRefresh = false,
    bool includeBanned = false,
    String currentUserId = '',
    String currentProfileId = '',
    String currentUserEmail = '',
    FirebaseFirestore? firestore,
  }) async {
    final cleanDomain = normalizeDomain(domain);
    if (cleanDomain.isEmpty) return const <DomainTeamMember>[];

    if (!forceRefresh &&
        !includeBanned &&
        firestore == null &&
        _cache.containsKey(cleanDomain)) {
      return normalizeMembers(
        _cache[cleanDomain]!,
        domain: cleanDomain,
        currentUserId: currentUserId,
        currentProfileId: currentProfileId,
        currentUserEmail: currentUserEmail,
      );
    }

    final db = firestore ?? FirebaseFirestore.instance;
    final usersRef = db.collection(AppFirestoreCollectionConstants.users);
    final raw = <DomainTeamMember>[];
    final seenUids = <String>{};

    void ingest(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
      if (!seenUids.add(doc.id)) return;
      final data = doc.data();
      final email = (data['email'] ?? '').toString().trim().toLowerCase();
      if (!matchesDomainEmail(email, cleanDomain)) return;
      final isBanned = data['isBanned'] == true;
      if (!includeBanned && isBanned) return;

      final fullName = (data['name'] ?? '').toString().trim();
      final first = (data['firstName'] ?? '').toString().trim();
      final last = (data['lastName'] ?? '').toString().trim();
      final resolvedName =
          fullName.isNotEmpty ? fullName : '$first $last'.trim();

      raw.add(
        DomainTeamMember(
          userId: doc.id,
          profileId: (data['currentProfileId'] ?? '').toString().trim(),
          name: resolvedName,
          email: email,
          photoUrl: (data['photoUrl'] ?? '').toString().trim(),
          role: DomainTeamMember.parseRole(data['userRole']?.toString()),
          isBanned: isBanned,
          isVerified: data['isVerified'] == true,
          lastTimeOn: int.tryParse((data['lastTimeOn'] ?? '0').toString()) ?? 0,
        ),
      );
    }

    try {
      // Pass 1: fast indexed query of staff & editor roles.
      final staffSnap = await usersRef
          .where('userRole', whereIn: _staffRoleQueryValues)
          .limit(250)
          .get();
      for (final doc in staffSnap.docs) {
        ingest(doc);
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'DomainTeamDirectory.loadStaffPass',
      );
    }

    try {
      // Pass 2: bounded scan (<= 2,500 users) so active `@<domain>` accounts
      // still awaiting role assignment (`subscriber`) appear automatically too.
      final countSnap = await usersRef.count().get();
      final total = countSnap.count ?? 0;
      if (total > 0 && total <= 2500) {
        final allSnap = await usersRef.limit(2500).get();
        for (final doc in allSnap.docs) {
          ingest(doc);
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'DomainTeamDirectory.loadDomainPass',
      );
    }

    final normalized = normalizeMembers(
      raw,
      domain: cleanDomain,
      includeBanned: includeBanned,
      currentUserId: currentUserId,
      currentProfileId: currentProfileId,
      currentUserEmail: currentUserEmail,
    );
    if (!includeBanned && firestore == null) {
      _cache[cleanDomain] = normalized;
    }
    return normalized;
  }

  /// Updates an active domain member's administrative [UserRole] directly on
  /// `users/{userId}` and refreshes the cached directory.
  static Future<void> updateMemberRole({
    required String userId,
    required UserRole newRole,
    FirebaseFirestore? firestore,
  }) async {
    final cleanId = userId.trim();
    if (cleanId.isEmpty || cleanId.contains('/')) {
      throw ArgumentError.value(userId, 'userId', 'Invalid user ID');
    }
    final db = firestore ?? FirebaseFirestore.instance;
    await CoreFirestoreGuard.guardWrite(
      () => db
          .collection(AppFirestoreCollectionConstants.users)
          .doc(cleanId)
          .update(<String, dynamic>{'userRole': newRole.name}),
      tag: 'DomainTeamDirectory.updateMemberRole',
    );
    clearCache();
  }

  /// Matches an `erpExpenses` payroll document (`category == 'nomina'`) against
  /// a staff member's email or full name across `vendor`, `concept`,
  /// `description`, and `details` (accent-insensitive).
  static bool matchesPayrollRecord({
    required Map<String, dynamic> expenseData,
    required String userName,
    required String userEmail,
  }) {
    final cat = (expenseData['category'] ?? '').toString().trim().toLowerCase();
    if (cat != 'nomina' && cat != 'nómina') return false;

    final hay = _foldAccents(
      '${expenseData['vendor'] ?? ''} '
      '${expenseData['concept'] ?? ''} '
      '${expenseData['description'] ?? ''} '
      '${expenseData['details'] ?? ''}',
    );
    if (hay.trim().isEmpty) return false;

    final cleanEmail = userEmail.trim().toLowerCase();
    if (cleanEmail.isNotEmpty && hay.contains(cleanEmail)) return true;

    final foldedName = _foldAccents(userName);
    if (foldedName.length >= 4 && hay.contains(foldedName)) return true;

    final nameTokens = foldedName
        .split(RegExp(r'\s+'))
        .where((t) => t.length >= 3)
        .toList();
    if (nameTokens.length >= 2) {
      final firstAndLastMatch =
          hay.contains(nameTokens.first) && hay.contains(nameTokens.last);
      if (firstAndLastMatch) return true;
    }

    if (cleanEmail.contains('@')) {
      final local = _foldAccents(cleanEmail.split('@').first);
      if (local.length >= 4 &&
          !const <String>{'admin', 'hola', 'soporte', 'ventas', 'contacto'}
              .contains(local)) {
        final pattern = RegExp(
          '(^|[^a-z0-9])${RegExp.escape(local)}([^a-z0-9]|\$)',
        );
        if (pattern.hasMatch(hay)) return true;
      }
    }

    return false;
  }

  static String _foldAccents(String input) {
    return input
        .trim()
        .toLowerCase()
        .replaceAll('á', 'a')
        .replaceAll('é', 'e')
        .replaceAll('í', 'i')
        .replaceAll('ó', 'o')
        .replaceAll('ú', 'u')
        .replaceAll('ü', 'u')
        .replaceAll('ñ', 'n');
  }
}
