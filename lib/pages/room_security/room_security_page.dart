import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/pages/room_security/room_security_model.dart';
import 'package:meteor/pages/room_security/room_security_dialogs.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/settings_status.dart';
import 'package:meteor/widgets/menu_icon_button.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/services/account_scope.dart';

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

class _RoomSecurityPageState extends State<RoomSecurityPage>
    with AccountScoped {
  late final RoomSecurityModel _model;

  @override
  void initState() {
    super.initState();
    _model = RoomSecurityModel(hub, hubEvents, widget.roomId)
      ..addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  String? _errorOf(RoomSecurityGroup group) =>
      switch (_model.failureOf(group)) {
        final failure? => hubErrorCodeMessage(
          context.l10n,
          failure.action,
          failure.code,
        ),
        null => null,
      };

  Future<void> _changeJoinRule(
    RoomSecuritySettings settings,
    RoomJoinRule rule,
  ) async {
    if (_model.saving.contains(RoomSecurityGroup.access)) return;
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
    await _model.changeJoinRule(
      rule,
      allowedSpaceIds: allowedSpaceIds,
      failedAction: context.l10n.roomSecurityJoinRuleFailed,
    );
  }

  Future<void> _changeHistoryVisibility(
    RoomSecuritySettings settings,
    RoomHistoryVisibility visibility,
  ) async {
    if (visibility == settings.historyVisibility) {
      return;
    }
    await _model.changeHistoryVisibility(
      visibility,
      failedAction: context.l10n.roomSecurityHistoryFailed,
    );
  }

  Future<void> _enableEncryption() async {
    if (_model.saving.contains(RoomSecurityGroup.encryption)) return;
    final confirmed = await confirmEnableEncryption(context);
    if (!confirmed || !mounted) return;
    await _model.enableEncryption(
      failedAction: context.l10n.roomSecurityEncryptionFailed,
    );
  }

  Future<void> _setPublished(bool published) => _model.setPublished(
    published,
    failedAction: context.l10n.roomSecurityDirectoryFailed,
  );

  /// An address that could not become the main one is still listed, so
  /// making it the main address can be retried from its menu.
  Future<void> _addAddress(RoomSecuritySettings settings) async {
    final added = await showAddRoomAddressDialog(
      context,
      roomId: widget.roomId,
      serverName: settings.aliasServerName,
    );
    if (added == null || !mounted) return;
    _model.addressAdded(
      notMainAction: context.l10n.roomSecurityAddedNotMain(added.alias),
      mainAddressError: added.mainAddressError,
    );
  }

  Future<void> _makeMainAddress(String alias) => _model.makeMainAddress(
    alias,
    failedAction: context.l10n.roomSecurityMainAddressFailed,
  );

  Future<void> _removeAddress(String alias) => _model.removeAddress(
    alias,
    failedAction: context.l10n.roomSecurityRemoveAddressFailed(alias),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.roomSecurityTitle)),
      body: LoadingTransition(child: _buildBody()),
    );
  }

  Widget _buildBody() {
    final l10n = context.l10n;
    final settings = _model.settings.value;
    if (settings == null) {
      if (_model.settings.isLoading) return const DelayedProgressIndicator();
      return StatusView.error(
        message: switch (_model.settings.error) {
          final error? => hubErrorMessage(
            l10n,
            l10n.roomSecurityLoadFailed,
            error,
          ),
          null => l10n.roomSecurityLoadFailed,
        },
        onRetry: _model.settings.load,
      );
    }
    final permissions = settings.permissions;

    return RefreshIndicator(
      onRefresh: _model.settings.load,
      child: SettingsListView(
        children: [
          if (!permissions.canChangeAny)
            SettingsReadOnlyNotice(l10n.roomSecurityReadOnly),
          _JoinRuleGroup(
            settings: settings,
            selected: _model.pendingJoinRule ?? settings.joinRule,
            isSaving: _model.saving.contains(RoomSecurityGroup.access),
            error: _errorOf(RoomSecurityGroup.access),
            onChanged: permissions.canChangeJoinRule
                ? (rule) => unawaited(_changeJoinRule(settings, rule))
                : null,
          ),
          _HistoryVisibilityGroup(
            selected:
                _model.pendingHistoryVisibility ?? settings.historyVisibility,
            isSaving: _model.saving.contains(RoomSecurityGroup.history),
            error: _errorOf(RoomSecurityGroup.history),
            onChanged: permissions.canChangeHistoryVisibility
                ? (visibility) =>
                      unawaited(_changeHistoryVisibility(settings, visibility))
                : null,
          ),
          _EncryptionGroup(
            isEncrypted: settings.isEncrypted,
            isSaving: _model.saving.contains(RoomSecurityGroup.encryption),
            error: _errorOf(RoomSecurityGroup.encryption),
            onEnable: permissions.canEnableEncryption
                ? () => unawaited(_enableEncryption())
                : null,
          ),
          _DirectoryGroup(
            serverName: settings.aliasServerName,
            isPublished:
                _model.pendingPublished ?? settings.isPublishedInDirectory,
            isSaving: _model.saving.contains(RoomSecurityGroup.directory),
            error: _errorOf(RoomSecurityGroup.directory),
            onChanged: permissions.canChangeMainAddress
                ? (published) => unawaited(_setPublished(published))
                : null,
          ),
          _AddressesGroup(
            settings: settings,
            isSaving: _model.saving.contains(RoomSecurityGroup.addresses),
            error: _errorOf(RoomSecurityGroup.addresses),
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
            ? const SettingsSavingIndicator()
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
        if (error case final error?) SettingsGroupError(error),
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
                      ? const SettingsSavingIndicator()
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
        if (error case final error?) SettingsGroupError(error),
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
                ? const SettingsSavingIndicator()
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
        if (error case final error?) SettingsGroupError(error),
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
              ? const SettingsSavingIndicator()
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
        if (error case final error?) SettingsGroupError(error),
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
              ? const SettingsSavingIndicator()
              : const Icon(Icons.add_link),
          title: Text(l10n.roomSecurityAddAddress),
          enabled: !isSaving,
          onTap: onAdd,
        ),
        if (error case final error?) SettingsGroupError(error),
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
          : MenuIconButton(
              tooltip: l10n.roomSecurityAddressActions(alias),
              enabled: !isSaving,
              menuChildren: [
                if (onMakeMain != null)
                  MenuItemButton(
                    onPressed: () => onMakeMain(alias),
                    child: Text(l10n.roomSecurityMakeMainAddress),
                  ),
                if (onRemove != null)
                  MenuItemButton(
                    onPressed: () => onRemove(alias),
                    child: Text(l10n.remove),
                  ),
              ],
            ),
    );
  }
}
