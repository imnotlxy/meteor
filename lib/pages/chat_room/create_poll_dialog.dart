import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';

/// A poll the user filled in and confirmed in [showCreatePollDialog] or
/// [showEditPollDialog].
typedef PollDraft = ({
  String question,
  List<String> answers,
  bool hideResultsUntilClosed,
  int maxSelections,
});

/// Asks for a poll question and its answers. [onSend] sends the poll; the
/// dialog stays open with what was filled in, saying why, when it threw a
/// [HubException]. Returns the sent draft, or null when cancelled.
Future<PollDraft?> showCreatePollDialog(
  BuildContext context, {
  required Future<void> Function(PollDraft draft) onSend,
}) {
  return showDialog<PollDraft>(
    context: context,
    builder: (context) => CreatePollDialog(
      onSave: (draft) async {
        await onSend(draft);
        return PollEditOutcome.sent;
      },
    ),
  );
}

/// Edits the user's own [poll], which [poll] follows while the dialog is
/// open. [onSave] sends the edit; the dialog stays open, saying why, when
/// the poll took a vote or ended meanwhile or [onSave] threw a
/// [HubException]. Returns the saved draft, or null when cancelled.
Future<PollDraft?> showEditPollDialog(
  BuildContext context, {
  required ValueListenable<ChatPoll?> poll,
  required Future<PollEditOutcome> Function(PollDraft draft) onSave,
}) {
  final initial = poll.value;
  if (initial == null) {
    return Future.value();
  }
  return showDialog<PollDraft>(
    context: context,
    builder: (context) =>
        CreatePollDialog(editing: initial, livePoll: poll, onSave: onSave),
  );
}

/// Owns its text controllers so they outlive the route's exit animation,
/// which still builds the text fields after the dialog's result is returned.
class CreatePollDialog extends StatefulWidget {
  /// The poll being edited; null when creating one.
  final ChatPoll? editing;
  final ValueListenable<ChatPoll?>? livePoll;
  final Future<PollEditOutcome> Function(PollDraft draft) onSave;

  const CreatePollDialog({
    required this.onSave,
    super.key,
    this.editing,
    this.livePoll,
  });

  @override
  State<CreatePollDialog> createState() => _CreatePollDialogState();
}

class _CreatePollDialogState extends State<CreatePollDialog> {
  static const _maxAnswers = 20;

  late final _questionController = TextEditingController(
    text: widget.editing?.question,
  );
  late final List<TextEditingController> _answerControllers = [
    if (widget.editing case final poll?)
      for (final answer in poll.answers)
        TextEditingController(text: answer.text)
    else ...[TextEditingController(), TextEditingController()],
  ];
  late var _hideResultsUntilClosed =
      widget.editing?.hideResultsUntilClosed ?? false;
  late var _maxSelections = widget.editing?.maxSelections ?? 1;

  /// Why the poll can no longer be edited, as last seen live or answered by
  /// the hub.
  PollEditOutcome? _blocked;
  String? _saveError;
  var _isSaving = false;

  @override
  void initState() {
    super.initState();
    widget.livePoll?.addListener(_onLivePollChanged);
    _blocked = _blockFor(widget.livePoll?.value);
  }

  @override
  void dispose() {
    widget.livePoll?.removeListener(_onLivePollChanged);
    _questionController.dispose();
    for (final controller in _answerControllers) {
      controller.dispose();
    }
    super.dispose();
  }

  static PollEditOutcome? _blockFor(ChatPoll? poll) => switch (poll) {
    ChatPoll(isClosed: true) => PollEditOutcome.ended,
    ChatPoll(hasVotes: true) => PollEditOutcome.hasVotes,
    _ => null,
  };

  void _onLivePollChanged() {
    final blocked = _blockFor(widget.livePoll?.value);
    if (blocked != null && blocked != _blocked) {
      setState(() => _blocked = blocked);
    }
  }

  void _addAnswer() {
    setState(() => _answerControllers.add(TextEditingController()));
  }

  void _removeAnswer(int index) {
    setState(() {
      _answerControllers.removeAt(index).dispose();
      _maxSelections = _maxSelections.clamp(1, _answerControllers.length);
    });
  }

  Future<void> _submit() async {
    if (_blocked != null || _isSaving) {
      return;
    }
    final question = _questionController.text.trim();
    final answers = _answerControllers
        .map((controller) => controller.text.trim())
        .where((answer) => answer.isNotEmpty)
        .toList();
    if (question.isEmpty || answers.length < 2) {
      return;
    }
    final PollDraft draft = (
      question: question,
      answers: answers,
      hideResultsUntilClosed: _hideResultsUntilClosed,
      maxSelections: _maxSelections.clamp(1, answers.length),
    );
    final l10n = context.l10n;
    setState(() {
      _isSaving = true;
      _saveError = null;
    });
    final PollEditOutcome outcome;
    try {
      outcome = await widget.onSave(draft);
    } on HubException catch (error) {
      if (mounted && !error.isSessionEnd) {
        setState(() {
          _isSaving = false;
          _saveError = hubErrorMessage(
            l10n,
            widget.editing == null
                ? l10n.chatRoomCreatePollFailed
                : l10n.chatRoomEditPollFailed,
            error,
          );
        });
      }
      return;
    }
    if (!mounted) {
      return;
    }
    switch (outcome) {
      case PollEditOutcome.sent:
        Navigator.of(context).pop(draft);
      case PollEditOutcome.hasVotes || PollEditOutcome.ended:
        setState(() {
          _isSaving = false;
          _blocked = outcome;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final isEditing = widget.editing != null;
    final blocked = _blocked;
    final saveError = _saveError;
    return AlertDialog(
      title: Text(
        isEditing ? l10n.chatRoomEditPollTitle : l10n.chatRoomCreatePollTitle,
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (blocked != null)
                _PollEditBlockedNotice(
                  message: blocked == PollEditOutcome.ended
                      ? l10n.chatRoomEditPollEnded
                      : l10n.chatRoomEditPollHasVotes,
                ),
              TextField(
                controller: _questionController,
                autofocus: !isEditing,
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
              _MaxSelectionsTile(
                value: _maxSelections,
                answerCount: _answerControllers.length,
                onChanged: (value) => setState(() => _maxSelections = value),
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
              MotionReveal(
                pace: RevealPace.strip,
                child: saveError == null
                    ? null
                    : Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Semantics(
                          liveRegion: true,
                          child: InlineError(saveError),
                        ),
                      ),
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
        FilledButton(
          onPressed: blocked != null || _isSaving ? null : _submit,
          child: Text(isEditing ? l10n.save : l10n.chatRoomPollCreate),
        ),
      ],
    );
  }
}

/// How many answers each voter may choose, from one up to every answer.
class _MaxSelectionsTile extends StatelessWidget {
  final int value;
  final int answerCount;
  final ValueChanged<int> onChanged;

  const _MaxSelectionsTile({
    required this.value,
    required this.answerCount,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(l10n.chatRoomPollMaxSelections),
      subtitle: Text(l10n.chatRoomPollMaxSelectionsDescription),
      trailing: DropdownButton<int>(
        value: value.clamp(1, answerCount),
        underline: const SizedBox.shrink(),
        onChanged: (value) {
          if (value != null) onChanged(value);
        },
        items: [
          for (var count = 1; count <= answerCount; count++)
            DropdownMenuItem(
              value: count,
              child: Semantics(
                label: l10n.chatRoomPollMaxSelectionsValue(count),
                excludeSemantics: true,
                child: Text('$count'),
              ),
            ),
        ],
      ),
    );
  }
}

/// Why an edit cannot be saved, read out as soon as it appears.
class _PollEditBlockedNotice extends StatelessWidget {
  final String message;

  const _PollEditBlockedNotice({required this.message});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Semantics(
        liveRegion: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10,
              children: [
                Icon(Icons.info_outline, color: colorScheme.onErrorContainer),
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(color: colorScheme.onErrorContainer),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
