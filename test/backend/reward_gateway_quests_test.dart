// test/backend/reward_gateway_quests_test.dart
//
// Unit tests for the quest + achievement part of backend/reward_gateway_core.dart
// with an in-memory XpStore (same semantics as the REST store: staged writes
// are applied only when the transaction body returns).
//
//   flutter test test/backend/reward_gateway_quests_test.dart

import 'package:flutter_test/flutter_test.dart';

import '../../backend/reward_gateway_core.dart';
import '../../backend/xp_gateway_core.dart'
    show GatewayRejection, Json, XpStore, XpTx;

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
    // Same rule as the real FirestoreRestStore: no reads after a write.
    if (_ops.isNotEmpty) {
      throw StateError('Reads must happen before the first write.');
    }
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

// 06:00 UTC = 11:30 IST on Thursday 2026-11-19 (ISO week 47).
DateTime _now = DateTime.utc(2026, 11, 19, 6, 0);
const String _dayKey = '2026_11_19';
const String _yesterday = '2026_11_18';

RewardGateway _gateway(MemStore s) =>
    RewardGateway(store: s, clock: () => _now);

String _questId(List<dynamic> quests, String prefix) {
  for (final q in quests) {
    final id = (q as Map)['id'] as String;
    if (id.startsWith(prefix)) return id;
  }
  throw StateError('no quest with prefix $prefix');
}

Map<dynamic, dynamic> _quest(List<dynamic> quests, String prefix) =>
    quests.firstWhere((q) => ((q as Map)['id'] as String).startsWith(prefix))
        as Map;

void main() {
  setUp(() => _now = DateTime.utc(2026, 11, 19, 6, 0));

  group('quests: sync', () {
    test('creates the 7 period quests with the legacy ids and 0 progress',
        () async {
      final s = MemStore();
      final r = await _gateway(s).syncQuests('u1');
      final quests = r['quests'] as List;
      expect(quests.length, 7);
      expect(_questId(quests, 'daily_goals_3_'), 'daily_goals_3_20261119');
      expect(_questId(quests, 'daily_checkin_'), 'daily_checkin_20261119');
      expect(_questId(quests, 'weekly_goals_15_'), 'weekly_goals_15_2026W47');
      expect(_questId(quests, 'monthly_goals_50_'), 'monthly_goals_50_2026M11');
      for (final q in quests) {
        expect((q as Map)['progressCurrent'], 0);
        expect(q['status'], 'active');
        expect(q['rewardClaimed'], false);
      }
      expect(s.docs['quests/u1']!['daily'], isA<List>());
    });

    test('progress comes from verified counters / check-in / streak', () async {
      final s = MemStore();
      s.docs['rewards/u1/counters/day_$_dayKey'] = <String, dynamic>{'goals': 2};
      s.docs['rewards/u1/counters/week_2026_11_16'] = <String, dynamic>{'goals': 9};
      s.docs['rewards/u1/counters/month_2026_11'] = <String, dynamic>{'goals': 20};
      s.docs['rewards/u1'] = <String, dynamic>{
        'lastCheckInOn': _dayKey,
        'streakDays': 6,
        'lastActiveDay': _yesterday,
      };
      final quests = (await _gateway(s).syncQuests('u1'))['quests'] as List;
      expect(_quest(quests, 'daily_goals_3_')['progressCurrent'], 2);
      expect(_quest(quests, 'daily_goals_3_')['status'], 'active');
      expect(_quest(quests, 'daily_checkin_')['status'], 'completed');
      expect(_quest(quests, 'daily_streak_')['status'], 'completed');
      expect(_quest(quests, 'weekly_goals_15_')['progressCurrent'], 9);
      expect(_quest(quests, 'weekly_streak_5_')['status'], 'completed');
      expect(_quest(quests, 'monthly_goals_50_')['progressCurrent'], 20);
      expect(_quest(quests, 'monthly_streak_20_')['progressCurrent'], 6);
    });

    test('completed stays completed even if the streak later lapses',
        () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 6,
        'lastActiveDay': _yesterday,
      };
      final g = _gateway(s);
      var quests = (await g.syncQuests('u1'))['quests'] as List;
      expect(_quest(quests, 'weekly_streak_5_')['status'], 'completed');

      s.docs['rewards/u1']!['lastActiveDay'] = '2026_11_01'; // streak lapsed
      quests = (await g.syncQuests('u1'))['quests'] as List;
      expect(_quest(quests, 'weekly_streak_5_')['status'], 'completed');
      expect(_quest(quests, 'weekly_streak_5_')['progressCurrent'], 5);
    });
  });

  group('quests: claim', () {
    test('awards the XP once, then reports alreadyClaimed', () async {
      final s = MemStore();
      s.docs['rewards/u1/counters/day_$_dayKey'] = <String, dynamic>{'goals': 3};
      final g = _gateway(s);

      final a = await g.claimQuest('u1', 'daily_goals_3_20261119');
      expect(a['status'], 'awarded');
      expect(a['xp'], 60);
      expect(s.docs['users/u1']!['totalXp'], 60);
      expect(s.docs['quests/u1']!['claimedQuestIds'],
          <String>['daily_goals_3_20261119']);
      expect(s.docs['leaderboard/global/entries/u1']!['totalXp'], 60);

      final b = await g.claimQuest('u1', 'daily_goals_3_20261119');
      expect(b['status'], 'alreadyClaimed');
      expect(s.docs['users/u1']!['totalXp'], 60);
    });

    test('an unfinished quest cannot be claimed', () async {
      final s = MemStore();
      s.docs['rewards/u1/counters/day_$_dayKey'] = <String, dynamic>{'goals': 2};
      final r = await _gateway(s).claimQuest('u1', 'daily_goals_3_20261119');
      expect(r['status'], 'notCompleted');
      expect(s.docs['users/u1'], isNull);
    });

    test('a forged completed entry in the client payload is irrelevant',
        () async {
      // The server never reads a client Quest object, only the id.
      final s = MemStore();
      final r = await _gateway(s).claimQuest('u1', 'monthly_goals_50_2026M11');
      expect(r['status'], 'notCompleted');
    });

    test('unknown id -> notFound; a stored previous-period id -> expired',
        () async {
      final s = MemStore();
      final g = _gateway(s);
      expect((await g.claimQuest('u1', 'nope'))['status'], 'notFound');

      s.docs['quests/u1'] = <String, dynamic>{
        'daily': <dynamic>[
          <String, dynamic>{
            'id': 'daily_goals_3_20261118',
            'status': 'completed',
          },
        ],
      };
      expect((await g.claimQuest('u1', 'daily_goals_3_20261118'))['status'],
          'expired');
    });

    test('check-in quest completes only after a real check-in', () async {
      final s = MemStore();
      final g = _gateway(s);
      expect((await g.claimQuest('u1', 'daily_checkin_20261119'))['status'],
          'notCompleted');
      await g.checkIn('u1');
      final r = await g.claimQuest('u1', 'daily_checkin_20261119');
      expect(r['status'], 'awarded');
      expect(s.docs['users/u1']!['totalXp'], 30); // 10 check-in + 20 quest
    });

    test('rejects a missing quest id', () async {
      expect(
        () => _gateway(MemStore()).claimQuest('u1', ''),
        throwsA(isA<GatewayRejection>()),
      );
    });
  });

  group('achievements', () {
    test('nothing unlocks for a brand-new user', () async {
      final s = MemStore();
      final r = await _gateway(s).checkAchievements('u1');
      expect(r['unlocked'], isEmpty);
      expect(s.docs['achievements/u1']!['inProgress'], isA<List>());
      expect(s.docs['users/u1'], isNull);
    });

    test('first_goal unlocks from the SERVER goal total and pays once',
        () async {
      final s = MemStore();
      s.docs['users/u1'] = <String, dynamic>{'totalGoalsCompleted': 1};
      final g = _gateway(s);

      final a = await g.checkAchievements('u1');
      final ids = (a['unlocked'] as List).map((e) => (e as Map)['id']).toList();
      expect(ids, <String>['first_goal']);
      expect(s.docs['users/u1']!['totalXp'], 25);

      final b = await g.checkAchievements('u1');
      expect(b['unlocked'], isEmpty);
      expect(s.docs['users/u1']!['totalXp'], 25);
      expect((s.docs['achievements/u1']!['unlocked'] as List).length, 1);
    });

    test('several unlocks are paid together, unlock times are preserved',
        () async {
      final s = MemStore();
      s.docs['users/u1'] = <String, dynamic>{'totalGoalsCompleted': 25};
      final g = _gateway(s);
      final a = await g.checkAchievements('u1');
      final ids = (a['unlocked'] as List).map((e) => (e as Map)['id']).toSet();
      expect(ids, <String>{'first_goal', 'goals_5', 'goals_25'});
      expect(s.docs['users/u1']!['totalXp'], 25 + 25 + 75);

      final firstTime =
          ((s.docs['achievements/u1']!['unlocked'] as List).first as Map)['unlockedAt'];
      _now = _now.add(const Duration(hours: 3));
      await g.checkAchievements('u1');
      final again =
          ((s.docs['achievements/u1']!['unlocked'] as List).first as Map)['unlockedAt'];
      expect(again, firstTime);
    });

    test('streak achievements use the best server streak', () async {
      final s = MemStore();
      s.docs['rewards/u1'] = <String, dynamic>{
        'streakDays': 1,
        'lastActiveDay': _dayKey,
        'longestStreak': 7,
      };
      final a = await _gateway(s).checkAchievements('u1');
      final ids = (a['unlocked'] as List).map((e) => (e as Map)['id']).toSet();
      expect(ids, <String>{'three_day_streak', 'week_streak'});
    });

    test('level achievements use server XP', () async {
      final s = MemStore();
      s.docs['users/u1'] = <String, dynamic>{'totalXp': 2000}; // level 5
      final a = await _gateway(s).checkAchievements('u1');
      final ids = (a['unlocked'] as List).map((e) => (e as Map)['id']).toSet();
      expect(ids.contains('level_5'), true);
      expect(ids.contains('level_10'), false);
    });

    test('profile / roadmap unlock from the existence of the user\'s docs',
        () async {
      final s = MemStore();
      s.docs['users/u1/copilot/career_context'] = <String, dynamic>{
        'careerId': 'software_engineer',
      };
      s.docs['users/u1/copilot/skill_profile_software_engineer'] =
          <String, dynamic>{'uid': 'u1'};
      s.docs['users/u1/copilot/roadmap_software_engineer'] =
          <String, dynamic>{'uid': 'u1'};
      final a = await _gateway(s).checkAchievements('u1');
      final ids = (a['unlocked'] as List).map((e) => (e as Map)['id']).toSet();
      expect(ids, <String>{'profile_complete', 'roadmap_started'});
    });

    test('rejects an invalid uid', () async {
      expect(
        () => _gateway(MemStore()).checkAchievements('a/b'),
        throwsA(isA<GatewayRejection>()),
      );
    });
  });
}