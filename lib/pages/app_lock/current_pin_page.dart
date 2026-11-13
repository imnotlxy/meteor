import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

/// Asks for the PIN the lock has now, before the lock is turned off or the
/// PIN replaced, and pops with true once it was entered. Leaving the page
/// changes nothing.
///
/// Only the PIN does: a fingerprint or face does not stand in for it here,
/// as on Element X for iOS. Wrong PINs count as on the lock screen, and the
/// last one signs every account out.
class CurrentPinPage extends StatefulWidget {
  const CurrentPinPage({required this.title, super.key});

  final String title;

  @override
  State<CurrentPinPage> createState() => _CurrentPinPageState();
}

class _CurrentPinPageState extends State<CurrentPinPage> {
  PinUnlockResult? _last;

  Future<bool> _entered(String pin) async {
    final result = await AppLockScope.of(context).confirmPin(pin);
    if (!mounted) {
      return true;
    }
    switch (result) {
      case PinUnlockResult.unlocked:
        Navigator.of(context).pop(true);
      case PinUnlockResult.attemptsExhausted:
        Navigator.of(context).pop(false);
      case PinUnlockResult.wrong || PinUnlockResult.notCounted:
        setState(() => _last = result);
    }
    return result != PinUnlockResult.wrong;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final controller = AppLockScope.of(context);
    final notice = switch (_last) {
      PinUnlockResult.notCounted => l10n.appLockStorageNotWritable,
      PinUnlockResult.wrong => l10n.appLockWrongPin(
        controller.remainingAttempts,
      ),
      _ when controller.failedAttempts > 0 => l10n.appLockAttemptsLeft(
        controller.remainingAttempts,
      ),
      _ => null,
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
                    l10n.appLockEnterCurrentPin,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  PinNotice(notice),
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
