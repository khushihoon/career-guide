// ══════════════════════════════════════════════════════════════════════
// lib/services/quest_service.dart
//
// Quest list and reward claiming — SERVER-AUTHORITATIVE client.
//
// WHAT CHANGED
//   Under the Phase 3 Firestore rules the client can no longer write
//   quests/{uid} or users/{uid}.totalXp. The quest set, its progress and the
//   reward payout now live on the trusted reward gateway:
//     /quests/sync   builds the current day / week / month quests and derives
//                    their progress from SERVER data only (verified goal
//                    counters, the daily check-in, the server streak);
//     /quests/claim  re-derives completion, enforces "claim once" and pays
//                    the XP in one transaction.
//   This class keeps every public name and signature, so screens and
//   controllers need no change.
//
// PUBLIC API (unchanged)
//   enum QuestClaimResult { awarded, alreadyClaimed, notCompleted, notFound,
//                           expired, invalidReward, error }
//   fetchQuests(uid)                 -> Future<List<Quest>>
//   onGoalCompleted(uid, total)      -> Future<void>   (now: best-effort sync)
//   onCheckIn(uid)                   -> Future<void>   (now: best-effort sync)
//   onStreakUpdated(uid, streak)     -> Future<void>   (now: best-effort sync)
//   claimQuestReward(uid, quest)     -> Future<QuestClaimResult>
//
// BEHAVIOUR NOTES
//   * The three on*() methods can no longer push progress (a client could
//     lie). Progress is derived by the server from verified events; these
//     methods only ask the server to refresh. Errors are swallowed because
//     they were never allowed to break the caller's flow.
//   * fetchQuests() reads from the server first. If the server is
//     unreachable it falls back to the stored, owner-readable
//     quests/{uid} document (period-filtered), and finally to zero-progress
//     display defaults — never fabricated progress or a fake claim state.
//   * claimQuestReward() throws on transport / server errors (as before) so
//     the UI can show a failure; a reward is never reported as awarded
//     unless the server said so.
// ══════════════════════════════════════════════════════════════════════

import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/quest_models.dart';
import 'reward_gateway_client.dart';

/// Authoritative outcome of a reward-claim attempt.
enum QuestClaimResult {
  /// XP was actually paid out by this call.
  awarded,

  /// The quest id was already claimed — no XP was awarded by this call.
  alreadyClaimed,

  /// The quest exists but is not completed.
  notCompleted,

  /// The quest id is unknown.
  notFound,

  /// The quest's period has ended.
  expired,

  /// The stored reward was not positive; the id is marked claimed.
  invalidReward,

  /// Reserved for callers that wrap the future in a try/catch.
  error,
}

class QuestService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  // ══════════════════════════════════════════════════════════════════
  // Fetch all active quests
  // ══════════════════════════════════════════════════════════════════

  Future<List<Quest>> fetchQuests(String uid) async {
    // 1) Server: builds the period quests and derives progress.
    try {
      final r = await RewardGatewayClient.syncQuests();
      final quests = _parseQuestList(r['quests']);
      if (quests.isNotEmpty) return quests;
    } catch (_) {
      // Fall through to the read-only fallbacks below.
    }

    // 2) Stored document (server-written, owner-readable).
    try {
      final doc = await _db.collection('quests').doc(uid).get();
      final data = doc.data() ?? <String, dynamic>{};
      final claimed = _readClaimedIds(data);
      final now = DateTime.now();
      final stored = <Quest>[
        ..._parseQuestList(data['daily']),
        ..._parseQuestList(data['weekly']),
        ..._parseQuestList(data['monthly']),
      ].where((q) => now.isBefore(q.expiresAt)).toList();
      if (stored.isNotEmpty) {
        return stored
            .map((q) => q.copyWith(rewardClaimed: claimed.contains(q.id)))
            .toList(growable: false);
      }
    } catch (_) {
      // Fall through to display defaults.
    }

    // 3) Display-only defaults (zero progress, nothing claimed). They are
    //    never persisted and cannot be claimed (the server would answer
    //    notFound / notCompleted).
    return <Quest>[
      ..._generateDefault(QuestType.daily),
      ..._generateDefault(QuestType.weekly),
      ..._generateDefault(QuestType.monthly),
    ];
  }

  List<Quest> _parseQuestList(dynamic raw) {
    if (raw is! List) return const <Quest>[];
    final result = <Quest>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      try {
        result.add(Quest.fromMap(Map<String, dynamic>.from(entry)));
      } catch (_) {
        // Skip just this entry; keep the rest.
      }
    }
    return result;
  }

  Set<String> _readClaimedIds(Map<String, dynamic> data) {
    final raw = data['claimedQuestIds'];
    final result = <String>{};
    if (raw is List) {
      for (final e in raw) {
        if (e is String) result.add(e);
      }
    }
    return result;
  }

  // ══════════════════════════════════════════════════════════════════
  // Progress hooks (kept for source compatibility)
  // ══════════════════════════════════════════════════════════════════
  //
  // Quest progress is derived on the server from verified goal events, the
  // daily check-in and the server streak. A client-reported count or streak
  // is intentionally ignored; these hooks only ask the server to refresh.

  Future<void> onGoalCompleted(String uid, int totalCompletedToday) =>
      _refreshBestEffort();

  Future<void> onCheckIn(String uid) => _refreshBestEffort();

  Future<void> onStreakUpdated(String uid, int streak) => _refreshBestEffort();

  Future<void> _refreshBestEffort() async {
    try {
      await RewardGatewayClient.syncQuests();
    } catch (_) {
      // Never break the caller's flow because a refresh failed.
    }
  }

  // ══════════════════════════════════════════════════════════════════
  // Authoritative reward claim
  // ══════════════════════════════════════════════════════════════════

  /// Only `quest.id` is sent. The server re-derives completion, expiry and
  /// the reward amount, enforces claim-once, and pays in one transaction.
  /// Throws on transport / server failure (never a false "awarded").
  Future<QuestClaimResult> claimQuestReward(String uid, Quest quest) async {
    final questId = quest.id;
    if (questId.isEmpty) return QuestClaimResult.notFound;

    final r = await RewardGatewayClient.claimQuest(questId);
    final status = r['status'];
    if (status is! String) return QuestClaimResult.notFound;

    return QuestClaimResult.values.firstWhere(
      (v) => v.name == status && v != QuestClaimResult.error,
      orElse: () => QuestClaimResult.notFound,
    );
  }

  // ══════════════════════════════════════════════════════════════════
  // Display-only defaults (offline fallback)
  // ══════════════════════════════════════════════════════════════════

  List<Quest> _generateDefault(QuestType type) {
    final now = DateTime.now();

    switch (type) {
      case QuestType.daily:
        final expires = DateTime(now.year, now.month, now.day, 23, 59, 59);
        return [
          Quest(
            id: 'daily_goals_3_${_dateKey(now)}',
            title: 'Triple Threat',
            description: 'Complete 3 daily goals today',
            type: QuestType.daily,
            status: QuestStatus.active,
            xpReward: 60,
            progressCurrent: 0,
            progressTarget: 3,
            expiresAt: expires,
            isAiGenerated: true,
          ),
          Quest(
            id: 'daily_checkin_${_dateKey(now)}',
            title: 'Show Up',
            description: 'Open the app and check in today',
            type: QuestType.daily,
            status: QuestStatus.active,
            xpReward: 20,
            progressCurrent: 0,
            progressTarget: 1,
            expiresAt: expires,
          ),
          Quest(
            id: 'daily_streak_${_dateKey(now)}',
            title: 'Keep the Fire',
            description: 'Maintain your learning streak',
            type: QuestType.daily,
            status: QuestStatus.active,
            xpReward: 30,
            progressCurrent: 0,
            progressTarget: 1,
            expiresAt: expires,
          ),
        ];

      case QuestType.weekly:
        final monday = now.subtract(Duration(days: now.weekday - 1));
        final expires =
            DateTime(monday.year, monday.month, monday.day + 6, 23, 59, 59);
        return [
          Quest(
            id: 'weekly_goals_15_${_weekKey(now)}',
            title: 'Weekly Warrior',
            description: 'Complete 15 goals this week',
            type: QuestType.weekly,
            status: QuestStatus.active,
            xpReward: 300,
            progressCurrent: 0,
            progressTarget: 15,
            expiresAt: expires,
            isAiGenerated: true,
          ),
          Quest(
            id: 'weekly_streak_5_${_weekKey(now)}',
            title: 'Consistency King',
            description: 'Maintain streak for 5 days this week',
            type: QuestType.weekly,
            status: QuestStatus.active,
            xpReward: 200,
            progressCurrent: 0,
            progressTarget: 5,
            expiresAt: expires,
          ),
        ];

      case QuestType.monthly:
        final expires = DateTime(now.year, now.month + 1, 1)
            .subtract(const Duration(seconds: 1));
        return [
          Quest(
            id: 'monthly_goals_50_${_monthKey(now)}',
            title: 'Monthly Milestone',
            description: 'Complete 50 goals this month',
            type: QuestType.monthly,
            status: QuestStatus.active,
            xpReward: 1000,
            progressCurrent: 0,
            progressTarget: 50,
            expiresAt: expires,
            isAiGenerated: true,
          ),
          Quest(
            id: 'monthly_streak_20_${_monthKey(now)}',
            title: 'Iron Will',
            description: 'Maintain a 20-day streak this month',
            type: QuestType.monthly,
            status: QuestStatus.active,
            xpReward: 750,
            progressCurrent: 0,
            progressTarget: 20,
            expiresAt: expires,
          ),
        ];

      case QuestType.bonus:
        return <Quest>[];
    }
  }

  String _dateKey(DateTime d) => '${d.year}${d.month}${d.day}';
  String _weekKey(DateTime d) => '${d.year}W${_isoWeek(d)}';
  String _monthKey(DateTime d) => '${d.year}M${d.month}';

  /// ISO-8601 week number (1–53).
  int _isoWeek(DateTime date) {
    final d = DateTime(date.year, date.month, date.day);
    final thursday = d.add(Duration(days: 4 - d.weekday));
    final jan4 = DateTime(thursday.year, 1, 4);
    final week1Mon = jan4.subtract(Duration(days: jan4.weekday - 1));
    return (thursday.difference(week1Mon).inDays ~/ 7) + 1;
  }
}