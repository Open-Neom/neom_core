import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/data/firestore/workspace_hub_service.dart';
import 'package:neom_core/domain/model/workspace_cross_link.dart';

void main() {
  tearDown(WorkspaceActionBridge.clear);

  group('WorkspaceCrossLink', () {
    test('round-trips through Kanban task fields for any domain', () {
      const origin = WorkspaceCrossLink(
        kind: WorkspaceEntityKind.email,
        id: 'thread_42',
        title: 'Cotización libro 200 ejemplares',
        subtitle: 'Necesitamos fecha de entrega',
        contactEmail: 'Autora@Ejemplo.com ',
        contactName: 'Sofía Luna',
        domain: 'Itzli.mx',
      );

      final payload = WorkspaceHubService.buildKanbanTaskPayload(
        taskId: 'task_1',
        title: 'Cotizar impresión 200 ejemplares',
        subtitle: 'De: Sofía Luna',
        description: 'Detalles del correo',
        priority: 'high',
        module: 'CRM',
        boardId: 'board_ops',
        assigneeIds: const <String>['Ana@Itzli.mx', 'ana@itzli.mx'],
        createdBy: 'supervisor@itzli.mx',
        origin: origin,
        now: DateTime(2026, 12, 11, 10, 0),
      );

      expect(payload['id'], 'task_1');
      expect(payload['date'], '2026-12-11');
      expect(payload['referenceCollection'], 'mailThreads');
      expect(payload['referenceId'], 'thread_42');
      expect(payload['agentId'], 'ana@itzli.mx');
      expect(payload['assigneeIds'], <String>['ana@itzli.mx']);
      expect(payload['priority'], 'high');

      final restored = WorkspaceCrossLink.fromTaskFields(
        referenceCollection: payload['referenceCollection'] as String,
        referenceId: payload['referenceId'] as String,
        metadata: payload['metadata'] as Map<String, dynamic>,
      );

      expect(restored, isNotNull);
      expect(restored!.kind, WorkspaceEntityKind.email);
      expect(restored.id, 'thread_42');
      expect(restored.contactEmail, 'autora@ejemplo.com');
      expect(restored.contactName, 'Sofía Luna');
      expect(restored.domain, 'itzli.mx');
    });

    test('resolves legacy CRM task without originKind metadata', () {
      final link = WorkspaceCrossLink.fromTaskFields(
        referenceCollection: 'erpLeads',
        referenceId: 'lead_99',
        metadata: const <String, dynamic>{
          'contactEmail': 'cliente@empresa.mx',
        },
      );

      expect(link, isNotNull);
      expect(link!.kind, WorkspaceEntityKind.crmLead);
      expect(link.id, 'lead_99');
      expect(link.contactEmail, 'cliente@empresa.mx');
    });
  });

  group('WorkspaceHubService.formatTeamShareMessage', () {
    test('formats email, kanban, CRM, and ERP origin cards cleanly', () {
      const origin = WorkspaceCrossLink(
        kind: WorkspaceEntityKind.crmLead,
        id: 'lead_7',
        title: 'Editorial Norte',
        subtitle: 'Etapa: Propuesta · MXN 18,000',
        contactName: 'Carlos Ruiz',
        contactEmail: 'carlos@norte.mx',
      );

      final msg = WorkspaceHubService.formatTeamShareMessage(
        origin: origin,
        note: 'Revisar antes de las 4pm',
      );

      expect(msg, contains('🤝 [CRM] Editorial Norte'));
      expect(msg, contains('Contacto: Carlos Ruiz <carlos@norte.mx>'));
      expect(msg, contains('Etapa: Propuesta · MXN 18,000'));
      expect(msg, contains('Nota: Revisar antes de las 4pm'));
    });
  });

  group('WorkspaceHubService.computeRelatedContext', () {
    test('aggregates CRM, Kanban, Mail, and ERP financials for a client email',
        () {
      final ctx = WorkspaceHubService.computeRelatedContext(
        email: 'Cliente@Empresa.com',
        leads: const <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'lead_10',
            'name': 'María Pérez',
            'email': 'cliente@empresa.com',
            'pipelineStage': 'negociacion',
            'status': 'en_proceso',
            'agentId': 'ventas@gigmeout.com',
          },
        ],
        kanbanTasks: const <Map<String, dynamic>>[
          <String, dynamic>{
            'title': 'Preparar contrato',
            'boardId': 'board_sales',
            'status': 'pending',
            'createdAt': 2000,
            'referenceId': 'lead_10',
            'metadata': <String, dynamic>{'contactEmail': 'cliente@empresa.com'},
          },
          <String, dynamic>{
            'title': 'Llamada inicial',
            'boardId': 'board_sales',
            'status': 'done',
            'createdAt': 1000,
            'metadata': <String, dynamic>{'contactEmail': 'cliente@empresa.com'},
          },
          <String, dynamic>{
            'title': 'Tarea de otro cliente',
            'status': 'pending',
            'createdAt': 3000,
            'metadata': <String, dynamic>{'contactEmail': 'otro@correo.com'},
          },
        ],
        mailThreads: const <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'thr_1',
            'subject': 'Consulta de plan anual',
            'fromAddress': 'cliente@empresa.com',
            'participants': <String>['cliente@empresa.com', 'hola@gigmeout.com'],
            'lastMessageAt': 5000,
          },
        ],
        incomes: const <Map<String, dynamic>>[
          <String, dynamic>{
            'clientName': 'María Pérez',
            'amount': 5000,
            'isPaid': true,
            'currency': 'MXN',
          },
          <String, dynamic>{
            'clientEmail': 'cliente@empresa.com',
            'amount': 3000,
            'isPaid': false,
            'paidAmount': 1000,
            'currency': 'MXN',
          },
        ],
      );

      expect(ctx.hasAnyLink, isTrue);
      expect(ctx.hasCrmLead, isTrue);
      expect(ctx.crmLeadId, 'lead_10');
      expect(ctx.crmStage, 'negociacion');
      expect(ctx.openKanbanCount, 1);
      expect(ctx.totalKanbanCount, 2);
      expect(ctx.latestKanbanTitle, 'Preparar contrato');
      expect(ctx.latestKanbanBoardId, 'board_sales');
      expect(ctx.mailThreadCount, 1);
      expect(ctx.latestMailThreadId, 'thr_1');
      expect(ctx.paidIncomesTotal, 6000.0);
      expect(ctx.pendingIncomesTotal, 2000.0);
      expect(ctx.currency, 'MXN');
    });
  });

  group('WorkspaceActionBridge', () {
    test('dispatches every cross-link kind to registered host delegates',
        () async {
      final calls = <String>[];

      WorkspaceActionBridge.register(
        openMail: ({to = '', subject = '', body = '', threadId = ''}) {
          calls.add('mail:$threadId:$to:$subject');
        },
        openTeams: ({roomId = '', channelSlug = ''}) {
          calls.add('teams:$roomId:$channelSlug');
        },
        openKanban: ({boardId = '', taskId = ''}) {
          calls.add('kanban:$boardId:$taskId');
        },
        openCrm: ({leadId = '', email = ''}) {
          calls.add('crm:$leadId:$email');
        },
        openErp: ({tab = ''}) {
          calls.add('erp:$tab');
        },
      );

      expect(WorkspaceActionBridge.canOpenMail, isTrue);
      expect(WorkspaceActionBridge.canOpenTeams, isTrue);
      expect(WorkspaceActionBridge.canOpenKanban, isTrue);
      expect(WorkspaceActionBridge.canOpenCrm, isTrue);
      expect(WorkspaceActionBridge.canOpenErp, isTrue);

      await WorkspaceActionBridge.openCrossLink(
        const WorkspaceCrossLink(
          kind: WorkspaceEntityKind.email,
          id: 't1',
          title: 'Hola',
          contactEmail: 'a@b.com',
        ),
      );
      await WorkspaceActionBridge.openCrossLink(
        const WorkspaceCrossLink(
          kind: WorkspaceEntityKind.chat,
          id: 'm1',
          title: 'Chat',
          channelRoomId: 'team_soporte',
        ),
      );
      await WorkspaceActionBridge.openCrossLink(
        const WorkspaceCrossLink(
          kind: WorkspaceEntityKind.crmLead,
          id: 'l1',
          title: 'Lead',
          contactEmail: 'lead@b.com',
        ),
      );
      await WorkspaceActionBridge.openCrossLink(
        const WorkspaceCrossLink(
          kind: WorkspaceEntityKind.erpIncome,
          id: 'inc1',
          title: 'Cobro',
        ),
      );

      expect(calls, <String>[
        'mail:t1:a@b.com:Hola',
        'teams:team_soporte:',
        'crm:l1:lead@b.com',
        'erp:finanzas',
      ]);
    });
  });
}
