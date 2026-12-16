import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../state/app_scope.dart';
import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/organessonium_file.dart';
import '../../repositories/device_repository.dart';
import '../../state/app_state.dart';
import '../../state/devices_view_model.dart';
import '../../utils/app_motion.dart';
import '../files/file_selection_controller.dart';
import '../preview/preview_screen.dart';
import '../widgets/empty_state.dart';
import '../widgets/drive_refresh_indicator.dart';
import '../widgets/file_action_sheet.dart';
import '../widgets/file_item_card.dart';
import '../widgets/folder_listing_switcher.dart';

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({
    this.viewModel,
    this.selectionController,
    this.onFolderChanged,
    super.key,
  });

  final DevicesViewModel? viewModel;

  /// When provided, the shell renders the folder header above this listing.
  final ValueChanged<OrganessoniumFile?>? onFolderChanged;
  final FileSelectionController? selectionController;

  @override
  State<DevicesScreen> createState() => DevicesScreenState();
}

class DevicesScreenState extends State<DevicesScreen>
    with AutomaticKeepAliveClientMixin<DevicesScreen> {
  DevicesViewModel? _viewModel;
  AppState? _sourceState;
  bool _ownsViewModel = false;
  bool _sourceReloadScheduled = false;
  bool _pullRefreshing = false;
  final _folderScrollPositions = PageStorageBucket();

  DevicesViewModel get _model => _viewModel!;

  List<OrganessoniumFile> get visibleItems {
    if (_viewModel == null) {
      return const <OrganessoniumFile>[];
    }
    return _modelItems().toList(growable: false);
  }

  Iterable<String> get visibleItemIds => visibleItems.map((item) => item.id);

  bool navigateUp() {
    final model = _viewModel;
    if (model?.displayedFolder == null) return false;
    widget.selectionController?.clear();
    model!.goBack();
    return true;
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppScope.watch(context, AppAspect.identity);
    if (identical(state, _sourceState)) return;
    _sourceState?.removeListener(_reloadWhenStateHasNewDevices);
    _sourceState = state;
    state.addListener(_reloadWhenStateHasNewDevices);
    if (_viewModel != null && !_ownsViewModel) return;
    _viewModel
      ?..removeListener(_reportFolder)
      ..dispose();

    final injected = widget.viewModel;
    _ownsViewModel = injected == null;
    _viewModel =
        injected ??
        DevicesViewModel(DeviceRepository(AppStateDeviceMetadataSource(state)));
    _model.addListener(_reportFolder);
    unawaited(_model.loadDevices());
  }

  void _reportFolder() => widget.onFolderChanged?.call(_model.displayedFolder);

  void _reloadWhenStateHasNewDevices() {
    final state = _sourceState;
    if (!mounted || state == null) return;
    final sourceSnapshot = _deviceSnapshot(_sourceItems(state));
    final modelSnapshot = _deviceSnapshot(_modelItems());
    if (sourceSnapshot == modelSnapshot ||
        _model.status == DevicesViewStatus.loading ||
        _model.status == DevicesViewStatus.error ||
        _sourceReloadScheduled) {
      return;
    }

    _sourceReloadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sourceReloadScheduled = false;
      if (!mounted) return;
      final latestState = _sourceState!;
      final latestSourceSnapshot = _deviceSnapshot(_sourceItems(latestState));
      final latestModelSnapshot = _deviceSnapshot(_modelItems());
      if (latestSourceSnapshot == latestModelSnapshot ||
          _model.status == DevicesViewStatus.loading ||
          _model.status == DevicesViewStatus.error) {
        return;
      }
      unawaited(_model.reloadCurrent(refresh: false));
    });
  }

  Iterable<OrganessoniumFile> _sourceItems(AppState state) {
    if (_model.atRoot) {
      return state.synchronizedFolders;
    }
    return state.synchronizedItems(_model.currentParentId);
  }

  Iterable<OrganessoniumFile> _modelItems() {
    if (_model.atRoot) {
      return _model.devices.map((device) => device.folder);
    }
    return _model.currentItems;
  }

  String _deviceSnapshot(Iterable<OrganessoniumFile> folders) {
    final entries = folders
        .map(
          (folder) =>
              '${folder.id}\u0000${folder.name}\u0000${folder.folderColor}\u0000${folder.deviceType?.name ?? ''}',
        )
        .toList(growable: false);
    entries.sort();
    return entries.join('\u0001');
  }

  Future<void> _refreshDevices() async {
    _pullRefreshing = true;
    try {
      await _model.reloadCurrent();
    } finally {
      _pullRefreshing = false;
    }
  }

  @override
  void dispose() {
    _sourceState?.removeListener(_reloadWhenStateHasNewDevices);
    _viewModel?.removeListener(_reportFolder);
    if (_ownsViewModel) {
      _viewModel?.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return AnimatedBuilder(
      animation: _model,
      builder: (context, _) {
        _reloadWhenStateHasNewDevices();
        final folder = _model.displayedFolder;
        final atRoot = folder == null;
        final folderId = folder?.id ?? _model.currentParentId;

        return Column(
          children: [
            if (folder != null && widget.onFolderChanged == null)
              _SynchronizedHeader(
                title: folder.name,
                canGoBack: true,
                onBack: navigateUp,
              ),
            Expanded(
              child: FolderListingSwitcher(
                child: PageStorage(
                  key: ValueKey(folderId),
                  bucket: _folderScrollPositions,
                  child: DriveRefreshIndicator(
                    onRefresh: _refreshDevices,
                    child: _buildBody(
                      context,
                      atRoot: atRoot,
                      folderId: folderId,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required bool atRoot,
    required String folderId,
  }) {
    final strings = AppStrings.of(context);
    final opening = folderId != _model.currentParentId;
    final status = _model.status;
    final error = _model.error;
    if (status == DevicesViewStatus.loading && (!_pullRefreshing || opening)) {
      return _ScrollableFill(
        key: const ValueKey('devices-loading'),
        child: Center(child: AppMotion.progressIndicator(context, size: 44)),
      );
    }
    if (status == DevicesViewStatus.error) {
      return _ScrollableFill(
        key: const ValueKey('devices-error'),
        child: _DeviceErrorState(
          message: error == null
              ? strings.backupError
              : localizedError(error, strings),
          onRetry: _model.retry,
        ),
      );
    }
    final items = visibleItems;
    if (items.isEmpty) {
      return _ScrollableFill(
        key: ValueKey('devices-empty-$folderId'),
        child: atRoot
            ? IllustratedEmptyState(
                assetName: 'assets/images/empty_sync.png',
                title: strings.noDevices,
                message: strings.noDevicesMessage,
                illustrationCenterOffset: -38,
              )
            : EmptyState(
                icon: Icons.folder_open_outlined,
                title: strings.noFiles,
                message: strings.noFilesMessage,
              ),
      );
    }

    return _DeviceItems(
      folderId: folderId,
      atRoot: atRoot,
      items: items,
      selectionController: widget.selectionController,
      onOpenFolder: (folder) {
        widget.selectionController?.clear();
        unawaited(_model.openFolder(folder));
      },
    );
  }
}

class _DeviceItems extends StatefulWidget {
  const _DeviceItems({
    required this.folderId,
    required this.atRoot,
    required this.items,
    required this.selectionController,
    required this.onOpenFolder,
  });

  final String folderId;
  final bool atRoot;
  final List<OrganessoniumFile> items;
  final FileSelectionController? selectionController;
  final ValueChanged<OrganessoniumFile> onOpenFolder;

  @override
  State<_DeviceItems> createState() => _DeviceItemsState();
}

class _DeviceItemsState extends State<_DeviceItems> {
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _scrollViewportKey = GlobalKey();
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};
  List<String> _orderedItemIds = const <String>[];
  int? _trackedPointer;
  Offset? _trackedPointerPosition;
  String? _dragSelectionAnchorId;
  String? _lastDragTargetId;
  bool _dragSelectionActive = false;
  bool _dragSelectionFrameScheduled = false;
  bool _dragAutoScrollFrameScheduled = false;
  double _dragAutoScrollStep = 0;

  @override
  void dispose() {
    _dragAutoScrollStep = 0;
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    final selectionController = widget.selectionController;
    final fileSiblings = items
        .where((item) => item.isFile)
        .toList(growable: false);
    _orderedItemIds = items.map((item) => item.id).toList(growable: false);
    final renderedIds = _orderedItemIds.toSet();
    _itemKeys.removeWhere((id, _) => !renderedIds.contains(id));
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height && size.width >= 700;
    final tablet = size.shortestSide >= 600;
    final gridDelegate = landscape || tablet
        ? SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: landscape ? 180 : 260,
            mainAxisSpacing: 16,
            crossAxisSpacing: 16,
            childAspectRatio: 1,
          )
        : const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: 16,
            crossAxisSpacing: 16,
            childAspectRatio: 1,
          );
    return Listener(
      key: _scrollViewportKey,
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerEnd,
      onPointerCancel: _handlePointerEnd,
      child: GridView.builder(
        key: PageStorageKey(widget.folderId),
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          landscape ? 24 : 20,
          4,
          landscape ? 24 : 20,
          landscape ? 28 : 96,
        ),
        gridDelegate: gridDelegate,
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          final isDevice = widget.atRoot && item.isFolder;
          final deviceIcon = switch (item.deviceType) {
            OrganessoniumDeviceType.phone => Icons.phone_android_rounded,
            OrganessoniumDeviceType.pc => Icons.computer_rounded,
            null => Icons.devices_other_rounded,
          };
          return FileItemCard(
            key: _itemKeyFor(item.id),
            file: item,
            selectionController: selectionController,
            onToggleSelected: selectionController == null
                ? null
                : () => selectionController.toggle(item.id),
            onLongPress: selectionController == null
                ? null
                : () => _selectOnly(item),
            leadingIcon: isDevice ? deviceIcon : null,
            previewIcon: isDevice ? deviceIcon : null,
            showMore: !isDevice,
            onOpen: () {
              if (item.isFolder) {
                widget.onOpenFolder(item);
                return;
              }
              Navigator.of(
                context,
              ).push(previewRoute(file: item, files: fileSiblings));
            },
            onMore: () =>
                showFileActionSheet(context, item, includePreview: false),
          );
        },
      ),
    );
  }

  void _selectOnly(OrganessoniumFile file) {
    final selectionController = widget.selectionController;
    if (selectionController == null) {
      return;
    }
    _dragSelectionAnchorId = file.id;
    _lastDragTargetId = null;
    _dragSelectionActive = _trackedPointer != null;
    selectionController.selectOnly(file.id);
    final position = _trackedPointerPosition;
    if (_dragSelectionActive && position != null) {
      _updateDragSelection(position);
      _updateDragAutoScroll(position);
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_trackedPointer != null) {
      return;
    }
    _trackedPointer = event.pointer;
    _trackedPointerPosition = event.position;
    _dragSelectionActive = false;
    _dragSelectionAnchorId = null;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _trackedPointer) {
      return;
    }
    _trackedPointerPosition = event.position;
    if (!_dragSelectionActive) {
      return;
    }
    _updateDragSelection(event.position);
    _updateDragAutoScroll(event.position);
  }

  void _handlePointerEnd(PointerEvent event) {
    if (event.pointer != _trackedPointer) {
      return;
    }
    _trackedPointer = null;
    _trackedPointerPosition = null;
    _dragSelectionAnchorId = null;
    _lastDragTargetId = null;
    _dragSelectionActive = false;
    _stopDragAutoScroll();
  }

  GlobalKey _itemKeyFor(String id) =>
      _itemKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'device-item-$id'));

  void _updateDragSelection(Offset globalPosition) {
    final anchorId = _dragSelectionAnchorId;
    final selectionController = widget.selectionController;
    if (anchorId == null || selectionController == null) {
      return;
    }
    String? targetId;
    for (final entry in _itemKeys.entries) {
      final id = entry.key;
      final itemContext = entry.value.currentContext;
      final renderObject = itemContext?.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.attached) {
        continue;
      }
      final bounds =
          renderObject.localToGlobal(Offset.zero) & renderObject.size;
      if (!bounds.contains(globalPosition)) {
        continue;
      }
      targetId = id;
      break;
    }
    final target = targetId;
    if (target == null) {
      _lastDragTargetId = null;
      return;
    }
    if (_lastDragTargetId == target) {
      return;
    }
    _lastDragTargetId = target;
    selectionController.selectRange(
      _orderedItemIds,
      anchorId: anchorId,
      targetId: target,
    );
  }

  void _updateDragAutoScroll(Offset globalPosition) {
    final renderObject = _scrollViewportKey.currentContext?.findRenderObject();
    if (!_dragSelectionActive ||
        !_scrollController.hasClients ||
        renderObject is! RenderBox ||
        !renderObject.attached) {
      _stopDragAutoScroll();
      return;
    }
    final localPosition = renderObject.globalToLocal(globalPosition);
    const edgeExtent = 96.0;
    const topEdge = 56.0;
    final bottomEdge = renderObject.size.height - edgeExtent;
    double step = 0;
    if (localPosition.dy < topEdge) {
      final intensity = ((topEdge - localPosition.dy) / edgeExtent)
          .clamp(0.0, 1.0)
          .toDouble();
      step = -(4.0 + 8.0 * intensity * intensity);
    } else if (localPosition.dy > bottomEdge) {
      final intensity = ((localPosition.dy - bottomEdge) / edgeExtent)
          .clamp(0.0, 1.0)
          .toDouble();
      step = 4.0 + 8.0 * intensity * intensity;
    }
    if (step == 0) {
      _stopDragAutoScroll();
      return;
    }
    _dragAutoScrollStep = step;
    _scheduleDragAutoScrollFrame();
  }

  void _scheduleDragAutoScrollFrame() {
    if (_dragAutoScrollFrameScheduled) {
      return;
    }
    _dragAutoScrollFrameScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _dragAutoScrollFrameScheduled = false;
      if (!mounted || !_dragSelectionActive || _dragAutoScrollStep == 0) {
        return;
      }
      _tickDragAutoScroll();
      if (mounted && _dragSelectionActive && _dragAutoScrollStep != 0) {
        _scheduleDragAutoScrollFrame();
      }
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _tickDragAutoScroll() {
    if (!mounted || !_dragSelectionActive || !_scrollController.hasClients) {
      _stopDragAutoScroll();
      return;
    }
    final position = _scrollController.position;
    final next = (position.pixels + _dragAutoScrollStep)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (next == position.pixels) {
      _stopDragAutoScroll();
      return;
    }
    _scrollController.jumpTo(next);
    _scheduleDragSelectionUpdate();
  }

  void _scheduleDragSelectionUpdate() {
    if (_dragSelectionFrameScheduled) {
      return;
    }
    _dragSelectionFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _dragSelectionFrameScheduled = false;
      final pointerPosition = _trackedPointerPosition;
      if (mounted && _dragSelectionActive && pointerPosition != null) {
        _updateDragSelection(pointerPosition);
      }
    });
  }

  void _stopDragAutoScroll() {
    _dragAutoScrollStep = 0;
  }
}

class _ScrollableFill extends StatelessWidget {
  const _ScrollableFill({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [SizedBox(height: constraints.maxHeight, child: child)],
        );
      },
    );
  }
}

class _DeviceErrorState extends StatelessWidget {
  const _DeviceErrorState({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 56, color: colorScheme.error),
              const SizedBox(height: 16),
              Text(
                strings.backupError,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text(
                message,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 20),
              FilledButton.tonalIcon(
                onPressed: () => unawaited(onRetry()),
                icon: const Icon(Icons.autorenew),
                label: Text(strings.retry),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SynchronizedHeader extends StatelessWidget {
  const _SynchronizedHeader({
    required this.title,
    required this.canGoBack,
    required this.onBack,
  });

  final String title;
  final bool canGoBack;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return SizedBox(
      height: 76,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            if (canGoBack)
              IconButton(
                tooltip: strings.back,
                onPressed: onBack,
                icon: const Icon(Icons.arrow_back),
              )
            else
              const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}
