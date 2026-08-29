import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

/// Displays a Matrix user's public profile with quick actions from a room.
class UserProfilePage extends StatefulWidget {
  final String userId;
  final String displayName;
  final String? avatarUrl;
  final String? sourceRoomId;

  const UserProfilePage({
    super.key,
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.sourceRoomId,
  });

  @override
  State<UserProfilePage> createState() => _UserProfilePageState();
}

class _UserProfilePageState extends State<UserProfilePage> {
  late final StreamSubscription _createDirectChatSubscription;
  late final StreamSubscription _startVerificationSubscription;
  late final StreamSubscription _verificationStatusSubscription;
  late final StreamSubscription _verificationFlowSubscription;
  late final StreamSubscription _ignoredUsersSubscription;
  late final StreamSubscription _setUserIgnoredSubscription;
  late final StreamSubscription _accountInfoSubscription;
  UserVerificationStatusResponse? _verificationStatus;
  String? _ownUserId;
  bool _isOpeningDirectChat = false;
  bool _isStartingVerification = false;
  bool _isIgnored = false;
  bool _isLoadingIgnoredState = true;
  bool _isChangingIgnoredState = false;

  bool get _isOwnProfile => _ownUserId == widget.userId;

  String get _profileName {
    final name = widget.displayName.trim();
    return name.isEmpty ? widget.userId : name;
  }

  @override
  void initState() {
    super.initState();
    _ownUserId = AccountInfoStore.instance.profile?.matrixId;
    _createDirectChatSubscription = CreateDirectChatResponse.rustSignalStream
        .listen(_handleCreateDirectChatResponse);
    _startVerificationSubscription = StartUserVerificationResponse
        .rustSignalStream
        .listen(_handleStartVerificationResponse);
    _verificationStatusSubscription = UserVerificationStatusResponse
        .rustSignalStream
        .listen(_handleVerificationStatusResponse);
    _verificationFlowSubscription = VerificationStatusResponse.rustSignalStream
        .listen(_handleVerificationFlowStatusResponse);
    _ignoredUsersSubscription = IgnoredUsersResponse.rustSignalStream.listen(
      _handleIgnoredUsersResponse,
    );
    _setUserIgnoredSubscription = SetUserIgnoredResponse.rustSignalStream
        .listen(_handleSetUserIgnoredResponse);
    _accountInfoSubscription = AccountInfoResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final matrixId = signalPack.message.matrixId;
      if (mounted && matrixId != null) {
        setState(() {
          _ownUserId = matrixId;
        });
      }
    });
    _refreshVerificationStatus();
    RequestIgnoredUsers().sendSignalToRust();
    if (_ownUserId == null) {
      RequestAccountInfo().sendSignalToRust();
    }
  }

  @override
  void dispose() {
    _createDirectChatSubscription.cancel();
    _startVerificationSubscription.cancel();
    _verificationStatusSubscription.cancel();
    _verificationFlowSubscription.cancel();
    _ignoredUsersSubscription.cancel();
    _setUserIgnoredSubscription.cancel();
    _accountInfoSubscription.cancel();
    super.dispose();
  }

  void _handleCreateDirectChatResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted || !_isOpeningDirectChat || response.userId != widget.userId) {
      return;
    }

    setState(() {
      _isOpeningDirectChat = false;
    });

    if (!response.success) {
      _showSnackBar(response.error ?? 'Failed to open direct chat');
      return;
    }

    final roomId = response.roomId;
    if (roomId == null) {
      _showSnackBar('Direct chat did not return a room id');
      return;
    }

    RequestRoomList().sendSignalToRust();
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (context) => ChatRoomPage(
          roomId: roomId,
          roomName: _profileName,
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  void _handleStartVerificationResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted ||
        !_isStartingVerification ||
        response.userId != widget.userId) {
      return;
    }

    setState(() {
      _isStartingVerification = false;
    });

    if (!response.success) {
      _showSnackBar(response.error ?? 'Failed to start verification');
      _refreshVerificationStatus();
      return;
    }

    _showSnackBar('Verification request sent');
    _refreshVerificationStatus();
  }

  void _handleVerificationStatusResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted || response.userId != widget.userId) {
      return;
    }

    setState(() {
      _verificationStatus = response;
    });
  }

  void _handleVerificationFlowStatusResponse(dynamic signalPack) {
    final activeSas = signalPack.message.activeSas;
    if (!mounted || activeSas?.userId != widget.userId) {
      return;
    }
    if (activeSas?.state == SasVerificationStateData.done ||
        activeSas?.state == SasVerificationStateData.cancelled) {
      _refreshVerificationStatus();
    }
  }

  void _handleIgnoredUsersResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted) {
      return;
    }

    setState(() {
      _isLoadingIgnoredState = false;
      if (response.success) {
        _isIgnored = response.userIds.contains(widget.userId);
      }
    });

    if (!response.success) {
      _showSnackBar(response.error ?? 'Failed to load ignored users');
    }
  }

  void _handleSetUserIgnoredResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted || response.userId != widget.userId) {
      return;
    }

    setState(() {
      _isChangingIgnoredState = false;
      if (response.success) {
        _isIgnored = response.ignored;
      }
    });

    if (response.success) {
      _showSnackBar(response.ignored ? 'User blocked' : 'User unblocked');
    } else {
      _showSnackBar(response.error ?? 'Failed to update blocked user');
    }
  }

  void _openDirectChat() {
    if (_isOpeningDirectChat) {
      return;
    }

    setState(() {
      _isOpeningDirectChat = true;
    });
    CreateDirectChatRequest(userId: widget.userId).sendSignalToRust();
  }

  void _startVerification() {
    if (_isStartingVerification) {
      return;
    }

    setState(() {
      _isStartingVerification = true;
    });
    StartUserVerificationRequest(userId: widget.userId).sendSignalToRust();
  }

  void _refreshVerificationStatus() {
    RequestUserVerificationStatus(userId: widget.userId).sendSignalToRust();
  }

  Future<void> _changeIgnoredState() async {
    if (_isChangingIgnoredState) {
      return;
    }

    if (!_isIgnored) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Block user?'),
          content: Text(
            'Messages and invitations from $_profileName will be ignored. '
            'This does not remove them from shared rooms.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Block'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) {
        return;
      }
    }

    setState(() {
      _isChangingIgnoredState = true;
    });
    SetUserIgnoredRequest(
      userId: widget.userId,
      ignored: !_isIgnored,
    ).sendSignalToRust();
  }

  Future<void> _copyMatrixId() async {
    await Clipboard.setData(ClipboardData(text: widget.userId));
    if (mounted) {
      _showSnackBar('Matrix ID copied');
    }
  }

  void _showUnavailableAction(String label) {
    _showSnackBar('$label is coming soon');
  }

  void _showSnackBar(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(
        title: const Text('Profile'),
        actions: [
          IconButton(
            tooltip: 'Share',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => _showUnavailableAction('Share'),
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
                    avatarUrl: widget.avatarUrl,
                    sourceRoomId: widget.sourceRoomId,
                    onCopyMatrixId: _copyMatrixId,
                    verified:
                        _verificationStatus?.status ==
                        UserVerificationStatusData.verified,
                  ),
                  const SizedBox(height: 18),
                  _ProfileActionRow(
                    verificationStatus: _verificationStatus?.status,
                    isOpeningDirectChat: _isOpeningDirectChat,
                    isStartingVerification: _isStartingVerification,
                    onMessage: _openDirectChat,
                    onVerify: _startVerification,
                  ),
                  if (_ownUserId != null && !_isOwnProfile) ...[
                    const SizedBox(height: 18),
                    _IgnoredUserAction(
                      isIgnored: _isIgnored,
                      isLoading: _isLoadingIgnoredState,
                      isChanging: _isChangingIgnoredState,
                      onPressed: _changeIgnoredState,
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
        boxShadow: [
          BoxShadow(
            color: colorScheme.shadow.withValues(alpha: 0.10),
            blurRadius: 28,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 30, 24, 26),
        child: Column(
          children: [
            _ProfileAvatarFrame(
              name: name,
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
  final String? avatarUrl;
  final String? sourceRoomId;

  const _ProfileAvatarFrame({
    required this.name,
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
        boxShadow: [
          BoxShadow(
            color: colorScheme.shadow.withValues(alpha: 0.14),
            blurRadius: 24,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Avatar(
          name: name,
          avatarUrl: avatarUrl,
          roomId: sourceRoomId,
          radius: 56,
        ),
      ),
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
              verified ? Icons.verified_rounded : Icons.gpp_maybe_rounded,
              color: Colors.green,
            ),
          )
        : const SizedBox.shrink();
  }
}

class _IgnoredUserAction extends StatelessWidget {
  final bool isIgnored;
  final bool isLoading;
  final bool isChanging;
  final VoidCallback onPressed;

  const _IgnoredUserAction({
    required this.isIgnored,
    required this.isLoading,
    required this.isChanging,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
      ),
      child: ListTile(
        leading: Icon(
          isIgnored
              ? Icons.person_add_alt_1_outlined
              : Icons.person_off_outlined,
          color: colorScheme.onSurfaceVariant,
        ),
        title: Text(isIgnored ? 'Unblock user' : 'Block user'),
        trailing: isLoading || isChanging
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                Icons.chevron_right_rounded,
                color: colorScheme.onSurfaceVariant,
              ),
        enabled: !isLoading && !isChanging,
        onTap: isLoading || isChanging ? null : onPressed,
      ),
    );
  }
}

class _ProfileActionRow extends StatelessWidget {
  final UserVerificationStatusData? verificationStatus;
  final bool isOpeningDirectChat;
  final bool isStartingVerification;
  final VoidCallback onMessage;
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
    final isVerified =
        verificationStatus == UserVerificationStatusData.verified;

    return Row(
      children: [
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
              label: Text(isOpeningDirectChat ? 'Opening…' : 'Message'),
            ),
          ),
        ),
        const SizedBox(width: 12),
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
                    ? 'Starting…'
                    : isVerified
                    ? 'Verified'
                    : 'Verify',
              ),
            ),
          ),
        ),
      ],
    );
  }
}
