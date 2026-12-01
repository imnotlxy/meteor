import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/services/account_scope.dart';

/// Lists the accounts signed in on this device, switches between them and
/// adds new ones. An account that lost its session stays listed, for signing
/// in to it again or removing it.
///
/// Opens as a bottom sheet on compact windows and as a dialog on wide ones.
/// [showManageAccount] offers the running account's settings, which the
/// settings page itself leaves out, through [onManageAccount] when given so
/// that the caller decides where the settings open.
Future<void> showAccountSwitcher(
  BuildContext context, {
  bool showManageAccount = true,
  VoidCallback? onManageAccount,
}) async {
  unawaited(AccountsStore.instance.refresh());
  final drafts = context.account.drafts;
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final content = _AccountSwitcherContent(showManageAccount: showManageAccount);
  final choice = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint
      ? await showDialog<_AccountChoice>(
          context: context,
          builder: (context) => Dialog(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 24),
                child: content,
              ),
            ),
          ),
        )
      : await showModalBottomSheet<_AccountChoice>(
          context: context,
          showDragHandle: true,
          isScrollControlled: true,
          useSafeArea: true,
          builder: (context) => SingleChildScrollView(child: content),
        );

  switch (choice) {
    case null:
      return;
    case _ManageAccount() when onManageAccount != null:
      onManageAccount();
    case _ManageAccount():
      unawaited(
        navigator.push(
          MaterialPageRoute(builder: (context) => const SettingsPage()),
        ),
      );
    case _AddAccount():
      // The login page covers every composer, and may replace the account
      // once its login completes, at any time.
      await drafts.flushAll();
      unawaited(
        navigator.push(
          MaterialPageRoute(
            builder: (context) => const LoginPage(isAddingAccount: true),
          ),
        ),
      );
    case _SwitchTo(:final account):
      await _openAccount(account, drafts, navigator, messenger);
    case _RemoveAccount(:final account):
      await _confirmRemoval(account, navigator, messenger);
  }
}

/// Starts [account], or leads to the login it turns out to need. The account
/// that ran is back by then, or nothing runs and the login page shows.
Future<void> _openAccount(
  AccountSummary account,
  ComposerDraftRegistry? drafts,
  NavigatorState navigator,
  ScaffoldMessengerState messenger,
) async {
  if (account.needsSignIn) {
    await _signInAgain(account, drafts, navigator);
    return;
  }
  try {
    await switchToAccount(account.id, drafts: drafts);
  } on HubException catch (error) {
    if (error.code == HubErrorCode.needsSignIn) {
      await _signInAgain(account, drafts, navigator);
      return;
    }
    if (!messenger.mounted) {
      return;
    }
    showHubErrorSnackBarOn(
      messenger,
      AppLocalizations.of(messenger.context).accountsSwitchFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }
}

Future<void> _signInAgain(
  AccountSummary account,
  ComposerDraftRegistry? drafts,
  NavigatorState navigator,
) async {
  // The login may replace the running account once it completes, like
  // adding one.
  await drafts?.flushAll();
  if (!navigator.mounted) {
    return;
  }
  unawaited(
    navigator.push(
      MaterialPageRoute(
        builder: (context) => LoginPage(signInAgainTo: account),
      ),
    ),
  );
}

Future<void> _confirmRemoval(
  AccountSummary account,
  NavigatorState navigator,
  ScaffoldMessengerState messenger,
) async {
  final confirmed = await showDialog<bool>(
    context: navigator.context,
    builder: (context) => _RemoveAccountDialog(account: account),
  );
  if (confirmed != true) {
    return;
  }
  try {
    await removeAccount(account.id);
  } on HubException catch (error) {
    if (!messenger.mounted) {
      return;
    }
    showHubErrorSnackBarOn(
      messenger,
      AppLocalizations.of(messenger.context).accountsRemoveFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }
}

class _RemoveAccountDialog extends StatelessWidget {
  const _RemoveAccountDialog({required this.account});

  final AccountSummary account;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.accountsRemove),
      content: Text(l10n.accountsRemoveConfirmation(account.userId)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          child: Text(l10n.remove),
        ),
      ],
    );
  }
}

sealed class _AccountChoice {
  const _AccountChoice();
}

final class _ManageAccount extends _AccountChoice {
  const _ManageAccount();
}

final class _AddAccount extends _AccountChoice {
  const _AddAccount();
}

final class _SwitchTo extends _AccountChoice {
  const _SwitchTo(this.account);

  final AccountSummary account;
}

final class _RemoveAccount extends _AccountChoice {
  const _RemoveAccount(this.account);

  final AccountSummary account;
}

class _AccountSwitcherContent extends StatelessWidget {
  const _AccountSwitcherContent({required this.showManageAccount});

  final bool showManageAccount;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: ValueListenableBuilder<List<AccountSummary>>(
          valueListenable: AccountsStore.instance,
          builder: (context, accounts, _) {
            final active = AccountsStore.instance.active;
            final others = AccountsStore.instance.others;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                  child: Text(l10n.accountsTitle, style: textTheme.titleLarge),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: _ActiveAccountCard(
                    account: active,
                    showManageAccount: showManageAccount,
                  ),
                ),
                if (others.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 20, 24, 4),
                    child: Text(
                      l10n.accountsOtherAccounts,
                      style: textTheme.titleSmall?.copyWith(
                        color: colorScheme.primary,
                      ),
                    ),
                  ),
                  for (final account in others)
                    _AccountTile(
                      account: account,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 24,
                      ),
                      onTap: () =>
                          Navigator.of(context).pop(_SwitchTo(account)),
                      onRemove: () =>
                          Navigator.of(context).pop(_RemoveAccount(account)),
                    ),
                ] else
                  const SizedBox(height: 8),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Divider(indent: 24, endIndent: 24),
                ),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                  leading: SizedBox.square(
                    dimension: 40,
                    child: Icon(
                      Icons.person_add_alt_outlined,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  title: Text(l10n.accountsAddAccount),
                  onTap: () => Navigator.of(context).pop(const _AddAccount()),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _AccountTile extends StatelessWidget {
  const _AccountTile({
    required this.account,
    required this.onTap,
    required this.onRemove,
    this.contentPadding,
  });

  final AccountSummary account;
  final VoidCallback onTap;

  /// Offered while the account needs a new login.
  final VoidCallback onRemove;
  final EdgeInsetsGeometry? contentPadding;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final userId = Text(
      account.userId,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return ListTile(
      contentPadding: contentPadding,
      leading: AccountAvatar(account: account, radius: 20),
      title: Text(account.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: account.needsSignIn
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                userId,
                Text(
                  l10n.accountsNeedsSignIn,
                  style: TextStyle(color: colorScheme.error),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            )
          : userId,
      isThreeLine: account.needsSignIn,
      trailing: account.needsSignIn
          ? IconButton(
              tooltip: l10n.accountsRemove,
              icon: const Icon(Icons.delete_outline),
              onPressed: onRemove,
            )
          : account.unread.count > 0
          ? UnreadCountBadge(
              count: account.unread.count,
              mentionsCount: account.unread.mentionsCount,
            )
          : null,
      onTap: onTap,
    );
  }
}

/// The accounts still signed in while none runs, because none of them could
/// start, for the login page: signing in to one of them again is refused, so
/// this is the way back to them.
class SignedInAccountsList extends StatelessWidget {
  const SignedInAccountsList({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<AccountSummary>>(
      valueListenable: AccountsStore.instance,
      builder: (context, accounts, _) {
        if (accounts.isEmpty) {
          return const SizedBox.shrink();
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 32),
            Text(
              context.l10n.accountsSignedIn,
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
            const SizedBox(height: 4),
            for (final account in accounts)
              _AccountTile(
                account: account,
                contentPadding: EdgeInsets.zero,
                onTap: () => _openAccount(
                  account,
                  // The login page lists them too, where no session runs.
                  AccountScope.maybeOf(context)?.drafts,
                  Navigator.of(context),
                  ScaffoldMessenger.of(context),
                ),
                onRemove: () => _confirmRemoval(
                  account,
                  Navigator.of(context),
                  ScaffoldMessenger.of(context),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// The running account, with the fresher profile the account settings
/// loaded, if any, over what the account last recorded.
class _ActiveAccountCard extends StatelessWidget {
  const _ActiveAccountCard({
    required this.account,
    required this.showManageAccount,
  });

  final AccountSummary? account;
  final bool showManageAccount;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final account = this.account;
    final profile = context.account.accountInfo.profile;
    final name = profile?.displayName ?? account?.name;
    final userId = profile?.matrixId ?? account?.userId;

    // The lowest container stands out on the sheet and the dialog alike,
    // which use the low and high containers.
    return Card.filled(
      margin: EdgeInsets.zero,
      color: colorScheme.surfaceContainerLowest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (name == null)
                  const AvatarPlaceholder(radius: 28)
                else
                  Avatar(
                    name: name,
                    avatarUrl: profile?.avatarUrl ?? account?.avatarUrl,
                    radius: 28,
                  ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name ?? '',
                        style: textTheme.titleMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        userId ?? '',
                        style: textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Icon(Icons.check_circle, color: colorScheme.primary),
              ],
            ),
            if (showManageAccount) ...[
              const SizedBox(height: 16),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.of(context).pop(const _ManageAccount()),
                  icon: const Icon(Icons.manage_accounts_outlined),
                  label: Text(context.l10n.accountsManage),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// An account's avatar. The running account's comes from its homeserver; an
/// account that does not run can only show the copy it kept.
class AccountAvatar extends StatelessWidget {
  const AccountAvatar({required this.account, this.radius = 20, super.key});

  final AccountSummary account;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final fallback = Avatar(
      name: account.name,
      avatarUrl: account.isActive ? account.avatarUrl : null,
      radius: radius,
    );
    final avatarPath = account.avatarPath;
    if (account.isActive || avatarPath == null) {
      return fallback;
    }
    return ClipOval(
      child: Image.file(
        File(avatarPath),
        width: radius * 2,
        height: radius * 2,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) => fallback,
      ),
    );
  }
}

/// The running account's avatar as an app bar action, opening the account
/// switcher.
class AccountSwitcherButton extends StatefulWidget {
  /// Opens the running account's settings in place of the default full
  /// window route.
  final VoidCallback? onManageAccount;

  const AccountSwitcherButton({super.key, this.onManageAccount});

  @override
  State<AccountSwitcherButton> createState() => _AccountSwitcherButtonState();
}

class _AccountSwitcherButtonState extends State<AccountSwitcherButton>
    with AccountScoped {
  late AccountProfile? _profile = account.accountInfo.profile;

  @override
  void initState() {
    super.initState();
    unawaited(_loadProfile());
  }

  /// Fetching the profile also has the account record it for the switcher.
  Future<void> _loadProfile() async {
    final cached = await account.accountInfo.loadCached();
    if (mounted && cached != null) {
      setState(() => _profile = cached);
    }
    try {
      final fetched = await account.accountInfo.fetch();
      if (mounted && fetched != null) {
        setState(() => _profile = fetched);
      }
    } on HubException {
      // The cached profile stays.
    }
    unawaited(AccountsStore.instance.refresh());
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<AccountSummary>>(
      valueListenable: AccountsStore.instance,
      builder: (context, accounts, _) {
        final active = AccountsStore.instance.active;
        final profile = _profile;
        final name = profile?.displayName ?? active?.name;
        final avatar = name == null
            ? const AvatarPlaceholder(radius: 14)
            : Avatar(
                name: name,
                avatarUrl: profile?.avatarUrl ?? active?.avatarUrl,
                radius: 14,
              );
        final othersHaveUnread = accounts.any(
          (account) =>
              !account.isActive &&
              !account.needsSignIn &&
              account.unread.count > 0,
        );
        return IconButton(
          tooltip: othersHaveUnread
              ? context.l10n.accountsSwitchOthersUnread
              : context.l10n.accountsSwitch,
          onPressed: () => showAccountSwitcher(
            context,
            onManageAccount: widget.onManageAccount,
          ),
          icon: othersHaveUnread
              ? Badge(
                  key: const ValueKey('accountSwitcherUnreadDot'),
                  backgroundColor: Theme.of(context).colorScheme.primary,
                  child: avatar,
                )
              : avatar,
        );
      },
    );
  }
}
