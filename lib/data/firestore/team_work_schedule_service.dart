import 'package:cloud_firestore/cloud_firestore.dart';

import '../../domain/model/domain_team_member.dart';
import '../../domain/model/team_work_schedule.dart';
import '../../domain/model/team_work_trend.dart';
import '../../utils/neom_error_logger.dart';
import 'domain_team_directory.dart';
import 'team_work_trend_service.dart';

/// Shared, domain-agnostic Firestore service backing the weekly work schedule,
/// RH / higher-`UserRole` hours approval, early-exit & day-off logbook
/// ("Bitácora"), and real team-effort cross-reference across all Open Neom apps.
///
/// Persists cleanly on each collaborator's existing `erpAgents/{docId}` record
/// (zero new Firestore collections or security rules changes required).
class TeamWorkScheduleService {
  TeamWorkScheduleService._();

  static const int maxStoredExceptions = 60;
  static const Duration _cacheTtl = Duration(minutes: 2);
  static final Map<String, _CachedScheduleData> _rawCache =
      <String, _CachedScheduleData>{};

  static void clearCache({String? domain}) {
    if (domain == null || domain.trim().isEmpty) {
      _rawCache.clear();
    } else {
      _rawCache.remove(DomainTeamDirectory.normalizeDomain(domain));
    }
  }

  /// Pure deterministic assembler combining `@<domain>` members, raw `erpAgents`
  /// documents, and optional [TeamWorkHighlightsSnapshot] into a
  /// [TeamWeeklyScheduleSnapshot] for the week containing [weekDate].
  static TeamWeeklyScheduleSnapshot computeSnapshot({
    required String domain,
    required List<DomainTeamMember> members,
    List<Map<String, dynamic>> agentDocs = const <Map<String, dynamic>>[],
    TeamWorkHighlightsSnapshot? workHighlights,
    DateTime? weekDate,
    DateTime? now,
  }) {
    final cleanDomain = DomainTeamDirectory.normalizeDomain(domain);
    final refNow = now ?? DateTime.now();
    final weekStart = MemberWorkScheduleRecord.startOfWeek(weekDate ?? refNow);

    final agentByEmail = <String, Map<String, dynamic>>{};
    final agentByUid = <String, Map<String, dynamic>>{};
    for (final a in agentDocs) {
      final email = (a['email'] ?? '').toString().trim().toLowerCase();
      final uid = (a['userId'] ?? '').toString().trim();
      if (email.isNotEmpty) agentByEmail[email] = a;
      if (uid.isNotEmpty) agentByUid[uid] = a;
    }

    final trendByEmail = <String, MemberWorkTrendReport>{};
    if (workHighlights != null) {
      for (final rep in workHighlights.memberReports) {
        trendByEmail[rep.member.email.trim().toLowerCase()] = rep;
      }
    }

    final records = <MemberWorkScheduleRecord>[];
    for (final member in members) {
      if (!member.isActiveEligible) continue;
      final cleanEmail = member.email.trim().toLowerCase();
      if (cleanEmail.isEmpty) continue;

      final agentDoc = agentByEmail[cleanEmail] ?? agentByUid[member.userId];
      final agreement = agentDoc != null
          ? WorkAgreementSpec.fromAgentMap(agentDoc)
          : WorkAgreementSpec.fromContract(
              member.hasStaffRole ? 'tiempo_completo' : 'medio_tiempo',
            );
      final agentDocId =
          (agentDoc?['_docId'] ?? agentDoc?['id'] ?? '').toString().trim();

      final parsedWeekly = _parseWeeklySchedule(
        agentDoc?['weeklyWorkSchedule'],
        fallbackAgreement: agreement,
      );
      final parsedExceptions = _parseExceptions(agentDoc?['scheduleExceptions']);

      records.add(
        MemberWorkScheduleRecord(
          member: member,
          agentDocId: agentDocId,
          agreement: agreement,
          weeklyDays: parsedWeekly.days,
          hasCustomSchedule: parsedWeekly.isCustom,
          exceptions: parsedExceptions,
          approvedHoursBy:
              (agentDoc?['scheduleApprovedBy'] ?? '').toString().trim(),
          approvedHoursAt: _parseInt(agentDoc?['scheduleApprovedAt']),
          scheduleUpdatedAt: _parseInt(agentDoc?['scheduleUpdatedAt']),
          trendReport: trendByEmail[cleanEmail],
        ),
      );
    }

    // Sort: highest role / most active first, then alphabetically.
    records.sort((a, b) {
      final r = b.member.role.value.compareTo(a.member.role.value);
      if (r != 0) return r;
      return a.member.displayName
          .toLowerCase()
          .compareTo(b.member.displayName.toLowerCase());
    });

    return TeamWeeklyScheduleSnapshot(
      domain: cleanDomain,
      weekStart: weekStart,
      generatedAt: refNow,
      records: records,
    );
  }

  /// Loads the live [TeamWeeklyScheduleSnapshot] for [domain] (auto-resolved
  /// from the active tenant when omitted) and [weekDate].
  static Future<TeamWeeklyScheduleSnapshot> loadTeamScheduleSnapshot({
    String? domain,
    DateTime? weekDate,
    bool includeWorkTrends = true,
    bool forceRefresh = false,
    FirebaseFirestore? firestore,
  }) async {
    final resolvedDomain = DomainTeamDirectory.resolveEffectiveDomain(
      explicitDomain: domain,
    );
    final refNow = DateTime.now();
    final weekStart = MemberWorkScheduleRecord.startOfWeek(weekDate ?? refNow);
    if (resolvedDomain.isEmpty) {
      return TeamWeeklyScheduleSnapshot(
        domain: '',
        weekStart: weekStart,
        generatedAt: refNow,
        records: const <MemberWorkScheduleRecord>[],
      );
    }

    final useCache = firestore == null && !forceRefresh;
    final cached = _rawCache[resolvedDomain];
    List<DomainTeamMember> members;
    List<Map<String, dynamic>> agentDocs;
    TeamWorkHighlightsSnapshot? highlights;

    if (useCache &&
        cached != null &&
        refNow.difference(cached.fetchedAt) < _cacheTtl) {
      members = cached.members;
      agentDocs = cached.agentDocs;
      highlights = cached.highlights;
    } else {
      final db = firestore ?? FirebaseFirestore.instance;
      final membersFuture = DomainTeamDirectory.loadForDomain(
        resolvedDomain,
        forceRefresh: forceRefresh,
        firestore: firestore,
      );
      final agentsFuture = _safeGetDocs(
        () => db.collection('erpAgents').limit(150).get(),
      );
      final trendsFuture = includeWorkTrends
          ? TeamWorkTrendService.loadForDomain(
              resolvedDomain,
              forceRefresh: forceRefresh,
              firestore: firestore,
            ).catchError((Object _) => TeamWorkHighlightsSnapshot(
                domain: resolvedDomain,
                generatedAtMs: refNow.millisecondsSinceEpoch,
                windowDays: 14,
              ))
          : Future<TeamWorkHighlightsSnapshot?>.value(null);

      members = await membersFuture;
      agentDocs = await agentsFuture;
      highlights = await trendsFuture;

      if (firestore == null) {
        _rawCache[resolvedDomain] = _CachedScheduleData(
          members: members,
          agentDocs: agentDocs,
          highlights: highlights,
          fetchedAt: refNow,
        );
      }
    }

    return computeSnapshot(
      domain: resolvedDomain,
      members: members,
      agentDocs: agentDocs,
      workHighlights: highlights,
      weekDate: weekStart,
      now: refNow,
    );
  }

  /// Saves a collaborator's Mon–Sun weekly schedule distribution (`weeklyWorkSchedule`).
  static Future<String> saveMemberWeeklySchedule({
    required MemberWorkScheduleRecord record,
    required Map<String, WorkDaySchedule> weeklyDays,
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final docId = await _resolveOrBuildAgentDocId(db, record);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final scheduleMap = <String, dynamic>{
      for (final key in kWorkWeekdays)
        key: (weeklyDays[key] ?? WorkDaySchedule(weekday: key)).toMap(),
    };

    await _upsertAgentFields(
      db: db,
      docId: docId,
      record: record,
      fields: <String, dynamic>{
        'weeklyWorkSchedule': scheduleMap,
        'scheduleUpdatedAt': nowMs,
        'updatedAt': nowMs,
      },
    );
    clearCache();
    return docId;
  }

  /// Saves RH / higher-`UserRole` approved weekly hours & labor agreement on
  /// `erpAgents/{docId}` with full approver audit trail.
  static Future<String> saveApprovedHours({
    required MemberWorkScheduleRecord record,
    required WorkAgreementSpec agreement,
    required String approverName,
    required String approverEmail,
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final docId = await _resolveOrBuildAgentDocId(db, record);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final stamp = approverName.trim().isNotEmpty
        ? (approverEmail.trim().isNotEmpty
            ? '${approverName.trim()} <${approverEmail.trim().toLowerCase()}>'
            : approverName.trim())
        : approverEmail.trim().toLowerCase();

    await _upsertAgentFields(
      db: db,
      docId: docId,
      record: record,
      fields: <String, dynamic>{
        'contractType': agreement.contractType,
        'workMode': agreement.workMode,
        'hrStatus': agreement.hrStatus,
        'expectedDaysPerWeek': agreement.expectedDaysPerWeek,
        'expectedHoursPerWeek': agreement.expectedHoursPerWeek,
        'expectedWeeklyActions': agreement.expectedWeeklyActions,
        if (agreement.positionTitle.isNotEmpty)
          'positionTitle': agreement.positionTitle,
        if (agreement.teamArea.isNotEmpty) 'teamArea': agreement.teamArea,
        'scheduleApprovedBy': stamp,
        'scheduleApprovedAt': nowMs,
        'updatedAt': nowMs,
      },
    );
    clearCache();
    TeamWorkTrendService.clearCache();
    return docId;
  }

  /// Appends a dated exception (`Salir temprano`, `Día libre`, `Llegar tarde`,
  /// `Horas extra`, `Cambio de modalidad`) into the collaborator's logbook.
  static Future<String> addScheduleException({
    required MemberWorkScheduleRecord record,
    required WorkScheduleException exception,
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final docId = await _resolveOrBuildAgentDocId(db, record);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nextList = <WorkScheduleException>[
      exception,
      ...record.exceptions.where((e) => e.id != exception.id),
    ]..sort((a, b) {
        final d = b.date.compareTo(a.date);
        return d != 0 ? d : b.createdAt.compareTo(a.createdAt);
      });

    final capped = nextList
        .take(maxStoredExceptions)
        .map((e) => e.toMap())
        .toList();

    await _upsertAgentFields(
      db: db,
      docId: docId,
      record: record,
      fields: <String, dynamic>{
        'scheduleExceptions': capped,
        'scheduleUpdatedAt': nowMs,
        'updatedAt': nowMs,
      },
    );
    clearCache();
    return docId;
  }

  /// Approves or rejects a pending schedule exception (called by RH or a higher
  /// `UserRole`).
  static Future<String> reviewScheduleException({
    required MemberWorkScheduleRecord record,
    required String exceptionId,
    required WorkScheduleExceptionStatus status,
    required String reviewerName,
    required String reviewerEmail,
    String reviewNote = '',
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final docId = await _resolveOrBuildAgentDocId(db, record);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final updated = record.exceptions.map((ex) {
      if (ex.id != exceptionId) return ex;
      return ex.copyWith(
        status: status,
        reviewedByName: reviewerName.trim(),
        reviewedByEmail: reviewerEmail.trim().toLowerCase(),
        reviewedAt: nowMs,
        reviewNote: reviewNote.trim(),
      );
    }).toList();

    await _upsertAgentFields(
      db: db,
      docId: docId,
      record: record,
      fields: <String, dynamic>{
        'scheduleExceptions': updated
            .take(maxStoredExceptions)
            .map((e) => e.toMap())
            .toList(),
        'updatedAt': nowMs,
      },
    );
    clearCache();
    return docId;
  }

  /// Deletes a logbook exception entry by [exceptionId].
  static Future<String> deleteScheduleException({
    required MemberWorkScheduleRecord record,
    required String exceptionId,
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final docId = await _resolveOrBuildAgentDocId(db, record);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final remaining = record.exceptions
        .where((ex) => ex.id != exceptionId)
        .take(maxStoredExceptions)
        .map((e) => e.toMap())
        .toList();

    await _upsertAgentFields(
      db: db,
      docId: docId,
      record: record,
      fields: <String, dynamic>{
        'scheduleExceptions': remaining,
        'updatedAt': nowMs,
      },
    );
    clearCache();
    return docId;
  }

  static Future<String> _resolveOrBuildAgentDocId(
    FirebaseFirestore db,
    MemberWorkScheduleRecord record,
  ) async {
    if (record.agentDocId.trim().isNotEmpty) return record.agentDocId.trim();
    final cleanEmail = record.member.email.trim().toLowerCase();
    if (cleanEmail.isNotEmpty) {
      try {
        final byEmail = await db
            .collection('erpAgents')
            .where('email', isEqualTo: cleanEmail)
            .limit(1)
            .get();
        if (byEmail.docs.isNotEmpty) return byEmail.docs.first.id;
      } catch (_) {}
    }
    final safeUid = record.member.userId
        .trim()
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return safeUid.isNotEmpty
        ? 'staff_$safeUid'
        : 'staff_${DateTime.now().millisecondsSinceEpoch}';
  }

  static Future<void> _upsertAgentFields({
    required FirebaseFirestore db,
    required String docId,
    required MemberWorkScheduleRecord record,
    required Map<String, dynamic> fields,
  }) async {
    try {
      final ref = db.collection('erpAgents').doc(docId);
      final snap = await ref.get();
      if (snap.exists) {
        await ref.update(fields);
      } else {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await ref.set(<String, dynamic>{
          'id': docId,
          'name': record.member.displayName,
          'internalName': record.member.displayName,
          'initials': record.member.initials,
          'email': record.member.email.trim().toLowerCase(),
          'userId': record.member.userId,
          'photoUrl': record.member.photoUrl,
          'isActive': !record.member.isBanned,
          'contractType': record.agreement.contractType,
          'workMode': record.agreement.workMode,
          'hrStatus': record.agreement.hrStatus,
          'expectedDaysPerWeek': record.agreement.expectedDaysPerWeek,
          'expectedHoursPerWeek': record.agreement.expectedHoursPerWeek,
          'expectedWeeklyActions': record.agreement.expectedWeeklyActions,
          'createdAt': nowMs,
          ...fields,
        }, SetOptions(merge: true));
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'TeamWorkScheduleService._upsertAgentFields',
      );
      rethrow;
    }
  }

  static ({Map<String, WorkDaySchedule> days, bool isCustom})
      _parseWeeklySchedule(
    dynamic raw, {
    required WorkAgreementSpec fallbackAgreement,
  }) {
    if (raw is Map && raw.isNotEmpty) {
      final out = <String, WorkDaySchedule>{};
      for (final key in kWorkWeekdays) {
        final entry = raw[key];
        if (entry is Map) {
          out[key] = WorkDaySchedule.fromMap(
            key,
            Map<String, dynamic>.from(entry),
          );
        } else {
          out[key] = WorkDaySchedule(weekday: key, enabled: false);
        }
      }
      return (days: out, isCustom: true);
    }
    return (
      days: WorkDaySchedule.defaultForAgreement(fallbackAgreement),
      isCustom: false,
    );
  }

  static List<WorkScheduleException> _parseExceptions(dynamic raw) {
    if (raw is! Iterable) return const <WorkScheduleException>[];
    final list = <WorkScheduleException>[];
    for (final item in raw) {
      if (item is Map) {
        final parsed =
            WorkScheduleException.fromMap(Map<String, dynamic>.from(item));
        if (parsed.date.isNotEmpty) list.add(parsed);
      }
    }
    list.sort((a, b) {
      final d = b.date.compareTo(a.date);
      return d != 0 ? d : b.createdAt.compareTo(a.createdAt);
    });
    return list;
  }

  static Future<List<Map<String, dynamic>>> _safeGetDocs(
    Future<QuerySnapshot<Map<String, dynamic>>> Function() query,
  ) async {
    try {
      final snap = await query();
      return snap.docs
          .map((d) => <String, dynamic>{...d.data(), '_docId': d.id})
          .toList();
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  static int _parseInt(dynamic raw) {
    if (raw is Timestamp) return raw.millisecondsSinceEpoch;
    if (raw is num && raw.isFinite) return raw.toInt();
    return int.tryParse((raw ?? '').toString().trim()) ?? 0;
  }
}

class _CachedScheduleData {
  const _CachedScheduleData({
    required this.members,
    required this.agentDocs,
    required this.highlights,
    required this.fetchedAt,
  });

  final List<DomainTeamMember> members;
  final List<Map<String, dynamic>> agentDocs;
  final TeamWorkHighlightsSnapshot? highlights;
  final DateTime fetchedAt;
}
