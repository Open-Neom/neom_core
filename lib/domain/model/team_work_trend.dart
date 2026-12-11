import 'domain_team_member.dart';

/// Origin of an internal work signal across an Open Neom tenant:
/// either operational backoffice activity in **Admineom** or activity inside
/// the public **domain platform** (`emxi.org`, `gigmeout.com`, `itzli.mx`, etc.).
enum WorkActivityOrigin {
  admineom('admineom', 'Admineom'),
  platform('platform', 'Plataforma');

  final String value;
  final String label;
  const WorkActivityOrigin(this.value, this.label);
}

/// Specific source channel that emitted a [WorkHighlightEvent].
enum WorkHighlightSource {
  kanban('kanban', 'Kanban', WorkActivityOrigin.admineom),
  crm('crm', 'CRM / ERP', WorkActivityOrigin.admineom),
  mail('mail', 'Correo @dominio', WorkActivityOrigin.admineom),
  teams('teams', 'Teams', WorkActivityOrigin.admineom),
  checkin('checkin', 'Asistencia Admineom', WorkActivityOrigin.admineom),
  platform('platform', 'Plataforma del dominio', WorkActivityOrigin.platform);

  final String value;
  final String label;
  final WorkActivityOrigin origin;
  const WorkHighlightSource(this.value, this.label, this.origin);
}

/// Compliance status of a team member relative to their [WorkAgreementSpec].
enum WorkComplianceStatus {
  exceeding('exceeding', 'Alta carga'),
  onTrack('on_track', 'En acuerdo'),
  watch('watch', 'Atención'),
  belowAgreement('below_agreement', 'Bajo acuerdo'),
  paused('paused', 'En pausa');

  final String value;
  final String label;
  const WorkComplianceStatus(this.value, this.label);
}

/// Week-over-week activity trajectory comparing the last 7 days vs prior 7 days.
enum WorkTrendDirection {
  up('up', 'En alza'),
  steady('steady', 'Estable'),
  down('down', 'A la baja');

  final String value;
  final String label;
  const WorkTrendDirection(this.value, this.label);
}

/// Expected weekly commitment ("acuerdo laboral") for a corporate-domain member.
///
/// Mirrors `ErpAgent`'s `contractType`, `workMode`, and `hrStatus` fields in
/// Firestore `erpAgents` while adding explicit weekly targets so admins can
/// tailor expectations per collaborator (full-time, part-time, freelance, etc.).
class WorkAgreementSpec {
  final String contractType;
  final String workMode;
  final String hrStatus;
  final int expectedDaysPerWeek;
  final double expectedHoursPerWeek;
  final int expectedWeeklyActions;
  final String positionTitle;
  final String teamArea;

  const WorkAgreementSpec({
    this.contractType = 'tiempo_completo',
    this.workMode = 'remoto',
    this.hrStatus = 'activo',
    this.expectedDaysPerWeek = 5,
    this.expectedHoursPerWeek = 40,
    this.expectedWeeklyActions = 20,
    this.positionTitle = '',
    this.teamArea = '',
  });

  /// Whether this member is currently exempt from compliance alerts
  /// (vacation, leave, or offboarded).
  bool get isPaused {
    final status = hrStatus.trim().toLowerCase();
    return status == 'vacaciones' || status == 'licencia' || status == 'baja';
  }

  String get contractLabel {
    switch (contractType.trim().toLowerCase()) {
      case 'medio_tiempo':
        return 'Medio tiempo';
      case 'freelance':
        return 'Freelance / Proyecto';
      case 'practicas':
        return 'Prácticas / Servicio';
      case 'voluntario':
        return 'Colaborador';
      case 'socio':
        return 'Socio / Dirección';
      case 'tiempo_completo':
      default:
        return 'Tiempo completo';
    }
  }

  String get workModeLabel {
    switch (workMode.trim().toLowerCase()) {
      case 'hibrido':
        return 'Híbrido';
      case 'presencial':
        return 'Presencial';
      case 'remoto':
      default:
        return 'Remoto';
    }
  }

  String get hrStatusLabel {
    switch (hrStatus.trim().toLowerCase()) {
      case 'onboarding':
        return 'Onboarding';
      case 'vacaciones':
        return 'Vacaciones';
      case 'licencia':
        return 'Licencia / Pausa';
      case 'baja':
        return 'Baja';
      case 'activo':
      default:
        return 'Activo';
    }
  }

  /// Compact Spanish summary of the active labor agreement.
  String get summaryLabel {
    final hoursStr = expectedHoursPerWeek == expectedHoursPerWeek.roundToDouble()
        ? '${expectedHoursPerWeek.round()}h'
        : '${expectedHoursPerWeek.toStringAsFixed(1)}h';
    return '$contractLabel · ${expectedDaysPerWeek}d · $hoursStr/sem · $workModeLabel';
  }

  WorkAgreementSpec copyWith({
    String? contractType,
    String? workMode,
    String? hrStatus,
    int? expectedDaysPerWeek,
    double? expectedHoursPerWeek,
    int? expectedWeeklyActions,
    String? positionTitle,
    String? teamArea,
  }) {
    return WorkAgreementSpec(
      contractType: contractType ?? this.contractType,
      workMode: workMode ?? this.workMode,
      hrStatus: hrStatus ?? this.hrStatus,
      expectedDaysPerWeek: expectedDaysPerWeek ?? this.expectedDaysPerWeek,
      expectedHoursPerWeek: expectedHoursPerWeek ?? this.expectedHoursPerWeek,
      expectedWeeklyActions:
          expectedWeeklyActions ?? this.expectedWeeklyActions,
      positionTitle: positionTitle ?? this.positionTitle,
      teamArea: teamArea ?? this.teamArea,
    );
  }

  /// Builds sensible defaults for any `ErpContractType` value, honoring any
  /// explicit custom overrides saved on the `erpAgents` document.
  factory WorkAgreementSpec.fromContract(
    String? contractType, {
    String? workMode,
    String? hrStatus,
    int? expectedDaysPerWeek,
    double? expectedHoursPerWeek,
    int? expectedWeeklyActions,
    String? positionTitle,
    String? teamArea,
  }) {
    final normContract = (contractType ?? '').trim().toLowerCase();
    int defaultDays;
    double defaultHours;
    int defaultActions;
    switch (normContract) {
      case 'medio_tiempo':
        defaultDays = 5;
        defaultHours = 20;
        defaultActions = 12;
        break;
      case 'practicas':
        defaultDays = 4;
        defaultHours = 20;
        defaultActions = 10;
        break;
      case 'freelance':
        defaultDays = 3;
        defaultHours = 15;
        defaultActions = 8;
        break;
      case 'voluntario':
        defaultDays = 2;
        defaultHours = 8;
        defaultActions = 5;
        break;
      case 'socio':
        defaultDays = 5;
        defaultHours = 30;
        defaultActions = 15;
        break;
      case 'tiempo_completo':
      default:
        defaultDays = 5;
        defaultHours = 40;
        defaultActions = 20;
        break;
    }

    final resolvedDays = (expectedDaysPerWeek != null && expectedDaysPerWeek > 0)
        ? expectedDaysPerWeek.clamp(1, 7)
        : defaultDays;
    final resolvedHours =
        (expectedHoursPerWeek != null && expectedHoursPerWeek > 0)
            ? expectedHoursPerWeek.clamp(1.0, 80.0).toDouble()
            : defaultHours;
    final resolvedActions =
        (expectedWeeklyActions != null && expectedWeeklyActions > 0)
            ? expectedWeeklyActions.clamp(1, 500)
            : defaultActions;

    return WorkAgreementSpec(
      contractType: normContract.isEmpty ? 'tiempo_completo' : normContract,
      workMode: (workMode ?? '').trim().isEmpty
          ? 'remoto'
          : workMode!.trim().toLowerCase(),
      hrStatus: (hrStatus ?? '').trim().isEmpty
          ? 'activo'
          : hrStatus!.trim().toLowerCase(),
      expectedDaysPerWeek: resolvedDays,
      expectedHoursPerWeek: resolvedHours,
      expectedWeeklyActions: resolvedActions,
      positionTitle: (positionTitle ?? '').trim(),
      teamArea: (teamArea ?? '').trim(),
    );
  }

  factory WorkAgreementSpec.fromAgentMap(Map<String, dynamic> data) {
    int? parsePosInt(dynamic v) {
      final n = v is num ? v.toInt() : int.tryParse((v ?? '').toString());
      return (n != null && n > 0) ? n : null;
    }

    double? parsePosDouble(dynamic v) {
      final n = v is num ? v.toDouble() : double.tryParse((v ?? '').toString());
      return (n != null && n.isFinite && n > 0) ? n : null;
    }

    return WorkAgreementSpec.fromContract(
      data['contractType']?.toString(),
      workMode: data['workMode']?.toString(),
      hrStatus: data['hrStatus']?.toString(),
      expectedDaysPerWeek: parsePosInt(data['expectedDaysPerWeek']),
      expectedHoursPerWeek: parsePosDouble(data['expectedHoursPerWeek']),
      expectedWeeklyActions: parsePosInt(data['expectedWeeklyActions']),
      positionTitle: data['positionTitle']?.toString(),
      teamArea: (data['teamArea'] ?? data['department'])?.toString(),
    );
  }
}

/// Single chronological activity highlight surfaced inside Teams & Admineom.
class WorkHighlightEvent {
  final String id;
  final String memberEmail;
  final String memberName;
  final WorkActivityOrigin origin;
  final WorkHighlightSource source;
  final String title;
  final String detail;
  final int timestampMs;
  final int estimatedMinutes;

  const WorkHighlightEvent({
    required this.id,
    required this.memberEmail,
    required this.memberName,
    required this.origin,
    required this.source,
    required this.title,
    this.detail = '',
    required this.timestampMs,
    this.estimatedMinutes = 0,
  });
}

/// Daily bucket for sparkline / 14-day activity heatmap rendering.
class DailyWorkBucket {
  final String dateKey; // YYYY-MM-DD
  final int admineomActions;
  final int platformActions;
  final int estimatedMinutes;
  final bool hadLoginCheckIn;

  const DailyWorkBucket({
    required this.dateKey,
    this.admineomActions = 0,
    this.platformActions = 0,
    this.estimatedMinutes = 0,
    this.hadLoginCheckIn = false,
  });

  int get totalActions => admineomActions + platformActions;
  bool get wasActive => totalActions > 0 || hadLoginCheckIn || estimatedMinutes > 0;
}

/// Full 14-day work trend & labor-agreement evaluation for one `@<domain>` user.
class MemberWorkTrendReport {
  final DomainTeamMember member;
  final WorkAgreementSpec agreement;
  final String agentDocId;
  final int windowDays;
  final List<DailyWorkBucket> dailyBuckets;
  final int activeDaysThisWeek;
  final int activeDaysPreviousWeek;
  final int activeDaysWindow;
  final double estimatedHoursThisWeek;
  final double estimatedHoursPreviousWeek;
  final int admineomActionsThisWeek;
  final int platformActionsThisWeek;
  final int kanbanCompletedThisWeek;
  final int kanbanOpenCount;
  final int crmActivitiesThisWeek;
  final int teamMessagesThisWeek;
  final int emailsHandledThisWeek;
  final int platformEventsThisWeek;
  final int compliancePercent;
  final WorkComplianceStatus complianceStatus;
  final WorkTrendDirection trendDirection;
  final int weekOverWeekDeltaPercent;
  final int lastActiveAtMs;
  final List<WorkHighlightEvent> recentHighlights;

  const MemberWorkTrendReport({
    required this.member,
    required this.agreement,
    this.agentDocId = '',
    this.windowDays = 14,
    this.dailyBuckets = const <DailyWorkBucket>[],
    this.activeDaysThisWeek = 0,
    this.activeDaysPreviousWeek = 0,
    this.activeDaysWindow = 0,
    this.estimatedHoursThisWeek = 0,
    this.estimatedHoursPreviousWeek = 0,
    this.admineomActionsThisWeek = 0,
    this.platformActionsThisWeek = 0,
    this.kanbanCompletedThisWeek = 0,
    this.kanbanOpenCount = 0,
    this.crmActivitiesThisWeek = 0,
    this.teamMessagesThisWeek = 0,
    this.emailsHandledThisWeek = 0,
    this.platformEventsThisWeek = 0,
    this.compliancePercent = 0,
    this.complianceStatus = WorkComplianceStatus.belowAgreement,
    this.trendDirection = WorkTrendDirection.steady,
    this.weekOverWeekDeltaPercent = 0,
    this.lastActiveAtMs = 0,
    this.recentHighlights = const <WorkHighlightEvent>[],
  });

  int get totalActionsThisWeek =>
      admineomActionsThisWeek + platformActionsThisWeek;

  /// Human-friendly Spanish diagnosis combining agreement & real activity.
  String get diagnosisSummary {
    if (agreement.isPaused) {
      return '${agreement.hrStatusLabel} · Sin alertas de jornada activas.';
    }
    final hoursStr = estimatedHoursThisWeek.toStringAsFixed(1);
    final targetHours =
        agreement.expectedHoursPerWeek == agreement.expectedHoursPerWeek.roundToDouble()
            ? '${agreement.expectedHoursPerWeek.round()}h'
            : '${agreement.expectedHoursPerWeek.toStringAsFixed(1)}h';
    final deltaStr = weekOverWeekDeltaPercent == 0
        ? 'estable vs sem. ant.'
        : '${weekOverWeekDeltaPercent > 0 ? '+' : ''}$weekOverWeekDeltaPercent% vs sem. ant.';
    return '$activeDaysThisWeek/${agreement.expectedDaysPerWeek}d activos · '
        '~${hoursStr}h/$targetHours · '
        'Admineom: $admineomActionsThisWeek · Plataforma: $platformActionsThisWeek · $deltaStr';
  }
}

/// Complete domain-wide team work highlights & compliance snapshot.
class TeamWorkHighlightsSnapshot {
  final String domain;
  final int generatedAtMs;
  final int windowDays;
  final List<MemberWorkTrendReport> memberReports;
  final List<WorkHighlightEvent> highlightsFeed;

  const TeamWorkHighlightsSnapshot({
    required this.domain,
    required this.generatedAtMs,
    this.windowDays = 14,
    this.memberReports = const <MemberWorkTrendReport>[],
    this.highlightsFeed = const <WorkHighlightEvent>[],
  });

  int get totalMembers => memberReports.length;

  int get onTrackCount => memberReports
      .where((r) => r.complianceStatus == WorkComplianceStatus.onTrack)
      .length;

  int get exceedingCount => memberReports
      .where((r) => r.complianceStatus == WorkComplianceStatus.exceeding)
      .length;

  int get watchCount => memberReports
      .where((r) => r.complianceStatus == WorkComplianceStatus.watch)
      .length;

  int get belowAgreementCount => memberReports
      .where((r) => r.complianceStatus == WorkComplianceStatus.belowAgreement)
      .length;

  int get pausedCount => memberReports
      .where((r) => r.complianceStatus == WorkComplianceStatus.paused)
      .length;

  int get healthyCount => onTrackCount + exceedingCount;

  int get totalAdmineomActionsThisWeek => memberReports.fold<int>(
        0,
        (acc, r) => acc + r.admineomActionsThisWeek,
      );

  int get totalPlatformActionsThisWeek => memberReports.fold<int>(
        0,
        (acc, r) => acc + r.platformActionsThisWeek,
      );

  int get averageCompliancePercent {
    final active = memberReports
        .where((r) => r.complianceStatus != WorkComplianceStatus.paused)
        .toList();
    if (active.isEmpty) return 0;
    final total = active.fold<int>(0, (acc, r) => acc + r.compliancePercent);
    return (total / active.length).round();
  }

  MemberWorkTrendReport? reportForEmail(String email) {
    final clean = email.trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final r in memberReports) {
      if (r.member.email.trim().toLowerCase() == clean) return r;
    }
    return null;
  }

  List<WorkHighlightEvent> highlightsFor({
    WorkActivityOrigin? origin,
    String? memberEmail,
  }) {
    final cleanEmail = (memberEmail ?? '').trim().toLowerCase();
    return highlightsFeed.where((h) {
      if (origin != null && h.origin != origin) return false;
      if (cleanEmail.isNotEmpty &&
          h.memberEmail.trim().toLowerCase() != cleanEmail) {
        return false;
      }
      return true;
    }).toList();
  }
}
