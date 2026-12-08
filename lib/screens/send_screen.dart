import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import '../l10n/app_localizations.dart';
import '../services/avatar_seed.dart';
import '../services/bolt11.dart';
import '../services/contact_service.dart' show Contact;
import '../services/friendly_error.dart';
import '../services/lightning_router.dart';
import '../services/lnurl.dart';
import '../services/payment_feedback.dart';
import '../services/wallet_backend.dart';
import '../services/nfc_coordinator.dart';
import '../services/qr_image_decoder.dart';
import '../services/price_service.dart';
import '../widgets/payment_route_header.dart';
import '../widgets/stacked_action_button.dart';
import 'bolt12_action_screen.dart';
import 'bolt_card_charge_prompt.dart';
import 'lnurl_action_screen.dart';
import 'qr_scan_screen.dart';

class SendScreen extends StatefulWidget {
  const SendScreen({
    super.key,
    this.initialInvoice,
    this.fromContact,
    this.successAction,
  });

  final String? initialInvoice;
  final Contact? fromContact;

  /// LUD-09 action of the LNURL-pay request that produced [initialInvoice],
  /// shown once the payment has gone through.
  final LnurlSuccessAction? successAction;

  @override
  State<SendScreen> createState() => _SendScreenState();
}

class _SendScreenState extends State<SendScreen> {
  final bolt11Ctrl = TextEditingController();
  String? error;
  String? success;
  bool busy = false;
  Bolt11Decoded? decoded;
  bool expired = false;
  Timer? _expiryTimer;
  ({String seed, String name})? senderInfo;

  // A tapped Bolt Card can only be charged, not paid to: inform, then charge.
  late final NfcTapHandler _nfcHandler;

  @override
  void initState() {
    super.initState();
    bolt11Ctrl.addListener(_onChanged);
    _nfcHandler = (tag) => promptBoltCardChargeOnly(context, tag);
    NfcCoordinator.instance.pushHandler(_nfcHandler);
    if (widget.initialInvoice != null) {
      bolt11Ctrl.text = widget.initialInvoice!;
    } else {
      _onChanged();
    }
    if (widget.fromContact != null) {
      _loadSenderInfo();
    }
  }

  Future<void> _loadSenderInfo() async {
    final info = await getOwnAvatarInfo();
    if (mounted && info.seed.isNotEmpty) {
      setState(() => senderInfo = info);
    }
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    NfcCoordinator.instance.removeHandler(_nfcHandler);
    bolt11Ctrl.removeListener(_onChanged);
    bolt11Ctrl.dispose();
    super.dispose();
  }

  void _onChanged() {
    final next = decodeBolt11(bolt11Ctrl.text);
    if (next?.paymentHash != decoded?.paymentHash ||
        next?.amountMsat != decoded?.amountMsat ||
        next?.description != decoded?.description) {
      setState(() {
        decoded = next;
        expired = next?.isExpired() ?? false;
      });
      _watchExpiry();
    }
  }

  /// Flips [expired] the moment the shown invoice runs out, so the warning
  /// appears without the user having to touch the screen.
  void _watchExpiry() {
    _expiryTimer?.cancel();
    final d = decoded;
    if (d == null || expired) return;
    final left = d.expiresAt.difference(DateTime.now());
    _expiryTimer = Timer(left, () {
      if (mounted) setState(() => expired = true);
    });
  }

  /// An invoice without an amount cannot be paid: LNbits has no way to take
  /// the amount from the payer.
  bool get _amountless => decoded != null && decoded!.amountMsat == 0;

  /// Decides what to do with a scanned/pasted/tapped Lightning code.
  /// BOLT11 → fill the field in place. LNURL / Lightning address → replace
  /// the current Send screen with [LnurlActionScreen]. Anything else → just
  /// dump it in the field and let the user retry.
  Future<void> _handleIncomingCode(String code) async {
    final (:kind, code: payload) = classifyLightningCode(code);
    if (payload.isEmpty) return;
    switch (kind) {
      case LightningCodeKind.bolt11:
      case LightningCodeKind.unknown:
        bolt11Ctrl.text = payload;
      case LightningCodeKind.bolt12:
        if (!mounted) return;
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => Bolt12ActionScreen(code: payload)),
        );
      case LightningCodeKind.lnurl:
      case LightningCodeKind.lud17:
      case LightningCodeKind.webUrl:
        if (!mounted) return;
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => LnurlActionScreen(code: payload)),
        );
      case LightningCodeKind.onchain:
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              AppLocalizations.of(context)!.errorOnchainNotSupported,
            ),
          ),
        );
    }
  }

  Future<void> _paste() async {
    final l10n = AppLocalizations.of(context)!;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.clipboardEmpty)));
      return;
    }
    await _handleIncomingCode(text);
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
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final picker = ImagePicker();
    final picked = await picker.pickImage(source: ImageSource.gallery);
    if (picked == null) return;
    final code = await decodeQrFromImage(picked.path);
    if (!mounted) return;
    if (code == null) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.imageNoQr)));
      return;
    }
    await _handleIncomingCode(code);
  }

  Future<void> _scanQr() async {
    final l10n = AppLocalizations.of(context)!;
    final code = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => QrScanScreen(title: l10n.commonScanQr)),
    );
    if (code == null || code.isEmpty) return;
    if (!mounted) return;
    await _handleIncomingCode(code);
  }

  Future<void> _pay() async {
    final l10n = AppLocalizations.of(context)!;
    final bolt11 = bolt11Ctrl.text.trim();
    if (bolt11.isEmpty) {
      setState(() => error = l10n.sendPasteFirst);
      return;
    }
    setState(() {
      busy = true;
      error = null;
      success = null;
    });
    try {
      final WalletBackend svc = await loadWalletBackend();
      final preimage = await svc.payInvoice(bolt11);
      if (!mounted) return;
      signalPaymentSuccess();
      await _showSuccessAction(svc, bolt11, preimage);
      if (!mounted) return;
      Navigator.popUntil(context, (r) => r.isFirst);
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() => error = friendlyError(AppLocalizations.of(context)!, e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  /// Shows what the recipient attached to an LNURL-pay (LUD-09), if anything.
  /// Only for the invoice the action was issued with: the field is editable,
  /// and another invoice paid from this screen is another recipient's.
  Future<void> _showSuccessAction(
    WalletBackend svc,
    String bolt11,
    String? preimage,
  ) async {
    final action = widget.successAction;
    if (action == null ||
        bolt11.toLowerCase() != widget.initialInvoice?.trim().toLowerCase()) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    var resolved = action.resolve(preimageHex: preimage);
    if (resolved == null && action.tag == 'aes') {
      // The secret decrypts with the preimage, which the backend only knows
      // once the payment has settled. Give it a few seconds, then say so
      // rather than dropping what the user paid for without a word.
      final hash = decodeBolt11(bolt11)?.paymentHash ?? '';
      for (var i = 0; i < 5 && resolved == null && hash.isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        try {
          resolved = action.resolve(
            preimageHex: await svc.paymentPreimage(hash),
          );
        } catch (_) {
          // Keep trying; the note below covers a lookup that never works.
        }
      }
      resolved ??= [
        if (action.description.isNotEmpty) action.description,
        l10n.successActionSecretUnavailable,
      ].join('\n\n');
      if (!mounted) return;
    }
    final text = resolved;
    if (text == null) return;
    final url = action.url;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.successActionTitle),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          if (url != null)
            TextButton(
              onPressed: () => launchUrl(
                Uri.parse(url),
                mode: LaunchMode.externalApplication,
              ),
              child: Text(l10n.successActionOpenLink),
            ),
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
            child: Text(l10n.commonCopy),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(MaterialLocalizations.of(ctx).closeButtonLabel),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    // Expiry is judged by this device's clock, which may be off, so it only
    // warns; the server decides. An invoice without an amount cannot be paid.
    final blocked = _amountless ? l10n.sendAmountlessNotSupported : null;
    final warning = blocked ?? (expired ? l10n.sendInvoiceExpired : null);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.sendTitle)),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.fromContact != null && senderInfo != null)
                  PaymentRouteHeader(
                    senderSeed: senderInfo!.seed,
                    senderName: senderInfo!.name,
                    recipientSeed: normalizeDestination(
                      widget.fromContact!.destination,
                    ),
                    recipientName: widget.fromContact!.name,
                  ),
                Row(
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
                    StackedActionButton(
                      icon: Icons.qr_code_scanner,
                      label: l10n.commonScan,
                      onPressed: _scanQr,
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: bolt11Ctrl,
                  maxLines: 4,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: l10n.sendBolt11Label,
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (decoded != null) ...[
                  const SizedBox(height: 16),
                  _DecodedCard(decoded: decoded!),
                ],
                if (warning != null) ...[
                  const SizedBox(height: 12),
                  Text(warning, style: const TextStyle(color: Colors.redAccent)),
                ],
                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: busy || blocked != null ? null : _pay,
                  child: busy
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l10n.sendPay),
                ),
                if (error != null) ...[
                  const SizedBox(height: 16),
                  Text(error!, style: const TextStyle(color: Colors.redAccent)),
                ],
                if (success != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    success!,
                    style: const TextStyle(color: Colors.greenAccent),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DecodedCard extends StatelessWidget {
  const _DecodedCard({required this.decoded});

  final Bolt11Decoded decoded;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final amountText = decoded.amountMsat == 0
        ? l10n.sendAnyAmount
        : l10n.sendAmountWithSats(
            decoded.amountMsat % 1000 == 0
                ? formatThousands(decoded.amountSats)
                : (decoded.amountMsat / 1000).toString(),
          );
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              amountText,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
            if (decoded.description.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                decoded.description,
                style: const TextStyle(color: Colors.grey),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
