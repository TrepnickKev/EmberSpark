import 'package:animal_avatar/animal_avatar.dart';
import 'package:material_ui/material_ui.dart';
import 'package:random_avatar/random_avatar.dart';

import '../services/avatar_prefs.dart';

/// Renders a wallet/contact avatar from a deterministic [seed] string, using
/// the new `animal_avatar` illustrations by default and the legacy `random_avatar`
/// (multiavatar) style when [useLegacyAvatars] is on. Watching the notifier
/// here means every avatar in the app switches renderer live when the Settings
/// toggle flips. The new renderer self-clips to a circle; the legacy one keeps
/// its previous (caller-clipped) look.
class WalletAvatar extends StatelessWidget {
  const WalletAvatar(this.seed, {this.size = 88, super.key});

  final String seed;
  final double size;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: useLegacyAvatars,
      builder: (_, legacy, _) => legacy
          ? SizedBox(
              width: size,
              height: size,
              child: RandomAvatar(seed, height: size, width: size),
            )
          : AnimalAvatar(seed, size: size),
    );
  }
}
