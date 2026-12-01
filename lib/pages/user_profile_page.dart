import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/identity_warning.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/request_generation.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/user_presence.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/services/account_scope.dart';

/// Displays a Matrix user's public profile with quick actions from a room.
class UserProfilePage extends StatefulWidget {
  final String userId;

  /// The name and avatar as the opener knew them. What [sourceRoomId] comes
  /// to know of the member takes their place, also after the page opened.
  final String displayName;
  final String? avatarUrl;
  final String? sourceRoomId;

  /// Whether the page was opened from the direct chat with this user, which
  /// leaves nothing to offer for messaging them.
  final bool fromDirectChat;

  const UserProfilePage({
    super.key,
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.sourceRoomId,
    this.fromDirectChat = false,
  });

  @override
  State<UserProfilePage> createState() => _UserProfilePageState();
}

class _UserProfilePageState extends State<UserProfilePage> with AccountScoped {
  late final StreamSubscription _verificationFlowSubscription;
  late final StreamSubscription _ignoredUsersSubscription;
  late final StreamSubscription<UserIdentitiesChanged> _identityChanges;
  UserVerificationStatus? _verificationStatus;
  final RequestGeneration _verificationStatusRequests = RequestGeneration();
  String? _ownUserId;
  bool _isOpeningDirectChat = false;
  bool _isStartingVerification = false;
  bool _isAcceptingIdentity = false;
  String? _identityError;
  bool _isIgnored = false;
  bool _isLoadingIgnoredState = true;
  bool _hasIgnoredStateLoadFailed = false;
  bool _isChangingIgnoredState = false;

  /// Set from the first tap until the change is done, so a second tap opens
  /// no second confirmation dialog.
  bool _isIgnoredStateChangeRequested = false;

  /// The ignored-users event and a finished change both know newer state
  /// than a load still in flight.
  final RequestGeneration _ignoredStateRequests = RequestGeneration();

  RoomMemberProfileStore? _memberProfiles;

  bool get _isOwnProfile => _ownUserId == widget.userId;

  RoomMemberProfile? get _memberProfile => _memberProfiles?[widget.userId];

  String get _profileName {
    final name = (_memberProfile?.displayName ?? widget.displayName).trim();
    return name.isEmpty ? widget.userId : name;
  }

  String? get _avatarUrl => switch (_memberProfile) {
    final profile? => profile.avatarUrl,
    null => widget.avatarUrl,
  };

  void _onMemberProfilesChanged() => setState(() {});

  @override
  void initState() {
    super.initState();
    _ownUserId = account.accountInfo.profile?.matrixId;
    if (widget.sourceRoomId case final roomId?) {
      // A lookup that failed for whoever opened the page is tried again here.
      _memberProfiles = RoomMemberProfileStore.acquire(account, roomId)
        ..addListener(_onMemberProfilesChanged)
        ..request([widget.userId]);
    }
    _verificationFlowSubscription = hubEvents.verificationStatus.listen(
      _handleVerificationFlowStatus,
    );
    _ignoredUsersSubscription = hubEvents.ignoredUsers.listen((userIds) {
      _ignoredStateRequests.invalidate();
      _applyIgnoredUsers(userIds);
    });
    _identityChanges = hubEvents.userIdentitiesChanged
        .where((changes) => changes.concerns(widget.userId))
        .listen((_) => unawaited(_refreshVerificationStatus()));
    _refreshVerificationStatus();
    _loadIgnoredState();
    unawaited(account.presence.refresh(widget.userId));
    if (_ownUserId == null) {
      _loadOwnUserId();
    }
  }

  @override
  void dispose() {
    _verificationFlowSubscription.cancel();
    _ignoredUsersSubscription.cancel();
    unawaited(_identityChanges.cancel());
    _memberProfiles
      ?..removeListener(_onMemberProfilesChanged)
      ..release();
    super.dispose();
  }

  Future<void> _loadOwnUserId() async {
    try {
      final profile = await account.accountInfo.fetch();
      if (mounted && profile != null) {
        setState(() {
          _ownUserId = profile.matrixId;
        });
      }
    } on HubException {
      // The profile is only used to hide self-actions; ignore failures.
    }
  }

  Future<void> _loadIgnoredState() async {
    final request = _ignoredStateRequests.begin();
    try {
      final userIds = await hub.ignoredUsers();
      if (request.isCurrent) {
        _applyIgnoredUsers(userIds);
      }
    } on HubException catch (error) {
      if (!mounted || !request.isCurrent || error.isSessionEnd) return;
      setState(() {
        _isLoadingIgnoredState = false;
        _hasIgnoredStateLoadFailed = true;
      });
      showHubErrorSnackBar(
        context,
        context.l10n.userProfileLoadBlockStateFailed,
        error,
        kind: ErrorVisibility.background,
      );
    }
  }

  void _applyIgnoredUsers(List<String> userIds) {
    if (!mounted) {
      return;
    }
    setState(() {
      _isLoadingIgnoredState = false;
      _hasIgnoredStateLoadFailed = false;
      _isIgnored = userIds.contains(widget.userId);
    });
  }

  void _handleVerificationFlowStatus(VerificationStatus status) {
    if (!mounted) return;
    if (status.flows.any(
      (flow) => flow.userId == widget.userId && flow.isOver,
    )) {
      _refreshVerificationStatus();
    }
  }

  Future<void> _openDirectChat() async {
    if (_isOpeningDirectChat) {
      return;
    }

    setState(() {
      _isOpeningDirectChat = true;
    });
    final String roomId;
    try {
      roomId = await hub.createDirectChat(widget.userId);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isOpeningDirectChat = false;
      });
      showHubErrorSnackBar(
        context,
        context.l10n.newDirectChatCreateFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _isOpeningDirectChat = false;
    });
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (context) => ChatRoomPage(
          roomId: roomId,
          roomName: _profileName,
          directUserId: widget.userId,
          directPartner: DirectPartner(userId: widget.userId, isPresent: true),
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  Future<void> _startVerification() async {
    if (_isStartingVerification) {
      return;
    }

    setState(() {
      _isStartingVerification = true;
    });
    HubException? error;
    try {
      await hub.startUserVerification(
        widget.userId,
        canScanQrCode: await canScanQrCodes(),
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _isStartingVerification = false;
    });
    if (error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.userProfileVerificationRequestFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
    _refreshVerificationStatus();
  }

  Future<void> _acceptIdentity() async {
    if (_isAcceptingIdentity) {
      return;
    }
    setState(() {
      _isAcceptingIdentity = true;
      _identityError = null;
    });
    final withdraws =
        _verificationStatus == UserVerificationStatus.verificationViolation;
    HubException? failure;
    try {
      await hub.acknowledgeIdentityChange(widget.userId);
    } on HubException catch (error) {
      failure = error;
    }
    if (!mounted || (failure?.isSessionEnd ?? false)) return;
    setState(() {
      _isAcceptingIdentity = false;
      if (failure != null) {
        _identityError = hubErrorMessage(
          context.l10n,
          withdraws
              ? context.l10n.userProfileWithdrawVerificationFailed
              : context.l10n.identityWarningAcknowledgeFailed,
          failure,
        );
      }
    });
    await _refreshVerificationStatus();
  }

  Future<void> _refreshVerificationStatus() async {
    final request = _verificationStatusRequests.begin();
    try {
      final result = await hub.userVerificationStatus(widget.userId);
      // Identity changes can come in quick succession; an earlier query
      // finishing last must not bring back an older status.
      if (!mounted || !request.isCurrent) return;
      setState(() {
        _verificationStatus = result.status;
      });
    } on HubException {
      // Keep the last known status; the badge simply stays unchanged.
    }
  }

  void _reloadIgnoredState() {
    setState(() {
      _isLoadingIgnoredState = true;
    });
    _loadIgnoredState();
  }

  Future<void> _changeIgnoredState() async {
    if (_isIgnoredStateChangeRequested) {
      return;
    }
    _isIgnoredStateChangeRequested = true;
    try {
      await _confirmAndChangeIgnoredState();
    } finally {
      _isIgnoredStateChangeRequested = false;
    }
  }

  Future<void> _confirmAndChangeIgnoredState() async {
    if (!_isIgnored) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.l10n.userProfileBlockTitle),
          content: Text(context.l10n.userProfileBlockDescription(_profileName)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(context.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.l10n.userProfileBlock),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) {
        return;
      }
    }

    final ignored = !_isIgnored;
    setState(() {
      _isChangingIgnoredState = true;
    });
    HubException? error;
    try {
      await hub.setUserIgnored(widget.userId, ignored);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    if (error == null) {
      _ignoredStateRequests.invalidate();
    }
    setState(() {
      _isChangingIgnoredState = false;
      if (error == null) {
        _isLoadingIgnoredState = false;
        _hasIgnoredStateLoadFailed = false;
        _isIgnored = ignored;
      }
    });
    if (error != null) {
      showHubErrorSnackBar(
        context,
        ignored
            ? context.l10n.userProfileBlockFailed
            : context.l10n.userProfileUnblockFailed,
        error,
      );
      return;
    }
    _showSnackBar(
      ignored
          ? context.l10n.userProfileUserBlocked
          : context.l10n.userProfileUserUnblocked,
    );
  }

  Future<void> _copyMatrixId() async {
    await Clipboard.setData(ClipboardData(text: widget.userId));
    if (mounted) {
      _showSnackBar(context.l10n.userProfileMatrixIdCopied);
    }
  }

  Future<void> _copyProfileLink() async {
    final link = MatrixUserLink(widget.userId).toMatrixToUrl();
    await Clipboard.setData(ClipboardData(text: link));
    if (mounted) {
      _showSnackBar(context.l10n.permalinkCopied);
    }
  }

  void _showSnackBar(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(
        title: Text(l10n.userProfileTitle),
        actions: [
          IconButton(
            tooltip: l10n.userProfileCopyLink,
            icon: const Icon(Icons.link),
            onPressed: _copyProfileLink,
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _ProfileHero(
                    name: _profileName,
                    matrixId: widget.userId,
                    avatarUrl: _avatarUrl,
                    sourceRoomId: widget.sourceRoomId,
                    onCopyMatrixId: _copyMatrixId,
                    verified:
                        _verificationStatus == UserVerificationStatus.verified,
                  ),
                  // Nobody messages or verifies themselves from here.
                  if (!_isOwnProfile) ...[
                    const SizedBox(height: 18),
                    _ProfileActionRow(
                      verificationStatus: _verificationStatus,
                      isOpeningDirectChat: _isOpeningDirectChat,
                      isStartingVerification: _isStartingVerification,
                      onMessage: widget.fromDirectChat ? null : _openDirectChat,
                      onVerify: _startVerification,
                    ),
                  ],
                  if (_verificationStatus case final status?
                      when status.isChanged) ...[
                    const SizedBox(height: 18),
                    _IdentityChangedNotice(
                      name: _profileName,
                      status: status,
                      isAccepting: _isAcceptingIdentity,
                      isStartingVerification: _isStartingVerification,
                      error: _identityError,
                      onAccept: _acceptIdentity,
                      onVerifyAgain: _startVerification,
                    ),
                  ],
                  if (_ownUserId != null && !_isOwnProfile) ...[
                    const SizedBox(height: 18),
                    _IgnoredUserAction(
                      isIgnored: _isIgnored,
                      isLoading: _isLoadingIgnoredState,
                      isChanging: _isChangingIgnoredState,
                      isUnknown: _hasIgnoredStateLoadFailed,
                      onPressed: _changeIgnoredState,
                      onReload: _reloadIgnoredState,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProfileHero extends StatelessWidget {
  final String name;
  final String matrixId;
  final String? avatarUrl;
  final String? sourceRoomId;
  final VoidCallback onCopyMatrixId;
  final bool verified;

  const _ProfileHero({
    required this.name,
    required this.matrixId,
    required this.avatarUrl,
    required this.sourceRoomId,
    required this.onCopyMatrixId,
    required this.verified,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(34),
        gradient: LinearGradient(
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
          colors: [
            colorScheme.primaryContainer,
            colorScheme.tertiaryContainer.withValues(alpha: 0.86),
            colorScheme.surfaceContainerHighest,
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 30, 24, 26),
        child: Column(
          children: [
            _ProfileAvatarFrame(
              name: name,
              matrixId: matrixId,
              avatarUrl: avatarUrl,
              sourceRoomId: sourceRoomId,
            ),
            const SizedBox(height: 22),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  name,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.headlineSmall?.copyWith(
                    color: colorScheme.onPrimaryContainer,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.3,
                  ),
                ),
                _VerifiedUserMark(verified: verified),
              ],
            ),
            _ProfilePresence(userId: matrixId),
            const SizedBox(height: 12),
            _CopyableMatrixIdPill(
              matrixId: matrixId,
              onCopyMatrixId: onCopyMatrixId,
            ),
          ],
        ),
      ),
    );
  }
}

class _ProfileAvatarFrame extends StatelessWidget {
  final String name;
  final String matrixId;
  final String? avatarUrl;
  final String? sourceRoomId;

  const _ProfileAvatarFrame({
    required this.name,
    required this.matrixId,
    required this.avatarUrl,
    required this.sourceRoomId,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colorScheme.surface.withValues(alpha: 0.72),
      ),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Avatar(
          name: name,
          avatarUrl: avatarUrl,
          roomId: sourceRoomId,
          presenceUserId: matrixId,
          radius: 56,
        ),
      ),
    );
  }
}

/// Presence under the profile name, with the status message on its own line
/// since it can be a full sentence. Nothing when presence is unknown.
class _ProfilePresence extends StatelessWidget {
  final String userId;

  const _ProfilePresence({required this.userId});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return UserPresenceBuilder(
      userId: userId,
      builder: (context, presence) {
        if (!presence.isKnown) {
          return const SizedBox.shrink();
        }
        final statusMessage = presence.statusMessage;
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (PresenceDot.isShownFor(presence.state)) ...[
                    PresenceDot(state: presence.state, size: 10),
                    const SizedBox(width: 8),
                  ],
                  Flexible(
                    child: PresenceStatusText(
                      presence: presence,
                      withStatusMessage: false,
                      style: textTheme.titleSmall?.copyWith(
                        color: colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
              if (statusMessage != null) ...[
                const SizedBox(height: 4),
                Text(
                  statusMessage,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onPrimaryContainer,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _CopyableMatrixIdPill extends StatelessWidget {
  final String matrixId;
  final VoidCallback onCopyMatrixId;

  const _CopyableMatrixIdPill({
    required this.matrixId,
    required this.onCopyMatrixId,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Material(
      color: colorScheme.surface.withValues(alpha: 0.72),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onCopyMatrixId,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  matrixId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Icon(Icons.copy_rounded, size: 17, color: colorScheme.primary),
            ],
          ),
        ),
      ),
    );
  }
}

class _VerifiedUserMark extends StatelessWidget {
  final bool verified;

  const _VerifiedUserMark({required this.verified});

  @override
  Widget build(BuildContext context) {
    return verified
        ? Padding(
            padding: const EdgeInsets.all(8),
            child: Icon(
              Icons.verified_rounded,
              color: TrustColors.of(context).verified,
            ),
          )
        : const SizedBox.shrink();
  }
}

/// The block/unblock tile. When the current block state could not be read it
/// cannot offer either action, so tapping it reloads the state instead.
class _IgnoredUserAction extends StatelessWidget {
  final bool isIgnored;
  final bool isLoading;
  final bool isChanging;
  final bool isUnknown;
  final VoidCallback onPressed;
  final VoidCallback onReload;

  const _IgnoredUserAction({
    required this.isIgnored,
    required this.isLoading,
    required this.isChanging,
    required this.isUnknown,
    required this.onPressed,
    required this.onReload,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListTile(
      tileColor: colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      leading: Icon(
        isIgnored ? Icons.person_add_alt_1_outlined : Icons.person_off_outlined,
        color: colorScheme.onSurfaceVariant,
      ),
      title: Text(
        isIgnored
            ? context.l10n.userProfileUnblockUser
            : context.l10n.userProfileBlockUser,
      ),
      subtitle: isUnknown && !isLoading
          ? Text(context.l10n.userProfileLoadBlockStateFailed)
          : null,
      trailing: isLoading || isChanging
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(
              isUnknown ? Icons.refresh_rounded : Icons.chevron_right_rounded,
              color: colorScheme.onSurfaceVariant,
            ),
      enabled: !isLoading && !isChanging,
      onTap: isLoading || isChanging
          ? null
          : isUnknown
          ? onReload
          : onPressed,
    );
  }
}

class _ProfileActionRow extends StatelessWidget {
  final UserVerificationStatus? verificationStatus;
  final bool isOpeningDirectChat;
  final bool isStartingVerification;

  /// Null when there is no need for messaging the user from here.
  final VoidCallback? onMessage;
  final VoidCallback onVerify;

  const _ProfileActionRow({
    required this.verificationStatus,
    required this.isOpeningDirectChat,
    required this.isStartingVerification,
    required this.onMessage,
    required this.onVerify,
  });

  @override
  Widget build(BuildContext context) {
    final isVerified = verificationStatus == UserVerificationStatus.verified;
    final l10n = context.l10n;

    return Row(
      children: [
        if (onMessage case final onMessage?) ...[
          Expanded(
            child: SizedBox(
              height: 54,
              child: FilledButton.icon(
                onPressed: isOpeningDirectChat ? null : onMessage,
                icon: isOpeningDirectChat
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.chat_bubble_rounded),
                label: Text(
                  isOpeningDirectChat
                      ? l10n.userProfileOpening
                      : l10n.userProfileMessage,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
        ],
        Expanded(
          child: SizedBox(
            height: 54,
            child: OutlinedButton.icon(
              onPressed: isStartingVerification || isVerified ? null : onVerify,
              icon: isStartingVerification
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      isVerified
                          ? Icons.verified_rounded
                          : Icons.verified_user_rounded,
                    ),
              label: Text(
                isStartingVerification
                    ? l10n.userProfileStartingVerification
                    : isVerified
                    ? l10n.userProfileVerified
                    : l10n.userProfileVerify,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Explains that the user's identity changed since it was trusted, with the
/// same choices as the chat's identity warning. A verification is only
/// withdrawn after the card asked again, as that can't be taken back.
class _IdentityChangedNotice extends StatefulWidget {
  final String name;
  final UserVerificationStatus status;
  final bool isAccepting;
  final bool isStartingVerification;
  final String? error;
  final VoidCallback onAccept;
  final VoidCallback onVerifyAgain;

  const _IdentityChangedNotice({
    required this.name,
    required this.status,
    required this.isAccepting,
    required this.isStartingVerification,
    required this.error,
    required this.onAccept,
    required this.onVerifyAgain,
  });

  @override
  State<_IdentityChangedNotice> createState() => _IdentityChangedNoticeState();
}

class _IdentityChangedNoticeState extends State<_IdentityChangedNotice> {
  bool _isConfirmingWithdrawal = false;

  bool get _wasVerified =>
      widget.status == UserVerificationStatus.verificationViolation;

  @override
  void didUpdateWidget(_IdentityChangedNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_wasVerified) {
      _isConfirmingWithdrawal = false;
    }
  }

  void _withdraw() {
    setState(() => _isConfirmingWithdrawal = false);
    widget.onAccept();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final wasVerified = _wasVerified;
    final background = wasVerified
        ? colorScheme.errorContainer
        : colorScheme.tertiaryContainer;
    final foreground = wasVerified
        ? colorScheme.onErrorContainer
        : colorScheme.onTertiaryContainer;
    final buttonStyle = TextButton.styleFrom(foregroundColor: foreground);
    final isBusy = widget.isAccepting || widget.isStartingVerification;
    final confirming = wasVerified && _isConfirmingWithdrawal;

    return Card.filled(
      key: const ValueKey('profile-identity-changed'),
      margin: EdgeInsets.zero,
      color: background,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  wasVerified
                      ? Icons.gpp_maybe_outlined
                      : Icons.published_with_changes,
                  color: foreground,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.identityWarningChanged(widget.name),
                        style: textTheme.titleSmall?.copyWith(
                          color: foreground,
                        ),
                      ),
                      Text(
                        confirming
                            ? l10n.userProfileWithdrawVerificationConfirm(
                                widget.name,
                              )
                            : wasVerified
                            ? l10n.identityWarningVerifiedHint
                            : l10n.identityWarningPinnedHint,
                        style: textTheme.bodySmall?.copyWith(color: foreground),
                      ),
                      if (widget.error case final error?)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: InlineError(error),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              spacing: 4,
              children: [
                if (confirming) ...[
                  TextButton(
                    style: buttonStyle,
                    onPressed: () =>
                        setState(() => _isConfirmingWithdrawal = false),
                    child: Text(l10n.cancel),
                  ),
                  TextButton(
                    key: const ValueKey(
                      'profile-withdraw-verification-confirm',
                    ),
                    style: buttonStyle,
                    onPressed: isBusy ? null : _withdraw,
                    child: Text(
                      l10n.userProfileWithdrawVerificationConfirmAction,
                    ),
                  ),
                ] else if (wasVerified) ...[
                  TextButton(
                    style: buttonStyle,
                    onPressed: isBusy ? null : widget.onVerifyAgain,
                    child: Text(l10n.identityWarningVerifyAgain),
                  ),
                  TextButton(
                    key: const ValueKey('profile-withdraw-verification'),
                    style: buttonStyle,
                    onPressed: isBusy
                        ? null
                        : () => setState(() => _isConfirmingWithdrawal = true),
                    child: Text(l10n.userProfileWithdrawVerification),
                  ),
                ] else
                  TextButton(
                    style: buttonStyle,
                    onPressed: isBusy ? null : widget.onAccept,
                    child: Text(l10n.identityWarningAcknowledge),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
