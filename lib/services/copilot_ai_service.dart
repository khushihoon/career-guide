// ══════════════════════════════════════════════════════════════════════════════
// lib/services/copilot_ai_service.dart
// SECURE VERSION: no Anthropic key in the app. All calls go through the
// authenticated backend (/claude/messages) via ClaudeService.complete().
// Generates: skill gap analysis, personalized roadmap, daily goals.
// Public methods and return types are unchanged.
//
// CHANGE IN THIS REVISION — SERVER-OWNED PROMPTS
//   The three system prompts (skill gaps, roadmap, daily goals) moved to the
//   backend (backend/claude_modes.dart). The app now sends only a `mode`
//   (copilot_gaps | copilot_roadmap | copilot_goals) and the profile DATA as
//   the single user message. The endpoint can therefore no longer be used
//   with a caller-chosen system prompt. The output format the code below
//   parses is unchanged.
//
// PHASE 2 HARDENING — the model's answer is UNTRUSTED INPUT:
//   * Free-text user fields (current role, skill names) are length-limited and
//     stripped of control characters before they go into a prompt, and the
//     server-owned prompts state that the user message is data, not
//     instructions.
//   * Every AI answer is validated and bounded before it becomes app data:
//       - list sizes are capped (gaps <= 9, roadmap phases <= 5, goals <= 4),
//       - text fields are length-limited,
//       - skill-gap priority is clamped to 1..3,
//       - daily-goal xpReward is clamped to 10..50 (the range the prompt asks
//         for), so a bad or manipulated answer cannot inflate XP,
//       - roadmap resource links must be https URLs; anything else is replaced
//         by a plain web-search link (these links are opened with url_launcher),
//       - roadmap phases are ALWAYS saved as not-completed, and only phase 0 is
//         unlocked. Progress is decided by real evidence elsewhere, never by
//         what the model claims.
//   * Unusable answers throw a FormatException with a generic message (no
//     fragment of the model output is ever put in an error text).
// ══════════════════════════════════════════════════════════════════════════════

import 'dart:convert';
import '../models/copilot_models.dart';
import 'claude_service.dart';

class CopilotAIService {
  static const int _maxGaps = 9;
  static const int _maxPhases = 5;
  static const int _maxGoals = 4;

  // ── Core request (through secure backend) ──────────────────────────────────

  /// [mode] selects the SERVER-OWNED system prompt; [user] is profile DATA.
  static Future<String> _ask(String mode, String user) {
    return ClaudeService.complete(
      mode: mode,
      messages: <Map<String, String>>[
        <String, String>{'role': 'user', 'content': user},
      ],
      maxTokens: 2048,
    );
  }

  // ── Untrusted-text helpers ─────────────────────────────────────────────────

  /// Plain single-line text: no control characters, bounded length.
  static String _text(dynamic value, {int max = 200, String fallback = ''}) {
    var s = (value ?? '')
        .toString()
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (s.length > max) {
      s = s.substring(0, max);
      // Never leave half of a surrogate pair at the end.
      final last = s.codeUnitAt(s.length - 1);
      if (last >= 0xD800 && last <= 0xDBFF) {
        s = s.substring(0, s.length - 1);
      }
      s = s.trim();
    }
    return s.isEmpty ? fallback : s;
  }

  static String? _nullableText(dynamic value, {int max = 60}) {
    final s = _text(value, max: max);
    return s.isEmpty ? null : s;
  }

  static List<String> _textList(
    dynamic value, {
    int maxItems = 8,
    int maxLen = 40,
  }) {
    if (value is! List) return <String>[];
    final out = <String>[];
    for (final item in value) {
      final s = _text(item, max: maxLen);
      if (s.isNotEmpty) out.add(s);
      if (out.length >= maxItems) break;
    }
    return out;
  }

  static int _clampInt(dynamic value, int min, int max, int fallback) {
    final n = value is num ? value.toInt() : int.tryParse('$value');
    if (n == null) return fallback;
    if (n < min) return min;
    if (n > max) return max;
    return n;
  }

  /// Only https links with a real host are kept. Anything else (javascript:,
  /// http:, file:, data:, malformed, credentials in the URL) becomes a plain
  /// web search for the resource title.
  static String _safeUrl(dynamic value, String title) {
    final raw = (value ?? '').toString().trim();
    final uri = Uri.tryParse(raw);
    final ok = uri != null &&
        raw.length <= 500 &&
        uri.scheme == 'https' &&
        uri.host.contains('.') &&
        uri.userInfo.isEmpty;
    if (ok) return uri.toString();
    return 'https://www.google.com/search?q=${Uri.encodeQueryComponent(title)}';
  }

  static List<Map<String, dynamic>> _cleanResources(dynamic value) {
    if (value is! List) return <Map<String, dynamic>>[];
    final out = <Map<String, dynamic>>[];
    for (final item in value) {
      if (item is! Map) continue;
      final title = _text(item['title'], max: 100);
      if (title.isEmpty) continue;
      final iconRaw = _text(item['icon'], max: 100);
      final icon =
          (iconRaw.isEmpty || iconRaw.runes.length > 4) ? '📚' : iconRaw;
      out.add(<String, dynamic>{
        'title': title,
        'platform': _text(item['platform'], max: 60, fallback: 'Online'),
        'url': _safeUrl(item['url'], title),
        'isFree': item['isFree'] == true,
        'duration': _text(item['duration'], max: 40),
        'icon': icon,
      });
      if (out.length >= 3) break;
    }
    return out;
  }

  // ── Strip markdown fences so we can jsonDecode cleanly ─────────────────────

  static String _cleanJson(String raw) {
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```');
    final m = fence.firstMatch(raw);
    if (m != null) return m.group(1)!.trim();
    final a = raw.indexOf('[');
    final b = raw.indexOf('{');
    if (a == -1 && b == -1) return raw.trim();
    final idx = (a == -1)
        ? b
        : (b == -1)
            ? a
            : (a < b ? a : b);
    return raw.substring(idx).trim();
  }

  /// Decodes the model answer into a JSON array. Errors carry a generic
  /// message only (jsonDecode's own message can quote model output).
  static List<dynamic> _decodeList(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(_cleanJson(raw));
    } on FormatException {
      throw const FormatException('The AI answer was not valid JSON.');
    }
    if (decoded is! List) {
      throw const FormatException('The AI answer was not a JSON array.');
    }
    return decoded;
  }

  // ── 1. Skill Gap Analysis ──────────────────────────────────────────────────

  static Future<List<SkillGap>> analyseSkillGaps(
      UserSkillProfile profile) async {
    final skillsSummary = profile.skills.isEmpty
        ? 'None'
        : profile.skills
            .take(40)
            .map((s) => '${_text(s.name, max: 40)} (${s.level.label})')
            .join(', ');

    final user = '''
Target Role: ${profile.targetRole.label}
Current Role: ${_text(profile.currentRole, max: 80, fallback: 'Not specified')}
Experience: ${profile.experienceMonths} months
Current Skills: $skillsSummary
''';

    final raw = await _ask(ClaudeService.modeCopilotGaps, user);
    final list = _decodeList(raw);

    final seen = <String>{};
    final gaps = <SkillGap>[];
    for (final item in list) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final name = _text(map['skillName'], max: 60);
      if (name.isEmpty || !seen.add(name.toLowerCase())) continue;
      map['skillName'] = name;
      map['reason'] = _text(map['reason'],
          max: 140, fallback: 'Important for your target role.');
      map['priority'] = _clampInt(map['priority'], 1, 3, 2);
      try {
        gaps.add(SkillGap.fromFirestore(map));
      } catch (_) {
        continue; // skip one malformed item, keep the rest
      }
      if (gaps.length >= _maxGaps) break;
    }
    if (gaps.isEmpty) {
      throw const FormatException('The AI answer had no usable skill gaps.');
    }
    return gaps;
  }

  // ── 2. Generate Personalized Roadmap ──────────────────────────────────────

  static Future<PersonalizedRoadmap> generateRoadmap(
      UserSkillProfile profile, List<SkillGap> gaps) async {
    final gapSummary = gaps
        .take(6)
        .map((g) =>
            '${_text(g.skillName, max: 60)}: need ${g.requiredLevel.label}, has ${g.currentLevel?.label ?? "none"} (p${g.priority})')
        .join('\n');

    final skillNames = profile.skillNames
        .take(40)
        .map((n) => _text(n, max: 40))
        .where((n) => n.isNotEmpty)
        .join(', ');

    final user = '''
Target Role: ${profile.targetRole.label}
Current Role: ${_text(profile.currentRole, max: 80, fallback: 'Not specified')}
Experience: ${profile.experienceMonths} months
Current Skills: $skillNames

Top Skill Gaps:
$gapSummary
''';

    final raw = await _ask(ClaudeService.modeCopilotRoadmap, user);
    final list = _decodeList(raw);

    final phases = <RoadmapPhase>[];
    for (final item in list) {
      if (phases.length >= _maxPhases) break;
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final index = phases.length;
      map['phaseNumber'] = index;
      map['title'] = _text(map['title'], max: 80, fallback: 'Phase ${index + 1}');
      map['description'] = _text(map['description'], max: 300);
      map['skills'] = _textList(map['skills'], maxItems: 8, maxLen: 40);
      map['estimatedDuration'] =
          _text(map['estimatedDuration'], max: 40, fallback: '4 weeks');
      map['resources'] = _cleanResources(map['resources']);
      // Progress comes from real evidence, never from model output.
      map['isCompleted'] = false;
      map['isUnlocked'] = index == 0;
      try {
        phases.add(RoadmapPhase.fromFirestore(map));
      } catch (_) {
        continue;
      }
    }
    if (phases.isEmpty) {
      throw const FormatException('The AI answer had no usable roadmap phases.');
    }

    return PersonalizedRoadmap(
      uid: profile.uid,
      targetRole: profile.targetRole,
      phases: phases,
      currentPhaseIndex: 0,
      generatedAt: DateTime.now(),
    );
  }

  // ── 3. Generate Daily Goals ────────────────────────────────────────────────

  static Future<List<DailyGoal>> generateDailyGoals(UserSkillProfile profile,
      PersonalizedRoadmap roadmap, List<SkillGap> gaps) async {
    final phase = roadmap.currentPhase;
    final phaseInfo = phase != null
        ? 'Current Phase: ${_text(phase.title, max: 80)} | Skills: ${phase.skills.take(8).map((s) => _text(s, max: 40)).join(', ')}'
        : 'No active phase';
    final topGap =
        gaps.isNotEmpty ? _text(gaps.first.skillName, max: 60) : 'Python';
    final today = DateTime.now();
    final dateKey =
        '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';

    final user = '''
Target Role: ${profile.targetRole.label}
$phaseInfo
Priority Skill Gap: $topGap
Date: $dateKey
''';

    final raw = await _ask(ClaudeService.modeCopilotGoals, user);
    final list = _decodeList(raw);

    final goals = <DailyGoal>[];
    for (final entry in list) {
      if (goals.length >= _maxGoals) break;
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      final title = _text(item['title'], max: 60);
      if (title.isEmpty) continue;
      final index = goals.length;
      goals.add(DailyGoal(
        id: '${profile.uid}_${dateKey}_$index',
        uid: profile.uid,
        title: title,
        category: GoalCategoryExt.fromString(
            _text(item['category'], max: 20, fallback: 'Learning')),
        date: dateKey,
        isCompleted: false,
        // XP is clamped to the range the prompt asks for (10–50).
        xpReward: _clampInt(item['xpReward'], 10, 50, 15),
        linkedSkill: _nullableText(item['linkedSkill'], max: 60),
      ));
    }
    if (goals.isEmpty) {
      throw const FormatException('The AI answer had no usable daily goals.');
    }
    return goals;
  }
}