import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_zxing/scanner.dart';
import 'package:image_picker/image_picker.dart';
import '../l10n/app_localizations.dart';
import '../services/nfc_coordinator.dart';
import '../services/qr_image_decoder.dart';
import '../widgets/stacked_action_button.dart';
import 'bolt_card_charge_prompt.dart';

class QrScanScreen extends StatefulWidget {
  const QrScanScreen({super.key, this.title});

  /// Custom title; if null, falls back to the localized "Scan QR".
  final String? title;

  @override
  State<QrScanScreen> createState() => _QrScanScreenState();
}

class _QrScanScreenState extends State<QrScanScreen> {
  // Owns the camera: QR codes only, read inside a centred window.
  final ScannerController _scanner = ScannerController(
    formats: {BarcodeFormat.qrCode},
    // The full options rather than the camera preset, which skips inverted
    // (light on dark) codes: dark-mode wallets show their invoices that way.
    options: const ReaderOptions(),
    scanWindow: const ScanWindow.centered(width: 0.8),
  );
  bool _handled = false;

  // A tapped Bolt Card can only be charged, not paid to: inform, then charge.
  late final NfcTapHandler _nfcHandler;

  @override
  void initState() {
    super.initState();
    _nfcHandler = (tag) => promptBoltCardChargeOnly(context, tag);
    NfcCoordinator.instance.pushHandler(_nfcHandler);
  }

  @override
  void dispose() {
    NfcCoordinator.instance.removeHandler(_nfcHandler);
    _scanner.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled || !mounted || capture.barcodes.isEmpty) return;
    final code = capture.barcode.text;
    if (code.isEmpty) return;
    _finish(code);
  }

  Future<void> _toggleTorch() async {
    try {
      await _scanner.toggleTorch();
    } catch (_) {
      // No flash on this camera (e.g. the front one).
    }
  }

  Future<void> _switchCamera() async {
    try {
      await _scanner.switchCamera();
    } catch (_) {
      // Only one camera on this device.
    }
  }

  /// Pops the scanner exactly once with [result]. Guards against the camera
  /// stream (or an NFC/paste callback) firing a second pop after the route has
  /// already been dismissed — e.g. by the system back button. That extra pop
  /// would remove the screen underneath and black out the app.
  void _finish(String? result) {
    if (_handled || !mounted) return;
    _handled = true;
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop(result);
  }

  Future<void> _paste() async {
    if (_handled) return;
    final l10n = AppLocalizations.of(context)!;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted) return;
    if (text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.clipboardEmpty)),
      );
      return;
    }
    _finish(text);
  }

  // The app-wide ambient reader already captures NFC taps (and shows the
  // Bolt Card charge-only prompt via the registered handler), so this button
  // is just a hint to hold the tag near the phone.
  void _readNfc() {
    final l10n = AppLocalizations.of(context)!;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(l10n.nfcHoldTag)));
  }

  Future<void> _pickImage() async {
    if (_handled) return;
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null) return;
    final code = await decodeQrFromImage(picked.path);
    if (!mounted) return;
    if (code == null) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.imageNoQr)));
      return;
    }
    _finish(code);
  }

  /// Shown instead of the preview when the camera can't be used. Paste, NFC
  /// and Image in the bottom bar keep working.
  Widget _cameraError(AppLocalizations l10n, ScannerException error) {
    final permission = error is CameraPermissionException;
    return Center(
      child: Padding(
        // Clear of the bottom bar.
        padding: const EdgeInsets.fromLTRB(32, 32, 32, 120),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.no_photography_outlined, size: 48),
            const SizedBox(height: 16),
            Text(
              permission
                  ? l10n.scanCameraPermissionTitle
                  : l10n.scanCameraUnavailableTitle,
              style: Theme.of(context).textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              permission
                  ? l10n.scanCameraPermissionMessage
                  : l10n.scanCameraUnavailableMessage,
              style: const TextStyle(color: Colors.grey),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            TextButton(
              onPressed: () => _scanner.start(),
              child: Text(l10n.appTryAgain),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      // A back gesture pops this route; mark it handled so an in-flight camera
      // detection can't fire a second pop and black out the app.
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _handled = true;
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title ?? l10n.commonScanQr),
        actions: [
          IconButton(
            icon: const Icon(Icons.flash_on),
            onPressed: _toggleTorch,
          ),
          IconButton(
            icon: const Icon(Icons.cameraswitch),
            onPressed: _switchCamera,
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(
            // The app bar and bottom bar hold the controls; the first hit pops.
            child: BarcodeScanner(
              controller: _scanner,
              onDetect: _onDetect,
              // Own views, so their texts come from the app's translations:
              // the scanner's built-in ones don't cover all its languages.
              placeholderBuilder: (_) =>
                  const Center(child: CircularProgressIndicator()),
              errorBuilder: (_, error) => _cameraError(l10n, error),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  vertical: 16,
                  horizontal: 24,
                ),
                color: Colors.black.withValues(alpha: 0.55),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    StackedActionButton(
                      icon: Icons.content_paste,
                      label: l10n.commonPaste,
                      onPressed: _paste,
                    ),
                    StackedActionButton(
                      icon: Icons.nfc,
                      label: l10n.commonNfc,
                      onPressed: _readNfc,
                    ),
                    StackedActionButton(
                      icon: Icons.image_outlined,
                      label: l10n.commonImage,
                      onPressed: _pickImage,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
