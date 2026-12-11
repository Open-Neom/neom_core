import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/data/firestore/team_work_schedule_service.dart';
import 'package:neom_core/domain/model/domain_team_member.dart';
import 'package:neom_core/domain/model/team_work_schedule.dart';
import 'package:neom_core/domain/model/team_work_trend.dart';
import 'package:neom_core/utils/enums/user_role.dart';

void main() {
  group('WorkDaySchedule & WorkScheduleRolePolicy', () {
    test('calculates daily net hours subtracting break time and distributes defaults cleanly', () {
      const day = WorkDaySchedule(
        weekday: 'monday',
        enabled: true,
        start: '09:00',
        end: '18:00',
        breakMinutes: 60,
      );
      expect(day.netHours, 8.0);

      final defaults = WorkDaySchedule.defaultForAgreement(
        const WorkAgreementSpec(
          contractType: 'medio_tiempo',
          expectedDaysPerWeek: 5,
          expectedHoursPerWeek: 20,
        ),
      );
      final total = defaults.values.fold<double>(0, (s, d) => s + d.netHours);
      expect(total, 20.0);
      expect(defaults['saturday']!.enabled, isFalse);
    });

    test('enforces RH and higher UserRole approval hierarchy', () {
      const supportMember = DomainTeamMember(
        userId: 'u_sop',
        profileId: 'p_sop',
        name: 'Ana Soporte',
        email: 'ana@itzli.mx',
        role: UserRole.support,
      );
      const erpMember = DomainTeamMember(
        userId: 'u_erp',
        profileId: 'p_erp',
        name: 'Carlos ERP',
        email: 'carlos@itzli.mx',
        role: UserRole.erp,
      );
      const adminMember = DomainTeamMember(
        userId: 'u_adm',
        profileId: 'p_adm',
        name: 'Emmanuel Admin',
        email: 'emmanuel@itzli.mx',
        role: UserRole.admin,
      );

      // Support cannot approve own hours or higher roles.
      expect(
        WorkScheduleRolePolicy.canApproveFor(
          actorRole: UserRole.support,
          actorEmail: 'ana@itzli.mx',
          target: supportMember,
        ),
        isFalse,
      );
      // Higher UserRole (erp > support) CAN approve lower role.
      expect(
        WorkScheduleRolePolicy.canApproveFor(
          actorRole: UserRole.erp,
          actorEmail: 'carlos@itzli.mx',
          target: supportMember,
        ),
        isTrue,
      );
      // Same role non-HR cannot approve peer.
      expect(
        WorkScheduleRolePolicy.canApproveFor(
          actorRole: UserRole.erp,
          actorEmail: 'otro@itzli.mx',
          target: erpMember,
        ),
        isFalse,
      );
      // HR collaborator CAN approve peers and non-superAdmin roles.
      expect(
        WorkScheduleRolePolicy.canApproveFor(
          actorRole: UserRole.erp,
          actorEmail: 'rh@itzli.mx',
          target: adminMember,
          actorIsHr: true,
        ),
        isTrue,
      );
      // Admin can approve support, erp, and admin.
      expect(
        WorkScheduleRolePolicy.canApproveFor(
          actorRole: UserRole.admin,
          actorEmail: 'emmanuel@itzli.mx',
          target: supportMember,
        ),
        isTrue,
      );
      expect(
        WorkScheduleRolePolicy.isHrArea(
          const WorkAgreementSpec(teamArea: 'RH', positionTitle: 'Talento'),
        ),
        isTrue,
      );
    });
  });

  group('TeamWorkScheduleService.computeSnapshot', () {
    test('computes planned hours, early-exit/day-off effective week hours, and team logbook', () {
      final weekRef = DateTime(2026, 12, 9); // Wednesday Dec 9, 2026 (week Mon Dec 7 - Sun Dec 13)

      const ana = DomainTeamMember(
        userId: 'u_ana',
        profileId: 'p_ana',
        name: 'Ana Editorial',
        email: 'ana@emxi.org',
        role: UserRole.support,
      );
      const luis = DomainTeamMember(
        userId: 'u_luis',
        profileId: 'p_luis',
        name: 'Luis Finanzas',
        email: 'luis@emxi.org',
        role: UserRole.erp,
      );

      final snap = TeamWorkScheduleService.computeSnapshot(
        domain: 'emxi.org',
        members: const <DomainTeamMember>[ana, luis],
        weekDate: weekRef,
        agentDocs: <Map<String, dynamic>>[
          <String, dynamic>{
            '_docId': 'staff_u_ana',
            'email': 'ana@emxi.org',
            'contractType': 'tiempo_completo',
            'expectedDaysPerWeek': 5,
            'expectedHoursPerWeek': 40,
            'scheduleApprovedBy': 'RH EMXI <rh@emxi.org>',
            'weeklyWorkSchedule': <String, dynamic>{
              'monday': {'enabled': true, 'start': '09:00', 'end': '18:00', 'breakMinutes': 60},
              'tuesday': {'enabled': true, 'start': '09:00', 'end': '18:00', 'breakMinutes': 60},
              'wednesday': {'enabled': true, 'start': '09:00', 'end': '18:00', 'breakMinutes': 60},
              'thursday': {'enabled': true, 'start': '09:00', 'end': '18:00', 'breakMinutes': 60},
              'friday': {'enabled': true, 'start': '09:00', 'end': '18:00', 'breakMinutes': 60},
              'saturday': {'enabled': false, 'start': '09:00', 'end': '13:00', 'breakMinutes': 0},
              'sunday': {'enabled': false, 'start': '09:00', 'end': '13:00', 'breakMinutes': 0},
            },
            'scheduleExceptions': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'ex_1',
                'date': '2026-12-10', // Thursday
                'type': 'early_exit',
                'status': 'approved',
                'endTime': '15:00',
                'hoursDelta': -3.0,
                'reason': 'Cita médica',
                'requestedByEmail': 'ana@emxi.org',
                'requestedByName': 'Ana Editorial',
                'createdAt': 2000,
              },
              <String, dynamic>{
                'id': 'ex_2',
                'date': '2026-12-11', // Friday
                'type': 'day_off',
                'status': 'pending',
                'hoursDelta': -8.0,
                'reason': 'Trámite familiar',
                'requestedByEmail': 'ana@emxi.org',
                'requestedByName': 'Ana Editorial',
                'createdAt': 3000,
              },
              <String, dynamic>{
                'id': 'ex_3',
                'date': '2026-12-12', // Saturday compensation
                'type': 'extra_hours',
                'status': 'approved',
                'startTime': '09:00',
                'endTime': '13:00',
                'hoursDelta': 4.0,
                'reason': 'Compensación cierre semanal',
                'requestedByEmail': 'ana@emxi.org',
                'requestedByName': 'Ana Editorial',
                'createdAt': 3500,
              },
            ],
          },
          <String, dynamic>{
            '_docId': 'staff_u_luis',
            'email': 'luis@emxi.org',
            'contractType': 'medio_tiempo',
            'expectedDaysPerWeek': 5,
            'expectedHoursPerWeek': 20,
          },
        ],
      );

      expect(snap.records.length, 2);
      final anaRec = snap.findByEmail('ana@emxi.org')!;
      expect(anaRec.approvedWeeklyHours, 40.0);
      expect(anaRec.plannedBaseWeeklyHours, 40.0);
      expect(anaRec.matchesApprovedHours, isTrue);
      // 40 - 3 (early exit) - 8 (day off) + 4 (compensation) = 33h effective
      expect(anaRec.effectiveHoursForWeek(snap.weekStart), 33.0);
      expect(anaRec.pendingExceptionsCount, 1);

      // Suggested delta helpers calculate accurately against weekday schedule
      expect(
        anaRec.suggestedDeltaFor(
          date: DateTime(2026, 12, 10),
          type: WorkScheduleExceptionType.earlyExit,
          customEndTime: '15:00',
        ),
        -3.0,
      );
      expect(
        anaRec.suggestedDeltaFor(
          date: DateTime(2026, 12, 11),
          type: WorkScheduleExceptionType.dayOff,
        ),
        -8.0,
      );

      expect(snap.totalApprovedHours, 60.0);
      expect(snap.totalPlannedHours, 60.0);
      expect(snap.totalEffectiveWeekHours, 53.0);
      expect(snap.totalPendingRequests, 1);
      expect(snap.logbookEntries(onlyCurrentWeek: true).length, 3);
    });
  });
}
