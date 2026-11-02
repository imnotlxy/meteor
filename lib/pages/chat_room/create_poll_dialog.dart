import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// A poll the user filled in and confirmed in [showCreatePollDialog].
typedef PollDraft = ({
  String question,
  List<String> answers,
  bool hideResultsUntilClosed,
});

/// Asks for a poll question and its answers. Returns null when cancelled.
Future<PollDraft?> showCreatePollDialog(BuildContext context) {
  return showDialog<PollDraft>(
    context: context,
    builder: (context) => const CreatePollDialog(),
  );
}

/// Owns its text controllers so they outlive the route's exit animation,
/// which still builds the text fields after the dialog's result is returned.
class CreatePollDialog extends StatefulWidget {
  const CreatePollDialog({super.key});

  @override
  State<CreatePollDialog> createState() => _CreatePollDialogState();
}

class _CreatePollDialogState extends State<CreatePollDialog> {
  static const _maxAnswers = 20;

  final _questionController = TextEditingController();
  final _answerControllers = [TextEditingController(), TextEditingController()];
  var _hideResultsUntilClosed = false;

  @override
  void dispose() {
    _questionController.dispose();
    for (final controller in _answerControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _addAnswer() {
    setState(() => _answerControllers.add(TextEditingController()));
  }

  void _removeAnswer(int index) {
    setState(() => _answerControllers.removeAt(index).dispose());
  }

  void _create() {
    final question = _questionController.text.trim();
    final answers = _answerControllers
        .map((controller) => controller.text.trim())
        .where((answer) => answer.isNotEmpty)
        .toList();
    if (question.isEmpty || answers.length < 2) {
      return;
    }
    Navigator.of(context).pop((
      question: question,
      answers: answers,
      hideResultsUntilClosed: _hideResultsUntilClosed,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.chatRoomCreatePollTitle),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _questionController,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: l10n.chatRoomPollQuestion,
                ),
              ),
              const SizedBox(height: 16),
              for (var index = 0; index < _answerControllers.length; index++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _answerControllers[index],
                          decoration: InputDecoration(
                            labelText: l10n.chatRoomPollOption(index + 1),
                          ),
                        ),
                      ),
                      if (_answerControllers.length > 2)
                        IconButton(
                          tooltip: l10n.chatRoomPollRemoveOption,
                          color: colorScheme.error,
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: () => _removeAnswer(index),
                        ),
                    ],
                  ),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _answerControllers.length >= _maxAnswers
                      ? null
                      : _addAnswer,
                  icon: const Icon(Icons.add),
                  label: Text(l10n.chatRoomPollAddOption),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.chatRoomPollHideResults),
                subtitle: Text(l10n.chatRoomPollHideResultsDescription),
                value: _hideResultsUntilClosed,
                onChanged: (value) {
                  setState(() => _hideResultsUntilClosed = value);
                },
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(onPressed: _create, child: Text(l10n.chatRoomPollCreate)),
      ],
    );
  }
}
