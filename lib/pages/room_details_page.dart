import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/room_media_page.dart';
import 'package:meteor/pages/edit_room_profile_dialog.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/pages/knock_requests/knock_requests_controller.dart';
import 'package:meteor/pages/knock_requests/knock_requests_page.dart';
import 'package:meteor/pages/room_members_page.dart';
import 'package:meteor/pages/room_roles/room_roles_page.dart';
import 'package:meteor/pages/room_security/room_security_page.dart';
import 'package:meteor/pages/room_upgrade_dialog.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/own_membership.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/report_room_dialog.dart';
import 'package:meteor/widgets/room_notification_mode_dialog.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Hub page for a single room: shows room metadata, which users whose power
/// level allows it can edit, per-room personal settings such as the user's
/// nickname, and links to secondary pages (members, media, ...). It reloads
/// whenever sync changes the room's state.
class RoomDetailsPage extends StatefulWidget {
  final String roomId;
  final String roomName;

  /// Leaves the room once the user reported it and chose to leave too;
  /// without it the report dialog does not offer leaving.
  final LeaveRoomCallback? onLeaveRoom;

  const RoomDetailsPage({
    super.key,
    required this.roomId,
    required this.roomName,
    this.onLeaveRoom,
  });

  @override
  State<RoomDetailsPage> createState() => _RoomDetailsPageState();
}

class _RoomDetailsPageState extends State<RoomDetailsPage> with AccountScoped {
  RoomDetails? _details;
  HubException? _error;
  bool _isLoading = true;
  bool _isSavingNickname = false;
  HubException? _nicknameSaveError;
  // Sync can start a reload while another is still running; only the latest
  // may show its result, or an older read could replace a newer one.
  int _latestDetailsRequest = 0;
  late final StreamSubscription<RoomNotificationMode> _notificationModeUpdates;
  late final StreamSubscription<String> _stateChanges;
  late final KnockRequestsController _knockRequests;
  late final OwnMembershipNotifier _ownMembership;

  /// Names the other member of a direct chat.
  late final RoomMemberProfileStore _memberProfiles;

  @override
  void initState() {
    super.initState();
    _notificationModeUpdates = roomNotificationModeUpdates(
      hubEvents,
      widget.roomId,
    ).listen(_showNotificationMode);
    _stateChanges = hubEvents.roomDetailsChanged
        .where((roomId) => roomId == widget.roomId)
        .listen((_) => unawaited(_requestDetails()));
    _knockRequests = KnockRequestsController(
      widget.roomId,
      source: KnockRequestsSource.of(hub),
    );
    _ownMembership = OwnMembershipNotifier(widget.roomId, account: hub);
    _memberProfiles = RoomMemberProfileStore.acquire(account, widget.roomId);
    _requestDetails();
  }

  @override
  void dispose() {
    unawaited(_notificationModeUpdates.cancel());
    unawaited(_stateChanges.cancel());
    _knockRequests.dispose();
    _ownMembership.dispose();
    _memberProfiles.release();
    super.dispose();
  }

  void _showNotificationMode(RoomNotificationMode mode) {
    final details = _details;
    if (details == null || details.notificationMode == mode) return;
    setState(() => _details = details.withNotificationMode(mode));
  }

  Future<void> _requestDetails() async {
    final request = ++_latestDetailsRequest;
    setState(() {
      _isLoading = true;
      _error = null;
    });
    RoomDetails? details;
    HubException? error;
    try {
      details = await hub.roomDetails(widget.roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted ||
        request != _latestDetailsRequest ||
        (error?.isSessionEnd ?? false)) {
      return;
    }
    setState(() {
      _isLoading = false;
      _error = error;
      _details = details ?? _details;
    });
    if (details?.directPartner case final partner?) {
      _memberProfiles.request([partner.userId]);
    }
  }

  Future<void> _saveNickname(String? nickname) async {
    setState(() {
      _isSavingNickname = true;
      _nicknameSaveError = null;
    });
    HubException? error;
    try {
      await hub.setMyRoomNickname(widget.roomId, nickname);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted || (error?.isSessionEnd ?? false)) return;
    setState(() {
      _isSavingNickname = false;
      _nicknameSaveError = error;
    });
    if (error != null) {
      return;
    }
    await _requestDetails();
  }

  Future<void> _editRoomProfile(RoomDetails details) async {
    await showEditRoomProfileDialog(context, details);
    // Even a partly failed edit may have changed something.
    if (mounted) unawaited(_requestDetails());
  }

  Future<void> _chooseNotificationMode(RoomDetails details) async {
    final saved = await showRoomNotificationModeDialog(
      context,
      roomId: widget.roomId,
      currentMode: details.notificationMode,
    );
    if (mounted && saved != null) _showNotificationMode(saved);
  }

  Future<void> _openMembers() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            RoomMembersPage(roomId: widget.roomId, roomName: widget.roomName),
      ),
    );
    if (mounted) unawaited(_requestDetails());
  }

  void _openDirectPartnerProfile(DirectPartner partner) {
    final userId = partner.userId;
    final profile = _memberProfiles[userId];
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => UserProfilePage(
            userId: userId,
            displayName: profile?.displayName ?? userId,
            avatarUrl: profile?.avatarUrl,
            sourceRoomId: widget.roomId,
            fromDirectChat: partner.isPresent,
          ),
        ),
      ),
    );
  }

  void _openMedia() {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => RoomMediaGridPage(roomId: widget.roomId),
        ),
      ),
    );
  }

  void _openKnockRequests() {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => KnockRequestsPage(roomId: widget.roomId),
        ),
      ),
    );
  }

  Future<void> _openSecurity() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => RoomSecurityPage(roomId: widget.roomId),
      ),
    );
    if (mounted) unawaited(_requestDetails());
  }

  Future<void> _openRoles() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => RoomRolesPage(roomId: widget.roomId),
      ),
    );
    if (mounted) unawaited(_requestDetails());
  }

  Future<void> _upgradeRoom(RoomUpgradeOffer offer) async {
    final replacementRoomId = await showRoomUpgradeDialog(
      context,
      roomId: widget.roomId,
      offer: offer,
    );
    if (!mounted || replacementRoomId == null) return;
    Navigator.of(context).pop();
    MatrixLinkRouter.instance.open(MatrixRoomLink(replacementRoomId));
  }

  Future<void> _openInviteUsers() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            InviteUsersPage(roomId: widget.roomId, roomName: widget.roomName),
      ),
    );
    if (mounted) unawaited(_requestDetails());
  }

  Future<void> _reportRoom() async {
    // Read when asked, as the user may have left elsewhere since opening.
    final onLeaveRoom = _ownMembership.allowsTakingPart
        ? widget.onLeaveRoom
        : null;
    final outcome = await reportRoom(
      context,
      roomId: widget.roomId,
      roomName: widget.roomName,
      offerLeave: onLeaveRoom != null,
    );
    if (!mounted || outcome == null || !outcome.leave) return;
    Navigator.of(context).pop();
    onLeaveRoom?.call(confirmed: true);
  }

  Future<void> _copyRoomLink() async {
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    try {
      final target = await hub.roomPermalink(widget.roomId);
      final link = MatrixRoomLink.toRoom(target).toMatrixToUrl();
      await Clipboard.setData(ClipboardData(text: link));
      messenger.showSnackBar(SnackBar(content: Text(l10n.permalinkCopied)));
    } on HubException catch (error) {
      showHubErrorSnackBarOn(
        messenger,
        l10n.permalinkCopyFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.roomDetailsTitle)),
      body: LoadingTransition(child: _buildBody()),
    );
  }

  Widget _buildBody() {
    final l10n = context.l10n;
    final details = _details;
    if (details == null) {
      if (_isLoading) {
        return const DelayedProgressIndicator();
      }
      return StatusView.error(
        message: switch (_error) {
          final error? => hubErrorMessage(
            l10n,
            l10n.roomDetailsLoadFailed,
            error,
          ),
          null => l10n.roomDetailsLoadFailed,
        },
        onRetry: _requestDetails,
      );
    }

    return RefreshIndicator(
      onRefresh: _requestDetails,
      child: SettingsListView(
        children: [
          _RoomDetailsHero(
            details: details,
            onEdit: details.profilePermissions.canEditAny
                ? () => unawaited(_editRoomProfile(details))
                : null,
          ),
          if (details.directPartner case final partner?)
            SettingsGroup(
              title: l10n.roomDetailsDirectUserSection,
              children: [
                _DirectUserTile(
                  roomId: widget.roomId,
                  userId: partner.userId,
                  profiles: _memberProfiles,
                  onTap: () => _openDirectPartnerProfile(partner),
                ),
              ],
            ),
          SettingsGroup(
            title: l10n.roomDetailsYouInThisRoom,
            children: [
              _MyNicknameField(
                details: details,
                isSaving: _isSavingNickname,
                saveError: _nicknameSaveError,
                onSave: (nickname) => unawaited(_saveNickname(nickname)),
              ),
              _NavigationTile(
                icon: roomNotificationModeIcon(details.notificationMode),
                title: l10n.roomNotificationModeTitle,
                subtitle: roomNotificationModeLabel(
                  l10n,
                  details.notificationMode,
                ),
                onTap: () => unawaited(_chooseNotificationMode(details)),
              ),
            ],
          ),
          SettingsGroup(
            title: l10n.roomDetailsRoomSection,
            children: [
              _NavigationTile(
                icon: Icons.group_outlined,
                title: l10n.roomDetailsMembers,
                subtitle: l10n.roomDetailsMemberCount(
                  details.joinedMembersCount,
                ),
                onTap: _openMembers,
              ),
              ListenableBuilder(
                listenable: _knockRequests,
                builder: (context, _) {
                  final count = _knockRequests.requests.length;
                  if (count == 0) {
                    return const SizedBox.shrink();
                  }
                  return _NavigationTile(
                    icon: Icons.person_search_outlined,
                    title: l10n.knockRequestsTitle,
                    subtitle: l10n.knockRequestsPendingCount(count),
                    onTap: _openKnockRequests,
                  );
                },
              ),
              _NavigationTile(
                icon: Icons.photo_library_outlined,
                title: l10n.roomDetailsMedia,
                onTap: _openMedia,
              ),
              _NavigationTile(
                icon: Icons.shield_outlined,
                title: l10n.roomDetailsSecurity,
                onTap: _openSecurity,
              ),
              _NavigationTile(
                icon: Icons.admin_panel_settings_outlined,
                title: l10n.roomDetailsRoles,
                onTap: _openRoles,
              ),
              if (details.upgrade case final upgrade?)
                _NavigationTile(
                  icon: Icons.upgrade,
                  title: l10n.roomDetailsUpgrade,
                  subtitle: l10n.roomDetailsUpgradeSubtitle(
                    upgrade.targetVersion,
                  ),
                  onTap: () => unawaited(_upgradeRoom(upgrade)),
                ),
              _NavigationTile(
                icon: Icons.person_add_alt_1_outlined,
                title: l10n.roomDetailsInviteUsers,
                onTap: _openInviteUsers,
              ),
              ListTile(
                leading: const Icon(Icons.link_rounded),
                title: Text(l10n.roomDetailsCopyLink),
                onTap: () => unawaited(_copyRoomLink()),
              ),
            ],
          ),
          SettingsGroup(
            children: [_ReportRoomTile(onTap: () => unawaited(_reportRoom()))],
          ),
        ],
      ),
    );
  }
}

class _RoomDetailsHero extends StatelessWidget {
  final RoomDetails details;

  /// `null` when the user may not change any of the room's profile.
  final VoidCallback? onEdit;

  const _RoomDetailsHero({required this.details, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final topic = details.topic?.trim();

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        gradient: LinearGradient(
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
          colors: [
            colorScheme.primaryContainer,
            colorScheme.secondaryContainer.withValues(alpha: 0.78),
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.surface.withValues(alpha: 0.68),
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Avatar(
                      roomId: details.id,
                      name: details.name,
                      avatarUrl: details.avatarUrl,
                      radius: 30,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        details.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleLarge?.copyWith(
                          color: colorScheme.onPrimaryContainer,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        details.canonicalAlias ?? details.id,
                        maxLines: 1,
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onPrimaryContainer.withValues(
                            alpha: 0.76,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (onEdit case final onEdit?) ...[
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: context.l10n.roomProfileEdit,
                    onPressed: onEdit,
                    style: IconButton.styleFrom(
                      backgroundColor: colorScheme.surface.withValues(
                        alpha: 0.68,
                      ),
                      foregroundColor: colorScheme.onPrimaryContainer,
                    ),
                    icon: const Icon(Icons.edit_outlined),
                  ),
                ],
              ],
            ),
            if (topic != null && topic.isNotEmpty) ...[
              const SizedBox(height: 14),
              Text(
                topic,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _HeroChip(
                  icon: Icons.people_outline,
                  label: details.joinedMembersCount.toString(),
                ),
                if (details.isEncrypted)
                  _HeroChip(
                    icon: Icons.lock_outline,
                    label: context.l10n.roomDetailsEncrypted,
                  ),
                if (details.isDirect)
                  _HeroChip(
                    icon: Icons.person_outline,
                    label: context.l10n.roomDetailsDirectChat,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _HeroChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _HeroChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: colorScheme.primary),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: colorScheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Inline editor for the user's per-room nickname. Typing reveals a save
/// action; an existing nickname can be cleared in place.
class _MyNicknameField extends StatefulWidget {
  final RoomDetails details;
  final bool isSaving;
  final HubException? saveError;
  final ValueChanged<String?> onSave;

  const _MyNicknameField({
    required this.details,
    required this.isSaving,
    required this.saveError,
    required this.onSave,
  });

  @override
  State<_MyNicknameField> createState() => _MyNicknameFieldState();
}

class _MyNicknameFieldState extends State<_MyNicknameField> {
  late final TextEditingController _controller = TextEditingController(
    text: _savedNickname ?? '',
  );

  String? get _savedNickname => widget.details.hasCustomRoomNickname
      ? widget.details.myRoomNickname
      : null;

  String? get _enteredNickname => _controller.text.trimmedOrNull;

  bool get _hasChanges => _enteredNickname != _savedNickname;

  @override
  void didUpdateWidget(covariant _MyNicknameField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.details.myRoomNickname != widget.details.myRoomNickname) {
      _controller.text = _savedNickname ?? '';
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_hasChanges && !widget.isSaving) widget.onSave(_enteredNickname);
  }

  void _clear() {
    _controller.clear();
    if (_savedNickname != null) {
      widget.onSave(null);
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final fallbackName = widget.details.myGlobalDisplayName;
    final l10n = context.l10n;
    final saveError = widget.saveError;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.badge_outlined, color: colorScheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  l10n.roomDetailsMyNickname,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          FocusReturn(
            busy: widget.isSaving,
            child: TextField(
              controller: _controller,
              enabled: !widget.isSaving,
              textInputAction: TextInputAction.done,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                isDense: true,
                hintText: fallbackName ?? l10n.roomDetailsNicknameHint,
                suffixIcon: _buildSuffix(),
                errorText: saveError == null
                    ? null
                    : hubErrorMessage(
                        l10n,
                        l10n.roomDetailsNicknameSaveFailed,
                        saveError,
                      ),
                errorMaxLines: 3,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.roomDetailsNicknameHelp,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget? _buildSuffix() {
    if (widget.isSaving) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_hasChanges) {
      return IconButton(
        tooltip: context.l10n.save,
        icon: const Icon(Icons.check),
        onPressed: _submit,
      );
    }
    if (_controller.text.isNotEmpty) {
      return IconButton(
        tooltip: context.l10n.roomDetailsClearNickname,
        icon: const Icon(Icons.close),
        onPressed: _clear,
      );
    }
    return null;
  }
}

/// The other member of a direct chat, leading to their profile.
class _DirectUserTile extends StatelessWidget {
  final String roomId;
  final String userId;
  final RoomMemberProfileStore profiles;
  final VoidCallback onTap;

  const _DirectUserTile({
    required this.roomId,
    required this.userId,
    required this.profiles,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: profiles,
      builder: (context, _) {
        final profile = profiles[userId];
        final name = profile?.displayName ?? userId;

        return ListTile(
          leading: Avatar(
            roomId: roomId,
            name: name,
            avatarUrl: profile?.avatarUrl,
            presenceUserId: userId,
            radius: 20,
          ),
          title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: name == userId
              ? null
              : Text(userId, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.chevron_right),
          onTap: onTap,
        );
      },
    );
  }
}

class _NavigationTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;

  const _NavigationTile({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;

    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _ReportRoomTile extends StatelessWidget {
  final VoidCallback onTap;

  const _ReportRoomTile({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListTile(
      leading: Icon(Icons.flag_outlined, color: colorScheme.error),
      title: Text(context.l10n.roomReport),
      textColor: colorScheme.error,
      onTap: onTap,
    );
  }
}
