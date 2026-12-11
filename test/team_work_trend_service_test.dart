import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/data/firestore/team_work_trend_service.dart';
import 'package:neom_core/domain/model/domain_team_member.dart';
import 'package:neom_core/domain/model/team_work_trend.dart';
import 'package:neom_core/utils/enums/user_role.dart';

void main() {
  final fixedNow = DateTime(2026, 12, 11, 16, 0);

  int dayHourMs(int daysAgo, int hour) {
    final dt = DateTime(fixedNow.year, fixedNow.month, fixedNow.day, hour)
        .subtract(Duration(days: daysAgo));
    return dt.millisecondsSinceEpoch;
  }

  String dayKeyAgo(int daysAgo) => TeamWorkTrendService.dateKey(
        DateTime(fixedNow.year, fixedNow.month, fixedNow.day)
            .subtract(Duration(days: daysAgo)),
      );

  group('TeamWorkTrendService', () {
    test('derives sensible default WorkAgreementSpec per contract and honors overrides', () {
      final full = WorkAgreementSpec.fromContract('tiempo_completo');
      expect(full.expectedDaysPerWeek, 5);
      expect(full.expectedHoursPerWeek, 40);

      final part = WorkAgreementSpec.fromContract('medio_tiempo');
      expect(part.expectedDaysPerWeek, 5);
      expect(part.expectedHoursPerWeek, 20);

      final custom = WorkAgreementSpec.fromAgentMap(<String, dynamic>{
        'contractType': 'freelance',
        'workMode': 'hibrido',
        'hrStatus': 'activo',
        'expectedDaysPerWeek': 4,
        'expectedHoursPerWeek': 24,
        'expectedWeeklyActions': 16,
      });
      expect(custom.expectedDaysPerWeek, 4);
      expect(custom.expectedHoursPerWeek, 24);
      expect(custom.expectedWeeklyActions, 16);
      expect(custom.workModeLabel, 'Híbrido');
    });

    test(
      'combines Admineom + Platform activity, computes compliance against agreement & week-over-week trend',
      () {
        final members = <DomainTeamMember>[
          DomainTeamMember(
            userId: 'u_ana',
            profileId: 'p_ana',
            name: 'Ana Editorial',
            email: 'ana@emxi.org',
            role: UserRole.erp,
            lastTimeOn: dayHourMs(0, 11),
          ),
          DomainTeamMember(
            userId: 'u_carlos',
            profileId: 'p_carlos',
            name: 'Carlos Ventas',
            email: 'carlos@emxi.org',
            role: UserRole.support,
            lastTimeOn: dayHourMs(10, 10),
          ),
          const DomainTeamMember(
            userId: 'u_lucia',
            profileId: 'p_lucia',
            name: 'Lucía Vacaciones',
            email: 'lucia@emxi.org',
            role: UserRole.admin,
          ),
        ];

        final agentDocs = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'role_editorial',
            'email': 'ana@emxi.org',
            'userId': 'u_ana',
            'contractType': 'medio_tiempo',
            'workMode': 'remoto',
            'hrStatus': 'activo',
            'expectedDaysPerWeek': 4,
            'expectedHoursPerWeek': 16,
            'expectedWeeklyActions': 10,
            'loginDates': <String>[
              dayKeyAgo(0),
              dayKeyAgo(1),
              dayKeyAgo(2),
              dayKeyAgo(3),
              dayKeyAgo(9),
            ],
          },
          <String, dynamic>{
            '_docId': 'role_ventas',
            'email': 'carlos@emxi.org',
            'userId': 'u_carlos',
            'contractType': 'tiempo_completo',
            'workMode': 'presencial',
            'hrStatus': 'activo',
            'loginDates': <String>[dayKeyAgo(10), dayKeyAgo(9), dayKeyAgo(8)],
          },
          <String, dynamic>{
            '_docId': 'role_admin',
            'email': 'lucia@emxi.org',
            'userId': 'u_lucia',
            'contractType': 'tiempo_completo',
            'hrStatus': 'vacaciones',
          },
        ];

        final kanbanTasks = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'kb1',
            'title': 'Dictamen novela primavera',
            'status': 'done',
            'assigneeIds': <String>['ana@emxi.org'],
            'completedAt': dayHourMs(0, 14),
            'estimateMinutes': 180,
          },
          <String, dynamic>{
            '_docId': 'kb2',
            'title': 'Revisión portada FIL',
            'status': 'done',
            'assigneeIds': <String>['ana@emxi.org'],
            'completedAt': dayHourMs(1, 15),
            'estimateMinutes': 120,
          },
          <String, dynamic>{
            '_docId': 'kb3',
            'title': 'Seguimiento cliente pendiente',
            'status': 'in_progress',
            'assigneeIds': <String>['ana@emxi.org'],
            'createdAt': dayHourMs(2, 10),
          },
        ];

        final erpActivities = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'act1',
            'agentId': 'ana@emxi.org',
            'type': 'call',
            'title': 'Llamada con autora',
            'duration': 45,
            'timestamp': dayHourMs(2, 12),
          },
          <String, dynamic>{
            '_docId': 'act2',
            'agentId': 'carlos@emxi.org',
            'type': 'email',
            'title': 'Cotización anterior',
            'duration': 20,
            'timestamp': dayHourMs(10, 12),
          },
        ];

        final teamMessages = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'm1',
            'ownerId': 'p_ana',
            'text': 'Ya quedó actualizado el catálogo de esta semana',
            '_roomLabel': '#general',
            'createdTime': dayHourMs(0, 13),
          },
          <String, dynamic>{
            '_docId': 'm2',
            'ownerId': 'p_ana',
            'text': 'Subo dictamen al tablero',
            '_roomLabel': '#ventas',
            'createdTime': dayHourMs(3, 11),
          },
        ];

        final mailThreads = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'th1',
            'mailbox': 'ana@emxi.org',
            'folder': 'sent',
            'subject': 'Confirmación de ISBN',
            'lastMessageAt': dayHourMs(1, 11),
          },
        ];

        final platformFeed = <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'pf1',
            'ownerId': 'p_ana',
            'activityFeedType': 'newBlogPost',
            'message': 'Crónica de lanzamiento EMXI',
            'createdTime': dayHourMs(1, 17),
          },
        ];

        final snap = TeamWorkTrendService.computeSnapshot(
          domain: 'emxi.org',
          members: members,
          agentDocs: agentDocs,
          kanbanTasks: kanbanTasks,
          erpActivities: erpActivities,
          teamMessages: teamMessages,
          mailThreads: mailThreads,
          platformFeed: platformFeed,
          now: fixedNow,
        );

        expect(snap.totalMembers, 3);
        expect(snap.domain, 'emxi.org');

        final ana = snap.reportForEmail('ana@emxi.org')!;
        expect(ana.activeDaysThisWeek, 4);
        expect(ana.kanbanCompletedThisWeek, 2);
        expect(ana.kanbanOpenCount, 1);
        expect(ana.crmActivitiesThisWeek, 1);
        expect(ana.teamMessagesThisWeek, 2);
        expect(ana.emailsHandledThisWeek, 1);
        expect(ana.platformEventsThisWeek, 2); // lastTimeOn + newBlogPost
        expect(ana.admineomActionsThisWeek, greaterThanOrEqualTo(7));
        expect(ana.platformActionsThisWeek, 2);
        expect(ana.complianceStatus, anyOf(WorkComplianceStatus.onTrack, WorkComplianceStatus.exceeding));
        expect(ana.trendDirection, WorkTrendDirection.up);
        expect(ana.dailyBuckets.length, 14);

        final carlos = snap.reportForEmail('carlos@emxi.org')!;
        expect(carlos.activeDaysThisWeek, 0);
        expect(carlos.activeDaysPreviousWeek, 3);
        expect(carlos.complianceStatus, WorkComplianceStatus.belowAgreement);
        expect(carlos.trendDirection, WorkTrendDirection.down);

        final lucia = snap.reportForEmail('lucia@emxi.org')!;
        expect(lucia.complianceStatus, WorkComplianceStatus.paused);
        expect(snap.pausedCount, 1);

        // Origin filter separates Admineom highlights from Platform highlights
        final admineomOnly = snap.highlightsFor(origin: WorkActivityOrigin.admineom);
        final platformOnly = snap.highlightsFor(origin: WorkActivityOrigin.platform);
        expect(admineomOnly, isNotEmpty);
        expect(platformOnly, isNotEmpty);
        expect(
          platformOnly.any((h) => h.title.contains('blog de la plataforma')),
          isTrue,
        );
      },
    );
  });
}
