// ══════════════════════════════════════════════════════════════════════
// lib/services/achievement_service.dart
//
// Career Journey Achievement Engine — SERVER-AUTHORITATIVE client.
//
// WHAT CHANGED
//   Under the Phase 3 Firestore rules the client can no longer write
//   achievements/{uid} or users/{uid}.totalXp. Unlock rules and the bonus
//   payout now run on the trusted reward gateway (/achievements/check),
//   which evaluates every achievement from SERVER-owned signals (verified
//   goal total, server XP/level, server streak) inside one transaction and
//   pays each unlock exactly once.
//
// PUBLIC API (unchanged — byte-compatible with the previous version)
//   fetchUserAchievements(String uid)            -> Future<List<Achievement>>
//   checkAndUnlock({uid, state, totalGoalsCompleted, currentLevel})
//                                                -> Future<List<Achievement>>
//
// BEHAVIOUR NOTES
//   * `state`, `totalGoalsCompleted` and `currentLevel` are accepted for
//     source compatibility and IGNORED: a client-reported count can no
//     longer unlock anything. The server uses its own numbers.
//   * checkAndUnlock() returns only achievements the SERVER reports as newly
//     unlocked by this call (so the "unlocked" celebration is always real).
//     On any failure it returns an empty list — never a false unlock.
//   * fetchUserAchievements() is unchanged: it reads the owner-readable
//     achievements/{uid} document and merges it with the local catalog.
// ══════════════════════════════════════════════════════════════════════

import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/achievement_models.dart';
import '../models/copilot_models.dart';
import 'reward_gateway_client.dart';

class AchievementService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  // ── Fetch user's unlocked + in-progress achievements ───────────────
  Future<List<Achievement>> fetchUserAchievements(String uid) async {
    try {
      final doc = await _db.collection('achievements').doc(uid).get();
      if (!doc.exists) return _allWithProgress({}, {});

      final data = doc.data()!;
      final unlockedMap = _parseUnlocked(data['unlocked']);
      final progressMap = _parseInProgress(data['inProgress']);

      return _allWithProgress(unlockedMap, progressMap);
    } catch (_) {
      return AchievementCatalog.all;
    }
  }

  /// Defensive parse of the `unlocked` array. Skips malformed entries
  /// individually so one bad record cannot break the whole fetch.
  Map<String, DateTime> _parseUnlocked(dynamic raw) {
    final result = <String, DateTime>{};
    if (raw is! List) return result;
    for (final entry in raw) {
      if (entry is! Map) continue;
      final id = entry['id'];
      final at = entry['unlockedAt'];
      if (id is! String || id.isEmpty) continue;
      DateTime? when;
      if (at is int) {
        when = DateTime.fromMillisecondsSinceEpoch(at);
      } else if (at is num) {
        when = DateTime.fromMillisecondsSinceEpoch(at.toInt());
      }
      if (when == null) continue;
      // Keep the EARLIEST unlock time if a duplicate id somehow exists.
      final existing = result[id];
      if (existing == null || when.isBefore(existing)) {
        result[id] = when;
      }
    }
    return result;
  }

  /// Defensive parse of the `inProgress` array.
  Map<String, int> _parseInProgress(dynamic raw) {
    final result = <String, int>{};
    if (raw is! List) return result;
    for (final entry in raw) {
      if (entry is! Map) continue;
      final id = entry['id'];
      final current = entry['progressCurrent'];
      if (id is! String || id.isEmpty) continue;
      int value;
      if (current is int) {
        value = current;
      } else if (current is num) {
        value = current.toInt();
      } else {
        continue;
      }
      if (value < 0) value = 0;
      result[id] = value;
    }
    return result;
  }

  List<Achievement> _allWithProgress(
    Map<String, DateTime> unlockedMap,
    Map<String, int> progressMap,
  ) {
    return AchievementCatalog.all.map((a) {
      final unlockedAt = unlockedMap[a.id];
      final current = progressMap[a.id] ?? 0;
      final target = a.progressTarget;
      return Achievement(
        id: a.id,
        title: a.title,
        description: a.description,
        icon: a.icon,
        rarity: a.rarity,
        xpBonus: a.xpBonus,
        unlockedAt: unlockedAt,
        progressTarget: target,
        progressCurrent: unlockedAt != null ? target : current,
        progress: unlockedAt != null
            ? 1.0
            : target <= 0
                ? 0.0
                : (current / target).clamp(0.0, 1.0),
      );
    }).toList();
  }

  // ── Check all conditions after a state change ──────────────────────
  /// Asks the server to evaluate every achievement and returns the ones it
  /// newly unlocked in this call. The arguments are ignored (see header).
  Future<List<Achievement>> checkAndUnlock({
    required String uid,
    required CopilotState state,
    required int totalGoalsCompleted,
    required int currentLevel,
  }) async {
    try {
      final r = await RewardGatewayClient.checkAchievements();
      final raw = r['unlocked'];
      if (raw is! List) return const <Achievement>[];

      final unlocked = <Achievement>[];
      for (final entry in raw) {
        if (entry is! Map) continue;
        final id = entry['id'];
        if (id is! String) continue;
        final catalogItem = AchievementCatalog.findById(id);
        if (catalogItem == null) continue; // unknown id: never invent one
        unlocked.add(Achievement(
          id: catalogItem.id,
          title: catalogItem.title,
          description: catalogItem.description,
          icon: catalogItem.icon,
          rarity: catalogItem.rarity,
          xpBonus: catalogItem.xpBonus,
          unlockedAt: DateTime.now(),
          progress: 1.0,
          progressTarget: catalogItem.progressTarget,
          progressCurrent: catalogItem.progressTarget,
        ));
      }
      return unlocked;
    } catch (_) {
      // No server confirmation → no unlock is reported.
      return const <Achievement>[];
    }
  }
}