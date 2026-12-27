// lib/services/charge_rule.dart
//
// Why a ticket costs what it costs, from ticket-status's optional fields: chargeRule {code, label}
// (NONE / VALIDATION_EXPIRED / OVERNIGHT), validationValidUntil (server time) and validationLapsed.
// Older servers send none of them - then no note is shown and nothing changes.
//
// The note under the amount is chosen here (pure, no BuildContext) and shown by
// components/charge_note_line.dart through tr(): [ChargeNote.en] is an English key with {args},
// translated in l10n/staff/ar_shop.dart.

/// Mirrors the server's chargeRule object.
class ChargeRule {
  final String code; // NONE / VALIDATION_EXPIRED / OVERNIGHT
  final String label; // e.g. "Validation expired after 6 h" - English, from the server

  const ChargeRule({required this.code, this.label = ''});

  bool get applies => code.isNotEmpty && code != 'NONE';

  /// Null for a missing / malformed value (an older server).
  static ChargeRule? fromJson(Object? json) {
    if (json is! Map) return null;
    final code = json['code'];
    if (code is! String || code.trim().isEmpty) return null;
    final label = json['label'];
    return ChargeRule(code: code.trim().toUpperCase(), label: label is String ? label.trim() : '');
  }
}

enum ChargeNoteKind {
  /// A pricing rule raised the charge - shown amber (warning).
  rule,

  /// The outlet validation still covers the car until a time - shown muted.
  validUntil,
}

/// One line under the amount: an English [en] key with [args] for tr().
class ChargeNote {
  final ChargeNoteKind kind;
  final String en;
  final Map<String, Object?> args;

  const ChargeNote(this.kind, this.en, [this.args = const {}]);

  bool get isWarning => kind == ChargeNoteKind.rule;

  @override
  String toString() => 'ChargeNote($kind, $en, $args)';
}

/// The note under the amount: the rule's label when a rule applies, else "Valid until HH:mm" while
/// the validation runs. Null when there is nothing to say (always, on an older server).
ChargeNote? chargeNoteFor({ChargeRule? rule, String? validUntil, bool lapsed = false}) {
  if (rule != null && rule.applies) return chargeRuleNote(rule);
  if (lapsed) return null; // the outlet screen says "Validation expired - validate again" itself
  final clock = serverClock(validUntil);
  if (clock == null) return null;
  return ChargeNote(ChargeNoteKind.validUntil, 'Valid until {time}', {'time': clock});
}

final RegExp _expiredLabel = RegExp(r'^Validation expired after (\d+(?:\.\d+)?)\s*h$', caseSensitive: false);
final RegExp _overnightLabel = RegExp(r'^Overnight after (\d{1,2}:\d{2})\s*\((\d+)\s*nights?\)$', caseSensitive: false);

/// The server's English label as a translatable key: the known shapes keep their numbers as args
/// (so Arabic can show them); any other label is shown as sent; an empty one falls back to the code.
ChargeNote chargeRuleNote(ChargeRule rule) {
  final label = rule.label;
  final expired = _expiredLabel.firstMatch(label);
  if (expired != null) {
    return ChargeNote(ChargeNoteKind.rule, 'Validation expired after {hours} h', {'hours': expired.group(1)});
  }
  final overnight = _overnightLabel.firstMatch(label);
  if (overnight != null) {
    final nights = int.parse(overnight.group(2)!);
    return ChargeNote(
      ChargeNoteKind.rule,
      nights == 1 ? 'Overnight after {time} (1 night)' : 'Overnight after {time} ({nights} nights)',
      {'time': overnight.group(1), 'nights': nights},
    );
  }
  if (label.isNotEmpty) return ChargeNote(ChargeNoteKind.rule, label);
  switch (rule.code) {
    case 'VALIDATION_EXPIRED':
      return const ChargeNote(ChargeNoteKind.rule, 'Validation expired');
    case 'OVERNIGHT':
      return const ChargeNote(ChargeNoteKind.rule, 'Overnight charge');
    default:
      return ChargeNote(ChargeNoteKind.rule, rule.code);
  }
}

/// "HH:mm" of a server date-time, read like the app's other server times: a plain local
/// timestamp shows as sent, one with Z / an offset in the phone's time. Null when unreadable.
String? serverClock(String? iso) {
  if (iso == null || iso.trim().isEmpty) return null;
  var t = DateTime.tryParse(iso.trim());
  if (t == null) return null;
  if (t.isUtc) t = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}';
}
