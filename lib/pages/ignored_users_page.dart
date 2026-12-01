import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/ignored_users_model.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/services/account_scope.dart';

/// Lists account-wide ignored Matrix users and allows restoring them.
class IgnoredUsersPage extends StatefulWidget {
  const IgnoredUsersPage({super.key});

  @override
  State<IgnoredUsersPage> createState() => _IgnoredUsersPageState();
}

class _IgnoredUsersPageState extends State<IgnoredUsersPage>
    with AccountScoped {
  late final IgnoredUsersModel _model;

  @override
  void initState() {
    super.initState();
    _model = IgnoredUsersModel(hub, hubEvents)
      ..addListener(() => setState(() {}))
      ..onReport = _report;
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  void _report(IgnoredUsersReport report, HubException? error) {
    switch (report) {
      case IgnoredUsersReport.unblockFailed:
        showHubErrorSnackBar(
          context,
          context.l10n.ignoredUsersUnblockFailed,
          error!,
        );
      case IgnoredUsersReport.unblocked:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.ignoredUsersUnblocked)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.ignoredUsersTitle),
        actions: [
          IconButton(
            tooltip: context.l10n.ignoredUsersRefresh,
            onPressed: _model.userIds.isLoading ? null : _model.userIds.load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: LoadingTransition(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    final loaded = _model.userIds;
    if (loaded.isLoading) {
      return const DelayedProgressIndicator();
    }

    final error = loaded.error;
    if (error != null) {
      return StatusView.error(
        message: hubErrorMessage(
          context.l10n,
          context.l10n.ignoredUsersLoadFailed,
          error,
        ),
        onRetry: loaded.load,
      );
    }

    final userIds = loaded.value ?? const <String>[];
    if (userIds.isEmpty) {
      return StatusView(
        icon: Icons.person_off_outlined,
        title: context.l10n.ignoredUsersEmpty,
        message: context.l10n.ignoredUsersEmptyDescription,
      );
    }

    return ContentWidthPadding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      builder: (context, padding) => ListView.separated(
        padding: padding,
        itemCount: userIds.length,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (context, index) {
          final userId = userIds[index];
          final isPending = _model.unblocking.contains(userId);
          return ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text(userId),
            trailing: isPending
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : TextButton(
                    onPressed: () => _model.unblock(userId),
                    child: Text(context.l10n.ignoredUsersUnblock),
                  ),
          );
        },
      ),
    );
  }
}
