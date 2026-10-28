import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/verification.dart';

/// Closes the dialog route that hosts [context], even when another dialog was
/// pushed on top of it in the meantime (a plain `pop` would close that one).
void closeDialogRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  final navigator = Navigator.of(context);
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

/// Displays the emoji SAS state used by Matrix device verification dialogs.
class SasVerificationDialogContent extends StatelessWidget {
  final SasVerification? sas;
  final String? error;
  final bool isStarting;
  final bool isWaitingForOtherDevice;

  const SasVerificationDialogContent({
    required this.sas,
    required this.error,
    required this.isStarting,
    required this.isWaitingForOtherDevice,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final currentSas = sas;
    final colorScheme = Theme.of(context).colorScheme;

    if (currentSas == null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isStarting) ...[
            const SizedBox(
              height: 20,
              width: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
          ],
          const Flexible(
            child: Text(
              'Accept the verification request on your other device.',
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (currentSas.userId == currentSas.deviceId)
          Text('Device: ${currentSas.deviceId}')
        else
          Text('User: ${currentSas.userId}\nDevice: ${currentSas.deviceId}'),
        if (isWaitingForOtherDevice) ...[
          const SizedBox(height: 12),
          const Text('Waiting for the other device to confirm.'),
        ],
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(error!, style: TextStyle(color: colorScheme.error)),
        ],
        const SizedBox(height: 12),
        if (currentSas.emojis.isEmpty)
          Text(
            currentSas.weStarted
                ? 'Accept the verification request on your other device.'
                : 'Waiting for emoji comparison to be ready.',
          )
        else
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final emoji in currentSas.emojis)
                _EmojiChip(
                  symbol: emoji.symbol,
                  description: emoji.description,
                ),
            ],
          ),
      ],
    );
  }
}

class _EmojiChip extends StatelessWidget {
  final String symbol;
  final String description;

  const _EmojiChip({required this.symbol, required this.description});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 76,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(symbol, style: Theme.of(context).textTheme.headlineMedium),
          const SizedBox(height: 4),
          Text(
            description,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
