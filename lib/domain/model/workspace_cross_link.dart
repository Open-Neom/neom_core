import 'dart:async';

/// Canonical module kinds participating in Admineom's cross-module daily workflow.
enum WorkspaceEntityKind {
  email('email', 'mailThreads', 'Correo'),
  chat('chat', 'inbox', 'Teams'),
  kanban('kanban', 'kanbanTasks', 'Kanban'),
  crmLead('crm_lead', 'erpLeads', 'CRM'),
  erpIncome('erp_income', 'erpIncomes', 'ERP Ingreso'),
  erpExpense('erp_expense', 'erpExpenses', 'ERP Egreso');

  final String value;
  final String collection;
  final String label;
  const WorkspaceEntityKind(this.value, this.collection, this.label);

  static WorkspaceEntityKind? fromCollection(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    for (final k in values) {
      if (k.collection.toLowerCase() == clean || k.value == clean) {
        return k;
      }
    }
    return null;
  }
}

/// Lightweight, serializable cross-module link stamped into `kanbanTasks.metadata`,
/// `erpActivities.metadata`, and Teams messages so any record knows its origin
/// across Email, Chat, Kanban, CRM, and ERP regardless of the active domain.
class WorkspaceCrossLink {
  final WorkspaceEntityKind kind;
  final String id;
  final String title;
  final String subtitle;
  final String contactEmail;
  final String contactName;
  final String channelRoomId;
  final String domain;

  const WorkspaceCrossLink({
    required this.kind,
    required this.id,
    required this.title,
    this.subtitle = '',
    this.contactEmail = '',
    this.contactName = '',
    this.channelRoomId = '',
    this.domain = '',
  });

  String get collection => kind.collection;

  Map<String, dynamic> toMetadataMap() => <String, dynamic>{
        'originKind': kind.value,
        'originCollection': kind.collection,
        'originId': id,
        'originTitle': title,
        if (subtitle.isNotEmpty) 'originSubtitle': subtitle,
        if (contactEmail.isNotEmpty)
          'contactEmail': contactEmail.trim().toLowerCase(),
        if (contactName.isNotEmpty) 'contactName': contactName.trim(),
        if (channelRoomId.isNotEmpty) 'channelRoomId': channelRoomId.trim(),
        if (domain.isNotEmpty) 'domain': domain.trim().toLowerCase(),
      };

  static WorkspaceCrossLink? fromTaskFields({
    required String referenceCollection,
    required String referenceId,
    required Map<String, dynamic> metadata,
  }) {
    final rawKind = (metadata['originKind'] ?? '').toString().trim();
    final kind = WorkspaceEntityKind.fromCollection(
      rawKind.isNotEmpty ? rawKind : referenceCollection,
    );
    final resolvedId = (metadata['originId'] ?? referenceId).toString().trim();
    if (kind == null && resolvedId.isEmpty) {
      final email = (metadata['contactEmail'] ?? '').toString().trim();
      if (email.isEmpty) return null;
      return WorkspaceCrossLink(
        kind: WorkspaceEntityKind.email,
        id: '',
        title: (metadata['originTitle'] ?? email).toString().trim(),
        contactEmail: email.toLowerCase(),
        contactName: (metadata['contactName'] ?? '').toString().trim(),
      );
    }
    if (kind == null) return null;
    return WorkspaceCrossLink(
      kind: kind,
      id: resolvedId,
      title: (metadata['originTitle'] ?? kind.label).toString().trim(),
      subtitle: (metadata['originSubtitle'] ?? '').toString().trim(),
      contactEmail:
          (metadata['contactEmail'] ?? '').toString().trim().toLowerCase(),
      contactName: (metadata['contactName'] ?? '').toString().trim(),
      channelRoomId: (metadata['channelRoomId'] ?? '').toString().trim(),
      domain: (metadata['domain'] ?? '').toString().trim().toLowerCase(),
    );
  }
}

/// Compact 360-degree cross-module snapshot resolved for any client email
/// (surfaced in Mail, CRM, and Kanban without hardcoding any domain).
class WorkspaceRelatedContext {
  final String email;
  final String crmLeadId;
  final String crmLeadName;
  final String crmStage;
  final String crmStatus;
  final String crmAssignedAgent;
  final int openKanbanCount;
  final int totalKanbanCount;
  final String latestKanbanTitle;
  final String latestKanbanBoardId;
  final int mailThreadCount;
  final String latestMailThreadId;
  final String latestMailSubject;
  final double paidIncomesTotal;
  final double pendingIncomesTotal;
  final String currency;

  const WorkspaceRelatedContext({
    required this.email,
    this.crmLeadId = '',
    this.crmLeadName = '',
    this.crmStage = '',
    this.crmStatus = '',
    this.crmAssignedAgent = '',
    this.openKanbanCount = 0,
    this.totalKanbanCount = 0,
    this.latestKanbanTitle = '',
    this.latestKanbanBoardId = '',
    this.mailThreadCount = 0,
    this.latestMailThreadId = '',
    this.latestMailSubject = '',
    this.paidIncomesTotal = 0,
    this.pendingIncomesTotal = 0,
    this.currency = 'MXN',
  });

  bool get hasCrmLead => crmLeadId.isNotEmpty;
  bool get hasKanbanTasks => totalKanbanCount > 0;
  bool get hasMailThreads => mailThreadCount > 0;
  bool get hasFinancials => paidIncomesTotal > 0 || pendingIncomesTotal > 0;
  bool get hasAnyLink =>
      hasCrmLead || hasKanbanTasks || hasMailThreads || hasFinancials;
}

/// Host-registered navigation delegate so shared `neom_modules` packages
/// (`neom_mail`, `neom_inbox`, `neom_kanban`, `neom_erp`) can deep-link into
/// one another cleanly with pre-filled context and zero circular dependencies.
class WorkspaceActionBridge {
  WorkspaceActionBridge._();

  static FutureOr<void> Function({
    String to,
    String subject,
    String body,
    String threadId,
  })? _openMail;

  static FutureOr<void> Function({
    String roomId,
    String channelSlug,
  })? _openTeams;

  static FutureOr<void> Function({
    String boardId,
    String taskId,
  })? _openKanban;

  static FutureOr<void> Function({
    String leadId,
    String email,
  })? _openCrm;

  static FutureOr<void> Function({
    String tab,
  })? _openErp;

  static void register({
    FutureOr<void> Function({
      String to,
      String subject,
      String body,
      String threadId,
    })? openMail,
    FutureOr<void> Function({
      String roomId,
      String channelSlug,
    })? openTeams,
    FutureOr<void> Function({
      String boardId,
      String taskId,
    })? openKanban,
    FutureOr<void> Function({
      String leadId,
      String email,
    })? openCrm,
    FutureOr<void> Function({
      String tab,
    })? openErp,
  }) {
    _openMail = openMail;
    _openTeams = openTeams;
    _openKanban = openKanban;
    _openCrm = openCrm;
    _openErp = openErp;
  }

  static void clear() {
    _openMail = null;
    _openTeams = null;
    _openKanban = null;
    _openCrm = null;
    _openErp = null;
  }

  static bool get canOpenMail => _openMail != null;
  static bool get canOpenTeams => _openTeams != null;
  static bool get canOpenKanban => _openKanban != null;
  static bool get canOpenCrm => _openCrm != null;
  static bool get canOpenErp => _openErp != null;

  static Future<bool> openMail({
    String to = '',
    String subject = '',
    String body = '',
    String threadId = '',
  }) async {
    final fn = _openMail;
    if (fn == null) return false;
    await fn(to: to, subject: subject, body: body, threadId: threadId);
    return true;
  }

  static Future<bool> openTeams({
    String roomId = '',
    String channelSlug = '',
  }) async {
    final fn = _openTeams;
    if (fn == null) return false;
    await fn(roomId: roomId, channelSlug: channelSlug);
    return true;
  }

  static Future<bool> openKanban({
    String boardId = '',
    String taskId = '',
  }) async {
    final fn = _openKanban;
    if (fn == null) return false;
    await fn(boardId: boardId, taskId: taskId);
    return true;
  }

  static Future<bool> openCrm({
    String leadId = '',
    String email = '',
  }) async {
    final fn = _openCrm;
    if (fn == null) return false;
    await fn(leadId: leadId, email: email);
    return true;
  }

  static Future<bool> openErp({String tab = ''}) async {
    final fn = _openErp;
    if (fn == null) return false;
    await fn(tab: tab);
    return true;
  }

  /// Convenience dispatcher to open any [WorkspaceCrossLink] origin directly.
  static Future<bool> openCrossLink(WorkspaceCrossLink link) {
    switch (link.kind) {
      case WorkspaceEntityKind.email:
        return openMail(
          threadId: link.id,
          to: link.contactEmail,
          subject: link.title,
        );
      case WorkspaceEntityKind.chat:
        return openTeams(
          roomId: link.channelRoomId.isNotEmpty ? link.channelRoomId : link.id,
        );
      case WorkspaceEntityKind.kanban:
        return openKanban(taskId: link.id);
      case WorkspaceEntityKind.crmLead:
        return openCrm(leadId: link.id, email: link.contactEmail);
      case WorkspaceEntityKind.erpIncome:
      case WorkspaceEntityKind.erpExpense:
        return openErp(tab: 'finanzas');
    }
  }
}
