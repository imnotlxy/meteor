import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

/// Asks for a new PIN twice and pops with it once both entries agree.
class PinSetupPage extends StatefulWidget {
  const PinSetupPage({required this.title, super.key});

  final String title;

  @override
  State<PinSetupPage> createState() => _PinSetupPageState();
}

enum _PinProblem { tooEasy, mismatch }

class _PinSetupPageState extends State<PinSetupPage> {
  String? _chosen;
  _PinProblem? _problem;

  Future<bool> _entered(String pin) async {
    final chosen = _chosen;
    if (chosen == null) {
      final allowed = AppLockController.isPinAllowed(pin);
      setState(() {
        _chosen = allowed ? pin : null;
        _problem = allowed ? null : _PinProblem.tooEasy;
      });
      return allowed;
    }
    if (pin == chosen) {
      Navigator.of(context).pop(pin);
      return true;
    }
    setState(() {
      _chosen = null;
      _problem = _PinProblem.mismatch;
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final problem = switch (_problem) {
      null => null,
      _PinProblem.tooEasy => l10n.appLockPinTooEasy,
      _PinProblem.mismatch => l10n.appLockPinMismatch,
    };

    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _chosen == null
                        ? l10n.appLockChoosePin(AppLockController.pinLength)
                        : l10n.appLockConfirmPin,
                    style: theme.textTheme.titleLarge,
                  ),
                  SizedBox(
                    height: 56,
                    child: Center(
                      child: problem == null
                          ? null
                          : Semantics(
                              liveRegion: true,
                              child: Text(
                                problem,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: theme.colorScheme.error,
                                ),
                              ),
                            ),
                    ),
                  ),
                  PinPad(
                    length: AppLockController.pinLength,
                    onCompleted: _entered,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
