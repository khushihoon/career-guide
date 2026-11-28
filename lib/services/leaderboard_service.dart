// ══════════════════════════════════════════════════════════════════════
// lib/services/leaderboard_service.dart
// Global leaderboard, weekly rankings, and friends leaderboard.
//
// Data access only:
//   • Never awards XP
//   • Never unlocks achievements, completes quests, or touches rewards
//   • Never writes anything (see below)
//
// CHANGE IN THIS REVISION
//   Under the Phase 3 Firestore rules the leaderboard is written ONLY by the
//   trusted backend: the XP gateway and the reward gateway update
//   leaderboard/global/entries/{uid} and the weekly entry in the same
//   transaction that changes users/{uid}.totalXp. A client write would be
//   denied, and — worse — a client-supplied XP number must never become a
//   ranking. syncUserToLeaderboard() therefore keeps its signature (so no
//   caller needs to change) but is a deliberate no-op: no network call, no
//   failed write, no log noise.
//
//   Everything else (top lists, friends, rank) is unchanged: those are
//   signed-in reads, which the rules still allow.
//
// Reliability notes (unchanged):
//   • Weekly period is derived from UTC, so every user worldwide sees the
//     same week ID (matches the backend's weekly document path).
//   • Friends leaderboard safely chunks whereIn queries.
//   • Mapping is defensive against malformed numeric / string fields.
// ══════════════════════════════════════════════════════════════════════

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import '../models/quest_models.dart'; // LeaderboardEntry is here

class LeaderboardService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  /// Firestore's maximum length for a `whereIn` list. Used to chunk large
  /// friend lists into safe batches.
  static const int _whereInChunkSize = 30;

  /// Bounds for the `limit` parameter on top-N queries.
  static const int _minLimit = 1;
  static const int _maxLimit = 100;

  // ── Sync current user's XP to leaderboard ─────────────────────────
  //
  // Intentional no-op. The server owns the leaderboard (see header). The
  // parameters are kept so existing call sites compile unchanged; none of
  // them is ever sent anywhere.
  Future<void> syncUserToLeaderboard({
    required String uid,
    required String displayName,
    String? photoUrl,
    required int totalXp,
    required int level,
    required int weeklyXp,
  }) async {}

  // ── Fetch global top ───────────────────────────────────────────────
  Future<List<LeaderboardEntry>> fetchGlobalTop({
    int limit = 50,
    String? currentUid,
  }) async {
    final safeLimit = _normalizeLimit(limit);
    try {
      final snap = await _db
          .collection('leaderboard')
          .doc('global')
          .collection('entries')
          .orderBy('totalXp', descending: true)
          .limit(safeLimit)
          .get();

      return _mapEntries(snap.docs, currentUid);
    } catch (e) {
      debugPrint('LeaderboardService.fetchGlobalTop failed: $e');
      return const [];
    }
  }

  // ── Fetch weekly top ───────────────────────────────────────────────
  Future<List<LeaderboardEntry>> fetchWeeklyTop({
    int limit = 50,
    String? currentUid,
  }) async {
    final safeLimit = _normalizeLimit(limit);
    try {
      final weekId = _currentWeekIdUtc();
      final snap = await _db
          .collection('leaderboard')
          .doc('weekly_$weekId')
          .collection('entries')
          .orderBy('xp', descending: true)
          .limit(safeLimit)
          .get();

      return _mapEntries(snap.docs, currentUid);
    } catch (e) {
      debugPrint('LeaderboardService.fetchWeeklyTop failed: $e');
      return const [];
    }
  }

  // ── Fetch friends leaderboard ─────────────────────────────────────
  //
  // Friend lists larger than Firestore's whereIn limit are safely chunked
  // — no valid friend is discarded. The current user is always included.
  Future<List<LeaderboardEntry>> fetchFriendsLeaderboard({
    required String uid,
    required List<String> friendUids,
  }) async {
    if (uid.isEmpty && friendUids.isEmpty) return const [];

    final uniqueUids = <String>{};
    if (uid.isNotEmpty) uniqueUids.add(uid);
    for (final f in friendUids) {
      if (f.isNotEmpty) uniqueUids.add(f);
    }
    if (uniqueUids.isEmpty) return const [];

    final allUids = uniqueUids.toList();

    try {
      final entries = <LeaderboardEntry>[];
      for (var i = 0; i < allUids.length; i += _whereInChunkSize) {
        final chunk = allUids.sublist(
          i,
          (i + _whereInChunkSize) > allUids.length
              ? allUids.length
              : (i + _whereInChunkSize),
        );

        final snap = await _db
            .collection('leaderboard')
            .doc('global')
            .collection('entries')
            .where(FieldPath.documentId, whereIn: chunk)
            .get();

        entries.addAll(_mapEntries(snap.docs, uid));
      }

      entries.sort((a, b) => b.totalXp.compareTo(a.totalXp));
      return entries;
    } catch (e) {
      debugPrint('LeaderboardService.fetchFriendsLeaderboard failed: $e');
      return const [];
    }
  }

  // ── Current user's rank in global ─────────────────────────────────
  //
  // Competition-style ranking: number of users with strictly greater XP
  // plus one. Ties share the same rank. Uses a bounded count query, never
  // downloads the full list. `uid` is preserved for backward compatibility.
  Future<int> getCurrentUserRank(String uid, int userXp) async {
    final safeXp = userXp < 0 ? 0 : userXp;
    try {
      final snap = await _db
          .collection('leaderboard')
          .doc('global')
          .collection('entries')
          .where('totalXp', isGreaterThan: safeXp)
          .count()
          .get();
      return (snap.count ?? 0) + 1;
    } catch (e) {
      debugPrint('LeaderboardService.getCurrentUserRank failed: $e');
      return 0;
    }
  }

  // ── Helpers ───────────────────────────────────────────────────────

  /// Maps Firestore documents to [LeaderboardEntry] defensively. Bad
  /// numeric values fall back to safe defaults; never invents user info.
  List<LeaderboardEntry> _mapEntries(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
    String? currentUid,
  ) {
    return docs.asMap().entries.map((e) {
      final rank = e.key + 1;
      final doc = e.value;
      final data = doc.data();

      final rawName = data['displayName'];
      final displayName =
          (rawName is String && rawName.isNotEmpty) ? rawName : 'Learner';

      final rawPhoto = data['photoUrl'];
      final photoUrl =
          (rawPhoto is String && rawPhoto.isNotEmpty) ? rawPhoto : null;

      final totalXp = _readInt(data['totalXp']);
      final level = _readInt(data['level'], fallback: 1, minimum: 1);
      final weeklyXp = _readInt(
        data['weeklyXp'] ?? data['xp'],
      );

      return LeaderboardEntry(
        uid: doc.id,
        displayName: displayName,
        photoUrl: photoUrl,
        totalXp: totalXp,
        level: level,
        rank: rank,
        weeklyXp: weeklyXp,
        isCurrentUser: doc.id == currentUid,
      );
    }).toList();
  }

  /// Defensive int reader. Accepts int / num / numeric String; anything
  /// else falls back to a safe default.
  int _readInt(
    dynamic raw, {
    int fallback = 0,
    int minimum = 0,
  }) {
    int value;
    if (raw is int) {
      value = raw;
    } else if (raw is num) {
      value = raw.toInt();
    } else if (raw is String) {
      value = int.tryParse(raw) ?? fallback;
    } else {
      value = fallback;
    }
    return value < minimum ? minimum : value;
  }

  /// Clamps the query limit into a safe, sensible range.
  int _normalizeLimit(int requested) {
    if (requested < _minLimit) return _minLimit;
    if (requested > _maxLimit) return _maxLimit;
    return requested;
  }

  /// Week identifier derived from a consistent UTC Monday. Same
  /// `YYYY_M_D` shape as the backend's weekly document path.
  String _currentWeekIdUtc() {
    final nowUtc = DateTime.now().toUtc();
    final mondayUtc = DateTime.utc(
      nowUtc.year,
      nowUtc.month,
      nowUtc.day,
    ).subtract(Duration(days: nowUtc.weekday - 1));
    return '${mondayUtc.year}_${mondayUtc.month}_${mondayUtc.day}';
  }
}