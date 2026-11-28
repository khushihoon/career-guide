// backend/reward_gateway_http_routes.dart
//
// HTTP adapter for the trusted reward gateway.
// Call only after ApiSecurityGuard.authorize() succeeds and pass the UID
// returned by the verified Firebase ID token. Never accept a UID from JSON.
//
// Routes (all POST, JSON body; amounts are NEVER read from the body):
//   /rewards/daily-box   {}
//   /rewards/check-in    {}
//   /rewards/milestone   {}
//   /rewards/surprise    {"careerId": "...", "goalId": "..."}
//   /rewards/activity    {"careerId": "...", "goalId": "..."}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'firestore_rest_store.dart';
import 'reward_gateway_core.dart';
import 'xp_gateway_core.dart' show GatewayRejection;

class RewardGatewayHttpRoutes {
  RewardGatewayHttpRoutes(this.gateway);

  final RewardGateway gateway;

  static const Set<String> _paths = <String>{
    '/rewards/daily-box',
    '/rewards/check-in',
    '/rewards/milestone',
    '/rewards/surprise',
    '/rewards/activity',
  };

  /// True when [path] belongs to this adapter (used for route matching
  /// BEFORE authentication, even when the gateway is disabled).
  static bool isRewardPath(String path) => _paths.contains(path);

  bool matches(HttpRequest request) =>
      request.method == 'POST' && isRewardPath(request.uri.path);

  /// Returns true when this adapter handled the request.
  Future<bool> handle(
    HttpRequest request, {
    required String? verifiedUid,
    int maxBodyBytes = 16384,
  }) async {
    if (!matches(request)) return false;

    if (verifiedUid == null || verifiedUid.isEmpty) {
      await _send(request, 401, <String, dynamic>{
        'success': false,
        'error': 'A verified Firebase identity is required.',
      });
      return true;
    }

    final contentType = request.headers.contentType;
    if (contentType == null || contentType.mimeType != 'application/json') {
      await _send(request, 415, <String, dynamic>{
        'success': false,
        'error': 'Content-Type must be application/json.',
      });
      return true;
    }

    try {
      final data = await _readJson(request, maxBodyBytes);
      final RewardGatewayResult result;

      switch (request.uri.path) {
        case '/rewards/daily-box':
          result = await gateway.claimDailyBox(verifiedUid);
          break;
        case '/rewards/check-in':
          result = await gateway.checkIn(verifiedUid);
          break;
        case '/rewards/milestone':
          result = await gateway.claimMilestone(verifiedUid);
          break;
        case '/rewards/surprise':
          result = await gateway.rollSurprise(
            verifiedUid,
            GoalProofRequest.fromJson(data),
          );
          break;
        default: // '/rewards/activity'
          result = await gateway.recordActivity(
            verifiedUid,
            GoalProofRequest.fromJson(data),
          );
          break;
      }

      await _send(request, 200, <String, dynamic>{
        'success': true,
        'result': result.toJson(),
      });
    } on GatewayRejection catch (e) {
      await _send(request, e.status, <String, dynamic>{
        'success': false,
        'error': e.message,
        'code': e.code,
      });
    } on XpStoreException {
      // Never expose Firestore, credential, or infrastructure details.
      await _send(request, 503, <String, dynamic>{
        'success': false,
        'error': 'Reward service is temporarily unavailable. Please try again.',
      });
    } on _RewardBodyTooLarge {
      await _send(request, 413, <String, dynamic>{
        'success': false,
        'error': 'Request body is too large.',
      });
    } on _RewardBodyTimeout {
      await _send(request, 408, <String, dynamic>{
        'success': false,
        'error': 'Request body timed out.',
      });
    } on FormatException {
      await _send(request, 400, <String, dynamic>{
        'success': false,
        'error': 'Request body must be valid JSON.',
      });
    } catch (_) {
      await _send(request, 500, <String, dynamic>{
        'success': false,
        'error': 'Internal server error.',
      });
    }

    return true;
  }

  /// Reads a small JSON object. An empty body is treated as {} (the daily
  /// box, check-in and milestone routes need no parameters).
  static Future<Map<String, dynamic>> _readJson(
    HttpRequest request,
    int maxBytes,
  ) async {
    if (request.contentLength > maxBytes) {
      throw const _RewardBodyTooLarge();
    }

    final bytes = BytesBuilder(copy: false);
    final watch = Stopwatch()..start();

    try {
      await for (final chunk in request.timeout(const Duration(seconds: 10))) {
        bytes.add(chunk);
        if (bytes.length > maxBytes) {
          throw const _RewardBodyTooLarge();
        }
        if (watch.elapsed > const Duration(seconds: 15)) {
          throw const _RewardBodyTimeout();
        }
      }
    } on TimeoutException {
      throw const _RewardBodyTimeout();
    }

    final raw = bytes.takeBytes();
    if (raw.isEmpty) return <String, dynamic>{};

    final decoded = jsonDecode(utf8.decode(raw, allowMalformed: false));
    if (decoded is! Map) {
      throw const FormatException('Expected a JSON object.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static Future<void> _send(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..headers.set('Cache-Control', 'no-store')
      ..headers.set('X-Content-Type-Options', 'nosniff')
      ..write(jsonEncode(body));

    await request.response.close();
  }
}

class _RewardBodyTooLarge implements Exception {
  const _RewardBodyTooLarge();
}

class _RewardBodyTimeout implements Exception {
  const _RewardBodyTimeout();
}