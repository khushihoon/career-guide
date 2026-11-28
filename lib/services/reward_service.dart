// ══════════════════════════════════════════════════════════════════════
// lib/services/reward_service.dart
//
// Career Guide — Reward Economy Engine (CLIENT SIDE, server-authoritative).
//
// WHAT CHANGED
//   Under the Phase 3 Firestore rules a client can no longer write
//   rewards/{uid}, users/{uid}.totalXp or the leaderboard. Every method that
//   grants or consumes something now calls the trusted reward gateway
//   (RewardGatewayClient → backend /rewards/*). The server decides amounts,
//   streak, eligibility and idempotency. This file only:
//     * calls the gateway,
//     * READS rewards/{uid} and rewards/{uid}/history (owner read is allowed),
//     * keeps small SharedPreferences hints so the UI can hide a claim button
//       before the network round-trip returns.
//
// PUBLIC API — every original signature and return type is preserved:
//   canClaimDailyBox(uid)            -> Future<bool>
//   claimDailyBox(uid, streak)       -> Future<RewardResult>   (streak ignored)
//   getStreakShieldCount(uid)        -> Future<int>
//   useStreakShield(uid)             -> Future<bool>           (see below)
//   canCheckIn(uid)                  -> Future<bool>
//   performCheckIn(uid)              -> Future<int>
//   rollSurpriseReward(uid)          -> Future<RewardResult?>
//   checkAndClaimMilestone(uid, s)   -> Future<RewardResult?>
//   getActiveMultiplier / getRecentRewards / getRewardSummary / pure helpers
//
// BEHAVIOUR NOTES
//   * The streak used for the daily-box tier and milestones is the
//     server-owned streak. The `currentStreak` arguments are ignored.
//   * Streak shields are consumed automatically by the server when a single
//     day was missed, so useStreakShield() no longer consumes anything and
//     returns false.
//   * grantReward / awardStreakShield / activateXpMultiplier would let a
//     client mint rewards. They now throw RewardClaimException; rewards are
//     granted only by server-side events.
//   * Reward days follow the server day boundary (IST, UTC+05:30).
//   * rollSurpriseReward(uid) needs a real completed goal as proof. It uses
//     the goal most recently confirmed by the XP gateway
//     (RewardGatewayClient.lastGoalProof); with none it returns null.
// ══════════════════════════════════════════════════════════════════════

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'reward_gateway_client.dart';

// ════════════════════════════════════════════════════════════════════
// ENUMS
// ════════════════════════════════════════════════════════════════════

enum RewardType { xp, streakShield, xpMultiplier, badge }

enum RewardSource {
  dailyBox,
  dailyCheckIn,
  streakMilestone,
  goalCompletion,
  courseCompletion,
  quizCompletion,
  challengeCompletion,
  projectCompletion,
  surprise,
  achievement,
  quest,
  manual,
}

enum RewardFailureReason {
  alreadyClaimed,
  notEligible,
  persistenceFailure,
  invalidInput
}

class RewardClaimException implements Exception {
  final RewardFailureReason reason;
  final String message;
  const RewardClaimException(this.reason, this.message);

  @override
  String toString() => 'RewardClaimException(${reason.name}): $message';
}

// ════════════════════════════════════════════════════════════════════
// MODELS (unchanged)
// ════════════════════════════════════════════════════════════════════

class RewardResult {
  final RewardType type;
  final int xpAmount;
  final String message;
  final String emoji;
  final bool isBonus;

  final String? title;
  final String? description;
  final int? streakDay;
  final int shieldAmount;
  final double? multiplierAmount;
  final String? badgeId;
  final String? rewardId;
  final bool claimed;
  final RewardSource? source;

  const RewardResult({
    required this.type,
    required this.xpAmount,
    required this.message,
    required this.emoji,
    this.isBonus = false,
    this.title,
    this.description,
    this.streakDay,
    this.shieldAmount = 0,
    this.multiplierAmount,
    this.badgeId,
    this.rewardId,
    this.claimed = true,
    this.source,
  });

  factory RewardResult.notEligible({
    String message = 'Already claimed.',
    String emoji = '📦',
  }) =>
      RewardResult(
        type: RewardType.xp,
        xpAmount: 0,
        message: message,
        emoji: emoji,
        claimed: false,
      );
}

class DailyRewardSlot {
  final int day;
  final String title;
  final String description;
  final String emoji;
  final RewardType type;
  final int xpAmount;
  final int shieldAmount;
  final double? multiplierAmount;
  final bool isMilestone;
  final bool claimed;
  final bool available;
  final bool locked;

  const DailyRewardSlot({
    required this.day,
    required this.title,
    required this.description,
    required this.emoji,
    required this.type,
    this.xpAmount = 0,
    this.shieldAmount = 0,
    this.multiplierAmount,
    this.isMilestone = false,
    this.claimed = false,
    this.available = false,
    this.locked = false,
  });

  DailyRewardSlot copyWith({
    bool? claimed,
    bool? available,
    bool? locked,
  }) =>
      DailyRewardSlot(
        day: day,
        title: title,
        description: description,
        emoji: emoji,
        type: type,
        xpAmount: xpAmount,
        shieldAmount: shieldAmount,
        multiplierAmount: multiplierAmount,
        isMilestone: isMilestone,
        claimed: claimed ?? this.claimed,
        available: available ?? this.available,
        locked: locked ?? this.locked,
      );
}

class StreakMilestoneDefinition {
  final int days;
  final String id;
  final String title;
  final String description;
  final String emoji;
  final int xpAmount;
  final int shieldAmount;
  final double? multiplierAmount;
  final Duration? multiplierDuration;
  final String? badgeId;

  const StreakMilestoneDefinition({
    required this.days,
    required this.id,
    required this.title,
    required this.description,
    required this.emoji,
    this.xpAmount = 0,
    this.shieldAmount = 0,
    this.multiplierAmount,
    this.multiplierDuration,
    this.badgeId,
  });
}

class XpMultiplierState {
  final double multiplier;
  final DateTime? activatedAt;
  final DateTime? expiresAt;

  const XpMultiplierState({
    required this.multiplier,
    this.activatedAt,
    this.expiresAt,
  });

  bool get isActive =>
      multiplier > 1.0 &&
      expiresAt != null &&
      expiresAt!.isAfter(DateTime.now());

  Duration get remaining =>
      isActive ? expiresAt!.difference(DateTime.now()) : Duration.zero;

  factory XpMultiplierState.inactive() =>
      const XpMultiplierState(multiplier: 1.0);
}

class RewardHistoryEntry {
  final String id;
  final RewardType type;
  final int xpAmount;
  final RewardSource source;
  final String message;
  final DateTime timestamp;
  final int? streakDay;
  final String? milestoneId;
  final String? badgeId;

  const RewardHistoryEntry({
    required this.id,
    required this.type,
    required this.xpAmount,
    required this.source,
    required this.message,
    required this.timestamp,
    this.streakDay,
    this.milestoneId,
    this.badgeId,
  });

  factory RewardHistoryEntry.fromFirestore(
      String id, Map<String, dynamic> map) {
    final rawType = map['type'];
    final type = RewardType.values.firstWhere(
      (t) => t.name == rawType,
      orElse: () => RewardType.xp,
    );
    final rawSource = map['source'];
    final source = RewardSource.values.firstWhere(
      (s) => s.name == rawSource,
      orElse: () => RewardSource.manual,
    );
    final rawXp = map['xpAmount'];
    final xp = rawXp is num ? rawXp.toInt() : 0;
    final rawTs = map['timestamp'];
    final ts = rawTs is String
        ? (DateTime.tryParse(rawTs) ?? DateTime.now())
        : DateTime.now();
    final rawStreakDay = map['streakDay'];

    return RewardHistoryEntry(
      id: id,
      type: type,
      xpAmount: xp,
      source: source,
      message: map['message'] as String? ?? '',
      timestamp: ts,
      streakDay: rawStreakDay is num ? rawStreakDay.toInt() : null,
      milestoneId: map['milestoneId'] as String?,
      badgeId: map['badgeId'] as String?,
    );
  }
}

class RewardSummary {
  final DailyRewardSlot? todayReward;
  final bool claimedToday;
  final int currentStreak;
  final StreakMilestoneDefinition? nextMilestone;
  final int? daysUntilMilestone;
  final int shieldCount;
  final XpMultiplierState activeMultiplier;
  final List<RewardHistoryEntry> recentHistory;
  final bool surpriseEligibleToday;
  final DailyRewardSlot? nextReward;

  const RewardSummary({
    required this.todayReward,
    required this.claimedToday,
    required this.currentStreak,
    required this.nextMilestone,
    required this.daysUntilMilestone,
    required this.shieldCount,
    required this.activeMultiplier,
    required this.recentHistory,
    required this.surpriseEligibleToday,
    required this.nextReward,
  });
}

// ════════════════════════════════════════════════════════════════════
// DISPLAY DEFINITIONS (the SERVER owns the real amounts; these only drive UI)
// ════════════════════════════════════════════════════════════════════

const List<DailyRewardSlot> _dailyCycleDefinitions = [
  DailyRewardSlot(
    day: 1,
    title: 'Day 1',
    description: 'Welcome back!',
    emoji: '🎁',
    type: RewardType.xp,
    xpAmount: 20,
  ),
  DailyRewardSlot(
    day: 2,
    title: 'Day 2',
    description: 'Keep it going.',
    emoji: '🎁',
    type: RewardType.xp,
    xpAmount: 25,
  ),
  DailyRewardSlot(
    day: 3,
    title: 'Day 3',
    description: 'Three in a row.',
    emoji: '🔥',
    type: RewardType.xp,
    xpAmount: 30,
  ),
  DailyRewardSlot(
    day: 4,
    title: 'Day 4',
    description: 'Building a real habit.',
    emoji: '🔥',
    type: RewardType.xp,
    xpAmount: 35,
  ),
  DailyRewardSlot(
    day: 5,
    title: 'Day 5',
    description: 'Almost a full week.',
    emoji: '⚡',
    type: RewardType.xp,
    xpAmount: 45,
  ),
  DailyRewardSlot(
    day: 6,
    title: 'Day 6',
    description: 'One more to go.',
    emoji: '⚡',
    type: RewardType.xp,
    xpAmount: 50,
  ),
  DailyRewardSlot(
    day: 7,
    title: 'Day 7 — Weekly Streak',
    description: 'A full week, well earned.',
    emoji: '🏆',
    type: RewardType.xp,
    xpAmount: 60,
    shieldAmount: 1,
    isMilestone: true,
  ),
];

final List<StreakMilestoneDefinition> _milestones = [
  const StreakMilestoneDefinition(
    days: 3,
    id: 'streak_3',
    title: '3-Day Streak',
    description: 'Three days of consistent progress.',
    emoji: '🔥',
    xpAmount: 15,
  ),
  const StreakMilestoneDefinition(
    days: 7,
    id: 'streak_7',
    title: '7-Day Streak',
    description: 'A full week of showing up.',
    emoji: '🔥',
    xpAmount: 50,
    shieldAmount: 1,
    badgeId: 'streak_7',
  ),
  const StreakMilestoneDefinition(
    days: 14,
    id: 'streak_14',
    title: '14-Day Streak',
    description: 'Two weeks — this is becoming a habit.',
    emoji: '🏆',
    xpAmount: 100,
    shieldAmount: 1,
    badgeId: 'streak_14',
  ),
  const StreakMilestoneDefinition(
    days: 30,
    id: 'streak_30',
    title: '30-Day Streak',
    description: 'A full month of consistent learning.',
    emoji: '👑',
    xpAmount: 250,
    badgeId: 'streak_30',
    multiplierAmount: 1.5,
    multiplierDuration: Duration(hours: 24),
  ),
  const StreakMilestoneDefinition(
    days: 50,
    id: 'streak_50',
    title: '50-Day Streak',
    description: 'Fifty days. Genuinely elite consistency.',
    emoji: '🌟',
    xpAmount: 400,
    shieldAmount: 2,
    badgeId: 'streak_50',
  ),
  const StreakMilestoneDefinition(
    days: 100,
    id: 'streak_100',
    title: '100-Day Streak',
    description: 'One hundred days. Career-changing consistency.',
    emoji: '🏅',
    xpAmount: 1000,
    badgeId: 'streak_100',
    multiplierAmount: 2.0,
    multiplierDuration: Duration(hours: 48),
  ),
];

// ════════════════════════════════════════════════════════════════════
// SERVICE
// ════════════════════════════════════════════════════════════════════

class RewardService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  // Field names on rewards/{uid} (server-written, owner-readable).
  static const String _dailyBoxDateKey = 'dailyBoxClaimedOn';
  static const String _checkInDateKey = 'lastCheckInOn';
  static const String _shieldsField = 'streakShieldCount';
  static const String _surpriseDateKey = 'surpriseRollDate';
  static const String _multiplierValueField = 'xpMultiplierValue';
  static const String _multiplierExpiresField = 'xpMultiplierExpiresAt';
  static const String _multiplierActivatedField = 'xpMultiplierActivatedAt';

  // ══════════════════════════════════════════════════════════════════
  // DAILY BOX
  // ══════════════════════════════════════════════════════════════════

  Future<bool> canClaimDailyBox(String uid) async {
    final today = _todayKey();
    final prefs = await SharedPreferences.getInstance();
    final localKey = 'daily_box_$today';
    if (prefs.getBool(localKey) ?? false) return false;

    try {
      final doc = await _rewardsRef(uid).get();
      final claimedOn = doc.data()?[_dailyBoxDateKey];
      if (claimedOn is String && claimedOn == today) {
        await prefs.setBool(localKey, true);
        return false;
      }
      return true;
    } catch (_) {
      // Only a UI hint; the server decides whether a claim succeeds.
      return true;
    }
  }

  /// Claims today's daily box. The server computes the amount from its own
  /// streak; [currentStreak] is accepted only for source compatibility.
  Future<RewardResult> claimDailyBox(String uid, int currentStreak) async {
    final today = _todayKey();
    final prefs = await SharedPreferences.getInstance();
    final localKey = 'daily_box_$today';

    if (prefs.getBool(localKey) ?? false) {
      return RewardResult.notEligible(message: 'Already claimed today!');
    }

    // Transport / server errors propagate so the UI can show a failure and
    // leave the reward claimable.
    final r = await RewardGatewayClient.dailyBox();

    if (r['awarded'] != true) {
      await prefs.setBool(localKey, true);
      return RewardResult.notEligible(message: 'Already claimed today!');
    }

    await prefs.setBool(localKey, true);
    return _toResult(r, RewardSource.dailyBox);
  }

  // ══════════════════════════════════════════════════════════════════
  // DAILY REWARD CHAIN (pure)
  // ══════════════════════════════════════════════════════════════════

  List<DailyRewardSlot> getDailyRewardChain(
      int currentStreak, bool claimedToday) {
    final position = _cyclePosition(currentStreak <= 0 ? 1 : currentStreak);
    return List.generate(7, (i) {
      final day = i + 1;
      final def = _dailyCycleDefinitions[i];
      final isPast = day < position || (day == position && claimedToday);
      return def.copyWith(
        claimed: isPast,
        available: day == position && !claimedToday,
        locked: day > position,
      );
    });
  }

  int _cyclePosition(int streak) {
    final pos = streak % 7;
    return pos == 0 ? 7 : pos;
  }

  // ══════════════════════════════════════════════════════════════════
  // STREAK SHIELDS
  // ══════════════════════════════════════════════════════════════════

  Future<int> getStreakShieldCount(String uid) async {
    try {
      final doc = await _rewardsRef(uid).get();
      if (!doc.exists) return 0;
      return _readInt(doc.data()?[_shieldsField]);
    } catch (_) {
      return 0;
    }
  }

  /// Shields are consumed automatically by the server when exactly one day
  /// was missed, so there is nothing for the client to consume. Always
  /// returns false (no shield was consumed by this call).
  Future<bool> useStreakShield(String uid) async => false;

  /// Shields are only granted by server-side events (milestones, surprise
  /// rolls). A client can never mint one.
  Future<RewardResult> awardStreakShield(
    String uid, {
    int amount = 1,
    RewardSource source = RewardSource.manual,
    String? sourceId,
  }) {
    throw const RewardClaimException(
      RewardFailureReason.notEligible,
      'Streak shields are granted by the server only.',
    );
  }

  // ══════════════════════════════════════════════════════════════════
  // XP MULTIPLIER
  // ══════════════════════════════════════════════════════════════════

  /// Multipliers are only granted by server-side events.
  Future<RewardResult> activateXpMultiplier(
    String uid, {
    required double multiplier,
    required Duration duration,
    RewardSource source = RewardSource.manual,
  }) {
    throw const RewardClaimException(
      RewardFailureReason.notEligible,
      'XP multipliers are granted by the server only.',
    );
  }

  Future<XpMultiplierState> getActiveMultiplier(String uid) async {
    try {
      final doc = await _rewardsRef(uid).get();
      final data = doc.data() ?? <String, dynamic>{};
      final expiresMs = _readInt(data[_multiplierExpiresField]);
      if (expiresMs <= 0) return XpMultiplierState.inactive();

      final expiresAt = DateTime.fromMillisecondsSinceEpoch(expiresMs);
      if (expiresAt.isBefore(DateTime.now())) {
        return XpMultiplierState.inactive();
      }

      final value = _readDouble(data[_multiplierValueField], fallback: 1.0);
      final activatedMs = _readInt(data[_multiplierActivatedField]);

      return XpMultiplierState(
        multiplier: value,
        activatedAt: activatedMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(activatedMs)
            : null,
        expiresAt: expiresAt,
      );
    } catch (_) {
      return XpMultiplierState.inactive();
    }
  }

  // ══════════════════════════════════════════════════════════════════
  // DAILY CHECK-IN
  // ══════════════════════════════════════════════════════════════════

  Future<bool> canCheckIn(String uid) async {
    final today = _todayKey();
    final prefs = await SharedPreferences.getInstance();
    final localKey = 'checkin_$today';
    if (prefs.getBool(localKey) ?? false) return false;

    try {
      final doc = await _rewardsRef(uid).get();
      final last = doc.data()?[_checkInDateKey];
      if (last is String && last == today) {
        await prefs.setBool(localKey, true);
        return false;
      }
      return true;
    } catch (_) {
      return true;
    }
  }

  /// Returns the XP awarded (0 if already checked in today).
  Future<int> performCheckIn(String uid) async {
    final result = await performCheckInDetailed(uid);
    return result.claimed ? result.xpAmount : 0;
  }

  Future<RewardResult> performCheckInDetailed(String uid) async {
    final today = _todayKey();
    final prefs = await SharedPreferences.getInstance();
    final localKey = 'checkin_$today';

    if (prefs.getBool(localKey) ?? false) {
      return RewardResult.notEligible(
          message: 'Already checked in today.', emoji: '✅');
    }

    final r = await RewardGatewayClient.checkIn();

    await prefs.setBool(localKey, true);
    if (r['awarded'] != true) {
      return RewardResult.notEligible(
          message: 'Already checked in today.', emoji: '✅');
    }
    return _toResult(r, RewardSource.dailyCheckIn);
  }

  // ══════════════════════════════════════════════════════════════════
  // SURPRISE REWARDS
  // ══════════════════════════════════════════════════════════════════

  /// The server rolls the ~15% gate, picks the variant and enforces one
  /// reward per day and one roll per completed goal. Returns null when
  /// nothing was won or no completed goal is available as proof.
  Future<RewardResult?> rollSurpriseReward(String uid) async {
    final proof = RewardGatewayClient.lastGoalProof;
    if (proof == null) return null;
    // One roll per goal: consume the proof (the server enforces it too).
    RewardGatewayClient.lastGoalProof = null;

    try {
      final r = await RewardGatewayClient.surprise(
        careerId: proof.careerId,
        goalId: proof.goalId,
      );
      if (r['awarded'] != true) return null;
      return _toResult(r, RewardSource.surprise);
    } catch (_) {
      // Fail closed — no reward on any failure.
      return null;
    }
  }

  // ══════════════════════════════════════════════════════════════════
  // MILESTONES
  // ══════════════════════════════════════════════════════════════════

  /// Claims the lowest reached, unclaimed streak milestone using the
  /// SERVER streak ([currentStreak] is ignored). Call again to claim the
  /// next pending one. Returns null when nothing is pending.
  Future<RewardResult?> checkAndClaimMilestone(
      String uid, int currentStreak) async {
    final Map<String, dynamic> r;
    try {
      r = await RewardGatewayClient.milestone();
    } catch (_) {
      throw const RewardClaimException(
        RewardFailureReason.persistenceFailure,
        'Could not claim milestone reward.',
      );
    }
    if (r['awarded'] != true) return null;

    final m = _milestoneById(r['milestoneId']);
    return _toResult(r, RewardSource.streakMilestone, description: m?.description);
  }

  StreakMilestoneDefinition? getNextMilestone(int currentStreak) {
    for (final m in _milestones) {
      if (m.days > currentStreak) return m;
    }
    return null;
  }

  StreakMilestoneDefinition? _milestoneById(dynamic id) {
    if (id is! String) return null;
    for (final m in _milestones) {
      if (m.id == id) return m;
    }
    return null;
  }

  // ══════════════════════════════════════════════════════════════════
  // GENERIC GRANT — intentionally disabled
  // ══════════════════════════════════════════════════════════════════

  /// A client-side generic grant would let any caller mint XP, so it is
  /// disabled. Rewards for quests, achievements and courses are paid by the
  /// server when the underlying event is verified.
  Future<RewardResult> grantReward(
    String uid, {
    required RewardType type,
    required RewardSource source,
    int xpAmount = 0,
    int shieldAmount = 0,
    double? multiplierAmount,
    Duration? multiplierDuration,
    String? badgeId,
    String? sourceId,
    String? message,
    String? emoji,
    String? title,
    String? description,
  }) {
    throw const RewardClaimException(
      RewardFailureReason.notEligible,
      'Rewards are granted by the server only.',
    );
  }

  // ══════════════════════════════════════════════════════════════════
  // REWARD HISTORY
  // ══════════════════════════════════════════════════════════════════

  Future<List<RewardHistoryEntry>> getRecentRewards(String uid,
      {int limit = 20}) async {
    final safeLimit = limit < 1 ? 1 : (limit > 100 ? 100 : limit);
    try {
      final snap = await _historyRef(uid)
          .orderBy('timestamp', descending: true)
          .limit(safeLimit)
          .get();
      return snap.docs
          .map((d) => RewardHistoryEntry.fromFirestore(d.id, d.data()))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  // ══════════════════════════════════════════════════════════════════
  // REWARD SUMMARY
  // ══════════════════════════════════════════════════════════════════

  Future<RewardSummary> getRewardSummary(String uid, int currentStreak) async {
    try {
      final rewardsDoc = await _rewardsRef(uid).get();
      final history = await getRecentRewards(uid, limit: 10);
      final data = rewardsDoc.data() ?? <String, dynamic>{};

      final today = _todayKey();
      final claimedOn = data[_dailyBoxDateKey];
      final claimedToday = claimedOn is String && claimedOn == today;

      // Prefer the server-owned streak for the visual chain.
      final serverStreak = _readInt(data['streakDays']);
      final streak = serverStreak > 0 ? serverStreak : currentStreak;

      final chain = getDailyRewardChain(streak, claimedToday);
      final position = _cyclePosition(streak <= 0 ? 1 : streak);
      final todaySlot = chain[position - 1];
      final nextSlot =
          claimedToday ? chain[position == 7 ? 0 : position] : todaySlot;

      final shieldCount = _readInt(data[_shieldsField]);
      final multiplier = await getActiveMultiplier(uid);
      final nextMilestone = getNextMilestone(streak);
      final daysUntil =
          nextMilestone != null ? nextMilestone.days - streak : null;

      final lastSurprise = data[_surpriseDateKey];
      final surpriseEligible =
          !(lastSurprise is String && lastSurprise == today);

      return RewardSummary(
        todayReward: claimedToday ? null : todaySlot,
        claimedToday: claimedToday,
        currentStreak: streak,
        nextMilestone: nextMilestone,
        daysUntilMilestone:
            (daysUntil != null && daysUntil > 0) ? daysUntil : null,
        shieldCount: shieldCount,
        activeMultiplier: multiplier,
        recentHistory: history,
        surpriseEligibleToday: surpriseEligible,
        nextReward: nextSlot,
      );
    } catch (_) {
      return RewardSummary(
        todayReward: null,
        claimedToday: false,
        currentStreak: currentStreak,
        nextMilestone: getNextMilestone(currentStreak),
        daysUntilMilestone: null,
        shieldCount: 0,
        activeMultiplier: XpMultiplierState.inactive(),
        recentHistory: const [],
        surpriseEligibleToday: true,
        nextReward: null,
      );
    }
  }

  // ══════════════════════════════════════════════════════════════════
  // HELPERS
  // ══════════════════════════════════════════════════════════════════

  RewardResult _toResult(
    Map<String, dynamic> r,
    RewardSource source, {
    String? description,
  }) {
    final typeName = r['type'] is String ? r['type'] as String : 'xp';
    final type = RewardType.values.firstWhere(
      (t) => t.name == typeName,
      orElse: () => RewardType.xp,
    );
    return RewardResult(
      type: type,
      xpAmount: _readInt(r['xp']),
      message: r['message'] is String ? r['message'] as String : '',
      emoji: r['emoji'] is String ? r['emoji'] as String : '🎁',
      isBonus: r['isBonus'] == true,
      description: description,
      streakDay: r['streakDay'] is num ? (r['streakDay'] as num).toInt() : null,
      shieldAmount: _readInt(r['shields']),
      multiplierAmount:
          r['multiplier'] is num ? (r['multiplier'] as num).toDouble() : null,
      badgeId: r['badgeId'] is String ? r['badgeId'] as String : null,
      rewardId: r['milestoneId'] is String
          ? r['milestoneId'] as String
          : (r['rewardId'] is String ? r['rewardId'] as String : null),
      source: source,
    );
  }

  DocumentReference<Map<String, dynamic>> _rewardsRef(String uid) =>
      _db.collection('rewards').doc(uid);

  CollectionReference<Map<String, dynamic>> _historyRef(String uid) =>
      _rewardsRef(uid).collection('history');

  /// Server day key: IST (UTC+05:30), legacy "y_m_d" format without padding.
  /// Must match RewardGateway in backend/reward_gateway_core.dart.
  String _todayKey() {
    final s = DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
    return '${s.year}_${s.month}_${s.day}';
  }

  int _readInt(dynamic raw, {int fallback = 0}) {
    if (raw is int) return raw < 0 ? 0 : raw;
    if (raw is num) {
      final v = raw.toInt();
      return v < 0 ? 0 : v;
    }
    return fallback;
  }

  double _readDouble(dynamic raw, {double fallback = 0}) {
    if (raw is double) return raw;
    if (raw is num) return raw.toDouble();
    return fallback;
  }
}