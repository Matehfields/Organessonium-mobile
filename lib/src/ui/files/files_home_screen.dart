import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show
        BoxHitTestResult,
        RenderAbstractViewport,
        RenderBox,
        RenderMetaData,
        RenderObject,
        ScrollCacheExtent;
import 'package:flutter/scheduler.dart';

import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/file_sort.dart';
import '../../models/organessonium_file.dart';
import '../../services/performance_manager.dart';
import '../../services/preview_diagnostics.dart';
import '../../state/app_scope.dart';
import '../../utils/app_motion.dart';
import '../../utils/path_rules.dart';
import '../preview/preview_screen.dart';
import '../shell/top_bar_scroll_policy.dart';
import '../widgets/drive_panel_clip.dart';
import '../widgets/drive_refresh_indicator.dart';
import '../widgets/empty_state.dart';
import '../widgets/file_action_sheet.dart';
import '../widgets/file_item_card.dart';
import '../widgets/file_item_selection.dart';
import '../widgets/file_item_tile.dart';
import '../widgets/thumbnail_viewport.dart';
import 'file_selection_controller.dart';

class FilesHomeScreen extends StatefulWidget {
  const FilesHomeScreen({
    super.key,
    required this.selectionController,
    required this.topContentInset,
    required this.topBarHiddenOffset,
    required this.onDirectUserScroll,
    required this.onEnsureTopBarVisible,
    this.isActive = true,
  });

  final FileSelectionController selectionController;
  final double topContentInset;
  final ValueListenable<double> topBarHiddenOffset;
  final ValueChanged<double> onDirectUserScroll;
  final VoidCallback onEnsureTopBarVisible;
  final bool isActive;

  @override
  State<FilesHomeScreen> createState() => _FilesHomeScreenState();
}

class _FilesHomeScreenState extends State<FilesHomeScreen>
    with AutomaticKeepAliveClientMixin<FilesHomeScreen> {
  bool _pullEligible = false;
  bool _pullCaptureActive = false;
  bool _refreshRunning = false;
  bool _handlingPointerScroll = false;
  bool? _contentCanScroll;
  final _folderScrollPositions = PageStorageBucket();
  _FileCollection _visibleFiles = _FileCollection(const []);
  List<OrganessoniumFile>? _catalog;
  Set<String>? _catalogIds;
  Set<String>? _validatedSelection;
  ({
    _FileCollection files,
    FileViewMode mode,
    FileSelectionController selection,
  })?
  _collectionInputs;
  Widget? _collection;
  (List<OrganessoniumFile>, Set<String>)? _dragInputs;
  List<OrganessoniumFile> _dragFiles = const [];
  int? _trackedPointer;
  Offset? _trackedPointerPosition;
  ({
    String anchorId,
    String path,
    RenderBox viewport,
    ScrollableState scrollable,
  })?
  _rangeDrag;
  String? _lastDragTargetId;
  bool _dragSelectionFrameScheduled = false;
  bool _dragAutoScrollFrameScheduled = false;
  double _dragAutoScrollStep = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant FilesHomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isActive ||
        !identical(oldWidget.selectionController, widget.selectionController)) {
      _endRangeDrag();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.files);
    final state = AppScope.watch(context, AppAspect.library);
    final strings = AppStrings.of(context);
    final surface = Theme.of(context).scaffoldBackgroundColor;
    final previewCacheExtent = state.startupLoading
        ? 192.0
        : switch (state.performanceProfile.preloadPolicy) {
            PreloadPolicy.moderate || PreloadPolicy.full => 960.0,
            _ => 192.0,
          };
    final items = state.selectableItems;
    final metadataError = state.currentFolderMetadataError;
    if (_rangeDrag case final drag? when drag.path != state.currentPath) {
      _endRangeDrag();
    }
    if (!identical(_visibleFiles.items, items)) {
      _visibleFiles = _FileCollection(items);
      _lastDragTargetId = null;
    }
    final showLibraryLoading =
        items.isEmpty &&
        state.query.isEmpty &&
        (state.libraryLoading || state.currentFolderLoading);
    final showIllustratedLibraryEmpty =
        items.isEmpty && !showLibraryLoading && state.query.isEmpty;
    final atRoot = state.currentPath == '/';
    _validateSelection(state.files);

    return ColoredBox(
      color: surface,
      child: _FilesPanel(
        topContentInset: widget.topContentInset,
        topBarHiddenOffset: widget.topBarHiddenOffset,
        child: AnimatedSwitcher(
          duration: AppMotion.duration(context, AppMotion.folderNavigation),
          reverseDuration: AppMotion.duration(
            context,
            const Duration(milliseconds: 80),
          ),
          switchInCurve: const Interval(1 / 3, 1, curve: Curves.easeOutCubic),
          switchOutCurve: Curves.easeOutCubic,
          transitionBuilder: _buildFolderTransition,
          child: PageStorage(
            key: ValueKey<String>(state.currentPath),
            bucket: _folderScrollPositions,
            child: DriveRefreshIndicator(
              edgeOffset: widget.topContentInset,
              onPullStart: widget.onEnsureTopBarVisible,
              onRefresh: () => _refreshFiles(context),
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: _handleScrollMetricsNotification,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _handleScrollNotification,
                  child: Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: _handlePointerDown,
                    onPointerMove: _handlePointerMove,
                    onPointerUp: _handlePointerEnd,
                    onPointerCancel: _handlePointerEnd,
                    onPointerSignal: _handlePointerSignal,
                    child: CustomScrollView(
                      key: PageStorageKey<String>(state.currentPath),
                      primary: false,
                      scrollCacheExtent: ScrollCacheExtent.pixels(
                        previewCacheExtent,
                      ),
                      physics: const AlwaysScrollableScrollPhysics(),
                      slivers: [
                        SliverToBoxAdapter(
                          child: ColoredBox(
                            color: surface,
                            child: SizedBox(height: widget.topContentInset),
                          ),
                        ),
                        const SliverToBoxAdapter(child: _DriveFilesToolbar()),
                        if (metadataError != null && items.isEmpty)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: EmptyState(
                              icon: Icons.error_outline,
                              title: strings.metadataUnavailableTitle,
                              message: metadataError,
                            ),
                          )
                        else if (showLibraryLoading)
                          const SliverFillRemaining(
                            hasScrollBody: false,
                            child: _FilesLoadingState(),
                          )
                        else if (items.isEmpty)
                          SliverFillRemaining(
                            hasScrollBody: showIllustratedLibraryEmpty,
                            child: showIllustratedLibraryEmpty
                                ? IllustratedEmptyState(
                                    assetName: atRoot
                                        ? 'assets/images/empty_files.png'
                                        : 'assets/images/empty_folder.png',
                                    title: atRoot
                                        ? strings.emptyLibraryTitle
                                        : strings.emptyFolderTitle,
                                    message: atRoot
                                        ? strings.emptyLibraryMessage
                                        : strings.emptyFolderMessage,
                                    illustrationWidth: atRoot ? 240 : 220,
                                    illustrationCenterOffset: -28,
                                  )
                                : EmptyState(
                                    icon: Icons.folder_open,
                                    title: state.query.isEmpty
                                        ? strings.noFiles
                                        : strings.noResults,
                                    message: state.query.isEmpty
                                        ? strings.noFilesMessage
                                        : strings.noResultsMessage,
                                  ),
                          )
                        else
                          _buildCollection(_visibleFiles, state.viewMode),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFolderTransition(Widget child, Animation<double> animation) {
    return AnimatedBuilder(
      animation: animation,
      child: FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.96, end: 1).animate(animation),
          child: child,
        ),
      ),
      builder: (context, child) {
        final leaving = animation.status == AnimationStatus.reverse;
        return IgnorePointer(
          ignoring: leaving,
          child: ExcludeSemantics(excluding: leaving, child: child),
        );
      },
    );
  }

  Widget _buildCollection(_FileCollection files, FileViewMode mode) {
    final inputs = (
      files: files,
      mode: mode,
      selection: widget.selectionController,
    );
    if (_collectionInputs == inputs) return _collection!;

    // Tag the item's bounds for the viewport's hit test.
    Widget itemBuilder(OrganessoniumFile file) => MetaData(
      key: ValueKey(file.id),
      metaData: file,
      behavior: HitTestBehavior.opaque,
      child: _DraggableFileItem(
        file: file,
        grid: mode == FileViewMode.grid,
        selection: inputs.selection,
        selectedFiles: _selectedDragFiles,
        onSelectOnly: (itemContext) => _selectOnly(file, itemContext),
        onToggleSelected: () => _toggleSelected(file),
        onOpen: () =>
            _open(context, file, AppScope.read(context).selectableItems),
        onMore: () => showFileActionSheet(context, file),
        onMoveToFolder: (folder, files) =>
            _moveDraggedToFolder(context, folder, files),
      ),
    );
    _collectionInputs = inputs;
    // Shell chrome and selection can update without replacing the sliver.
    return _collection = mode == FileViewMode.grid
        ? _GridSliver(files: files, itemBuilder: itemBuilder)
        : _ListSliver(files: files, itemBuilder: itemBuilder);
  }

  void _useCatalog(List<OrganessoniumFile> files) {
    if (identical(_catalog, files)) return;
    _catalog = files;
    _catalogIds = null;
    _validatedSelection = null;
  }

  Set<String> get _availableIds =>
      _catalogIds ??= {for (final file in _catalog!) file.id};

  void _validateSelection(List<OrganessoniumFile> files) {
    _useCatalog(files);
    final selection = widget.selectionController;
    if (!widget.isActive || !selection.active) return;
    final selected = selection.selectedIds;
    if (identical(_validatedSelection, selected)) return;
    _validatedSelection = selected;
    if (selected.every(_availableIds.contains)) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.isActive ||
          !identical(selection, widget.selectionController)) {
        return;
      }
      _useCatalog(AppScope.read(context).files);
      selection.retain(_availableIds);
    });
  }

  List<OrganessoniumFile> _selectedDragFiles() {
    final inputs = (
      AppScope.read(context).files,
      widget.selectionController.selectedIds,
    );
    if (_dragInputs != inputs) {
      _dragInputs = inputs;
      _dragFiles = inputs.$1
          .where((file) => inputs.$2.contains(file.id))
          .toList(growable: false);
    }
    return _dragFiles;
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final edge = classifyVerticalScrollEdge(
      pixels: notification.metrics.pixels,
      minScrollExtent: notification.metrics.minScrollExtent,
      maxScrollExtent: notification.metrics.maxScrollExtent,
    );
    final atTop = edge == VerticalScrollEdge.top;

    if (notification is ScrollStartNotification) {
      _pullEligible = canStartRefreshPull(
        isDirectUserDrag: isRefreshPullDevice(notification.dragDetails?.kind),
        atTop: atTop,
        outOfRange: notification.metrics.outOfRange,
        refreshRunning: _refreshRunning,
      );
      _pullCaptureActive = false;
    }
    if (notification is ScrollUpdateNotification && !atTop) {
      _pullEligible = false;
    }

    final directDelta = switch (notification) {
      ScrollUpdateNotification() => directUserScrollDelta(
        hasDragDetails: notification.dragDetails != null,
        isPointerScroll: _handlingPointerScroll,
        delta: notification.scrollDelta,
      ),
      OverscrollNotification() => directUserScrollDelta(
        hasDragDetails: notification.dragDetails != null,
        delta: notification.overscroll,
      ),
      _ => null,
    };

    if (directDelta != null) {
      final capturesPull = shouldCaptureRefreshPull(
        eligible: _pullEligible,
        alreadyCaptured: _pullCaptureActive,
        atTop: atTop,
        scrollDelta: directDelta,
      );
      if (capturesPull) {
        widget.onEnsureTopBarVisible();
        _pullCaptureActive = true;
      } else if (!_canScroll(notification.metrics)) {
        widget.onEnsureTopBarVisible();
      } else {
        widget.onDirectUserScroll(directDelta);
      }
    }

    if (notification is ScrollEndNotification) {
      _pullEligible = false;
      _pullCaptureActive = false;
      if (edge == VerticalScrollEdge.top ||
          edge == VerticalScrollEdge.topOverscroll) {
        widget.onEnsureTopBarVisible();
      }
    }

    return false;
  }

  bool _canScroll(ScrollMetrics metrics) {
    return metrics.maxScrollExtent > metrics.minScrollExtent + 0.5;
  }

  bool _handleScrollMetricsNotification(
    ScrollMetricsNotification notification,
  ) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final canScroll = _canScroll(notification.metrics);
    final edge = classifyVerticalScrollEdge(
      pixels: notification.metrics.pixels,
      minScrollExtent: notification.metrics.minScrollExtent,
      maxScrollExtent: notification.metrics.maxScrollExtent,
    );
    if (!canScroll ||
        edge == VerticalScrollEdge.top ||
        edge == VerticalScrollEdge.topOverscroll) {
      widget.onEnsureTopBarVisible();
    }
    if (_contentCanScroll == canScroll) {
      return false;
    }
    _contentCanScroll = canScroll;
    return false;
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    // The scrollable resolves the wheel signal after the pointer listeners.
    _handlingPointerScroll = true;
    scheduleMicrotask(() => _handlingPointerScroll = false);
  }

  void _selectOnly(OrganessoniumFile file, BuildContext itemContext) {
    widget.selectionController.selectOnly(file.id);
    final pointer = _trackedPointerPosition;
    if (pointer == null) return;

    final scrollable = Scrollable.maybeOf(itemContext);
    final RenderObject? viewport = RenderAbstractViewport.maybeOf(
      itemContext.findRenderObject(),
    );
    if (scrollable == null || viewport is! RenderBox) return;
    // The outgoing folder can still be painted during its transition.
    _rangeDrag = (
      anchorId: file.id,
      path: AppScope.read(context).currentPath,
      viewport: viewport,
      scrollable: scrollable,
    );
    _lastDragTargetId = null;
    _updateDragSelection(pointer);
    _updateDragAutoScroll(pointer);
  }

  void _toggleSelected(OrganessoniumFile file) {
    widget.selectionController.toggle(file.id);
  }

  void _clearSelection() => widget.selectionController.clear();

  void _handlePointerDown(PointerDownEvent event) {
    if (_trackedPointer != null) {
      return;
    }
    _trackedPointer = event.pointer;
    _trackedPointerPosition = event.position;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _trackedPointer) {
      return;
    }
    _trackedPointerPosition = event.position;
    if (_rangeDrag == null) {
      return;
    }
    _updateDragSelection(event.position);
    _updateDragAutoScroll(event.position);
  }

  void _handlePointerEnd(PointerEvent event) {
    if (event.pointer == _trackedPointer) _endRangeDrag();
  }

  void _endRangeDrag() {
    _trackedPointer = null;
    _trackedPointerPosition = null;
    _rangeDrag = null;
    _lastDragTargetId = null;
    _stopDragAutoScroll();
  }

  void _updateDragSelection(Offset globalPosition) {
    final drag = _rangeDrag;
    if (drag == null || !drag.viewport.attached || !drag.viewport.hasSize) {
      return;
    }
    final target = _fileAt(drag.viewport, globalPosition);
    if (_lastDragTargetId == target) return;
    _lastDragTargetId = target;
    if (target != null) {
      widget.selectionController.selectRange(
        _visibleFiles.ids,
        anchorId: drag.anchorId,
        targetId: target,
        indexById: _visibleFiles.indexById,
      );
    }
  }

  String? _fileAt(RenderBox viewport, Offset globalPosition) {
    final hits = BoxHitTestResult();
    viewport.hitTest(hits, position: viewport.globalToLocal(globalPosition));
    for (final entry in hits.path) {
      if (entry.target case RenderMetaData(
        metaData: final OrganessoniumFile file,
      )) {
        return file.id;
      }
    }
    return null;
  }

  void _updateDragAutoScroll(Offset globalPosition) {
    final renderObject = context.findRenderObject();
    if (_rangeDrag == null || renderObject is! RenderBox) {
      _stopDragAutoScroll();
      return;
    }
    final localPosition = renderObject.globalToLocal(globalPosition);
    const edgeExtent = 96.0;
    final topEdge = widget.topContentInset + 56;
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
      if (!mounted || _rangeDrag == null || _dragAutoScrollStep == 0) {
        return;
      }
      _tickDragAutoScroll();
      if (_dragAutoScrollStep != 0) {
        _scheduleDragAutoScrollFrame();
      }
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _tickDragAutoScroll() {
    final drag = _rangeDrag;
    if (drag == null || !drag.viewport.attached || !drag.scrollable.mounted) {
      _stopDragAutoScroll();
      return;
    }
    // Flutter can replace the position when scroll physics change.
    final position = drag.scrollable.position;
    if (!position.hasContentDimensions) {
      _stopDragAutoScroll();
      return;
    }
    final next = (position.pixels + _dragAutoScrollStep)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (next == position.pixels) {
      _stopDragAutoScroll();
      return;
    }
    position.jumpTo(next);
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
      if (mounted && _rangeDrag != null && pointerPosition != null) {
        _updateDragSelection(pointerPosition);
      }
    });
  }

  void _stopDragAutoScroll() {
    _dragAutoScrollStep = 0;
  }

  Future<void> _refreshFiles(BuildContext context) async {
    if (!mounted) {
      return;
    }
    _refreshRunning = true;
    final state = AppScope.read(context);
    try {
      await state.refreshFiles();
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(localizedError(error, AppStrings.of(context))),
          ),
        );
      }
    } finally {
      _refreshRunning = false;
    }
  }

  Future<void> _moveDraggedToFolder(
    BuildContext context,
    OrganessoniumFile folder,
    List<OrganessoniumFile> files,
  ) async {
    final state = AppScope.read(context);
    final targetPath = PathRules.childPath(
      parentPath: folder.path,
      childName: folder.name,
    );
    try {
      for (final file in files) {
        if (file.id == folder.id) {
          continue;
        }
        await state.moveEntry(file, targetPath);
      }
      _clearSelection();
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(localizedError(error, AppStrings.of(context))),
          ),
        );
      }
    }
  }
}

class _FilesLoadingState extends StatelessWidget {
  const _FilesLoadingState();

  @override
  Widget build(BuildContext context) {
    return Center(child: AppMotion.progressIndicator(context, size: 48));
  }
}

class _FilesPanel extends StatelessWidget {
  const _FilesPanel({
    required this.topContentInset,
    required this.topBarHiddenOffset,
    required this.child,
  });

  final double topContentInset;
  final ValueListenable<double> topBarHiddenOffset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height && size.width >= 700;
    return DrivePanelClip(
      margin: DrivePanelClip.marginFor(landscape: landscape),
      radius: DrivePanelClip.radiusFor(wide: size.width >= 700),
      topInset: topContentInset,
      hiddenOffset: topBarHiddenOffset,
      child: ColoredBox(color: scheme.surfaceContainerLowest, child: child),
    );
  }
}

class _DriveFilesToolbar extends StatelessWidget {
  const _DriveFilesToolbar();

  @override
  Widget build(BuildContext context) {
    final state = AppScope.watch(context, AppAspect.fileLayout);
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final radius = Radius.circular(
      MediaQuery.sizeOf(context).width >= 700 ? 22 : 18,
    );
    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLowest,
          borderRadius: BorderRadius.vertical(top: radius),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 6, 18, 6),
          child: SizedBox(
            height: 44,
            child: Row(
              children: [
                PopupMenuButton<FileSortField>(
                  tooltip: strings.sort,
                  padding: EdgeInsets.zero,
                  initialValue: state.sortField,
                  onSelected: state.setSortField,
                  itemBuilder: (context) => [
                    PopupMenuItem(
                      value: FileSortField.name,
                      child: Text(strings.name),
                    ),
                    PopupMenuItem(
                      value: FileSortField.date,
                      child: Text(strings.date),
                    ),
                    PopupMenuItem(
                      value: FileSortField.size,
                      child: Text(strings.size),
                    ),
                    PopupMenuItem(
                      value: FileSortField.type,
                      child: Text(strings.type),
                    ),
                  ],
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _sortLabel(strings, state.sortField),
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: scheme.secondaryContainer,
                        ),
                        child: Icon(
                          state.sortField == FileSortField.name
                              ? Icons.arrow_upward
                              : Icons.sort,
                          size: 20,
                          color: scheme.onSecondaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                _ViewModeToggleButton(
                  mode: state.viewMode,
                  onChanged: state.setViewMode,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _sortLabel(AppLocalizations strings, FileSortField field) {
    return switch (field) {
      FileSortField.name => strings.name,
      FileSortField.date => strings.date,
      FileSortField.size => strings.size,
      FileSortField.type => strings.type,
    };
  }
}

class _ViewModeToggleButton extends StatelessWidget {
  const _ViewModeToggleButton({required this.mode, required this.onChanged});

  final FileViewMode mode;
  final ValueChanged<FileViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final scheme = Theme.of(context).colorScheme;
    final nextMode = mode == FileViewMode.grid
        ? FileViewMode.list
        : FileViewMode.grid;
    final showingGrid = mode == FileViewMode.grid;
    return Tooltip(
      message: showingGrid ? strings.list : strings.grid,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => onChanged(nextMode),
        child: AnimatedContainer(
          duration: AppMotion.duration(
            context,
            const Duration(milliseconds: 160),
          ),
          width: 56,
          height: 44,
          decoration: BoxDecoration(
            color: scheme.secondaryContainer,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Icon(
            showingGrid ? Icons.view_list_rounded : Icons.grid_view_rounded,
            color: scheme.onSecondaryContainer,
            size: 24,
          ),
        ),
      ),
    );
  }
}

class _FileCollection {
  _FileCollection(this.items)
    : ids = [for (final item in items) item.id],
      indexById = {
        for (var index = 0; index < items.length; index++)
          items[index].id: index,
      };

  final List<OrganessoniumFile> items;
  final List<String> ids;
  final Map<String, int> indexById;

  int? indexForKey(Key key) =>
      key is ValueKey<String> ? indexById[key.value] : null;
}

class _GridSliver extends StatelessWidget {
  const _GridSliver({required this.files, required this.itemBuilder});

  final _FileCollection files;
  final Widget Function(OrganessoniumFile) itemBuilder;

  @override
  Widget build(BuildContext context) {
    ThumbnailVisibility.invalidateLayout(context);
    final items = files.items;
    PreviewDiagnostics.instance.collectionBuild(
      itemCount: items.length,
      viewMode: 'grid',
    );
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
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(
        landscape ? 24 : 20,
        0,
        landscape ? 24 : 20,
        landscape ? 28 : 96,
      ),
      sliver: SliverGrid(
        gridDelegate: gridDelegate,
        delegate: SliverChildBuilderDelegate(
          (context, index) => itemBuilder(items[index]),
          childCount: items.length,
          findChildIndexCallback: files.indexForKey,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
        ),
      ),
    );
  }
}

class _ListSliver extends StatelessWidget {
  const _ListSliver({required this.files, required this.itemBuilder});

  final _FileCollection files;
  final Widget Function(OrganessoniumFile) itemBuilder;

  @override
  Widget build(BuildContext context) {
    ThumbnailVisibility.invalidateLayout(context);
    final items = files.items;
    PreviewDiagnostics.instance.collectionBuild(
      itemCount: items.length,
      viewMode: 'list',
    );
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height && size.width >= 700;
    return SliverPadding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, landscape ? 28 : 96),
      sliver: SliverList.separated(
        addAutomaticKeepAlives: false,
        itemCount: items.length,
        findItemIndexCallback: files.indexForKey,
        separatorBuilder: (context, index) => const Divider(height: 1),
        itemBuilder: (context, index) => itemBuilder(items[index]),
      ),
    );
  }
}

class _DraggableFileItem extends StatefulWidget {
  const _DraggableFileItem({
    required this.file,
    required this.grid,
    required this.selection,
    required this.selectedFiles,
    required this.onSelectOnly,
    required this.onToggleSelected,
    required this.onOpen,
    required this.onMore,
    required this.onMoveToFolder,
  });

  final OrganessoniumFile file;
  final bool grid;
  final FileSelectionController selection;
  final List<OrganessoniumFile> Function() selectedFiles;
  final ValueChanged<BuildContext> onSelectOnly;
  final VoidCallback onToggleSelected;
  final VoidCallback onOpen;
  final VoidCallback onMore;
  final void Function(OrganessoniumFile folder, List<OrganessoniumFile> files)
  onMoveToFolder;

  @override
  State<_DraggableFileItem> createState() => _DraggableFileItemState();
}

class _DraggableFileItemState extends State<_DraggableFileItem> {
  bool _hovered = false;
  Widget? _item;

  @override
  void didUpdateWidget(covariant _DraggableFileItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.file, widget.file) ||
        oldWidget.grid != widget.grid ||
        !identical(oldWidget.selection, widget.selection)) {
      _item = null;
    }
  }

  Widget _buildItem() => widget.grid
      ? FileItemCard(
          file: widget.file,
          selectionController: widget.selection,
          onToggleSelected: () => widget.onToggleSelected(),
          onLongPress: () => widget.onSelectOnly(context),
          onOpen: () => widget.onOpen(),
          onMore: () => widget.onMore(),
        )
      : FileItemTile(
          file: widget.file,
          selectionController: widget.selection,
          onToggleSelected: () => widget.onToggleSelected(),
          onLongPress: () => widget.onSelectOnly(context),
          onOpen: () => widget.onOpen(),
          onMore: () => widget.onMore(),
        );

  @override
  Widget build(BuildContext context) {
    final content = FileItemSelection(
      controller: widget.selection,
      fileId: widget.file.id,
      trackSelectedGroup: true,
      child: _item ??= _buildItem(),
      builder: (context, selection, child) {
        final selectedFiles = selection.selected
            ? widget.selectedFiles()
            : const <OrganessoniumFile>[];
        final data = selectedFiles.isEmpty ? [widget.file] : selectedFiles;
        return LongPressDraggable<List<OrganessoniumFile>>(
          data: data,
          dragAnchorStrategy: pointerDragAnchorStrategy,
          feedback: _DragFeedback(files: data),
          maxSimultaneousDrags: selection.selected ? 1 : 0,
          childWhenDragging: Opacity(opacity: 0.42, child: child),
          child: child!,
        );
      },
    );

    if (!widget.file.isFolder) {
      return content;
    }

    return DragTarget<List<OrganessoniumFile>>(
      onWillAcceptWithDetails: (details) =>
          details.data.isNotEmpty &&
          !details.data.any((file) => file.id == widget.file.id),
      onMove: (_) {
        if (!_hovered) {
          setState(() => _hovered = true);
        }
      },
      onLeave: (_) => setState(() => _hovered = false),
      onAcceptWithDetails: (details) {
        setState(() => _hovered = false);
        widget.onMoveToFolder(widget.file, details.data);
      },
      builder: (context, candidateData, rejectedData) {
        return AnimatedContainer(
          duration: AppMotion.duration(
            context,
            const Duration(milliseconds: 140),
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: _hovered
                ? Border.all(
                    color: Theme.of(context).colorScheme.primary,
                    width: 2,
                  )
                : null,
          ),
          child: content,
        );
      },
    );
  }
}

class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.files});

  final List<OrganessoniumFile> files;

  @override
  Widget build(BuildContext context) {
    final file = files.first;
    final strings = AppStrings.of(context);
    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 230),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: Theme.of(context).dividerColor),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.28),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.insert_drive_file_outlined, size: 22),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                files.length == 1 ? file.name : strings.itemCount(files.length),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _open(
  BuildContext context,
  OrganessoniumFile file,
  List<OrganessoniumFile> siblings,
) {
  final state = AppScope.read(context);
  if (file.isFolder) {
    state.openFolder(file);
    return;
  }
  Navigator.of(context).push(previewRoute(file: file, files: siblings));
}
