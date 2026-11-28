// test/backend/reward_gateway_core_test.dart
//
// Unit tests for backend/reward_gateway_core.dart using an in-memory XpStore.
// Run from the repository root:
//   flutter test test/backend/reward_gateway_core_test.dart
//
// The in-memory store applies staged writes only when the transaction body
// returns, and its create() fails when the document already exists — the
// same semantics as backend/firestore_rest_store.dart.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import '../../backend/reward_gateway_core.dart';
import '../../backend/xp_gateway_core.dart'
    show GatewayRejection, Json, XpStore, XpTx;
import '../../lib/services/safe_doc_id.dart';

// ── in-memory store ───────────────────────────────────────────────────

class MemStore implements XpStore {
  final Map<String, Json> docs = <String, Json>{};

  @override
  Future<T> runTransaction<T>(Future<T> Function(XpTx tx) body) async {
    final tx = _MemTx(docs);
    final result = await body(tx);
    tx.commit();
    return result;
  }
}

class _MemTx implements XpTx {
  _MemTx(this.docs);
  final Map<String, Json> docs;
  final List<void Function()> _ops = <void Function()>[];

  @override
  Future<Json?> get(String path) async {
    final d = docs[path];
    return d == null ? null : Map<String, dynamic>.from(d);
  }

  @override
  void create(String path, Json data) {
    _ops.add(() {
      if (docs.containsKey(path)) throw StateError('exists: $path');
      docs[path] = Map<String, dynamic>.from(data);
    });
  }

  @override
  void merge(String path, Json data) {
    _ops.add(() {
      docs.putIfAbsent(path, () => <String, dynamic>{}).addAll(data);
    });
  }

  @override
  void increment(String path, Map<String, num> deltas) {
    _ops.add(() {
      final d = docs.putIfAbsent(path, () => <String, dynamic>{});
      deltas.forEach((k, v) {
        d[k] = ((d[k] as num?) ?? 0) + v;
      });
    });
  }

  @override
  void arrayUnion(String path, String field, List<String> values) {
    _ops.add(() {
      final d = docs.putIfAbsent(path, () => <String, dynamic>{});
      final list = List<String>.from((d[field] as List?) ?? const <String>[]);
      for (final v in values) {
        if (!list.contains(v)) list.add(v);
      }
      d[field] = list;
    });
  }

  void commit() {
    for (final op in _ops) {
      op();
    }
  }
}

/// Deterministic Random: every nextInt(max) returns [value].
class _FixedRandom implements math.Random {
  _FixedRandom(this.value);
  final int value;
  @override
  int nextInt(int max) => value;
  @override
  double nextDouble() => 0.0;
  @override
  bool nextBool() => false;
}

// ── helpers ───────────────────────────────────────────────────────────

// 06:00 UTC = 11:30 IST on 2026-11-19 → reward day "2026_11_19".
final DateTime _now = DateTime.utc(2026, 11, 19, 6, 0);
const String _today = '2026_11_19';
const String _yesterday = '2026_11_18';

String _eventPath(String uid, String careerId, String goalId) =>
    'users/$uid/copilot_goal_events/'
    '${safeDocId(careerId)}__goal_${safeDocId(goalId)}';

void _seedGoalEvent(MemStore s, String uid, String goalId, String date) {
  s.docs[_eventPath(uid, 'software_engineer', goalId)] = <String, dynamic>{
    'eventType': 'goal',
    'metadata': <String, dynamic>{'goalId': goalId, 'date': date},
  };
}

RewardGateway _gateway(MemStore s, {int rng = 99}) =>
    RewardGateway(store: s, clock: () => _now, random: _FixedRandom(rng));

const GoalProofRequest _proof1 = GoalProofRequest(
  careerId: 'software_engineer',
  goalId: 'software_engineer_se_f_01_2026-11-19_0',
);
const GoalProofRequest _proof2 = GoalProofRequest(
  careerId: 'software_engineer',
  goalId: 'software_engineer_se_f_02_2026-11-19_1',
);

void main() {
  group('daily box', () {
    test('awards 20 XP once per day and updates XP + leaderboard', () async {
      final s = MemStore();
      final g = _gateway(s);

      final r1 = await g.claimDailyBox('u1');
      expect(r1.awarded, true);
      expect(r1.xp, 20);
      expect(s.docs['users/u1']!['totalXp'], 20);
      expect(s.docs['rewards/u1']!['dailyBoxClaimedOn'], _today);
      expect(s.docs['leaderboard/global/entries/u1']!['totalXp'], 20);
      expect(s.docs['rewards/u1/history/dailybox_$_today'], isNotNull);

      final r2 = await g.claimDailyBox('u1');
      expect(r2.awarded, false);
      expect(r2.reason, 'already_claimed');
      expect(s.docs['users/u1']!['totalXp'], 20);
    });

    test('tier comes from the SERVER streak (7 days -> 60 XP)', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 7,
        'lastActiveDay': _yesterday,
      };
      final r = await _gateway(s).claimDailyBox('u1');
      expect(r.xp, 60);
      expect(r.streak, 7);
    });

    test('a lapsed streak falls back to the base tier', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 40,
        'lastActiveDay': '2026_11_10',
      };
      final r = await _gateway(s).claimDailyBox('u1');
      expect(r.xp, 20);
    });

    test('rejects an invalid uid', () async {
      final s = MemStore();
      expect(
        () => _gateway(s).claimDailyBox(' bad/uid'),
        throwsA(isA<GatewayRejection>()),
      );
    });
  });

  group('check-in', () {
    test('awards 10 XP once per day', () async {
      final s = MemStore();
      final g = _gateway(s);
      final r1 = await g.checkIn('u1');
      expect(r1.awarded, true);
      expect(r1.xp, 10);
      final r2 = await g.checkIn('u1');
      expect(r2.awarded, false);
      expect(s.docs['users/u1']!['totalXp'], 10);
    });
  });

  group('activity / streak', () {
    test('first goal starts the streak and counts the goal', () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final r = await _gateway(s).recordActivity('u1', _proof1);
      expect(r.reason, 'streak_updated');
      expect(r.streak, 1);
      expect(s.docs['rewards/u1']!['streakDays'], 1);
      expect(s.docs['rewards/u1']!['lastActiveDay'], _today);
      expect(s.docs['users/u1']!['dailyStreak'], 1);
      expect(s.docs['rewards/u1/counters/day_$_today']!['goals'], 1);
    });

    test('the same goal is counted only once', () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final g = _gateway(s);
      await g.recordActivity('u1', _proof1);
      final r = await g.recordActivity('u1', _proof1);
      expect(r.reason, 'already_counted');
      expect(s.docs['rewards/u1/counters/day_$_today']!['goals'], 1);
    });

    test('a second goal on the same day counts but does not add a streak day',
        () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      _seedGoalEvent(s, 'u1', _proof2.goalId, '2026-11-19');
      final g = _gateway(s);
      await g.recordActivity('u1', _proof1);
      final r = await g.recordActivity('u1', _proof2);
      expect(r.reason, 'goal_counted');
      expect(r.streak, 1);
      expect(s.docs['rewards/u1/counters/day_$_today']!['goals'], 2);
    });

    test('consecutive day extends the streak', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 5,
        'lastActiveDay': _yesterday,
      };
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final r = await _gateway(s).recordActivity('u1', _proof1);
      expect(r.streak, 6);
      expect(s.docs['rewards/u1']!['longestStreak'], 6);
    });

    test('one missed day is covered by a shield', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 5,
        'lastActiveDay': '2026_11_17',
        'streakShieldCount': 1,
      };
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final r = await _gateway(s).recordActivity('u1', _proof1);
      expect(r.streak, 6);
      expect(s.docs['rewards/u1']!['streakShieldCount'], 0);
      expect(s.docs['rewards/u1/history/shield_$_today'], isNotNull);
    });

    test('a longer gap (or no shield) resets the streak to 1', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 9,
        'lastActiveDay': '2026_11_17',
      };
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final r = await _gateway(s).recordActivity('u1', _proof1);
      expect(r.streak, 1);
    });

    test('rejects a goal that was not completed on the server', () async {
      final s = MemStore();
      expect(
        () => _gateway(s).recordActivity('u1', _proof1),
        throwsA(isA<GatewayRejection>()),
      );
    });

    test('rejects an old goal event', () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-01');
      expect(
        () => _gateway(s).recordActivity('u1', _proof1),
        throwsA(isA<GatewayRejection>()),
      );
    });
  });

  group('milestones', () {
    test('claims the lowest reached milestone once, then the next', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 7,
        'lastActiveDay': _yesterday,
      };
      final g = _gateway(s);

      final a = await g.claimMilestone('u1');
      expect(a.milestoneId, 'streak_3');
      expect(a.xp, 15);

      final b = await g.claimMilestone('u1');
      expect(b.milestoneId, 'streak_7');
      expect(b.xp, 50);
      expect(b.shields, 1);
      expect(s.docs['rewards/u1']!['streakShieldCount'], 1);

      final c = await g.claimMilestone('u1');
      expect(c.awarded, false);
      expect(c.reason, 'no_milestone_available');

      expect(s.docs['users/u1']!['totalXp'], 65);
      expect(
        s.docs['rewards/u1']!['claimedMilestoneIds'],
        <String>['streak_3', 'streak_7'],
      );
    });

    test('nothing is claimable without a streak', () async {
      final s = MemStore();
      final r = await _gateway(s).claimMilestone('u1');
      expect(r.awarded, false);
    });
  });

  group('surprise roll', () {
    test('needs a goal that exists on the server', () async {
      final s = MemStore();
      expect(
        () => _gateway(s, rng: 0).rollSurprise('u1', _proof1),
        throwsA(isA<GatewayRejection>()),
      );
    });

    test('awards 50 XP when the server roll wins, once per day', () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      _seedGoalEvent(s, 'u1', _proof2.goalId, '2026-11-19');
      final g = _gateway(s, rng: 0); // gate passes, XP variant

      final r1 = await g.rollSurprise('u1', _proof1);
      expect(r1.awarded, true);
      expect(r1.xp, 50);
      expect(s.docs['users/u1']!['totalXp'], 50);

      // same goal again -> already rolled
      final r2 = await g.rollSurprise('u1', _proof1);
      expect(r2.reason, 'already_rolled');

      // another goal the same day -> daily cap
      final r3 = await g.rollSurprise('u1', _proof2);
      expect(r3.awarded, false);
      expect(r3.reason, 'already_rewarded_today');
      expect(s.docs['users/u1']!['totalXp'], 50);
    });

    test('a losing roll awards nothing and still uses up the goal', () async {
      final s = MemStore();
      _seedGoalEvent(s, 'u1', _proof1.goalId, '2026-11-19');
      final g = _gateway(s, rng: 99); // gate fails
      final r1 = await g.rollSurprise('u1', _proof1);
      expect(r1.awarded, false);
      expect(r1.reason, 'no_reward');
      final r2 = await g.rollSurprise('u1', _proof1);
      expect(r2.reason, 'already_rolled');
      expect(s.docs['users/u1'], isNull);
    });
  });
}