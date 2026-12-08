import 'package:material_ui/material_ui.dart';
import '../l10n/app_localizations.dart';
import '../screens/bolt12_action_screen.dart';
import '../screens/lnurl_action_screen.dart';
import '../screens/send_screen.dart';
import 'contact_service.dart' show Contact;
import 'lnurl.dart';
import 'wallet_account_service.dart';

/// What a scanned, pasted, tapped or deep-linked string turned out to be.
enum LightningCodeKind {
  /// LUD-17 scheme URL (`lnurlw://`, `lnurlp://`, `lnurlc://`, `keyauth://`).
  lud17,

  /// Plain http(s) URL, a candidate LNURL endpoint.
  webUrl,

  /// BOLT11 invoice.
  bolt11,

  /// BOLT12 offer (`lno1`) or invoice (`lni1`).
  bolt12,

  /// Bech32 LNURL or Lightning address.
  lnurl,

  /// BIP21 `bitcoin:` URI without a Lightning payload.
  onchain,

  unknown,
}

/// Classifies [raw] and returns the payload to hand to the matching screen.
/// Pure, so it is unit-testable.
///
/// The Lightning payload is first pulled out of a QR web-fallback URL
/// (`https://host/?lightning=LNURL1...`) or a BIP21 URI
/// (`bitcoin:addr?lightning=lnbc...`).
///
/// Bech32 payloads and Lightning addresses are lowercased. Bech32 (BOLT11 /
/// BOLT12 / LNURL) must be single-case per spec, and Lightning addresses
/// are case-insensitive in practice, so this is a safe normalization that
/// makes contacts saved with mixed case route correctly. URLs keep their
/// case: the path/query may be case-sensitive.
({LightningCodeKind kind, String code}) classifyLightningCode(String raw) {
  if (isOnchainOnlyUri(raw)) {
    return (kind: LightningCodeKind.onchain, code: raw.trim());
  }
  final clean = lightningParamOrSelf(raw).trim().replaceFirst(
        RegExp(r'^(lightning|lnurl):', caseSensitive: false),
        '',
      );
  final lower = clean.toLowerCase();

  // Checked before the bech32 lnurl branch, since lnurlw:// also starts with
  // "lnurl" (Bolt Cards emit lnurlw://).
  if (RegExp(r'^(lnurlw|lnurlp|lnurlc|keyauth)://').hasMatch(lower)) {
    return (kind: LightningCodeKind.lud17, code: clean);
  }
  // Some providers, e.g. LNbits reusable withdraw QRs, encode the URL
  // directly. LnurlActionScreen fetches it and dispatches on the returned
  // tag, or errors cleanly if it's not an LNURL endpoint.
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return (kind: LightningCodeKind.webUrl, code: clean);
  }
  if (lower.startsWith('lnbc')) {
    return (kind: LightningCodeKind.bolt11, code: lower);
  }
  if (lower.startsWith('lno1') || lower.startsWith('lni1')) {
    return (kind: LightningCodeKind.bolt12, code: lower);
  }
  if (lower.startsWith('lnurl') ||
      (lower.contains('@') && lower.contains('.'))) {
    return (kind: LightningCodeKind.lnurl, code: lower);
  }
  return (kind: LightningCodeKind.unknown, code: clean);
}

/// Classifies a Lightning string (see [classifyLightningCode]) and pushes the
/// appropriate flow on [navigator]. Used by the in-app QR scanner, Android
/// deep-link intents, and the Send-to contact picker.
/// When [fromContact] is set, the destination screen renders the
/// sender → recipient avatar row at the top.
Future<void> routeLightningCode(
  NavigatorState navigator,
  String code, {
  Contact? fromContact,
}) async {
  final (:kind, code: payload) = classifyLightningCode(code);

  // Captured before any await so the snackbars below never touch a possibly
  // stale BuildContext after an async gap.
  final messenger = ScaffoldMessenger.of(navigator.context);
  final l10n = AppLocalizations.of(navigator.context);
  final readOnlyMsg = l10n?.errorReadOnlyWallet ??
      'This is a read-only wallet. It can only receive, not send.';

  // Read-only wallets (added with an invoice/read key) cannot send. Stop the
  // pay flows that route straight to a send screen — BOLT11 and BOLT12 — right
  // here, before showing a Send screen the user can't complete. LNURL forms go
  // through LnurlActionScreen, which blocks the pay case after it resolves the
  // tag (so an LNURL-withdraw / Bolt Card charge into the wallet still works).
  if (kind == LightningCodeKind.bolt11 || kind == LightningCodeKind.bolt12) {
    if ((await getCurrentWallet())?.readOnly ?? false) {
      messenger.showSnackBar(SnackBar(content: Text(readOnlyMsg)));
      return;
    }
  }

  switch (kind) {
    case LightningCodeKind.lud17:
    case LightningCodeKind.webUrl:
    case LightningCodeKind.lnurl:
      await navigator.push(
        MaterialPageRoute(
          builder: (_) => LnurlActionScreen(
            code: payload,
            fromContact: fromContact,
          ),
        ),
      );
    case LightningCodeKind.bolt11:
      await navigator.push(
        MaterialPageRoute(
          builder: (_) => SendScreen(
            initialInvoice: payload,
            fromContact: fromContact,
          ),
        ),
      );
    case LightningCodeKind.bolt12:
      await navigator.push(
        MaterialPageRoute(
          builder: (_) => Bolt12ActionScreen(
            code: payload,
            fromContact: fromContact,
          ),
        ),
      );
    case LightningCodeKind.onchain:
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            l10n?.errorOnchainNotSupported ??
                'This is an on-chain Bitcoin address. '
                    'EmberSpark can only pay over Lightning.',
          ),
        ),
      );
    case LightningCodeKind.unknown:
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            l10n?.errorUnrecognizedCode ?? 'Unrecognized Lightning code',
          ),
        ),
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
