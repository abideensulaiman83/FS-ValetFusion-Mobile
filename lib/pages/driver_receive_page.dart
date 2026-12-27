// lib/pages/driver_receive_page.dart
//
// The Driver's full flow - one person, one continuous handoff, matching how the valet stand
// actually works: the Driver takes the car from the guest (scan the ticket while it's still
// FREE), photographs it so OCR fills in the plate/color/brand/model, links it to the ticket, is
// shown the nearest free parking slot, parks it there and confirms, then hands the physical key
// to the Key Controller. Previously this was split across a separate "Gate Scanner" role, but
// that meant two people/logins for what is really one driver's single trip with the car.



import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:image_picker/image_picker.dart';
import '../components/ticket_scan.dart';
import '../components/engagement/engagement_scope.dart';
import '../components/condition_photos.dart';
import '../components/driver_shift_card.dart';
import '../components/key_tag.dart';
import '../components/damage/damage_marking_card.dart';
import '../components/master_suggest_field.dart';
import '../components/pending_sync_banner.dart';
import 'find_my_car_page.dart';
import '../services/offline_queue.dart';
import '../components/guest_tracking_qr_sheet.dart';
import '../components/slot_picker.dart';
import '../components/wash_requests_section.dart';
import '../l10n/app_strings.dart';
import '../services/delivery_tracker.dart';
import '../services/ocr_service.dart';
import '../services/plan_service.dart';
import '../services/valet_service.dart';
import '../theme/app_theme.dart';

class DriverReceiveFlow extends StatefulWidget {
  const DriverReceiveFlow({super.key});

  @override
  State<DriverReceiveFlow> createState() => _DriverReceiveFlowState();
}

// Shows any car a Key Controller has assigned to this driver, with full vehicle/ticket detail,
// and lets the driver mark it Arrived/Delivered - no need to already know the ticket number.
// The list, the background GPS and the 5-minute "Still on the way?" check all come from the
// app-level DeliveryTracker, so they keep running when this screen isn't showing.
class MyDeliveriesSection extends StatefulWidget {
  const MyDeliveriesSection({super.key});

  @override
  State<MyDeliveriesSection> createState() => _MyDeliveriesSectionState();
}

class _MyDeliveriesSectionState extends State<MyDeliveriesSection> {
  final DeliveryTracker _tracker = DeliveryTracker.instance;
  final Set<int> _acting = {};

  @override
  void initState() {
    super.initState();
    _tracker.start();
  }

  // type: 'arrive' or 'deliver' - sent now, or kept on the phone with no signal (offline queue).
  Future<void> _act(TicketStatusResponse d, String type) async {
    if (d.parkingVehicleId == null) return;
    setState(() => _acting.add(d.parkingVehicleId!));
    try {
      final label = type == 'arrive'
          ? tr(context, 'Arrival of ticket {no}', {'no': d.ticketNo})
          : tr(context, 'Handover of ticket {no}', {'no': d.ticketNo});
      final outcome = await OfflineQueue.instance
          .sendOrQueue(type: type, payload: {'parkingVehicleId': d.parkingVehicleId}, label: label);
      if (outcome.queued) {
        if (!mounted) return;
        _showSnack(type == 'arrive'
            ? tr(context, 'No signal - arrival saved on this phone and will be sent automatically.')
            : tr(context, 'No signal - handover saved on this phone and will be sent automatically.'));
      }
      await _tracker.refresh();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _acting.remove(d.parkingVehicleId));
    }
  }

  void _showSnack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? context.vf.danger : context.vf.success,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: _tracker.loaded,
      builder: (context, loaded, _) {
        if (!loaded) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        return ValueListenableBuilder<List<TicketStatusResponse>>(
          valueListenable: _tracker.deliveries,
          builder: (context, deliveries, _) {
            if (deliveries.isEmpty) return const SizedBox.shrink();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(tr(context, 'My Deliveries'),
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: context.vf.textPrimary)),
                const SizedBox(height: 10),
                for (final d in deliveries) ...[
                  _buildDeliveryCard(d),
                  const SizedBox(height: 12),
                ],
                const Divider(height: 28),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildDeliveryCard(TicketStatusResponse d) {
    final isActing = d.parkingVehicleId != null && _acting.contains(d.parkingVehicleId);
    final isArrived = d.status == 'ARRIVED';
    final car = [d.vehicleColor, d.vehicleMake, d.vehicleModel].where((s) => s != null && s.isNotEmpty).join(' ');
    final vf = context.vf;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [vf.infoSoft, vf.card],
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
        ),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: d.checkInDue ? vf.warning : vf.infoSoft),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.directions_car_filled, color: vf.live),
              const SizedBox(width: 8),
              Expanded(
                child: Text(car.isEmpty ? tr(context, 'Vehicle') : car,
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15, color: vf.textPrimary)),
              ),
              Chip(
                label: Text(tr(context, isArrived ? 'Arrived' : 'On the way'),
                    style: const TextStyle(color: Colors.white, fontSize: 11)),
                backgroundColor: isArrived ? vf.success : vf.warning,
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              _detail(tr(context, 'Ticket'), d.ticketNo),
              _detail(tr(context, 'Plate'), d.plateNo ?? '-'),
              if (d.keyHolderNo != null && d.keyHolderNo!.isNotEmpty) _detail(tr(context, 'Key'), d.keyHolderNo!),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.local_parking, size: 16, color: vf.textSecondary),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                    d.parkingLocation ??
                        (d.bayNo != null
                            ? tr(context, 'Bay {bay}', {'bay': d.bayNo})
                            : tr(context, 'Parking spot not recorded')),
                    style: TextStyle(fontSize: 13, color: vf.textPrimary, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          if (!isArrived && d.etaMinutes != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.schedule, size: 16, color: vf.warning),
                const SizedBox(width: 4),
                Text(
                  d.etaMinutes! <= 0
                      ? tr(context, 'Guest expects the car now')
                      : tr(context, 'Guest expects the car in {n} min', {'n': d.etaMinutes}),
                  style: TextStyle(fontSize: 13, color: vf.warning, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => _tracker.promptCheckIn(d),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  child: Text(tr(context, 'Update ETA')),
                ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              TextButton.icon(
                onPressed: d.parkingVehicleId == null
                    ? null
                    : () => FindMyCarPage.open(context, parkingVehicleId: d.parkingVehicleId!, ticketNo: d.ticketNo),
                icon: const Icon(Icons.travel_explore, size: 18),
                label: Text(tr(context, 'Find car')),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              ),
              TextButton.icon(
                onPressed: () => verifyKeyTag(context, expected: d.keyHolderNo, ticketNo: d.ticketNo),
                icon: const Icon(Icons.qr_code_scanner, size: 18),
                label: Text(tr(context, 'Check key')),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              if (!isArrived)
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: isActing ? null : () => _act(d, 'arrive'),
                    icon: const Icon(Icons.flag_outlined, size: 18),
                    label: Text(tr(context, 'Mark Arrived')),
                  ),
                ),
              if (!isArrived) const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: isActing ? null : () => _act(d, 'deliver'),
                  icon: isActing
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.check_circle_outline, size: 18),
                  label: Text(tr(context, isActing ? 'Saving...' : 'Hand Over')),
                  style: ElevatedButton.styleFrom(backgroundColor: vf.live, foregroundColor: Colors.white),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _detail(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 10, color: context.vf.textSecondary, fontWeight: FontWeight.w600)),
        Text(value, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: context.vf.textPrimary)),
      ],
    );
  }
}

class _DriverReceiveFlowState extends State<DriverReceiveFlow> {
  final ValetService _valetService = ValetService();
  final OcrService _ocrService = OcrService();
  final ImagePicker _imagePicker = ImagePicker();

  final _ticketNoController = TextEditingController();
  final _plateNoController = TextEditingController();
  final _brandController = TextEditingController();
  final _vehicleColorController = TextEditingController();
  final _bayNoController = TextEditingController();
  final _keyHolderNoController = TextEditingController();
  final _slotPickerKey = GlobalKey<SlotPickerState>();
  final _photosKey = GlobalKey<ConditionPhotosCardState>();

  bool _loading = false;
  TicketStatusResponse? _lastLookup;

  File? _vehicleImage;
  bool _ocrRunning = false;
  bool _ocrFilled = false;
  String? _ocrProblem;
  bool _submitting = false;
  AvailableSlot? _chosenSlot;
  // Company setting showSlotPicker (GET /v1/desk-settings): off = a typed Bay No only.
  bool _showSlotPicker = false;
  // Company setting showGuestQrOnReceive: pop the guest tracking QR after receiving (default on).
  bool _showGuestQr = true;
  // Company setting driverBayStep (default off, client Nov 2026): the driver scans the ticket,
  // takes the photo (plate, make, colour fill in) and presses Save - no Bay No step after it.
  bool _driverBayStep = false;

  @override
  void initState() {
    super.initState();
    _valetService.fetchDeskSettings().then((s) {
      if (mounted) {
        setState(() {
          _showSlotPicker = s.showSlotPicker;
          _showGuestQr = s.showGuestQrOnReceive;
          _driverBayStep = s.driverBayStep;
        });
      }
    });
  }

  @override
  void dispose() {
    EngagementCoordinator.instance.markBusy(this, false);
    _ticketNoController.dispose();
    _plateNoController.dispose();
    _brandController.dispose();
    _vehicleColorController.dispose();
    _bayNoController.dispose();
    _keyHolderNoController.dispose();
    super.dispose();
  }

  void _showSnack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? context.vf.danger : context.vf.success,
    ));
  }

  Future<void> _scanTicketBarcode() async {
    final ticketNo = await scanTicket(context);
    if (ticketNo == null || !mounted) return;
    _ticketNoController.text = ticketNo;
    await _lookup();
  }

  void _clearVehicleFields() {
    _plateNoController.clear();
    _brandController.clear();
    _vehicleColorController.clear();
    _bayNoController.clear();
    _keyHolderNoController.clear();
  }

  Future<void> _lookup() async {
    final ticketNo = _ticketNoController.text.trim();
    if (ticketNo.isEmpty) {
      _showSnack(tr(context, 'Enter or scan a ticket number first'), error: true);
      return;
    }
    setState(() {
      _loading = true;
      _lastLookup = null;
      _vehicleImage = null;
      _ocrFilled = false;
      _ocrProblem = null;
      _chosenSlot = null;
    });
    try {
      final data = await _valetService.checkTicketStatus(ticketNo);
      setState(() => _lastLookup = data);
      _clearVehicleFields();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _captureAndRecognize() async {
    // Resized on the phone: the full camera photo (3-6 MB) took 10-30 s to upload to the OCR
    // server on mobile data; 1920 px keeps the plate sharp at ~10x smaller (server reads in ~1.5 s).
    final picked = await _imagePicker.pickImage(
        source: ImageSource.camera, maxWidth: 1920, maxHeight: 1920, imageQuality: 80);
    if (picked == null) return;

    final file = File(picked.path);
    setState(() {
      _vehicleImage = file;
      _ocrRunning = true;
      _ocrFilled = false;
      _ocrProblem = null;
    });

    try {
      final result = await _ocrService.recognize(file);
      if (!mounted) return;
      if (result.reason == 'no_vehicle_detected') {
        setState(() => _ocrProblem = tr(context, 'No vehicle found in the photo - retake it, or type the details below.'));
        return;
      }
      // Only the four things the desk needs - plate, color, brand, model. Keep anything the
      // driver already typed if OCR couldn't read that part.
      void fill(TextEditingController c, String? value) {
        if (value != null && value.trim().isNotEmpty) c.text = value.trim();
      }

      setState(() {
        fill(_plateNoController, result.plate?.raw ?? result.plate?.display);
        fill(_vehicleColorController, _capitalize(result.color?.name));
        fill(_brandController, result.vehicle?.brand);
        _ocrFilled = true;
        if (result.plate == null) _ocrProblem = tr(context, 'Plate not readable - please type it.');
      });
    } catch (e) {
      if (mounted) setState(() => _ocrProblem = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _ocrRunning = false);
    }
  }

  String _capitalize(String? s) {
    if (s == null || s.isEmpty) return '';
    return s[0].toUpperCase() + s.substring(1);
  }

  String? _textOrNull(TextEditingController c) => c.text.trim().isEmpty ? null : c.text.trim();

  Future<void> _submitReceive() async {
    final ticketNo = _ticketNoController.text.trim();
    if (_plateNoController.text.trim().isEmpty) {
      _showSnack(tr(context, 'Please enter the Plate Number (or take a photo first)'), error: true);
      return;
    }

    setState(() => _submitting = true);
    try {
      await _valetService.receiveVehicle(
        ticketNo: ticketNo,
        plateNo: _plateNoController.text.trim(),
        vehicleMake: _textOrNull(_brandController),
        vehicleColor: _textOrNull(_vehicleColorController),
        requestedRemarks: 'Received by driver (OCR-assisted)',
      );
      if (!mounted) return;
      _showSnack(tr(
          context,
          !_driverBayStep
              ? 'Saved - ticket {no}.'
              : _showSlotPicker
                  ? 'Vehicle linked to ticket {no} - park it in the slot shown below.'
                  : 'Vehicle linked to ticket {no} - park it and enter the Bay No below.',
          {'no': ticketNo}));
      final vehicleText = [
        _vehicleColorController.text.trim(),
        _brandController.text.trim(),
        _plateNoController.text.trim(),
      ].where((s) => s.isNotEmpty).join(' · ');
      // The plate-recognition photo doubles as the FRONT condition photo - no need to take it twice.
      final platePhoto = _vehicleImage?.path;
      // Refresh the lookup so the flow drops into the "park it here" step below.
      await _lookup();
      final receivedId = _lastLookup?.parkingVehicleId;
      if (platePhoto != null && receivedId != null) {
        ValetService()
            .uploadPhoto(receivedId, platePhoto, 'FRONT')
            .then((_) => _photosKey.currentState?.reload())
            .catchError((_) => null);
      }
      // The guest is still standing there - let them scan straight to this car's live status.
      if (mounted && _showGuestQr) await GuestTrackingQr.show(context, ticketNo: ticketNo, vehicleText: vehicleText);
      // Done: ready for the next ticket (unless the company wants the Bay No step next).
      if (mounted && !_driverBayStep) _resetFlow();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _submitParkDetails() async {
    final data = _lastLookup;
    if (data == null || data.parkingVehicleId == null) return;
    final slot = _showSlotPicker ? _chosenSlot : null;
    if (slot == null && _bayNoController.text.trim().isEmpty) {
      _showSnack(tr(context, _showSlotPicker ? 'Pick a slot or type the bay where you parked' : 'Type the Bay No'), error: true);
      return;
    }

    setState(() => _submitting = true);
    try {
      final keyHolder = _textOrNull(_keyHolderNoController);
      final queueLabel = tr(context, 'Parking location for ticket {no}', {'no': data.ticketNo});
      // Basement, no signal: kept on the phone (same Idempotency-Key) and sent when back online.
      final outcome = await OfflineQueue.instance.sendOrQueue(
        type: 'park_details',
        payload: {
          'parkingVehicleId': data.parkingVehicleId,
          if (slot != null) 'slotId': slot.slotId,
          if (slot == null) 'bayNo': _bayNoController.text.trim(),
          'keyHolderNo': ?keyHolder,
        },
        label: queueLabel,
      );
      if (!mounted) return;
      if (outcome.queued) {
        _showSnack(tr(context, 'No signal - parking saved on this phone and will be sent automatically.'));
      } else {
        final message = outcome.message ?? tr(context, 'Parked');
        _showSnack(keyHolder == null
            ? tr(context, '{message}. Hand the key to the Key Controller.', {'message': message})
            : tr(context, '{message}, key holder {key}.', {'message': message, 'key': keyHolder}));
      }
      _resetFlow();
    } catch (e) {
      final msg = e.toString().replaceAll('Exception: ', '');
      _showSnack(msg, error: true);
      // Someone else took the slot a moment ago - show the next nearest one.
      if (msg.contains('just taken')) _slotPickerKey.currentState?.reload();
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  // Key tag QR on an already-parked car: scan the hook's tag and save it as the key holder.
  Future<void> _scanKeyHolder(TicketStatusResponse data) async {
    if (data.parkingVehicleId == null) return;
    final tag = await scanKeyTag(context);
    if (tag == null || !mounted) return;
    final queueLabel = tr(context, 'Key holder {key} for ticket {no}', {'key': tag, 'no': data.ticketNo});
    try {
      final outcome = await OfflineQueue.instance.sendOrQueue(
        type: 'key_holder',
        payload: {'parkingVehicleId': data.parkingVehicleId, 'keyHolderNo': tag},
        label: queueLabel,
      );
      if (!mounted) return;
      _showSnack(outcome.queued
          ? tr(context, 'No signal - key holder {key} saved on this phone and will be sent automatically.', {'key': tag})
          : tr(context, 'Ticket {no}: key holder set to {key}', {'no': data.ticketNo, 'key': tag}));
      if (!outcome.queued) await _lookup();
    } catch (e) {
      _showSnack(e.toString().replaceAll('Exception: ', ''), error: true);
    }
  }

  Widget _lookupActions(TicketStatusResponse data, {required bool canSetKey}) {
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 10),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: data.parkingVehicleId == null
                  ? null
                  : () => FindMyCarPage.open(context, parkingVehicleId: data.parkingVehicleId!, ticketNo: data.ticketNo),
              icon: const Icon(Icons.travel_explore),
              label: Text(tr(context, 'Find my car')),
            ),
          ),
          if (canSetKey) ...[
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _scanKeyHolder(data),
                icon: const Icon(Icons.qr_code_scanner),
                label: Text(tr(context, 'Scan key tag')),
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _resetFlow() {
    _ticketNoController.clear();
    _clearVehicleFields();
    setState(() {
      _lastLookup = null;
      _vehicleImage = null;
      _ocrFilled = false;
      _ocrProblem = null;
      _chosenSlot = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = _lastLookup;
    EngagementCoordinator.instance.markBusy(this, data != null || _loading || _submitting || _ocrRunning);
    // A quick-received ticket (plate PENDING - requested or validated before the car was entered)
    // gets its details through the same receive form; saving fills in the existing record.
    final needsReceive = data != null && (data.ticketFree || data.detailsPending);
    final needsParkDetails = _driverBayStep && data != null && !data.ticketFree && !data.detailsPending && data.status == 'RECEIVED' && (data.bayNo == null || data.bayNo!.trim().isEmpty);
    final alreadyParked = data != null && data.status == 'RECEIVED' && !needsParkDetails;
    final pastParking = data != null && !data.ticketFree && !data.detailsPending && data.status != 'RECEIVED';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PendingSyncBanner(),
          const DriverShiftCard(),
          const MyDeliveriesSection(),
          const WashRequestsSection(),
          _buildScanCard(),
          if (needsReceive) ...[
            const SizedBox(height: 16),
            _buildPhotoCard(),
            const SizedBox(height: 16),
            _buildReceiveConfirmCard(),
          ],
          if (needsParkDetails) ...[
            const SizedBox(height: 16),
            _buildParkDetailsCard(data),
            if (data.parkingVehicleId != null) ...[
              const SizedBox(height: 16),
              ConditionPhotosCard(key: _photosKey, parkingVehicleId: data.parkingVehicleId!),
              const SizedBox(height: 16),
              DamageMarkingCard(parkingVehicleId: data.parkingVehicleId!),
            ],
          ],
          if (alreadyParked) ...[
            const SizedBox(height: 16),
            _infoCard(
              icon: Icons.check_circle,
              color: context.vf.success,
              title: tr(context, 'Already parked'),
              message: data.keyHolderNo != null && data.keyHolderNo!.isNotEmpty
                  ? tr(context, 'Ticket {no} is parked at {place} (key: {key}).', {
                      'no': data.ticketNo,
                      'place': data.parkingLocation ?? tr(context, 'bay {bay}', {'bay': data.bayNo}),
                      'key': data.keyHolderNo,
                    })
                  : tr(context, 'Ticket {no} is parked at {place}.', {
                      'no': data.ticketNo,
                      'place': data.parkingLocation ?? tr(context, 'bay {bay}', {'bay': data.bayNo}),
                    }),
            ),
            _lookupActions(data, canSetKey: true),
          ],
          if (pastParking) ...[
            const SizedBox(height: 16),
            _infoCard(
              icon: Icons.info_outline,
              color: context.vf.textSecondary,
              title: tr(context, 'Ticket status: {status}', {'status': data.status ?? data.ticketStatus}),
              message: tr(context, 'This ticket has already moved past the parking step.'),
            ),
            if (data.status != 'DELIVERED') _lookupActions(data, canSetKey: false),
          ],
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
          Text(tr(context, 'Scan Ticket'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
            tr(context, 'Scan when taking the car from the guest - you will then be shown where to park it.'),
            style: TextStyle(fontSize: 12, color: context.vf.textSecondary),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _ticketNoController,
            enabled: !_loading,
            decoration: InputDecoration(
              labelText: tr(context, 'Ticket Number'),
              hintText: tr(context, 'Scan or type the ticket number'),
              prefixIcon: const Icon(Icons.confirmation_number_outlined),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _lookup(),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _loading ? null : _scanTicketBarcode,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: Text(tr(context, 'Scan Barcode')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton(
                  onPressed: _loading ? null : _lookup,
                  child: _loading
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(tr(context, 'Check')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPhotoCard() {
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
          Text(tr(context, 'Photograph the Vehicle'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
            tr(context, 'Plate, color, brand and model are filled in from the photo.'),
            style: TextStyle(fontSize: 12, color: context.vf.textSecondary),
          ),
          const SizedBox(height: 12),
          if (_vehicleImage != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image.file(_vehicleImage!, height: 180, width: double.infinity, fit: BoxFit.cover),
            ),
          if (_ocrProblem != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: context.vf.warning),
                const SizedBox(width: 6),
                Expanded(child: Text(_ocrProblem!, style: TextStyle(fontSize: 13, color: context.vf.warning))),
              ],
            ),
          ],
          const SizedBox(height: 12),
          // Plate recognition is switched per company (super admin); when off, the details are typed.
          ValueListenableBuilder<PlanInfo?>(
            valueListenable: PlanController.instance.plan,
            builder: (context, plan, _) => plan != null && !plan.ocrEnabled
                ? Text(tr(context, 'Plate recognition (OCR) is switched off for this company - type the car details below.'),
                    style: TextStyle(fontSize: 12, color: context.vf.textSecondary))
                : SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed: _ocrRunning ? null : _captureAndRecognize,
                    icon: _ocrRunning
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.camera_alt_outlined),
                    label: Text(tr(
                        context,
                        _ocrRunning
                            ? 'Reading the car...'
                            : (_vehicleImage == null ? 'Take Photo' : 'Retake Photo'))),
                  ),
                ),
          ),
        ],
      ),
    );
  }

  Widget _buildReceiveConfirmCard() {
    InputDecoration field(String label) =>
        InputDecoration(labelText: tr(context, label), border: const OutlineInputBorder(), isDense: true);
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
          Row(
            children: [
              Text(tr(context, 'Vehicle Details'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              const Spacer(),
              if (_ocrFilled)
                Text(tr(context, 'From photo - check'), style: TextStyle(fontSize: 12, color: context.vf.success)),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _plateNoController,
            textCapitalization: TextCapitalization.characters,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: 1),
            decoration: field('Plate *'),
          ),
          const SizedBox(height: 10),
          MasterSuggestField(
            controller: _vehicleColorController,
            load: _valetService.fetchVehicleColorNames,
            decoration: field('Color'),
          ),
          const SizedBox(height: 10),
          MasterSuggestField(
            controller: _brandController,
            load: _valetService.fetchVehicleMakeNames,
            decoration: field('Make'),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: ElevatedButton.icon(
              onPressed: _submitting ? null : _submitReceive,
              icon: const Icon(Icons.save),
              label: Text(tr(context, _submitting ? 'Saving...' : 'Save')),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildParkDetailsCard(TicketStatusResponse data) {
    final car = [data.vehicleColor, data.vehicleMake, data.vehicleModel].where((s) => s != null && s.isNotEmpty).join(' ');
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
          Text(tr(context, 'Park the Car'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text('${tr(context, 'Ticket {no}', {'no': data.ticketNo})} · ${data.plateNo ?? tr(context, 'plate unknown')}${car.isEmpty ? '' : ' · $car'}',
              style: TextStyle(color: context.vf.textSecondary, fontSize: 13)),
          const SizedBox(height: 14),
          if (_showSlotPicker)
            SlotPicker(
              key: _slotPickerKey,
              bayController: _bayNoController,
              onChanged: (slot) => _chosenSlot = slot,
            )
          else
            TextField(
              controller: _bayNoController,
              decoration: InputDecoration(
                labelText: tr(context, 'Bay No *'),
                hintText: tr(context, 'e.g. B2-14'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          const SizedBox(height: 10),
          TextField(
            controller: _keyHolderNoController,
            decoration: InputDecoration(
              labelText: tr(context, 'Key Holder Number (optional)'),
              helperText: tr(context, "Scan the hook's key tag, or leave blank if you'll hand the key to a Key Controller"),
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: ScanKeyTagSuffix(controller: _keyHolderNoController),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: ElevatedButton.icon(
              onPressed: _submitting ? null : _submitParkDetails,
              icon: const Icon(Icons.local_parking),
              label: Text(tr(context, _submitting ? 'Saving...' : 'Parked Here - Confirm')),
            ),
          ),
        ],
      ),
    );
  }

  Widget _infoCard({required IconData icon, required Color color, required String title, required String message}) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontWeight: FontWeight.w600, color: color)),
                const SizedBox(height: 4),
                Text(message, style: TextStyle(fontSize: 13, color: color)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
