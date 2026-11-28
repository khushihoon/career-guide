// test/services/xp_gateway_course_client_test.dart
//
// Tests the pure helpers of lib/services/xp_gateway_course_client.dart.
// No Firebase and no network are used.
//
//   flutter test test/services/xp_gateway_course_client_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../lib/services/xp_gateway_course_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseEventId', () {
    test('quiz hit and miss map to the same question key', () {
      final hit = XpGatewayCourseClient.parseEventId(
          'quiz:software_engineer_level1_lesson3:2')!;
      final miss = XpGatewayCourseClient.parseEventId(
          'quiz_miss:software_engineer_level1_lesson3:2')!;
      expect(hit.kind, 'quiz');
      expect(hit.courseId, 'software_engineer_level1_lesson3');
      expect(hit.index, 2);
      expect(hit.isMiss, false);
      expect(miss.kind, 'quiz');
      expect(miss.isMiss, true);
      expect(hit.selectionKey, miss.selectionKey);
    });

    test('challenge hit and miss', () {
      final hit =
          XpGatewayCourseClient.parseEventId('challenge:ai_engineer_level2:0')!;
      final miss = XpGatewayCourseClient.parseEventId(
          'challenge_miss:ai_engineer_level2:1')!;
      expect(hit.kind, 'challenge');
      expect(hit.index, 0);
      expect(miss.kind, 'challenge');
      expect(miss.index, 1);
      expect(miss.isMiss, true);
    });

    test('project has no index', () {
      final p = XpGatewayCourseClient.parseEventId(
          'project:data_scientist_level4')!;
      expect(p.kind, 'project');
      expect(p.courseId, 'data_scientist_level4');
      expect(p.index, isNull);
    });

    test('other event ids are not course events', () {
      expect(XpGatewayCourseClient.parseEventId('lesson:course:x'), isNull);
      expect(XpGatewayCourseClient.parseEventId('goal:abc'), isNull);
      expect(XpGatewayCourseClient.parseEventId('quiz:nocolonindex'), isNull);
      expect(XpGatewayCourseClient.parseEventId('quiz:c:abc'), isNull);
      expect(XpGatewayCourseClient.parseEventId(''), isNull);
    });
  });

  group('isPermanentRejection', () {
    test('permanent: bad request, unprocessable, project XP disabled', () {
      expect(XpGatewayCourseClient.isPermanentRejection(400, 'bad_kind'), true);
      expect(XpGatewayCourseClient.isPermanentRejection(422, 'unknown_course'),
          true);
      expect(XpGatewayCourseClient.isPermanentRejection(403, 'project_xp_disabled'),
          true);
    });

    test('transient: auth, prerequisites, rate limit, server errors', () {
      expect(XpGatewayCourseClient.isPermanentRejection(401, null), false);
      expect(XpGatewayCourseClient.isPermanentRejection(403, 'other'), false);
      expect(XpGatewayCourseClient.isPermanentRejection(409, 'prerequisites_missing'),
          false);
      expect(XpGatewayCourseClient.isPermanentRejection(429, null), false);
      expect(XpGatewayCourseClient.isPermanentRejection(500, null), false);
      expect(XpGatewayCourseClient.isPermanentRejection(503, null), false);
    });
  });

  group('answer selection hand-over', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      XpGatewayCourseClient.clearMemoryForTest();
    });

    test('a miss and a later hit for the same question share the answer slot',
        () async {
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz_miss:c1:2', selectedIndex: 1);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:2'), 1);
    });

    test('survives an app restart (memory cleared, prefs kept)', () async {
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'challenge:c1:0', selectedIndex: 3);
      XpGatewayCourseClient.clearMemoryForTest();
      expect(await XpGatewayCourseClient.selectionFor('challenge:c1:0'), 3);
    });

    test('out-of-range answers and project events are ignored', () async {
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz:c1:0', selectedIndex: 4);
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz:c1:1', selectedIndex: -1);
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz:c1:2', selectedIndex: null);
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'project:c1', selectedIndex: 1);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:0'), isNull);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:1'), isNull);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:2'), isNull);
      expect(await XpGatewayCourseClient.selectionFor('project:c1'), isNull);
    });

    test('different questions never share a slot', () async {
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz:c1:0', selectedIndex: 0);
      await XpGatewayCourseClient.rememberSelection(
          eventId: 'quiz:c1:1', selectedIndex: 2);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:0'), 0);
      expect(await XpGatewayCourseClient.selectionFor('quiz:c1:1'), 2);
      expect(await XpGatewayCourseClient.selectionFor('challenge:c1:0'), isNull);
    });
  });
}