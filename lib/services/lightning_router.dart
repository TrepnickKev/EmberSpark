import 'package:material_ui/material_ui.dart';
import '../l10n/app_localizations.dart';
import '../screens/bolt12_action_screen.dart';
import '../screens/lnurl_action_screen.dart';
import '../screens/send_screen.dart';
import 'contact_service.dart' show Contact;
import 'lnurl.dart';
import 'wallet_account_service.dart';

/// Classifies a Lightning string (BOLT11 / LNURL / Lightning address) and
/// pushes the appropriate flow on [navigator]. Used by the in-app QR
/// scanner, Android deep-link intents, and the Send-to contact picker.
/// When [fromContact] is set, the destination screen renders the
/// sender → recipient avatar row at the top.
///
/// The destination is lowercased before being forwarded. Bech32 (BOLT11 /
/// BOLT12 / LNURL) must be single-case per spec, and Lightning addresses
/// are case-insensitive in practice, so this is a safe normalization that
/// makes contacts saved with mixed case route correctly.
Future<void> routeLightningCode(
  NavigatorState navigator,
  String code, {
  Contact? fromContact,
}) async {
  // Pull the Lightning payload out of a QR web-fallback URL
  // (https://host/?lightning=LNURL1...) before classifying it.
  code = lightningParamOrSelf(code);
  final clean = code.trim().replaceFirst(
    RegExp(r'^(lightning|lnurl):', caseSensitive: false),
    '',
  );
  final lower = clean.toLowerCase();

  // Captured before any await so the snackbars below never touch a possibly
  // stale BuildContext after an async gap.
  final messenger = ScaffoldMessenger.of(navigator.context);
  final readOnlyMsg =
      AppLocalizations.of(navigator.context)?.errorReadOnlyWallet ??
          'This is a read-only wallet. It can only receive, not send.';

  // LUD-17 scheme URLs (Bolt Cards emit lnurlw://). Keep original case: the
  // path/query may be case-sensitive. Checked before the bech32 lnurl branch,
  // since lnurlw:// also starts with "lnurl".
  if (RegExp(
    r'^(lnurlw|lnurlp|lnurlc|keyauth)://',
    caseSensitive: false,
  ).hasMatch(clean)) {
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => LnurlActionScreen(
          code: clean,
          fromContact: fromContact,
        ),
      ),
    );
    return;
  }

  // A plain http(s) URL — treat it as a candidate LNURL endpoint (some
  // providers, e.g. LNbits reusable withdraw QRs, encode the URL directly).
  // Keep original case: the path/query may be case-sensitive. LnurlActionScreen
  // fetches it and dispatches on the returned tag, or errors cleanly if it's
  // not an LNURL endpoint.
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => LnurlActionScreen(
          code: clean,
          fromContact: fromContact,
        ),
      ),
    );
    return;
  }

  // Read-only wallets (added with an invoice/read key) cannot send. Stop the
  // pay flows that route straight to a send screen — BOLT11 and BOLT12 — right
  // here, before showing a Send screen the user can't complete. LNURL forms go
  // through LnurlActionScreen, which blocks the pay case after it resolves the
  // tag (so an LNURL-withdraw / Bolt Card charge into the wallet still works).
  if (lower.startsWith('lnbc') ||
      lower.startsWith('lno1') ||
      lower.startsWith('lni1')) {
    if ((await getCurrentWallet())?.readOnly ?? false) {
      messenger.showSnackBar(SnackBar(content: Text(readOnlyMsg)));
      return;
    }
  }

  if (lower.startsWith('lnbc')) {
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => SendScreen(
          initialInvoice: lower,
          fromContact: fromContact,
        ),
      ),
    );
  } else if (lower.startsWith('lno1') || lower.startsWith('lni1')) {
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => Bolt12ActionScreen(
          code: lower,
          fromContact: fromContact,
        ),
      ),
    );
  } else if (lower.startsWith('lnurl') ||
      (lower.contains('@') && lower.contains('.'))) {
    await navigator.push(
      MaterialPageRoute(
        builder: (_) => LnurlActionScreen(
          code: lower,
          fromContact: fromContact,
        ),
      ),
    );
  } else {
    messenger.showSnackBar(
      const SnackBar(content: Text('Unrecognized Lightning code')),
    );
  }
}

/// True when [input] looks like one of the destination kinds the wallet
/// can pay (BOLT11 / BOLT12 / LNURL / Lightning address). Used by the
/// "new contact" form to reject obvious garbage at entry time. Liberal
/// by design — we don't decode TLVs here, just check prefixes and shape.
bool isLikelyLightningDestination(String input) {
  final clean = input
      .trim()
      .replaceFirst(RegExp(r'^(lightning|lnurl):', caseSensitive: false), '');
  if (clean.isEmpty) return false;
  final lower = clean.toLowerCase();

  // Bech32-encoded BOLT11 / BOLT12 / LNURL. Require enough characters to
  // rule out garbage like "lnbc" alone — real strings are far longer, but
  // 15 chars is a safe lower bound that won't trip on novelties.
  const minBech32Length = 15;
  if ((lower.startsWith('lnbc') ||
          lower.startsWith('lno1') ||
          lower.startsWith('lni1') ||
          lower.startsWith('lnurl')) &&
      clean.length >= minBech32Length) {
    return true;
  }

  // Lightning address: name@host.tld
  final at = clean.indexOf('@');
  if (at > 0 && at < clean.length - 1 && !clean.contains(' ')) {
    final host = clean.substring(at + 1);
    if (host.contains('.') && !host.startsWith('.') && !host.endsWith('.')) {
      return true;
    }
  }
  return false;
}

/// Whether the user has an active wallet to handle a deep link.
Future<bool> haveCredentials() async => (await getCurrentWallet()) != null;
