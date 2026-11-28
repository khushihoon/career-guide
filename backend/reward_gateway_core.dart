// ══════════════════════════════════════════════════════════════════════
// backend/reward_gateway_core.dart
//
// TRUSTED REWARD GATEWAY — daily box, check-in, surprise roll, streak
// milestones and the server-owned streak.
//
// It sits NEXT TO the Phase 3 XP gateway and reuses its XpStore/XpTx
// abstraction (privileged Firestore access). It does not modify or depend
// on any Phase 3 logic.
//
// RULES (same as the XP gateway)
//   * The uid argument must come only from the verified Firebase token.
//   * The client sends NO amounts, NO streak, NO dates. Everything that
//     decides a reward is read from Firestore inside the transaction.
//   * All reads happen before the first write of a transaction.
//
// DAY BOUNDARY
//   Reward days use a fixed product time zone (default IST, UTC+05:30) so a
//   client can never move its own day boundary. Day keys keep the legacy
//   "y_m_d" (no zero padding) format used by older rewards/{uid} documents.
//
// STREAK
//   rewards/{uid}.streakDays / lastActiveDay / longestStreak are written only
//   here. A day counts as active when the caller proves a REAL goal
//   completion: the goal event written by the XP gateway
//   (users/{uid}/copilot_goal_events/{career}__goal_{goal}) must exist and
//   its date must be within +-1 day of today. A missed single day is covered
//   automatically by a streak shield when one is available.
//
// SURPRISE ROLL
//   The 15% gate and the variant are rolled on the server with a secure RNG.
//   One roll per real goal completion (marker document) and at most one
//   reward per day (rewards/{uid}.surpriseRollDate).
//
// QUESTS & ACHIEVEMENTS (same class, same store)
//   syncQuests / claimQuest / checkAchievements. Progress and unlocks are
//   derived from server data only; the client sends at most a quest id.
//
// SERVER-ONLY SUPPORT DOCUMENTS (not readable by clients)
//   rewards/{uid}/markers/{id}   idempotency markers
//   rewards/{uid}/counters/{id}  per-day / week / month verified goal counts
//                                (used later by quests and achievements)
// ══════════════════════════════════════════════════════════════════════

import 'dart:math' as math;

import '../lib/models/quest_models.dart' show LevelSystem;
import '../lib/services/safe_doc_id.dart';
import 'xp_gateway_core.dart' show GatewayRejection, Json, XpStore, XpTx;

// ── small helpers ─────────────────────────────────────────────────────

String? _clean(dynamic value, int max) {
  if (value is! String) return null;
  final result = value.trim();
  if (result.isEmpty ||
      result.length > max ||
      RegExp(r'[\x00-\x1F\x7F]').hasMatch(result)) {
    return null;
  }
  return result;
}

int _readInt(dynamic value) {
  if (value is int) return value < 0 ? 0 : value;
  if (value is num && value.isFinite && value == value.truncate()) {
    final result = value.toInt();
    return result < 0 ? 0 : result;
  }
  return 0;
}

List<String> _stringList(dynamic raw) =>
    raw is List ? raw.whereType<String>().toList() : <String>[];

DateTime? _validDate(int y, int m, int d) {
  if (y < 2000 || y > 2100 || m < 1 || m > 12 || d < 1 || d > 31) return null;
  final dt = DateTime.utc(y, m, d);
  return (dt.month == m && dt.day == d) ? dt : null;
}

/// Parses the legacy "y_m_d" key (no zero padding).
DateTime? _parseDayKey(dynamic v) {
  if (v is! String) return null;
  final p = v.split('_');
  if (p.length != 3) return null;
  final y = int.tryParse(p[0]);
  final m = int.tryParse(p[1]);
  final d = int.tryParse(p[2]);
  if (y == null || m == null || d == null) return null;
  return _validDate(y, m, d);
}

/// Parses the goal date "yyyy-MM-dd".
DateTime? _parseIsoDate(dynamic v) {
  if (v is! String) return null;
  final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(v);
  if (match == null) return null;
  return _validDate(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

String _dayKey(DateTime d) => '${d.year}_${d.month}_${d.day}';

String _weekKey(DateTime d) {
  final monday = d.subtract(Duration(days: d.weekday - 1));
  return 'week_${_dayKey(monday)}';
}

String _monthKey(DateTime d) => 'month_${d.year}_${d.month}';

/// UTC Monday week id — must match the Phase 3 XP gateway and
/// LeaderboardService._currentWeekIdUtc.
String _weeklyPath(String uid, DateTime nowUtc) {
  final monday = DateTime.utc(nowUtc.year, nowUtc.month, nowUtc.day)
      .subtract(Duration(days: nowUtc.weekday - 1));
  return 'leaderboard/weekly_${monday.year}_${monday.month}_${monday.day}'
      '/entries/$uid';
}

String _displayName(Json? userDoc) {
  final raw = userDoc?['name'];
  if (raw is! String) return 'Learner';
  var value = raw
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (value.length > 60) value = value.substring(0, 60).trim();
  return value.isEmpty ? 'Learner' : value;
}

void _checkUid(String uid) {
  if (uid.trim().isEmpty ||
      uid != uid.trim() ||
      uid.length > 128 ||
      uid.contains('/') ||
      RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(uid)) {
    throw const GatewayRejection(
      401,
      'bad_identity',
      'A verified identity is required.',
    );
  }
}

// ── request / result types ────────────────────────────────────────────

/// Identifies a goal the caller says it completed. The server never trusts
/// it: it must match a goal event that the XP gateway wrote.
class GoalProofRequest {
  const GoalProofRequest({required this.careerId, required this.goalId});
  final String careerId;
  final String goalId;

  factory GoalProofRequest.fromJson(Json json) {
    final careerId = _clean(json['careerId'], 120);
    final goalId = _clean(json['goalId'], 200);
    if (careerId == null || goalId == null) {
      throw const GatewayRejection(
          400, 'bad_request', 'careerId and goalId are required.');
    }
    if (careerId.contains('/') || goalId.contains('/')) {
      throw const GatewayRejection(
          400, 'bad_id', 'careerId and goalId must be valid identifiers.');
    }
    return GoalProofRequest(careerId: careerId, goalId: goalId);
  }
}

class RewardGatewayResult {
  const RewardGatewayResult({
    required this.awarded,
    required this.rewardId,
    this.xp = 0,
    this.shields = 0,
    this.reason,
    this.totalXp,
    this.streak,
    this.message,
    this.emoji,
    this.isBonus = false,
    this.type = 'xp',
    this.multiplier,
    this.milestoneId,
    this.badgeId,
    this.streakDay,
  });

  final bool awarded;
  final String rewardId;
  final int xp;
  final int shields;
  final String? reason;
  final int? totalXp;
  final int? streak;
  final String? message;
  final String? emoji;
  final bool isBonus;

  /// 'xp' | 'streakShield' | 'xpMultiplier' | 'badge' (RewardType names).
  final String type;
  final double? multiplier;
  final String? milestoneId;
  final String? badgeId;
  final int? streakDay;

  Json toJson() => <String, dynamic>{
        'awarded': awarded,
        'rewardId': rewardId,
        'xp': xp,
        'shields': shields,
        'type': type,
        'isBonus': isBonus,
        if (reason != null) 'reason': reason,
        if (totalXp != null) 'totalXp': totalXp,
        if (streak != null) 'streak': streak,
        if (message != null) 'message': message,
        if (emoji != null) 'emoji': emoji,
        if (multiplier != null) 'multiplier': multiplier,
        if (milestoneId != null) 'milestoneId': milestoneId,
        if (badgeId != null) 'badgeId': badgeId,
        if (streakDay != null) 'streakDay': streakDay,
      };
}

class _Milestone {
  const _Milestone(
    this.days,
    this.id,
    this.title,
    this.emoji, {
    this.xp = 0,
    this.shields = 0,
    this.badgeId,
    this.multiplier,
    this.multiplierHours,
  });
  final int days;
  final String id;
  final String title;
  final String emoji;
  final int xp;
  final int shields;
  final String? badgeId;
  final double? multiplier;
  final int? multiplierHours;
}

// Mirrors RewardService's UI table (lib/services/reward_service.dart).
const List<_Milestone> _milestones = <_Milestone>[
  _Milestone(3, 'streak_3', '3-Day Streak', '🔥', xp: 15),
  _Milestone(7, 'streak_7', '7-Day Streak', '🔥',
      xp: 50, shields: 1, badgeId: 'streak_7'),
  _Milestone(14, 'streak_14', '14-Day Streak', '🏆',
      xp: 100, shields: 1, badgeId: 'streak_14'),
  _Milestone(30, 'streak_30', '30-Day Streak', '👑',
      xp: 250, badgeId: 'streak_30', multiplier: 1.5, multiplierHours: 24),
  _Milestone(50, 'streak_50', '50-Day Streak', '🌟',
      xp: 400, shields: 2, badgeId: 'streak_50'),
  _Milestone(100, 'streak_100', '100-Day Streak', '🏅',
      xp: 1000, badgeId: 'streak_100', multiplier: 2.0, multiplierHours: 48),
];

class _Surprise {
  const _Surprise({
    required this.type,
    required this.message,
    required this.emoji,
    this.xp = 0,
    this.shields = 0,
    this.multiplier,
    this.hours,
  });
  final String type;
  final String message;
  final String emoji;
  final int xp;
  final int shields;
  final double? multiplier;
  final int? hours;
}

// ── quests & achievements: server-owned definitions ───────────────────
//
// Quest ids / titles / rewards / targets mirror the app's QuestService
// defaults EXACTLY (same ids, so stored claimedQuestIds history and the UI
// keep working). Progress is derived ONLY from server data:
//   * verified goal counters  rewards/{uid}/counters/{day|week|month}_*
//     (written by recordActivity, one count per real goal event)
//   * rewards/{uid}.lastCheckInOn  (written by checkIn)
//   * the server-owned streak
// A client can neither report progress nor claim a reward it has not earned.

/// ISO-8601 week number (1-53) of a UTC calendar date.
int _isoWeek(DateTime date) {
  final d = DateTime.utc(date.year, date.month, date.day);
  final thursday = d.add(Duration(days: 4 - d.weekday));
  final isoYear = thursday.year;
  final jan4 = DateTime.utc(isoYear, 1, 4);
  final week1Mon = jan4.subtract(Duration(days: jan4.weekday - 1));
  return (thursday.difference(week1Mon).inDays ~/ 7) + 1;
}

String _questDateKey(DateTime d) => '${d.year}${d.month}${d.day}';
String _questWeekKey(DateTime d) => '${d.year}W${_isoWeek(d)}';
String _questMonthKey(DateTime d) => '${d.year}M${d.month}';

class _QuestDef {
  const _QuestDef({
    required this.id,
    required this.bucket,
    required this.title,
    required this.description,
    required this.xp,
    required this.target,
    required this.expiresAtMs,
    required this.kind,
    required this.isAi,
  });

  final String id;

  /// 'daily' | 'weekly' | 'monthly' (also the QuestType name).
  final String bucket;
  final String title;
  final String description;
  final int xp;
  final int target;
  final int expiresAtMs;

  /// goals_day | goals_week | goals_month | checkin | streak
  final String kind;
  final bool isAi;
}

class _QuestInputs {
  const _QuestInputs({
    required this.goalsDay,
    required this.goalsWeek,
    required this.goalsMonth,
    required this.checkedIn,
    required this.streak,
  });

  final int goalsDay;
  final int goalsWeek;
  final int goalsMonth;
  final bool checkedIn;
  final int streak;
}

int _questProgress(_QuestDef q, _QuestInputs i) {
  final int raw;
  switch (q.kind) {
    case 'goals_day':
      raw = i.goalsDay;
      break;
    case 'goals_week':
      raw = i.goalsWeek;
      break;
    case 'goals_month':
      raw = i.goalsMonth;
      break;
    case 'checkin':
      raw = i.checkedIn ? 1 : 0;
      break;
    case 'streak':
      raw = i.streak;
      break;
    default:
      raw = 0;
  }
  if (raw < 0) return 0;
  return raw > q.target ? q.target : raw;
}

/// The quest set for the CURRENT reward period. [today] is the reward-day
/// date (UTC midnight representing the IST calendar day).
List<_QuestDef> _buildQuestDefs(DateTime today, Duration offset) {
  int ms(DateTime istMidnight) =>
      istMidnight.subtract(offset).millisecondsSinceEpoch;

  final dayExpires = ms(today.add(const Duration(days: 1))) - 1000;
  final monday = today.subtract(Duration(days: today.weekday - 1));
  final weekExpires = ms(monday.add(const Duration(days: 7))) - 1000;
  final monthExpires = ms(DateTime.utc(today.year, today.month + 1, 1)) - 1000;

  final dk = _questDateKey(today);
  final wk = _questWeekKey(today);
  final mk = _questMonthKey(today);

  return <_QuestDef>[
    _QuestDef(
      id: 'daily_goals_3_$dk',
      bucket: 'daily',
      title: 'Triple Threat',
      description: 'Complete 3 daily goals today',
      xp: 60,
      target: 3,
      expiresAtMs: dayExpires,
      kind: 'goals_day',
      isAi: true,
    ),
    _QuestDef(
      id: 'daily_checkin_$dk',
      bucket: 'daily',
      title: 'Show Up',
      description: 'Open the app and check in today',
      xp: 20,
      target: 1,
      expiresAtMs: dayExpires,
      kind: 'checkin',
      isAi: false,
    ),
    _QuestDef(
      id: 'daily_streak_$dk',
      bucket: 'daily',
      title: 'Keep the Fire',
      description: 'Maintain your learning streak',
      xp: 30,
      target: 1,
      expiresAtMs: dayExpires,
      kind: 'streak',
      isAi: false,
    ),
    _QuestDef(
      id: 'weekly_goals_15_$wk',
      bucket: 'weekly',
      title: 'Weekly Warrior',
      description: 'Complete 15 goals this week',
      xp: 300,
      target: 15,
      expiresAtMs: weekExpires,
      kind: 'goals_week',
      isAi: true,
    ),
    _QuestDef(
      id: 'weekly_streak_5_$wk',
      bucket: 'weekly',
      title: 'Consistency King',
      description: 'Maintain streak for 5 days this week',
      xp: 200,
      target: 5,
      expiresAtMs: weekExpires,
      kind: 'streak',
      isAi: false,
    ),
    _QuestDef(
      id: 'monthly_goals_50_$mk',
      bucket: 'monthly',
      title: 'Monthly Milestone',
      description: 'Complete 50 goals this month',
      xp: 1000,
      target: 50,
      expiresAtMs: monthExpires,
      kind: 'goals_month',
      isAi: true,
    ),
    _QuestDef(
      id: 'monthly_streak_20_$mk',
      bucket: 'monthly',
      title: 'Iron Will',
      description: 'Maintain a 20-day streak this month',
      xp: 750,
      target: 20,
      expiresAtMs: monthExpires,
      kind: 'streak',
      isAi: false,
    ),
  ];
}

/// Same field names as the app's Quest.toMap().
Map<String, dynamic> _questMap(
  _QuestDef q,
  int progress,
  bool completed,
  bool claimed,
) =>
    <String, dynamic>{
      'id': q.id,
      'title': q.title,
      'description': q.description,
      'type': q.bucket,
      'status': completed ? 'completed' : 'active',
      'xpReward': q.xp,
      'progressCurrent': progress,
      'progressTarget': q.target,
      'expiresAt': q.expiresAtMs,
      'isAiGenerated': q.isAi,
      'rewardClaimed': claimed,
    };

// Achievements. Ids / XP / targets mirror AchievementCatalog and the old
// AchievementService rule table. 'skill_mastered' and 'top_10_global' had no
// rule before and still have none (they stay locked).
class _AchDef {
  const _AchDef(this.id, this.xp, this.target, this.signal);
  final String id;
  final int xp;
  final int target;

  /// profile | roadmap | goals | streak | level
  final String signal;
}

const List<_AchDef> _achievementDefs = <_AchDef>[
  _AchDef('profile_complete', 25, 1, 'profile'),
  _AchDef('first_goal', 25, 1, 'goals'),
  _AchDef('goals_5', 25, 5, 'goals'),
  _AchDef('goals_25', 75, 25, 'goals'),
  _AchDef('goals_100', 200, 100, 'goals'),
  _AchDef('roadmap_started', 75, 1, 'roadmap'),
  _AchDef('three_day_streak', 25, 3, 'streak'),
  _AchDef('week_streak', 75, 7, 'streak'),
  _AchDef('month_streak', 200, 30, 'streak'),
  _AchDef('hundred_day_streak', 500, 100, 'streak'),
  _AchDef('level_5', 75, 5, 'level'),
  _AchDef('level_10', 200, 10, 'level'),
  _AchDef('level_20', 500, 20, 'level'),
];

// ── the gateway ───────────────────────────────────────────────────────

class RewardGateway {
  RewardGateway({
    required this.store,
    DateTime Function()? clock,
    math.Random? random,
    this.dayOffset = defaultDayOffset,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? math.Random.secure();

  /// IST. Reward days never depend on a client-supplied clock or time zone.
  static const Duration defaultDayOffset = Duration(hours: 5, minutes: 30);

  final XpStore store;
  final Duration dayOffset;
  final DateTime Function() _clock;
  final math.Random _random;

  DateTime _today(DateTime nowUtc) {
    final s = nowUtc.add(dayOffset);
    return DateTime.utc(s.year, s.month, s.day);
  }

  /// Streak that is still alive today (counts a shield-covered missed day).
  int _effectiveStreak(Json? state, DateTime today) {
    final last = _parseDayKey(state?['lastActiveDay']);
    final streak = _readInt(state?['streakDays']);
    if (last == null || streak <= 0) return 0;
    final gap = today.difference(last).inDays;
    final shields = _readInt(state?['streakShieldCount']);
    if (gap <= 1) return streak;
    if (gap == 2 && shields > 0) return streak;
    return 0;
  }

  String _goalEventPath(String uid, GoalProofRequest proof) {
    final career = safeDocId(proof.careerId);
    final goal = safeDocId(proof.goalId);
    if (career.isEmpty || goal.isEmpty) {
      throw const GatewayRejection(422, 'bad_id', 'Identifier is not valid.');
    }
    return 'users/$uid/copilot_goal_events/${career}__goal_$goal';
  }

  String _markerId(String prefix, GoalProofRequest proof) => safeDocId(
      '${prefix}_${safeDocId(proof.careerId)}__${safeDocId(proof.goalId)}');

  /// The goal event must exist (written by the XP gateway) and be recent.
  DateTime _proofDate(Json? event, DateTime today) {
    if (event == null) {
      throw const GatewayRejection(
        409,
        'goal_not_completed',
        'This goal has not been completed on the server.',
      );
    }
    final meta = event['metadata'];
    final date = _parseIsoDate(meta is Map ? meta['date'] : null);
    if (date == null) {
      throw const GatewayRejection(
          422, 'goal_event_invalid', 'The goal record is not valid.');
    }
    if (date.difference(today).inDays.abs() > 1) {
      throw const GatewayRejection(
        422,
        'goal_date_out_of_range',
        'This goal is not recent enough to count.',
      );
    }
    return date;
  }

  /// Stages the XP + leaderboard writes. [userDoc] and [weeklyDoc] must
  /// have been read BEFORE any write in the transaction.
  int _credit(
    XpTx tx, {
    required String uid,
    required Json? userDoc,
    required Json? weeklyDoc,
    required int xp,
    required DateTime nowUtc,
  }) {
    final newTotal = _readInt(userDoc?['totalXp']) + xp;
    final newWeekly =
        _readInt(weeklyDoc?['xp'] ?? weeklyDoc?['weeklyXp']) + xp;
    final name = _displayName(userDoc);
    final level = LevelSystem.levelFor(newTotal);
    final nowMs = nowUtc.millisecondsSinceEpoch;

    tx.increment('users/$uid', <String, num>{'totalXp': xp});
    tx.merge('leaderboard/global/entries/$uid', <String, dynamic>{
      'displayName': name,
      'totalXp': newTotal,
      'level': level,
      'weeklyXp': newWeekly,
      'updatedAt': nowMs,
    });
    tx.merge(_weeklyPath(uid, nowUtc), <String, dynamic>{
      'displayName': name,
      'totalXp': newTotal,
      'level': level,
      'weeklyXp': newWeekly,
      'xp': newWeekly,
      'updatedAt': nowMs,
    });
    return newTotal;
  }

  // ═══ DAILY BOX ═════════════════════════════════════════════════════

  Future<RewardGatewayResult> claimDailyBox(String uid) async {
    _checkUid(uid);
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final todayKey = _dayKey(today);
    final rewardsPath = 'rewards/$uid';
    final historyPath = 'rewards/$uid/history/dailybox_$todayKey';

    return store.runTransaction<RewardGatewayResult>((tx) async {
      final state = await tx.get(rewardsPath);
      if (state?['dailyBoxClaimedOn'] == todayKey) {
        return const RewardGatewayResult(
          awarded: false,
          rewardId: 'dailybox',
          reason: 'already_claimed',
        );
      }
      final userDoc = await tx.get('users/$uid');
      final weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));

      final streak = _effectiveStreak(state, today);
      final int xp;
      final String msg;
      final String emoji;
      final bool bonus;
      if (streak >= 30) {
        xp = 100;
        msg = 'Legendary streak bonus!';
        emoji = '👑';
        bonus = true;
      } else if (streak >= 7) {
        xp = 60;
        msg = 'Week streak reward!';
        emoji = '🔥';
        bonus = true;
      } else if (streak >= 3) {
        xp = 35;
        msg = 'Streak bonus XP!';
        emoji = '⚡';
        bonus = false;
      } else {
        xp = 20;
        msg = 'Daily reward claimed!';
        emoji = '🎁';
        bonus = false;
      }

      tx.merge(rewardsPath, <String, dynamic>{
        'dailyBoxClaimed': true,
        'dailyBoxClaimedOn': todayKey,
      });
      final total = _credit(
        tx,
        uid: uid,
        userDoc: userDoc,
        weeklyDoc: weeklyDoc,
        xp: xp,
        nowUtc: nowUtc,
      );
      tx.merge(historyPath, <String, dynamic>{
        'type': 'xp',
        'xpAmount': xp,
        'source': 'dailyBox',
        'message': msg,
        'timestamp': nowUtc.toIso8601String(),
        'streakDay': streak,
      });

      return RewardGatewayResult(
        awarded: true,
        rewardId: 'dailybox_$todayKey',
        xp: xp,
        totalXp: total,
        streak: streak,
        streakDay: streak,
        message: msg,
        emoji: emoji,
        isBonus: bonus,
      );
    });
  }

  // ═══ DAILY CHECK-IN ════════════════════════════════════════════════

  Future<RewardGatewayResult> checkIn(String uid) async {
    _checkUid(uid);
    const xp = 10;
    final nowUtc = _clock().toUtc();
    final todayKey = _dayKey(_today(nowUtc));
    final rewardsPath = 'rewards/$uid';
    final historyPath = 'rewards/$uid/history/checkin_$todayKey';

    return store.runTransaction<RewardGatewayResult>((tx) async {
      final state = await tx.get(rewardsPath);
      if (state?['lastCheckInOn'] == todayKey) {
        return const RewardGatewayResult(
          awarded: false,
          rewardId: 'checkin',
          reason: 'already_checked_in',
        );
      }
      final userDoc = await tx.get('users/$uid');
      final weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));

      tx.merge(rewardsPath, <String, dynamic>{'lastCheckInOn': todayKey});
      tx.merge('users/$uid', <String, dynamic>{
        'lastActiveAt': nowUtc.millisecondsSinceEpoch,
      });
      final total = _credit(
        tx,
        uid: uid,
        userDoc: userDoc,
        weeklyDoc: weeklyDoc,
        xp: xp,
        nowUtc: nowUtc,
      );
      tx.merge(historyPath, <String, dynamic>{
        'type': 'xp',
        'xpAmount': xp,
        'source': 'dailyCheckIn',
        'message': 'Daily check-in complete.',
        'timestamp': nowUtc.toIso8601String(),
      });

      return RewardGatewayResult(
        awarded: true,
        rewardId: 'checkin_$todayKey',
        xp: xp,
        totalXp: total,
        message: 'Daily check-in complete.',
        emoji: '✅',
      );
    });
  }

  // ═══ SURPRISE ROLL ═════════════════════════════════════════════════

  _Surprise _pickSurprise() {
    final roll = _random.nextInt(100);
    if (roll < 70) {
      const messages = <String>[
        'Mystery bonus XP!',
        'Lucky learner bonus!',
        'AI approved your hustle!',
      ];
      const emojis = <String>['🎲', '🍀', '🤖'];
      final i = _random.nextInt(messages.length);
      return _Surprise(
        type: 'xp',
        xp: 50,
        message: messages[i],
        emoji: emojis[i],
      );
    }
    if (roll < 90) {
      return const _Surprise(
        type: 'streakShield',
        shields: 1,
        message: 'Surprise Streak Shield!',
        emoji: '🛡️',
      );
    }
    return const _Surprise(
      type: 'xpMultiplier',
      multiplier: 1.5,
      hours: 12,
      message: '1.5x XP for 12 hours!',
      emoji: '⚡',
    );
  }

  Future<RewardGatewayResult> rollSurprise(
    String uid,
    GoalProofRequest proof,
  ) async {
    _checkUid(uid);
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final todayKey = _dayKey(today);
    final eventPath = _goalEventPath(uid, proof);
    final markerPath = 'rewards/$uid/markers/${_markerId('surproll', proof)}';
    final rewardsPath = 'rewards/$uid';

    // Rolled once, outside the transaction, so a retry cannot re-roll.
    final passesGate = _random.nextInt(100) < 15;
    final variant = _pickSurprise();

    return store.runTransaction<RewardGatewayResult>((tx) async {
      final event = await tx.get(eventPath);
      _proofDate(event, today);
      final marker = await tx.get(markerPath);
      if (marker != null) {
        return const RewardGatewayResult(
          awarded: false,
          rewardId: 'surprise',
          reason: 'already_rolled',
        );
      }
      final state = await tx.get(rewardsPath);
      final alreadyToday = state?['surpriseRollDate'] == todayKey;
      final willAward = passesGate && !alreadyToday;

      Json? userDoc;
      Json? weeklyDoc;
      if (willAward && variant.xp > 0) {
        userDoc = await tx.get('users/$uid');
        weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));
      }

      // Every goal gets exactly one roll.
      tx.merge(markerPath, <String, dynamic>{
        'at': nowUtc.toIso8601String(),
        'won': willAward,
      });

      if (!willAward) {
        return RewardGatewayResult(
          awarded: false,
          rewardId: 'surprise',
          reason: alreadyToday ? 'already_rewarded_today' : 'no_reward',
        );
      }

      final updates = <String, dynamic>{'surpriseRollDate': todayKey};
      if (variant.shields > 0) {
        updates['streakShieldCount'] =
            _readInt(state?['streakShieldCount']) + variant.shields;
      }
      if (variant.multiplier != null && variant.hours != null) {
        final expiry = nowUtc.add(Duration(hours: variant.hours!));
        updates['xpMultiplierValue'] = variant.multiplier;
        updates['xpMultiplierExpiresAt'] = expiry.millisecondsSinceEpoch;
        updates['xpMultiplierActivatedAt'] = nowUtc.millisecondsSinceEpoch;
      }
      tx.merge(rewardsPath, updates);

      int? total;
      if (variant.xp > 0) {
        total = _credit(
          tx,
          uid: uid,
          userDoc: userDoc,
          weeklyDoc: weeklyDoc,
          xp: variant.xp,
          nowUtc: nowUtc,
        );
      }
      tx.merge('rewards/$uid/history/surprise_$todayKey', <String, dynamic>{
        'type': variant.type,
        'xpAmount': variant.xp,
        'source': 'surprise',
        'message': variant.message,
        'timestamp': nowUtc.toIso8601String(),
      });

      return RewardGatewayResult(
        awarded: true,
        rewardId: 'surprise_$todayKey',
        xp: variant.xp,
        shields: variant.shields,
        type: variant.type,
        multiplier: variant.multiplier,
        totalXp: total,
        message: variant.message,
        emoji: variant.emoji,
        isBonus: true,
      );
    });
  }

  // ═══ STREAK MILESTONES ═════════════════════════════════════════════

  /// Claims the lowest reached, unclaimed milestone. Call again to claim
  /// the next one.
  Future<RewardGatewayResult> claimMilestone(String uid) async {
    _checkUid(uid);
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final rewardsPath = 'rewards/$uid';

    return store.runTransaction<RewardGatewayResult>((tx) async {
      final state = await tx.get(rewardsPath);
      final streak = _effectiveStreak(state, today);
      final claimed = _stringList(state?['claimedMilestoneIds']).toSet();

      _Milestone? next;
      for (final m in _milestones) {
        if (m.days <= streak && !claimed.contains(m.id)) {
          next = m;
          break;
        }
      }
      if (next == null) {
        return RewardGatewayResult(
          awarded: false,
          rewardId: 'milestone',
          reason: 'no_milestone_available',
          streak: streak,
        );
      }
      final m = next;

      final userDoc = await tx.get('users/$uid');
      final weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));

      final updates = <String, dynamic>{};
      if (m.shields > 0) {
        updates['streakShieldCount'] =
            _readInt(state?['streakShieldCount']) + m.shields;
      }
      if (m.multiplier != null && m.multiplierHours != null) {
        final expiry = nowUtc.add(Duration(hours: m.multiplierHours!));
        updates['xpMultiplierValue'] = m.multiplier;
        updates['xpMultiplierExpiresAt'] = expiry.millisecondsSinceEpoch;
        updates['xpMultiplierActivatedAt'] = nowUtc.millisecondsSinceEpoch;
      }
      if (updates.isNotEmpty) tx.merge(rewardsPath, updates);
      tx.arrayUnion(rewardsPath, 'claimedMilestoneIds', <String>[m.id]);

      final total = _credit(
        tx,
        uid: uid,
        userDoc: userDoc,
        weeklyDoc: weeklyDoc,
        xp: m.xp,
        nowUtc: nowUtc,
      );
      tx.merge('rewards/$uid/history/milestone_${m.id}', <String, dynamic>{
        'type': 'badge',
        'xpAmount': m.xp,
        'source': 'streakMilestone',
        'message': m.title,
        'timestamp': nowUtc.toIso8601String(),
        'milestoneId': m.id,
        if (m.badgeId != null) 'badgeId': m.badgeId,
      });

      return RewardGatewayResult(
        awarded: true,
        rewardId: m.id,
        xp: m.xp,
        shields: m.shields,
        type: 'badge',
        multiplier: m.multiplier,
        milestoneId: m.id,
        badgeId: m.badgeId,
        streak: streak,
        streakDay: m.days,
        totalXp: total,
        message: m.title,
        emoji: m.emoji,
        isBonus: true,
      );
    });
  }

  // ═══ ACTIVITY (server-owned streak + verified goal counters) ═══════

  Future<RewardGatewayResult> recordActivity(
    String uid,
    GoalProofRequest proof,
  ) async {
    _checkUid(uid);
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final eventPath = _goalEventPath(uid, proof);
    final markerPath = 'rewards/$uid/markers/${_markerId('act', proof)}';
    final rewardsPath = 'rewards/$uid';

    return store.runTransaction<RewardGatewayResult>((tx) async {
      final event = await tx.get(eventPath);
      final proofDate = _proofDate(event, today);
      final marker = await tx.get(markerPath);
      final state = await tx.get(rewardsPath);

      final active = proofDate.isAfter(today) ? today : proofDate;
      final last = _parseDayKey(state?['lastActiveDay']);
      var streak = _readInt(state?['streakDays']);
      var shields = _readInt(state?['streakShieldCount']);
      var shieldUsed = false;
      var streakChanged = false;

      if (last == null || streak <= 0) {
        streak = 1;
        streakChanged = true;
      } else {
        final gap = active.difference(last).inDays;
        if (gap <= 0) {
          // already counted for this (or a later) day
        } else if (gap == 1) {
          streak += 1;
          streakChanged = true;
        } else if (gap == 2 && shields > 0) {
          shields -= 1;
          shieldUsed = true;
          streak += 1;
          streakChanged = true;
        } else {
          streak = 1;
          streakChanged = true;
        }
      }

      final firstSight = marker == null;
      if (!firstSight && !streakChanged) {
        return RewardGatewayResult(
          awarded: false,
          rewardId: 'activity',
          reason: 'already_counted',
          streak: streak,
        );
      }

      final activeKey = _dayKey(active);
      final nowIso = nowUtc.toIso8601String();

      if (firstSight) {
        tx.merge(markerPath, <String, dynamic>{'at': nowIso, 'day': activeKey});
        final counters = <List<String>>[
          <String>['day', 'day_$activeKey'],
          <String>['week', _weekKey(active)],
          <String>['month', _monthKey(active)],
        ];
        for (final c in counters) {
          final path = 'rewards/$uid/counters/${c[1]}';
          tx.merge(path, <String, dynamic>{'period': c[0], 'key': c[1]});
          tx.increment(path, <String, num>{'goals': 1});
        }
      }

      if (streakChanged) {
        final longest = math.max(_readInt(state?['longestStreak']), streak);
        final updates = <String, dynamic>{
          'streakDays': streak,
          'lastActiveDay': activeKey,
          'longestStreak': longest,
        };
        if (shieldUsed) updates['streakShieldCount'] = shields;
        tx.merge(rewardsPath, updates);
        tx.merge('users/$uid', <String, dynamic>{'dailyStreak': streak});
        if (shieldUsed) {
          tx.merge('rewards/$uid/history/shield_$activeKey', <String, dynamic>{
            'type': 'streakShield',
            'xpAmount': 0,
            'source': 'goalCompletion',
            'message': 'Streak Shield used to protect a missed day.',
            'timestamp': nowIso,
          });
        }
      }

      return RewardGatewayResult(
        awarded: false,
        rewardId: 'activity',
        reason: streakChanged ? 'streak_updated' : 'goal_counted',
        streak: streak,
      );
    });
  }

  // ═══ QUESTS ════════════════════════════════════════════════════════

  Future<_QuestInputs> _readQuestInputs(
    XpTx tx,
    String uid,
    DateTime today,
    Json? state,
  ) async {
    final day = await tx.get('rewards/$uid/counters/day_${_dayKey(today)}');
    final week = await tx.get('rewards/$uid/counters/${_weekKey(today)}');
    final month = await tx.get('rewards/$uid/counters/${_monthKey(today)}');
    return _QuestInputs(
      goalsDay: _readInt(day?['goals']),
      goalsWeek: _readInt(week?['goals']),
      goalsMonth: _readInt(month?['goals']),
      checkedIn: state?['lastCheckInOn'] == _dayKey(today),
      streak: _effectiveStreak(state, today),
    );
  }

  Map<String, Json> _storedQuests(Json? doc) {
    final out = <String, Json>{};
    for (final key in const <String>['daily', 'weekly', 'monthly']) {
      final raw = doc?[key];
      if (raw is! List) continue;
      for (final e in raw) {
        if (e is Map && e['id'] is String) {
          out[e['id'] as String] = Map<String, dynamic>.from(e);
        }
      }
    }
    return out;
  }

  /// Builds (and persists) the quest set for the current period. Progress is
  /// derived from server data only and never goes backwards within a period;
  /// "completed" is sticky. claimedQuestIds is never touched here.
  Future<Json> syncQuests(String uid) async {
    _checkUid(uid);
    final today = _today(_clock().toUtc());
    final defs = _buildQuestDefs(today, dayOffset);
    final questsPath = 'quests/$uid';

    return store.runTransaction<Json>((tx) async {
      final doc = await tx.get(questsPath);
      final state = await tx.get('rewards/$uid');
      final inputs = await _readQuestInputs(tx, uid, today, state);
      final claimed = _stringList(doc?['claimedQuestIds']).toSet();
      final stored = _storedQuests(doc);

      final daily = <Map<String, dynamic>>[];
      final weekly = <Map<String, dynamic>>[];
      final monthly = <Map<String, dynamic>>[];

      for (final def in defs) {
        final prev = stored[def.id];
        final computed = _questProgress(def, inputs);
        final progress =
            math.max(_readInt(prev?['progressCurrent']), computed)
                .clamp(0, def.target)
                .toInt();
        final completed =
            prev?['status'] == 'completed' || progress >= def.target;
        final map = _questMap(def, progress, completed, claimed.contains(def.id));
        if (def.bucket == 'daily') {
          daily.add(map);
        } else if (def.bucket == 'weekly') {
          weekly.add(map);
        } else {
          monthly.add(map);
        }
      }

      tx.merge(questsPath, <String, dynamic>{
        'daily': daily,
        'weekly': weekly,
        'monthly': monthly,
      });

      return <String, dynamic>{
        'quests': <Map<String, dynamic>>[...daily, ...weekly, ...monthly],
      };
    });
  }

  /// Claims a quest reward. Completion is re-derived from server data; the
  /// client only names the quest. Result `status` uses the app's
  /// QuestClaimResult names: awarded | alreadyClaimed | notCompleted |
  /// notFound | expired | invalidReward.
  Future<Json> claimQuest(String uid, String questId) async {
    _checkUid(uid);
    final id = _clean(questId, 120);
    if (id == null) {
      throw const GatewayRejection(
          400, 'bad_request', 'questId is required.');
    }
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final defs = _buildQuestDefs(today, dayOffset);
    final questsPath = 'quests/$uid';

    return store.runTransaction<Json>((tx) async {
      final doc = await tx.get(questsPath);
      final state = await tx.get('rewards/$uid');
      final inputs = await _readQuestInputs(tx, uid, today, state);
      final claimed = _stringList(doc?['claimedQuestIds']).toSet();
      final stored = _storedQuests(doc);

      final matches = defs.where((d) => d.id == id).toList();
      if (matches.isEmpty) {
        // Not part of the current period: old (expired) or unknown.
        return <String, dynamic>{
          'status': stored.containsKey(id) ? 'expired' : 'notFound',
        };
      }
      final def = matches.first;

      if (claimed.contains(id)) {
        return <String, dynamic>{'status': 'alreadyClaimed'};
      }

      final computed = _questProgress(def, inputs);
      final completed =
          stored[id]?['status'] == 'completed' || computed >= def.target;
      if (!completed) {
        return <String, dynamic>{
          'status': 'notCompleted',
          'progress': computed,
          'target': def.target,
        };
      }

      if (def.xp <= 0) {
        tx.arrayUnion(questsPath, 'claimedQuestIds', <String>[id]);
        return <String, dynamic>{'status': 'invalidReward'};
      }

      final userDoc = await tx.get('users/$uid');
      final weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));

      tx.arrayUnion(questsPath, 'claimedQuestIds', <String>[id]);
      final total = _credit(
        tx,
        uid: uid,
        userDoc: userDoc,
        weeklyDoc: weeklyDoc,
        xp: def.xp,
        nowUtc: nowUtc,
      );
      tx.merge('rewards/$uid/history/${safeDocId('quest_$id')}',
          <String, dynamic>{
        'type': 'xp',
        'xpAmount': def.xp,
        'source': 'quest',
        'message': 'Quest complete: ${def.title}',
        'timestamp': nowUtc.toIso8601String(),
      });

      return <String, dynamic>{
        'status': 'awarded',
        'questId': id,
        'xp': def.xp,
        'totalXp': total,
        'title': def.title,
      };
    });
  }

  // ═══ ACHIEVEMENTS ══════════════════════════════════════════════════

  int _achievementValue(
    _AchDef def, {
    required bool hasProfile,
    required bool hasRoadmap,
    required int goals,
    required int streak,
    required int level,
  }) {
    final int raw;
    switch (def.signal) {
      case 'profile':
        raw = hasProfile ? 1 : 0;
        break;
      case 'roadmap':
        raw = hasRoadmap ? 1 : 0;
        break;
      case 'goals':
        raw = goals;
        break;
      case 'streak':
        raw = streak;
        break;
      case 'level':
        raw = level;
        break;
      default:
        raw = 0;
    }
    if (raw < 0) return 0;
    return raw > def.target ? def.target : raw;
  }

  /// Evaluates every achievement from SERVER-owned signals and pays each
  /// new unlock exactly once. The client sends nothing.
  ///
  /// Signals: users.totalGoalsCompleted and totalXp (server-owned), the
  /// server streak (best of current and longest), and — for the two
  /// "profile" / "roadmap" achievements only — the existence of the user's
  /// own Copilot documents (client-written, so those two small one-time
  /// rewards remain the only client-influenced signals).
  Future<Json> checkAchievements(String uid) async {
    _checkUid(uid);
    final nowUtc = _clock().toUtc();
    final today = _today(nowUtc);
    final achPath = 'achievements/$uid';

    return store.runTransaction<Json>((tx) async {
      final doc = await tx.get(achPath);
      final userDoc = await tx.get('users/$uid');
      final state = await tx.get('rewards/$uid');
      final weeklyDoc = await tx.get(_weeklyPath(uid, nowUtc));

      final career = await tx.get('users/$uid/copilot/career_context');
      final rawCareer = career?['careerId'];
      final careerId = rawCareer is String ? safeDocId(rawCareer) : '';
      final legacyProfile = await tx.get('users/$uid/copilot/skill_profile');
      final legacyRoadmap = await tx.get('users/$uid/copilot/roadmap');
      final scopedProfile = careerId.isEmpty
          ? null
          : await tx.get('users/$uid/copilot/skill_profile_$careerId');
      final scopedRoadmap = careerId.isEmpty
          ? null
          : await tx.get('users/$uid/copilot/roadmap_$careerId');

      final totalXp = _readInt(userDoc?['totalXp']);
      final goals = _readInt(userDoc?['totalGoalsCompleted']);
      final streak = math.max(
        _effectiveStreak(state, today),
        _readInt(state?['longestStreak']),
      );
      final level = LevelSystem.levelFor(totalXp);
      final hasProfile = scopedProfile != null || legacyProfile != null;
      final hasRoadmap = scopedRoadmap != null || legacyRoadmap != null;

      // Existing unlock history (kept exactly as stored).
      final existing = <Map<String, dynamic>>[];
      final have = <String>{};
      final rawUnlocked = doc?['unlocked'];
      if (rawUnlocked is List) {
        for (final e in rawUnlocked) {
          if (e is Map && e['id'] is String) {
            final id = e['id'] as String;
            if (have.add(id)) existing.add(Map<String, dynamic>.from(e));
          }
        }
      }

      final newly = <_AchDef>[];
      final inProgress = <Map<String, dynamic>>[];
      for (final def in _achievementDefs) {
        if (have.contains(def.id)) continue;
        final value = _achievementValue(
          def,
          hasProfile: hasProfile,
          hasRoadmap: hasRoadmap,
          goals: goals,
          streak: streak,
          level: level,
        );
        if (value >= def.target) {
          newly.add(def);
        } else {
          inProgress.add(<String, dynamic>{
            'id': def.id,
            'progressCurrent': value,
          });
        }
      }

      final nowMs = nowUtc.millisecondsSinceEpoch;
      final bonus = newly.fold<int>(0, (sum, a) => sum + a.xp);
      final allUnlocked = <Map<String, dynamic>>[
        ...existing,
        for (final a in newly)
          <String, dynamic>{'id': a.id, 'unlockedAt': nowMs},
      ];

      tx.merge(achPath, <String, dynamic>{
        'unlocked': allUnlocked,
        'inProgress': inProgress,
      });

      int? newTotal;
      if (bonus > 0) {
        newTotal = _credit(
          tx,
          uid: uid,
          userDoc: userDoc,
          weeklyDoc: weeklyDoc,
          xp: bonus,
          nowUtc: nowUtc,
        );
        for (final a in newly) {
          tx.merge('rewards/$uid/history/achievement_${a.id}',
              <String, dynamic>{
            'type': 'xp',
            'xpAmount': a.xp,
            'source': 'achievement',
            'message': 'Achievement unlocked: ${a.id}',
            'timestamp': nowUtc.toIso8601String(),
          });
        }
      }

      return <String, dynamic>{
        'unlocked': <Map<String, dynamic>>[
          for (final a in newly) <String, dynamic>{'id': a.id, 'xpBonus': a.xp},
        ],
        if (newTotal != null) 'totalXp': newTotal,
      };
    });
  }
}