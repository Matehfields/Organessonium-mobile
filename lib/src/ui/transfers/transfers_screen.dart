import 'package:flutter/material.dart';

import '../../state/app_scope.dart';
import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/organessonium_file.dart';
import '../../models/transfer_task.dart';
import '../../services/preview_diagnostics.dart';
import '../../services/preview_service.dart';
import '../../state/app_state.dart';
import '../preview/preview_screen.dart';
import '../widgets/empty_state.dart';
import '../widgets/transfer_activity_tile.dart';

class _TransfersHeader extends StatelessWidget {
  const _TransfersHeader({
    required this.hasInterrupted,
    required this.hasActiveTransfers,
    required this.onCancelAll,
    required this.onClearHistory,
  });

  final bool hasInterrupted;
  final bool hasActiveTransfers;
  final VoidCallback onCancelAll;
  final VoidCallback onClearHistory;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (hasInterrupted) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.info_outline,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(child: Text(strings.interruptedTransfers)),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 4,
          children: [
            if (hasActiveTransfers)
              TextButton(
                key: const ValueKey('cancel-all-transfers'),
                onPressed: onCancelAll,
                child: Text(strings.cancelAllTransfers),
              ),
            TextButton(
              key: const ValueKey('clear-transfer-history'),
              onPressed: onClearHistory,
              child: Text(strings.clearTransferHistory),
            ),
          ],
        ),
      ],
    );
  }
}

class TransfersScreen extends StatefulWidget {
  const TransfersScreen({super.key});

  @override
  State<TransfersScreen> createState() => _TransfersScreenState();
}

class _TransfersScreenState extends State<TransfersScreen>
    with AutomaticKeepAliveClientMixin<TransfersScreen> {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.transfers);
    final state = AppScope.watch(context, AppAspect.transfers);
    final strings = AppStrings.of(context);
    final transfers = state.transfers;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920),
        child: LayoutBuilder(
          builder: (context, constraints) => CustomScrollView(
            key: const ValueKey('transfers-scroll-view'),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                sliver: SliverToBoxAdapter(
                  child: _TransfersHeader(
                    hasInterrupted: state.hasInterruptedTransfers,
                    hasActiveTransfers: transfers.any(
                      (task) =>
                          (task.direction == TransferDirection.upload ||
                              task.direction == TransferDirection.download) &&
                          (task.status == TransferStatus.active ||
                              task.status == TransferStatus.queued),
                    ),
                    onCancelAll: () => _confirmCancelAll(context, state),
                    onClearHistory: () => _clearHistory(context, state),
                  ),
                ),
              ),
              if (transfers.isEmpty)
                SliverFillRemaining(
                  child: IllustratedEmptyState(
                    assetName: 'assets/images/empty_transfers.png',
                    title: strings.noTransfers,
                    message: strings.noTransfersMessage,
                    illustrationCenterOffset: -29,
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                  sliver: SliverGrid(
                    gridDelegate: transferActivityGridDelegate(
                      context,
                      constraints.maxWidth,
                    ),
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final task = transfers[index];
                      final canPreview = _canPreview(task);
                      final previewKind = canPreview
                          ? PreviewService().kindFor(task.resultFile!)
                          : PreviewKind.unsupported;
                      final sourceCardId =
                          previewKind == PreviewKind.image ||
                              previewKind == PreviewKind.video
                          ? task.id
                          : null;
                      return TransferActivityTile(
                        key: ValueKey(task.id),
                        task: task,
                        sourceCardId: sourceCardId,
                        onResume: state.canResumeTransfer(task.id)
                            ? () => _resume(context, state, task.id)
                            : null,
                        onCancel:
                            (task.status == TransferStatus.active ||
                                    task.status == TransferStatus.queued) &&
                                (task.direction == TransferDirection.upload ||
                                    task.direction ==
                                        TransferDirection.download)
                            ? () => _confirmCancel(context, state, task)
                            : null,
                        onPreview: canPreview
                            ? () => _openPreview(
                                context,
                                task.resultFile!,
                                sourceCardId,
                              )
                            : null,
                      );
                    }, childCount: transfers.length),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  bool _canPreview(TransferTask task) {
    final file = task.resultFile;
    return task.status == TransferStatus.done &&
        file != null &&
        (isTransferMedia(file.mimeType, file.extension) ||
            PreviewService().kindFor(file) == PreviewKind.audio);
  }

  Future<void> _resume(BuildContext context, AppState state, String id) async {
    try {
      await state.resumeTransfer(id);
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizedError(error, AppStrings.of(context)))),
      );
    }
  }

  void _openPreview(
    BuildContext context,
    OrganessoniumFile file,
    String? sourceCardId,
  ) {
    Navigator.of(
      context,
    ).push(previewRoute(file: file, sourceCardId: sourceCardId));
  }

  Future<void> _clearHistory(BuildContext context, AppState state) async {
    try {
      await state.clearTransferHistory();
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizedError(error, AppStrings.of(context)))),
      );
    }
  }

  Future<void> _confirmCancel(
    BuildContext context,
    AppState state,
    TransferTask task,
  ) async {
    final strings = AppStrings.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(strings.cancelTransferTitle),
        content: Text(strings.cancelTransferMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(strings.keepTransfer),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(strings.cancel),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      state.cancelTransfer(task.id);
    }
  }

  Future<void> _confirmCancelAll(BuildContext context, AppState state) async {
    final strings = AppStrings.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(strings.cancelAllTransfersTitle),
        content: Text(strings.cancelAllTransfersMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(strings.keepTransfer),
          ),
          FilledButton(
            key: const ValueKey('confirm-cancel-all-transfers'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(strings.cancelAllTransfers),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      state.cancelAllTransfers();
    }
  }
}
