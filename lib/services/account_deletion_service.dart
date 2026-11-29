import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Calls the trusted backend. The client never supplies a UID or performs
/// broad Firestore deletion itself.
///
/// CHANGE IN THIS REVISION (local cleanup only)
///   After the server confirms the deletion, every known per-user
///   SharedPreferences key is removed (roadmap, streak, course progress and
///   pending queues, generated-course cache, career-goal state, greeting /
///   advice cache, reward hints, stored quiz answers). Before, only the
///   roadmap keys and the streak were cleared, so a second account on the
///   same phone could inherit the previous user's local progress.
class AccountDeletionService {
  AccountDeletionService._();

  static final FirebaseFunctions _functions =
      FirebaseFunctions.instanceFor(region: 'asia-south1');

  /// Exact keys written by the app.
  static const List<String> _exactKeys = <String>['streak_days'];

  /// Key prefixes written by the app. Every one of them is app-owned.
  static const List<String> _keyPrefixes = <String>[
    'rmap_', // roadmap checkboxes
    'phase_v2_', // roadmap phases
    'course_done_', // course completion
    'course_xp_', // local XP mirror per course
    'course_evt_done_', // per-event "already recorded" markers
    'course_pending_events_', // offline event queue
    'course_copilot_synced_', // completion-sync marker
    'generated_course_', // generated course / lesson-list cache + index
    'career_goal_', // recent skills / templates / generation guard
    'greeting_', // AI greeting cache
    'advice_', // AI advice cache
    'daily_box_', // reward UI hints
    'checkin_', // reward UI hints
    'xp_sel_', // stored quiz / challenge answers
  ];

  static Future<void> deleteCurrentAccount() async {
    if (FirebaseAuth.instance.currentUser == null) {
      throw StateError('No signed-in user was found.');
    }

    try {
      final callable = _functions.httpsCallable('deleteMyAccount');
      final result = await callable.call();
      if (result.data is! Map || result.data['success'] != true) {
        throw StateError('The server did not confirm account deletion.');
      }

      // The account is already deleted on the server. A local cleanup failure
      // must never leave the user signed in to a deleted account.
      try {
        await _clearLocalUserData();
      } catch (_) {
        // Best effort: stale local keys are harmless once signed out.
      }
      await FirebaseAuth.instance.signOut();
    } on FirebaseFunctionsException catch (e) {
      if (e.code == 'failed-precondition' &&
          (e.message ?? '').contains('RECENT_LOGIN_REQUIRED')) {
        throw StateError(
          'For security, sign out and sign in again, then retry account deletion.',
        );
      }
      rethrow;
    }
  }

  /// Removes only keys this app owns; unrelated preferences are preserved.
  static Future<void> _clearLocalUserData() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().toList()) {
      final matches = _exactKeys.contains(key) ||
          _keyPrefixes.any((prefix) => key.startsWith(prefix));
      if (matches) {
        await prefs.remove(key);
      }
    }
  }
}