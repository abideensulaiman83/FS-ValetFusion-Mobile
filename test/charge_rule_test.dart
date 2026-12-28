// Tests for ticket-status's charge explanation (services/charge_rule.dart): parsing chargeRule /
// validationValidUntil / validationLapsed, which note goes under the amount, and that an older
// server (none of the fields) changes nothing.
import 'package:flutter_test/flutter_test.dart';
import 'package:fs_valetfusion/l10n/staff/ar_shop.dart';
import 'package:fs_valetfusion/services/charge_rule.dart';
import 'package:fs_valetfusion/services/valet_service.dart';

void main() {
  Map<String, dynamic> base([Map<String, dynamic> extra = const {}]) =>
      {'ticketNo': 'T1', 'ticketFree': false, 'message': '', 'parkingCharge': 50, ...extra};

  test('an older server: no rule, no valid-until, not lapsed, no note', () {
    final t = TicketStatusResponse.fromJson(base());
    expect(t.chargeRule, isNull);
    expect(t.validationValidUntil, isNull);
    expect(t.validationLapsed, isFalse);
    expect(t.chargeNote, isNull);
  });

  test('parses the new fields', () {
    final t = TicketStatusResponse.fromJson(base({
      'chargeRule': {'code': 'VALIDATION_EXPIRED', 'label': 'Validation expired after 6 h'},
      'validationValidUntil': '2026-12-28T16:30:00',
      'validationLapsed': true,
    }));
    expect(t.chargeRule!.code, 'VALIDATION_EXPIRED');
    expect(t.chargeRule!.label, 'Validation expired after 6 h');
    expect(t.chargeRule!.applies, isTrue);
    expect(t.validationValidUntil, '2026-12-28T16:30:00');
    expect(t.validationLapsed, isTrue);
  });

  test('malformed / null values read as absent', () {
    expect(ChargeRule.fromJson(null), isNull);
    expect(ChargeRule.fromJson('OVERNIGHT'), isNull);
    expect(ChargeRule.fromJson({'label': 'x'}), isNull);
    expect(ChargeRule.fromJson({'code': ''}), isNull);
    final t = TicketStatusResponse.fromJson(base({'chargeRule': null, 'validationValidUntil': 5, 'validationLapsed': 'yes'}));
    expect(t.chargeRule, isNull);
    expect(t.validationValidUntil, isNull);
    expect(t.validationLapsed, isFalse);
    expect(t.chargeNote, isNull);
  });

  test('a rule that applies wins over valid-until', () {
    final note = chargeNoteFor(
      rule: const ChargeRule(code: 'OVERNIGHT', label: 'Overnight after 05:00 (1 night)'),
      validUntil: '2026-12-28T16:30:00',
    )!;
    expect(note.kind, ChargeNoteKind.rule);
    expect(note.isWarning, isTrue);
    expect(note.en, 'Overnight after {time} (1 night)');
    expect(note.args, {'time': '05:00', 'nights': 1});
  });

  test('code NONE shows "Valid until HH:mm" when the time is sent', () {
    final note = chargeNoteFor(rule: const ChargeRule(code: 'NONE', label: ''), validUntil: '2026-12-28T16:05:00')!;
    expect(note.kind, ChargeNoteKind.validUntil);
    expect(note.isWarning, isFalse);
    expect(note.en, 'Valid until {time}');
    expect(note.args, {'time': '16:05'});
    expect(chargeNoteFor(validUntil: '2026-12-28T09:00:00.123')!.args['time'], '09:00');
  });

  test('NONE with no time, an unreadable time, or a lapsed validation: no note', () {
    expect(chargeNoteFor(rule: const ChargeRule(code: 'NONE')), isNull);
    expect(chargeNoteFor(validUntil: 'soon'), isNull);
    expect(chargeNoteFor(validUntil: '2026-12-28T16:05:00', lapsed: true), isNull);
  });

  test('server labels become translatable keys; unknown ones are shown as sent', () {
    final expired = chargeRuleNote(const ChargeRule(code: 'VALIDATION_EXPIRED', label: 'Validation expired after 6 h'));
    expect(expired.en, 'Validation expired after {hours} h');
    expect(expired.args, {'hours': '6'});

    final nights = chargeRuleNote(const ChargeRule(code: 'OVERNIGHT', label: 'Overnight after 05:00 (2 nights)'));
    expect(nights.en, 'Overnight after {time} ({nights} nights)');
    expect(nights.args, {'time': '05:00', 'nights': 2});

    expect(chargeRuleNote(const ChargeRule(code: 'OVERNIGHT', label: 'Night tariff')).en, 'Night tariff');
    expect(chargeRuleNote(const ChargeRule(code: 'OVERNIGHT')).en, 'Overnight charge');
    expect(chargeRuleNote(const ChargeRule(code: 'VALIDATION_EXPIRED')).en, 'Validation expired');
    expect(chargeRuleNote(const ChargeRule(code: 'NEW_RULE')).en, 'NEW_RULE');
  });

  test('a time with a zone is shown in phone time', () {
    final utc = DateTime.utc(2026, 12, 28, 12, 0).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    expect(serverClock('2026-12-28T12:00:00Z'), '${two(utc.hour)}:${two(utc.minute)}');
    expect(serverClock(null), isNull);
    expect(serverClock(''), isNull);
  });

  test('every note key has Arabic', () {
    for (final en in [
      'Validation expired - validate again',
      'Validation expired after {hours} h',
      'Overnight after {time} (1 night)',
      'Overnight after {time} ({nights} nights)',
      'Validation expired',
      'Overnight charge',
      'Valid until {time}',
    ]) {
      expect(arShop[en], isNotNull, reason: en);
    }
  });

  test('revalidationAllowed: absent on older servers, true only when sent as true', () {
    expect(TicketStatusResponse.fromJson(base()).revalidationAllowed, isFalse);
    expect(TicketStatusResponse.fromJson(base({'revalidationAllowed': true})).revalidationAllowed, isTrue);
    expect(TicketStatusResponse.fromJson(base({'revalidationAllowed': 'yes'})).revalidationAllowed, isFalse);
    expect(DeskSettings.fromJson({'validationValidHours': 6}).validationValidHours, 6);
    expect(DeskSettings.fromJson({}).validationValidHours, isNull);
    for (final en in [
      'Validate again',
      'Validate again (fresh {hours} h)',
      'Validated by {shop} at {time}',
      'Validated by {shop}',
    ]) {
      expect(arShop[en], isNotNull, reason: en);
    }
  });
}
