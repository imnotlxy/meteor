import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/pages/room_security/room_security_dialogs.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/settings_group.dart';

/// A room's security and privacy settings: who can join, who can read its
/// history, encryption, publishing in the room directory and its addresses.
///
/// Each group is editable only when the user's power level allows sending
/// the state it changes; without any such permission only adding and
/// removing addresses, which the homeserver itself authorizes, remains. A change applies at once, shows the requested value while it is
/// being saved, and explains a failure under its group. The page reloads
/// whenever sync changes the room's state.
class RoomSecurityPage extends StatefulWidget {
  final String roomId;

  const RoomSecurityPage({super.key, required this.roomId});

  @override
  State<RoomSecurityPage> createState() => _RoomSecurityPageState();
}

enum _Group { access, history, encryption, directory, addresses }

class _RoomSecurityPageState extends State<RoomSecurityPage> {
  RoomSecuritySettings? _settings;
  HubException? _loadError;
  bool _isLoading = true;
  // Sync can start a reload while another is still running; only the latest
  // may show its result, or an older read could replace a newer one.
  int _latestRequest = 0;
  late final StreamSubscription<String> _stateChanges;

  final _saving = <_Group>{};
  final _errors = <_Group, String>{};
  RoomJoinRule? _pendingJoinRule;
  RoomHistoryVisibility? _pendingHistoryVisibility;
  bool? _pendingPublished;

  @override
  void initState() {
    super.initState();
    _stateChanges = HubEvents.roomDetailsChanged
        .where((roomId) => roomId == widget.roomId)
        .listen((_) => unawaited(_load()));
    _load();
  }

  @override
  void dispose() {
    unawaited(_stateChanges.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    final request = ++_latestRequest;
    setState(() => _isLoading = true);
    RoomSecuritySettings? settings;
    HubException? error;
    try {
      settings = await Hub.roomSecuritySettings(widget.roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted || request != _latestRequest) return;
    setState(() {
      _isLoading = false;
      _loadError = error;
      _settings = settings ?? _settings;
    });
  }

  /// Runs [change] for [group], reloading after it succeeds and explaining
  /// under the group why it failed. Resolves to whether it succeeded.
  Future<bool> _apply(
    _Group group,
    String failedAction,
    Future<void> Function() change,
  ) async {
    setState(() {
      _saving.add(group);
      _errors.remove(group);
    });
    HubException? error;
    try {
      await change();
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return false;
    if (error == null) await _load();
    if (!mounted) return false;
    setState(() {
      _saving.remove(group);
      if (error != null && error.code != HubErrorCode.sessionEnded) {
        _errors[group] = hubErrorMessage(context.l10n, failedAction, error);
      }
    });
    return error == null;
  }

  Future<void> _changeJoinRule(
    RoomSecuritySettings settings,
    RoomJoinRule rule,
  ) async {
    if (_saving.contains(_Group.access)) return;
    var allowedSpaceIds = const <String>[];
    if (rule == RoomJoinRule.restricted ||
        rule == RoomJoinRule.knockRestricted) {
      final chosen = await showSpaceChoiceDialog(
        context,
        spaces: settings.joinedSpaces,
        selected: settings.allowedSpaceIds,
      );
      if (chosen == null || !mounted) return;
      allowedSpaceIds = chosen;
    } else if (rule == settings.joinRule) {
      return;
    }
    setState(() => _pendingJoinRule = rule);
    await _apply(
      _Group.access,
      context.l10n.roomSecurityJoinRuleFailed,
      () => Hub.setRoomJoinRule(
        widget.roomId,
        rule,
        allowedSpaceIds: allowedSpaceIds,
      ),
    );
    if (mounted) setState(() => _pendingJoinRule = null);
  }

  Future<void> _changeHistoryVisibility(
    RoomSecuritySettings settings,
    RoomHistoryVisibility visibility,
  ) async {
    if (_saving.contains(_Group.history) ||
        visibility == settings.historyVisibility) {
      return;
    }
    setState(() => _pendingHistoryVisibility = visibility);
    await _apply(
      _Group.history,
      context.l10n.roomSecurityHistoryFailed,
      () => Hub.setRoomHistoryVisibility(widget.roomId, visibility),
    );
    if (mounted) setState(() => _pendingHistoryVisibility = null);
  }

  Future<void> _enableEncryption() async {
    if (_saving.contains(_Group.encryption)) return;
    final confirmed = await confirmEnableEncryption(context);
    if (!confirmed || !mounted) return;
    await _apply(
      _Group.encryption,
      context.l10n.roomSecurityEncryptionFailed,
      () => Hub.enableRoomEncryption(widget.roomId),
    );
  }

  Future<void> _setPublished(bool published) async {
    if (_saving.contains(_Group.directory)) return;
    setState(() => _pendingPublished = published);
    await _apply(
      _Group.directory,
      context.l10n.roomSecurityDirectoryFailed,
      () => Hub.setRoomDirectoryVisibility(widget.roomId, published: published),
    );
    if (mounted) setState(() => _pendingPublished = null);
  }

  /// An address that could not become the main one is still listed, so
  /// making it the main address can be retried from its menu.
  Future<void> _addAddress(RoomSecuritySettings settings) async {
    final added = await showAddRoomAddressDialog(
      context,
      roomId: widget.roomId,
      serverName: settings.aliasServerName,
    );
    if (added == null || !mounted) return;
    final l10n = context.l10n;
    setState(() {
      _errors.remove(_Group.addresses);
      if (added.mainAddressError case final code?
          when code != HubErrorCode.sessionEnded) {
        _errors[_Group.addresses] = hubErrorCodeMessage(
          l10n,
          l10n.roomSecurityAddedNotMain(added.alias),
          code,
        );
      }
    });
    unawaited(_load());
  }

  Future<void> _makeMainAddress(String alias) => _apply(
    _Group.addresses,
    context.l10n.roomSecurityMainAddressFailed,
    () => Hub.setRoomCanonicalAlias(widget.roomId, alias),
  );

  Future<void> _removeAddress(String alias) => _apply(
    _Group.addresses,
    context.l10n.roomSecurityRemoveAddressFailed(alias),
    () => Hub.removeRoomAlias(widget.roomId, alias),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.roomSecurityTitle)),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    final l10n = context.l10n;
    final settings = _settings;
    if (settings == null) {
      if (_isLoading) return const Center(child: CircularProgressIndicator());
      return _LoadFailure(
        message: switch (_loadError) {
          final error? => hubErrorMessage(
            l10n,
            l10n.roomSecurityLoadFailed,
            error,
          ),
          null => l10n.roomSecurityLoadFailed,
        },
        onRetry: _load,
      );
    }
    final permissions = settings.permissions;

    return RefreshIndicator(
      onRefresh: _load,
      child: SettingsListView(
        children: [
          if (!permissions.canChangeAny) const _ReadOnlyNotice(),
          _JoinRuleGroup(
            settings: settings,
            selected: _pendingJoinRule ?? settings.joinRule,
            isSaving: _saving.contains(_Group.access),
            error: _errors[_Group.access],
            onChanged: permissions.canChangeJoinRule
                ? (rule) => unawaited(_changeJoinRule(settings, rule))
                : null,
          ),
          _HistoryVisibilityGroup(
            selected: _pendingHistoryVisibility ?? settings.historyVisibility,
            isSaving: _saving.contains(_Group.history),
            error: _errors[_Group.history],
            onChanged: permissions.canChangeHistoryVisibility
                ? (visibility) =>
                      unawaited(_changeHistoryVisibility(settings, visibility))
                : null,
          ),
          _EncryptionGroup(
            isEncrypted: settings.isEncrypted,
            isSaving: _saving.contains(_Group.encryption),
            error: _errors[_Group.encryption],
            onEnable: permissions.canEnableEncryption
                ? () => unawaited(_enableEncryption())
                : null,
          ),
          _DirectoryGroup(
            serverName: settings.aliasServerName,
            isPublished: _pendingPublished ?? settings.isPublishedInDirectory,
            isSaving: _saving.contains(_Group.directory),
            error: _errors[_Group.directory],
            onChanged: permissions.canChangeMainAddress
                ? (published) => unawaited(_setPublished(published))
                : null,
          ),
          _AddressesGroup(
            settings: settings,
            isSaving: _saving.contains(_Group.addresses),
            error: _errors[_Group.addresses],
            onAdd: () => unawaited(_addAddress(settings)),
            onMakeMain: permissions.canChangeMainAddress
                ? (alias) => unawaited(_makeMainAddress(alias))
                : null,
            onRemove: (alias) => unawaited(_removeAddress(alias)),
          ),
        ],
      ),
    );
  }
}

class _ReadOnlyNotice extends StatelessWidget {
  const _ReadOnlyNotice();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: colorScheme.secondaryContainer,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20)),
        ),
        child: ListTile(
          leading: Icon(
            Icons.lock_person_outlined,
            color: colorScheme.onSecondaryContainer,
          ),
          title: Text(context.l10n.roomSecurityReadOnly),
          textColor: colorScheme.onSecondaryContainer,
        ),
      ),
    );
  }
}

/// A spinner in place of a row's icon while its group is being saved.
class _SavingIndicator extends StatelessWidget {
  const _SavingIndicator();

  @override
  Widget build(BuildContext context) {
    return const SizedBox.square(
      dimension: 20,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
  }
}

class _GroupError extends StatelessWidget {
  final String message;

  const _GroupError(this.message);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: InlineError(message),
    );
  }
}

class _JoinRuleGroup extends StatelessWidget {
  final RoomSecuritySettings settings;
  final RoomJoinRule selected;
  final bool isSaving;
  final String? error;

  /// `null` when the user may not change who can join.
  final ValueChanged<RoomJoinRule>? onChanged;

  const _JoinRuleGroup({
    required this.settings,
    required this.selected,
    required this.isSaving,
    required this.error,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onChanged = this.onChanged;
    final enabled = onChanged != null && !isSaving;
    // Requests to join are approved elsewhere, so the rules that let people
    // ask to join are only shown for a room that already uses them.
    final asksToJoin = settings.joinRule == RoomJoinRule.knock;
    final asksToJoinOrSpaces =
        settings.joinRule == RoomJoinRule.knockRestricted;
    final offersSpaces =
        settings.supportsRestricted ||
        settings.joinRule == RoomJoinRule.restricted;
    final choosesSpaces =
        selected == RoomJoinRule.restricted ||
        selected == RoomJoinRule.knockRestricted;

    Widget option(RoomJoinRule rule, String title, String subtitle) {
      return RadioListTile<RoomJoinRule>(
        value: rule,
        enabled: enabled,
        title: Text(title),
        subtitle: Text(subtitle),
        secondary: isSaving && rule == selected
            ? const _SavingIndicator()
            : null,
      );
    }

    return SettingsGroup(
      title: l10n.roomSecurityAccessTitle,
      children: [
        RadioGroup<RoomJoinRule>(
          groupValue: selected,
          onChanged: (rule) {
            if (rule != null && enabled) onChanged(rule);
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              option(
                RoomJoinRule.invite,
                l10n.roomSecurityJoinInvite,
                l10n.roomSecurityJoinInviteHelp,
              ),
              if (asksToJoin)
                option(
                  RoomJoinRule.knock,
                  l10n.roomSecurityJoinKnock,
                  l10n.roomSecurityJoinKnockHelp,
                ),
              if (asksToJoinOrSpaces)
                option(
                  RoomJoinRule.knockRestricted,
                  l10n.roomSecurityJoinKnockSpaces,
                  _knockSpacesSubtitle(context),
                ),
              if (offersSpaces)
                option(
                  RoomJoinRule.restricted,
                  l10n.roomSecurityJoinSpaces,
                  _spacesSubtitle(context),
                ),
              option(
                RoomJoinRule.public,
                l10n.roomSecurityJoinPublic,
                l10n.roomSecurityJoinPublicHelp,
              ),
            ],
          ),
        ),
        if (settings.joinRule == RoomJoinRule.other)
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: Text(l10n.roomSecurityJoinOther),
          ),
        if (choosesSpaces && onChanged != null)
          ListTile(
            leading: const Icon(Icons.workspaces_outline),
            title: Text(l10n.roomSecurityChooseSpaces),
            trailing: const Icon(Icons.chevron_right),
            enabled: enabled,
            onTap: () => onChanged(selected),
          ),
        if (error case final error?) _GroupError(error),
      ],
    );
  }

  String _spacesSubtitle(BuildContext context) {
    final l10n = context.l10n;
    final spaces = _allowedSpaceNames();
    if (settings.joinRule != RoomJoinRule.restricted || spaces == null) {
      return l10n.roomSecurityJoinSpacesHelp;
    }
    return l10n.roomSecurityJoinSpacesChosen(spaces);
  }

  String _knockSpacesSubtitle(BuildContext context) {
    final l10n = context.l10n;
    return switch (_allowedSpaceNames()) {
      final spaces? => l10n.roomSecurityJoinKnockSpacesChosen(spaces),
      null => l10n.roomSecurityJoinKnockSpacesHelp,
    };
  }

  /// The spaces the room lets in, by name where the user is in them.
  String? _allowedSpaceNames() {
    if (settings.allowedSpaceIds.isEmpty) return null;
    final names = {
      for (final space in settings.joinedSpaces) space.roomId: space.name,
    };
    return settings.allowedSpaceIds.map((id) => names[id] ?? id).join(', ');
  }
}

class _HistoryVisibilityGroup extends StatelessWidget {
  final RoomHistoryVisibility selected;
  final bool isSaving;
  final String? error;

  /// `null` when the user may not change who can read the history.
  final ValueChanged<RoomHistoryVisibility>? onChanged;

  const _HistoryVisibilityGroup({
    required this.selected,
    required this.isSaving,
    required this.error,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onChanged = this.onChanged;
    final enabled = onChanged != null && !isSaving;

    return SettingsGroup(
      title: l10n.roomSecurityHistoryTitle,
      children: [
        RadioGroup<RoomHistoryVisibility>(
          groupValue: selected,
          onChanged: (visibility) {
            if (visibility != null && enabled) onChanged(visibility);
          },
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final visibility in const [
                RoomHistoryVisibility.shared,
                RoomHistoryVisibility.invited,
                RoomHistoryVisibility.joined,
                RoomHistoryVisibility.worldReadable,
              ])
                RadioListTile<RoomHistoryVisibility>(
                  value: visibility,
                  enabled: enabled,
                  title: Text(_label(context, visibility)),
                  secondary: isSaving && visibility == selected
                      ? const _SavingIndicator()
                      : null,
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: Text(
            l10n.roomSecurityHistoryHelp,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        if (error case final error?) _GroupError(error),
      ],
    );
  }

  String _label(BuildContext context, RoomHistoryVisibility visibility) {
    final l10n = context.l10n;
    return switch (visibility) {
      RoomHistoryVisibility.shared => l10n.roomSecurityHistoryShared,
      RoomHistoryVisibility.invited => l10n.roomSecurityHistoryInvited,
      RoomHistoryVisibility.joined => l10n.roomSecurityHistoryJoined,
      RoomHistoryVisibility.worldReadable =>
        l10n.roomSecurityHistoryWorldReadable,
    };
  }
}

class _EncryptionGroup extends StatelessWidget {
  /// `null` while it is not confirmed.
  final bool? isEncrypted;
  final bool isSaving;
  final String? error;

  /// `null` when the user may not enable encryption.
  final VoidCallback? onEnable;

  const _EncryptionGroup({
    required this.isEncrypted,
    required this.isSaving,
    required this.error,
    required this.onEnable,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isEncrypted = this.isEncrypted;
    final onEnable = this.onEnable;

    return SettingsGroup(
      title: l10n.roomSecurityEncryptionTitle,
      children: [
        if (isEncrypted == null)
          ListTile(
            leading: const Icon(Icons.hourglass_empty),
            title: Text(l10n.roomSecurityEncryptionUnknown),
            subtitle: Text(l10n.roomSecurityEncryptionUnknownHelp),
          )
        else if (isEncrypted)
          ListTile(
            leading: Icon(
              Icons.lock_outline,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(l10n.roomSecurityEncryptionOn),
            subtitle: Text(l10n.roomSecurityEncryptionOnHelp),
          )
        else
          SwitchListTile(
            secondary: isSaving
                ? const _SavingIndicator()
                : const Icon(Icons.lock_open_outlined),
            title: Text(l10n.roomSecurityEncryptionEnable),
            subtitle: Text(l10n.roomSecurityEncryptionEnableHelp),
            value: isSaving,
            onChanged: onEnable == null || isSaving
                ? null
                : (enable) {
                    if (enable) onEnable();
                  },
          ),
        if (error case final error?) _GroupError(error),
      ],
    );
  }
}

class _DirectoryGroup extends StatelessWidget {
  final String serverName;

  /// `null` when the homeserver could not be asked.
  final bool? isPublished;
  final bool isSaving;
  final String? error;

  /// `null` when the user may not change the listing.
  final ValueChanged<bool>? onChanged;

  const _DirectoryGroup({
    required this.serverName,
    required this.isPublished,
    required this.isSaving,
    required this.error,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isPublished = this.isPublished;
    final onChanged = this.onChanged;

    return SettingsGroup(
      title: l10n.roomSecurityDirectoryTitle,
      children: [
        SwitchListTile(
          secondary: isSaving
              ? const _SavingIndicator()
              : const Icon(Icons.travel_explore_outlined),
          title: Text(l10n.roomSecurityDirectoryPublish),
          subtitle: Text(
            isPublished == null
                ? l10n.roomSecurityDirectoryUnknown
                : l10n.roomSecurityDirectoryPublishHelp(serverName),
          ),
          value: isPublished ?? false,
          onChanged: isPublished == null || onChanged == null || isSaving
              ? null
              : onChanged,
        ),
        if (error case final error?) _GroupError(error),
      ],
    );
  }
}

class _AddressesGroup extends StatelessWidget {
  final RoomSecuritySettings settings;
  final bool isSaving;
  final String? error;

  final VoidCallback onAdd;

  /// `null` when the user may not change the main address.
  final ValueChanged<String>? onMakeMain;
  final ValueChanged<String> onRemove;

  const _AddressesGroup({
    required this.settings,
    required this.isSaving,
    required this.error,
    required this.onAdd,
    required this.onMakeMain,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final addresses = settings.addresses;
    final localAliases = settings.localAliases;
    final canChangeMainAddress = onMakeMain != null;

    return SettingsGroup(
      title: l10n.roomSecurityAddressesTitle,
      children: [
        for (final alias in addresses)
          _AddressTile(
            alias: alias,
            isMain: alias == settings.canonicalAlias,
            isSaving: isSaving,
            onMakeMain: onMakeMain,
            onRemove: _canRemove(alias, canChangeMainAddress) ? onRemove : null,
          ),
        if (addresses.isEmpty)
          ListTile(
            leading: const Icon(Icons.link_off),
            title: Text(l10n.roomSecurityAddressesEmpty),
          ),
        if (localAliases == null)
          ListTile(
            leading: const Icon(Icons.cloud_off_outlined),
            title: Text(
              l10n.roomSecurityAddressesUnknown(settings.aliasServerName),
            ),
          ),
        ListTile(
          leading: isSaving
              ? const _SavingIndicator()
              : const Icon(Icons.add_link),
          title: Text(l10n.roomSecurityAddAddress),
          enabled: !isSaving,
          onTap: onAdd,
        ),
        if (error case final error?) _GroupError(error),
      ],
    );
  }

  /// Only the user's own homeserver can delete an address it holds. One the
  /// room names as its main or alternative address must first be dropped
  /// from there, which needs the power to set the main address; any other
  /// the homeserver lets its creator delete.
  bool _canRemove(String alias, bool canChangeMainAddress) {
    if (!(settings.localAliases?.contains(alias) ?? false)) return false;
    final isNamedByRoom =
        alias == settings.canonicalAlias || settings.altAliases.contains(alias);
    return canChangeMainAddress || !isNamedByRoom;
  }
}

enum _AddressAction { makeMain, remove }

class _AddressTile extends StatelessWidget {
  final String alias;
  final bool isMain;
  final bool isSaving;
  final ValueChanged<String>? onMakeMain;
  final ValueChanged<String>? onRemove;

  const _AddressTile({
    required this.alias,
    required this.isMain,
    required this.isSaving,
    required this.onMakeMain,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onMakeMain = isMain ? null : this.onMakeMain;
    final onRemove = this.onRemove;

    return ListTile(
      leading: Icon(isMain ? Icons.star_outline : Icons.tag),
      title: SelectableText(alias, maxLines: 1),
      subtitle: isMain ? Text(l10n.roomSecurityMainAddress) : null,
      trailing: onMakeMain == null && onRemove == null
          ? null
          : PopupMenuButton<_AddressAction>(
              tooltip: l10n.roomSecurityAddressActions(alias),
              enabled: !isSaving,
              onSelected: (action) => switch (action) {
                _AddressAction.makeMain => onMakeMain?.call(alias),
                _AddressAction.remove => onRemove?.call(alias),
              },
              itemBuilder: (context) => [
                if (onMakeMain != null)
                  PopupMenuItem(
                    value: _AddressAction.makeMain,
                    child: Text(l10n.roomSecurityMakeMainAddress),
                  ),
                if (onRemove != null)
                  PopupMenuItem(
                    value: _AddressAction.remove,
                    child: Text(l10n.remove),
                  ),
              ],
            ),
    );
  }
}

class _LoadFailure extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _LoadFailure({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: Text(context.l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}
