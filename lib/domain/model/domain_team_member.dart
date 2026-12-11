import '../../utils/enums/user_role.dart';

/// Unified representation of an active team member discovered automatically
/// via their verified corporate email domain (`@emxi.org`, `@gigmeout.com`,
/// `@itzli.mx`, etc.).
///
/// Shared single source of truth across `neom_inbox` (Teams), `neom_kanban`
/// (task assignees), `neom_mail` (personal mailboxes & supervisory hierarchy),
/// and `Admineom` (administrative profile, role assignment, and payroll view).
class DomainTeamMember {
  final String userId;
  final String profileId;
  final String name;
  final String email;
  final String photoUrl;
  final UserRole role;
  final bool isBanned;
  final bool isVerified;
  final int lastTimeOn;
  final bool isCurrentUser;

  const DomainTeamMember({
    required this.userId,
    required this.profileId,
    required this.name,
    required this.email,
    this.photoUrl = '',
    this.role = UserRole.subscriber,
    this.isBanned = false,
    this.isVerified = false,
    this.lastTimeOn = 0,
    this.isCurrentUser = false,
  });

  /// Canonical participant identifier used across inbox rooms and profiles.
  String get effectiveProfileId =>
      profileId.trim().isNotEmpty ? profileId.trim() : userId.trim();

  /// Human-friendly display name (falls back to email local-part if blank).
  String get displayName {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    final atIdx = email.indexOf('@');
    if (atIdx > 0) return email.substring(0, atIdx);
    return email.trim().isNotEmpty ? email.trim() : 'Colaborador';
  }

  /// 1-2 uppercase initials for compact avatars in Kanban, Teams & Mail.
  String get initials {
    final parts = displayName
        .split(RegExp(r'\s+'))
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) {
      return parts.first.substring(0, parts.first.length >= 2 ? 2 : 1).toUpperCase();
    }
    return '${parts.first[0]}${parts[1][0]}'.toUpperCase();
  }

  /// True when the account is active (not banned) and holds a domain email,
  /// making them automatically eligible for a staff role, mailbox, and tasks.
  bool get isActiveEligible => !isBanned && email.contains('@');

  /// True when the user already has an operational staff role (`support+`).
  bool get hasStaffRole => role.isSupportOrAbove;

  String get roleLabel => labelForRole(role);

  DomainTeamMember copyWith({
    String? userId,
    String? profileId,
    String? name,
    String? email,
    String? photoUrl,
    UserRole? role,
    bool? isBanned,
    bool? isVerified,
    int? lastTimeOn,
    bool? isCurrentUser,
  }) {
    return DomainTeamMember(
      userId: userId ?? this.userId,
      profileId: profileId ?? this.profileId,
      name: name ?? this.name,
      email: email ?? this.email,
      photoUrl: photoUrl ?? this.photoUrl,
      role: role ?? this.role,
      isBanned: isBanned ?? this.isBanned,
      isVerified: isVerified ?? this.isVerified,
      lastTimeOn: lastTimeOn ?? this.lastTimeOn,
      isCurrentUser: isCurrentUser ?? this.isCurrentUser,
    );
  }

  static String labelForRole(UserRole role) {
    switch (role) {
      case UserRole.superAdmin:
        return 'Super Admin';
      case UserRole.admin:
        return 'Admin';
      case UserRole.developer:
        return 'Dev';
      case UserRole.pos:
        return 'POS';
      case UserRole.erp:
        return 'ERP';
      case UserRole.support:
        return 'Soporte';
      case UserRole.editor:
        return 'Editor';
      case UserRole.subscriber:
        return 'Pendiente de rol';
    }
  }

  static UserRole parseRole(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final r in UserRole.values) {
      if (r.name.toLowerCase() == norm) return r;
    }
    return UserRole.subscriber;
  }
}
