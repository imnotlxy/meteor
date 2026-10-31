import 'package:material_ui/material_ui.dart';

/// The body of a dialog that creates a recovery key: the explanation, the
/// progress, the new key to save, or why it failed.
class RecoveryKeyDialogContent extends StatelessWidget {
  final bool isLoading;
  final String? recoveryKey;
  final String? error;
  final String idleMessage;
  final String loadingMessage;
  final String successMessage;

  const RecoveryKeyDialogContent({
    super.key,
    required this.isLoading,
    required this.recoveryKey,
    required this.error,
    required this.idleMessage,
    required this.loadingMessage,
    required this.successMessage,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (isLoading) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Flexible(child: Text(loadingMessage)),
        ],
      );
    }

    if (recoveryKey != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(successMessage),
          const SizedBox(height: 12),
          SelectableText(
            recoveryKey!,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ],
      );
    }

    if (error != null) {
      return Text(error!, style: TextStyle(color: colorScheme.error));
    }

    return Text(idleMessage);
  }
}
