import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/identity_warning.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/services/account_scope.dart';

/// Warns above the composer that room members' encryption identities changed
/// since the user last trusted them, and stays until each change is accepted
/// or the member is verified again.
///
/// A verified member whose identity changed is a serious warning on
/// `errorContainer`, offering to verify again; an unverified member's change
/// only needs acknowledging and uses the calmer `tertiaryContainer`. Several
/// members collapse into one summary whose members are handled one by one in
/// a bottom sheet, so however many there are the banner keeps its height and
/// the composer stays in reach.
class IdentityWarningBanner extends StatefulWidget {
  final String roomId;

  /// Set while something else takes the banner's place, which keeps
  /// following the warnings meanwhile.
  final bool isHidden;

  const IdentityWarningBanner({
    super.key,
    required this.roomId,
    this.isHidden = false,
  });

  @override
  State<IdentityWarningBanner> createState() => _IdentityWarningBannerState();
}

class _IdentityWarningBannerState extends State<IdentityWarningBanner>
    with AccountScoped {
  late final StreamSubscription<RoomIdentityWarnings> _subscription;
  late final _IdentityWarnings _identityWarnings = _IdentityWarnings(hub);
  bool _hasUpdate = false;

  @override
  void initState() {
    super.initState();
    _subscription = hubEvents.roomIdentityWarnings
        .where((update) => update.roomId == widget.roomId)
        .listen((update) {
          _hasUpdate = true;
          _identityWarnings.apply(update.warnings);
        });
    unawaited(_loadWarnings());
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    _identityWarnings.dispose();
    super.dispose();
  }

  Future<void> _loadWarnings() async {
    try {
      final current = await hub.roomIdentityWarnings(widget.roomId);
      if (mounted && !_hasUpdate) {
        _identityWarnings.apply(current.warnings);
      }
    } on HubException {
      // The banner appears with the next `room_identity_warnings` event.
    }
  }

  void _review() {
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (context) =>
            _IdentityWarningsSheet(identityWarnings: _identityWarnings),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _identityWarnings,
      builder: (context, _) {
        final isShown =
            !widget.isHidden && _identityWarnings.warnings.isNotEmpty;
        return MotionReveal(
          alignment: Alignment.bottomCenter,
          child: isShown
              ? _Banner(identityWarnings: _identityWarnings, onReview: _review)
              : null,
        );
      },
    );
  }
}

/// The room's current warnings and the progress of the user's actions on
/// them, shared by the banner and its review sheet.
class _IdentityWarnings extends ChangeNotifier {
  _IdentityWarnings(this._hub);

  final AccountCommands _hub;
  List<IdentityWarning> warnings = const [];
  final Set<String> busyUserIds = {};
  final Set<String> verificationRequestedUserIds = {};
  _ActionFailure? failure;
  bool _isDisposed = false;

  bool get isSerious => warnings.any(
    (warning) => warning.kind == IdentityWarningKind.verificationViolation,
  );

  void apply(List<IdentityWarning> warnings) {
    if (_isDisposed) {
      return;
    }
    this.warnings = warnings;
    verificationRequestedUserIds.retainAll({
      for (final warning in warnings) warning.userId,
    });
    if (warnings.isEmpty) {
      failure = null;
    }
    notifyListeners();
  }

  Future<void> acknowledge(IdentityWarning warning) async {
    final failed = await _run(
      warning,
      () => _hub.acknowledgeIdentityChange(warning.userId),
      isVerifying: false,
    );
    if (!failed) {
      // Rust confirms with the next list; dropping the entry now keeps the
      // banner from lingering on an already accepted change meanwhile.
      apply([
        for (final other in warnings)
          if (other.userId != warning.userId) other,
      ]);
    }
  }

  /// The SAS dialog opens app-wide once the member accepts the request; the
  /// warning clears when the verification succeeds.
  Future<void> verifyAgain(IdentityWarning warning) async {
    final failed = await _run(
      warning,
      () async => _hub.startUserVerification(
        warning.userId,
        canScanQrCode: await canScanQrCodes(),
      ),
      isVerifying: true,
    );
    if (!failed && !_isDisposed) {
      verificationRequestedUserIds.add(warning.userId);
      notifyListeners();
    }
  }

  /// Whether `action` failed.
  Future<bool> _run(
    IdentityWarning warning,
    Future<void> Function() action, {
    required bool isVerifying,
  }) async {
    busyUserIds.add(warning.userId);
    failure = null;
    notifyListeners();
    HubException? error;
    try {
      await action();
    } on HubException catch (exception) {
      error = exception;
    }
    if (_isDisposed || (error?.isSessionEnd ?? false)) {
      return true;
    }
    busyUserIds.remove(warning.userId);
    if (error != null) {
      failure = _ActionFailure(error, isVerifying: isVerifying);
    }
    notifyListeners();
    return error != null;
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }
}

class _ActionFailure {
  final HubException error;
  final bool isVerifying;

  const _ActionFailure(this.error, {required this.isVerifying});

  String message(AppLocalizations l10n) => hubErrorMessage(
    l10n,
    isVerifying
        ? l10n.userProfileVerificationRequestFailed
        : l10n.identityWarningAcknowledgeFailed,
    error,
  );
}

String _hintFor(
  AppLocalizations l10n,
  _IdentityWarnings identityWarnings,
  IdentityWarning warning,
) {
  if (identityWarnings.verificationRequestedUserIds.contains(warning.userId)) {
    return l10n.identityWarningVerificationRequested;
  }
  return switch (warning.kind) {
    IdentityWarningKind.verificationViolation =>
      l10n.identityWarningVerifiedHint,
    IdentityWarningKind.pinViolation => l10n.identityWarningPinnedHint,
  };
}

class _Banner extends StatelessWidget {
  final _IdentityWarnings identityWarnings;
  final VoidCallback onReview;

  const _Banner({required this.identityWarnings, required this.onReview});

  @override
  Widget build(BuildContext context) {
    final warnings = identityWarnings.warnings;
    final isSerious = identityWarnings.isSerious;
    final colorScheme = Theme.of(context).colorScheme;
    final background = isSerious
        ? colorScheme.errorContainer
        : colorScheme.tertiaryContainer;
    final foreground = isSerious
        ? colorScheme.onErrorContainer
        : colorScheme.onTertiaryContainer;
    final l10n = context.l10n;
    final single = warnings.length == 1 ? warnings.single : null;

    return Material(
      key: const ValueKey('identity-warning-banner'),
      color: background,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 10, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _BannerMessage(
              icon: isSerious
                  ? Icons.gpp_maybe_outlined
                  : Icons.published_with_changes,
              title: single != null
                  ? l10n.identityWarningChanged(single.displayName)
                  : l10n.identityWarningManyChanged(warnings.length),
              hint: single != null
                  ? _hintFor(l10n, identityWarnings, single)
                  : l10n.identityWarningManyHint,
              color: foreground,
            ),
            if (identityWarnings.failure case final failure?
                when single != null)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 36, top: 6),
                child: InlineError(failure.message(l10n)),
              ),
            if (single != null)
              _WarningActions(
                warning: single,
                isBusy: identityWarnings.busyUserIds.contains(single.userId),
                color: foreground,
                onAcknowledge: () =>
                    unawaited(identityWarnings.acknowledge(single)),
                onVerifyAgain: () =>
                    unawaited(identityWarnings.verifyAgain(single)),
              )
            else
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: foreground),
                  onPressed: onReview,
                  icon: const Icon(Icons.checklist),
                  label: Text(l10n.identityWarningReview),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BannerMessage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  final Color color;

  const _BannerMessage({
    required this.icon,
    required this.title,
    required this.hint,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: color),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: textTheme.titleSmall?.copyWith(color: color)),
              Text(hint, style: textTheme.bodySmall?.copyWith(color: color)),
            ],
          ),
        ),
      ],
    );
  }
}

/// Lists every member whose identity changed so each can be handled on its
/// own; scrolls when they do not fit and closes once none is left.
class _IdentityWarningsSheet extends StatefulWidget {
  final _IdentityWarnings identityWarnings;

  const _IdentityWarningsSheet({required this.identityWarnings});

  @override
  State<_IdentityWarningsSheet> createState() => _IdentityWarningsSheetState();
}

class _IdentityWarningsSheetState extends State<_IdentityWarningsSheet> {
  bool _isClosing = false;

  @override
  void initState() {
    super.initState();
    widget.identityWarnings.addListener(_closeOnceHandled);
  }

  @override
  void dispose() {
    widget.identityWarnings.removeListener(_closeOnceHandled);
    super.dispose();
  }

  void _closeOnceHandled() {
    // Lists keep arriving while the sheet animates out.
    if (widget.identityWarnings.warnings.isEmpty && mounted && !_isClosing) {
      _isClosing = true;
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ListenableBuilder(
        listenable: widget.identityWarnings,
        builder: (context, _) {
          final identityWarnings = widget.identityWarnings;
          final warnings = identityWarnings.warnings;
          return Column(
            key: const ValueKey('identity-warnings-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.identityWarningManyChanged(warnings.length),
                      style: textTheme.titleLarge,
                    ),
                    Text(
                      l10n.identityWarningManyHint,
                      style: textTheme.bodyMedium,
                    ),
                    if (identityWarnings.failure case final failure?)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: InlineError(failure.message(l10n)),
                      ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 16),
                  itemCount: warnings.length,
                  separatorBuilder: (context, index) =>
                      const Divider(indent: 24, endIndent: 24),
                  itemBuilder: (context, index) {
                    final warning = warnings[index];
                    return _WarningRow(
                      warning: warning,
                      hint: _hintFor(l10n, identityWarnings, warning),
                      isBusy: identityWarnings.busyUserIds.contains(
                        warning.userId,
                      ),
                      onAcknowledge: () =>
                          unawaited(identityWarnings.acknowledge(warning)),
                      onVerifyAgain: () =>
                          unawaited(identityWarnings.verifyAgain(warning)),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// One member's entry in the review sheet.
class _WarningRow extends StatelessWidget {
  final IdentityWarning warning;
  final String hint;
  final bool isBusy;
  final VoidCallback onAcknowledge;
  final VoidCallback onVerifyAgain;

  const _WarningRow({
    required this.warning,
    required this.hint,
    required this.isBusy,
    required this.onAcknowledge,
    required this.onVerifyAgain,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isSerious = warning.kind == IdentityWarningKind.verificationViolation;

    return Padding(
      key: ValueKey('identity-warning-${warning.userId}'),
      padding: const EdgeInsetsDirectional.fromSTEB(24, 4, 16, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              isSerious
                  ? Icons.gpp_maybe_outlined
                  : Icons.published_with_changes,
              color: isSerious ? colorScheme.error : colorScheme.tertiary,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(warning.displayName, style: textTheme.titleSmall),
                Text(
                  hint,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                _WarningActions(
                  warning: warning,
                  isBusy: isBusy,
                  color: colorScheme.primary,
                  onAcknowledge: onAcknowledge,
                  onVerifyAgain: onVerifyAgain,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WarningActions extends StatelessWidget {
  final IdentityWarning warning;
  final bool isBusy;
  final Color color;
  final VoidCallback onAcknowledge;
  final VoidCallback onVerifyAgain;

  const _WarningActions({
    required this.warning,
    required this.isBusy,
    required this.color,
    required this.onAcknowledge,
    required this.onVerifyAgain,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final style = TextButton.styleFrom(foregroundColor: color);

    return OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: 4,
      children: [
        if (isBusy)
          Padding(
            padding: const EdgeInsets.all(12),
            child: SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2, color: color),
            ),
          ),
        if (warning.kind == IdentityWarningKind.verificationViolation)
          TextButton(
            style: style,
            onPressed: isBusy ? null : onVerifyAgain,
            child: Text(l10n.identityWarningVerifyAgain),
          ),
        TextButton(
          style: style,
          onPressed: isBusy ? null : onAcknowledge,
          child: Text(l10n.identityWarningAcknowledge),
        ),
      ],
    );
  }
}
