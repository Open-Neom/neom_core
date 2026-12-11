import '../../utils/enums/user_role.dart';
import 'domain_team_member.dart';
import 'team_work_trend.dart';

/// Canonical Monday-to-Sunday weekday keys shared across `neom_calendar` and
/// `neom_core`.
const List<String> kWorkWeekdays = <String>[
  'monday',
  'tuesday',
  'wednesday',
  'thursday',
  'friday',
  'saturday',
  'sunday',
];

const Map<String, String> kWorkWeekdayLabels = <String, String>{
  'monday': 'Lunes',
  'tuesday': 'Martes',
  'wednesday': 'Miércoles',
  'thursday': 'Jueves',
  'friday': 'Viernes',
  'saturday': 'Sábado',
  'sunday': 'Domingo',
};

const Map<String, String> kWorkWeekdayShortLabels = <String, String>{
  'monday': 'Lun',
  'tuesday': 'Mar',
  'wednesday': 'Mié',
  'thursday': 'Jue',
  'friday': 'Vie',
  'saturday': 'Sáb',
  'sunday': 'Dom',
};

/// Types of dated entries recorded in the team's weekly schedule logbook
/// ("Bitácora de horarios, permisos y esfuerzo").
enum WorkScheduleExceptionType {
  earlyExit('early_exit', 'Salir temprano'),
  dayOff('day_off', 'Día libre / No trabajar'),
  lateArrival('late_arrival', 'Llegar tarde'),
  extraHours('extra_hours', 'Horas extra / Compensación'),
  remoteChange('remote_change', 'Cambio de modalidad');

  final String value;
  final String label;
  const WorkScheduleExceptionType(this.value, this.label);

  static WorkScheduleExceptionType fromString(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final v in values) {
      if (v.value == clean) return v;
    }
    return WorkScheduleExceptionType.earlyExit;
  }
}

/// Approval lifecycle for a dated schedule exception.
enum WorkScheduleExceptionStatus {
  pending('pending', 'Pendiente'),
  approved('approved', 'Aprobado'),
  rejected('rejected', 'Rechazado');

  final String value;
  final String label;
  const WorkScheduleExceptionStatus(this.value, this.label);

  static WorkScheduleExceptionStatus fromString(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final v in values) {
      if (v.value == clean) return v;
    }
    return WorkScheduleExceptionStatus.pending;
  }
}

/// One weekday block in a collaborator's weekly schedule.
class WorkDaySchedule {
  final String weekday;
  final bool enabled;
  final String start; // HH:mm
  final String end; // HH:mm
  final int breakMinutes;

  const WorkDaySchedule({
    required this.weekday,
    this.enabled = false,
    this.start = '09:00',
    this.end = '18:00',
    this.breakMinutes = 60,
  });

  /// Parses `HH:mm` into minutes since midnight (`0..1439`), returning null if invalid.
  static int? parseTimeMinutes(String raw) {
    final clean = raw.trim();
    final parts = clean.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return null;
    }
    return h * 60 + m;
  }

  static String formatMinutes(int totalMinutes) {
    final clamped = totalMinutes.clamp(0, 23 * 60 + 59);
    final h = (clamped ~/ 60).toString().padLeft(2, '0');
    final m = (clamped % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }

  /// Net planned working hours for this day (subtracting meal/break time).
  double get netHours {
    if (!enabled) return 0;
    final s = parseTimeMinutes(start);
    final e = parseTimeMinutes(end);
    if (s == null || e == null || e <= s) return 0;
    final netMin = (e - s - breakMinutes.clamp(0, 240)).clamp(0, 24 * 60);
    return double.parse((netMin / 60.0).toStringAsFixed(2));
  }

  WorkDaySchedule copyWith({
    bool? enabled,
    String? start,
    String? end,
    int? breakMinutes,
  }) {
    return WorkDaySchedule(
      weekday: weekday,
      enabled: enabled ?? this.enabled,
      start: start ?? this.start,
      end: end ?? this.end,
      breakMinutes: breakMinutes ?? this.breakMinutes,
    );
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'enabled': enabled,
        'start': start,
        'end': end,
        'breakMinutes': breakMinutes.clamp(0, 240),
      };

  factory WorkDaySchedule.fromMap(String weekday, Map<String, dynamic> map) {
    final rawBreak = map['breakMinutes'];
    final breakMin = rawBreak is num
        ? rawBreak.toInt()
        : int.tryParse((rawBreak ?? '60').toString()) ?? 60;
    final start = (map['start'] ?? '09:00').toString().trim();
    final end = (map['end'] ?? '18:00').toString().trim();
    return WorkDaySchedule(
      weekday: weekday,
      enabled: map['enabled'] == true,
      start: parseTimeMinutes(start) != null ? start : '09:00',
      end: parseTimeMinutes(end) != null ? end : '18:00',
      breakMinutes: breakMin.clamp(0, 240),
    );
  }

  /// Builds a clean default Mon–Sun schedule distributed to match [agreement]'s
  /// approved weekly hours and expected active days.
  static Map<String, WorkDaySchedule> defaultForAgreement(
    WorkAgreementSpec agreement,
  ) {
    final days = agreement.expectedDaysPerWeek.clamp(1, 7);
    final totalHours = agreement.expectedHoursPerWeek.clamp(1.0, 70.0);
    final perDayHours = totalHours / days;
    final breakMin = perDayHours >= 6.0 ? 60 : 0;
    final startMin = 9 * 60; // 09:00
    final endMin =
        (startMin + (perDayHours * 60).round() + breakMin).clamp(startMin + 60, 22 * 60);
    final startStr = formatMinutes(startMin);
    final endStr = formatMinutes(endMin);

    final out = <String, WorkDaySchedule>{};
    for (var i = 0; i < kWorkWeekdays.length; i++) {
      final key = kWorkWeekdays[i];
      out[key] = WorkDaySchedule(
        weekday: key,
        enabled: i < days,
        start: startStr,
        end: endStr,
        breakMinutes: breakMin,
      );
    }
    return out;
  }
}

/// Dated exception / logbook entry (early exit, day off, late arrival, extra
/// hours / compensation, or modality change) persisted in `erpAgents.scheduleExceptions`.
class WorkScheduleException {
  final String id;
  final String date; // YYYY-MM-DD
  final WorkScheduleExceptionType type;
  final WorkScheduleExceptionStatus status;
  final String startTime; // Optional HH:mm
  final String endTime; // Optional HH:mm (e.g. exit time for earlyExit)
  final double hoursDelta; // Negative for earlyExit/dayOff, positive for extraHours
  final String reason;
  final String requestedByEmail;
  final String requestedByName;
  final int createdAt;
  final String reviewedByEmail;
  final String reviewedByName;
  final int reviewedAt;
  final String reviewNote;

  const WorkScheduleException({
    required this.id,
    required this.date,
    required this.type,
    this.status = WorkScheduleExceptionStatus.pending,
    this.startTime = '',
    this.endTime = '',
    this.hoursDelta = 0,
    this.reason = '',
    this.requestedByEmail = '',
    this.requestedByName = '',
    this.createdAt = 0,
    this.reviewedByEmail = '',
    this.reviewedByName = '',
    this.reviewedAt = 0,
    this.reviewNote = '',
  });

  bool get isPending => status == WorkScheduleExceptionStatus.pending;
  bool get isApproved => status == WorkScheduleExceptionStatus.approved;
  bool get isRejected => status == WorkScheduleExceptionStatus.rejected;

  DateTime? get parsedDate => DateTime.tryParse(date);

  String get formattedDelta {
    if (hoursDelta == 0) return '0h';
    final sign = hoursDelta > 0 ? '+' : '';
    final absStr = hoursDelta == hoursDelta.roundToDouble()
        ? '${hoursDelta.round()}h'
        : '${hoursDelta.toStringAsFixed(1)}h';
    return '$sign$absStr';
  }

  WorkScheduleException copyWith({
    WorkScheduleExceptionStatus? status,
    String? reviewedByEmail,
    String? reviewedByName,
    int? reviewedAt,
    String? reviewNote,
  }) {
    return WorkScheduleException(
      id: id,
      date: date,
      type: type,
      status: status ?? this.status,
      startTime: startTime,
      endTime: endTime,
      hoursDelta: hoursDelta,
      reason: reason,
      requestedByEmail: requestedByEmail,
      requestedByName: requestedByName,
      createdAt: createdAt,
      reviewedByEmail: reviewedByEmail ?? this.reviewedByEmail,
      reviewedByName: reviewedByName ?? this.reviewedByName,
      reviewedAt: reviewedAt ?? this.reviewedAt,
      reviewNote: reviewNote ?? this.reviewNote,
    );
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'date': date,
        'type': type.value,
        'status': status.value,
        if (startTime.isNotEmpty) 'startTime': startTime,
        if (endTime.isNotEmpty) 'endTime': endTime,
        'hoursDelta': double.parse(hoursDelta.toStringAsFixed(2)),
        'reason': reason.trim().length > 400
            ? reason.trim().substring(0, 400)
            : reason.trim(),
        'requestedByEmail': requestedByEmail.trim().toLowerCase(),
        'requestedByName': requestedByName.trim(),
        'createdAt': createdAt,
        if (reviewedByEmail.isNotEmpty)
          'reviewedByEmail': reviewedByEmail.trim().toLowerCase(),
        if (reviewedByName.isNotEmpty) 'reviewedByName': reviewedByName.trim(),
        if (reviewedAt > 0) 'reviewedAt': reviewedAt,
        if (reviewNote.isNotEmpty)
          'reviewNote': reviewNote.trim().length > 300
              ? reviewNote.trim().substring(0, 300)
              : reviewNote.trim(),
      };

  factory WorkScheduleException.fromMap(Map<String, dynamic> map) {
    final rawDelta = map['hoursDelta'];
    final delta = rawDelta is num
        ? rawDelta.toDouble()
        : double.tryParse((rawDelta ?? '0').toString()) ?? 0.0;
    final rawCreated = map['createdAt'];
    final rawReviewed = map['reviewedAt'];
    return WorkScheduleException(
      id: (map['id'] ?? '').toString().trim(),
      date: (map['date'] ?? '').toString().trim(),
      type: WorkScheduleExceptionType.fromString(map['type']?.toString()),
      status: WorkScheduleExceptionStatus.fromString(map['status']?.toString()),
      startTime: (map['startTime'] ?? '').toString().trim(),
      endTime: (map['endTime'] ?? '').toString().trim(),
      hoursDelta: delta.isFinite ? delta : 0.0,
      reason: (map['reason'] ?? '').toString().trim(),
      requestedByEmail:
          (map['requestedByEmail'] ?? '').toString().trim().toLowerCase(),
      requestedByName: (map['requestedByName'] ?? '').toString().trim(),
      createdAt: rawCreated is num
          ? rawCreated.toInt()
          : int.tryParse((rawCreated ?? '0').toString()) ?? 0,
      reviewedByEmail:
          (map['reviewedByEmail'] ?? '').toString().trim().toLowerCase(),
      reviewedByName: (map['reviewedByName'] ?? '').toString().trim(),
      reviewedAt: rawReviewed is num
          ? rawReviewed.toInt()
          : int.tryParse((rawReviewed ?? '0').toString()) ?? 0,
      reviewNote: (map['reviewNote'] ?? '').toString().trim(),
    );
  }
}

/// Role & RH authorization policy for approving weekly hours and reviewing
/// early-exit / day-off requests in the team schedule logbook.
class WorkScheduleRolePolicy {
  WorkScheduleRolePolicy._();

  static const Set<String> _hrTokens = <String>{
    'rh',
    'rrhh',
    'hr',
    'recursos humanos',
    'recursos_humanos',
    'talento',
    'people',
    'gestion humana',
    'gestión humana',
  };

  /// Returns true when [agreement] marks the collaborator as belonging to RH/HR.
  static bool isHrArea(WorkAgreementSpec? agreement) {
    if (agreement == null) return false;
    final combined =
        '${agreement.teamArea} ${agreement.positionTitle}'.trim().toLowerCase();
    if (combined.isEmpty) return false;
    for (final token in _hrTokens) {
      if (combined == token ||
          combined.contains(' $token') ||
          combined.contains('${token}_') ||
          combined.startsWith('$token ') ||
          combined.contains(token) && token.length >= 4) {
        return true;
      }
    }
    return false;
  }

  /// True when [actorRole] (or RH designation [actorIsHr]) can approve weekly
  /// work hours (`expectedHoursPerWeek`) and review schedule exceptions for [target].
  ///
  /// Rules:
  /// - `admin` / `superAdmin`: can approve for any member with role <= actorRole.
  /// - RH (`actorIsHr`): can approve for any non-superAdmin collaborator (except self
  ///   unless also admin+).
  /// - Higher `UserRole`: any staff member (`support+`) with strictly higher
  ///   `actorRole.value > target.role.value` can approve for lower roles.
  static bool canApproveFor({
    required UserRole actorRole,
    required String actorEmail,
    required DomainTeamMember target,
    bool actorIsHr = false,
  }) {
    if (!actorRole.isSupportOrAbove) return false;
    final cleanActor = actorEmail.trim().toLowerCase();
    final cleanTarget = target.email.trim().toLowerCase();
    final isSelf = cleanActor.isNotEmpty && cleanActor == cleanTarget;

    if (actorRole == UserRole.superAdmin) return true;
    if (actorRole == UserRole.admin) {
      return target.role.value <= actorRole.value;
    }
    if (isSelf) return false;
    if (actorIsHr && target.role != UserRole.superAdmin) {
      return true;
    }
    return actorRole.value > target.role.value;
  }

  /// True when [actorEmail] can edit the weekly schedule distribution for [target]
  /// (either editing their own schedule, or RH / higher `UserRole` helping).
  static bool canEditWeeklySchedule({
    required UserRole actorRole,
    required String actorEmail,
    required DomainTeamMember target,
    bool actorIsHr = false,
  }) {
    final cleanActor = actorEmail.trim().toLowerCase();
    final cleanTarget = target.email.trim().toLowerCase();
    if (cleanActor.isNotEmpty && cleanActor == cleanTarget) return true;
    return canApproveFor(
      actorRole: actorRole,
      actorEmail: actorEmail,
      target: target,
      actorIsHr: actorIsHr,
    );
  }
}

/// Complete weekly schedule, RH-approved hours, dated exceptions, and real
/// 7-day effort cross-reference for a single `@<domain>` collaborator.
class MemberWorkScheduleRecord {
  final DomainTeamMember member;
  final String agentDocId;
  final WorkAgreementSpec agreement;
  final Map<String, WorkDaySchedule> weeklyDays;
  final List<WorkScheduleException> exceptions;
  final bool hasCustomSchedule;
  final String approvedHoursBy;
  final int approvedHoursAt;
  final int scheduleUpdatedAt;
  final MemberWorkTrendReport? trendReport;

  const MemberWorkScheduleRecord({
    required this.member,
    this.agentDocId = '',
    required this.agreement,
    required this.weeklyDays,
    this.exceptions = const <WorkScheduleException>[],
    this.hasCustomSchedule = false,
    this.approvedHoursBy = '',
    this.approvedHoursAt = 0,
    this.scheduleUpdatedAt = 0,
    this.trendReport,
  });

  /// Canonical Monday `00:00` local date for the week containing [date].
  static DateTime startOfWeek(DateTime date) {
    final local = DateTime(date.year, date.month, date.day);
    return local.subtract(Duration(days: local.weekday - DateTime.monday));
  }

  /// Formats `YYYY-MM-DD` for local date.
  static String formatDateKey(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// Weekday key (`'monday'`..`'sunday'`) for [dt].
  static String weekdayKeyFor(DateTime dt) =>
      kWorkWeekdays[(dt.weekday - 1).clamp(0, 6)];

  /// Hours approved by RH or a higher [UserRole].
  double get approvedWeeklyHours => agreement.expectedHoursPerWeek;

  /// Sum of net hours across Mon–Sun defined by the collaborator.
  double get plannedBaseWeeklyHours {
    var total = 0.0;
    for (final key in kWorkWeekdays) {
      total += weeklyDays[key]?.netHours ?? 0.0;
    }
    return double.parse(total.toStringAsFixed(2));
  }

  /// Number of active workdays defined in the weekly schedule.
  int get plannedActiveDays {
    var count = 0;
    for (final key in kWorkWeekdays) {
      if (weeklyDays[key]?.enabled == true &&
          (weeklyDays[key]?.netHours ?? 0) > 0) {
        count++;
      }
    }
    return count;
  }

  /// Difference between the user's planned Mon–Sun hours and RH-approved hours.
  double get hoursDeltaVsApproved => double.parse(
        (plannedBaseWeeklyHours - approvedWeeklyHours).toStringAsFixed(2),
      );

  /// True when the planned weekly schedule matches approved hours within ±0.5h.
  bool get matchesApprovedHours => hoursDeltaVsApproved.abs() <= 0.5;

  /// Compact schedule summary (e.g. `Lun–Vie · 09:00–18:00 · 40h`).
  String get compactScheduleSummary {
    final activeKeys = kWorkWeekdays
        .where((k) => weeklyDays[k]?.enabled == true)
        .toList();
    if (activeKeys.isEmpty) return 'Sin horario definido';
    final dayLabel = activeKeys.length >= 2
        ? '${kWorkWeekdayShortLabels[activeKeys.first]}–${kWorkWeekdayShortLabels[activeKeys.last]}'
        : kWorkWeekdayShortLabels[activeKeys.first]!;
    final first = weeklyDays[activeKeys.first]!;
    final hStr = plannedBaseWeeklyHours == plannedBaseWeeklyHours.roundToDouble()
        ? '${plannedBaseWeeklyHours.round()}h'
        : '${plannedBaseWeeklyHours.toStringAsFixed(1)}h';
    return '$dayLabel (${activeKeys.length}d) · ${first.start}–${first.end} · $hStr';
  }

  /// Returns all exceptions falling within Monday..Sunday of [weekStart].
  List<WorkScheduleException> exceptionsForWeek(DateTime weekStart) {
    final mon = startOfWeek(weekStart);
    final sun = mon.add(const Duration(days: 6));
    final monKey = formatDateKey(mon);
    final sunKey = formatDateKey(sun);
    return exceptions
        .where((e) => e.date.compareTo(monKey) >= 0 && e.date.compareTo(sunKey) <= 0)
        .toList();
  }

  /// Net hours planned for the specific week starting at [weekStart], applying
  /// all non-rejected exceptions (early exits, days off, extra hours).
  double effectiveHoursForWeek(DateTime weekStart) {
    var total = plannedBaseWeeklyHours;
    for (final ex in exceptionsForWeek(weekStart)) {
      if (ex.isRejected) continue;
      total += ex.hoursDelta;
    }
    return double.parse(total.clamp(0.0, 112.0).toStringAsFixed(2));
  }

  /// Hours actually worked in the last 7 days from [TeamWorkTrendService], if loaded.
  double get actualEffortHoursLast7Days =>
      trendReport?.estimatedHoursThisWeek ?? 0.0;

  int get pendingExceptionsCount =>
      exceptions.where((e) => e.isPending).length;

  /// Computes a suggested `hoursDelta` when logging an exception on [date].
  double suggestedDeltaFor({
    required DateTime date,
    required WorkScheduleExceptionType type,
    String? customStartTime,
    String? customEndTime,
  }) {
    final day = weeklyDays[weekdayKeyFor(date)];
    final baseDayHours = day?.netHours ?? 8.0;
    switch (type) {
      case WorkScheduleExceptionType.dayOff:
        return -double.parse(
          (baseDayHours > 0 ? baseDayHours : 8.0).toStringAsFixed(2),
        );
      case WorkScheduleExceptionType.earlyExit:
        final scheduledEnd = WorkDaySchedule.parseTimeMinutes(day?.end ?? '18:00');
        final actualEnd =
            WorkDaySchedule.parseTimeMinutes(customEndTime ?? '15:00');
        if (scheduledEnd != null && actualEnd != null && actualEnd < scheduledEnd) {
          return -double.parse(
            ((scheduledEnd - actualEnd) / 60.0).toStringAsFixed(2),
          );
        }
        return -2.0;
      case WorkScheduleExceptionType.lateArrival:
        final scheduledStart =
            WorkDaySchedule.parseTimeMinutes(day?.start ?? '09:00');
        final actualStart =
            WorkDaySchedule.parseTimeMinutes(customStartTime ?? '11:00');
        if (scheduledStart != null &&
            actualStart != null &&
            actualStart > scheduledStart) {
          return -double.parse(
            ((actualStart - scheduledStart) / 60.0).toStringAsFixed(2),
          );
        }
        return -1.5;
      case WorkScheduleExceptionType.extraHours:
        final s = WorkDaySchedule.parseTimeMinutes(customStartTime ?? '09:00');
        final e = WorkDaySchedule.parseTimeMinutes(customEndTime ?? '11:00');
        if (s != null && e != null && e > s) {
          return double.parse(((e - s) / 60.0).toStringAsFixed(2));
        }
        return 2.0;
      case WorkScheduleExceptionType.remoteChange:
        return 0.0;
    }
  }
}

/// Flattened logbook entry pairing a [WorkScheduleException] with its owner.
class TeamLogbookEntry {
  final MemberWorkScheduleRecord record;
  final WorkScheduleException exception;

  const TeamLogbookEntry({
    required this.record,
    required this.exception,
  });
}

/// Complete domain-wide weekly schedule, exception logbook, and effort snapshot.
class TeamWeeklyScheduleSnapshot {
  final String domain;
  final DateTime weekStart;
  final DateTime generatedAt;
  final List<MemberWorkScheduleRecord> records;

  const TeamWeeklyScheduleSnapshot({
    required this.domain,
    required this.weekStart,
    required this.generatedAt,
    required this.records,
  });

  double get totalApprovedHours => double.parse(
        records
            .where((r) => !r.agreement.isPaused)
            .fold<double>(0.0, (s, r) => s + r.approvedWeeklyHours)
            .toStringAsFixed(1),
      );

  double get totalPlannedHours => double.parse(
        records
            .where((r) => !r.agreement.isPaused)
            .fold<double>(0.0, (s, r) => s + r.plannedBaseWeeklyHours)
            .toStringAsFixed(1),
      );

  double get totalEffectiveWeekHours => double.parse(
        records
            .where((r) => !r.agreement.isPaused)
            .fold<double>(0.0, (s, r) => s + r.effectiveHoursForWeek(weekStart))
            .toStringAsFixed(1),
      );

  double get totalActualEffortHours => double.parse(
        records
            .fold<double>(0.0, (s, r) => s + r.actualEffortHoursLast7Days)
            .toStringAsFixed(1),
      );

  int get totalPendingRequests =>
      records.fold<int>(0, (s, r) => s + r.pendingExceptionsCount);

  /// Chronological logbook across the entire `@<domain>` team (newest date first).
  List<TeamLogbookEntry> logbookEntries({bool onlyCurrentWeek = false}) {
    final entries = <TeamLogbookEntry>[];
    for (final rec in records) {
      final list = onlyCurrentWeek
          ? rec.exceptionsForWeek(weekStart)
          : rec.exceptions;
      for (final ex in list) {
        entries.add(TeamLogbookEntry(record: rec, exception: ex));
      }
    }
    entries.sort((a, b) {
      final d = b.exception.date.compareTo(a.exception.date);
      if (d != 0) return d;
      return b.exception.createdAt.compareTo(a.exception.createdAt);
    });
    return entries;
  }

  MemberWorkScheduleRecord? findByEmail(String email) {
    final clean = email.trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final r in records) {
      if (r.member.email.trim().toLowerCase() == clean) return r;
    }
    return null;
  }
}
