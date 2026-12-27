// lib/pages/dashboard_page.dart
//
// The real Valet Desk screen - ported from the web app's core workflow
// (frontend/FS-ValetFusion/src/pages/DashboardPage.tsx): scan a ticket, then branch on its
// status (FREE -> receive; RECEIVED -> request; REQUESTED -> dispatch; ONTHEWAY or ARRIVED ->
// confirm delivery; "Arrived in Lobby" on the On the way list), against the same backend contract as the web and
// desktop-Lobby flow (POST /v1/parking-vehicles/{id}/arrive, etc). Role-aware: LOBBY and
// KEY_CONTROLLER get the simplified scan-only desk (no "receive a new vehicle" form), matching
// isSimplifiedDesk on the web.




import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../components/charge_note_line.dart';
import '../components/condition_photos.dart';
import '../components/confirm_dialog.dart';
import '../components/desk_board.dart';
import '../components/engagement/engagement_scope.dart';
import '../components/guest_tracking_qr_sheet.dart';
import '../components/key_tag.dart';
import '../components/layout/app_layout.dart';
import '../components/live_tracking_card.dart';
import '../components/pending_sync_banner.dart';
import '../components/slot_picker.dart';
import '../components/ticket_scan.dart';
import '../components/undo_step_dialog.dart';
import '../components/wash_requests_section.dart';
import '../components/master_suggest_field.dart';
import '../services/authentication_service.dart';
import '../services/offline_queue.dart';
import '../services/desk_links.dart';
import '../services/valet_service.dart';
import 'condition_compare_page.dart';
import 'damage_marking_page.dart';
import 'driver_receive_page.dart';
import 'parking_occupancy_page.dart';
import '../theme/app_theme.dart';
import '../l10n/app_strings.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  final ValetService _valetService = ValetService();

  final _ticketNoController = TextEditingController();
  final _ticketNoFocusNode = FocusNode();

  // LOBBY or KEY_CONTROLLER. Starts true so those roles never see the full entry form flash up
  // while the roles are still being read; the full desk turns it off in _loadRoles.
  bool _isSimplifiedDesk = true;
  bool _isDriver = false;
  bool _canMarkDamage = false; // Key Controller / staff yes, Lobby no (client rule)
  bool _rolesLoaded = false;
  late final Future<void> _rolesReady;
  DeskSettings _settings = const DeskSettings(); // company desk options, defaults until loaded

  bool _loading = false;
  DashboardDetails? _dashboard;
  // Received and still parked - the step before Requested, listed alongside it only when the
  // company turned on showReceivedInRequested.
  List<TicketStatusResponse> _parked = [];
  List<Shop> _shopsList = [];
  List<ServiceType> _serviceTypesList = [];

  // "New Vehicle Entry" form - only shown for a FREE ticket on the full desk.
  bool _showEntryForm = false;
  final _vpaInController = TextEditingController();
  final _plateNoController = TextEditingController();
  final _vehicleMakeController = TextEditingController();
  final _vehicleModelController = TextEditingController();
  final _vehicleColorController = TextEditingController();
  final _bayNoController = TextEditingController();
  final _commentsController = TextEditingController();
  int? _selectedServiceTypeId;
  AvailableSlot? _entrySlot; // slot picked in the entry form; null = typed bay / none
  // Brand / Colour on the desk form must be picked from the masters (client rule) - see _saveEntry.
  final _makeFieldKey = GlobalKey<MasterSuggestFieldState>();
  final _colorFieldKey = GlobalKey<MasterSuggestFieldState>();
  final Set<String> _arriving = {}; // tickets with an "Arrived in Lobby" call in flight

  @override
  void initState() {
    super.initState();
    _rolesReady = _loadRoles();
    _fetchDashboard();
    _fetchLookups();
    _loadDeskSettings();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ticketNoFocusNode.requestFocus();
      _openLinkedTicket();
    });
    DeskLinks.pendingTicket.addListener(_openLinkedTicket);
  }

  // A notification asked for a ticket (see notifications_inbox_page.dart) - look it up.
  void _openLinkedTicket() {
    if (!mounted || !_rolesLoaded || _isDriver || DeskLinks.pendingTicket.value == null) return;
    _ticketNoController.text = DeskLinks.take()!;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _lookupTicket();
    });
  }

  @override
  void dispose() {
    DeskLinks.pendingTicket.removeListener(_openLinkedTicket);
    _ticketNoController.dispose();
    _ticketNoFocusNode.dispose();
    _vpaInController.dispose();
    _plateNoController.dispose();
    _vehicleMakeController.dispose();
    _vehicleModelController.dispose();
    _vehicleColorController.dispose();
    _bayNoController.dispose();
    _commentsController.dispose();
    super.dispose();
  }

  Future<void> _loadRoles() async {
    // Never throw: ticket lookups await this future, so a corrupt stored user must fall back to no roles.
    var roles = <String>[];
    try {
      final prefs = await SharedPreferences.getInstance();
      final userStr = prefs.getString(AuthenticationService.userKey);
      if (userStr != null) roles = List<String>.from(jsonDecode(userStr)['roles'] ?? []);
    } catch (_) {
      roles = <String>[];
    }
    if (!mounted) return;
    setState(() {
      _isSimplifiedDesk = roles.contains('LOBBY') || roles.contains('KEY_CONTROLLER');
      _isDriver = roles.contains('DRIVER') || roles.contains('GATE_SCANNER');
      _canMarkDamage = rolesCanMarkDamage(roles);
      _rolesLoaded = true;
    });
    _openLinkedTicket();
  }

  Future<void> _fetchDashboard() async {
    try {
      final data = await _valetService.fetchDashboardDetails();
      if (mounted) setState(() => _dashboard = data);
    } catch (_) {
      // Non-fatal - the stat strip just stays empty; the scan flow doesn't depend on it.
    }
    if (!_settings.showReceivedInRequested) {
      if (mounted && _parked.isNotEmpty) setState(() => _parked = []);
      return;
    }
    try {
      final parked = await _valetService.fetchByStatus('RECEIVED');
      // Newest first - the car just taken from the guest is the one staff are looking for.
      parked.sort((a, b) => (b.parkingInTime ?? '').compareTo(a.parkingInTime ?? ''));
      if (mounted) setState(() => _parked = parked);
    } catch (_) {}
  }

  Future<void> _fetchLookups() async {
    try {
      final shops = await _valetService.fetchShops();
      if (mounted) setState(() => _shopsList = shops);
    } catch (_) {}
    try {
      final types = await _valetService.fetchServiceTypes();
      if (mounted) {
        setState(() {
          _serviceTypesList = types;
          _selectedServiceTypeId = _settings.defaultTypeIn(types);
        });
      }
    } catch (_) {}
  }

  // Never fails - fetchDeskSettings falls back to all-off. Re-reads the received list when the
  // company shows it under Requested.
  Future<void> _loadDeskSettings() async {
    final settings = await _valetService.fetchDeskSettings();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _selectedServiceTypeId = settings.defaultTypeIn(_serviceTypesList);
    });
    if (settings.showReceivedInRequested) _fetchDashboard();
  }

  // [message] is an English key (translated here, after the mounted check) or a server message
  // (no Arabic entry, so it shows as-is).
  void _showSnack(String message, {bool error = false, Map<String, Object?> args = const {}}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(tr(context, message, args)),
      backgroundColor: error ? context.vf.danger : context.vf.success,
    ));
  }

  // Every desk step goes through the offline queue (plan E13): sent now with an Idempotency-Key,
  // or - with no signal - kept on the phone and sent automatically with that same key.
  Future<SendOutcome> _send(String type, int parkingVehicleId, String label, [Map<String, dynamic> extra = const {}]) =>
      OfflineQueue.instance.sendOrQueue(type: type, payload: {'parkingVehicleId': parkingVehicleId, ...extra}, label: label);

  void _queuedSnack(String what, [Map<String, Object?> args = const {}]) {
    if (!mounted) return;
    _showSnack('No signal - {what} saved on this phone and will be sent automatically.', args: {'what': tr(context, what, args)});
  }

  // Key tag QR on a car that's already in: scan the hook's tag and save it as the key holder.
  Future<String?> _scanAndSetKeyHolder(TicketStatusResponse data) async {
    if (data.parkingVehicleId == null) return null;
    final tag = await scanKeyTag(context);
    if (tag == null) return null;
    try {
      final outcome = await _send('key_holder', data.parkingVehicleId!, 'Key holder $tag for ticket ${data.ticketNo}',
          {'keyHolderNo': tag});
      outcome.queued
          ? _queuedSnack('key holder {tag}', {'tag': tag})
          : _showSnack('Ticket {no}: key holder set to {tag}', args: {'no': data.ticketNo, 'tag': tag});
      return tag;
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
      return null;
    }
  }

  // Undo last step (mistaken request / dispatch / arrival / handover) - see undo_step_dialog.dart.
  Future<void> _undoStep(TicketStatusResponse data, String status) async {
    if (data.parkingVehicleId == null) return;
    final message = await showUndoStepDialog(context,
        parkingVehicleId: data.parkingVehicleId!, ticketNo: data.ticketNo, plateNo: data.plateNo, status: status);
    if (message == null) return;
    _showSnack(message);
    _ticketNoController.clear();
    _fetchDashboard();
    _ticketNoFocusNode.requestFocus();
  }

  void _resetEntryForm() {
    _vpaInController.clear();
    _plateNoController.clear();
    _vehicleMakeController.clear();
    _vehicleModelController.clear();
    _vehicleColorController.clear();
    _bayNoController.clear();
    _commentsController.clear();
    setState(() {
      _showEntryForm = false;
      _entrySlot = null;
      _selectedServiceTypeId = _settings.defaultTypeIn(_serviceTypesList);
    });
  }

  // Camera scan of the ticket QR / barcode - fills the field and runs the same lookup as Submit.
  Future<void> _scanTicket() async {
    final ticketNo = await scanTicket(context);
    if (ticketNo == null || !mounted) return;
    _ticketNoController.text = ticketNo;
    await _lookupTicket();
  }

  /// Quick receive: receive the free ticket now (plate PENDING) and open the usual request box.
  Future<void> _quickReceiveAndRequest(String ticketNo) async {
    final ok = await showConfirmDialog(
      context,
      title: tr(context, 'Receive and request ticket {no}?', {'no': ticketNo}),
      message: tr(context,
          'This ticket has not been received yet - the car is probably still being parked. Receive it now and request it for the guest? The car details stay empty until the valet enters them.'),
      confirmLabel: tr(context, 'Receive & request'),
    );
    if (!ok || !mounted) return;
    setState(() => _loading = true);
    try {
      await _valetService.quickReceive(ticketNo);
      final data = await _valetService.checkTicketStatus(ticketNo);
      if (!mounted) return;
      setState(() => _showEntryForm = false);
      _fetchDashboard();
      await _openRequestDialog(data);
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _lookupTicket() async {
    final ticketNo = _ticketNoController.text.trim();
    if (ticketNo.isEmpty) return;

    setState(() => _loading = true);
    try {
      await _rolesReady;
      final data = await _valetService.checkTicketStatus(ticketNo);

      if (data.ticketFree) {
        if (_isSimplifiedDesk) {
          // Not received yet: the car is probably still being parked - offer to receive it now
          // and request it for the guest (the valet enters the details later).
          if (mounted) setState(() => _loading = false);
          await _quickReceiveAndRequest(ticketNo);
          return;
        }
        setState(() => _showEntryForm = true);
        return;
      }

      // Quick-received earlier (plate PENDING): never block the next step - a requested car must
      // still be dispatchable by scanning it. Just say the details are still to come (the valet
      // fills them in from the driver app).
      if (data.detailsPending && mounted) {
        _showSnack(tr(context, 'Ticket {no}: car details not entered yet (plate PENDING).', {'no': data.ticketNo}));
      }

      switch (data.status) {
        case 'RECEIVED':
          // Key just handed over and nobody has recorded where the car is yet - mark the slot
          // first; otherwise carry on to the request/payment step as before. Not for a
          // quick-received car: it is still being parked and the guest wants it now.
          if (!data.detailsPending && (data.bayNo == null || data.bayNo!.trim().isEmpty) && data.parkingLocation == null) {
            await _openParkSheet(data);
          } else {
            await _openRequestDialog(data);
          }
          break;
        case 'REQUESTED':
          await _openDispatchDialog(data);
          break;
        // Scanning a car that is still on the way goes straight to the handover (client request,
        // ONTHEWAY -> DELIVERED is allowed by the backend); "Arrived in Lobby" on the On the way
        // list marks the arrival on its own.
        case 'ONTHEWAY':
        case 'ARRIVED':
          await _openDeliveryDialog(data);
          break;
        case 'DELIVERED':
          _showSnack('This ticket has already been delivered!');
          break;
      }
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveEntry() async {
    final ticketNo = _ticketNoController.text.trim();
    final missing = <String>[];
    if (ticketNo.isEmpty) missing.add(tr(context, 'Ticket Number'));
    if (_vpaInController.text.trim().isEmpty) missing.add(tr(context, 'VPA-In'));
    if (_plateNoController.text.trim().isEmpty) missing.add(tr(context, 'Plate Number'));
    // Hidden Service Type: nothing is sent and the server applies its default (Standard).
    if (_settings.showServiceType && _selectedServiceTypeId == null) missing.add(tr(context, 'Service Type'));

    if (missing.isNotEmpty) {
      _showSnack('Please fill: {fields}', args: {'fields': missing.join(', ')}, error: true);
      return;
    }
    // No free text for Brand / Colour here - only names from the master lists (when they loaded).
    final notPicked = <String>[
      if (!(_makeFieldKey.currentState?.isValid ?? true)) tr(context, 'Brand'),
      if (!(_colorFieldKey.currentState?.isValid ?? true)) tr(context, 'Color'),
    ];
    if (notPicked.isNotEmpty) {
      _showSnack('Pick {fields} from the list - typed text is not accepted.',
          args: {'fields': notPicked.join(', ')}, error: true);
      return;
    }
    _makeFieldKey.currentState?.normalise();
    _colorFieldKey.currentState?.normalise();

    final slot = _settings.showSlotPicker ? _entrySlot : null;
    setState(() => _loading = true);
    try {
      await _valetService.receiveVehicle(
        ticketNo: ticketNo,
        vpaIn: _vpaInController.text.trim(),
        plateNo: _plateNoController.text.trim(),
        bayNo: slot != null || _bayNoController.text.trim().isEmpty ? null : _bayNoController.text.trim(),
        vehicleMake: _vehicleMakeController.text.trim().isEmpty ? null : _vehicleMakeController.text.trim(),
        vehicleModel: _vehicleModelController.text.trim().isEmpty ? null : _vehicleModelController.text.trim(),
        vehicleColor: _vehicleColorController.text.trim().isEmpty ? null : _vehicleColorController.text.trim(),
        serviceType: _settings.showServiceType ? _selectedServiceTypeId : null,
        requestedRemarks: _commentsController.text.trim().isEmpty ? null : _commentsController.text.trim(),
      );
      if (slot != null) {
        // Claim the chosen slot for the car we just received.
        try {
          final received = await _valetService.checkTicketStatus(ticketNo);
          final message = await _valetService.recordParkDetails(
            parkingVehicleId: received.parkingVehicleId!,
            slotId: slot.slotId,
          );
          _showSnack('Vehicle received - {message}', args: {'message': message});
        } catch (e) {
          _showSnack('Vehicle received, but the slot was not saved: {error}. Scan the ticket again to pick a slot.',
              args: {'error': e.toString().replaceAll('Exception: ', '')}, error: true);
        }
      } else {
        _showSnack('Vehicle received successfully!');
      }
      final vehicleText = [
        _vehicleColorController.text.trim(),
        _vehicleMakeController.text.trim(),
        _vehicleModelController.text.trim(),
        _plateNoController.text.trim(),
      ].where((s) => s.isNotEmpty).join(' · ');
      _ticketNoController.clear();
      _resetEntryForm();
      _fetchDashboard();
      // Guest is still at the stand - let them scan straight to this car's live status.
      if (mounted && _settings.showGuestQrOnReceive) {
        await GuestTrackingQr.show(context, ticketNo: ticketNo, vehicleText: vehicleText);
      }
      _ticketNoFocusNode.requestFocus();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  // Every received (parked) car - where it is, since when, and its guest QR - one tap from the
  // desk for drivers, lobby and key controllers, not just the admin home.
  Widget _parkedAction() => IconButton(
        icon: const Icon(Icons.vpn_key_outlined),
        tooltip: tr(context, 'Received vehicles'),
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ParkingOccupancyPage())),
      );

  // ── Park sheet (RECEIVED, no slot yet) ─────────────────────────────────
  // The Key Controller (or desk) records where the car was parked: a typed Bay No by default, or -
  // when the company turned on showSlotPicker - the nearest free slot pre-selected (pick another
  // or type a bay).
  Future<void> _openParkSheet(TicketStatusResponse data) async {
    if (data.parkingVehicleId == null) return;
    final bayController = TextEditingController();
    final keyController = TextEditingController(text: data.keyHolderNo ?? '');
    final pickerKey = GlobalKey<SlotPickerState>();
    final usePicker = _settings.showSlotPicker;
    AvailableSlot? slot;
    bool saving = false;
    final car = [data.vehicleColor, data.vehicleMake, data.vehicleModel].where((s) => s != null && s.isNotEmpty).join(' ');

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(builder: (context, setSheetState) {
        Future<void> save() async {
          if (!usePicker) slot = null;
          if (slot == null && bayController.text.trim().isEmpty) {
            _showSnack(usePicker ? 'Pick a slot or type the bay' : 'Type the Bay No', error: true);
            return;
          }
          setSheetState(() => saving = true);
          try {
            final outcome = await _send('park_details', data.parkingVehicleId!, 'Parking location for ticket ${data.ticketNo}', {
              if (slot != null) 'slotId': slot!.slotId,
              if (slot == null) 'bayNo': bayController.text.trim(),
              if (keyController.text.trim().isNotEmpty) 'keyHolderNo': keyController.text.trim(),
            });
            if (sheetContext.mounted) Navigator.of(sheetContext).pop();
            outcome.queued
                ? _queuedSnack('parking for ticket {no}', {'no': data.ticketNo})
                : (outcome.message == null
                    ? _showSnack('Ticket {no}: Parked', args: {'no': data.ticketNo})
                    : _showSnack('Ticket {no}: {message}', args: {'no': data.ticketNo, 'message': outcome.message}));
            _ticketNoController.clear();
            _ticketNoFocusNode.requestFocus();
          } catch (e) {
            final msg = e.toString().replaceAll('Exception: ', '');
            _showSnack(msg, error: true);
            if (msg.contains('just taken')) pickerKey.currentState?.reload();
          } finally {
            if (context.mounted) setSheetState(() => saving = false);
          }
        }

        return Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.of(context).viewInsets.bottom),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(tr(context, 'Where is this car parked?'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text('${tr(context, 'Ticket {no}', {'no': data.ticketNo})} · ${data.plateNo ?? '-'}${car.isEmpty ? '' : ' · $car'}',
                    style: TextStyle(color: context.vf.textSecondary)),
                const SizedBox(height: 16),
                if (usePicker)
                  SlotPicker(key: pickerKey, bayController: bayController, onChanged: (s) => slot = s)
                else
                  TextField(
                    controller: bayController,
                    autofocus: true,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      labelText: tr(context, 'Bay No *'),
                      hintText: tr(context, 'e.g. B2-14'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                const SizedBox(height: 10),
                TextField(
                  controller: keyController,
                  decoration: InputDecoration(
                    labelText: tr(context, 'Key Holder Number'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                    suffixIcon: ScanKeyTagSuffix(controller: keyController),
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 46,
                  child: ElevatedButton.icon(
                    onPressed: saving ? null : save,
                    icon: const Icon(Icons.local_parking),
                    label: Text(tr(context, saving ? 'Saving...' : 'Save Parking Location')),
                  ),
                ),
                TextButton(
                  onPressed: saving
                      ? null
                      : () {
                          Navigator.of(sheetContext).pop();
                          _openRequestDialog(data);
                        },
                  child: Text(tr(context, 'Skip - request the car instead')),
                ),
              ],
            ),
          ),
        );
      }),
    );
    bayController.dispose();
    keyController.dispose();
  }

  // ── Request dialog (RECEIVED -> REQUESTED) ──────────────────────────────
  // A ticket a shop already validated shows only "Validated at <shop>" and its charge - the desk
  // cannot change it and the request sends no shop fields (the server keeps the validation and
  // prices it). Otherwise, when the company allows it, picking an outlet shows that shop's
  // charge (often 0); None keeps the normal charge.
  Future<void> _openRequestDialog(TicketStatusResponse data) async {
    final bool validated = data.shopId != null;
    final bool outletPicker = !validated && _settings.allowOutletOnRequest;
    int? selectedShopId;
    double parkingCharge = data.parkingCharge ?? 0;
    final fullCharge = data.parkingCharge ?? 0;
    String? paymentMethod;
    final shopRemarksController = TextEditingController();
    bool dialogLoading = false;
    bool previewing = false;
    int previewSeq = 0; // only the latest outlet change may set the charge
    String? keyHolder = data.keyHolderNo;
    final shops = _shopsList;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(builder: (context, setDialogState) {
          // A different amount can change what the guest pays with - ask again.
          void setCharge(double charge) {
            if (charge != parkingCharge) paymentMethod = null;
            parkingCharge = charge;
          }

          Future<void> onOutletChange(int? shopId) async {
            final seq = ++previewSeq;
            setDialogState(() {
              selectedShopId = shopId;
              previewing = false;
              if (shopId == null) {
                setCharge(fullCharge);
              } else {
                previewing = data.parkingVehicleId != null;
              }
            });
            if (!previewing) return;
            try {
              final charge = await _valetService.previewShopCharge(
                parkingVehicleId: data.parkingVehicleId!,
                shopId: shopId!,
              );
              if (seq != previewSeq || !context.mounted) return; // a newer change won
              setDialogState(() {
                setCharge(charge);
                previewing = false;
              });
            } catch (e) {
              if (seq != previewSeq || !context.mounted) return;
              _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
              setDialogState(() {
                selectedShopId = null;
                setCharge(fullCharge);
                previewing = false;
              });
            }
          }

          Future<void> onRequest() async {
            if (parkingCharge > 0 && (paymentMethod == null || paymentMethod!.isEmpty)) {
              _showSnack('Please select a payment method (Cash / Card)', error: true);
              return;
            }
            setDialogState(() => dialogLoading = true);
            try {
              final outcome = await _send('request', data.parkingVehicleId!, 'Request for ticket ${data.ticketNo}', {
                'requestedRemarks': 'Vehicle Requested',
                'parkingCharge': parkingCharge,
                // Shop fields only when the desk could pick an outlet - never for a validated ticket.
                if (outletPicker) ...{
                  'shopId': ?selectedShopId,
                  'shopRemarks': selectedShopId == null ? '' : shopRemarksController.text.trim(),
                },
                'paymentMethod': ?paymentMethod,
              });
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              if (outcome.queued) {
                _queuedSnack('the request for ticket {no}', {'no': data.ticketNo});
              } else if (outcome.charge != null) {
                // The server re-prices the ticket - show what was actually saved.
                _showSnack('Vehicle requested - charge {amount}', args: {'amount': outcome.charge!.toStringAsFixed(2)});
              } else {
                _showSnack('Vehicle requested successfully!');
              }
              _ticketNoController.clear();
              _fetchDashboard();
              _ticketNoFocusNode.requestFocus();
            } catch (e) {
              _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
            } finally {
              if (context.mounted) setDialogState(() => dialogLoading = false);
            }
          }

          return AlertDialog(
            title: Text(tr(context, 'Payment Details')),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _kv('Ticket No', data.ticketNo),
                  _kv('Plate No', data.plateNo ?? '-'),
                  _kv('Parking Charge', previewing ? '...' : parkingCharge.toStringAsFixed(2)),
                  // Why the server's charge is what it is - not for an outlet the desk picked here.
                  if (selectedShopId == null && !previewing) ChargeNoteLine(data.chargeNote),
                  Row(
                    children: [
                      Text(tr(context, 'Key hook'), style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
                      const Spacer(),
                      Text(keyHolder == null || keyHolder!.isEmpty ? '-' : keyHolder!,
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                      IconButton(
                        tooltip: tr(context, 'Scan key tag'),
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.qr_code_scanner, size: 20),
                        onPressed: dialogLoading
                            ? null
                            : () async {
                                final tag = await _scanAndSetKeyHolder(data);
                                if (tag != null) setDialogState(() => keyHolder = tag);
                              },
                      ),
                    ],
                  ),
                  // Key controller can record existing damage on a parked car here too (not Lobby).
                  if (_canMarkDamage)
                    DamageMarkingButton(parkingVehicleId: data.parkingVehicleId, ticketNo: data.ticketNo, subtitle: data.plateNo),
                  if (validated) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: context.vf.successSoft,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: context.vf.successSoft),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.check_circle, color: context.vf.success, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              tr(context, 'Validated at {shop}', {'shop': data.shopName ?? tr(context, 'Shop')}) +
                                  (data.shopValidateTime != null ? ' • ${data.shopValidateTime}' : ''),
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (outletPicker) ...[
                    const SizedBox(height: 8),
                    Text(tr(context, 'Outlet'), style: const TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 6),
                    // Keyed on the selection so a reset (failed preview) shows.
                    DropdownButtonFormField<int?>(
                      key: ValueKey('outlet-$selectedShopId'),
                      initialValue: selectedShopId,
                      isExpanded: true,
                      decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                      items: [
                        DropdownMenuItem<int?>(value: null, child: Text(tr(context, '-- Select Outlet --'))),
                        ...shops.map((s) => DropdownMenuItem<int?>(value: s.id, child: Text(s.shopName))),
                      ],
                      onChanged: dialogLoading ? null : onOutletChange,
                    ),
                  ],
                  if (outletPicker && selectedShopId != null) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: shopRemarksController,
                      maxLines: 2,
                      decoration: InputDecoration(
                        labelText: tr(context, 'Shop Remarks'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: '${tr(context, 'Payment Method')}  ', style: const TextStyle(fontWeight: FontWeight.w600)),
                        if (parkingCharge > 0) TextSpan(text: '*', style: TextStyle(color: context.vf.danger)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  // Keyed too: a charge change clears the method, and Card only exists above 0.
                  DropdownButtonFormField<String>(
                    key: ValueKey('payment-$paymentMethod-${parkingCharge > 0}'),
                    initialValue: paymentMethod,
                    decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                    items: [
                      DropdownMenuItem(value: null, child: Text(tr(context, '-- Select Payment Method --'))),
                      DropdownMenuItem(value: 'Cash', child: Text(tr(context, 'Cash'))),
                      if (parkingCharge > 0) DropdownMenuItem(value: 'Card', child: Text(tr(context, 'Card'))),
                    ],
                    onChanged: (v) => setDialogState(() => paymentMethod = v),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr(context, 'Cancel'))),
              ElevatedButton(
                // No request while a shop charge is still being worked out.
                onPressed: dialogLoading || previewing ? null : onRequest,
                child: dialogLoading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(tr(context, 'Request')),
              ),
            ],
          );
        });
      },
    );
  }

  // ── Dispatch dialog (REQUESTED -> ONTHEWAY) ─────────────────────────────
  // Key Controller types the driver's Employee ID (VPA) - the default, focused straight away (client
  // request) - or switches to "Choose from driver list" to assign an available Driver instead. The
  // list option only shows when drivers were returned.
  Future<void> _openDispatchDialog(TicketStatusResponse data) async {
    final vpaOutController = TextEditingController();
    bool dialogLoading = false;
    bool driversLoading = true;
    List<DriverOption> drivers = [];
    DriverOption? selectedDriver;
    bool manualEntry = true;

    try {
      drivers = await _valetService.fetchAvailableDrivers();
      selectedDriver = drivers.where((d) => d.suggested).firstOrNull;
    } catch (_) {
      // Non-fatal - just falls back to manual entry below.
    }
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(builder: (context, setDialogState) {
          driversLoading = false;
          if (drivers.isEmpty) manualEntry = true;

          Future<void> onDispatch() async {
            if (!manualEntry && selectedDriver == null) {
              _showSnack('Please select a driver', error: true);
              return;
            }
            if (manualEntry && vpaOutController.text.trim().isEmpty) {
              _showSnack('Please enter Employee ID', error: true);
              return;
            }
            setDialogState(() => dialogLoading = true);
            try {
              final outcome = await _send('dispatch', data.parkingVehicleId!, 'Dispatch of ticket ${data.ticketNo}', {
                if (!manualEntry) 'driverId': selectedDriver!.id,
                if (manualEntry) 'vpaOut': vpaOutController.text.trim(),
              });
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              outcome.queued
                  ? _queuedSnack('the dispatch of ticket {no}', {'no': data.ticketNo})
                  : _showSnack('Vehicle dispatched successfully!');
              _ticketNoController.clear();
              _fetchDashboard();
              _ticketNoFocusNode.requestFocus();
            } catch (e) {
              _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
            } finally {
              setDialogState(() => dialogLoading = false);
            }
          }

          return AlertDialog(
            title: Text(tr(context, 'Dispatch Vehicle')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _kv('Ticket No', data.ticketNo),
                _kv('Plate No', data.plateNo ?? '-'),
                if (data.paymentMethod != null && data.paymentMethod!.isNotEmpty)
                  _kv('Payment', data.paymentMethod!),
                const SizedBox(height: 12),
                if (driversLoading)
                  const Center(child: CircularProgressIndicator())
                else if (!manualEntry) ...[
                  DropdownButtonFormField<DriverOption>(
                    initialValue: selectedDriver,
                    decoration: InputDecoration(
                      labelText: tr(context, 'Assign Driver'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    // On-duty drivers come first (server order); break / off duty are marked.
                    items: drivers
                        .map((d) => DropdownMenuItem(
                              value: d,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: d.offDuty
                                          ? context.vf.textSecondary
                                          : (d.onBreak ? context.vf.warning : context.vf.success),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text('${d.name}  (${d.loadLabel})',
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: d.offDuty ? context.vf.textSecondary : null)),
                                  ),
                                ],
                              ),
                            ))
                        .toList(),
                    onChanged: (v) => setDialogState(() => selectedDriver = v),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => setDialogState(() => manualEntry = true),
                    child: Text(tr(context, 'Enter Employee ID manually instead')),
                  ),
                ] else ...[
                  TextField(
                    controller: vpaOutController,
                    autofocus: true,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) {
                      if (!dialogLoading) onDispatch();
                    },
                    decoration: InputDecoration(
                      labelText: tr(context, 'Employee ID'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (drivers.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      onPressed: () => setDialogState(() => manualEntry = false),
                      icon: const Icon(Icons.list_alt, size: 18),
                      label: Text(tr(context, 'Choose from driver list')),
                    ),
                  ],
                ],
              ],
            ),
            actions: [
              TextButton.icon(
                onPressed: dialogLoading ? null : () { Navigator.of(dialogContext).pop(); _undoStep(data, 'REQUESTED'); },
                icon: const Icon(Icons.undo, size: 18),
                label: Text(tr(context, 'Undo request')),
                style: TextButton.styleFrom(foregroundColor: context.vf.textSecondary),
              ),
              TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr(context, 'Cancel'))),
              ElevatedButton(
                onPressed: dialogLoading ? null : onDispatch,
                child: dialogLoading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(tr(context, 'Dispatch')),
              ),
            ],
          );
        });
      },
    );
  }

  // ── Arrived in Lobby (ONTHEWAY -> ARRIVED) ──────────────────────────────
  // The "Arrived in Lobby" button on an On the way row (desk list and Board lane): the same arrive
  // step the old Acknowledge Arrival dialog sent, then a refresh. The snackbar's UNDO puts the car
  // back on the way (same Undo last step dialog as before).
  Future<void> _markArrived(String ticketNo, int? parkingVehicleId, {String? plateNo}) async {
    if (ticketNo.isEmpty || _arriving.contains(ticketNo)) return;
    setState(() => _arriving.add(ticketNo));
    try {
      final id = parkingVehicleId ?? (await _valetService.checkTicketStatus(ticketNo)).parkingVehicleId;
      if (id == null) {
        _showSnack('Ticket {no} could not be found.', args: {'no': ticketNo}, error: true);
        return;
      }
      final outcome = await _send('arrive', id, 'Arrival of ticket $ticketNo');
      if (outcome.queued) {
        _queuedSnack('the arrival of ticket {no}', {'no': ticketNo});
      } else if (mounted) {
        final data = TicketStatusResponse(
            ticketNo: ticketNo, ticketFree: false, message: '', parkingVehicleId: id, plateNo: plateNo, status: 'ARRIVED');
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr(context, 'Ticket {no}: arrived in lobby - waiting for guest handover.', {'no': ticketNo})),
          backgroundColor: context.vf.success,
          duration: const Duration(seconds: 8),
          action: SnackBarAction(
            label: tr(context, 'UNDO'),
            textColor: AppColors.ink,
            onPressed: () => _undoStep(data, 'ARRIVED'),
          ),
        ));
      }
      await _fetchDashboard();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _arriving.remove(ticketNo));
    }
  }

  // ── Confirm Delivery dialog (ARRIVED, or ONTHEWAY direct -> DELIVERED) ──
  Future<void> _openDeliveryDialog(TicketStatusResponse data) async {
    bool dialogLoading = false;
    bool? keyChecked; // null: not scanned; true: tag matched; false: mismatch / no hook on record
    final onTheWay = data.status == 'ONTHEWAY';

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(builder: (context, setDialogState) {
          Future<void> onDelivered() async {
            setDialogState(() => dialogLoading = true);
            try {
              final outcome = await _send('deliver', data.parkingVehicleId!, 'Handover of ticket ${data.ticketNo}');
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              if (outcome.queued) {
                _queuedSnack('the handover of ticket {no}', {'no': data.ticketNo});
              } else if (mounted) {
                // this.context: the page - the dialog's own context is gone after the pop above.
                ScaffoldMessenger.of(this.context).showSnackBar(SnackBar(
                  content: Text(tr(this.context, 'Ticket {no} delivered', {'no': data.ticketNo})),
                  backgroundColor: this.context.vf.success,
                  duration: const Duration(seconds: 12),
                  action: SnackBarAction(
                    label: tr(this.context, 'UNDO'),
                    textColor: AppColors.ink,
                    onPressed: () => _undoStep(data, 'DELIVERED'),
                  ),
                ));
              }
              _ticketNoController.clear();
              _fetchDashboard();
              _ticketNoFocusNode.requestFocus();
            } catch (e) {
              _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
            } finally {
              setDialogState(() => dialogLoading = false);
            }
          }

          return AlertDialog(
            title: Text(tr(context, 'Confirm Delivery')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.directions_car, color: context.vf.success, size: 40),
                const SizedBox(height: 12),
                Text(
                  tr(context, 'Are you sure you want to mark this vehicle as delivered?'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Text(tr(context, 'Ticket No: {no}', {'no': data.ticketNo}), style: TextStyle(color: context.vf.textSecondary)),
                const SizedBox(height: 8),
                // Scan the tag on the key in hand - warns if it's from another car's hook.
                OutlinedButton.icon(
                  onPressed: dialogLoading
                      ? null
                      : () async {
                          final ok = await verifyKeyTag(context, expected: data.keyHolderNo, ticketNo: data.ticketNo);
                          setDialogState(() => keyChecked = ok);
                        },
                  icon: Icon(
                    keyChecked == null ? Icons.qr_code_scanner : (keyChecked! ? Icons.verified_rounded : Icons.warning_amber_rounded),
                    color: keyChecked == null ? null : (keyChecked! ? context.vf.success : context.vf.danger),
                  ),
                  label: Text(keyChecked == null
                      ? tr(context, 'Scan key tag')
                      : (keyChecked!
                          ? tr(context, 'Key matches hook {hook}', {'hook': data.keyHolderNo})
                          : tr(context, 'Key not matched - scan again'))),
                ),
                // Compare against how the car came in before handing it over.
                if (data.parkingVehicleId != null) ConditionPhotosStrip(parkingVehicleId: data.parkingVehicleId!),
                ConditionCompareButton(data: data),
                if (onTheWay && data.driverLat != null) ...[
                  const SizedBox(height: 14),
                  LiveTrackingCard(data: data),
                ],
              ],
            ),
            actions: [
              TextButton.icon(
                // Still on the way (scanned straight to handover): the step to undo is the dispatch.
                onPressed: dialogLoading ? null : () { Navigator.of(dialogContext).pop(); _undoStep(data, onTheWay ? 'ONTHEWAY' : 'ARRIVED'); },
                icon: const Icon(Icons.undo, size: 18),
                label: Text(tr(context, onTheWay ? 'Undo dispatch' : 'Undo arrival')),
                style: TextButton.styleFrom(foregroundColor: context.vf.textSecondary),
              ),
              TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr(context, 'Cancel'))),
              ElevatedButton(
                onPressed: dialogLoading ? null : onDelivered,
                child: dialogLoading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(tr(context, 'Delivered')),
              ),
            ],
          );
        });
      },
    );
  }

  Widget _kv(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(tr(context, label), style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
          Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
        ],
      ),
    );
  }

  Future<void> _tapListItem(String ticketNo) async {
    _ticketNoController.text = ticketNo;
    await _lookupTicket();
  }

  @override
  Widget build(BuildContext context) {
    // What's New / the rating prompt wait while a ticket is being looked up or saved (the driver's
    // receive flow reports its own work in progress), and never cover a dialog or the scanner.
    if (_isDriver) {
      return EngagementScope(
        isBusy: () => _loading,
        child: AppLayout(
          title: tr(context, 'Driver Desk'),
          actions: [_parkedAction()],
          child: const DriverReceiveFlow(),
        ),
      );
    }
    // Desk (scan + lists) and the live Board (Requested / On the way / At lobby with wait timers);
    // tapping a car on the Board opens the same dialog as scanning its ticket here.
    return EngagementScope(
      isBusy: () => _loading,
      child: AppLayout(
      title: tr(context, 'Valet Desk'),
      actions: [_parkedAction()],
      child: DefaultTabController(
        length: 2,
        child: Column(
          children: [
            Material(
              color: context.vf.card,
              child: TabBar(tabs: [
                Tab(icon: const Icon(Icons.qr_code_scanner, size: 20), text: tr(context, 'Desk'), iconMargin: const EdgeInsets.only(bottom: 2)),
                Tab(icon: const Icon(Icons.view_agenda_outlined, size: 20), text: tr(context, 'Board'), iconMargin: const EdgeInsets.only(bottom: 2)),
              ]),
            ),
            Expanded(
              child: TabBarView(
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  _buildDesk(),
                  DeskBoard(
                    onOpen: (ticketNo) async {
                      await _tapListItem(ticketNo);
                      _fetchDashboard();
                    },
                    onArrive: (ticketNo, parkingVehicleId, plateNo) =>
                        _markArrived(ticketNo, parkingVehicleId, plateNo: plateNo),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      ),
    );
  }

  Widget _buildDesk() {
    return RefreshIndicator(
      onRefresh: () async {
        await _fetchDashboard();
      },
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const PendingSyncBanner(),
            if (_rolesLoaded) _buildStatStrip(),
            const SizedBox(height: 16),
            if (_rolesLoaded && _isSimplifiedDesk) ...[
              const WashRequestsSection(),
            ],
            _buildScanCard(),
            if (_showEntryForm && !_isSimplifiedDesk) ...[
              const SizedBox(height: 16),
              _buildEntryForm(),
            ],
            const SizedBox(height: 16),
            _buildVehicleList('Requested', _dashboard?.requestedVehicles ?? [], isOnTheWay: false),
            const SizedBox(height: 16),
            _buildVehicleList('On The Way', _dashboard?.onthewayVehicles ?? [], isOnTheWay: true),
          ],
        ),
      ),
    );
  }

  Widget _buildStatStrip() {
    final d = _dashboard;
    final vf = context.vf;
    final chips = <Widget>[
      _statChip('Received', d?.receivedCount.toString() ?? '-', vf.live),
      _statChip('Delivered', d?.deliveredCount.toString() ?? '-', vf.live),
      _statChip('In Inventory', d?.currentInventory.toString() ?? '-', Theme.of(context).colorScheme.primary),
      _statChip('Complimentary', d?.complimentaryCount.toString() ?? '-', vf.success),
      _statChip('Paid', d?.paidCount.toString() ?? '-', vf.warning),
      if (d != null && d.ticketsTotal > 0)
        _statChip('Tickets Free', '${d.ticketsRemaining}/${d.ticketsTotal}',
            d.ticketsRemaining / d.ticketsTotal <= 0.15 ? vf.danger : vf.textSecondary),
    ];

    return SizedBox(
      height: 64,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (_, i) => chips[i],
      ),
    );
  }

  Widget _statChip(String label, String value, Color color) {
    return Container(
      width: 108,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.12)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(value, style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: color)),
          Text(tr(context, label), style: TextStyle(fontSize: 11, color: color), overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  Widget _buildScanCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context.vf.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.vf.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr(context, _isSimplifiedDesk ? 'Scan Ticket' : 'Scan / New Vehicle Entry'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _ticketNoController,
            focusNode: _ticketNoFocusNode,
            enabled: !_loading,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              labelText: tr(context, 'Ticket Number'),
              hintText: tr(context, 'Enter or scan ticket number'),
              prefixIcon: const Icon(Icons.confirmation_number_outlined),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _lookupTicket(),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 44,
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _loading ? null : _scanTicket,
                    icon: const Icon(Icons.qr_code_scanner),
                    label: Text(tr(context, 'Scan')),
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _loading ? null : _lookupTicket,
                    icon: _loading
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.search),
                    label: Text(tr(context, _loading ? 'Checking...' : 'Submit')),
                    style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEntryForm() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context.vf.accentSoft,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.vf.accentSoft),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(tr(context, 'New Vehicle Entry'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
              // The guest is asking for the car before it has been entered (still being parked).
              TextButton(
                onPressed: _loading ? null : () => _quickReceiveAndRequest(_ticketNoController.text.trim()),
                child: Text(tr(context, 'Receive & request now')),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _vpaInController,
            decoration: InputDecoration(labelText: tr(context, 'VPA-In *'), border: const OutlineInputBorder(), isDense: true),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _plateNoController,
            decoration:
                InputDecoration(labelText: tr(context, 'Plate Number *'), border: const OutlineInputBorder(), isDense: true),
          ),
          const SizedBox(height: 10),
          if (_settings.showServiceType) ...[
            DropdownButtonFormField<int>(
              // Keyed so the default chosen after the lookups/settings load actually shows.
              key: ValueKey('service-type-$_selectedServiceTypeId-${_serviceTypesList.length}'),
              initialValue: _serviceTypesList.any((s) => s.id == _selectedServiceTypeId) ? _selectedServiceTypeId : null,
              decoration: InputDecoration(labelText: tr(context, 'Service Type *'), border: const OutlineInputBorder(), isDense: true),
              items: _serviceTypesList
                  .map((s) => DropdownMenuItem(value: s.id, child: Text(s.name)))
                  .toList(),
              onChanged: (v) => setState(() => _selectedServiceTypeId = v),
            ),
            const SizedBox(height: 10),
          ],
          Row(
            children: [
              Expanded(
                child: MasterSuggestField(
                  key: _makeFieldKey,
                  pickOnly: true,
                  controller: _vehicleMakeController,
                  load: _valetService.fetchVehicleMakeNames,
                  decoration: InputDecoration(labelText: tr(context, 'Brand'), border: const OutlineInputBorder(), isDense: true),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _vehicleModelController,
                  decoration: InputDecoration(labelText: tr(context, 'Model'), border: const OutlineInputBorder(), isDense: true),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          MasterSuggestField(
            key: _colorFieldKey,
            pickOnly: true,
            controller: _vehicleColorController,
            load: _valetService.fetchVehicleColorNames,
            decoration: InputDecoration(labelText: tr(context, 'Color'), border: const OutlineInputBorder(), isDense: true),
          ),
          if (_settings.showSlotPicker) ...[
            const SizedBox(height: 14),
            Text(tr(context, 'Parking slot'), style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            SlotPicker(bayController: _bayNoController, onChanged: (slot) => _entrySlot = slot),
          ] else ...[
            const SizedBox(height: 10),
            TextField(
              controller: _bayNoController,
              decoration: InputDecoration(labelText: tr(context, 'Bay No'), border: const OutlineInputBorder(), isDense: true),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            controller: _commentsController,
            maxLines: 2,
            decoration: InputDecoration(labelText: tr(context, 'Comments'), border: const OutlineInputBorder(), isDense: true),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _loading ? null : _resetEntryForm,
                  child: Text(tr(context, 'Clear')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton(
                  onPressed: _loading ? null : _saveEntry,
                  child: Text(tr(context, _loading ? 'Saving...' : 'Save Entry')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static const int _parkedPreview = 5;

  String _parkedFor(String? isoTime) {
    if (isoTime == null) return '';
    final start = DateTime.tryParse(isoTime);
    if (start == null) return '';
    final diff = DateTime.now().difference(start);
    if (diff.inHours >= 1) return tr(context, '{h}h {m}m', {'h': diff.inHours, 'm': diff.inMinutes % 60});
    return tr(context, '{m}m', {'m': diff.inMinutes});
  }

  // Received rows inside the Requested card. Violet = awaiting a slot, grey = parked; the
  // requested rows above keep their blue "Requested" chip.
  Widget _statusChip(String label, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(10)),
        child: Text(tr(context, label), style: TextStyle(color: AppTheme.contrastOn(color), fontSize: 10.5, fontWeight: FontWeight.w700)),
      );

  Color get _requestedColor => Theme.of(context).colorScheme.primary;
  Color get _awaitingSlotColor => context.vf.live;
  Color get _parkedColor => context.vf.textSecondary;

  List<Widget> _receivedTiles() {
    String? slotOf(TicketStatusResponse p) =>
        p.parkingLocation ?? (p.bayNo != null && p.bayNo!.isNotEmpty ? tr(context, 'Bay {bay}', {'bay': p.bayNo}) : null);
    // Awaiting a slot first - someone has to act on those.
    final ordered = [..._parked]..sort((a, b) => (slotOf(a) == null ? 0 : 1) - (slotOf(b) == null ? 0 : 1));
    return ordered.take(_parkedPreview).map((p) {
      final car = [p.vehicleColor, p.vehicleMake, p.vehicleModel].where((s) => s != null && s.isNotEmpty).join(' ');
      final slot = slotOf(p);
      final color = slot == null ? _awaitingSlotColor : _parkedColor;
      return Container(
        decoration: BoxDecoration(border: BorderDirectional(start: BorderSide(color: color, width: 3))),
        child: ListTile(
          dense: true,
          leading: Icon(slot == null ? Icons.hourglass_top : Icons.local_parking, size: 20, color: color),
          title: Text('${tr(context, 'Ticket {no}', {'no': p.ticketNo})} · ${p.plateNo ?? '-'}'),
          subtitle: Text([
            if (car.isNotEmpty) car,
            ?slot,
            tr(context, 'received {time} ago', {'time': _parkedFor(p.parkingInTime)}),
          ].join(' · ')),
          trailing: _statusChip(slot == null ? 'Awaiting slot' : 'Parked', color),
          // Same as scanning the ticket: no slot yet -> record where it's parked, else request.
          onTap: () => _tapListItem(p.ticketNo),
        ),
      );
    }).toList();
  }

  // On the way row: mark the car as arrived without opening the handover (tapping the row does that).
  Widget _arrivedInLobbyButton(String ticketNo, int? parkingVehicleId, String? plateNo) {
    final busy = _arriving.contains(ticketNo);
    return OutlinedButton.icon(
      onPressed: busy ? null : () => _markArrived(ticketNo, parkingVehicleId, plateNo: plateNo),
      style: OutlinedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
      icon: busy
          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.where_to_vote_outlined, size: 16),
      label: Text(tr(context, 'Arrived in Lobby')),
    );
  }

  Widget _buildVehicleList(String title, List<Map<String, dynamic>> items, {required bool isOnTheWay}) {
    // Received/parked cars join the Requested card only when the company setting is on.
    final withReceived = !isOnTheWay && _settings.showReceivedInRequested;
    return Container(
      decoration: BoxDecoration(
        color: context.vf.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: context.vf.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsetsDirectional.fromSTEB(14, isOnTheWay ? 14 : 6, 4, isOnTheWay ? 14 : 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                      withReceived
                          ? '${tr(context, title)} (${items.length}) · ${tr(context, 'Received')} (${_parked.length})'
                          : '${tr(context, title)} (${items.length})',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                ),
                if (withReceived && _parked.length > _parkedPreview)
                  TextButton(
                    onPressed: () => Navigator.of(context)
                        .push(MaterialPageRoute(builder: (_) => const ParkingOccupancyPage()))
                        .then((_) => _fetchDashboard()),
                    child: Text(tr(context, 'All received')),
                  )
                else if (!isOnTheWay)
                  const SizedBox(height: 40),
              ],
            ),
          ),
          if (items.isEmpty && (!withReceived || _parked.isEmpty))
            Padding(
              padding: const EdgeInsetsDirectional.only(bottom: 16, start: 14),
              child: Text(
                  tr(context,
                      isOnTheWay
                          ? 'No vehicles on the way'
                          : (withReceived ? 'No requested or received vehicles' : 'No requested vehicles')),
                  style: TextStyle(color: context.vf.textSecondary)),
            )
          else ...[
            ...items.map((v) {
              final ticketNo = v['ticketNo']?.toString() ?? '';
              final status = v['status']?.toString();
              // Where the car is, next to ticket and plate, so the runner knows where to go.
              final bayNo = v['bayNo']?.toString().trim() ?? '';
              final location = v['parkingLocation']?.toString().trim() ?? '';
              // Same rule as the backend/web: typed bay number first, slot label as fallback.
              final bay = bayNo.isNotEmpty ? tr(context, 'Bay {bay}', {'bay': bayNo}) : (location.isNotEmpty ? location : null);
              return ListTile(
                dense: true,
                leading: const Icon(Icons.directions_car, size: 20),
                title: Text('${tr(context, 'Ticket {no}', {'no': ticketNo})} · ${v['plateNo'] ?? '-'}'),
                subtitle: Text(isOnTheWay
                    ? tr(context, status == 'ARRIVED' ? 'Arrived' : 'On the way')
                    : [tr(context, 'Requested at {time}', {'time': v['requestedTime'] ?? '-'}), ?bay].join(' · ')),
                trailing: isOnTheWay && status == 'ARRIVED'
                    ? Chip(
                        label: Text(tr(context, 'Arrived'), style: const TextStyle(fontSize: 11)),
                        backgroundColor: context.vf.successSoft,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                      )
                    : isOnTheWay
                        ? _arrivedInLobbyButton(ticketNo, (v['id'] as num?)?.toInt(), v['plateNo']?.toString())
                        : _statusChip('Requested', _requestedColor),
                onTap: () => _tapListItem(ticketNo),
              );
            }),
            if (withReceived) ..._receivedTiles(),
          ],
        ],
      ),
    );
  }
}
