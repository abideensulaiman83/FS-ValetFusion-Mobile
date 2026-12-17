// lib/components/supervisor/sv_property_sheet.dart
//
// Property details sheet: name, live distance (follows the GPS), inside-radius badge, address,
// area, opening hours, client, contact person with Call / WhatsApp, Navigate (Google Maps, Waze,
// Apple Maps on iPhone - all opened with the property's coordinates), and "Check in here" when
// the supervisor is off duty.
import 'dart:io' show Platform;
import 'package:geolocator/geolocator.dart' show Position;
import 'package:material_ui/material_ui.dart';
import '../../l10n/app_strings.dart';
import '../../services/supervision_logic.dart';
import '../../services/supervision_models.dart';
import '../../services/supervisor_tracker.dart';
import '../../theme/app_theme.dart';
import 'sv_ui.dart';

Future<void> showPropertyDetails(BuildContext context, SvProperty property, {VoidCallback? onCheckIn, SvPlanItem? plan}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.62,
      minChildSize: 0.35,
      maxChildSize: 0.95,
      builder: (ctx, scroll) => _PropertySheet(property: property, scroll: scroll, onCheckIn: onCheckIn, plan: plan),
    ),
  );
}

/// Map apps for [lat], [lng]: Google Maps and Waze everywhere, Apple Maps on iPhone.
Future<void> showNavigateOptions(BuildContext context, double lat, double lng) {
  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Text(tr(ctx, 'Navigate with'), style: Theme.of(ctx).textTheme.titleMedium),
        ),
        ListTile(
          minTileHeight: 56,
          leading: const Icon(Icons.map_outlined),
          title: const Text('Google Maps'),
          onTap: () {
            Navigator.pop(ctx);
            svLaunch(context, googleMapsUri(lat, lng));
          },
        ),
        ListTile(
          minTileHeight: 56,
          leading: const Icon(Icons.navigation_outlined),
          title: const Text('Waze'),
          onTap: () {
            Navigator.pop(ctx);
            svLaunch(context, wazeUri(lat, lng));
          },
        ),
        if (Platform.isIOS)
          ListTile(
            minTileHeight: 56,
            leading: const Icon(Icons.explore_outlined),
            title: const Text('Apple Maps'),
            onTap: () {
              Navigator.pop(ctx);
              svLaunch(context, appleMapsUri(lat, lng));
            },
          ),
        const SizedBox(height: 8),
      ]),
    ),
  );
}

class _PropertySheet extends StatelessWidget {
  final SvProperty property;
  final ScrollController scroll;
  final VoidCallback? onCheckIn;
  final SvPlanItem? plan;
  const _PropertySheet({required this.property, required this.scroll, this.onCheckIn, this.plan});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    final p = property;
    final tracker = SupervisorTracker.instance;
    final time = plan?.scheduledTime;
    return ListView(
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      children: [
        Text(p.name, style: Theme.of(context).textTheme.headlineMedium),
        if (p.client != null) Text(p.client!, style: TextStyle(color: vf.textSecondary, fontSize: 14)),
        const SizedBox(height: 12),
        // Live distance.
        ValueListenableBuilder<Position?>(
          valueListenable: tracker.position,
          builder: (context, pos, _) {
            final fresh = tracker.isFresh(pos);
            final d = fresh ? distanceToProperty(p, pos!.latitude, pos.longitude) : null;
            final inside = isInsideRadius(d, p.radiusM);
            final color = d == null ? vf.textSecondary : (inside ? vf.success : vf.live);
            return SvCard(
              color: d == null ? vf.card2 : (inside ? vf.successSoft : vf.infoSoft),
              borderColor: color.withValues(alpha: 0.3),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(children: [
                Icon(inside ? Icons.verified : Icons.near_me_outlined, color: color, size: 30),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(
                      d == null
                          ? (p.hasPosition ? tr(context, 'Waiting for GPS') : tr(context, 'Property position not set'))
                          : tr(context, '{d} away', {'d': svDistance(context, d)}),
                      style: AppTheme.numeral(size: 24, color: color),
                    ),
                    Text(
                      inside ? tr(context, 'You are inside the check-in radius ({r} m).', {'r': p.radiusM}) : tr(context, 'Check-in radius {r} m', {'r': p.radiusM}),
                      style: TextStyle(color: vf.textBody, fontSize: 13),
                    ),
                  ]),
                ),
              ]),
            );
          },
        ),
        const SizedBox(height: 12),
        if (time != null || plan != null)
          _row(context, Icons.event_note_outlined, tr(context, "Today's plan"),
              [
                if (time != null) tr(context, 'Scheduled {time}', {'time': '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}'}),
                if (plan != null) plan!.visitedToday ? tr(context, 'Visited today') : tr(context, 'Not visited yet'),
              ].join(' · ')),
        if (p.address != null) _row(context, Icons.place_outlined, tr(context, 'Address'), p.address!),
        if (p.area != null) _row(context, Icons.layers_outlined, tr(context, 'Area'), p.area!),
        if (p.hours != null) _row(context, Icons.schedule, tr(context, 'Opening hours'), p.hours!, ltr: true),
        if (p.contactName != null || p.contactPhone != null) ...[
          const SizedBox(height: 4),
          SvCard(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Icon(Icons.person_outline, color: vf.textSecondary),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(tr(context, 'Site contact'), style: TextStyle(color: vf.textSecondary, fontSize: 12)),
                    Text(p.contactName ?? p.contactPhone!, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
                    if (p.contactName != null && p.contactPhone != null)
                      Text(p.contactPhone!, textDirection: TextDirection.ltr, style: TextStyle(color: vf.textBody)),
                  ]),
                ),
              ]),
              if (p.contactPhone != null) ...[
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                      onPressed: () => svLaunch(context, telUri(p.contactPhone!)),
                      icon: const Icon(Icons.call),
                      label: Text(tr(context, 'Call')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                      onPressed: () => svLaunch(context, whatsAppUri(p.contactPhone!)),
                      icon: const Icon(Icons.chat_outlined),
                      label: const Text('WhatsApp'),
                    ),
                  ),
                ]),
              ],
            ]),
          ),
        ],
        const SizedBox(height: 16),
        if (p.hasPosition)
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: () => showNavigateOptions(context, p.lat!, p.lng!),
            icon: const Icon(Icons.directions),
            label: Text(tr(context, 'Navigate')),
          ),
        if (onCheckIn != null) ...[
          const SizedBox(height: 10),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: () {
              Navigator.pop(context);
              onCheckIn!();
            },
            icon: const Icon(Icons.login),
            label: Text(tr(context, 'Check in here')),
          ),
        ],
      ],
    );
  }

  Widget _row(BuildContext context, IconData icon, String label, String value, {bool ltr = false}) {
    final vf = context.vf;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: vf.textSecondary, size: 22),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: TextStyle(color: vf.textSecondary, fontSize: 12)),
            Text(value, textDirection: ltr ? TextDirection.ltr : null, style: TextStyle(color: vf.textPrimary, fontSize: 15)),
          ]),
        ),
      ]),
    );
  }
}
