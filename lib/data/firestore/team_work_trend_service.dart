import 'package:cloud_firestore/cloud_firestore.dart';

import '../../domain/model/domain_team_member.dart';
import '../../domain/model/team_work_trend.dart';
import '../../utils/neom_error_logger.dart';
import 'domain_team_directory.dart';

/// Aggregates live internal work activity across **Admineom** (Kanban, CRM/ERP,
/// Domain Mail, Teams chat, daily check-ins) and the **domain platform**
/// (`globalActivityFeed`, `users.lastTimeOn`), comparing every active
/// `@<domain>` collaborator against their configured [WorkAgreementSpec].
///
/// Designed with a pure deterministic [computeSnapshot] core so all scoring,
/// trend calculations, and agreement evaluations are unit-tested without IO.
class TeamWorkTrendService {
  TeamWorkTrendService._();

  static const Duration _cacheTtl = Duration(minutes: 5);
  static final Map<String, _CachedWorkSnapshot> _cache =
      <String, _CachedWorkSnapshot>{};
  static final Set<String> _dailyHeartbeatSentKeys = <String>{};

  /// Formats a [DateTime] into canonical local `YYYY-MM-DD`.
  static String dateKey(DateTime dt) {
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// Clears cached work-trend snapshots (e.g. after editing an agreement or
  /// switching tenant / signing out).
  static void clearCache({String? domain}) {
    if (domain == null || domain.trim().isEmpty) {
      _cache.clear();
    } else {
      _cache.remove(DomainTeamDirectory.normalizeDomain(domain));
    }
  }

  /// Pure deterministic engine that transforms raw Firestore maps from all
  /// Open Neom modules into a [TeamWorkHighlightsSnapshot].
  static TeamWorkHighlightsSnapshot computeSnapshot({
    required String domain,
    required List<DomainTeamMember> members,
    List<Map<String, dynamic>> agentDocs = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> kanbanTasks = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> erpActivities = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> teamMessages = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> mailThreads = const <Map<String, dynamic>>[],
    List<Map<String, dynamic>> platformFeed = const <Map<String, dynamic>>[],
    DateTime? now,
    int windowDays = 14,
  }) {
    final cleanDomain = DomainTeamDirectory.normalizeDomain(domain);
    final ref = (now ?? DateTime.now()).toLocal();
    final today = DateTime(ref.year, ref.month, ref.day);
    final safeWindow = windowDays.clamp(7, 30);
    final windowStart = today.subtract(Duration(days: safeWindow - 1));
    final thisWeekStart = today.subtract(const Duration(days: 6));
    final prevWeekStart = today.subtract(const Duration(days: 13));

    final windowStartMs = windowStart.millisecondsSinceEpoch;
    final thisWeekStartMs = thisWeekStart.millisecondsSinceEpoch;
    final prevWeekStartMs = prevWeekStart.millisecondsSinceEpoch;

    final orderedDateKeys = <String>[
      for (var i = safeWindow - 1; i >= 0; i--)
        dateKey(today.subtract(Duration(days: i))),
    ];
    final thisWeekKeys = orderedDateKeys.length >= 7
        ? orderedDateKeys.sublist(orderedDateKeys.length - 7).toSet()
        : orderedDateKeys.toSet();
    final prevWeekKeys = orderedDateKeys.length >= 14
        ? orderedDateKeys
            .sublist(orderedDateKeys.length - 14, orderedDateKeys.length - 7)
            .toSet()
        : <String>{};

    // Index erpAgents by email / userId / normalized name so agreements & login
    // attendance attach cleanly even when docs use `role_<slug>` IDs.
    final agentByEmail = <String, Map<String, dynamic>>{};
    final agentByUserId = <String, Map<String, dynamic>>{};
    for (final a in agentDocs) {
      final email = (a['email'] ?? '').toString().trim().toLowerCase();
      final uid = (a['userId'] ?? '').toString().trim();
      if (email.isNotEmpty) agentByEmail[email] = a;
      if (uid.isNotEmpty) agentByUserId[uid] = a;
    }

    // Build per-member accumulators and identifier lookup map.
    final accumulators = <String, _MemberAccumulator>{};
    final identifierToEmail = <String, String>{};

    void registerKey(String rawKey, String memberEmail) {
      final clean = rawKey.trim().toLowerCase();
      if (clean.length < 2) return;
      identifierToEmail.putIfAbsent(clean, () => memberEmail);
    }

    for (final member in members) {
      final email = member.email.trim().toLowerCase();
      if (email.isEmpty) continue;
      final agentDoc = agentByEmail[email] ?? agentByUserId[member.userId];
      final agreement = agentDoc != null
          ? WorkAgreementSpec.fromAgentMap(agentDoc)
          : WorkAgreementSpec.fromContract(
              member.hasStaffRole ? 'tiempo_completo' : 'medio_tiempo',
            );
      final agentDocId = (agentDoc?['_docId'] ?? agentDoc?['id'] ?? '')
          .toString()
          .trim();

      final acc = _MemberAccumulator(
        member: member,
        agreement: agreement,
        agentDocId: agentDocId,
        orderedDateKeys: orderedDateKeys,
      );
      accumulators[email] = acc;

      registerKey(email, email);
      registerKey(member.userId, email);
      registerKey(member.effectiveProfileId, email);
      if (member.name.trim().isNotEmpty) {
        registerKey(member.name, email);
      }
      if (agentDoc != null) {
        registerKey((agentDoc['_docId'] ?? '').toString(), email);
        registerKey((agentDoc['id'] ?? '').toString(), email);
        registerKey((agentDoc['initials'] ?? '').toString(), email);
        registerKey((agentDoc['internalName'] ?? '').toString(), email);
        registerKey((agentDoc['name'] ?? '').toString(), email);

        final lastActive = _parseEpochMs(agentDoc['lastActiveAt']);
        if (lastActive > acc.lastActiveAtMs) acc.lastActiveAtMs = lastActive;

        // Ingest recorded Admineom/ERP login dates inside the window.
        if (agentDoc['loginDates'] is Iterable) {
          for (final rawDate in agentDoc['loginDates'] as Iterable) {
            final key = (rawDate ?? '').toString().trim();
            if (!acc.buckets.containsKey(key)) continue;
            final b = acc.buckets[key]!;
            b.hadLoginCheckIn = true;
            if (b.admineomActions == 0) {
              b.admineomActions += 1;
              b.explicitMinutes += 45;
            }
            final parsedDay = DateTime.tryParse(key);
            if (parsedDay != null) {
              final dayNoon = DateTime(
                parsedDay.year,
                parsedDay.month,
                parsedDay.day,
                12,
              ).millisecondsSinceEpoch;
              if (dayNoon > acc.lastActiveAtMs) acc.lastActiveAtMs = dayNoon;
            }
          }
        }
      }

      // Ingest public domain-platform `users.lastTimeOn`.
      if (member.lastTimeOn > 0) {
        if (member.lastTimeOn > acc.lastActiveAtMs) {
          acc.lastActiveAtMs = member.lastTimeOn;
        }
        if (member.lastTimeOn >= windowStartMs) {
          final dt = DateTime.fromMillisecondsSinceEpoch(member.lastTimeOn);
          final key = dateKey(dt);
          final b = acc.buckets[key];
          if (b != null) {
            b.platformActions += 1;
            b.explicitMinutes += 30;
            b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
          }
          if (member.lastTimeOn >= thisWeekStartMs) {
            acc.platformEventsThisWeek++;
          }
          acc.highlights.add(
            WorkHighlightEvent(
              id: 'plat_login_${member.userId}_${member.lastTimeOn}',
              memberEmail: email,
              memberName: member.displayName,
              origin: WorkActivityOrigin.platform,
              source: WorkHighlightSource.platform,
              title: 'Sesión activa en $cleanDomain',
              detail: 'Actividad reciente registrada en la plataforma del dominio.',
              timestampMs: member.lastTimeOn,
              estimatedMinutes: 30,
            ),
          );
        }
      }
    }

    String? resolveMemberEmail(Iterable<dynamic> candidates) {
      for (final raw in candidates) {
        if (raw == null) continue;
        final key = raw.toString().trim().toLowerCase();
        if (key.isEmpty) continue;
        final direct = identifierToEmail[key];
        if (direct != null) return direct;
      }
      return null;
    }

    // 1) Kanban tasks (Admineom operational deliverables)
    for (final task in kanbanTasks) {
      final status = (task['status'] ?? '').toString().trim().toLowerCase();
      final title = (task['title'] ?? 'Tarea Kanban').toString().trim();
      final boardId = (task['boardId'] ?? task['module'] ?? '').toString().trim();
      final assignees = <dynamic>[
        if (task['assigneeIds'] is Iterable) ...(task['assigneeIds'] as Iterable),
        task['agentId'],
      ];
      final matchedEmails = <String>{};
      for (final candidate in assignees) {
        final resolved = resolveMemberEmail(<dynamic>[candidate]);
        if (resolved != null) matchedEmails.add(resolved);
      }
      if (matchedEmails.isEmpty) continue;

      final completedAt = _parseEpochMs(task['completedAt']);
      final createdAt = _parseEpochMs(task['createdAt']);
      final estimateMin = _parseInt(task['estimateMinutes']);
      final creditedMin = estimateMin > 0 ? estimateMin.clamp(15, 240) : 45;

      for (final email in matchedEmails) {
        final acc = accumulators[email]!;
        if (status != 'done' && status != 'dismissed') {
          acc.kanbanOpenCount++;
        }

        final eventTs = status == 'done' && completedAt > 0
            ? completedAt
            : createdAt;
        if (eventTs <= 0 || eventTs < windowStartMs) continue;

        if (eventTs > acc.lastActiveAtMs) acc.lastActiveAtMs = eventTs;
        final dt = DateTime.fromMillisecondsSinceEpoch(eventTs);
        final key = dateKey(dt);
        final b = acc.buckets[key];
        if (b != null) {
          b.admineomActions += status == 'done' ? 2 : 1;
          b.explicitMinutes += status == 'done' ? creditedMin : 20;
          b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
        }

        if (status == 'done' && eventTs >= thisWeekStartMs) {
          acc.kanbanCompletedThisWeek++;
        }

        if (status == 'done') {
          acc.highlights.add(
            WorkHighlightEvent(
              id: 'kb_${task['_docId'] ?? task['id'] ?? eventTs}_$email',
              memberEmail: email,
              memberName: acc.member.displayName,
              origin: WorkActivityOrigin.admineom,
              source: WorkHighlightSource.kanban,
              title: 'Completó tarjeta Kanban: $title',
              detail: boardId.isNotEmpty ? 'Tablero $boardId' : 'Kanban operativo',
              timestampMs: eventTs,
              estimatedMinutes: creditedMin,
            ),
          );
        }
      }
    }

    // 2) ERP / CRM activities (calls, emails, meetings, follow-ups)
    for (final act in erpActivities) {
      final ts = _parseEpochMs(act['timestamp'] ?? act['createdAt']);
      if (ts < windowStartMs) continue;
      final email = resolveMemberEmail(<dynamic>[
        act['agentId'],
        act['agentName'],
        act['createdBy'],
      ]);
      if (email == null) continue;
      final acc = accumulators[email]!;
      if (ts > acc.lastActiveAtMs) acc.lastActiveAtMs = ts;

      final durationMin = _parseInt(act['duration']);
      final creditedMin = durationMin > 0 ? durationMin.clamp(10, 180) : 20;
      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final key = dateKey(dt);
      final b = acc.buckets[key];
      if (b != null) {
        b.admineomActions += 1;
        b.explicitMinutes += creditedMin;
        b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
      }
      if (ts >= thisWeekStartMs) {
        acc.crmActivitiesThisWeek++;
      }

      final type = (act['type'] ?? 'actividad').toString().trim();
      final title = (act['title'] ?? '').toString().trim();
      final details = (act['details'] ?? '').toString().trim();
      acc.highlights.add(
        WorkHighlightEvent(
          id: 'crm_${act['_docId'] ?? act['id'] ?? ts}_$email',
          memberEmail: email,
          memberName: acc.member.displayName,
          origin: WorkActivityOrigin.admineom,
          source: WorkHighlightSource.crm,
          title: title.isNotEmpty ? title : 'Actividad CRM ($type)',
          detail: details.isNotEmpty ? details : 'Seguimiento registrado en ERP/CRM',
          timestampMs: ts,
          estimatedMinutes: creditedMin,
        ),
      );
    }

    // 3) Teams / Inbox internal channel messages
    for (final msg in teamMessages) {
      final ts = _parseEpochMs(msg['createdTime'] ?? msg['createdAt']);
      if (ts < windowStartMs) continue;
      final email = resolveMemberEmail(<dynamic>[
        msg['ownerEmail'],
        msg['ownerId'],
        msg['ownerName'],
      ]);
      if (email == null) continue;
      final acc = accumulators[email]!;
      if (ts > acc.lastActiveAtMs) acc.lastActiveAtMs = ts;

      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final key = dateKey(dt);
      final b = acc.buckets[key];
      if (b != null) {
        b.admineomActions += 1;
        b.explicitMinutes += 10;
        b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
      }
      if (ts >= thisWeekStartMs) {
        acc.teamMessagesThisWeek++;
      }

      final roomLabel = (msg['_roomLabel'] ?? '#equipo').toString().trim();
      final text = (msg['text'] ?? '').toString().trim();
      final snippet = text.length > 90 ? '${text.substring(0, 90)}…' : text;
      acc.highlights.add(
        WorkHighlightEvent(
          id: 'team_${msg['_docId'] ?? msg['id'] ?? ts}_$email',
          memberEmail: email,
          memberName: acc.member.displayName,
          origin: WorkActivityOrigin.admineom,
          source: WorkHighlightSource.teams,
          title: 'Participó en $roomLabel',
          detail: snippet.isNotEmpty ? snippet : 'Mensaje interno en Teams',
          timestampMs: ts,
          estimatedMinutes: 10,
        ),
      );
    }

    // 4) Domain Mail threads handled / sent / commented
    for (final thread in mailThreads) {
      final ts = _parseEpochMs(thread['lastMessageAt'] ?? thread['updatedAt']);
      if (ts < windowStartMs) continue;
      final folder = (thread['folder'] ?? '').toString().trim().toLowerCase();
      final email = resolveMemberEmail(<dynamic>[
        if (folder == 'sent') thread['mailbox'],
        thread['assignedTo'],
        thread['lastCommentBy'],
        thread['from'],
      ]);
      if (email == null) continue;
      final acc = accumulators[email]!;
      if (ts > acc.lastActiveAtMs) acc.lastActiveAtMs = ts;

      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final key = dateKey(dt);
      final b = acc.buckets[key];
      if (b != null) {
        b.admineomActions += 1;
        b.explicitMinutes += 15;
        b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
      }
      if (ts >= thisWeekStartMs) {
        acc.emailsHandledThisWeek++;
      }

      final subject = (thread['subject'] ?? '(Sin asunto)').toString().trim();
      final mailbox = (thread['mailbox'] ?? '').toString().trim();
      acc.highlights.add(
        WorkHighlightEvent(
          id: 'mail_${thread['_docId'] ?? thread['id'] ?? ts}_$email',
          memberEmail: email,
          memberName: acc.member.displayName,
          origin: WorkActivityOrigin.admineom,
          source: WorkHighlightSource.mail,
          title: folder == 'sent'
              ? 'Envió correo: $subject'
              : 'Atendió correo: $subject',
          detail: mailbox.isNotEmpty ? 'Buzón $mailbox' : 'Correo del dominio',
          timestampMs: ts,
          estimatedMinutes: 15,
        ),
      );
    }

    // 5) Domain platform internal activity (`globalActivityFeed`)
    for (final feed in platformFeed) {
      final ts = _parseEpochMs(feed['createdTime'] ?? feed['createdAt']);
      if (ts < windowStartMs) continue;
      final email = resolveMemberEmail(<dynamic>[
        feed['ownerEmail'],
        feed['ownerId'],
        feed['profileId'],
        feed['profileName'],
      ]);
      if (email == null) continue;
      final acc = accumulators[email]!;
      if (ts > acc.lastActiveAtMs) acc.lastActiveAtMs = ts;

      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final key = dateKey(dt);
      final b = acc.buckets[key];
      if (b != null) {
        b.platformActions += 1;
        b.explicitMinutes += 20;
        b.activeHourSlots.add('${key}_${dt.toLocal().hour}');
      }
      if (ts >= thisWeekStartMs) {
        acc.platformEventsThisWeek++;
      }

      final feedType = (feed['activityFeedType'] ?? 'actividad').toString().trim();
      final msg = (feed['message'] ?? '').toString().trim();
      acc.highlights.add(
        WorkHighlightEvent(
          id: 'plat_${feed['_docId'] ?? feed['id'] ?? ts}_$email',
          memberEmail: email,
          memberName: acc.member.displayName,
          origin: WorkActivityOrigin.platform,
          source: WorkHighlightSource.platform,
          title: _labelForPlatformFeedType(feedType),
          detail: msg.isNotEmpty
              ? msg
              : 'Actividad en plataforma $cleanDomain',
          timestampMs: ts,
          estimatedMinutes: 20,
        ),
      );
    }

    // Finalize every member's report and build unified highlights feed.
    final reports = <MemberWorkTrendReport>[];
    final allHighlights = <WorkHighlightEvent>[];

    for (final acc in accumulators.values) {
      final dailyList = <DailyWorkBucket>[];
      var activeThisWeek = 0;
      var activePrevWeek = 0;
      var activeWindow = 0;
      var admineomThisWeek = 0;
      var platformThisWeek = 0;
      var prevWeekActions = 0;
      var hoursThisWeek = 0.0;
      var hoursPrevWeek = 0.0;

      for (final key in orderedDateKeys) {
        final mb = acc.buckets[key]!;
        final dayHours = mb.computeEstimatedHours();
        final bucket = DailyWorkBucket(
          dateKey: key,
          admineomActions: mb.admineomActions,
          platformActions: mb.platformActions,
          estimatedMinutes: (dayHours * 60).round(),
          hadLoginCheckIn: mb.hadLoginCheckIn,
        );
        dailyList.add(bucket);

        if (bucket.wasActive) activeWindow++;
        if (thisWeekKeys.contains(key)) {
          if (bucket.wasActive) activeThisWeek++;
          admineomThisWeek += bucket.admineomActions;
          platformThisWeek += bucket.platformActions;
          hoursThisWeek += dayHours;
        } else if (prevWeekKeys.contains(key)) {
          if (bucket.wasActive) activePrevWeek++;
          prevWeekActions += bucket.totalActions;
          hoursPrevWeek += dayHours;
        }
      }

      final totalActionsThisWeek = admineomThisWeek + platformThisWeek;

      // Compliance scoring against WorkAgreementSpec
      late final int compliancePercent;
      late final WorkComplianceStatus complianceStatus;
      if (acc.agreement.isPaused) {
        compliancePercent = 100;
        complianceStatus = WorkComplianceStatus.paused;
      } else {
        final daysRatio = (activeThisWeek / acc.agreement.expectedDaysPerWeek)
            .clamp(0.0, 1.35);
        final actionsRatio =
            (totalActionsThisWeek / acc.agreement.expectedWeeklyActions)
                .clamp(0.0, 1.50);
        final hoursRatio = (hoursThisWeek / acc.agreement.expectedHoursPerWeek)
            .clamp(0.0, 1.50);

        compliancePercent =
            ((daysRatio * 0.50 + actionsRatio * 0.30 + hoursRatio * 0.20) * 100)
                .round();
        if (compliancePercent >= 120) {
          complianceStatus = WorkComplianceStatus.exceeding;
        } else if (compliancePercent >= 80) {
          complianceStatus = WorkComplianceStatus.onTrack;
        } else if (compliancePercent >= 50) {
          complianceStatus = WorkComplianceStatus.watch;
        } else {
          complianceStatus = WorkComplianceStatus.belowAgreement;
        }
      }

      // Week-over-week trend direction
      final currScore = activeThisWeek * 4 + totalActionsThisWeek;
      final prevScore = activePrevWeek * 4 + prevWeekActions;
      late final int deltaPct;
      late final WorkTrendDirection trend;
      if (prevScore == 0) {
        deltaPct = currScore > 0 ? 100 : 0;
        trend = currScore > 0
            ? WorkTrendDirection.up
            : WorkTrendDirection.steady;
      } else {
        deltaPct = (((currScore - prevScore) / prevScore) * 100).round();
        if (deltaPct >= 12) {
          trend = WorkTrendDirection.up;
        } else if (deltaPct <= -12) {
          trend = WorkTrendDirection.down;
        } else {
          trend = WorkTrendDirection.steady;
        }
      }

      acc.highlights.sort((a, b) => b.timestampMs.compareTo(a.timestampMs));
      final memberHighlights = acc.highlights.take(15).toList();
      allHighlights.addAll(memberHighlights);

      // Suppress unused-variable warning while keeping explicit weekly cutoffs clear.
      assert(prevWeekStartMs <= thisWeekStartMs);

      reports.add(
        MemberWorkTrendReport(
          member: acc.member,
          agreement: acc.agreement,
          agentDocId: acc.agentDocId,
          windowDays: safeWindow,
          dailyBuckets: dailyList,
          activeDaysThisWeek: activeThisWeek,
          activeDaysPreviousWeek: activePrevWeek,
          activeDaysWindow: activeWindow,
          estimatedHoursThisWeek: double.parse(hoursThisWeek.toStringAsFixed(1)),
          estimatedHoursPreviousWeek:
              double.parse(hoursPrevWeek.toStringAsFixed(1)),
          admineomActionsThisWeek: admineomThisWeek,
          platformActionsThisWeek: platformThisWeek,
          kanbanCompletedThisWeek: acc.kanbanCompletedThisWeek,
          kanbanOpenCount: acc.kanbanOpenCount,
          crmActivitiesThisWeek: acc.crmActivitiesThisWeek,
          teamMessagesThisWeek: acc.teamMessagesThisWeek,
          emailsHandledThisWeek: acc.emailsHandledThisWeek,
          platformEventsThisWeek: acc.platformEventsThisWeek,
          compliancePercent: compliancePercent,
          complianceStatus: complianceStatus,
          trendDirection: trend,
          weekOverWeekDeltaPercent: deltaPct,
          lastActiveAtMs: acc.lastActiveAtMs,
          recentHighlights: memberHighlights,
        ),
      );
    }

    // Order members: active staff with highest activity first, then attention/below
    reports.sort((a, b) {
      if (a.member.hasStaffRole != b.member.hasStaffRole) {
        return a.member.hasStaffRole ? -1 : 1;
      }
      if (a.compliancePercent != b.compliancePercent) {
        return b.compliancePercent.compareTo(a.compliancePercent);
      }
      return a.member.displayName
          .toLowerCase()
          .compareTo(b.member.displayName.toLowerCase());
    });

    allHighlights.sort((a, b) => b.timestampMs.compareTo(a.timestampMs));

    return TeamWorkHighlightsSnapshot(
      domain: cleanDomain,
      generatedAtMs: ref.millisecondsSinceEpoch,
      windowDays: safeWindow,
      memberReports: reports,
      highlightsFeed: allHighlights.take(60).toList(),
    );
  }

  /// Loads live 14-day team activity & agreement compliance for [domain]
  /// across Admineom and the domain platform, cached for 5 minutes.
  static Future<TeamWorkHighlightsSnapshot> loadForDomain(
    String domain, {
    List<DomainTeamMember>? members,
    bool forceRefresh = false,
    int windowDays = 14,
    FirebaseFirestore? firestore,
  }) async {
    final cleanDomain = DomainTeamDirectory.resolveEffectiveDomain(
      explicitDomain: domain,
    );
    if (cleanDomain.isEmpty) {
      return TeamWorkHighlightsSnapshot(
        domain: '',
        generatedAtMs: DateTime.now().millisecondsSinceEpoch,
        windowDays: windowDays,
      );
    }

    final cached = _cache[cleanDomain];
    if (!forceRefresh &&
        firestore == null &&
        cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _cacheTtl) {
      return cached.snapshot;
    }

    final db = firestore ?? FirebaseFirestore.instance;
    final now = DateTime.now();
    final cutoffMs = DateTime(now.year, now.month, now.day)
        .subtract(Duration(days: windowDays.clamp(7, 30)))
        .millisecondsSinceEpoch;

    final resolvedMembers = members ??
        await DomainTeamDirectory.loadForDomain(
          cleanDomain,
          forceRefresh: forceRefresh,
          firestore: firestore,
        );

    final results = await Future.wait<List<Map<String, dynamic>>>(<Future<List<Map<String, dynamic>>>>[
      _safeGetDocs(() => db.collection('erpAgents').limit(200).get()),
      _safeGetDocs(() => db.collection('kanbanTasks').limit(300).get()),
      _safeGetDocs(
        () => db
            .collection('erpActivities')
            .where('timestamp', isGreaterThanOrEqualTo: cutoffMs)
            .limit(300)
            .get(),
      ),
      _safeLoadTeamRoomMessages(db, cutoffMs: cutoffMs),
      _safeGetDocs(
        () => db
            .collection('mailThreads')
            .where('lastMessageAt', isGreaterThanOrEqualTo: cutoffMs)
            .limit(150)
            .get(),
      ),
      _safeGetDocs(
        () => db
            .collection('globalActivityFeed')
            .orderBy('createdTime', descending: true)
            .limit(250)
            .get(),
      ),
    ]);

    final snapshot = computeSnapshot(
      domain: cleanDomain,
      members: resolvedMembers,
      agentDocs: results[0],
      kanbanTasks: results[1],
      erpActivities: results[2],
      teamMessages: results[3],
      mailThreads: results[4],
      platformFeed: results[5],
      now: now,
      windowDays: windowDays,
    );

    if (firestore == null) {
      _cache[cleanDomain] = _CachedWorkSnapshot(
        snapshot: snapshot,
        fetchedAt: DateTime.now(),
      );
    }
    return snapshot;
  }

  /// Persists a collaborator's labor agreement (`contractType`, `workMode`,
  /// `hrStatus`, weekly days/hours/actions targets) onto their `erpAgents`
  /// document (creating one keyed by `staff_<uid>` if none exists yet).
  static Future<String> saveWorkAgreement({
    required DomainTeamMember member,
    required WorkAgreementSpec agreement,
    String existingAgentDocId = '',
    FirebaseFirestore? firestore,
  }) async {
    final db = firestore ?? FirebaseFirestore.instance;
    final col = db.collection('erpAgents');
    final cleanEmail = member.email.trim().toLowerCase();
    var targetDocId = existingAgentDocId.trim();

    if (targetDocId.isEmpty && cleanEmail.isNotEmpty) {
      try {
        final byEmail = await col
            .where('email', isEqualTo: cleanEmail)
            .limit(1)
            .get();
        if (byEmail.docs.isNotEmpty) {
          targetDocId = byEmail.docs.first.id;
        }
      } catch (_) {}
    }

    if (targetDocId.isEmpty) {
      final safeUid = member.userId
          .trim()
          .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      targetDocId = safeUid.isNotEmpty
          ? 'staff_$safeUid'
          : 'staff_${DateTime.now().millisecondsSinceEpoch}';
    }

    final payload = <String, dynamic>{
      'name': member.displayName,
      'internalName': member.displayName,
      'initials': member.initials,
      'email': cleanEmail,
      'userId': member.userId,
      'photoUrl': member.photoUrl,
      'isActive': !member.isBanned,
      'contractType': agreement.contractType,
      'workMode': agreement.workMode,
      'hrStatus': agreement.hrStatus,
      'expectedDaysPerWeek': agreement.expectedDaysPerWeek,
      'expectedHoursPerWeek': agreement.expectedHoursPerWeek,
      'expectedWeeklyActions': agreement.expectedWeeklyActions,
      if (agreement.positionTitle.isNotEmpty)
        'positionTitle': agreement.positionTitle,
      if (agreement.teamArea.isNotEmpty) 'teamArea': agreement.teamArea,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };

    await col.doc(targetDocId).set(payload, SetOptions(merge: true));
    clearCache();
    return targetDocId;
  }

  /// Lightweight once-per-day Admineom attendance heartbeat: appends today's
  /// `YYYY-MM-DD` to the staff member's `erpAgents.loginDates` and updates
  /// `lastActiveAt` so daily work trends stay accurate with <= 1 write/day.
  static Future<void> recordDailyPresenceHeartbeat({
    required String email,
    String userId = '',
    String displayName = '',
    FirebaseFirestore? firestore,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty) return;
    final today = dateKey(DateTime.now());
    final dedupeKey = '$cleanEmail|$today';
    if (_dailyHeartbeatSentKeys.contains(dedupeKey)) return;

    try {
      final db = firestore ?? FirebaseFirestore.instance;
      final col = db.collection('erpAgents');
      final existing = await col
          .where('email', isEqualTo: cleanEmail)
          .limit(1)
          .get();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (existing.docs.isNotEmpty) {
        await col.doc(existing.docs.first.id).update(<String, dynamic>{
          'loginDates': FieldValue.arrayUnion(<String>[today]),
          'lastActiveAt': nowMs,
        });
      } else {
        final safeUid = userId
            .trim()
            .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
        final docId = safeUid.isNotEmpty
            ? 'staff_$safeUid'
            : 'staff_${cleanEmail.split('@').first.replaceAll(RegExp(r'[^a-z0-9_-]'), '_')}';
        final resolvedName = displayName.trim().isNotEmpty
            ? displayName.trim()
            : cleanEmail.split('@').first;
        await col.doc(docId).set(<String, dynamic>{
          'name': resolvedName,
          'internalName': resolvedName,
          'email': cleanEmail,
          'userId': userId.trim(),
          'isActive': true,
          'contractType': 'tiempo_completo',
          'workMode': 'remoto',
          'hrStatus': 'activo',
          'loginDates': FieldValue.arrayUnion(<String>[today]),
          'lastActiveAt': nowMs,
          'createdAt': nowMs,
        }, SetOptions(merge: true));
      }
      _dailyHeartbeatSentKeys.add(dedupeKey);
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_core',
        operation: 'TeamWorkTrendService.recordDailyPresenceHeartbeat',
      );
    }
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

  static Future<List<Map<String, dynamic>>> _safeLoadTeamRoomMessages(
    FirebaseFirestore db, {
    required int cutoffMs,
  }) async {
    final rooms = <String, String>{'team_room': '#general'};
    try {
      final roomSnap = await db
          .collection('inbox')
          .where('isTeamRoom', isEqualTo: true)
          .limit(10)
          .get();
      for (final d in roomSnap.docs) {
        final name = (d.data()['name'] ?? d.id).toString().trim();
        rooms[d.id] = name.startsWith('#') ? name : '#$name';
      }
    } catch (_) {}

    final all = <Map<String, dynamic>>[];
    final futures = rooms.entries.map((entry) async {
      try {
        final snap = await db
            .collection('inbox')
            .doc(entry.key)
            .collection('messages')
            .orderBy('createdTime', descending: true)
            .limit(40)
            .get();
        return snap.docs
            .map((d) => <String, dynamic>{
                  ...d.data(),
                  '_docId': d.id,
                  '_roomLabel': entry.value,
                })
            .where((m) => _parseEpochMs(m['createdTime']) >= cutoffMs)
            .toList();
      } catch (_) {
        return const <Map<String, dynamic>>[];
      }
    });

    final batches = await Future.wait<List<Map<String, dynamic>>>(futures);
    for (final b in batches) {
      all.addAll(b);
    }
    return all;
  }

  static int _parseEpochMs(dynamic raw) {
    if (raw == null) return 0;
    if (raw is Timestamp) return raw.millisecondsSinceEpoch;
    if (raw is DateTime) return raw.millisecondsSinceEpoch;
    if (raw is num && raw.isFinite) return raw.toInt();
    if (raw is String) {
      final parsedInt = int.tryParse(raw.trim());
      if (parsedInt != null) return parsedInt;
      final parsedDate = DateTime.tryParse(raw.trim());
      if (parsedDate != null) return parsedDate.millisecondsSinceEpoch;
    }
    return 0;
  }

  static int _parseInt(dynamic raw) {
    if (raw is num && raw.isFinite) return raw.toInt();
    return int.tryParse((raw ?? '').toString().trim()) ?? 0;
  }

  static String _labelForPlatformFeedType(String rawType) {
    switch (rawType.trim()) {
      case 'newBlogPost':
        return 'Publicó artículo en blog de la plataforma';
      case 'releaseApprovalRequest':
      case 'releaseApproved':
        return 'Gestionó lanzamiento / aprobación editorial';
      case 'newRelease':
        return 'Publicó nuevo lanzamiento en plataforma';
      case 'event':
        return 'Gestionó evento en la plataforma';
      case 'comment':
        return 'Respondió comentario en comunidad';
      case 'post':
        return 'Publicó actualización en la plataforma';
      default:
        return 'Actividad interna en plataforma ($rawType)';
    }
  }
}

class _CachedWorkSnapshot {
  const _CachedWorkSnapshot({
    required this.snapshot,
    required this.fetchedAt,
  });

  final TeamWorkHighlightsSnapshot snapshot;
  final DateTime fetchedAt;
}

class _MutableDayBucket {
  int admineomActions = 0;
  int platformActions = 0;
  int explicitMinutes = 0;
  bool hadLoginCheckIn = false;
  final Set<String> activeHourSlots = <String>{};

  /// Conservative, honest daily hours estimate combining distinct active clock
  /// hours (`activeHourSlots * 0.85h`) and explicit task/meeting minutes,
  /// capped at 10h/day to prevent artificial inflation.
  double computeEstimatedHours() {
    if (admineomActions == 0 &&
        platformActions == 0 &&
        !hadLoginCheckIn &&
        explicitMinutes == 0) {
      return 0;
    }
    final fromSlots = activeHourSlots.length * 0.85;
    final fromExplicit = explicitMinutes / 60.0;
    final raw = fromSlots > fromExplicit ? fromSlots : fromExplicit;
    final floor = raw < 0.5 ? 0.5 : raw;
    return floor > 10.0 ? 10.0 : floor;
  }
}

class _MemberAccumulator {
  _MemberAccumulator({
    required this.member,
    required this.agreement,
    required this.agentDocId,
    required List<String> orderedDateKeys,
  }) : buckets = <String, _MutableDayBucket>{
          for (final key in orderedDateKeys) key: _MutableDayBucket(),
        };

  final DomainTeamMember member;
  final WorkAgreementSpec agreement;
  final String agentDocId;
  final Map<String, _MutableDayBucket> buckets;
  final List<WorkHighlightEvent> highlights = <WorkHighlightEvent>[];

  int lastActiveAtMs = 0;
  int kanbanCompletedThisWeek = 0;
  int kanbanOpenCount = 0;
  int crmActivitiesThisWeek = 0;
  int teamMessagesThisWeek = 0;
  int emailsHandledThisWeek = 0;
  int platformEventsThisWeek = 0;
}
