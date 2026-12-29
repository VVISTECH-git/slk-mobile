import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/api_client.dart' show ApiException;
import '../../core/scan_draft_store.dart';
import '../../models/core.dart';
import '../../widgets/scanner_wedge.dart';
import '../../widgets/ui/ui.dart';
import '../core/core_auth.dart' show coreOptionsProvider;
import '../core/pipeline_providers.dart';
import '../core/record_fields.dart' show narrow;
import '../core/records_list_screen.dart' show coreRecordsProvider;
import 'handover_providers.dart';

const _inHouse = '';

/// Distinct from [_inHouse] — that sentinel already means "Auto" on the
/// Stage picker, and reusing it for the Vendor picker's "In-house" would
/// make an unselected [_SendPanelState._vendorId] (`null`) indistinguishable
/// from "in-house, chosen on purpose". Sending in-house has to be picked,
/// the same as sending to a vendor — never fallen into by not touching the
/// picker at all.
const _vendorInHouse = 'in-house';

/// One scan failure, kept structured (code + error) rather than formatted
/// into a string right away — so failures that share a reason across many
/// codes ("all 20 already out for Salava") can collapse into one line
/// instead of twenty near-identical ones, in [summarizeProblems] below.
class ScanProblem {
  ScanProblem(this.code, Object error) : message = '$error';
  final String code;
  final String message;

  bool get _mentionsCode => message.contains(code);

  /// This problem alone. Every message from `checkThaanForSend` /
  /// `checkThaanForReceive` already names the Thaan it's about —
  /// "T00002041 is already out for Salava." — so prefixing the
  /// code again would just say it twice. Only genuinely code-blind
  /// failures (a dropped connection, mid-scan) need the code added back
  /// in, or there'd be no way to tell which scan they belonged to.
  String get solo => _mentionsCode ? message : '$code — $message';

  /// The message with this problem's own code removed — what several
  /// problems that share a reason, but not a code, have in common.
  String get _reason => _mentionsCode ? message.replaceAll(code, '').trim() : message;
}

/// "is out for Salava" → "are out for Salava" — the one grammatical fix
/// needed to talk about several Thaans instead of one, for the handful of
/// verb shapes the actual messages use.
String _pluralizeReason(String reason) {
  if (reason == 'No piece with code "".') return "aren't on file.";
  if (reason.startsWith('is ')) return 'are ${reason.substring(3)}';
  if (reason.startsWith("isn't ")) return "aren't ${reason.substring(6)}";
  if (reason.startsWith('has ')) return 'have ${reason.substring(4)}';
  return reason;
}

/// Groups by identical reason first — reading twenty repeats of the same
/// sentence to learn one fact ("this whole batch is already out") is worse
/// than reading it once.
List<String> summarizeProblems(List<ScanProblem> problems) {
  final groups = <String, List<ScanProblem>>{};
  for (final p in problems) {
    groups.putIfAbsent(p._reason, () => []).add(p);
  }
  return [
    for (final group in groups.values)
      if (group.length == 1)
        group.first.solo
      else
        '${group.length} pieces ${_pluralizeReason(group.first._reason)}'.trim(),
  ];
}

/// Kora to Shelf, step three: a Thaan's trip through the stage pipeline.
///
/// Everything here happens by scanning a Thaan's own QR code — the same
/// accountability the web screen (apps/web/src/app/handovers/handovers.tsx)
/// enforces: a material handler hands a Thaan to a vendor by scanning it,
/// not by ticking a box in a list they might not have the physical piece in
/// front of. Field-for-field the same Send/Receive split, on a phone rather
/// than a desktop's own camera — see the "why mobile" note in this
/// session's own history for why that split matters here specifically.
class HandoversScreen extends StatefulWidget {
  const HandoversScreen({super.key});

  @override
  State<HandoversScreen> createState() => _HandoversScreenState();
}

class _HandoversScreenState extends State<HandoversScreen> {
  bool _sending = true;

  /// One camera for the whole screen, handed to whichever panel is showing.
  /// The iPhone runs one camera session at a time; when each panel had its
  /// own, switching Send/Receive started the new one before the old one had
  /// shut down, and the new one lost ("Camera did not start").
  final _camera = _HandoverCamera();

  @override
  void initState() {
    super.initState();
    _camera.open();
  }

  @override
  void dispose() {
    _camera.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Each panel frames itself in an [AppPage] so its own Send / Receive
    // confirm can sit in the page's [BottomActionBar]; the Send / Receive
    // toggle is handed down to sit at the top of either body. Switching
    // swaps the whole panel (and so its scanned batch), as it always did —
    // the camera stays running across the switch.
    final toggle = _ModeToggle(sending: _sending, onChanged: (v) => setState(() => _sending = v));
    return _sending ? _SendPanel(toggle: toggle, camera: _camera) : _ReceivePanel(toggle: toggle, camera: _camera);
  }
}

/// The Handovers camera: started once when the screen opens, stopped while
/// the app is not in front, closed when the screen closes. Reads every frame
/// (unrestricted), so a label is read the moment it is sharp; the intake
/// ignores the repeats. Switchable off to save battery when only the gun is
/// used.
class _HandoverCamera extends ChangeNotifier with WidgetsBindingObserver {
  final controller = MobileScannerController(
    autoStart: false,
    detectionSpeed: DetectionSpeed.unrestricted,
    formats: const [BarcodeFormat.qrCode],
  );
  bool on = true;

  void open() {
    WidgetsBinding.instance.addObserver(this);
    unawaited(controller.start());
  }

  void close() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(controller.dispose());
    dispose();
  }

  void toggle() {
    on = !on;
    unawaited(on ? controller.start() : controller.stop());
    notifyListeners();
  }

  Future<void> retry() async {
    await controller.stop();
    if (on) await controller.start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Before the camera has been allowed, the prompt itself makes the app
    // inactive and then resumed — leave the camera alone until it is.
    if (!controller.value.hasCameraPermission) return;
    switch (state) {
      case AppLifecycleState.resumed:
        if (on) unawaited(controller.start());
      case AppLifecycleState.inactive:
        unawaited(controller.stop());
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        return;
    }
  }
}

/// Send | Receive. A segmented control, since the library has no
/// two-way switch of its own; sized so each half is a full 48 px target.
class _ModeToggle extends StatelessWidget {
  const _ModeToggle({required this.sending, required this.onChanged});
  final bool sending;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: SizedBox(
        width: double.infinity,
        child: SegmentedButton<bool>(
          style: SegmentedButton.styleFrom(minimumSize: const Size(0, 48)),
          segments: const [
            ButtonSegment(value: true, label: Text('Send'), icon: Icon(Icons.north_east)),
            ButtonSegment(value: false, label: Text('Receive'), icon: Icon(Icons.south_west)),
          ],
          selected: {sending},
          onSelectionChanged: (s) => onChanged(s.first),
        ),
      ),
    );
  }
}

/// A resolved scan the reader hasn't sent/received yet, plus whatever went
/// wrong resolving codes that didn't make it into the batch.
class _ScanOutcome<T> {
  _ScanOutcome({required this.resolved, required this.problems, this.waiting = const []});
  final List<T> resolved;

  /// Refused by the server — the wrong stage, voided, unknown.
  final List<ScanProblem> problems;

  /// Never reached the server. Not a refusal: kept on the screen and looked
  /// up again once there is a connection.
  final List<String> waiting;
}

/// Runs [lookup] over [codes] a few at a time, keeping the codes' order in
/// the result. One request per label at a time meant a big receive sat on
/// its spinner for the better part of a minute after Done.
Future<_ScanOutcome<T>> _lookupAll<T>(List<String> codes, Future<T> Function(String code) lookup, {int width = 4}) async {
  final results = List<T?>.filled(codes.length, null);
  final problems = <ScanProblem>[];
  final waiting = <String>[];
  var next = 0;
  Future<void> worker() async {
    while (next < codes.length) {
      final i = next++;
      try {
        results[i] = await lookup(codes[i]);
      } on ApiException catch (e) {
        if (e.isOffline) {
          waiting.add(codes[i]);
        } else {
          problems.add(ScanProblem(codes[i], e));
        }
      } catch (e) {
        problems.add(ScanProblem(codes[i], e));
      }
    }
  }

  await Future.wait([for (var w = 0; w < width; w++) worker()]);
  return _ScanOutcome(resolved: [for (final r in results) if (r != null) r], problems: problems, waiting: waiting);
}

/// The scanned labels the server has not answered for yet, as a list with
/// a Retry. Kept on the phone with the rest of the batch; looked up again
/// on Retry, when the app comes back to the front, and every so often
/// while any remain.
class _WaitingList extends StatelessWidget {
  const _WaitingList({required this.codes, required this.busy, required this.onRetry, required this.onRemove});

  final List<String> codes;
  final bool busy;
  final VoidCallback onRetry;
  final void Function(int index) onRemove;

  @override
  Widget build(BuildContext context) {
    if (codes.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'Waiting for connection · ${codes.length}',
          trailing: AppButton.ghost(label: 'Retry', icon: Icons.refresh, compact: true, onPressed: busy ? null : onRetry),
        ),
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: InlineNotice('Scanned, but the server could not be reached to check them. They stay here until it can.', warning: true),
        ),
        AppListGroup(
          children: [
            for (final (i, code) in codes.indexed)
              AppListRow(
                title: code,
                titleMono: true,
                dense: true,
                subtitle: 'Not checked yet',
                trailing: AppIconButton(icon: Icons.close, tooltip: 'Remove', onPressed: busy ? null : () => onRemove(i)),
              ),
          ],
        ),
      ],
    );
  }
}

/// How often the waiting labels are tried again on their own.
const _retryEvery = Duration(seconds: 20);

/// The camera, live on the Handovers screen itself: hold a label in front
/// of it and the Thaan goes in, with nothing to open or tap. The scanner gun
/// works at the same time (see [ScannerWedge]); the keyboard icon types a
/// code by hand. The camera can be switched off to save battery when only
/// the gun is in use, and stops whenever the app is not in front.
class _LiveScanner extends StatefulWidget {
  const _LiveScanner({required this.camera, required this.onCode});
  final _HandoverCamera camera;
  final void Function(String code) onCode;

  @override
  State<_LiveScanner> createState() => _LiveScannerState();
}

class _LiveScannerState extends State<_LiveScanner> {
  StreamSubscription<BarcodeCapture>? _reads;

  MobileScannerController get _controller => widget.camera.controller;
  bool get _on => widget.camera.on;

  @override
  void initState() {
    super.initState();
    _reads = _controller.barcodes.listen(_detect);
    widget.camera.addListener(_changed);
  }

  @override
  void dispose() {
    widget.camera.removeListener(_changed);
    unawaited(_reads?.cancel());
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _detect(BarcodeCapture capture) {
    // A sheet or dialog on top (sorting a group, confirming) is not the
    // moment to add whatever the camera happens to see behind it.
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    for (final b in capture.barcodes) {
      final code = b.rawValue?.trim();
      if (code != null && code.isNotEmpty) widget.onCode(code);
    }
  }

  void _toggle() => widget.camera.toggle();

  Future<void> _type() async {
    final c = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Type a code'),
        content: TextField(
          controller: c,
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(labelText: 'Piece code', hintText: 'e.g. T00002048'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Add')),
        ],
      ),
    );
    if (code != null && code.isNotEmpty) widget.onCode(code);
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: SizedBox(
        height: 150,
        child: Stack(
          fit: StackFit.expand,
          children: [
            MobileScanner(
              controller: _controller,
              errorBuilder: (context, error, child) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.camera.retry,
                child: ColoredBox(
                  color: Colors.black,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 20, right: 60),
                      child: Text(
                        error.errorCode == MobileScannerErrorCode.permissionDenied
                            ? 'Camera not allowed — turn it on in iPhone Settings > SLK Mobile. The scanner gun still works.'
                            : 'Camera did not start — tap here to try again. The scanner gun still works.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (!_on)
              const ColoredBox(
                color: Colors.black,
                child: Center(
                  child: Text(
                    'Camera off — the scanner gun still works',
                    style: TextStyle(color: Colors.white70, fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            // The aiming frame, only while the camera is really running —
            // never drawn over the "camera did not start" message.
            ValueListenableBuilder<MobileScannerState>(
              valueListenable: _controller,
              builder: (context, cam, _) => !_on || !cam.isRunning || cam.error != null
                  ? const SizedBox.shrink()
                  : Center(
                      child: Container(
                        width: 110,
                        height: 90,
                        decoration: BoxDecoration(
                          border: Border.all(color: Colors.white.withValues(alpha: 0.85), width: 2),
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
            ),
            Positioned(
              left: 10,
              bottom: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(8)),
                child: const Text(
                  'Show a label, or pull the gun trigger',
                  style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
            ),
            Positioned(
              right: 6,
              top: 0,
              bottom: 0,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _StripButton(icon: Icons.keyboard_outlined, tooltip: 'Type a code', onPressed: _type),
                  if (_on) _StripButton(icon: Icons.flashlight_on_outlined, tooltip: 'Torch', onPressed: () => _controller.toggleTorch()),
                  _StripButton(
                    icon: _on ? Icons.videocam_off_outlined : Icons.videocam_outlined,
                    tooltip: _on ? 'Camera off' : 'Camera on',
                    onPressed: _toggle,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StripButton extends StatelessWidget {
  const _StripButton({required this.icon, required this.tooltip, required this.onPressed});
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: Colors.black.withValues(alpha: 0.55),
        shape: const CircleBorder(),
        child: IconButton(
          icon: Icon(icon, color: Colors.white, size: 19),
          tooltip: tooltip,
          onPressed: onPressed,
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints.tightFor(width: 38, height: 38),
          padding: EdgeInsets.zero,
        ),
      ),
    );
  }
}

/// How each panel takes scans in, from the camera strip or the gun: every
/// code joins a queue and is checked with the server in the order it came,
/// a few at a time. Nothing to tap between scans. A good one lands in the
/// list with a tick of feedback; a refused one is named in red above the
/// list — never a pop-up, which would stop the next trigger pull — and is
/// ignored for a few seconds so a label left in front of the camera does
/// not repeat its complaint.
mixin _ScanIntake<W extends ConsumerStatefulWidget, T> on ConsumerState<W> {
  final _queue = <String>[];
  final _recentBad = <String, DateTime>{};
  final _rejects = <String>[];
  bool _draining = false;

  /// Whether this code is already in the batch, or waiting for a connection.
  bool _has(String code);
  Future<_ScanOutcome<T>> _resolve(List<String> codes);
  void _take(_ScanOutcome<T> outcome);

  /// Anything the panel must re-check after new Thaans join (Send: the vendor).
  void _afterTake() {}

  /// A send or receive is being confirmed — scans wait until it is done.
  bool get _holdScans;

  bool get _checking => _queue.isNotEmpty;

  void _enqueue(String raw) {
    final code = raw.trim();
    if (code.isEmpty || _holdScans) return;
    if (_has(code) || _queue.contains(code)) return;
    final bad = _recentBad[code];
    if (bad != null && DateTime.now().difference(bad) < const Duration(seconds: 8)) return;
    HapticFeedback.selectionClick();
    setState(() => _queue.add(code));
    _drain();
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty && mounted) {
        final batch = List<String>.of(_queue);
        final outcome = await _resolve(batch);
        if (!mounted) return;
        setState(() => _queue.removeWhere(batch.contains));
        _take(outcome);
        setState(_afterTake);
        if (outcome.resolved.isNotEmpty) {
          HapticFeedback.lightImpact();
          SystemSound.play(SystemSoundType.click);
        }
        _reject(outcome.problems);
      }
    } finally {
      _draining = false;
    }
  }

  void _reject(List<ScanProblem> problems) {
    if (problems.isEmpty || !mounted) return;
    final now = DateTime.now();
    for (final p in problems) {
      _recentBad[p.code] = now;
    }
    HapticFeedback.heavyImpact();
    setState(() {
      _rejects.insertAll(0, summarizeProblems(problems));
      if (_rejects.length > 4) _rejects.removeRange(4, _rejects.length);
    });
  }

  /// "Checking 3…" while the queue drains, and the latest refusals in red.
  Widget _intakeStatus() {
    if (!_checking && _rejects.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_checking)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 8),
                  Text('Checking ${_queue.length}…', style: const TextStyle(fontWeight: FontWeight.w600)),
                ],
              ),
            ),
          if (_rejects.isNotEmpty)
            Stack(
              children: [
                InlineNotice(
                  _rejects.join('\n'),
                  warning: true,
                  icon: Icons.error_outline,
                ),
                Positioned(
                  right: 0,
                  top: 0,
                  child: IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    tooltip: 'Dismiss',
                    onPressed: () => setState(_rejects.clear),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// Codes of a batch that survives the app being killed, per panel.
const _sendDraftKey = 'handovers.send';
const _receiveDraftKey = 'handovers.receive';

// ── Send ─────────────────────────────────────────────────────────────────

class _SendPanel extends ConsumerStatefulWidget {
  const _SendPanel({required this.toggle, required this.camera});
  final Widget toggle;
  final _HandoverCamera camera;

  @override
  ConsumerState<_SendPanel> createState() => _SendPanelState();
}

class _SendPanelState extends ConsumerState<_SendPanel>
    with WidgetsBindingObserver, _ScanIntake<_SendPanel, CoreThaanForSend> {
  @override
  bool _has(String code) => _items.any((t) => t.code == code) || _waiting.contains(code);

  @override
  void _afterTake() => _dropIneligibleVendor();

  @override
  bool get _holdScans => _busy;

  String? _stage;
  // Null means not chosen yet — see _vendorInHouse for why this can't
  // default to "in-house".
  String? _vendorId;
  // Null is the ordinary one-stage trip; otherwise the last stage of a
  // combined one (this vendor doing several stages in a single visit).
  String? _through;
  final _items = <CoreThaanForSend>[];
  final _waiting = <String>[];
  bool _busy = false;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restore();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _retryWaiting();
  }

  /// Whatever was scanned before the app closed comes back, looked up
  /// afresh so a Thaan sent meanwhile drops out with a reason.
  Future<void> _restore() async {
    final codes = await ScanDraftStore.instance.read(_sendDraftKey);
    if (codes.isEmpty || !mounted) return;
    setState(() => _busy = true);
    final outcome = await _resolve(codes);
    if (!mounted) return;
    _take(outcome);
    setState(() {
      _dropIneligibleVendor();
      _busy = false;
    });
    if (outcome.resolved.isNotEmpty) {
      showOk(context, 'Restored ${outcome.resolved.length} scanned piece${outcome.resolved.length == 1 ? '' : 's'} from before the app closed.');
    }
    if (outcome.problems.isNotEmpty) {
      _reject(outcome.problems);
    }
  }

  /// Folds a lookup's outcome into the batch: answered ones join the list,
  /// unanswered ones wait. Then saves, and keeps the retry going or not.
  @override
  void _take(_ScanOutcome<CoreThaanForSend> outcome) {
    setState(() {
      _items.addAll(outcome.resolved);
      for (final code in outcome.waiting) {
        if (!_waiting.contains(code)) _waiting.add(code);
      }
    });
    _persist();
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = _waiting.isEmpty ? null : Timer(_retryEvery, _retryWaiting);
  }

  Future<void> _retryWaiting() async {
    if (_waiting.isEmpty || _busy || !mounted) return;
    setState(() => _busy = true);
    final codes = List<String>.of(_waiting);
    final outcome = await _resolve(codes);
    if (!mounted) return;
    setState(() {
      _waiting.removeWhere((c) => !outcome.waiting.contains(c));
      _busy = false;
    });
    _take(outcome);
    setState(_dropIneligibleVendor);
    if (outcome.problems.isNotEmpty) {
      _reject(outcome.problems);
    }
  }

  void _persist() => ScanDraftStore.instance.save(_sendDraftKey, [for (final t in _items) t.code, ..._waiting]);

  /// A vendor picked before the stage was known (or before it changed) might
  /// not do the stage that just got locked in — every Thaan goes through
  /// every stage in order, so a vendor who doesn't do this one was never a
  /// real option for this batch. Falls back to unselected, not in-house: a
  /// vendor becoming invalid is a reason to make the reader choose again.
  void _dropIneligibleVendor() {
    if (_vendorId == null || _vendorId == _vendorInHouse || _stage == null) return;
    final vendors = ref.read(coreVendorsProvider).value;
    if (vendors == null) return;
    final stillEligible = vendors.any((v) => v.id == _vendorId && v.stages.contains(_stage));
    if (!stillEligible) _vendorId = null;
  }

  /// The stages this vendor could also cover after [_stage], or none: for
  /// in-house, an unchosen vendor, or a vendor who only does this one.
  List<String> _alsoOptions() {
    if (_vendorId == null || _vendorId == _vendorInHouse) return const [];
    final vendors = ref.read(coreVendorsProvider).value;
    final match = vendors?.where((v) => v.id == _vendorId);
    return alsoStages(match == null || match.isEmpty ? null : match.first.stages, _stage);
  }

  /// Resolves each newly scanned code against `/handovers/lookup-send`, in
  /// order. The first success locks [_stage] — read synchronously off the
  /// local variable, not the not-yet-rebuilt widget state — so the rest of
  /// this same batch validates against that stage rather than each one
  /// auto-detecting independently, which is what would let two different
  /// physical batches get scanned into one send by mistake.
  @override
  Future<_ScanOutcome<CoreThaanForSend>> _resolve(List<String> codes) async {
    final repo = ref.read(handoverRepositoryProvider);
    String? stage = _stage;
    final fresh = {
      for (final code in codes)
        if (!_items.any((t) => t.code == code)) code,
    }.toList();
    final resolved = <CoreThaanForSend>[];
    final problems = <ScanProblem>[];

    // Until the stage is locked, one at a time: the first success decides
    // it. From then on, several at once against that stage.
    final waiting = <String>[];
    var i = 0;
    while (stage == null && i < fresh.length) {
      final code = fresh[i++];
      try {
        final result = await repo.lookupForSend(code: code, stage: null);
        stage = result.stage;
        resolved.add(result.thaan);
      } on ApiException catch (e) {
        if (!e.isOffline) {
          problems.add(ScanProblem(code, e));
          continue;
        }
        // No connection: nothing more will answer either. The rest wait.
        waiting.addAll(fresh.sublist(i - 1));
        i = fresh.length;
      } catch (e) {
        problems.add(ScanProblem(code, e));
      }
    }
    if (i < fresh.length) {
      final locked = stage;
      final rest = await _lookupAll(fresh.sublist(i), (code) async => (await repo.lookupForSend(code: code, stage: locked)).thaan);
      resolved.addAll(rest.resolved);
      problems.addAll(rest.problems);
      waiting.addAll(rest.waiting);
    }

    if (stage != null) _stage = stage;
    return _ScanOutcome(resolved: resolved, problems: problems, waiting: waiting);
  }

  Future<void> _confirmSend() async {
    if (_items.isEmpty || _stage == null || _vendorId == null) return;
    final stage = _stage!;

    final ok = await showConfirmDialog(
      context,
      title: 'Send ${_items.length} piece${_items.length == 1 ? '' : 's'} for ${tripLabel(stage, _through)}?',
      message: (_vendorId == _vendorInHouse
              ? 'Going to in-house.'
              : 'Going to ${ref.read(coreVendorsProvider).value?.firstWhere((v) => v.id == _vendorId).name ?? 'that vendor'}.') +
          (_waiting.isEmpty ? '' : '\n\n${_waiting.length} still waiting for connection stay on this screen.'),
      confirmLabel: 'Send',
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      final message = await ref.read(handoverRepositoryProvider).sendBatch(
            stage: stage,
            vendorId: _vendorId == _vendorInHouse ? null : _vendorId,
            thaanIds: [for (final t in _items) t.id],
            throughStage: _through,
          );
      if (!mounted) return;
      showOk(context, message);
      setState(() {
        _items.clear();
        _through = null;
      });
      _persist();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vendors = ref.watch(coreVendorsProvider);
    final also = _alsoOptions();
    // A choice made for another vendor or stage doesn't carry over.
    if (_through != null && !also.contains(_through)) _through = null;

    return AppPage(
      title: 'Handovers',
      actions: const [ThemeButton()],
      padded: false,
      body: ScannerWedge(
        onCode: _enqueue,
        enabled: !_busy,
        child: Column(
        children: [
          widget.toggle,
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: PickerField(
                    label: 'Stage',
                    value: _stage ?? _inHouse,
                    hint: 'Auto',
                    allowClear: true,
                    options: [
                      PickerOption(_inHouse, 'Auto'),
                      ...plainOptions(kSendableStages),
                    ],
                    onChanged: (v) {
                      setState(() {
                        _stage = (v == null || v == _inHouse) ? null : v;
                        _dropIneligibleVendor();
                        _items.clear();
                      });
                      _persist();
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: vendors.when(
                    loading: () => const Skeleton(height: 52, radius: 12),
                    error: (e, _) => InlineNotice('$e', warning: true),
                    data: (rows) => PickerField(
                      label: 'Vendor',
                      value: _vendorId,
                      hint: 'Choose…',
                      // Once a stage is known, only vendors who actually do it are
                      // worth offering — see _dropIneligibleVendor.
                      options: [
                        const PickerOption(_vendorInHouse, 'In-house'),
                        for (final v in rows)
                          if (_stage == null || v.stages.contains(_stage)) PickerOption(v.id, v.name),
                      ],
                      onChanged: (v) => setState(() {
                        _vendorId = v;
                      }),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (also.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: PickerField(
                label: 'Stages this trip',
                value: _through ?? _inHouse,
                options: [
                  PickerOption(_inHouse, '${_stage!} only'),
                  for (final s in also) PickerOption(s, tripLabel(_stage!, s)),
                ],
                onChanged: (v) => setState(() => _through = (v == null || v == _inHouse) ? null : v),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: _LiveScanner(camera: widget.camera, onCode: _enqueue),
          ),
          _intakeStatus(),
          if (_items.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SectionHeader(
                'Scanned · ${_items.length}',
                top: 0,
                trailing: AppButton.ghost(
                  label: 'Clear',
                  compact: true,
                  onPressed: () {
                    setState(() {
                      _items.clear();
                      _waiting.clear();
                    });
                    _persist();
                    _scheduleRetry();
                  },
                ),
              ),
            ),
          Expanded(
            child: _items.isEmpty && _waiting.isEmpty
                ? const EmptyState(title: 'Nothing scanned yet.', icon: Icons.qr_code_scanner)
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    children: [
                      _WaitingList(
                        codes: _waiting,
                        busy: _busy,
                        onRetry: _retryWaiting,
                        onRemove: (i) {
                          setState(() => _waiting.removeAt(i));
                          _persist();
                          _scheduleRetry();
                        },
                      ),
                      AppListGroup(
                        children: [
                          for (final (i, t) in _items.indexed)
                            AppListRow(
                              title: t.code,
                              titleMono: true,
                              subtitle: '${t.baleCode} · ${t.itemName}',
                              trailing: AppIconButton(
                                icon: Icons.close,
                                tooltip: 'Remove',
                                onPressed: () {
                                  setState(() => _items.removeAt(i));
                                  _persist();
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
          ),
        ],
      ),
      ),
      bottomBar: BottomActionBar(
        primary: AppButton.primary(
          label: 'Send${_items.isNotEmpty ? ' ${_items.length}' : ''}',
          icon: Icons.north_east,
          busy: _busy,
          onPressed: _items.isEmpty || _checking || _stage == null || _vendorId == null ? null : _confirmSend,
        ),
      ),
    );
  }
}

// ── Receive ──────────────────────────────────────────────────────────────

class _ReceivePanel extends ConsumerStatefulWidget {
  const _ReceivePanel({required this.toggle, required this.camera});
  final Widget toggle;
  final _HandoverCamera camera;

  @override
  ConsumerState<_ReceivePanel> createState() => _ReceivePanelState();
}

/// One group in a receive: the Thaans that share a colour and a motif. Either
/// a record that already exists on the server (a later delivery of a
/// colourway made at Print) or one to make right now, which the server
/// only learns of when the batch is confirmed.
class _RecordGroup {
  _RecordGroup.existing(CorePipelineRecord record)
      : colourwayId = record.id,
        code = record.code,
        colourId = null,
        colourLabel = record.colour,
        secondaryColourId = null,
        secondaryColourLabel = null,
        motifCategoryId = null,
        motifCategoryLabel = record.motifCategory,
        motifId = null,
        motifLabel = record.motif,
        existingCount = record.thaanCount;

  _RecordGroup.fresh({
    required String this.colourId,
    required this.colourLabel,
    required this.secondaryColourId,
    required this.secondaryColourLabel,
    required String this.motifCategoryId,
    required this.motifCategoryLabel,
    required String this.motifId,
    required this.motifLabel,
  })  : colourwayId = null,
        code = null,
        existingCount = 0;

  /// Null until the server makes it — i.e. for a record made in this session.
  final String? colourwayId;
  final String? code;
  final String? colourId;
  final String? colourLabel;
  final String? secondaryColourId;
  final String? secondaryColourLabel;
  final String? motifCategoryId;
  final String? motifCategoryLabel;
  final String? motifId;
  final String? motifLabel;

  /// Thaans already in an existing record, before this delivery.
  final int existingCount;

  bool get isNew => colourwayId == null;

  /// "Red · Peacock", or "Red / Gold · Peacock" with a secondary colour —
  /// how the group is named everywhere on the panel.
  String get label {
    final colour = [
      if (colourLabel != null && colourLabel!.isNotEmpty) colourLabel!,
      if (secondaryColourLabel != null && secondaryColourLabel!.isNotEmpty) secondaryColourLabel!,
    ].join(' / ');
    final motif = motifLabel ?? motifCategoryLabel;
    final parts = [
      if (colour.isNotEmpty) colour,
      if (motif != null && motif.isNotEmpty) motif,
    ];
    if (parts.isEmpty) return code ?? 'Record';
    return parts.join(' · ');
  }

  /// A short version for the row's trailing button, where there is no room
  /// for a sentence.
  String get shortLabel => code ?? label;
}

class _ReceivePanelState extends ConsumerState<_ReceivePanel>
    with WidgetsBindingObserver, _ScanIntake<_ReceivePanel, CoreThaanForReceive> {
  @override
  bool _has(String code) => _items.any((t) => t.code == code) || _waiting.contains(code);

  @override
  bool get _holdScans => _busy;

  final _items = <CoreThaanForReceive>[];
  bool _busy = false;

  /// The groups made or picked in this receive, and which group each
  /// eligible Thaan is sorted into (by Thaan id; absent means none).
  final _groups = <_RecordGroup>[];
  final _assignment = <String, int>{};
  final _waiting = <String>[];
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restore();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _retryWaiting();
  }

  /// Whatever was scanned before the app closed comes back, looked up
  /// afresh so a Thaan received meanwhile drops out with a reason. The
  /// groups do not survive — they are a minute's work; the scanning is not.
  Future<void> _restore() async {
    final codes = await ScanDraftStore.instance.read(_receiveDraftKey);
    if (codes.isEmpty || !mounted) return;
    setState(() => _busy = true);
    final outcome = await _resolve(codes);
    if (!mounted) return;
    _take(outcome);
    setState(() => _busy = false);
    if (outcome.resolved.isNotEmpty) {
      showOk(context, 'Restored ${outcome.resolved.length} scanned piece${outcome.resolved.length == 1 ? '' : 's'} from before the app closed.');
    }
    if (outcome.problems.isNotEmpty) {
      _reject(outcome.problems);
    }
  }

  /// Folds a lookup's outcome into the batch: answered ones join the list
  /// (and the one open group, if that is how this receive is being sorted),
  /// unanswered ones wait. Then saves, and keeps the retry going or not.
  @override
  void _take(_ScanOutcome<CoreThaanForReceive> outcome) {
    setState(() {
      _items.addAll(outcome.resolved);
      if (_groups.length == 1) {
        for (final t in outcome.resolved) {
          if (t.canRecord && t.colourwayId == null) _assignment[t.id] = 0;
        }
      }
      for (final code in outcome.waiting) {
        if (!_waiting.contains(code)) _waiting.add(code);
      }
    });
    _persist();
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = _waiting.isEmpty ? null : Timer(_retryEvery, _retryWaiting);
  }

  Future<void> _retryWaiting() async {
    if (_waiting.isEmpty || _busy || !mounted) return;
    setState(() => _busy = true);
    final outcome = await _resolve(List<String>.of(_waiting));
    if (!mounted) return;
    setState(() {
      _waiting.removeWhere((c) => !outcome.waiting.contains(c));
      _busy = false;
    });
    _take(outcome);
    if (outcome.problems.isNotEmpty) {
      _reject(outcome.problems);
    }
  }

  void _persist() => ScanDraftStore.instance.save(_receiveDraftKey, [for (final t in _items) t.code, ..._waiting]);

  /// The Thaans this receive is allowed to sort — back from Print or later.
  List<CoreThaanForReceive> get _eligible => [for (final t in _items) if (t.canRecord) t];

  /// Resolves each newly scanned code against `/handovers/lookup-receive`,
  /// skipping any already in the batch.
  @override
  Future<_ScanOutcome<CoreThaanForReceive>> _resolve(List<String> codes) {
    final repo = ref.read(handoverRepositoryProvider);
    final fresh = {
      for (final code in codes)
        if (!_items.any((t) => t.code == code)) code,
    }.toList();
    return _lookupAll(fresh, repo.lookupForReceive);
  }

  /// Clear wipes the batch; a receive that went through leaves the labels
  /// still waiting for a connection, since they were not part of it.
  void _clear({bool keepWaiting = false}) {
    setState(() {
      _items.clear();
      _groups.clear();
      _assignment.clear();
      if (!keepWaiting) _waiting.clear();
    });
    _persist();
    _scheduleRetry();
  }

  void _removeItem(int i) {
    setState(() {
      _assignment.remove(_items[i].id);
      _items.removeAt(i);
    });
    _persist();
  }

  /// Drops a group; whatever was sorted into it becomes unsorted again, and
  /// the groups after it shift down one.
  void _removeGroup(int index) => setState(() {
        _groups.removeAt(index);
        for (final id in _assignment.keys.toList()) {
          final g = _assignment[id]!;
          if (g == index) {
            _assignment.remove(id);
          } else if (g > index) {
            _assignment[id] = g - 1;
          }
        }
      });

  /// "New group": the sheet hands back a group (made here, or one of the
  /// records already in the pipeline). With a [forThaan], that Thaan is
  /// sorted into it straight away.
  Future<int?> _newGroup({CoreThaanForReceive? forThaan}) async {
    final group = await showAppSheet<_RecordGroup>(
      context,
      title: 'New group',
      subtitle: 'The pieces that share one colour and one motif become one record.',
      child: _GroupSheet(
        excludeIds: {for (final g in _groups) if (g.colourwayId != null) g.colourwayId!},
      ),
    );
    if (group == null || !mounted) return null;
    setState(() {
      _groups.add(group);
      final index = _groups.length - 1;
      if (forThaan != null) {
        _assignment[forThaan.id] = index;
      } else {
        // A group made from the card takes everything not yet sorted: the
        // delivery is usually one design, and nobody should have to tap
        // each Thaan to say so. A second design is a second group, and
        // Sort… moves Thaans across.
        for (final t in _eligible) {
          if (_assignment[t.id] == null && t.colourwayId == null) _assignment[t.id] = index;
        }
      }
    });
    return _groups.length - 1;
  }

  /// Which group [t] goes in — one of those made so far, none, or a new
  /// one made right here.
  Future<void> _pickGroupFor(CoreThaanForReceive t) async {
    final current = _assignment[t.id];
    final picked = await showAppSheet<int>(
      context,
      title: 'Sort ${t.code}',
      subtitle: t.recordLabel == null ? 'Not in a record yet.' : 'Now in ${t.recordLabel}.',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_groups.isEmpty)
            const InlineNotice('No groups yet — make one for this piece.')
          else
            AppListGroup(
              children: [
                for (final (i, g) in _groups.indexed)
                  AppListRow(
                    title: g.label,
                    subtitle: _groupSubtitle(g),
                    selected: i == current,
                    trailing: i == current ? Icon(Icons.check, color: context.p.primary) : null,
                    onTap: () => Navigator.pop(context, i),
                  ),
                AppListRow(
                  title: 'None',
                  subtitle: 'Receive it without sorting',
                  selected: current == null,
                  trailing: current == null ? Icon(Icons.check, color: context.p.primary) : null,
                  onTap: () => Navigator.pop(context, -1),
                ),
              ],
            ),
          const SizedBox(height: 12),
          AppButton.secondary(
            label: 'New group',
            icon: Icons.add,
            onPressed: () => Navigator.pop(context, -2),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == -2) {
      await _newGroup(forThaan: t);
      return;
    }
    setState(() {
      if (picked < 0) {
        _assignment.remove(t.id);
      } else {
        _assignment[t.id] = picked;
      }
    });
  }

  int _countIn(int index) => _assignment.values.where((g) => g == index).length;

  String _groupSubtitle(_RecordGroup g) {
    final n = _countIn(_groups.indexOf(g));
    return [
      '$n piece${n == 1 ? '' : 's'} here',
      g.isNew ? 'new record' : '${g.code} · ${g.existingCount} already',
    ].join(' · ');
  }

  Future<void> _confirmReceive() async {
    if (_items.isEmpty) return;

    final specs = <ReceiveRecordSpec>[];
    final lines = <String>[];
    for (final (i, g) in _groups.indexed) {
      final ids = [
        for (final t in _eligible)
          if (_assignment[t.id] == i) t.id,
      ];
      if (ids.isEmpty) continue;
      specs.add(ReceiveRecordSpec(
        colourwayId: g.colourwayId,
        newRecord: g.isNew
            ? (
                colourId: g.colourId!,
                secondaryColourId: g.secondaryColourId,
                motifCategoryId: g.motifCategoryId!,
                motifId: g.motifId!,
              )
            : null,
        thaanIds: ids,
      ));
      lines.add('${g.label} — ${ids.length} piece${ids.length == 1 ? '' : 's'}${g.isNew ? ' (new record)' : ''}');
    }
    final unsorted = _eligible.where((t) => _assignment[t.id] == null && t.colourwayId == null).length;
    if (unsorted > 0) {
      lines.add('$unsorted back from Print will be received without a record');
    }

    // Named when the whole batch is coming back from one stage — the usual
    // case, and the fact that actually matters to whoever is confirming
    // this. A mixed batch falls back to just the count, since no single
    // stage name would be true of all of them.
    final stages = _items.map((t) => tripLabel(t.stage, t.throughStage)).toSet();
    final title = stages.length == 1
        ? 'Receiving ${_items.length} piece${_items.length == 1 ? '' : 's'} after ${stages.first}?'
        : 'Receive ${_items.length} piece${_items.length == 1 ? '' : 's'}?';

    final ok = await showConfirmDialog(
      context,
      title: title,
      message: (lines.isEmpty
              ? 'Confirm all of these are physically back in hand.'
              : '${lines.map((l) => '• $l').join('\n')}\n\nAll of it goes in as one delivery, one bill.') +
          (_waiting.isEmpty ? '' : '\n\n${_waiting.length} still waiting for connection stay on this screen.'),
      confirmLabel: 'Receive',
    );
    if (!ok || !mounted) return;

    setState(() => _busy = true);
    try {
      final message = await ref.read(handoverRepositoryProvider).receiveBatch(
            [for (final t in _items) t.id],
            records: specs,
          );
      if (!mounted) return;
      showOk(context, message);
      _clear(keepWaiting: true);
      if (specs.isNotEmpty) {
        ref.invalidate(pipelineRecordsProvider);
        ref.invalidate(coreRecordsProvider);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final canSort = _eligible.isNotEmpty;

    return AppPage(
      title: 'Handovers',
      actions: const [ThemeButton()],
      padded: false,
      body: ScannerWedge(
        onCode: _enqueue,
        enabled: !_busy,
        child: Column(
        children: [
          widget.toggle,
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: InlineNotice(
              "Scan whatever's coming back — it doesn't matter which stage or which vendor each piece is from.",
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: _LiveScanner(camera: widget.camera, onCode: _enqueue),
          ),
          _intakeStatus(),
          if (_items.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SectionHeader(
                'Scanned · ${_items.length}',
                top: 0,
                trailing: AppButton.ghost(label: 'Clear', compact: true, onPressed: _busy ? null : _clear),
              ),
            ),
          Expanded(
            child: _items.isEmpty && _waiting.isEmpty
                ? const EmptyState(title: 'Nothing scanned yet.', icon: Icons.qr_code_scanner)
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    children: [
                      _WaitingList(
                        codes: _waiting,
                        busy: _busy,
                        onRetry: _retryWaiting,
                        onRemove: (i) {
                          setState(() => _waiting.removeAt(i));
                          _persist();
                          _scheduleRetry();
                        },
                      ),
                      AppListGroup(
                        children: [
                          for (final (i, t) in _items.indexed) _thaanRow(i, t),
                        ],
                      ),
                      if (canSort) ...[
                        const SizedBox(height: 12),
                        _SortCard(
                          groups: _groups,
                          countIn: _countIn,
                          // One already in a record stays there unless moved — that's sorted.
                          unsorted: _eligible.where((t) => _assignment[t.id] == null && t.colourwayId == null).length,
                          onNewGroup: _busy ? null : () => _newGroup(),
                          onRemoveGroup: _busy ? null : _removeGroup,
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
      ),
      bottomBar: BottomActionBar(
        primary: AppButton.primary(
          label: 'Receive${_items.isNotEmpty ? ' ${_items.length}' : ''}',
          icon: Icons.south_west,
          busy: _busy,
          onPressed: _items.isEmpty || _checking ? null : _confirmReceive,
        ),
      ),
    );
  }

  /// One scanned Thaan. Back from Print or later, it carries a group
  /// picker; earlier than that it is received as it is, and says so only
  /// when there is sorting going on around it.
  Widget _thaanRow(int i, CoreThaanForReceive t) {
    final group = _assignment[t.id];
    final g = group == null ? null : _groups[group];
    final subtitle = [
      '${t.baleCode} · ${t.vendorName} — ${tripLabel(t.stage, t.throughStage)}',
      // Where it's moving from, when it already sits in a different record.
      if (t.canRecord && t.colourwayId != null && g != null && g.colourwayId != t.colourwayId)
        'moving from ${t.recordLabel}',
    ].join(' · ');

    return AppListRow(
      title: t.code,
      titleMono: true,
      subtitle: subtitle,
      onTap: t.canRecord && !_busy ? () => _pickGroupFor(t) : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (t.canRecord)
            AppButton.ghost(
              label: g?.shortLabel ?? (t.colourwayId == null ? 'Sort…' : (t.recordCode ?? 'In a record')),
              icon: Icons.expand_more,
              compact: true,
              onPressed: _busy ? null : () => _pickGroupFor(t),
            ),
          AppIconButton(
            icon: Icons.close,
            tooltip: 'Remove',
            onPressed: _busy ? null : () => _removeItem(i),
          ),
        ],
      ),
    );
  }
}

/// "Sort into records" — the groups made in this receive, how many Thaans
/// each has so far, and the way to make another.
class _SortCard extends StatelessWidget {
  const _SortCard({
    required this.groups,
    required this.countIn,
    required this.unsorted,
    required this.onNewGroup,
    required this.onRemoveGroup,
  });

  final List<_RecordGroup> groups;
  final int Function(int index) countIn;
  final int unsorted;
  final VoidCallback? onNewGroup;
  final ValueChanged<int>? onRemoveGroup;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      emphasis: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CardTitle(
            'Sort into records',
            subtitle: unsorted == 0
                ? 'Every piece back from Print has a group.'
                : '$unsorted back from Print still unsorted — make a group, or tap a piece to sort it.',
          ),
          const SizedBox(height: 10),
          if (groups.isEmpty)
            const InlineNotice(
              'Pick a colour and a motif for this delivery — every scanned piece goes into that record. '
              'A second design is a second group; Sort… moves pieces across.',
              icon: Icons.palette_outlined,
            )
          else
            AppListGroup(
              children: [
                for (final (i, g) in groups.indexed)
                  AppListRow(
                    dense: true,
                    title: g.label,
                    subtitle: [
                      '${countIn(i)} piece${countIn(i) == 1 ? '' : 's'}',
                      g.isNew ? 'new record' : '${g.code} · ${g.existingCount} already',
                    ].join(' · '),
                    trailing: AppIconButton(
                      icon: Icons.close,
                      tooltip: 'Remove group',
                      onPressed: onRemoveGroup == null ? null : () => onRemoveGroup!(i),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 12),
          AppButton.secondary(label: 'New group', icon: Icons.add, onPressed: onNewGroup),
        ],
      ),
    );
  }
}

/// New group: a colour, an optional secondary colour, a motif category and
/// a motif from the Master Lists — or one of the records already in the
/// pipeline, for a delivery that's going into colourways made at Print.
/// Pops with the [_RecordGroup]. Rendered inside [showAppSheet].
class _GroupSheet extends ConsumerStatefulWidget {
  const _GroupSheet({required this.excludeIds});

  /// Records already grouped in this session — offered once, not twice.
  final Set<String> excludeIds;

  @override
  ConsumerState<_GroupSheet> createState() => _GroupSheetState();
}

class _GroupSheetState extends ConsumerState<_GroupSheet> {
  String? _colourId;
  String? _secondaryColourId;
  String? _motifCategoryId;
  String? _motifId;

  bool get _canAdd => _colourId != null && _motifCategoryId != null && _motifId != null;

  static String? _labelOf(List<CoreOption>? values, String? id) {
    if (id == null) return null;
    for (final v in values ?? const <CoreOption>[]) {
      if (v.id == id) return v.label;
    }
    return null;
  }

  static List<PickerOption> _pickOptions(List<CoreOption> values) => [
        for (final v in values) PickerOption(v.id, v.label, color: v.swatch),
      ];

  void _add(CoreOptions o) {
    Navigator.pop(
      context,
      _RecordGroup.fresh(
        colourId: _colourId!,
        colourLabel: _labelOf(o['colour'], _colourId),
        secondaryColourId: _secondaryColourId,
        secondaryColourLabel: _labelOf(o['colour'], _secondaryColourId),
        motifCategoryId: _motifCategoryId!,
        motifCategoryLabel: _labelOf(o['motif_category'], _motifCategoryId),
        motifId: _motifId!,
        motifLabel: _labelOf(o['motif'], _motifId),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final options = ref.watch(coreOptionsProvider);
    final records = ref.watch(pipelineRecordsProvider('in_pipeline'));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        options.when(
          loading: () => const LoadingState(rows: 4),
          error: (e, _) => InlineNotice('$e', icon: Icons.cloud_off_outlined, warning: true),
          data: (o) {
            final colours = _pickOptions(o['colour'] ?? const []);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PickerField(
                  label: 'Colour',
                  required: true,
                  value: _colourId,
                  hint: 'Choose…',
                  options: colours,
                  onChanged: (v) => setState(() => _colourId = v),
                ),
                const SizedBox(height: 12),
                PickerField(
                  label: 'Secondary colour',
                  value: _secondaryColourId,
                  hint: 'None',
                  allowClear: true,
                  options: colours,
                  onChanged: (v) => setState(() => _secondaryColourId = v),
                ),
                const SizedBox(height: 12),
                PickerField(
                  label: 'Motif category',
                  required: true,
                  value: _motifCategoryId,
                  hint: 'Choose…',
                  options: _pickOptions(o['motif_category'] ?? const []),
                  onChanged: (v) => setState(() {
                    // A re-confirm is not a change; a change clears the motif.
                    if (_motifCategoryId == v) return;
                    _motifCategoryId = v;
                    _motifId = null;
                  }),
                ),
                const SizedBox(height: 12),
                PickerField(
                  label: 'Motif',
                  required: true,
                  value: _motifId,
                  hint: _motifCategoryId == null ? 'Pick a category first' : 'Choose…',
                  options: _pickOptions(narrow(o['motif'], _motifCategoryId)),
                  onChanged: (v) => setState(() => _motifId = v),
                ),
                const SizedBox(height: 16),
                AppButton.primary(
                  label: 'Add group',
                  icon: Icons.add,
                  onPressed: _canAdd ? () => _add(o) : null,
                ),
              ],
            );
          },
        ),
        const SectionHeader('Or an existing record', top: 20),
        records.when(
          loading: () => const LoadingState(rows: 3),
          error: (e, _) => InlineNotice('$e', icon: Icons.cloud_off_outlined, warning: true),
          data: (rows) {
            final offered = [for (final r in rows) if (!widget.excludeIds.contains(r.id)) r];
            if (offered.isEmpty) {
              return const InlineNotice('Nothing in the pipeline right now — every delivery starts with a new group.');
            }
            return AppListGroup(
              children: [
                for (final r in offered)
                  AppListRow(
                    leading: RowThumb(color: r.swatch, icon: r.swatch == null ? Icons.palette_outlined : null),
                    title: r.name,
                    subtitle: r.summary,
                    chevron: true,
                    onTap: () => Navigator.pop(context, _RecordGroup.existing(r)),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}
