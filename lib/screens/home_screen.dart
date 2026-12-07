import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import '../main.dart' show routeObserver;
import '../l10n/app_localizations.dart';
import '../services/flight_mode_service.dart';
import '../services/friendly_error.dart';
import '../services/http_client_factory.dart';
import '../services/lnbits_service.dart';
import '../services/lightning_router.dart';
import '../services/price_service.dart';
import '../services/avatar_prefs.dart';
import '../services/avatar_seed.dart';
import '../services/my_contact_service.dart';
import '../services/payment_feedback.dart';
import '../services/received_notify_service.dart';
import '../services/unseen_incoming_service.dart';
import '../services/wallet_account_service.dart';
import '../widgets/avatar_status_ring.dart';
import '../widgets/ember_sparks.dart';
import '../widgets/flipping_avatar.dart';
import '../widgets/read_only_badge.dart';
import '../widgets/stacked_action_button.dart' show bitcoinOrange;
import 'about_screen.dart';
import 'bolt_card_screen.dart';
import 'contacts_screen.dart';
import 'history_screen.dart';
import 'login_screen.dart';
import 'my_contact_screen.dart';
import 'qr_scan_screen.dart';
import 'receive_screen.dart';
import 'send_to_screen.dart';
import 'settings_screen.dart';
import 'wallets_screen.dart';

/// Home avatar diameter. The new Bitcoin avatars are shown 25% larger than the
/// legacy multiavatar size (88 -> 110).
const double kHomeAvatarSize = 110;
const double kLegacyHomeAvatarSize = 88;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver, RouteAware {
  int? balance;
  String? error;
  bool loading = false;
  // Server-connection health shown as the glowing ring around the avatar.
  // Green when the last probe reached the server, orange while a load/refresh
  // is in flight, red when it failed.
  ConnectionStatus _conn = ConnectionStatus.connecting;
  String fiatCurrency = 'USD';
  double? fiatRate;
  WalletAccount? currentWallet;
  String? avatarSeed;
  MyContactKind? _defaultContactKind;
  bool _hasUnseenIncoming = false;

  // Swipe-to-switch avatar carousel: all wallets, their avatar seeds, and the
  // active wallet's index. The controller is created lazily once the multi-
  // wallet view first shows, at the active index.
  List<WalletAccount> _wallets = const [];
  Map<String, String> _walletSeeds = const {};
  int _walletIndex = 0;
  // Signature (joined wallet ids) of the set the carousel controller was built
  // for; a change means recreate the controller + key so it re-lands correctly.
  String _walletSig = '';
  PageController? _avatarPage;
  // A never-firing flip trigger for the non-active carousel pages.
  final ValueNotifier<int> _noFlip = ValueNotifier<int>(0);
  // Drives the active avatar's coin-flip. Home bumps this itself once it is the
  // current route again (see didPopNext) rather than letting a pay/withdraw
  // screen fire the global trigger while home is covered (its ticker is muted)
  // and about to reload. _flipSeen tracks the last global success we've played.
  final ValueNotifier<int> _avatarFlip = ValueNotifier<int>(0);
  int _flipSeen = 0;
  // Bumped once per received payment to play the ember sparks behind Home.
  final ValueNotifier<int> _sparks = ValueNotifier<int>(0);
  // A payment success waiting to be shown. The flip is queued until Home is
  // actually visible (no route on top of it or still animating out) and any
  // avatar/carousel refresh has applied, so it never plays under the outgoing
  // page or on an avatar that is about to be replaced (e.g. a claim into
  // another wallet).
  bool _flipQueued = false;
  int _avatarRefreshes = 0;
  Animation<double>? _coverAnim;
  AnimationStatusListener? _coverListener;

  Timer? _pollTimer;
  bool _polling = false;
  static const _pollInterval = Duration(seconds: 5);
  // While flight mode is on the server is usually unreachable, so poll rarely
  // (saves battery) but keep trying in case in-flight Wi-Fi reaches it.
  static const _flightPollInterval = Duration(seconds: 30);

  // Guards against racing loads: a fast multi-wallet swipe fires _load() for
  // each page crossed. Only the newest load (highest seq) may apply its result,
  // so an intermediate wallet can't overwrite the one the user settled on.
  int _loadSeq = 0;
  // The wallet the currently displayed `balance` belongs to, so a wallet switch
  // isn't mistaken for a send/receive when comparing balances.
  String? _balanceWalletId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _flipSeen = paymentSuccessTrigger.value;
    flightMode.addListener(_onFlightModeChanged);
    _load();
    _startPolling();
  }

  /// Flight mode toggled. ON: a failed connection shows the calm flight-mode
  /// state and polling slows down. OFF: back to the normal rate and reload at
  /// once instead of waiting for the next poll.
  void _onFlightModeChanged() {
    if (!mounted) return;
    if (_pollTimer != null) _startPolling(); // keep the paused-in-background state
    if (flightMode.value) {
      if (_conn == ConnectionStatus.failed) {
        setState(() => _conn = ConnectionStatus.flightMode);
      }
    } else {
      _load();
    }
  }

  /// The ring state for a failed probe: flight mode explains it calmly,
  /// otherwise it is a real connection problem.
  ConnectionStatus get _failedStatus =>
      flightMode.value ? ConnectionStatus.flightMode : ConnectionStatus.failed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute) routeObserver.subscribe(this, route);
  }

  /// A screen above home was popped, so home is the current route again. If a
  /// payment succeeded while we were covered, play the coin-flip now (on the
  /// visible avatar) instead of having missed it under the muted ticker.
  @override
  void didPopNext() => _maybePlayFlip();

  /// Plays the payment coin-flip on the visible home avatar if a payment
  /// succeeded while home was covered. Idempotent per success (guarded by
  /// [_flipSeen]), so it is safe to call from both [didPopNext] and [_load]
  /// (some pay flows return via popUntil where didPopNext doesn't deliver).
  void _maybePlayFlip() {
    if (!mounted) return;
    if (paymentSuccessTrigger.value != _flipSeen) {
      _flipSeen = paymentSuccessTrigger.value;
      _flipQueued = true;
      _tryPlayQueuedFlip();
    }
  }

  /// Plays a queued coin-flip once it can actually be seen. didPopNext and the
  /// awaited push in [_load] fire at the START of the pop transition, so the
  /// flip used to run largely underneath the outgoing page. Wait until the
  /// covering route has fully left (Home's secondary animation dismissed) and
  /// no avatar refresh is pending, then flip on the next frame.
  void _tryPlayQueuedFlip() {
    if (!mounted || !_flipQueued || _avatarRefreshes > 0) return;
    final cover = ModalRoute.of(context)?.secondaryAnimation;
    if (cover != null && cover.status != AnimationStatus.dismissed) {
      if (_coverListener != null) return; // already waiting for it
      void onStatus(AnimationStatus status) {
        if (status != AnimationStatus.dismissed) return;
        cover.removeStatusListener(onStatus);
        _coverAnim = null;
        _coverListener = null;
        _tryPlayQueuedFlip();
      }

      _coverAnim = cover;
      _coverListener = onStatus;
      cover.addStatusListener(onStatus);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_flipQueued || _avatarRefreshes > 0) return;
      _flipQueued = false;
      _avatarFlip.value++;
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    final coverListener = _coverListener;
    if (coverListener != null) _coverAnim?.removeStatusListener(coverListener);
    flightMode.removeListener(_onFlightModeChanged);
    WidgetsBinding.instance.removeObserver(this);
    routeObserver.unsubscribe(this);
    _stopPolling();
    _avatarPage?.dispose();
    _noFlip.dispose();
    _avatarFlip.dispose();
    _sparks.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
      _pollOnce();
    } else {
      _stopPolling();
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
      flightMode.value ? _flightPollInterval : _pollInterval,
      (_) => _pollOnce(),
    );
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _pollOnce() async {
    if (loading || _polling || !mounted) return;
    _polling = true;
    try {
      // Fetch for the wallet Home is showing, never whatever is active in
      // storage: adding or switching a wallet changes storage before _load
      // catches up, and the new wallet's balance would then be saved as the
      // old wallet's baselines (a phantom "received" notification later).
      final walletId = currentWallet?.id;
      final w = await getCurrentWallet();
      if (w == null || w.id != walletId) return;
      final svc = LNbitsService(
        baseUrl: w.url,
        adminKey: w.adminKey,
        readOnly: w.readOnly,
        client: await getHttpClient(),
      );
      final b = await svc.getBalanceSats();
      if (!mounted || currentWallet?.id != walletId) return;
      final prev = balance;
      // Only treat a change as a payment when the previous balance belongs to
      // the same wallet; otherwise a wallet switch looks like a send/receive.
      if (prev != null &&
          b != prev &&
          walletId != null &&
          walletId == _balanceWalletId) {
        _showPaymentNotification(b - prev);
      }
      setState(() {
        balance = b;
        _balanceWalletId = walletId;
        if (error != null) error = null;
        _conn = ConnectionStatus.ok;
      });
      await _reconcileUnseen(b, walletId);
      await _maybeSparkle(walletId, b);
      // Keep the background poll's baseline current for the active wallet so it
      // doesn't re-notify (up to 15 min later) for a receive already shown here.
      if (walletId != null) await setLastNotifiedBalanceFor(walletId, b);
    } catch (_) {
      // Stay quiet on poll errors (no snackbar / no error text) so transient
      // network blips don't spam - but reflect the failure in the status ring.
      if (mounted) setState(() => _conn = _failedStatus);
    } finally {
      _polling = false;
    }
  }

  /// Updates the "payment received while away" badge from a freshly fetched
  /// [balance]. Compares against the wallet's persisted acknowledged-balance
  /// baseline (see unseen_incoming_service): shows the badge when the balance
  /// is above it, and lowers the baseline on spends so a send can't mask a
  /// later receive. Persists the baseline only when it changes.
  Future<void> _reconcileUnseen(int balance, String? walletId) async {
    if (walletId == null) return;
    final baseline = await getLastSeenBalanceFor(walletId);
    final r = evaluateUnseen(balance, baseline);
    if (r.baseline != baseline) {
      await setLastSeenBalanceFor(walletId, r.baseline);
    }
    if (mounted) setState(() => _hasUnseenIncoming = r.unseen);
  }

  /// Plays the ember sparks once per received payment, whether it arrived
  /// while Home is open or while the app was closed. Only evaluated while Home
  /// is visible, so a receive behind another screen sparks on the way back.
  Future<void> _maybeSparkle(String? walletId, int balance) async {
    if (walletId == null || !mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final baseline = await getLastSparkBalanceFor(walletId);
    final d = evaluateNotify(balance, baseline);
    if (d.baseline != baseline) await setLastSparkBalanceFor(walletId, d.baseline);
    if (d.notify && mounted) _sparks.value++;
  }

  void _showPaymentNotification(int delta) {
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    final l10n = AppLocalizations.of(context)!;
    final received = delta > 0;
    final amount = formatThousands(delta.abs());
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
        content: Row(
          children: [
            Icon(
              received ? Icons.arrow_downward : Icons.arrow_upward,
              color: received ? Colors.greenAccent : Colors.redAccent,
            ),
            const SizedBox(width: 8),
            Text(
              received
                  ? l10n.homeSatsReceived(amount)
                  : l10n.homeSatsSent(amount),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _load() async {
    // Returning to home after a pay flow (send-to-contact, scan-to-pay) runs
    // _load(); play any pending coin-flip here too, since didPopNext doesn't
    // reliably deliver it across the multi-route popUntil back to home.
    _maybePlayFlip();
    final seq = ++_loadSeq;
    setState(() {
      loading = true;
      error = null;
      _conn = ConnectionStatus.connecting;
    });
    // The avatar, name and swipe carousel come purely from local storage, so
    // load them first and independently of the server: an unreachable endpoint
    // must not blank the avatar (the seed/identity are the offline cache).
    WalletAccount? w;
    try {
      w = await _loadAvatarAndWallets(seq);
    } catch (_) {
      // Local read failed for some reason: keep whatever avatar is already up.
      w = currentWallet;
    }
    if (!mounted || seq != _loadSeq) return;
    // Network: balance + fiat only. A failure shows the error + red ring but
    // leaves the avatar/carousel (set above) intact.
    try {
      // Same wallet as the avatar above, so the balance and its baselines
      // can't come from different wallets.
      final svc = w == null
          ? await LNbitsService.fromStorage()
          : LNbitsService(
              baseUrl: w.url,
              adminKey: w.adminKey,
              readOnly: w.readOnly,
              client: await getHttpClient(),
            );
      final results = await Future.wait([
        svc.getBalanceSats(),
        getSelectedCurrency(),
        getBtcRates(),
      ]);
      if (!mounted || seq != _loadSeq) return;
      final b = results[0] as int;
      final cur = results[1] as String;
      final rates = results[2] as Map<String, double>?;
      setState(() {
        balance = b;
        _balanceWalletId = w?.id;
        fiatCurrency = cur;
        fiatRate = rates?[cur];
        error = null;
        _conn = ConnectionStatus.ok;
      });
      await _reconcileUnseen(b, w?.id);
      await _maybeSparkle(w?.id, b);
      // See _pollOnce: keep the background poll's baseline current for the
      // active wallet so it doesn't duplicate a receive already shown here.
      if (w != null) await setLastNotifiedBalanceFor(w.id, b);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        error = friendlyError(AppLocalizations.of(context)!, e);
        _conn = _failedStatus;
      });
    } finally {
      // Only the latest load owns the loading flag, so a discarded stale load
      // can't clear it while the newest one is still fetching.
      if (mounted && seq == _loadSeq) setState(() => loading = false);
    }
  }

  /// Loads the current wallet, its avatar seed, and the swipe-carousel wallet
  /// list + seeds - all from local storage, no server call - so they render
  /// even when the endpoint is unreachable. Applies its state under the [seq]
  /// guard and returns the current wallet. While it runs, a queued coin-flip
  /// waits; it is retried after the frame that applies the refresh (and after
  /// the carousel jump scheduled inside), so it lands on the avatar shown.
  Future<WalletAccount?> _loadAvatarAndWallets(int seq) async {
    _avatarRefreshes++;
    try {
      return await _applyAvatarAndWallets(seq);
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _avatarRefreshes--;
        _tryPlayQueuedFlip();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  Future<WalletAccount?> _applyAvatarAndWallets(int seq) async {
    final results = await Future.wait([
      getCurrentWallet(),
      getMyLightningAddress(),
      getMyBolt12Offer(),
      getMyLnurlpLink(),
      getMyDefaultContactKind(),
    ]);
    final w = results[0] as WalletAccount?;
    final myLnAddress = results[1] as String?;
    final myBolt12 = results[2] as String?;
    final myLnurlp = results[3] as String?;
    final defaultKind = results[4] as MyContactKind?;

    final seed = avatarSeedForWallet(
      lnAddress: myLnAddress,
      bolt12: myBolt12,
      lnurlp: myLnurlp,
      fallbackSeed: fallbackAvatarSeedFor(w),
      defaultKind: defaultKind,
    );

    // All wallets + their avatar seeds for the swipe-to-switch carousel.
    final wallets = await listWallets();
    final computedSeeds = await Future.wait(wallets.map(avatarSeedForAccount));
    final seeds = <String, String>{
      for (var i = 0; i < wallets.length; i++) wallets[i].id: computedSeeds[i],
    };
    final idx = wallets.indexWhere((x) => x.id == w?.id);
    final walletIndex = idx < 0 ? 0 : idx;

    // Discard a superseded load (a newer wallet switch started meanwhile) so it
    // can't overwrite the active wallet's carousel/name.
    if (!mounted || seq != _loadSeq) return w;
    // Rebuild the carousel controller (at the active index) whenever the wallet
    // SET changes - add/remove/reorder - so it always lands on the active
    // wallet's avatar. The PageView is keyed by this signature so a fresh
    // element honours the new controller's initialPage; the old controller is
    // disposed after the frame (once its old PageView is gone) to avoid an
    // attach conflict.
    final walletSig = wallets.map((x) => x.id).join(',');
    final sigChanged = walletSig != _walletSig;
    if (wallets.length > 1 && (_avatarPage == null || sigChanged)) {
      final old = _avatarPage;
      _avatarPage = PageController(initialPage: walletIndex);
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    }
    setState(() {
      currentWallet = w;
      avatarSeed = seed.isEmpty ? null : seed;
      _defaultContactKind = defaultKind;
      _wallets = wallets;
      _walletSeeds = seeds;
      _walletIndex = walletIndex;
      _walletSig = walletSig;
    });
    // Same wallet set but the active wallet changed elsewhere (e.g. picked on
    // the Wallets screen): the keyed PageView is reused and keeps its old page,
    // so nudge the existing controller onto the active wallet's avatar.
    if (!sigChanged && wallets.length > 1) {
      final controller = _avatarPage;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || controller == null || !controller.hasClients) return;
        if (controller.page?.round() != walletIndex) {
          controller.jumpToPage(walletIndex);
        }
      });
    }
    return w;
  }

  Future<void> _onWalletPageChanged(int i) async {
    if (i < 0 || i >= _wallets.length) return;
    final target = _wallets[i];
    if (target.id == currentWallet?.id) return;
    await setCurrentWalletId(target.id);
    if (mounted) await _load();
  }

  void _openMyContact() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MyContactScreen(initialKind: _defaultContactKind),
      ),
    ).then((_) {
      if (mounted) _load();
    });
  }

  /// The 88x88 avatar: a vertical wallet carousel when there's more than one
  /// wallet (swipe up/down to switch), otherwise the single avatar.
  String _connTooltip(AppLocalizations l10n) => switch (_conn) {
    ConnectionStatus.ok => l10n.connectionStatusOk,
    ConnectionStatus.connecting => l10n.connectionStatusConnecting,
    ConnectionStatus.failed => l10n.connectionStatusFailed,
    ConnectionStatus.flightMode => l10n.connectionStatusFlightMode,
  };

  Widget _buildAvatarSwitcher(double size) {
    if (_wallets.length <= 1 || _avatarPage == null) {
      return _avatarBubble(
        avatarSeed,
        _avatarFlip,
        size: size,
        avatarKey: ValueKey('avatar-${currentWallet?.id}'),
      );
    }
    // Swallow the carousel's scroll notifications so they never reach the
    // Scaffold's ScrollNotificationObserver — otherwise the AppBar treats a
    // non-zero page offset as "content scrolled under" and tints itself,
    // making the top bar's colour depend on the selected wallet's page index.
    return NotificationListener<ScrollNotification>(
      onNotification: (_) => true,
      // Clip the carousel window itself to a fixed circle: mid-swipe the pages
      // slide behind this round window instead of showing in the square box's
      // corners outside the connection ring.
      child: ClipOval(
        child: SizedBox(
          width: size,
          height: size,
          child: PageView.builder(
            key: ValueKey(_walletSig),
            scrollDirection: Axis.vertical,
            controller: _avatarPage,
            onPageChanged: _onWalletPageChanged,
            itemCount: _wallets.length,
            itemBuilder: (_, i) {
              final w = _wallets[i];
              final seed = _walletSeeds[w.id];
              return _avatarBubble(
                (seed == null || seed.isEmpty) ? null : seed,
                i == _walletIndex ? _avatarFlip : _noFlip,
                size: size,
                avatarKey: ValueKey('avatar-${w.id}'),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _avatarBubble(
    String? seed,
    ValueListenable<int> trigger, {
    required double size,
    Key? avatarKey,
  }) {
    return Material(
      color: seed == null ? bitcoinOrange : Colors.transparent,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _openMyContact,
        child: SizedBox(
          width: size,
          height: size,
          child: seed == null
              ? Icon(Icons.person, size: size * 0.55, color: Colors.white)
              : FlippingAvatar(
                  key: avatarKey,
                  seed: seed,
                  trigger: trigger,
                  size: size,
                ),
        ),
      ),
    );
  }

  Future<void> _refreshFiat() async {
    final cur = await getSelectedCurrency();
    final rates = await getBtcRates();
    if (!mounted) return;
    setState(() {
      fiatCurrency = cur;
      fiatRate = rates?[cur];
    });
  }

  Future<void> _logout() async {
    // Clear the active-wallet pointer only; saved wallets stay in the
    // list. Route to Wallets if any remain, otherwise Login.
    await setCurrentWalletId(null);
    if (!mounted) return;
    final wallets = await listWallets();
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) =>
            wallets.isEmpty ? const LoginScreen() : const WalletsScreen(),
      ),
    );
  }

  Future<void> _openWallets() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const WalletsScreen()),
    );
    if (mounted) _load();
  }

  Future<void> _scanAndRoute() async {
    final code = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const QrScanScreen()),
    );
    if (code == null || !mounted) return;
    await routeLightningCode(Navigator.of(context), code);
    if (mounted) _load();
  }

  PopupMenuItem<String> _menuItem(String value, IconData icon, String label) {
    return PopupMenuItem<String>(
      value: value,
      height: 52,
      child: Row(
        children: [
          Icon(icon, size: 22),
          const SizedBox(width: 16),
          Text(label, style: const TextStyle(fontSize: 15)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final readOnly = currentWallet?.readOnly ?? false;
    return Scaffold(
      appBar: AppBar(
        // Pin the bar colour hard so it can't drift between wallets: fixed
        // background, no surface tint, and no elevation change when the avatar
        // carousel (a PageView) reports a non-zero scroll offset.
        backgroundColor: Theme.of(context).colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const AboutScreen()),
          ),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Image.asset('images/Logo_icon.png'),
          ),
        ),
        title: Text(l10n.appTitle),
        actions: [
          IconButton(
            icon: _hasUnseenIncoming
                ? const Badge(
                    backgroundColor: Colors.greenAccent,
                    child: Icon(Icons.history),
                  )
                : const Icon(Icons.history),
            onPressed: () async {
              final navigator = Navigator.of(context);
              final id = currentWallet?.id;
              final b = balance;
              if (id != null && b != null) {
                await setLastSeenBalanceFor(id, b);
              }
              if (mounted) setState(() => _hasUnseenIncoming = false);
              navigator.push(
                MaterialPageRoute(builder: (_) => const HistoryScreen()),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: loading ? null : _load,
          ),
          PopupMenuButton<String>(
            icon: Container(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.secondaryContainer,
                shape: BoxShape.circle,
              ),
              padding: const EdgeInsets.all(8),
              child: Icon(
                Icons.menu,
                size: 22,
                color: Theme.of(context).colorScheme.onSecondaryContainer,
              ),
            ),
            onSelected: (v) async {
              if (v == 'contacts') {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const ContactsScreen()),
                );
              } else if (v == 'settings') {
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const SettingsScreen()),
                );
                if (mounted) _refreshFiat();
              } else if (v == 'mycontact') {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const MyContactScreen()),
                );
              } else if (v == 'boltcard') {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const BoltCardScreen()),
                );
              } else if (v == 'wallets') {
                _openWallets();
              } else if (v == 'logout') {
                _logout();
              }
            },
            itemBuilder: (_) => [
              _menuItem('mycontact', Icons.badge_outlined, l10n.homeMyContact),
              _menuItem('contacts', Icons.person_outline, l10n.homeContacts),
              _menuItem(
                'wallets',
                Icons.account_balance_wallet_outlined,
                l10n.walletsMenu,
              ),
              _menuItem(
                'boltcard',
                Icons.credit_card_outlined,
                l10n.homeBoltCard,
              ),
              _menuItem('settings', Icons.settings_outlined, l10n.homeSettings),
              _menuItem('logout', Icons.logout, l10n.homeLogout),
            ],
          ),
        ],
      ),
      body: _withSparks(Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AvatarStatusRing(
              status: _conn,
              tooltip: _connTooltip(l10n),
              // New avatars are 25% larger on Home; legacy keeps the old size.
              child: ValueListenableBuilder<bool>(
                valueListenable: useLegacyAvatars,
                builder: (_, legacy, _) => _buildAvatarSwitcher(
                  legacy ? kLegacyHomeAvatarSize : kHomeAvatarSize,
                ),
              ),
            ),
            if (currentWallet != null) ...[
              const SizedBox(height: 8),
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _openWallets,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.account_balance_wallet_outlined,
                        size: 14,
                        color: Colors.grey,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        currentWallet!.label,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Colors.grey,
                        ),
                      ),
                      if (readOnly) readOnlyBadge(l10n),
                      const SizedBox(width: 4),
                      const Icon(
                        Icons.unfold_more,
                        size: 14,
                        color: Colors.grey,
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            // Fixed height so the amount area doesn't reflow (which would
            // shove the buttons around in this centered Column) when it swaps
            // between the loading spinner, an error, or the balance — e.g. the
            // brief `loading` state while swiping to switch wallets. Sized to
            // fit the tallest state (the two-line sats + fiat amount).
            SizedBox(
              height: 100,
              child: Center(
                child: loading
                    ? const CircularProgressIndicator()
                    : _conn == ConnectionStatus.flightMode
                        // Offline on purpose: a calm hint, not a red error.
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.airplanemode_active,
                                size: 18,
                                color: Colors.blueGrey.shade300,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                l10n.connectionStatusFlightMode,
                                style: TextStyle(color: Colors.blueGrey.shade300),
                              ),
                            ],
                          )
                    : error != null
                        ? Text(
                            error!,
                            style: const TextStyle(color: Colors.redAccent),
                            textAlign: TextAlign.center,
                          )
                        : ValueListenableBuilder<AmountDisplayMode>(
                            valueListenable: amountDisplayMode,
                            builder: (context, mode, _) {
                              final fiatAvailable =
                                  balance != null && fiatRate != null;
                              final showFiat = mode == AmountDisplayMode.fiat &&
                                  fiatAvailable;
                              final satsText =
                                  '${formatThousands(balance ?? 0)} ${l10n.homeSatsUnit}';
                              final fiatText = fiatAvailable
                                  ? formatFiat(
                                      (balance! / 100000000) * fiatRate!,
                                      fiatCurrency,
                                    )
                                  : null;
                              return InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: fiatAvailable
                                    ? () => toggleAmountDisplayMode()
                                    : null,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        showFiat ? fiatText! : satsText,
                                        style: const TextStyle(
                                          fontSize: 36,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      if (fiatAvailable) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          showFiat ? satsText : fiatText!,
                                          style: const TextStyle(
                                            fontSize: 16,
                                            color: Colors.grey,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
              ),
            ),
            const SizedBox(height: 40),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.qr_code_scanner),
                label: Text(l10n.homeScan),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: _scanAndRoute,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.upload),
                    label: Text(l10n.homeSend),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    // Read-only wallets (invoice/read key) can't send.
                    onPressed: readOnly
                        ? null
                        : () async {
                            await Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => const SendToScreen(),
                              ),
                            );
                            if (mounted) _load();
                          },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.download),
                    label: Text(l10n.homeReceive),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const ReceiveScreen()),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      )),
    );
  }

  /// Puts the ember sparks behind [content], filling the whole body.
  Widget _withSparks(Widget content) => Stack(
        children: [
          Positioned.fill(child: EmberSparks(trigger: _sparks)),
          content,
        ],
      );
}
