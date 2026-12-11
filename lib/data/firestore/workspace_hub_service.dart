import 'package:cloud_firestore/cloud_firestore.dart';

import '../../domain/model/workspace_cross_link.dart';
import '../../utils/constants/core_constants.dart';
import '../../utils/neom_error_logger.dart';
import 'domain_team_directory.dart';

/// Shared, domain-agnostic Firestore interconnection hub uniting:
/// **Email (`mailThreads`) ↔ Chat/Teams (`inbox`) ↔ Kanban (`kanbanTasks`) ↔
/// CRM (`erpLeads` / `erpActivities`) ↔ ERP (`erpIncomes` / `erpExpenses`)**.
///
/// Works identically across every Open Neom brand (`emxi.org`, `itzli.mx`,
/// `gigmeout.com`, `cyberneom.xyz`, `blup.mx`, `vrlizate.com`, `letrograf.com`,
/// `openneom.dev`) and any external BYOF company with zero Firestore rules changes.
class WorkspaceHubService {
  WorkspaceHubService._();

  static const Duration _contextCacheTtl = Duration(minutes: 3);
  static const Duration _collectionCacheTtl = Duration(minutes: 2);
  static final Map<String, _CachedRelatedContext> _contextCache =
      <String, _CachedRelatedContext>{};
  static _CachedDocList? _kanbanCache;
  static _CachedDocList? _incomesCache;

  static const List<({String roomId, String label})> defaultTeamChannels =
      <({String roomId, String label})>[
    (roomId: CoreConstants.teamRoomId, label: '#general'),
    (roomId: 'team_ventas', label: '#ventas'),
    (roomId: 'team_soporte', label: '#soporte'),
    (roomId: 'team_finanzas', label: '#finanzas'),
    (roomId: 'team_desarrollo', label: '#desarrollo'),
  ];

  static void clearCache({String? email}) {
    if (email == null || email.trim().isEmpty) {
      _contextCache.clear();
      _kanbanCache = null;
      _incomesCache = null;
    } else {
      _contextCache.remove(email.trim().toLowerCase());
      _kanbanCache = null;
    }
  }

  /// Builds a clean, Firestore-safe Kanban task map linked to any [origin].
  /// Pure helper for deterministic unit testing and consistent schema across
  /// Email, Chat, CRM, and ERP triggers.
  static Map<String, dynamic> buildKanbanTaskPayload({
    required String taskId,
    required String title,
    String subtitle = '',
    String description = '',
    String priority = 'medium',
    String module = 'MSO',
    String boardId = '',
    List<String> assigneeIds = const <String>[],
    String createdBy = 'admineom',
    int dueDateMs = 0,
    WorkspaceCrossLink? origin,
    DateTime? now,
  }) {
    final ref = now ?? DateTime.now();
    final nowMs = ref.millisecondsSinceEpoch;
    final dateStr =
        '${ref.year.toString().padLeft(4, '0')}-${ref.month.toString().padLeft(2, '0')}-${ref.day.toString().padLeft(2, '0')}';

    final cleanAssignees = assigneeIds
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    final cleanPriority =
        const <String>{'urgent', 'high', 'medium', 'low'}.contains(priority)
            ? priority
            : 'medium';

    final metadata = <String, dynamic>{
      'source': origin?.kind.value ?? 'manual',
      'domain': DomainTeamDirectory.resolveEffectiveDomain(
        explicitDomain: origin?.domain,
      ),
      if (origin != null) ...origin.toMetadataMap(),
    };

    return <String, dynamic>{
      'id': taskId,
      'date': dateStr,
      'module': module.trim().isNotEmpty ? module.trim() : 'MSO',
      'boardId': boardId.trim(),
      'columnId': '',
      'agentId': cleanAssignees.isNotEmpty ? cleanAssignees.first : '',
      'assigneeIds': cleanAssignees,
      'type': origin?.kind.value ?? 'manual',
      'referenceId': origin?.id ?? '',
      'referenceCollection': origin?.collection ?? '',
      'title': title.trim().length > 220
          ? title.trim().substring(0, 220)
          : title.trim(),
      'subtitle': subtitle.trim().length > 360
          ? subtitle.trim().substring(0, 360)
          : subtitle.trim(),
      'description': description.trim().length > 3500
          ? description.trim().substring(0, 3500)
          : description.trim(),
      'priority': cleanPriority,
      'status': 'pending',
      'createdBy': createdBy.trim().isNotEmpty ? createdBy.trim() : 'admineom',
      'createdAt': nowMs,
      'completedAt': 0,
      'dueDate': dueDateMs,
      'position': nowMs.toDouble(),
      'metadata': metadata,
    };
  }

  /// Creates a real Kanban task (`kanbanTasks/{id}`) from any Admineom module
  /// (Email thread, Teams message, CRM lead, or ERP financial record).
  ///
  /// When [boardId] is empty, resolves the tenant's first active board (preferring
  /// one matching [module]) so the card immediately appears on the board AND
  /// inside `Mis Tareas` for every assignee.
  static Future<({String taskId, String boardId})> createKanbanTaskFromOrigin({
    required String title,
    String subtitle = '',
    String description = '',
    String priority = 'medium',
    String module = 'MSO',
    String boardId = '',
    List<String> assigneeIds = const <String>[],
    String createdBy = 'admineom',
    int dueDateMs = 0,
    WorkspaceCrossLink? origin,
    bool alsoLogCrmActivity = true,
    FirebaseFirestore? firestore,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) return (taskId: '', boardId: '');

    final db = firestore ?? FirebaseFirestore.instance;
    var resolvedBoardId = boardId.trim();
    if (resolvedBoardId.isEmpty) {
      resolvedBoardId = await _resolveDefaultBoardId(db, module: module);
    }

    final docRef = db.collection('kanbanTasks').doc();
    final payload = buildKanbanTaskPayload(
      taskId: docRef.id,
      title: cleanTitle,
      subtitle: subtitle,
      description: description,
      priority: priority,
      module: module,
      boardId: resolvedBoardId,
      assigneeIds: assigneeIds,
      createdBy: createdBy,
      dueDateMs: dueDateMs,
      origin: origin,
    );

    await docRef.set(payload);

    // Closed-loop CRM activity log when the task originates from a CRM lead.
    if (alsoLogCrmActivity &&
        origin != null &&
        origin.kind == WorkspaceEntityKind.crmLead &&
        origin.id.isNotEmpty) {
      await logCrmActivity(
        leadId: origin.id,
        agentId: assigneeIds.isNotEmpty ? assigneeIds.first : createdBy,
        agentName: createdBy,
        type: 'note',
        title: 'Tarea Kanban creada: $cleanTitle',
        details: subtitle.isNotEmpty ? subtitle : description,
        metadata: <String, dynamic>{
          'kanbanTaskId': docRef.id,
          'kanbanBoardId': resolvedBoardId,
        },
        firestore: db,
      );
    }

    _kanbanCache = null;
    if (origin != null && origin.contactEmail.isNotEmpty) {
      clearCache(email: origin.contactEmail);
    }
    return (taskId: docRef.id, boardId: resolvedBoardId);
  }

  /// Formats a structured cross-module card message for Teams (`neom_inbox`).
  static String formatTeamShareMessage({
    required WorkspaceCrossLink origin,
    String note = '',
  }) {
    final buffer = StringBuffer();
    final badge = switch (origin.kind) {
      WorkspaceEntityKind.email => '📧 [Correo]',
      WorkspaceEntityKind.kanban => '📋 [Kanban]',
      WorkspaceEntityKind.crmLead => '🤝 [CRM]',
      WorkspaceEntityKind.erpIncome => '💰 [ERP Ingreso]',
      WorkspaceEntityKind.erpExpense => '🧾 [ERP Egreso]',
      WorkspaceEntityKind.chat => '💬 [Teams]',
    };
    buffer.write('$badge ${origin.title.trim()}');
    if (origin.contactName.isNotEmpty || origin.contactEmail.isNotEmpty) {
      final who = origin.contactName.isNotEmpty
          ? '${origin.contactName}${origin.contactEmail.isNotEmpty ? ' <${origin.contactEmail}>' : ''}'
          : origin.contactEmail;
      buffer.write('\nContacto: $who');
    }
    if (origin.subtitle.isNotEmpty) {
      buffer.write('\n${origin.subtitle.trim()}');
    }
    if (note.trim().isNotEmpty) {
      buffer.write('\nNota: ${note.trim()}');
    }
    return buffer.toString();
  }

  /// Posts a structured cross-module message directly into a Teams `#canal`
  /// (`inbox/{roomId}/messages`) and updates `inbox/{roomId}.lastMessage` so
  /// teammates see the update immediately in real time.
  static Future<String> postToTeamChannel({
    String roomId = CoreConstants.teamRoomId,
    required WorkspaceCrossLink origin,
    String note = '',
    required String senderProfileId,
    required String senderName,
    String senderEmail = '',
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final cleanRoomId =
        roomId.trim().isNotEmpty ? roomId.trim() : CoreConstants.teamRoomId;
    final text = formatTeamShareMessage(origin: origin, note: note);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final ownerId = senderProfileId.trim().isNotEmpty
        ? senderProfileId.trim()
        : (senderEmail.trim().isNotEmpty ? senderEmail.trim() : 'staff');
    final displayName =
        senderName.trim().isNotEmpty ? senderName.trim() : 'Equipo';

    final roomRef = db.collection('inbox').doc(cleanRoomId);
    final msgRef = roomRef.collection('messages').doc();

    final msgPayload = <String, dynamic>{
      'id': msgRef.id,
      'ownerId': ownerId,
      'profileName': displayName,
      'ownerEmail': senderEmail.trim().toLowerCase(),
      'text': text,
      'type': 'text',
      'createdTime': nowMs,
      'referenceId': origin.id,
      'metadata': origin.toMetadataMap(),
    };

    // Ensure the team channel document exists cleanly with `isTeamRoom: true`.
    final roomSnap = await roomRef.get();
    if (!roomSnap.exists) {
      final slug = cleanRoomId == CoreConstants.teamRoomId
          ? 'general'
          : cleanRoomId.replaceFirst('team_', '');
      await roomRef.set(<String, dynamic>{
        'id': cleanRoomId,
        'name': '#$slug',
        'isTeamRoom': true,
        'isSupportRoom': false,
        'createdTime': nowMs,
        'profileIds': <String>[ownerId],
        'lastMessage': msgPayload,
      }, SetOptions(merge: true));
    } else {
      await roomRef.set(<String, dynamic>{
        'lastMessage': msgPayload,
      }, SetOptions(merge: true));
    }

    await msgRef.set(msgPayload);
    return msgRef.id;
  }

  /// Finds an existing CRM lead by [email] or creates a new one in `erpLeads`,
  /// links `mailThreads/{mailThreadId}.crmContactId` when provided, and records
  /// an `erpActivities` timeline entry so sales/support always stay in sync.
  static Future<({String leadId, bool createdLead})>
      upsertCrmLeadAndLogActivity({
    required String email,
    String name = '',
    String phone = '',
    String source = 'email',
    String activityType = 'email',
    required String activityTitle,
    String activityDetails = '',
    String agentId = '',
    String agentName = '',
    String mailThreadId = '',
    FirebaseFirestore? firestore,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty) return (leadId: '', createdLead: false);

    final db = firestore ?? FirebaseFirestore.instance;
    final leadsRef = db.collection('erpLeads');
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    String leadId = '';
    var createdLead = false;

    try {
      final existing = await leadsRef
          .where('email', isEqualTo: cleanEmail)
          .limit(1)
          .get();
      if (existing.docs.isNotEmpty) {
        leadId = existing.docs.first.id;
      }
    } catch (_) {}

    if (leadId.isEmpty) {
      final cleanName = name.trim().isNotEmpty
          ? name.trim()
          : cleanEmail.split('@').first;
      final newLeadRef = leadsRef.doc();
      await newLeadRef.set(<String, dynamic>{
        'id': newLeadRef.id,
        'name': cleanName,
        'email': cleanEmail,
        'phone': phone.trim(),
        'source': source,
        'status': 'nuevo',
        'pipelineStage': 'prospecto',
        'agentId': agentId.trim().toLowerCase(),
        'notes': activityDetails.trim().length > 600
            ? activityDetails.trim().substring(0, 600)
            : activityDetails.trim(),
        'createdAt': nowMs,
        'updatedAt': nowMs,
      });
      leadId = newLeadRef.id;
      createdLead = true;
    }

    await logCrmActivity(
      leadId: leadId,
      agentId: agentId,
      agentName: agentName,
      type: activityType,
      title: activityTitle,
      details: activityDetails,
      metadata: <String, dynamic>{
        if (mailThreadId.isNotEmpty) 'mailThreadId': mailThreadId,
        'contactEmail': cleanEmail,
      },
      firestore: db,
    );

    if (mailThreadId.trim().isNotEmpty) {
      try {
        await db.collection('mailThreads').doc(mailThreadId.trim()).update(
          <String, dynamic>{
            'crmContactId': leadId,
            'updatedAt': nowMs,
          },
        );
      } catch (_) {}
    }

    clearCache(email: cleanEmail);
    return (leadId: leadId, createdLead: createdLead);
  }

  /// Appends a CRM timeline entry (`erpActivities`) for [leadId].
  static Future<String> logCrmActivity({
    required String leadId,
    required String agentId,
    String agentName = '',
    String type = 'note',
    required String title,
    String details = '',
    Map<String, dynamic> metadata = const <String, dynamic>{},
    FirebaseFirestore? firestore,
  }) async {
    final cleanLeadId = leadId.trim();
    if (cleanLeadId.isEmpty) return '';
    try {
      final db = firestore ?? FirebaseFirestore.instance;
      final ref = db.collection('erpActivities').doc();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await ref.set(<String, dynamic>{
        'id': ref.id,
        'leadId': cleanLeadId,
        'agentId': agentId.trim().toLowerCase(),
        'agentName': agentName.trim(),
        'type': type.trim().isNotEmpty ? type.trim() : 'note',
        'title': title.trim().length > 220
            ? title.trim().substring(0, 220)
            : title.trim(),
        'details': details.trim().length > 2000
            ? details.trim().substring(0, 2000)
            : details.trim(),
        'timestamp': nowMs,
        'createdAt': nowMs,
        'metadata': metadata,
      });
      return ref.id;
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'WorkspaceHubService.logCrmActivity',
      );
      return '';
    }
  }

  /// Pure computation engine assembling a 360° [WorkspaceRelatedContext] from
  /// raw Firestore docs across CRM, Kanban, Mail, and ERP Incomes.
  static WorkspaceRelatedContext computeRelatedContext({
    required String email,
    List<Map<String, dynamic>> leads = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> kanbanTasks = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> mailThreads = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> incomes = const <Map<String, dynamic>>[],
  }) {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty) {
      return const WorkspaceRelatedContext(email: '');
    }

    Map<String, dynamic>? matchedLead;
    for (final l in leads) {
      if ((l['email'] ?? '').toString().trim().toLowerCase() == cleanEmail) {
        matchedLead = l;
        break;
      }
    }
    final leadId = (matchedLead?['_docId'] ?? matchedLead?['id'] ?? '')
        .toString()
        .trim();
    final leadName = (matchedLead?['name'] ?? '').toString().trim();
    final leadNameLower = leadName.toLowerCase();

    var openKanban = 0;
    var totalKanban = 0;
    var latestKanbanTs = -1;
    var latestKanbanTitle = '';
    var latestKanbanBoardId = '';

    for (final t in kanbanTasks) {
      final meta = t['metadata'] is Map
          ? Map<String, dynamic>.from(t['metadata'] as Map)
          : const <String, dynamic>{};
      final contactEmail =
          (meta['contactEmail'] ?? '').toString().trim().toLowerCase();
      final refId = (t['referenceId'] ?? '').toString().trim();
      final subtitle = (t['subtitle'] ?? '').toString().toLowerCase();
      final desc = (t['description'] ?? '').toString().toLowerCase();

      final matches = contactEmail == cleanEmail ||
          (leadId.isNotEmpty && refId == leadId) ||
          subtitle.contains(cleanEmail) ||
          desc.contains(cleanEmail);
      if (!matches) continue;

      totalKanban++;
      final status = (t['status'] ?? '').toString().trim().toLowerCase();
      if (status != 'done' && status != 'dismissed') {
        openKanban++;
      }
      final ts = _parseInt(t['createdAt']);
      if (ts >= latestKanbanTs) {
        latestKanbanTs = ts;
        latestKanbanTitle = (t['title'] ?? '').toString().trim();
        latestKanbanBoardId = (t['boardId'] ?? '').toString().trim();
      }
    }

    var mailCount = 0;
    var latestMailTs = -1;
    var latestMailId = '';
    var latestMailSubject = '';
    for (final th in mailThreads) {
      final from = (th['fromAddress'] ?? '').toString().trim().toLowerCase();
      final participants = th['participants'] is Iterable
          ? (th['participants'] as Iterable)
              .map((e) => e.toString().trim().toLowerCase())
              .toSet()
          : const <String>{};
      final crmContact = (th['crmContactId'] ?? '').toString().trim();
      final matches = from == cleanEmail ||
          participants.contains(cleanEmail) ||
          (leadId.isNotEmpty && crmContact == leadId);
      if (!matches) continue;

      mailCount++;
      final ts = _parseInt(th['lastMessageAt']);
      if (ts >= latestMailTs) {
        latestMailTs = ts;
        latestMailId = (th['_docId'] ?? th['id'] ?? '').toString().trim();
        latestMailSubject = (th['subject'] ?? '').toString().trim();
      }
    }

    var paidTotal = 0.0;
    var pendingTotal = 0.0;
    var currency = 'MXN';
    for (final inc in incomes) {
      final incEmail =
          (inc['clientEmail'] ?? inc['email'] ?? '').toString().trim().toLowerCase();
      final clientName = (inc['clientName'] ?? '').toString().trim().toLowerCase();
      final incLeadId = (inc['leadId'] ?? '').toString().trim();
      final matches = incEmail == cleanEmail ||
          (leadId.isNotEmpty && incLeadId == leadId) ||
          (leadNameLower.length >= 4 && clientName == leadNameLower);
      if (!matches) continue;

      final amount = _parseDouble(inc['amount']);
      final isPaid = inc['isPaid'] != false;
      final paidAmt = _parseDouble(inc['paidAmount']);
      if (isPaid) {
        paidTotal += amount;
      } else {
        paidTotal += paidAmt;
        final rem = amount - paidAmt;
        if (rem > 0) pendingTotal += rem;
      }
      final cur = (inc['currency'] ?? '').toString().trim();
      if (cur.isNotEmpty) currency = cur;
    }

    return WorkspaceRelatedContext(
      email: cleanEmail,
      crmLeadId: leadId,
      crmLeadName: leadName,
      crmStage: (matchedLead?['pipelineStage'] ?? '').toString().trim(),
      crmStatus: (matchedLead?['status'] ?? '').toString().trim(),
      crmAssignedAgent: (matchedLead?['agentId'] ?? '').toString().trim(),
      openKanbanCount: openKanban,
      totalKanbanCount: totalKanban,
      latestKanbanTitle: latestKanbanTitle,
      latestKanbanBoardId: latestKanbanBoardId,
      mailThreadCount: mailCount,
      latestMailThreadId: latestMailId,
      latestMailSubject: latestMailSubject,
      paidIncomesTotal: double.parse(paidTotal.toStringAsFixed(2)),
      pendingIncomesTotal: double.parse(pendingTotal.toStringAsFixed(2)),
      currency: currency,
    );
  }

  /// Fetches live 360° cross-module context for [email] across CRM, Kanban,
  /// Mail, and ERP (bounded & cached 3 minutes to keep Firestore reads lean).
  static Future<WorkspaceRelatedContext> findRelatedContextByEmail(
    String email, {
    bool forceRefresh = false,
    FirebaseFirestore? firestore,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) {
      return const WorkspaceRelatedContext(email: '');
    }

    final cached = _contextCache[cleanEmail];
    if (!forceRefresh &&
        firestore == null &&
        cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _contextCacheTtl) {
      return cached.context;
    }

    final db = firestore ?? FirebaseFirestore.instance;
    final useSharedCache = firestore == null && !forceRefresh;
    final results = await Future.wait<List<Map<String, dynamic>>>(
      <Future<List<Map<String, dynamic>>>>[
        _safeGetDocs(
          () => db
              .collection('erpLeads')
              .where('email', isEqualTo: cleanEmail)
              .limit(3)
              .get(),
        ),
        _getCachedKanbanDocs(db, useCache: useSharedCache),
        _safeGetDocs(
          () => db
              .collection('mailThreads')
              .where('participants', arrayContains: cleanEmail)
              .limit(20)
              .get(),
        ),
        _getCachedIncomeDocs(db, useCache: useSharedCache),
      ],
    );

    final ctx = computeRelatedContext(
      email: cleanEmail,
      leads: results[0],
      kanbanTasks: results[1],
      mailThreads: results[2],
      incomes: results[3],
    );

    if (firestore == null) {
      _contextCache[cleanEmail] = _CachedRelatedContext(
        context: ctx,
        fetchedAt: DateTime.now(),
      );
    }
    return ctx;
  }

  static Future<String> _resolveDefaultBoardId(
    FirebaseFirestore db, {
    required String module,
  }) async {
    try {
      final snap = await db.collection('kanbanBoards').limit(20).get();
      if (snap.docs.isEmpty) return '';
      final cleanMod = module.trim().toUpperCase();
      for (final doc in snap.docs) {
        final data = doc.data();
        if (data['isArchived'] == true) continue;
        final mod = (data['module'] ?? '').toString().trim().toUpperCase();
        if (mod == cleanMod) return doc.id;
      }
      for (final doc in snap.docs) {
        if (doc.data()['isArchived'] != true) return doc.id;
      }
      return snap.docs.first.id;
    } catch (_) {
      return '';
    }
  }

  static Future<List<Map<String, dynamic>>> _getCachedKanbanDocs(
    FirebaseFirestore db, {
    required bool useCache,
  }) async {
    final cached = _kanbanCache;
    if (useCache &&
        cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _collectionCacheTtl) {
      return cached.docs;
    }
    final docs = await _safeGetDocs(
      () => db.collection('kanbanTasks').limit(250).get(),
    );
    if (useCache) {
      _kanbanCache = _CachedDocList(docs: docs, fetchedAt: DateTime.now());
    }
    return docs;
  }

  static Future<List<Map<String, dynamic>>> _getCachedIncomeDocs(
    FirebaseFirestore db, {
    required bool useCache,
  }) async {
    final cached = _incomesCache;
    if (useCache &&
        cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _collectionCacheTtl) {
      return cached.docs;
    }
    final docs = await _safeGetDocs(
      () => db.collection('erpIncomes').limit(200).get(),
    );
    if (useCache) {
      _incomesCache = _CachedDocList(docs: docs, fetchedAt: DateTime.now());
    }
    return docs;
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

  static double _parseDouble(dynamic raw) {
    if (raw is num && raw.isFinite) return raw.toDouble();
    return double.tryParse((raw ?? '').toString().trim()) ?? 0.0;
  }
}

class _CachedRelatedContext {
  const _CachedRelatedContext({
    required this.context,
    required this.fetchedAt,
  });

  final WorkspaceRelatedContext context;
  final DateTime fetchedAt;
}

class _CachedDocList {
  const _CachedDocList({
    required this.docs,
    required this.fetchedAt,
  });

  final List<Map<String, dynamic>> docs;
  final DateTime fetchedAt;
}
