import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// Asks whether to report a message and why. Returns the trimmed reason,
/// empty when none was given, or null when the user cancels.
Future<String?> showReportMessageDialog(BuildContext context) {
  return showDialog<String>(
    context: context,
    builder: (context) => const ReportMessageDialog(),
  );
}

/// Owns its reason controller so it outlives the route's exit animation,
/// which still builds the text field after the dialog's result is returned.
class ReportMessageDialog extends StatefulWidget {
  const ReportMessageDialog({super.key});

  @override
  State<ReportMessageDialog> createState() => _ReportMessageDialogState();
}

class _ReportMessageDialogState extends State<ReportMessageDialog> {
  final _reasonController = TextEditingController();

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.messageReportTitle),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.messageReportExplanation),
            const SizedBox(height: 16),
            TextField(
              controller: _reasonController,
              autofocus: true,
              maxLength: 500,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l10n.messageReportReasonLabel,
                hintText: l10n.messageReportReasonHint,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context).pop(_reasonController.text.trim()),
          child: Text(l10n.messageReportConfirm),
        ),
      ],
    );
  }
}
