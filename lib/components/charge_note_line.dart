// lib/components/charge_note_line.dart
//
// The small line under a parking charge saying why it is what it is (services/charge_rule.dart):
// a pricing rule in amber, or "Valid until HH:mm" muted. Sits at the end edge under the amount
// (right in English, left in Arabic). Nothing is drawn for a null note (older servers).
import 'package:material_ui/material_ui.dart';
import '../l10n/app_strings.dart';
import '../services/charge_rule.dart';
import '../theme/app_theme.dart';

class ChargeNoteLine extends StatelessWidget {
  final ChargeNote? note;
  /// Under an amount at the row end (default), or under a start-aligned line of text.
  final bool alignEnd;
  const ChargeNoteLine(this.note, {super.key, this.alignEnd = true});

  @override
  Widget build(BuildContext context) {
    final n = note;
    if (n == null) return const SizedBox.shrink();
    final color = n.isWarning ? context.vf.warning : context.vf.textSecondary;
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 4),
      child: Align(
        alignment: alignEnd ? AlignmentDirectional.centerEnd : AlignmentDirectional.centerStart,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(n.isWarning ? Icons.warning_amber_rounded : Icons.schedule_rounded, size: 14, color: color),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                tr(context, n.en, n.args),
                textAlign: alignEnd ? TextAlign.end : TextAlign.start,
                style: TextStyle(fontSize: 12, color: color, fontWeight: n.isWarning ? FontWeight.w600 : FontWeight.w500),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
