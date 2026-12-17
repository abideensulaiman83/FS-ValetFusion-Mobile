// lib/components/supervisor/sv_ui.dart
//
// Small building blocks shared by the supervisor screens: distance / time / duration text in the
// current language, the avatar (profile photo or initials), photo thumbnails (server photo with
// the sign-in token, or a file still on the phone) with a full-screen viewer, the status banner,
// section headers, pills, skeleton placeholders while loading, and opening phone / map links.
import 'dart:io';
import 'dart:typed_data';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../l10n/app_strings.dart';
import '../../services/supervision_models.dart';
import '../../services/supervision_photos.dart';
import '../../theme/app_theme.dart';

/// "450 m" / "1.2 km" in the current language.
String svDistance(BuildContext context, double m) => m < 1000
    ? tr(context, '{m} m', {'m': m.round()})
    : tr(context, '{km} km', {'km': (m / 1000).toStringAsFixed(1)});

String svTime(BuildContext context, DateTime d) =>
    MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(d), alwaysUse24HourFormat: true);

String svDuration(BuildContext context, int min) =>
    min < 60 ? tr(context, '{n} min', {'n': min}) : tr(context, '{h} h {m} min', {'h': min ~/ 60, 'm': min % 60});

/// "12:05" style mm:ss / h:mm:ss for running clocks (always left-to-right digits).
String svClock(Duration d) {
  var s = d.inSeconds.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  final h = s ~/ 3600;
  s %= 3600;
  return h > 0 ? '$h:${two(s ~/ 60)}:${two(s % 60)}' : '${two(s ~/ 60)}:${two(s % 60)}';
}

/// Opens [uri] in another app; tells the supervisor when nothing on the phone can.
Future<void> svLaunch(BuildContext context, Uri uri) async {
  final messenger = ScaffoldMessenger.of(context);
  final failed = tr(context, 'No app on this phone can open this.');
  var ok = false;
  try {
    ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {}
  if (!ok) messenger.showSnackBar(SnackBar(content: Text(failed)));
}

// ---------------------------------------------------------------------------------------------
// Photos

/// A server photo ([url]) or one still on the phone ([path]), cropped to fill [size].
class SvPhoto extends StatelessWidget {
  final String? url;
  final String? path;
  final double size;
  final double radius;
  const SvPhoto({super.key, this.url, this.path, this.size = 64, this.radius = 10});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    Widget placeholder(Widget child) =>
        Container(width: size, height: size, color: vf.card2, alignment: Alignment.center, child: child);
    Widget image;
    if (path != null) {
      image = Image.file(File(path!), width: size, height: size, fit: BoxFit.cover, cacheWidth: (size * 3).round(),
          errorBuilder: (_, _, _) => placeholder(Icon(Icons.broken_image_outlined, color: vf.textSecondary)));
    } else if (url != null) {
      image = FutureBuilder<Uint8List>(
        future: supervisionPhotoBytes(url!),
        builder: (context, snap) {
          if (snap.hasData) return Image.memory(snap.data!, width: size, height: size, fit: BoxFit.cover, gaplessPlayback: true);
          return placeholder(snap.hasError
              ? Icon(Icons.broken_image_outlined, color: vf.textSecondary)
              : SizedBox(width: size / 4, height: size / 4, child: const CircularProgressIndicator(strokeWidth: 2)));
        },
      );
    } else {
      image = placeholder(Icon(Icons.image_outlined, color: vf.textSecondary));
    }
    return ClipRRect(borderRadius: BorderRadius.circular(radius), child: image);
  }
}

/// Full-screen, zoomable photo.
void openSvPhoto(BuildContext context, {String? url, String? path, String? title}) {
  Navigator.of(context).push(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (ctx) => Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white, title: title == null ? null : Text(title)),
      body: Center(
        child: InteractiveViewer(
          maxScale: 5,
          child: path != null
              ? Image.file(File(path), fit: BoxFit.contain)
              : FutureBuilder<Uint8List>(
                  future: supervisionPhotoBytes(url!),
                  builder: (_, snap) => snap.hasData
                      ? Image.memory(snap.data!, fit: BoxFit.contain)
                      : snap.hasError
                          ? const Icon(Icons.broken_image_outlined, color: Colors.white54, size: 48)
                          : const CircularProgressIndicator(color: Colors.white),
                ),
        ),
      ),
    ),
  ));
}

/// Profile photo, or initials on the accent colour. With [onTap] it shows a small camera badge.
class SvAvatar extends StatelessWidget {
  final SvPerson person;
  final double radius;
  final VoidCallback? onTap;
  final bool busy;
  const SvAvatar({super.key, required this.person, this.radius = 28, this.onTap, this.busy = false});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = radius * 2;
    final initials = person.initials;
    final fallback = Container(
      width: size,
      height: size,
      color: scheme.primaryContainer,
      alignment: Alignment.center,
      child: Text(initials.isEmpty ? '?' : initials,
          style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w800, fontSize: radius * 0.7)),
    );
    Widget face = person.photoUrl == null
        ? fallback
        : FutureBuilder<Uint8List>(
            future: supervisionPhotoBytes(person.photoUrl!),
            builder: (_, snap) =>
                snap.hasData ? Image.memory(snap.data!, width: size, height: size, fit: BoxFit.cover, gaplessPlayback: true) : fallback,
          );
    face = ClipOval(child: SizedBox(width: size, height: size, child: face));
    final stack = Stack(clipBehavior: Clip.none, children: [
      face,
      if (busy)
        Positioned.fill(
          child: ClipOval(
            child: Container(color: Colors.black38, alignment: Alignment.center, child: const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))),
          ),
        ),
      if (onTap != null && !busy)
        PositionedDirectional(
          end: -2,
          bottom: -2,
          child: Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle, border: Border.all(color: scheme.surface, width: 2)),
            child: Icon(Icons.photo_camera, size: 14, color: scheme.onPrimary),
          ),
        ),
    ]);
    if (onTap == null) return stack;
    return Semantics(
      button: true,
      label: tr(context, 'Change profile photo'),
      child: InkWell(customBorder: const CircleBorder(), onTap: busy ? null : onTap, child: stack),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Layout bits

/// Tinted strip with an icon, text and optional actions (wrap under the text on large fonts).
class SvBanner extends StatelessWidget {
  final IconData icon;
  final Color color;
  final Color background;
  final String text;
  final String? title;
  final List<Widget> actions;
  final VoidCallback? onClose;
  const SvBanner({super.key, required this.icon, required this.color, required this.background, required this.text, this.title, this.actions = const [], this.onClose});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 6, 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: Icon(icon, color: color)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (title != null) Text(title!, style: TextStyle(fontWeight: FontWeight.w700, color: context.vf.textPrimary, fontSize: 15)),
              Text(text, style: TextStyle(color: context.vf.textBody, fontSize: 14)),
            ]),
          ),
          if (onClose != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: tr(context, 'Not now'),
              onPressed: onClose,
              icon: Icon(Icons.close, size: 20, color: context.vf.textSecondary),
            )
          else
            const SizedBox(width: 8),
        ]),
        if (actions.isNotEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 30, top: 6, end: 8),
            child: Wrap(spacing: 8, runSpacing: 6, alignment: WrapAlignment.end, children: actions),
          ),
      ]),
    );
  }
}

class SvSectionHeader extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  const SvSectionHeader({super.key, required this.title, this.subtitle, this.trailing});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              if (subtitle != null) Text(subtitle!, style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
            ]),
          ),
          ?trailing,
        ]),
      );
}

class SvPill extends StatelessWidget {
  final String text;
  final Color color;
  final Color background;
  final IconData? icon;
  const SvPill({super.key, required this.text, required this.color, required this.background, this.icon});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 13, color: color), const SizedBox(width: 4)],
          Flexible(child: Text(text, style: TextStyle(fontSize: 11.5, color: color, fontWeight: FontWeight.w700))),
        ]),
      );
}

/// Rounded card used across the supervisor screens (soft border, no shadow).
class SvCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;
  final VoidCallback? onTap;
  const SvCard({super.key, required this.child, this.padding = const EdgeInsets.all(16), this.color, this.borderColor, this.onTap});

  @override
  Widget build(BuildContext context) {
    final vf = context.vf;
    return Material(
      color: color ?? vf.card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: borderColor ?? vf.line)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, child: Padding(padding: padding, child: child)),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Loading skeleton

/// Grey blocks shaped like the Today screen, gently pulsing, while /me loads.
class SvSkeleton extends StatefulWidget {
  final int cards;
  const SvSkeleton({super.key, this.cards = 4});

  @override
  State<SvSkeleton> createState() => _SvSkeletonState();
}

class _SvSkeletonState extends State<SvSkeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Widget _block(double h, {double? w, double r = 12}) => Container(
        height: h,
        width: w,
        margin: const EdgeInsets.only(bottom: 12),
        decoration: BoxDecoration(color: context.vf.line, borderRadius: BorderRadius.circular(r)),
      );

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: tr(context, 'Loading...'),
      child: FadeTransition(
        opacity: Tween<double>(begin: 0.45, end: 1).animate(_c),
        child: ListView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          children: [
            Row(children: [
              Container(width: 56, height: 56, decoration: BoxDecoration(color: context.vf.line, shape: BoxShape.circle)),
              const SizedBox(width: 12),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [_block(16, w: 160, r: 6), _block(12, w: 110, r: 6)])),
            ]),
            const SizedBox(height: 8),
            _block(92, r: 18),
            for (var i = 0; i < widget.cards; i++) _block(72, r: 16),
          ],
        ),
      ),
    );
  }
}
