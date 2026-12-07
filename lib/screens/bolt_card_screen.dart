import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../services/boltcard_verified_store.dart';
import '../services/boltcards_service.dart';
import '../services/friendly_error.dart';
import '../services/lnurl.dart';
import '../services/nfc_coordinator.dart';
import '../services/nfc_service.dart';
import '../services/ntag424.dart';
import '../widgets/stacked_action_button.dart' show bitcoinOrange;

/// Add, program, verify, and wipe Bolt Cards against the connected LNbits
/// server's `boltcards` extension. Programming and wiping write directly to the
/// physical NTAG424 chip over NFC (see [Ntag424]); no external app is needed.
class BoltCardScreen extends StatefulWidget {
  const BoltCardScreen({super.key});

  @override
  State<BoltCardScreen> createState() => _BoltCardScreenState();
}

class _BoltCardScreenState extends State<BoltCardScreen> {
  BoltcardsService? _service;
  List<BoltCard> _cards = [];
  bool _loading = true;
  bool _extensionMissing = false;
  String? _error;

  // external_ids of cards the user has successfully verified (shown as a green
  // "Verified" badge). Loaded from persistent storage on each refresh.
  Set<String> _verifiedIds = {};

  // True while the "hold your card" dialog is on screen, so NFC callbacks only
  // dismiss it (and never accidentally pop the screen itself).
  bool _nfcDialogOpen = false;

  @override
  void initState() {
    super.initState();
    // This screen owns NFC exclusively (raw DESFire reader mode for
    // programming/wiping), so suspend the app-wide ambient reader while it's up.
    NfcCoordinator.instance.suspend();
    _load();
  }

  @override
  void dispose() {
    NfcCoordinator.instance.resume();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final svc = _service ??= await BoltcardsService.fromStorage();
      final cards = await svc.listCards();
      final verified = await getVerifiedCardIds();
      if (!mounted) return;
      setState(() {
        _cards = cards;
        _verifiedIds = verified;
        _extensionMissing = false;
        _loading = false;
      });
    } on BoltcardsExtensionDisabled {
      if (!mounted) return;
      setState(() {
        _extensionMissing = true;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(AppLocalizations.of(context)!, e);
        _loading = false;
      });
    }
  }

  // ---- NFC dialog plumbing -------------------------------------------------

  Future<void> _showHoldDialog(String message) async {
    final l10n = AppLocalizations.of(context)!;
    _nfcDialogOpen = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(
          children: [
            const SizedBox(
              height: 24,
              width: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 16),
            Expanded(child: Text(message)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.of(context, rootNavigator: true).pop(),
            child: Text(l10n.commonCancel),
          ),
        ],
      ),
    );
    _nfcDialogOpen = false;
  }

  void _closeDialog() {
    if (_nfcDialogOpen && mounted) {
      Navigator.of(context, rootNavigator: true).pop();
      _nfcDialogOpen = false;
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Shows a failure with the underlying technical detail (the failing card
  /// command + status word) as selectable text, so issues can be diagnosed and
  /// reported rather than hidden behind a generic message.
  Future<void> _showErrorDetail(String title, Object err) {
    return showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title),
        content: SelectableText(
          err.toString(),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    );
  }

  /// Shows the technical detail for a failed NFC card operation, except for a
  /// lost-tag error (the card moved out of the field mid-operation), which is
  /// transient and warrants a "hold it still and try again" hint instead of a
  /// raw stack trace.
  Future<void> _showNfcError(String title, Object err) {
    final s = err.toString().toLowerCase();
    if (s.contains('tag was lost') || s.contains('taglost')) {
      return _showInfoDialog(AppLocalizations.of(context)!.boltCardTagLost);
    }
    return _showErrorDetail(title, err);
  }

  /// A result dialog that stays until the user taps OK (used for outcomes that
  /// must not be missed, unlike a transient snackbar).
  Future<void> _showInfoDialog(
    String message, {
    String? title,
    IconData? icon,
    Color? iconColor,
  }) {
    return showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: title == null
            ? null
            : Row(
                children: [
                  if (icon != null) ...[
                    Icon(icon, color: iconColor),
                    const SizedBox(width: 8),
                  ],
                  Expanded(child: Text(title)),
                ],
              ),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    );
  }

  // ---- Card operations -----------------------------------------------------

  Future<void> _addCard() async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;
    final form = await _showCardForm(l10n);
    if (form == null) return;

    BoltCard? created;
    Object? err;
    var done = false;
    NfcSession? session;
    try {
      // One continuous tap: read the chip's real UID, create the server record
      // with it, then program the chip. The createCard network call happens
      // while the card is held. Keeping the reader session open avoids the
      // Android tag chooser, and storing the real UID up front avoids a later
      // "Card UID mis-match".
      session = await runIsoDepSession(
        stopAfterAction: false,
        action: (iso) async {
          final card = await svc.createCard(
            name: form.name,
            uid: _hex(iso.tag.id),
            txLimitSats: form.txLimit,
            dailyLimitSats: form.dailyLimit,
          );
          created = card;
          await Ntag424(iso.transceive).programBoltcard(
            lnurlwTemplate: _lnurlwTemplate(svc, card.externalId),
            keys: BoltCardKeys.fromHex(card.k0, card.k1, card.k2),
          );
        },
        onComplete: (_) {
          done = true;
          _closeDialog();
        },
        onError: (e) {
          err = e;
          _closeDialog();
        },
      );
    } on NfcUnavailable {
      _snack(l10n.nfcUnavailable);
      return;
    } catch (e) {
      _snack(friendlyError(l10n, e));
      return;
    }

    try {
      if (!mounted) return;
      if (!done && err == null) {
        await _showHoldDialog(l10n.boltCardHoldToProgram);
      }
      if (err != null) {
        if (err is BoltcardsExtensionDisabled) {
          _snack(l10n.boltCardExtensionMissing);
        } else if (err is BoltcardUidAlreadyRegistered) {
          await _showInfoDialog(l10n.boltCardUidAlreadyRegistered);
        } else if (err is CardNotBlank) {
          await _showInfoDialog(l10n.boltCardNotBlank);
        } else {
          await _showNfcError(l10n.boltCardProgramFailed, err!);
        }
        // Remove the record if it was created before a later failure, so no
        // orphan (with an unprogrammed chip) lingers on the server.
        final c = created;
        if (c != null) {
          try {
            await svc.deleteCard(c.id);
          } catch (_) {}
        }
        return;
      }
      if (!done) return; // cancelled before the card was tapped
      await _showInfoDialog(l10n.boltCardProgrammed);
    } finally {
      await session.stop();
    }
    await _load();
  }

  Future<void> _program(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;

    final lnurlw = _lnurlwTemplate(svc, card.externalId);
    final keys = BoltCardKeys.fromHex(card.k0, card.k1, card.k2);

    Object? err;
    Uint8List? uid;
    NfcSession? session;
    try {
      // Keep the reader session open through the result dialog so the Android
      // tag-dispatch chooser doesn't grab the still-present card.
      session = await runIsoDepSession(
        stopAfterAction: false,
        action: (iso) => Ntag424(iso.transceive)
            .programBoltcard(lnurlwTemplate: lnurlw, keys: keys),
        onComplete: (u) {
          uid = u;
          _closeDialog();
        },
        onError: (e) {
          err = e;
          _closeDialog();
        },
      );
    } on NfcUnavailable {
      _snack(l10n.nfcUnavailable);
      return;
    } catch (e) {
      _snack(friendlyError(l10n, e));
      return;
    }

    try {
      if (!mounted) return;
      if (uid == null && err == null) {
        await _showHoldDialog(l10n.boltCardHoldToProgram);
      }

      if (err != null) {
        if (err is CardNotBlank) {
          await _showInfoDialog(l10n.boltCardNotBlank);
        } else {
          await _showNfcError(l10n.boltCardProgramFailed, err!);
        }
        return;
      }
      if (uid == null) return; // cancelled

      try {
        final uidHex = _hex(uid!);
        // (Re)programming restarts the chip's SDM read counter, so reset the
        // server counter to 0 to match; otherwise LNbits rejects scans as
        // replays ("This link is already used"). Also store the real UID.
        await svc.updateCard(card, uid: uidHex, counter: 0);
        // The chip was (re)written, so any prior verification no longer applies.
        await unmarkCardVerified(card.externalId);
        await _showInfoDialog(l10n.boltCardProgrammed);
      } catch (e) {
        await _showErrorDetail(l10n.boltCardProgramFailed, e);
      }
    } finally {
      await session.stop();
    }
    await _load();
  }

  Future<void> _verify(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;

    String? uri;
    Object? err;
    NfcSession? session;
    try {
      // Keep the reader session open through resolve + result dialog so the
      // Android tag-dispatch chooser doesn't grab the still-present card.
      session = await readNdefText(
        stopAfterRead: false,
        onRead: (s) {
          uri = s;
          _closeDialog();
        },
        onError: (e) {
          err = e;
          _closeDialog();
        },
      );
    } on NfcUnavailable {
      _snack(l10n.nfcUnavailable);
      return;
    } catch (e) {
      _snack(friendlyError(l10n, e));
      return;
    }

    try {
      if (!mounted) return;
      if (uri == null && err == null) {
        await _showHoldDialog(l10n.boltCardHoldToVerify);
      }
      if (uri == null) {
        if (err is NfcTagNotNdef) {
          _snack(l10n.boltCardVerifyNotProgrammed);
        } else if (err != null) {
          _snack(l10n.boltCardVerifyFailed);
        }
        return;
      }
      try {
        final decoded = decodeLnurl(uri!);
        final host = Uri.parse(decoded).host.toLowerCase();
        final myHost = Uri.parse(svc.baseUrl).host.toLowerCase();
        if (host != myHost) {
          await _showInfoDialog(l10n.boltCardVerifyWrongServer);
          return;
        }
        // Resolving the withdraw request confirms the card is live on the server.
        await fetchLnurl(decoded);
        await markCardVerified(card.externalId);
        if (mounted) setState(() => _verifiedIds.add(card.externalId));
        await _showInfoDialog(
          l10n.boltCardVerified,
          title: l10n.boltCardVerifiedBadge,
          icon: Icons.check_circle,
          iconColor: Colors.green,
        );
      } catch (e) {
        final msg = e.toString().toLowerCase();
        if (msg.contains('uid mis') || msg.contains('uid mismatch')) {
          // The chip works (the server processed the tap) but the UID stored in
          // the server record doesn't match the chip. Give an actionable hint
          // instead of the raw "LNURL error: Card UID mis-match".
          await _showInfoDialog(l10n.boltCardVerifyUidMismatch);
        } else if (msg.contains('already used')) {
          // The server's read counter is ahead of the (re)programmed chip, so
          // the scan looks like a replay. Re-programming resets the counter.
          await _showInfoDialog(l10n.boltCardVerifyCounterBehind);
        } else {
          // Show the server's actual reason for other failures.
          await _showErrorDetail(l10n.boltCardVerifyFailed, e);
        }
      }
    } finally {
      await session.stop();
    }
    await _load();
  }

  Future<void> _wipe(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;
    final ok = await _confirm(l10n, l10n.boltCardWipeConfirm, l10n.boltCardWipe);
    if (ok != true) return;

    final keys = BoltCardKeys.fromHex(card.k0, card.k1, card.k2);
    Object? err;
    bool done = false;
    NfcSession? session;
    try {
      // Keep the reader session open through the result dialog so the Android
      // tag-dispatch chooser doesn't grab the still-present card.
      session = await runIsoDepSession(
        stopAfterAction: false,
        action: (iso) => Ntag424(iso.transceive).wipe(keys),
        onComplete: (_) {
          done = true;
          _closeDialog();
        },
        onError: (e) {
          err = e;
          _closeDialog();
        },
      );
    } on NfcUnavailable {
      _snack(l10n.nfcUnavailable);
      return;
    } catch (e) {
      _snack(friendlyError(l10n, e));
      return;
    }

    try {
      if (!mounted) return;
      if (!done && err == null) {
        await _showHoldDialog(l10n.boltCardHoldToWipe);
      }
      if (err != null) {
        await _showNfcError(l10n.boltCardWipeFailed, err!);
        return;
      }
      if (done) {
        await unmarkCardVerified(card.externalId);
        if (mounted) setState(() => _verifiedIds.remove(card.externalId));
        await _showInfoDialog(l10n.boltCardWiped);
      }
    } finally {
      await session.stop();
    }
  }

  Future<void> _toggleEnabled(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;
    try {
      await svc.setEnabled(card.id, !card.enabled);
      await _load();
    } catch (e) {
      _snack(friendlyError(l10n, e));
    }
  }

  Future<void> _edit(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;
    final form = await _showCardForm(l10n, existing: card);
    if (form == null) return;
    try {
      await svc.updateCard(
        card,
        name: form.name,
        txLimitSats: form.txLimit,
        dailyLimitSats: form.dailyLimit,
      );
      await _load();
    } catch (e) {
      _snack(friendlyError(l10n, e));
    }
  }

  Future<void> _delete(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final svc = _service;
    if (svc == null) return;
    final ok =
        await _confirm(l10n, l10n.boltCardDeleteConfirm, l10n.boltCardDelete);
    if (ok != true) return;
    try {
      await svc.deleteCard(card.id);
      await unmarkCardVerified(card.externalId);
      await _load();
    } catch (e) {
      _snack(friendlyError(l10n, e));
    }
  }

  // ---- helpers -------------------------------------------------------------

  String _lnurlwTemplate(BoltcardsService svc, String externalId) {
    final base = svc.scanBaseUrl(externalId); // https://host/.../scan/extId
    final hostPath = base.replaceFirst(RegExp(r'^https?://'), '');
    return 'lnurlw://$hostPath?p=${'0' * 32}&c=${'0' * 16}';
  }

  static String _hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

  Future<bool?> _confirm(AppLocalizations l10n, String message, String action) {
    return showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    );
  }

  Future<_CardForm?> _showCardForm(
    AppLocalizations l10n, {
    BoltCard? existing,
  }) {
    final nameCtl = TextEditingController(text: existing?.name ?? '');
    final txCtl = TextEditingController(
        text: (existing?.txLimitSats ?? 100000).toString());
    final dailyCtl = TextEditingController(
        text: (existing?.dailyLimitSats ?? 500000).toString());

    return showDialog<_CardForm>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(existing == null ? l10n.boltCardAdd : l10n.boltCardEdit),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtl,
              decoration: InputDecoration(labelText: l10n.boltCardName),
            ),
            TextField(
              controller: txCtl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: l10n.boltCardTxLimit),
            ),
            TextField(
              controller: dailyCtl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: l10n.boltCardDailyLimit),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          TextButton(
            onPressed: () {
              final name = nameCtl.text.trim();
              final tx = int.tryParse(txCtl.text.trim()) ?? 0;
              final daily = int.tryParse(dailyCtl.text.trim()) ?? 0;
              if (name.isEmpty) return;
              Navigator.pop(
                context,
                _CardForm(name: name, txLimit: tx, dailyLimit: daily),
              );
            },
            child: Text(existing == null ? l10n.boltCardCreate : l10n.boltCardSave),
          ),
        ],
      ),
    );
  }

  // ---- UI ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.boltCardTitle)),
      floatingActionButton: (_extensionMissing || _loading)
          ? null
          : FloatingActionButton.extended(
              onPressed: _addCard,
              backgroundColor: bitcoinOrange,
              foregroundColor: Colors.white,
              icon: const Icon(Icons.add),
              label: Text(l10n.boltCardAdd),
            ),
      body: _buildBody(l10n),
    );
  }

  Widget _buildBody(AppLocalizations l10n) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_extensionMissing) {
      return _centeredNotice(Icons.extension_off, l10n.boltCardExtensionMissing);
    }
    if (_error != null) {
      return _centeredNotice(Icons.error_outline, _error!);
    }
    if (_cards.isEmpty) {
      return _centeredNotice(Icons.credit_card, l10n.boltCardNone);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        itemCount: _cards.length,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (_, i) => _cardTile(l10n, _cards[i]),
      ),
    );
  }

  Widget _centeredNotice(IconData icon, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: Theme.of(context).disabledColor),
            const SizedBox(height: 16),
            Text(text, textAlign: TextAlign.center),
          ],
        ),
      ),
    );
  }

  Widget _cardTile(AppLocalizations l10n, BoltCard card) {
    final verified = _verifiedIds.contains(card.externalId);
    return ListTile(
      onTap: () => _showCardActions(card),
      leading: Icon(
        Icons.credit_card,
        color: card.enabled ? null : Theme.of(context).disabledColor,
      ),
      title: Row(
        children: [
          Expanded(child: Text(card.name.isEmpty ? card.externalId : card.name)),
          if (verified) ...[
            const SizedBox(width: 8),
            _verifiedBadge(l10n),
          ],
        ],
      ),
      subtitle: Text(
        '${card.enabled ? l10n.boltCardEnabled : l10n.boltCardDisabled}'
        ' · ${l10n.boltCardCounter(card.counter)}\n'
        '${l10n.boltCardLimits(card.txLimitSats, card.dailyLimitSats)}',
      ),
      isThreeLine: true,
      trailing: IconButton(
        icon: const Icon(Icons.more_vert),
        onPressed: () => _showCardActions(card),
      ),
    );
  }

  Widget _verifiedBadge(AppLocalizations l10n) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.green.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.green),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.check_circle, size: 14, color: Colors.green),
          const SizedBox(width: 4),
          Text(
            l10n.boltCardVerifiedBadge,
            style: const TextStyle(fontSize: 12, color: Colors.green),
          ),
        ],
      ),
    );
  }

  /// Bottom sheet with the per-card actions; opened by tapping the row or the
  /// trailing menu icon.
  Future<void> _showCardActions(BoltCard card) async {
    final l10n = AppLocalizations.of(context)!;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.nfc),
              title: Text(l10n.boltCardProgram),
              onTap: () => Navigator.pop(context, 'program'),
            ),
            ListTile(
              leading: const Icon(Icons.verified_outlined),
              title: Text(l10n.boltCardVerify),
              onTap: () => Navigator.pop(context, 'verify'),
            ),
            ListTile(
              leading: Icon(card.enabled
                  ? Icons.toggle_off_outlined
                  : Icons.toggle_on_outlined),
              title: Text(
                  card.enabled ? l10n.boltCardDisable : l10n.boltCardEnable),
              onTap: () => Navigator.pop(context, 'toggle'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(l10n.boltCardEdit),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: Text(l10n.boltCardWipe),
              onTap: () => Navigator.pop(context, 'wipe'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(l10n.boltCardDelete),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'program':
        await _program(card);
      case 'verify':
        await _verify(card);
      case 'toggle':
        await _toggleEnabled(card);
      case 'edit':
        await _edit(card);
      case 'wipe':
        await _wipe(card);
      case 'delete':
        await _delete(card);
    }
  }
}

class _CardForm {
  final String name;
  final int txLimit;
  final int dailyLimit;
  const _CardForm({
    required this.name,
    required this.txLimit,
    required this.dailyLimit,
  });
}
