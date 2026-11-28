// lib/services/xp_gateway_course_client.dart
//
// Client adapter for the server-authoritative COURSE XP endpoint
// (Phase 3 XP gateway: POST /xp/course-event).
//
// WHY THIS EXISTS
//   Under the Phase 3 Firestore rules a client can no longer write XP,
//   quiz/challenge evidence or the career XP mirror. The trusted backend
//   validates the learner's answer against ITS OWN curriculum and, in one
//   transaction, writes the evidence event, the XP and the leaderboard.
//   This client only asks the server to do that.
//
// WHAT IT SENDS (and what it never sends)
//   {careerId, courseId, kind: quiz|challenge|project, index, selectedIndex}
//   It NEVER sends an XP amount, a "correct" flag or a UID. Correctness and
//   XP are decided by the server from the selected option.
//
// HOW IT FITS THE EXISTING CODE (no architecture change)
//   CourseEngineScreen → CopilotController.recordCourseEvent
//     → CopilotFirestoreService.recordCourseEvent → THIS client.
//   The service keeps its signature and its "Future<bool>: true only when
//   THIS call newly recorded the event" contract. The screen already
//   knows the selected option; it hands it over with rememberSelection()
//   just before the existing persist call. The selection is also stored in
//   SharedPreferences so the screen's offline pending-queue retry can still
//   submit the same answer later.
//
// FAILURE POLICY (so a learner is never stuck, and never gets fake XP)
//   * Transient problems (offline, 401/App Check, 409 prerequisites,
//     429, 5xx, bad response) THROW → the existing screen queues the event
//     and retries later.
//   * Permanent rejections (400, 422 unknown course / index, 403
//     project_xp_disabled) return null → no XP is recorded, the lesson can
//     continue. Nothing is faked.
//   * No backend configured → returns null (lessons work, XP does not).

import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/courses/course_generator_config.dart';
import 'backend_auth_headers.dart';

class XpGatewayCourseResult {
  const XpGatewayCourseResult({
    required this.awarded,
    required this.xp,
    required this.eventId,
    this.totalXp,
    this.reason,
  });

  /// True only when THIS request created the outcome event on the server.
  final bool awarded;
  final int xp;
  final String eventId;
  final int? totalXp;
  final String? reason;
}

class XpGatewayCourseException implements Exception {
  const XpGatewayCourseException(this.message, {this.statusCode, this.code});

  final String message;
  final int? statusCode;
  final String? code;

  @override
  String toString() => message;
}

/// A course event id split into the fields the gateway expects.
class ParsedCourseEventId {
  const ParsedCourseEventId({
    required this.kind,
    required this.courseId,
    required this.isMiss,
    this.index,
  });

  /// 'quiz' | 'challenge' | 'project'
  final String kind;
  final String courseId;

  /// Question index (quiz / challenge only).
  final int? index;

  /// True for the "*_miss:" weakness-evidence ids written by the screen.
  final bool isMiss;

  /// Same question → same key, whether the id was a hit or a miss.
  String get selectionKey => '$kind:$courseId:${index ?? 0}';
}

class XpGatewayCourseClient {
  XpGatewayCourseClient._();

  static http.Client _httpClient = http.Client();

  @visibleForTesting
  static set httpClient(http.Client client) => _httpClient = client;

  @visibleForTesting
  static String? backendBaseUrlOverride;

  static const Duration _requestTimeout = Duration(seconds: 20);
  static const String _prefsPrefix = 'xp_sel_';

  static final Map<String, int> _selections = <String, int>{};
  static bool _warnedUnconfigured = false;

  static final RegExp _questionId =
      RegExp(r'^(quiz|quiz_miss|challenge|challenge_miss):(.+):(\d{1,3})$');
  static final RegExp _projectId = RegExp(r'^project:(.+)$');

  // ── Configuration ─────────────────────────────────────────────────

  static String get _baseUrl {
    var value =
        (backendBaseUrlOverride ?? CourseGeneratorConfig.backendBaseUrl).trim();
    while (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  static bool _isLocalHost(String host) =>
      host == 'localhost' || host == '127.0.0.1' || host == '10.0.2.2';

  /// True when a usable, SECURE backend URL is configured (https, or plain
  /// http to localhost in debug builds only).
  static bool get isConfigured {
    final raw = _baseUrl;
    if (raw.isEmpty) return false;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return false;
    if (uri.scheme == 'https') return true;
    return kDebugMode && uri.scheme == 'http' && _isLocalHost(uri.host);
  }

  // ── Pure helpers (unit-tested) ────────────────────────────────────

  /// Splits the screen's event id into the gateway fields.
  ///   quiz:{course}:{i} | quiz_miss:{course}:{i}
  ///   challenge:{course}:{i} | challenge_miss:{course}:{i}
  ///   project:{course}
  /// Returns null for every other id (lesson:, topicEvidence, ...).
  @visibleForTesting
  static ParsedCourseEventId? parseEventId(String eventId) {
    final q = _questionId.firstMatch(eventId);
    if (q != null) {
      final head = q.group(1)!;
      final index = int.tryParse(q.group(3)!);
      if (index == null) return null;
      return ParsedCourseEventId(
        kind: head.startsWith('quiz') ? 'quiz' : 'challenge',
        courseId: q.group(2)!,
        index: index,
        isMiss: head.endsWith('_miss'),
      );
    }
    final p = _projectId.firstMatch(eventId);
    if (p != null) {
      return ParsedCourseEventId(
        kind: 'project',
        courseId: p.group(1)!,
        isMiss: false,
      );
    }
    return null;
  }

  /// Rejections that can never succeed on retry. These return null (no XP,
  /// lesson continues) instead of throwing, so a learner is never stuck.
  @visibleForTesting
  static bool isPermanentRejection(int status, String? code) {
    if (status == 403 && code == 'project_xp_disabled') return true;
    if (status == 400 || status == 422) return true;
    return false;
  }

  // ── Answer selection hand-over ────────────────────────────────────

  /// The screen calls this right before it persists a quiz / challenge
  /// answer. Stored in memory and in SharedPreferences (so an offline retry
  /// after an app restart still has the answer).
  static Future<void> rememberSelection({
    required String eventId,
    required int? selectedIndex,
  }) async {
    final p = parseEventId(eventId);
    if (p == null || p.kind == 'project') return;
    if (selectedIndex == null || selectedIndex < 0 || selectedIndex > 3) return;

    _selections[p.selectionKey] = selectedIndex;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('$_prefsPrefix${p.selectionKey}', selectedIndex);
    } catch (_) {
      // The in-memory copy still serves this session.
    }
  }

  @visibleForTesting
  static Future<int?> selectionFor(String eventId) async {
    final p = parseEventId(eventId);
    if (p == null) return null;
    final cached = _selections[p.selectionKey];
    if (cached != null) return cached;
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getInt('$_prefsPrefix${p.selectionKey}');
      if (stored != null && stored >= 0 && stored <= 3) return stored;
    } catch (_) {}
    return null;
  }

  @visibleForTesting
  static void clearMemoryForTest() => _selections.clear();

  static Future<void> _forgetSelection(ParsedCourseEventId p) async {
    _selections.remove(p.selectionKey);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$_prefsPrefix${p.selectionKey}');
    } catch (_) {}
  }

  // ── Main call ─────────────────────────────────────────────────────

  /// Records one course event on the server. See the file header for the
  /// return / throw policy.
  static Future<XpGatewayCourseResult?> recordForEventId({
    required String careerId,
    required String eventId,
  }) async {
    final parsed = parseEventId(eventId);
    if (parsed == null) return null;

    final safeCareerId = careerId.trim();
    if (safeCareerId.isEmpty ||
        safeCareerId.length > 120 ||
        safeCareerId.contains('/') ||
        parsed.courseId.length > 160 ||
        parsed.courseId.contains('/')) {
      return null;
    }

    if (!isConfigured) {
      if (!_warnedUnconfigured) {
        _warnedUnconfigured = true;
        debugPrint(
          'Course XP is disabled: COURSE_BACKEND_URL is not configured '
          '(or not https).',
        );
      }
      return null;
    }

    int? selected;
    if (parsed.kind != 'project') {
      selected = await selectionFor(eventId);
      if (selected == null) {
        // Without the learner's answer the server cannot validate it.
        debugPrint('Course XP skipped: no stored answer for this question.');
        return null;
      }
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw const XpGatewayCourseException('Please sign in again.');
    }

    final body = <String, dynamic>{
      'careerId': safeCareerId,
      'courseId': parsed.courseId,
      'kind': parsed.kind,
      if (parsed.index != null) 'index': parsed.index,
      if (selected != null) 'selectedIndex': selected,
    };

    final uri = Uri.parse('$_baseUrl/xp/course-event');
    var forceRefresh = false;

    // One token refresh after an authentication failure; the endpoint is
    // idempotent, so no other automatic retry is attempted here.
    for (var attempt = 0; attempt < 2; attempt++) {
      final current = FirebaseAuth.instance.currentUser;
      if (current == null || current.uid != user.uid) {
        throw const XpGatewayCourseException(
          'Your sign-in session changed. Please try again.',
        );
      }

      final security = await BackendAuthHeaders.build(
        idTokenProvider: () async => current.getIdToken(forceRefresh),
        appCheckProvider: () =>
            BackendAuthHeaders.defaultAppCheckToken(forceRefresh: forceRefresh),
      );

      final response = await _httpClient
          .post(
            uri,
            headers: <String, String>{
              'Content-Type': 'application/json; charset=utf-8',
              'Accept': 'application/json',
              ...security,
            },
            body: jsonEncode(body),
          )
          .timeout(_requestTimeout);

      if (response.statusCode == 401 && !forceRefresh && attempt == 0) {
        forceRefresh = true;
        continue;
      }

      final decoded = _decode(response.body);
      final code = decoded?['code'] is String ? decoded!['code'] as String : null;

      if (response.statusCode < 200 || response.statusCode >= 300) {
        if (isPermanentRejection(response.statusCode, code)) {
          debugPrint(
            'Course XP rejected (HTTP ${response.statusCode}, ${code ?? 'no code'}).',
          );
          await _forgetSelection(parsed);
          return null;
        }
        throw XpGatewayCourseException(
          decoded?['error'] is String
              ? decoded!['error'] as String
              : 'XP service request failed.',
          statusCode: response.statusCode,
          code: code,
        );
      }

      final result = decoded?['result'];
      if (decoded == null || decoded['success'] != true || result is! Map) {
        throw const XpGatewayCourseException(
          'XP service returned an invalid response.',
        );
      }

      final awarded = result['awarded'];
      final xp = result['xp'];
      final resultEventId = result['eventId'];
      if (awarded is! bool || xp is! num || resultEventId is! String) {
        throw const XpGatewayCourseException(
          'XP service returned an invalid result.',
        );
      }

      await _forgetSelection(parsed);
      return XpGatewayCourseResult(
        awarded: awarded,
        xp: xp.toInt(),
        eventId: resultEventId,
        totalXp: result['totalXp'] is num
            ? (result['totalXp'] as num).toInt()
            : null,
        reason: result['reason'] is String ? result['reason'] as String : null,
      );
    }

    throw const XpGatewayCourseException(
      'Your session could not be verified. Please sign in again.',
      statusCode: 401,
    );
  }

  static Map<String, dynamic>? _decode(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // Response bodies are never surfaced raw.
    }
    return null;
  }
}