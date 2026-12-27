// lib/pages/customer_home_page.dart
//
// The Customer's own screen after logging in: enter/scan their ticket, see live status in
// plain language, and request their car when it's ready to be requested. Polls the same
// ticket-status endpoint staff use, just role-gated to the guest's own JWT (CUSTOMER role).
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:geolocator/geolocator.dart';
import '../components/charge_note_line.dart';
import '../components/ticket_scan.dart';
import '../services/charge_rule.dart' show ChargeNote;
import '../components/confirm_dialog.dart';
import '../components/live_tracking_card.dart';
import '../services/authentication_service.dart';
import '../services/notification_service.dart';
import '../services/valet_service.dart';
import 'customer_history_page.dart';
import '../l10n/app_strings.dart';
import '../theme/app_theme.dart';

class CustomerHomePage extends StatefulWidget {
  const CustomerHomePage({super.key});

  @override
  State<CustomerHomePage> createState() => _CustomerHomePageState();
}

class _CustomerHomePageState extends State<CustomerHomePage> {
  final _valetService = ValetService();
  final _authService = AuthenticationService();
  final _ticketNoController = TextEditingController();

  bool _loading = false;
  bool _requesting = false;
  bool _requestingWash = false;
  bool _autoLoading = true;
  TicketStatusResponse? _status;
  Timer? _pollTimer;
  StreamSubscription<AppAlert>? _alertSub;

  // Multi-property support: a guest's account is tied to the hotel they signed up at, but they
  // may hand in/request a car at a *different* property on a later visit. `_selectedLocation`
  // null means "use my home property" (the default, no header override needed); set means the
  // app sends X-Company-Code on every ticket-related call so the backend searches that other
  // property's database instead - see ValetService._headers and JwtAuthenticationFilter.
  List<PublicCompanyOption> _locations = [];
  String? _homeTenantCode;
  PublicCompanyOption? _selectedLocation;
  bool _detectingLocation = false;

  // Real GPS accuracy (especially indoors, at a hotel entrance) is commonly 20-50m off, so a
  // strict 50m radius would too often miss a genuine match. 100m stays tight enough to tell
  // distinct nearby properties apart while tolerating that error.
  static const double _proximityRadiusMeters = 100;

  String? get _lookupCompanyCode =>
      (_selectedLocation != null && _selectedLocation!.code != _homeTenantCode) ? _selectedLocation!.code : null;

  @override
  void initState() {
    super.initState();
    _loadMyActiveTicket();
    _initLocationPicker();
    // "On the way" / "ETA updated" / "Arrived" pushes refresh the card straight away instead of
    // waiting for the next 15s poll.
    _alertSub = NotificationService.instance.alerts.listen((_) => _refreshStatus());
  }

  Future<void> _initLocationPicker() async {
    final user = await _authService.getCurrentUser();
    _homeTenantCode = user?.tenantCode;
    try {
      _locations = await _authService.fetchPublicCompanies();
    } catch (_) {
      // Non-fatal - manual picker just shows empty until retried.
    }
    await _tryAutoDetectLocation();
  }

  // Pure detection - returns the nearest property within radius, or null (GPS denied/unavailable/
  // no match). Used both for the silent auto-detect on page load and the picker sheet's
  // "Detect automatically" button, so both share the exact same matching logic.
  Future<PublicCompanyOption?> _detectNearestLocation() async {
    if (_locations.isEmpty) return null;
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) return null;
      if (!await Geolocator.isLocationServiceEnabled()) return null;

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 8)),
      );

      PublicCompanyOption? nearest;
      double nearestDistance = double.infinity;
      for (final loc in _locations) {
        if (loc.pickupLat == null || loc.pickupLng == null) continue;
        final d = Geolocator.distanceBetween(position.latitude, position.longitude, loc.pickupLat!, loc.pickupLng!);
        if (d < nearestDistance) {
          nearestDistance = d;
          nearest = loc;
        }
      }
      return (nearest != null && nearestDistance <= _proximityRadiusMeters) ? nearest : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _tryAutoDetectLocation() async {
    if (mounted) setState(() => _detectingLocation = true);
    final nearest = await _detectNearestLocation();
    if (nearest != null && mounted) {
      setState(() => _selectedLocation = nearest);
    }
    if (mounted) setState(() => _detectingLocation = false);
  }

  Future<void> _showLocationPicker() async {
    final result = await showModalBottomSheet<_LocationPickResult>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _LocationPickerSheet(
        locations: _locations,
        homeTenantCode: _homeTenantCode,
        current: _selectedLocation,
        onDetect: _detectNearestLocation,
      ),
    );
    if (result == null) return;
    setState(() {
      _selectedLocation = result.location;
      // A different property means a different database - any ticket/status pulled under the
      // old selection no longer applies.
      _status = null;
      _ticketNoController.clear();
      _pollTimer?.cancel();
    });
  }

  Widget _buildLocationBar() {
    final label = _selectedLocation?.name ?? tr(context, 'My property');
    return InkWell(
      onTap: _showLocationPicker,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: context.vf.accentSoft,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: context.vf.accentSoft),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.place_outlined, size: 15, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 5),
            if (_detectingLocation)
              const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2))
            else
              Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.primary)),
            const SizedBox(width: 4),
            Icon(Icons.expand_more, size: 16, color: Theme.of(context).colorScheme.primary),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _alertSub?.cancel();
    _ticketNoController.dispose();
    super.dispose();
  }

  // Shows "their" ticket automatically on open, without asking for the ticket number, once
  // they've looked it up (or requested pickup) at least once before - see
  // AuthService/ParkingVehicleService.linkCustomerIfUnset on the backend.
  Future<void> _loadMyActiveTicket() async {
    setState(() => _autoLoading = true);
    try {
      final data = await _valetService.fetchMyActiveTicket();
      if (data != null && mounted) {
        setState(() {
          _status = data;
          _ticketNoController.text = data.ticketNo;
        });
        _startPolling();
        _maybePromptRating(data);
      }
    } catch (_) {
      // Non-fatal - falls back to manual entry below.
    } finally {
      if (mounted) setState(() => _autoLoading = false);
    }
  }

  void _showSnack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? context.vf.danger : context.vf.success,
    ));
  }

  Future<void> _scanTicket() async {
    final ticketNo = await scanTicket(context, title: 'Scan Your Ticket');
    if (ticketNo == null || !mounted) return;
    _ticketNoController.text = ticketNo;
    await _lookup();
  }

  Future<void> _lookup() async {
    final ticketNo = _ticketNoController.text.trim();
    if (ticketNo.isEmpty) {
      _showSnack(tr(context, 'Enter or scan your ticket number'), error: true);
      return;
    }
    setState(() => _loading = true);
    try {
      final data = await _valetService.checkTicketStatus(ticketNo, companyCode: _lookupCompanyCode);
      setState(() => _status = data);
      _startPolling();
      _maybePromptRating(data);
    } catch (e) {
      _showTicketLookupError(e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  // A "ticket not found"/"not used yet" message is an everyday, expected outcome on a customer
  // portal (wrong digit, first-time use, wrong property) - not an error to alarm anyone with, so
  // it gets its own calmer dialog instead of a red error snackbar.
  void _showTicketLookupError(Object e) {
    final message = e.toString().replaceAll('Exception: ', '');
    final lower = message.toLowerCase();
    if (lower.contains('not found') || lower.contains('not used') || lower.contains('free')) {
      _showFriendlyTicketDialog(
        icon: Icons.confirmation_number_outlined,
        color: Theme.of(context).colorScheme.primary,
        title: "We couldn't find that ticket",
        message: "Double check the number, or make sure you've picked the right property above.",
      );
      return;
    }
    _showSnack(message, error: true);
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 15), (_) => _refreshStatus());
  }

  Future<void> _refreshStatus() async {
    final ticketNo = _ticketNoController.text.trim();
    if (ticketNo.isEmpty) return;
    try {
      final data = await _valetService.checkTicketStatus(ticketNo, companyCode: _lookupCompanyCode);
      if (mounted) setState(() => _status = data);
      if (data.status == 'DELIVERED') {
        _pollTimer?.cancel();
        _maybePromptRating(data);
      }
    } catch (_) {
      // silent - next tick tries again
    }
  }

  Future<void> _showFriendlyTicketDialog({
    required IconData icon,
    required Color color,
    required String title,
    required String message,
  }) {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(color: color.withValues(alpha: 0.12), shape: BoxShape.circle),
                child: Icon(icon, color: color, size: 32),
              ),
              const SizedBox(height: 16),
              Text(title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(message, textAlign: TextAlign.center, style: TextStyle(fontSize: 13.5, color: context.vf.textSecondary, height: 1.4)),
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                height: 44,
                child: ElevatedButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  style: ElevatedButton.styleFrom(backgroundColor: color),
                  child: const Text('Got it'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // A plain parking system usually stops caring the moment the car leaves - asking for a quick
  // rating right after delivery is a small but real differentiator. Shown once per screen visit,
  // never re-shown if the guest already rated (data.rating != null) or dismissed it.
  bool _ratingPromptShown = false;
  void _maybePromptRating(TicketStatusResponse data) {
    if (data.status != 'DELIVERED' || data.rating != null || _ratingPromptShown) return;
    _ratingPromptShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showRatingDialog(data);
    });
  }

  Future<void> _showRatingDialog(TicketStatusResponse data) async {
    int selected = 5;
    final commentController = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(builder: (context, setDialogState) {
          return AlertDialog(
            title: Text(tr(context, 'How was your experience?')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(5, (i) {
                    final starIndex = i + 1;
                    return IconButton(
                      onPressed: () => setDialogState(() => selected = starIndex),
                      icon: Icon(
                        starIndex <= selected ? Icons.star : Icons.star_border,
                        color: context.vf.warning,
                        size: 32,
                      ),
                    );
                  }),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: commentController,
                  decoration: InputDecoration(hintText: tr(context, 'Any comments? (optional)'), border: OutlineInputBorder()),
                  maxLines: 2,
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr(context, 'Skip'))),
              ElevatedButton(
                onPressed: () async {
                  Navigator.of(dialogContext).pop();
                  if (data.parkingVehicleId == null) return;
                  try {
                    await _valetService.submitRating(
                      parkingVehicleId: data.parkingVehicleId!,
                      rating: selected,
                      comment: commentController.text.trim().isEmpty ? null : commentController.text.trim(),
                      companyCode: _lookupCompanyCode,
                    );
                    _showSnack(tr(context, 'Thanks for your feedback!'));
                  } catch (_) {}
                },
                child: Text(tr(context, 'Submit')),
              ),
            ],
          );
        });
      },
    );
  }

  Future<void> _requestWash() async {
    final data = _status;
    if (data == null || data.parkingVehicleId == null) return;
    setState(() => _requestingWash = true);
    try {
      await _valetService.requestWash(data.parkingVehicleId!, companyCode: _lookupCompanyCode);
      _showSnack(tr(context, 'Wash requested - the team has been notified.'));
      _refreshStatus();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _requestingWash = false);
    }
  }

  Widget _buildWashRow(TicketStatusResponse data) {
    final washStatus = data.washStatus ?? 'NONE';
    if (washStatus == 'NONE') {
      return SizedBox(
        width: double.infinity,
        height: 44,
        child: OutlinedButton.icon(
          onPressed: _requestingWash ? null : _requestWash,
          icon: const Icon(Icons.local_car_wash_outlined),
          label: Text(_requestingWash ? tr(context, 'Requesting...') : tr(context, 'Request a Wash')),
        ),
      );
    }
    final labels = {
      'REQUESTED': tr(context, 'Wash requested - waiting for a driver'),
      'IN_PROGRESS': tr(context, 'Your car is being washed'),
      'DONE': tr(context, 'Wash complete'),
    };
    final colors = {
      'REQUESTED': context.vf.warning,
      'IN_PROGRESS': Theme.of(context).colorScheme.primary,
      'DONE': context.vf.success,
    };
    final color = colors[washStatus] ?? context.vf.textSecondary;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10)),
      child: Row(
        children: [
          Icon(Icons.local_car_wash, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(labels[washStatus] ?? washStatus, style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 13))),
        ],
      ),
    );
  }

  Future<void> _requestPickup() async {
    final data = _status;
    if (data == null || data.parkingVehicleId == null) return;

    // Payable parking - ask how the guest intends to settle before the request goes to the
    // lobby desk, so they see the choice up front instead of finding out at handover.
    String? paymentMethod;
    final charge = data.parkingCharge ?? 0;
    if (charge > 0) {
      paymentMethod = await _choosePaymentMethod(charge, note: data.chargeNote);
      if (paymentMethod == null) return; // guest cancelled
    }

    setState(() => _requesting = true);
    try {
      await _valetService.requestVehicle(
        parkingVehicleId: data.parkingVehicleId!,
        requestedRemarks: 'Requested by guest via app',
        parkingCharge: charge,
        paymentMethod: paymentMethod,
        companyCode: _lookupCompanyCode,
      );
      _showSnack(tr(context, 'Your car has been requested!'));
      _refreshStatus();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  Future<String?> _choosePaymentMethod(double charge, {ChargeNote? note}) async {
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr(context, 'Payment Method')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(tr(context, 'Parking charge: AED {amount}', {'amount': charge.toStringAsFixed(2)})),
            if (note != null) ...[
              const SizedBox(height: 4),
              ChargeNoteLine(note, alignEnd: false),
            ],
            const SizedBox(height: 12),
            Text(tr(context, 'How would you like to pay at the lobby desk?')),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr(context, 'Cancel'))),
          OutlinedButton.icon(
            onPressed: () => Navigator.of(dialogContext).pop('CASH'),
            icon: const Icon(Icons.payments_outlined),
            label: Text(tr(context, 'Cash')),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.of(dialogContext).pop('CARD'),
            icon: const Icon(Icons.credit_card),
            label: Text(tr(context, 'Card')),
          ),
        ],
      ),
    );
  }

  Future<void> _logout() async {
    final confirmed = await showConfirmDialog(
      context,
      title: tr(context, 'Log out?'),
      message: tr(context, "You'll need to sign in again to continue."),
      confirmLabel: tr(context, 'Log out'),
      destructive: true,
    );
    if (!confirmed) return;
    _pollTimer?.cancel();
    await _authService.logoutApi();
    if (mounted) {
      Navigator.of(context).pushNamedAndRemoveUntil('/', (route) => false);
    }
  }

  // Store requirement: guests who signed up here can delete their account from inside the app.
  // Password re-entry, so an unlocked phone in someone else's hands can't do it.
  Future<void> _deleteAccount() async {
    final passwordController = TextEditingController();
    String? error;
    bool deleting = false;
    final deleted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(tr(context, 'Delete your account?')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${tr(context, 'This permanently removes your name, mobile number and email from Valet Fusion and signs you out on this phone. You can register again later with the same number.')}\n\n'
                  '${tr(context, 'Past ticket records stay with the property that parked your car, without your contact details.')}',
                  style: TextStyle(fontSize: 13.5, height: 1.4),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: passwordController,
                  obscureText: true,
                  enabled: !deleting,
                  decoration: InputDecoration(
                    labelText: tr(context, 'Enter your password to confirm'),
                    border: const OutlineInputBorder(),
                    errorText: error,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: deleting ? null : () => Navigator.of(dialogContext).pop(false),
              child: Text(tr(context, 'Cancel')),
            ),
            TextButton(
              onPressed: deleting
                  ? null
                  : () async {
                      if (passwordController.text.isEmpty) {
                        setDialogState(() => error = tr(context, 'Enter your password'));
                        return;
                      }
                      setDialogState(() {
                        deleting = true;
                        error = null;
                      });
                      try {
                        await _authService.deleteMyAccount(passwordController.text);
                        if (dialogContext.mounted) Navigator.of(dialogContext).pop(true);
                      } catch (e) {
                        setDialogState(() {
                          deleting = false;
                          error = e.toString().replaceAll('Exception: ', '');
                        });
                      }
                    },
              style: TextButton.styleFrom(foregroundColor: context.vf.danger),
              child: Text(deleting ? tr(context, 'Deleting...') : tr(context, 'Delete account')),
            ),
          ],
        ),
      ),
    );
    passwordController.dispose();
    if (deleted != true || !mounted) return;
    _pollTimer?.cancel();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr(context, 'Your account has been deleted.'))));
    Navigator.of(context).pushNamedAndRemoveUntil('/', (route) => false);
  }

  String _statusLabel(String? status) {
    switch (status) {
      case 'RECEIVED':
        return tr(context, 'Parked');
      case 'REQUESTED':
      case 'VALIDATED':
        return tr(context, 'Requested');
      case 'ONTHEWAY':
        return tr(context, 'On the way');
      case 'ARRIVED':
        return tr(context, 'Arrived');
      case 'DELIVERED':
        return tr(context, 'Delivered');
      default:
        return status ?? '-';
    }
  }

  String _friendlyMessage(String? status) {
    switch (status) {
      case 'RECEIVED':
        return tr(context, 'Your vehicle is safely parked.');
      case 'REQUESTED':
        return tr(context, "We've received your request - a valet is on the way to get your vehicle.");
      case 'ONTHEWAY':
        return tr(context, 'Your vehicle is on its way to you now.');
      case 'ARRIVED':
        return tr(context, "Your vehicle has arrived and is waiting for you.");
      case 'DELIVERED':
        return tr(context, 'Your vehicle has been delivered. Thank you!');
      default:
        return tr(context, 'Status updated.');
    }
  }

  Color _statusColor(String? status) {
    switch (status) {
      case 'RECEIVED':
        return Theme.of(context).colorScheme.primary;
      case 'REQUESTED':
      case 'ONTHEWAY':
        return context.vf.warning;
      case 'ARRIVED':
      case 'DELIVERED':
        return context.vf.success;
      default:
        return context.vf.textSecondary;
    }
  }


  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        await _logout();
      },
      child: Scaffold(
        backgroundColor: context.vf.page,
        appBar: AppBar(
          title: Text(tr(context, 'My Valet')),
          actions: [
            IconButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CustomerHistoryPage())),
              icon: const Icon(Icons.history),
              tooltip: tr(context, 'My Parking History'),
            ),
            const LanguageToggle(),
            IconButton(onPressed: _logout, icon: const Icon(Icons.logout), tooltip: tr(context, 'Logout')),
            PopupMenuButton<String>(
              tooltip: tr(context, 'More'),
              onSelected: (value) {
                if (value == 'privacy') Navigator.of(context).pushNamed('/privacy-policy');
                if (value == 'delete') _deleteAccount();
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'privacy',
                  child: ListTile(leading: Icon(Icons.privacy_tip_outlined), title: Text(tr(context, 'Privacy & Policy')), dense: true),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: ListTile(
                    leading: Icon(Icons.person_remove_outlined, color: context.vf.danger),
                    title: Text(tr(context, 'Delete my account'), style: TextStyle(color: context.vf.danger)),
                    dense: true,
                  ),
                ),
              ],
            ),
          ],
        ),
        body: SafeArea(
          child: _autoLoading
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
            onRefresh: _status != null ? _refreshStatus : _loadMyActiveTicket,
            child: SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(alignment: AlignmentDirectional.centerStart, child: _buildLocationBar()),
                  const SizedBox(height: 12),
                  if (_status != null) ...[
                    _buildStatusCard(_status!),
                    const SizedBox(height: 12),
                    Center(
                      child: TextButton.icon(
                        onPressed: () {
                          _pollTimer?.cancel();
                          _ticketNoController.clear();
                          setState(() => _status = null);
                        },
                        icon: const Icon(Icons.confirmation_number_outlined, size: 18),
                        label: Text(tr(context, 'Track a different ticket')),
                      ),
                    ),
                  ] else
                    _buildLookupCard(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLookupCard() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: context.vf.card,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 12, offset: const Offset(0, 4))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr(context, 'Track Your Vehicle'), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(tr(context, 'Enter or scan your ticket number to see live status.'), style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
          const SizedBox(height: 16),
          TextField(
            controller: _ticketNoController,
            enabled: !_loading,
            decoration: InputDecoration(
              labelText: tr(context, 'Ticket Number'),
              prefixIcon: Icon(Icons.confirmation_number_outlined),
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _lookup(),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _loading ? null : _scanTicket,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: Text(tr(context, 'Scan')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton(
                  onPressed: _loading ? null : _lookup,
                  child: _loading
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(tr(context, 'Check Status')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard(TicketStatusResponse data) {
    if (data.ticketFree) {
      return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [context.vf.warningSoft, context.vf.card],
            begin: AlignmentDirectional.topStart,
            end: AlignmentDirectional.bottomEnd,
          ),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: context.vf.warningSoft),
        ),
        child: Column(
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(color: context.vf.warningSoft, shape: BoxShape.circle),
              child: Icon(Icons.info_outline_rounded, color: context.vf.warning, size: 28),
            ),
            const SizedBox(height: 14),
            Text(tr(context, "This ticket hasn't been used yet"), style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              tr(context, 'No vehicle has been checked in against this ticket at {place} yet.', {'place': _selectedLocation?.name ?? tr(context, 'this property')}),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: context.vf.textSecondary, height: 1.4),
            ),
          ],
        ),
      );
    }

    final color = _statusColor(data.status);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [color.withValues(alpha: 0.12), context.vf.card],
              begin: AlignmentDirectional.topStart,
              end: AlignmentDirectional.bottomEnd,
            ),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: color.withValues(alpha: 0.35)),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 12, offset: const Offset(0, 4))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: color.withValues(alpha: 0.15), shape: BoxShape.circle),
                    child: Icon(Icons.directions_car, color: color),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(_statusLabel(data.status), style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: color)),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(_friendlyMessage(data.status), style: const TextStyle(fontSize: 14)),
              if (data.plateNo != null) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(color: context.vf.card, borderRadius: BorderRadius.circular(10)),
                  child: Text(
                      [
                        [data.vehicleColor, data.vehicleMake, data.vehicleModel]
                            .where((s) => s != null && s.isNotEmpty)
                            .join(' '),
                        data.plateNo,
                      ].where((s) => s != null && s.isNotEmpty).join(' · '),
                      style: TextStyle(color: context.vf.textSecondary, fontSize: 13, fontWeight: FontWeight.w600)),
                ),
              ],
              if (data.parkingLocation != null && (data.status == 'RECEIVED' || data.status == 'REQUESTED')) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(Icons.local_parking, size: 18, color: context.vf.textSecondary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(tr(context, 'Parked at {place}', {'place': data.parkingLocation}),
                          style: TextStyle(color: context.vf.textPrimary, fontSize: 13, fontWeight: FontWeight.w600)),
                    ),
                  ],
                ),
              ],
              if (data.paymentMethod != null && data.paymentMethod!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(tr(context, 'Payment: {method}', {'method': data.paymentMethod}), style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
              ],
              if (data.status == 'RECEIVED') ...[
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: ElevatedButton.icon(
                    onPressed: _requesting ? null : _requestPickup,
                    icon: const Icon(Icons.local_shipping_outlined),
                    label: Text(_requesting ? tr(context, 'Requesting...') : tr(context, 'Request My Car')),
                  ),
                ),
                const SizedBox(height: 10),
                _buildWashRow(data),
              ],
            ],
          ),
        ),
        if (data.status == 'ONTHEWAY') ...[
          const SizedBox(height: 14),
          LiveTrackingCard(data: data, onRefresh: _refreshStatus),
        ],
      ],
    );
  }
}

// Wraps the picker's result so "no selection" (dismissed) and "explicitly picked home property"
// are distinguishable - both null-ish otherwise.
class _LocationPickResult {
  final PublicCompanyOption? location;
  const _LocationPickResult(this.location);
}

class _LocationPickerSheet extends StatefulWidget {
  final List<PublicCompanyOption> locations;
  final String? homeTenantCode;
  final PublicCompanyOption? current;
  final Future<PublicCompanyOption?> Function() onDetect;

  const _LocationPickerSheet({
    required this.locations,
    required this.homeTenantCode,
    required this.current,
    required this.onDetect,
  });

  @override
  State<_LocationPickerSheet> createState() => _LocationPickerSheetState();
}

class _LocationPickerSheetState extends State<_LocationPickerSheet> {
  bool _detecting = false;
  bool _noMatchFound = false;

  Future<void> _detect() async {
    setState(() {
      _detecting = true;
      _noMatchFound = false;
    });
    final nearest = await widget.onDetect();
    if (!mounted) return;
    if (nearest != null) {
      final isHome = nearest.code == widget.homeTenantCode;
      Navigator.of(context).pop(_LocationPickResult(isHome ? null : nearest));
      return;
    }
    setState(() {
      _detecting = false;
      _noMatchFound = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.35,
          maxChildSize: 0.9,
          expand: false,
          builder: (context, scrollController) => Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(width: 40, height: 4, decoration: BoxDecoration(color: context.vf.line, borderRadius: BorderRadius.circular(2))),
                ),
                const SizedBox(height: 16),
                Text(tr(context, 'Which property are you at?'), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(
                  tr(context, 'Picking a property looks up tickets there instead of your home property.'),
                  style: TextStyle(fontSize: 12.5, color: context.vf.textSecondary),
                ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: _detecting ? null : _detect,
                  icon: _detecting
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.my_location, size: 18),
                  label: Text(_detecting ? tr(context, 'Detecting...') : tr(context, 'Detect automatically (GPS)')),
                ),
                if (_noMatchFound) ...[
                  const SizedBox(height: 8),
                  Text(
                    "Couldn't detect a property nearby - please pick one below.",
                    style: TextStyle(fontSize: 12, color: context.vf.warning),
                  ),
                ],
                const SizedBox(height: 10),
                Expanded(
                  child: widget.locations.isEmpty
                      ? Center(child: Text(tr(context, 'No properties available.'), style: TextStyle(color: context.vf.textSecondary)))
                      : ListView.builder(
                          controller: scrollController,
                          itemCount: widget.locations.length,
                          itemBuilder: (context, index) {
                            final loc = widget.locations[index];
                            final isHome = loc.code == widget.homeTenantCode;
                            final isSelected = widget.current?.code == loc.code || (widget.current == null && isHome);
                            return ListTile(
                              onTap: () => Navigator.of(context).pop(_LocationPickResult(isHome ? null : loc)),
                              leading: Icon(
                                isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
                                color: isSelected ? Theme.of(context).colorScheme.primary : context.vf.textSecondary,
                              ),
                              title: Text(loc.name),
                              subtitle: isHome ? Text(tr(context, 'Your property'), style: TextStyle(fontSize: 12)) : null,
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
