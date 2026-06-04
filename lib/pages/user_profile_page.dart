import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  bool _isOpeningDirectChat = false;

  String get _profileName {
    final name = widget.displayName.trim();
    return name.isEmpty ? widget.userId : name;
  }

  @override
  void initState() {
    super.initState();
    _createDirectChatSubscription = CreateDirectChatResponse.rustSignalStream
        .listen(_handleCreateDirectChatResponse);
  }

  @override
  void dispose() {
    _createDirectChatSubscription.cancel();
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

  void _openDirectChat() {
    if (_isOpeningDirectChat) {
      return;
    }

    setState(() {
      _isOpeningDirectChat = true;
    });
    CreateDirectChatRequest(userId: widget.userId).sendSignalToRust();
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
        backgroundColor: colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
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
                  ),
                  const SizedBox(height: 18),
                  _ProfileActionRow(
                    isOpeningDirectChat: _isOpeningDirectChat,
                    onMessage: _openDirectChat,
                    onCall: () => _showUnavailableAction('Call'),
                  ),
                  const SizedBox(height: 18),
                  _MatrixIdInfoCard(matrixId: widget.userId),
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

  const _ProfileHero({
    required this.name,
    required this.matrixId,
    required this.avatarUrl,
    required this.sourceRoomId,
    required this.onCopyMatrixId,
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

class _ProfileActionRow extends StatelessWidget {
  final bool isOpeningDirectChat;
  final VoidCallback onMessage;
  final VoidCallback onCall;

  const _ProfileActionRow({
    required this.isOpeningDirectChat,
    required this.onMessage,
    required this.onCall,
  });

  @override
  Widget build(BuildContext context) {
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
              onPressed: onCall,
              icon: const Icon(Icons.call_rounded),
              label: const Text('Call'),
            ),
          ),
        ),
      ],
    );
  }
}

class _MatrixIdInfoCard extends StatelessWidget {
  final String matrixId;

  const _MatrixIdInfoCard({required this.matrixId});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.52),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Icon(
                  Icons.alternate_email_rounded,
                  color: colorScheme.onSecondaryContainer,
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Matrix ID',
                    style: textTheme.labelLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    matrixId,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
