import 'package:flutter_test/flutter_test.dart';
import 'package:neom_core/data/firestore/domain_team_directory.dart';
import 'package:neom_core/domain/model/domain_team_member.dart';
import 'package:neom_core/utils/enums/user_role.dart';

void main() {
  group('DomainTeamDirectory', () {
    test('normalizes URLs, @domains, and admin subdomains cleanly', () {
      expect(DomainTeamDirectory.normalizeDomain('@EMXI.org'), 'emxi.org');
      expect(
        DomainTeamDirectory.normalizeDomain('https://admin.itzli.mx/erp'),
        'itzli.mx',
      );
      expect(
        DomainTeamDirectory.normalizeDomain('https://www.gigmeout.com'),
        'gigmeout.com',
      );
    });

    test('matchesDomainEmail anchors strictly on @domain against spoofing', () {
      expect(
        DomainTeamDirectory.matchesDomainEmail('Ana@EMXI.org', 'emxi.org'),
        isTrue,
      );
      expect(
        DomainTeamDirectory.matchesDomainEmail('ana@evil-emxi.org', 'emxi.org'),
        isFalse,
      );
      expect(
        DomainTeamDirectory.matchesDomainEmail('ana@gmail.com', 'emxi.org'),
        isFalse,
      );
    });

    test('normalizeMembers retains only active @domain accounts, includes role-pending members, and orders by role rank', () {
      final result = DomainTeamDirectory.normalizeMembers(
        const <DomainTeamMember>[
          DomainTeamMember(
            userId: 'u_pending',
            profileId: 'p_pending',
            name: 'Sofía Nueva',
            email: 'sofia@emxi.org',
            role: UserRole.subscriber,
          ),
          DomainTeamMember(
            userId: 'u_banned',
            profileId: 'p_banned',
            name: 'Ex Empleado',
            email: 'ex@emxi.org',
            role: UserRole.support,
            isBanned: true,
          ),
          DomainTeamMember(
            userId: 'u_ext',
            profileId: 'p_ext',
            name: 'Lector Gmail',
            email: 'lector@gmail.com',
            role: UserRole.subscriber,
          ),
          DomainTeamMember(
            userId: 'u_admin',
            profileId: 'p_admin',
            name: 'Emmanuel Montoya',
            email: 'emmanuel@emxi.org',
            role: UserRole.superAdmin,
          ),
          DomainTeamMember(
            userId: 'u_erp',
            profileId: 'p_erp',
            name: 'Raúl Navarro',
            email: 'raul@emxi.org',
            role: UserRole.erp,
          ),
        ],
        domain: 'emxi.org',
        currentUserEmail: 'emmanuel@emxi.org',
      );

      expect(result.length, 3);
      expect(
        result.map((m) => m.email).toList(),
        ['emmanuel@emxi.org', 'raul@emxi.org', 'sofia@emxi.org'],
      );
      expect(result.first.isCurrentUser, isTrue);
      expect(result.last.hasStaffRole, isFalse);
      expect(result.last.isActiveEligible, isTrue);
    });

    test('matchesPayrollRecord matches nomina expenses by email, full name, or non-generic local part', () {
      expect(
        DomainTeamDirectory.matchesPayrollRecord(
          expenseData: const <String, dynamic>{
            'category': 'nomina',
            'vendor': 'Raul Navarro',
            'concept': 'Quincena 1 Diciembre',
          },
          userName: 'Raúl Navarro',
          userEmail: 'raul@emxi.org',
        ),
        isTrue,
      );
      expect(
        DomainTeamDirectory.matchesPayrollRecord(
          expenseData: const <String, dynamic>{
            'category': 'nomina',
            'description': 'Pago quincenal ervey@emxi.org',
          },
          userName: 'Ervey Castelo',
          userEmail: 'ervey@emxi.org',
        ),
        isTrue,
      );
      // Non-nomina categories must never match payroll.
      expect(
        DomainTeamDirectory.matchesPayrollRecord(
          expenseData: const <String, dynamic>{
            'category': 'software',
            'vendor': 'Raul Navarro',
          },
          userName: 'Raúl Navarro',
          userEmail: 'raul@emxi.org',
        ),
        isFalse,
      );
      // Generic prefixes like admin@ must not false-match unrelated payroll rows.
      expect(
        DomainTeamDirectory.matchesPayrollRecord(
          expenseData: const <String, dynamic>{
            'category': 'nomina',
            'concept': 'Nómina admin oficina',
          },
          userName: 'Carlos Pérez',
          userEmail: 'admin@emxi.org',
        ),
        isFalse,
      );
    });
  });
}
