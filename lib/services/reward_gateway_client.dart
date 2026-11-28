// lib/services/reward_gateway_client.dart
//
// Client adapter for the server-authoritative reward endpoints.
//
// IMPORTANT
//  - Never sends an XP amount, a streak, a date or a UID. The server derives
//    the user from the verified Firebase ID token and every reward value
//    from its own data.
//  - Firebase Auth ID token and App Check token go in headers
//    (BackendAuthHeaders). Release builds only talk to https URLs.
//
// Backend contract (all POST, JSON):
//   /rewards/daily-box   {}
//   /rewards/check-in    {}
//   /rewards/milestone   {}
//   /rewards/surprise    {"careerId": "...", "goalId": "..."}
//   /rewards/activity    {"careerId": "...", "goalId": "..."}
//   /quests/sync         {}
//   /quests/claim        {"questId": "..."}
//   /achievements/check  {}
// Response: {"success": true, "result": {...}}

import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../data/courses/course_generator_config.dart';
import 'backend_auth_headers.dart';

class RewardGatewayException implements Exception {
  const RewardGatewayException(this.message, {this.statusCode, this.code});

  final String message;
  final int? statusCode;
  final String? code;

  @override
  String toString() => message;
}

/// The goal the user just completed through the XP gateway. Used only as
/// PROOF for the surprise roll and streak calls; the server re-checks it.
class GoalProof {
  const GoalProof(this.careerId, this.goalId);
  final String careerId;
  final String goalId;
}

class RewardGatewayClient {
  RewardGatewayClient._();

  static http.Client _httpClient = http.Client();

  @visibleForTesting
  static set httpClient(http.Client client) => _httpClient = client;

  @visibleForTesting
  static String? backendBaseUrlOverride;

  /// Set by XpGatewayGoalClient when the server confirms a goal completion
  /// that awarded XP. RewardService.rollSurpriseReward(uid) uses it so the
  /// existing controller code (which only passes the uid) keeps working.
  static GoalProof? lastGoalProof;

  static const Duration _requestTimeout = Duration(seconds: 20);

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

  // ── Endpoints ─────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> dailyBox() =>
      _post('/rewards/daily-box', const <String, dynamic>{});

  static Future<Map<String, dynamic>> checkIn() =>
      _post('/rewards/check-in', const <String, dynamic>{});

  static Future<Map<String, dynamic>> milestone() =>
      _post('/rewards/milestone', const <String, dynamic>{});

  static Future<Map<String, dynamic>> surprise({
    required String careerId,
    required String goalId,
  }) =>
      _post('/rewards/surprise', <String, dynamic>{
        'careerId': careerId,
        'goalId': goalId,
      });

  static Future<Map<String, dynamic>> activity({
    required String careerId,
    required String goalId,
  }) =>
      _post('/rewards/activity', <String, dynamic>{
        'careerId': careerId,
        'goalId': goalId,
      });

  static Future<Map<String, dynamic>> syncQuests() =>
      _post('/quests/sync', const <String, dynamic>{});

  static Future<Map<String, dynamic>> claimQuest(String questId) =>
      _post('/quests/claim', <String, dynamic>{'questId': questId});

  static Future<Map<String, dynamic>> checkAchievements() =>
      _post('/achievements/check', const <String, dynamic>{});

  /// Called by XpGatewayGoalClient after the XP gateway confirms a completed
  /// goal. Records the streak/counters on the server (best effort — a
  /// failure never affects the goal completion itself).
  static void noteGoalCompleted({
    required String careerId,
    required String goalId,
    required bool awarded,
  }) {
    if (awarded) lastGoalProof = GoalProof(careerId, goalId);
    if (!isConfigured) return;
    unawaited(
      activity(careerId: careerId, goalId: goalId).catchError(
        (Object _) => <String, dynamic>{},
      ),
    );
  }

  // ── Transport ─────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!isConfigured) {
      throw const RewardGatewayException(
        'Reward service is not configured. Set COURSE_BACKEND_URL.',
      );
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw const RewardGatewayException('Please sign in again.');
    }

    final uri = Uri.parse('$_baseUrl$path');
    var forceRefresh = false;

    // One refresh after an authentication failure; no other automatic
    // retries (every endpoint is idempotent on the server anyway).
    for (var attempt = 0; attempt < 2; attempt++) {
      final current = FirebaseAuth.instance.currentUser;
      if (current == null || current.uid != user.uid) {
        throw const RewardGatewayException(
          'Your sign-in session changed. Please try again.',
        );
      }

      final security = await BackendAuthHeaders.build(
        idTokenProvider: () async => current.getIdToken(forceRefresh),
        appCheckProvider: () =>
            BackendAuthHeaders.defaultAppCheckToken(forceRefresh: forceRefresh),
      );

      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
        'Accept': 'application/json',
        ...security,
      };

      final response = await _httpClient
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(_requestTimeout);

      if (response.statusCode == 401 && !forceRefresh && attempt == 0) {
        forceRefresh = true;
        continue;
      }

      final decoded = _decode(response.body);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw RewardGatewayException(
          decoded?['error'] is String
              ? decoded!['error'] as String
              : 'Reward service request failed.',
          statusCode: response.statusCode,
          code: decoded?['code'] is String ? decoded!['code'] as String : null,
        );
      }

      final result = decoded?['result'];
      if (decoded == null || decoded['success'] != true || result is! Map) {
        throw const RewardGatewayException(
          'Reward service returned an invalid response.',
        );
      }
      return Map<String, dynamic>.from(result);
    }

    throw const RewardGatewayException(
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