import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../state/app_scope.dart';
import '../../features/library/domain/library_storage_summary.dart';
import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/organessonium_file.dart';
import '../../services/debug_log_service.dart';
import '../../services/picked_file_stager.dart';
import '../../services/preview_diagnostics.dart';
import '../../services/synchronized_device_catalog.dart';
import '../../state/app_state.dart' show AppState, UploadDuplicateAction;
import '../../utils/app_motion.dart';
import '../../utils/file_formatters.dart';
import '../../utils/path_rules.dart';
import '../about/about_screen.dart';
import '../files/file_selection_controller.dart';
import '../files/files_home_screen.dart';
import '../files/folder_destination_screen.dart';
import '../devices/devices_screen.dart';
import '../favorites/favorites_screen.dart';
import '../search/search_screen.dart';

import '../settings/gallery_backup_screen.dart';
import '../settings/settings_screen.dart';
import '../transfers/transfers_screen.dart';
import '../trash/trash_screen.dart';
import '../widgets/drive_panel_clip.dart';
import '../widgets/file_action_sheet.dart';
import '../widgets/folder_listing_switcher.dart';
import '../widgets/opening_logo_target.dart';
import '../widgets/organessonium_logo.dart';
import 'top_bar_scroll_policy.dart';

class OrganessoniumShell extends StatefulWidget {
  const OrganessoniumShell({super.key});

  @override
  State<OrganessoniumShell> createState() => _OrganessoniumShellState();
}

class _OrganessoniumShellState extends State<OrganessoniumShell>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  late final PageController _pageController;
  late final AnimationController _searchIntroController;
  late final AnimationController _searchRouteController;
  late final AnimationController _favoriteFolderMotion;
  late final Animation<double> _favoriteHandoffVisibility;
  final _devicesScreenKey = GlobalKey<DevicesScreenState>();
  final _favoritesScreenKey = GlobalKey<FavoritesScreenState>();
  late final FileSelectionController _selectionController;
  late final _devicesPage = DevicesScreen(
    key: _devicesScreenKey,
    selectionController: _selectionController,
    onFolderChanged: _handleDeviceFolderChanged,
  );
  late final _favoritesPage = _buildFavoritesPage(isActive: false);
  late final _activeFavoritesPage = _buildFavoritesPage(isActive: true);
  OrganessoniumFile? _deviceFolder;
  OrganessoniumFile? _openingFavorite;
  int _index = 0;
  bool _showFab = true;
  bool _searchIntroStarted = false;
  String? _shownStartupError;
  final ValueNotifier<double> _topBarHiddenOffset = ValueNotifier(0);
  String? _lastPath;
  Size? _lastLayoutSize;
  bool? _lastLandscape;
  bool _layoutResetScheduled = false;
  bool _handlingShare = false;
  bool _sharePending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pageController = PageController();
    _searchIntroController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    );
    _searchRouteController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
      reverseDuration: const Duration(milliseconds: 220),
    );
    _favoriteFolderMotion = AnimationController(
      vsync: this,
      duration: AppMotion.folderNavigation,
    )..addListener(_advanceFavoriteFolder);
    _favoriteHandoffVisibility = FolderListingSwitcher.handoffVisibility
        .animate(_favoriteFolderMotion);
    _selectionController = FileSelectionController()
      ..addListener(_handleSelectionChanged);
    PickedFileStager.onSharedFiles(_receiveSharedFiles);
    WidgetsBinding.instance.addPostFrameCallback((_) => _receiveSharedFiles());
  }

  Future<void> _receiveSharedFiles() async {
    if (!mounted) return;
    if (_handlingShare) {
      _sharePending = true;
      return;
    }
    _handlingShare = true;
    try {
      await _run(context, () async {
        final selection = await const PickedFileStager().takeSharedFiles();
        if (!mounted) return;
        if (selection.files.isEmpty && selection.failures.isEmpty) return;
        if (selection.failures.isNotEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                selection.failures
                    .map((file) => '${file.displayName}: ${file.message}')
                    .join('\n'),
              ),
            ),
          );
        }
        if (selection.files.isEmpty) return;
        await OpeningLogoFlightScope.waitForCompletion(context);
        if (!mounted) return;
        final destination = await Navigator.of(context)
            .push<FolderDestinationResult>(
              MaterialPageRoute(
                builder: (_) => const FolderDestinationScreen(
                  action: FolderDestinationAction.upload,
                  entries: [],
                ),
              ),
            );
        if (!mounted || destination == null) return;
        await AppScope.read(context).uploadSharedFiles(
          selection,
          path: destination.path,
          parentFolderId: destination.parentFolderId,
          onDuplicateFiles: (names) => _confirmUploadDuplicates(context, names),
        );
      });
    } finally {
      _handlingShare = false;
      if (_sharePending) {
        _sharePending = false;
        _receiveSharedFiles();
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppScope.read(context);
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height && size.width >= 700;
    final layoutChanged = _lastLayoutSize != null && _lastLayoutSize != size;
    if (!_searchIntroStarted) {
      _searchIntroStarted = true;
      if (AppMotion.reduced(context)) {
        _searchIntroController.value = 1;
      } else {
        _searchIntroController.forward();
      }
    }
    if (layoutChanged ||
        (_lastLandscape != null && _lastLandscape != landscape)) {
      // Clear the scroll-linked transform immediately. During an orientation
      // change the old layout can remain composited for one frame, so leaving
      // the previous offset here exposes the window background above the
      // content before the new dimensions settle.
      _topBarHiddenOffset.value = 0;
      _showFab = true;
      _scheduleLayoutReset();
    }
    _lastLayoutSize = size;
    _lastLandscape = landscape;

    final currentPath = state.currentPath;
    if (_lastPath != null && _lastPath != currentPath) {
      _topBarHiddenOffset.value = 0;
      _showFab = true;
    }
    _lastPath = currentPath;

    final startupError = state.startupError;
    if (startupError != null && startupError != _shownStartupError) {
      _shownStartupError = startupError;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(startupError),
            duration: const Duration(seconds: 10),
            behavior: SnackBarBehavior.floating,
          ),
        );
      });
    }
  }

  void _scheduleLayoutReset() {
    if (_layoutResetScheduled) {
      return;
    }
    _layoutResetScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _layoutResetScheduled = false;
      if (!mounted) {
        return;
      }
      _topBarHiddenOffset.value = 0;
      if (_pageController.hasClients) {
        _pageController.jumpToPage(_index);
      }
    });
  }

  @override
  void dispose() {
    PickedFileStager.onSharedFiles(null);
    WidgetsBinding.instance.removeObserver(this);
    _selectionController
      ..removeListener(_handleSelectionChanged)
      ..dispose();
    _topBarHiddenOffset.dispose();
    _searchIntroController.dispose();
    _searchRouteController.dispose();
    _favoriteFolderMotion.dispose();
    _pageController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      return;
    }
    // Clipboard/document-provider flows can background the activity while a
    // page is scrolled. Reveal the shell chrome when the shell returns, but
    // leave nested routes such as Search untouched.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      _topBarHiddenOffset.value = 0;
      if (!_showFab && !_selectionController.active) {
        setState(() => _showFab = true);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    PreviewDiagnostics.instance.shellBuild();
    DebugLogService.instance.screen = switch (_index) {
      1 => DiagnosticScreen.devices,
      2 => DiagnosticScreen.favorites,
      3 => DiagnosticScreen.transfers,
      _ => DiagnosticScreen.files,
    };
    final state = AppScope.watch(context, AppAspect.navigation);
    AppScope.watch(context, AppAspect.catalog);
    final strings = AppStrings.of(context);
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height && size.width >= 700;
    final view = View.of(context);
    final statusBarInset = view.viewPadding.top / view.devicePixelRatio;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final chromeColor = theme.scaffoldBackgroundColor;
    final overlayBrightness = scheme.brightness == Brightness.dark
        ? Brightness.light
        : Brightness.dark;
    final selectionTabActive = _index <= 2;
    final selectionCount = _selectionController.count;
    final selectionActive = selectionTabActive && selectionCount > 0;
    final selectedItems = selectionActive
        ? (switch (_index) {
                0 => state.files,
                1 =>
                  _devicesScreenKey.currentState?.visibleItems ??
                      const <OrganessoniumFile>[],
                2 =>
                  _favoritesScreenKey.currentState?.visibleItems ??
                      const <OrganessoniumFile>[],
                _ => const <OrganessoniumFile>[],
              })
              .where((entry) => _selectionController.contains(entry.id))
              .toList(growable: false)
        : const <OrganessoniumFile>[];
    final topBarExtent =
        (selectionActive
            ? 68.0
            : landscape
            ? 70.0
            : 76.0) +
        (state.offline ? 30.0 : 0.0);

    final content = _ShellContent(
      pageController: _pageController,
      searchIntroAnimation: _searchIntroController,
      searchRouteAnimation: _searchRouteController,
      favoriteHandoffVisibility: _favoriteHandoffVisibility,
      animateFileFolders:
          _favoriteFolderMotion.isDismissed ||
          _favoriteFolderMotion.isCompleted,
      folderHeader: _folderHeader(state),
      devicesPage: _devicesPage,
      favoritesPage: _index == 2 ? _activeFavoritesPage : _favoritesPage,
      selectionController: _selectionController,
      selectedItems: selectedItems,
      selectionCount: selectionCount,
      index: _index,
      landscape: landscape,
      topBarExtent: topBarExtent,
      topBarHiddenOffset: _topBarHiddenOffset,
      onDirectUserScroll: (delta) =>
          _handleDirectUserScroll(delta, topBarExtent),
      onEnsureTopBarVisible: _ensureTopBarVisible,
      onPageChanged: _handlePageChanged,
      onClearSelection: _selectionController.clear,
      onSelectAll: () {
        final ids = switch (_index) {
          0 => state.selectableItems.map((entry) => entry.id),
          1 =>
            _devicesScreenKey.currentState?.visibleItemIds ?? const <String>[],
          2 =>
            _favoritesScreenKey.currentState?.visibleItemIds ??
                const <String>[],
          _ => const <String>[],
        };
        _selectionController.selectAll(ids);
      },
      onMoveSelected: () => _moveSelected(context, state, selectedItems),
      onSelectionAction: (action) =>
          _handleSelectionAction(context, state, selectedItems, action),
      onMoveToParent: (files) => _moveDraggedToParent(context, state, files),
      onSearch: () => _openSearch(context, state),
      onMenu: () => _scaffoldKey.currentState?.openDrawer(),
    );

    return PopScope(
      canPop:
          !_selectionController.active &&
          !state.demoMode &&
          _index == 0 &&
          state.currentPath == '/',
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          return;
        }
        if (_selectionController.active) {
          _selectionController.clear();
          return;
        }
        if (_openingFavorite != null) {
          _cancelFavoriteFolderMotion();
          return;
        }
        if (state.demoMode) {
          state.exitDemoMode();
          return;
        }
        if (_index == 1 &&
            (_devicesScreenKey.currentState?.navigateUp() ?? false)) {
          return;
        }
        if (_index != 0) {
          _goToPage(0);

          return;
        }
        if (state.currentPath != '/') {
          _backFromFilesFolder(state);
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        drawerEnableOpenDragGesture: true,
        drawerEdgeDragWidth: 40,
        onDrawerChanged: (opened) {
          if (!opened) {
            FocusManager.instance.primaryFocus?.unfocus();
          }
        },
        drawer: _NavigationDrawer(
          onTrash: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const TrashScreen())),
          onSynchronization: () => _openSynchronization(context),
          onSettings: () => _openSettings(context),
          onAbout: () => _openAbout(context),
          onSignOut: () => _confirmSignOut(context, state),
        ),
        body: Focus(
          autofocus: true,
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.delete): () {
                if (selectedItems.isNotEmpty) {
                  _handleSelectionAction(
                    context,
                    state,
                    selectedItems,
                    _SelectionAction.delete,
                  );
                }
              },
              const SingleActivator(
                LogicalKeyboardKey.delete,
                shift: true,
              ): () {
                if (selectedItems.isNotEmpty) {
                  confirmPermanentDeletion(
                    context,
                    selectedItems,
                    onQueued: () => _removeFromSelection(selectedItems),
                  );
                }
              },
            },
            child: AnnotatedRegion<SystemUiOverlayStyle>(
              value: SystemUiOverlayStyle(
                statusBarColor: chromeColor,
                statusBarIconBrightness: overlayBrightness,
                statusBarBrightness: scheme.brightness,
                systemNavigationBarColor: chromeColor,
                systemNavigationBarIconBrightness: overlayBrightness,
                systemStatusBarContrastEnforced: false,
                systemNavigationBarContrastEnforced: false,
              ),
              child: ColoredBox(
                color: chromeColor,
                child: Column(
                  children: [
                    SizedBox(height: statusBarInset),
                    Expanded(
                      child: ClipRect(
                        child: ColoredBox(
                          color: chromeColor,
                          child: landscape
                              ? SafeArea(
                                  top: false,
                                  child: Row(
                                    children: [
                                      _LandscapeNavigationRail(
                                        index: _index,
                                        showTransferActivity:
                                            state.hasActiveTransfers,
                                        showAdd:
                                            _index == 0 && !selectionActive,
                                        onMenu: () => _scaffoldKey.currentState
                                            ?.openDrawer(),
                                        onUpload: () =>
                                            _runUpload(context, state),
                                        onCreateFolder: () =>
                                            _createFolder(context, state),
                                        onCreateMarkdown: () =>
                                            _createMarkdownFile(context, state),
                                        onDestinationSelected:
                                            _handleDestinationSelected,
                                      ),
                                      Expanded(child: content),
                                    ],
                                  ),
                                )
                              : content,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        floatingActionButton:
            !landscape && _index == 0 && _showFab && !selectionActive
            ? _AddFloatingActionButton(
                tooltip: strings.uploadOrCreate,
                uploadLabel: strings.uploadFile,
                folderLabel: strings.createFolder,
                markdownLabel: strings.createMarkdownFile,
                onUpload: () => _runUpload(context, state),
                onCreateFolder: () => _createFolder(context, state),
                onCreateMarkdown: () => _createMarkdownFile(context, state),
              )
            : null,
        floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
        bottomNavigationBar: landscape
            ? null
            : NavigationBar(
                labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                selectedIndex: _index,
                onDestinationSelected: _handleDestinationSelected,
                destinations: [
                  NavigationDestination(
                    icon: const Icon(Icons.folder_outlined),
                    selectedIcon: const Icon(Icons.folder),
                    label: strings.files,
                  ),
                  NavigationDestination(
                    icon: const Icon(Icons.devices_other_outlined),
                    selectedIcon: const Icon(Icons.devices_other),
                    label: strings.devices,
                  ),
                  NavigationDestination(
                    icon: const Icon(Icons.star_border_rounded),
                    selectedIcon: const Icon(Icons.star_rounded),
                    label: strings.favorites,
                  ),
                  NavigationDestination(
                    icon: Badge(
                      isLabelVisible: state.hasActiveTransfers,
                      child: const Icon(Icons.swap_vert_circle_outlined),
                    ),
                    selectedIcon: Badge(
                      isLabelVisible: state.hasActiveTransfers,
                      child: const Icon(Icons.swap_vert_circle),
                    ),
                    label: strings.transfers,
                  ),
                ],
              ),
      ),
    );
  }

  FavoritesScreen _buildFavoritesPage({required bool isActive}) =>
      FavoritesScreen(
        key: _favoritesScreenKey,
        isActive: isActive,
        contentTopPadding: 12,
        selectionController: _selectionController,
        onOpenFolder: _openFavoriteFolder,
      );

  _FolderHeader? _folderHeader(AppState state) {
    final device = _deviceFolder;
    final favorite = _openingFavorite;
    return switch (_index) {
      0 when state.currentPath != '/' => (
        page: 0,
        id: state.currentPath,
        title: PathRules.breadcrumbs(state.currentPath).last,
        onBack: () => _backFromFilesFolder(state),
        onMenu: () {
          final folder = state.currentFolder;
          if (folder != null) {
            showFileActionSheet(context, folder, includePreview: false);
          }
        },
      ),
      1 when device != null => (
        page: 1,
        id: device.id,
        title: device.name,
        onBack: () => _devicesScreenKey.currentState?.navigateUp(),
        onMenu: device.id == SynchronizedDeviceCatalog.legacyPhoneDeviceId
            ? null
            : () => showFileActionSheet(context, device, includePreview: false),
      ),
      2 when favorite != null => (
        page: 2,
        id: PathRules.childPath(
          parentPath: favorite.path,
          childName: favorite.name,
        ),
        title: favorite.name,
        onBack: _cancelFavoriteFolderMotion,
        onMenu: null,
      ),
      _ => null,
    };
  }

  void _backFromFilesFolder(AppState state) {
    _cancelFavoriteFolderMotion();
    state.navigateTo(PathRules.parentOf(state.currentPath));
  }

  void _handleDeviceFolderChanged(OrganessoniumFile? folder) {
    if (identical(_deviceFolder, folder)) return;
    if (_index == 1) {
      setState(() => _deviceFolder = folder);
    } else {
      _deviceFolder = folder;
    }
  }

  void _openFavoriteFolder(OrganessoniumFile folder) {
    if (_openingFavorite != null) return;
    if (AppMotion.reduced(context)) {
      _showFavoriteFolder(folder);
    } else {
      setState(() => _openingFavorite = folder);
      _favoriteFolderMotion.forward(from: 0);
    }
  }

  void _advanceFavoriteFolder() {
    final folder = _openingFavorite;
    if (folder != null &&
        _favoriteFolderMotion.value >= FolderListingSwitcher.handoffPoint) {
      _showFavoriteFolder(folder);
    }
  }

  void _showFavoriteFolder(OrganessoniumFile folder) {
    _selectionController.clear();
    setState(() {
      _openingFavorite = null;
      _index = 0;
      _showFab = true;
    });
    _topBarHiddenOffset.value = 0;
    AppScope.read(context).openFolder(folder);
    if (_pageController.hasClients) _pageController.jumpToPage(0);
  }

  void _cancelFavoriteFolderMotion() {
    if (_openingFavorite != null) setState(() => _openingFavorite = null);
    if (_favoriteFolderMotion.isAnimating) _favoriteFolderMotion.reset();
  }

  void _handleDirectUserScroll(double delta, double topBarExtent) {
    if (_index != 0 || _selectionController.active || delta == 0) {
      return;
    }

    final nextHiddenOffset = nextTopBarHiddenOffset(
      currentOffset: _topBarHiddenOffset.value,
      scrollDelta: delta,
      maxExtent: topBarExtent,
      isDirectUserDrag: true,
      pinned: false,
    );
    final nextFab = _index == 0
        ? delta < 0
              ? true
              : false
        : _showFab;
    if (nextHiddenOffset != _topBarHiddenOffset.value) {
      _topBarHiddenOffset.value = nextHiddenOffset;
    }
    if (nextFab != _showFab) {
      setState(() => _showFab = nextFab);
    }
  }

  void _ensureTopBarVisible() {
    if (_topBarHiddenOffset.value != 0) {
      _topBarHiddenOffset.value = 0;
    }
    if (_index == 0 && !_showFab && !_selectionController.active) {
      setState(() => _showFab = true);
    }
  }

  void _handleDestinationSelected(int value) {
    if (value == _index) {
      if (value == 0) {
        final state = AppScope.read(context);
        if (state.currentPath != '/') {
          _selectionController.clear();
          state.navigateTo('/');
          _ensureTopBarVisible();
        }
      }
      return;
    }
    _goToPage(value);
  }

  void _goToPage(int value) {
    _cancelFavoriteFolderMotion();
    if (value != _index) {
      _selectionController.clear();
    }
    setState(() {
      _index = value;
      _showFab = true;
    });
    _topBarHiddenOffset.value = 0;
    if (AppMotion.reduced(context)) {
      _pageController.jumpToPage(value);
      return;
    }
    _pageController.animateToPage(
      value,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _handleSelectionChanged() {
    if (!mounted) {
      return;
    }
    setState(() {
      _showFab = !_selectionController.active;
    });
    _topBarHiddenOffset.value = 0;
  }

  void _handlePageChanged(int value) {
    // A long-press selection can begin while the PageView gesture arena is
    // still resolving. If a horizontal drag wins that race, do not discard
    // the selection that is already visible. Keep the user on the active tab.
    if (_selectionController.active && value != _index) {
      if (_pageController.hasClients) {
        _pageController.jumpToPage(_index);
      }
      return;
    }
    if (value != _index) {
      _cancelFavoriteFolderMotion();
      _selectionController.clear();
    }
    final showFab = value == 0 && !_selectionController.active;
    if (_index != value || _showFab != showFab) {
      setState(() {
        _index = value;
        _showFab = showFab;
      });
    }
    _topBarHiddenOffset.value = 0;
  }

  Future<void> _moveSelected(
    BuildContext context,
    AppState state,
    List<OrganessoniumFile> selected,
  ) async {
    if (selected.isEmpty) {
      return;
    }
    final destination = await Navigator.of(context)
        .push<FolderDestinationResult>(
          MaterialPageRoute(
            builder: (_) => FolderDestinationScreen(
              action: FolderDestinationAction.move,
              entries: selected,
            ),
          ),
        );
    if (destination == null || !context.mounted) {
      return;
    }
    await _run(context, () async {
      for (final entry in selected) {
        await state.moveEntry(
          entry,
          destination.path,
          destinationFolderId: destination.parentFolderId,
        );
      }
      _selectionController.clear();
    });
  }

  Future<void> _handleSelectionAction(
    BuildContext context,
    AppState state,
    List<OrganessoniumFile> selected,
    _SelectionAction action,
  ) async {
    if (selected.isEmpty) {
      return;
    }
    switch (action) {
      case _SelectionAction.offline:
        final remove = selected
            .where((entry) => entry.isFile)
            .every((entry) => entry.availableOffline);
        await _run(context, () async {
          if (remove) {
            await state.removeOfflineAvailability(selected);
          } else {
            await state.makeAvailableOffline(selected);
          }
          _selectionController.clear();
        });
      case _SelectionAction.favorite:
        final remove = selected.every((entry) => entry.favorite);
        await _run(context, () async {
          await state.setFavorite(selected, !remove);
          _selectionController.clear();
        });
      case _SelectionAction.copy:
        if (selected.any((entry) => entry.isFolder)) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(AppStrings.of(context).selectedFilesOnly)),
          );
          return;
        }
        final destination = await Navigator.of(context)
            .push<FolderDestinationResult>(
              MaterialPageRoute(
                builder: (_) => FolderDestinationScreen(
                  action: FolderDestinationAction.copy,
                  entries: selected,
                ),
              ),
            );
        if (destination == null || !context.mounted) {
          return;
        }
        await _run(context, () async {
          for (final entry in selected) {
            await state.duplicateEntry(
              entry,
              destinationPath: destination.path,
              destinationFolderId: destination.parentFolderId,
            );
          }
          _selectionController.clear();
        });
      case _SelectionAction.download:
        await _run(context, () async {
          await state.downloadEntries(selected);
          _selectionController.clear();
        });
      case _SelectionAction.delete:
        final strings = AppStrings.of(context);
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(strings.moveToTrashAction),
            content: Text(strings.trashConfirmation(selected.length)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(strings.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(strings.moveToTrashAction),
              ),
            ],
          ),
        );
        if (confirmed != true || !context.mounted) {
          return;
        }
        _removeFromSelection(selected);
        await _run(context, () async {
          await state.deleteEntries(selected);
        });
    }
  }

  void _removeFromSelection(List<OrganessoniumFile> entries) {
    final removedIds = entries.map((entry) => entry.id).toSet();
    _selectionController.retain(
      _selectionController.selectedIds.difference(removedIds),
    );
  }

  Future<void> _openSynchronization(BuildContext context) async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const GalleryBackupScreen()));
  }

  Future<void> _openSettings(BuildContext context) async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const _SettingsRoute()));
  }

  Future<void> _openAbout(BuildContext context) async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const AboutScreen()));
  }

  Future<void> _openSearch(BuildContext context, AppState state) async {
    if (_index != 0) {
      _goToPage(0);
    }
    state.setQuery('');
    final reduceMotion = AppMotion.reduced(context);
    if (reduceMotion) {
      _searchRouteController.value = 1;
    } else {
      _searchRouteController.forward();
    }
    try {
      await Navigator.of(context).push(searchRoute(context));
    } finally {
      if (mounted) {
        if (reduceMotion) {
          _searchRouteController.value = 0;
        } else {
          _searchRouteController.reverse();
        }
      }
    }
  }

  Future<void> _runUpload(BuildContext context, AppState state) async {
    await _run(context, () async {
      await state.pickAndUpload(
        onDuplicateFiles: (names) => _confirmUploadDuplicates(context, names),
      );
    });
  }

  Future<Map<String, UploadDuplicateAction>?> _confirmUploadDuplicates(
    BuildContext context,
    List<String> names,
  ) async {
    if (!context.mounted) return null;
    final strings = AppStrings.of(context);
    final decisions = <String, UploadDuplicateAction>{};
    for (var index = 0; index < names.length; index++) {
      if (!context.mounted) return null;
      var applyToRemaining = false;
      final action = await showDialog<UploadDuplicateAction>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: Text(strings.duplicateFilesTitle),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(strings.duplicateFilesMessage),
                    const SizedBox(height: 16),
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.insert_drive_file_outlined),
                      title: Text(names[index], maxLines: 3),
                    ),
                    if (index < names.length - 1)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: applyToRemaining,
                        title: Text(strings.applyToRemainingDuplicates),
                        onChanged: (value) => setDialogState(() {
                          applyToRemaining = value ?? false;
                        }),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(strings.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.of(
                  dialogContext,
                ).pop(UploadDuplicateAction.keepBoth),
                child: Text(strings.keepBothFiles),
              ),
              TextButton(
                onPressed: () => Navigator.of(
                  dialogContext,
                ).pop(UploadDuplicateAction.ignore),
                child: Text(strings.ignoreDuplicateFiles(1)),
              ),
              FilledButton(
                onPressed: () => Navigator.of(
                  dialogContext,
                ).pop(UploadDuplicateAction.replace),
                child: Text(strings.replaceDuplicateFiles(1)),
              ),
            ],
          ),
        ),
      );
      if (action == null) return null;
      decisions[names[index]] = action;
      if (applyToRemaining) {
        for (final name in names.skip(index + 1)) {
          decisions[name] = action;
        }
        break;
      }
    }
    return decisions;
  }

  Future<void> _createFolder(BuildContext context, AppState state) async {
    final strings = AppStrings.of(context);
    var draftName = '';
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(strings.createFolder),
        content: TextField(
          autofocus: true,
          decoration: InputDecoration(labelText: strings.name),
          onChanged: (value) => draftName = value,
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, draftName),
            child: Text(strings.create),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !context.mounted) {
      return;
    }
    await _run(context, () => state.createFolder(name));
  }

  Future<void> _createMarkdownFile(BuildContext context, AppState state) async {
    final strings = AppStrings.of(context);
    final nameController = TextEditingController(
      text: strings.untitledMarkdownFile,
    );
    final contentController = TextEditingController();
    final draft = await showDialog<_MarkdownDraft>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(strings.createMarkdownFile),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: strings.markdownFileName,
                  ),
                  textInputAction: TextInputAction.next,
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: contentController,
                  decoration: InputDecoration(
                    labelText: strings.markdownContent,
                  ),
                  keyboardType: TextInputType.multiline,
                  minLines: 6,
                  maxLines: 12,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(
              context,
              _MarkdownDraft(
                name: nameController.text,
                content: contentController.text,
              ),
            ),
            child: Text(strings.create),
          ),
        ],
      ),
    );
    nameController.dispose();
    contentController.dispose();
    if (draft == null || draft.name.trim().isEmpty || !context.mounted) {
      return;
    }
    await _run(
      context,
      () => state.createMarkdownFile(
        name: draft.name,
        content: draft.content,
        onDuplicateFiles: (names) => _confirmUploadDuplicates(context, names),
      ),
    );
  }

  Future<void> _confirmSignOut(BuildContext context, AppState state) async {
    final strings = AppStrings.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(strings.signOut),
        content: Text(
          Theme.of(context).platform == TargetPlatform.android
              ? strings.signOutClearDataMessage
              : strings.signOutMessage,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(strings.signOut),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    await _run(context, state.signOut);
  }

  Future<void> _moveDraggedToParent(
    BuildContext context,
    AppState state,
    List<OrganessoniumFile> files,
  ) async {
    if (files.isEmpty) {
      return;
    }
    final targetPath = PathRules.parentOf(state.currentPath);
    await _run(context, () async {
      for (final file in files) {
        await state.moveEntry(file, targetPath);
      }
      _goToPage(0);
      state.navigateTo(targetPath);
    });
  }

  Future<void> _run(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (error) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizedError(error, AppStrings.of(context)))),
      );
    }
  }
}

class _MarkdownDraft {
  const _MarkdownDraft({required this.name, required this.content});

  final String name;
  final String content;
}

class _AddFloatingActionButton extends StatefulWidget {
  const _AddFloatingActionButton({
    required this.tooltip,
    required this.uploadLabel,
    required this.folderLabel,
    required this.markdownLabel,
    required this.onUpload,
    required this.onCreateFolder,
    required this.onCreateMarkdown,
  });

  final String tooltip;
  final String uploadLabel;
  final String folderLabel;
  final String markdownLabel;
  final VoidCallback onUpload;
  final VoidCallback onCreateFolder;
  final VoidCallback onCreateMarkdown;

  @override
  State<_AddFloatingActionButton> createState() =>
      _AddFloatingActionButtonState();
}

class _AddFloatingActionButtonState extends State<_AddFloatingActionButton> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = AppMotion.reduced(context);
    final duration = AppMotion.duration(
      context,
      const Duration(milliseconds: 180),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        AnimatedSwitcher(
          duration: duration,
          reverseDuration: AppMotion.duration(
            context,
            const Duration(milliseconds: 130),
          ),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) {
            if (reduceMotion) {
              return child;
            }
            final offset = Tween<Offset>(
              begin: const Offset(0, 0.08),
              end: Offset.zero,
            ).animate(animation);
            return FadeTransition(
              opacity: animation,
              child: SlideTransition(position: offset, child: child),
            );
          },
          child: _open
              ? Column(
                  key: const ValueKey('fab-menu'),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _FabMenuAction(
                      icon: Icons.upload_file_outlined,
                      label: widget.uploadLabel,
                      onPressed: () => _runAction(widget.onUpload),
                    ),
                    const SizedBox(height: 10),
                    _FabMenuAction(
                      icon: Icons.create_new_folder_outlined,
                      label: widget.folderLabel,
                      onPressed: () => _runAction(widget.onCreateFolder),
                    ),
                    const SizedBox(height: 10),
                    _FabMenuAction(
                      icon: Icons.note_add_outlined,
                      label: widget.markdownLabel,
                      onPressed: () => _runAction(widget.onCreateMarkdown),
                    ),
                    const SizedBox(height: 10),
                  ],
                )
              : const SizedBox.shrink(key: ValueKey('fab-menu-empty')),
        ),
        FloatingActionButton(
          heroTag: 'organessonium-add-fab',
          tooltip: _open
              ? MaterialLocalizations.of(context).closeButtonTooltip
              : widget.tooltip,
          onPressed: _toggle,
          child: AnimatedRotation(
            turns: _open ? 0.125 : 0,
            duration: duration,
            curve: Curves.easeOutCubic,
            child: const Icon(Icons.add, size: 30),
          ),
        ),
      ],
    );
  }

  void _toggle() {
    setState(() => _open = !_open);
  }

  void _runAction(VoidCallback action) {
    if (_open) {
      setState(() => _open = false);
    }
    action();
  }
}

class _FabMenuAction extends StatelessWidget {
  const _FabMenuAction({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.secondaryContainer,
      elevation: 3,
      shadowColor: Colors.black.withValues(alpha: 0.22),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(999),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 20,
                color: theme.colorScheme.onSecondaryContainer,
              ),
              const SizedBox(width: 10),
              Text(
                label,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SecondaryContentPanel extends StatelessWidget {
  const _SecondaryContentPanel({
    required this.topInset,
    required this.landscape,
    required this.topBarHiddenOffset,
    required this.onDirectUserScroll,
    required this.onEnsureTopBarVisible,
    required this.child,
    this.contentTopPadding = 12,
  });

  final double topInset;
  final bool landscape;
  final ValueListenable<double> topBarHiddenOffset;
  final ValueChanged<double> onDirectUserScroll;
  final VoidCallback onEnsureTopBarVisible;
  final Widget child;
  final double contentTopPadding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final radius = DrivePanelClip.radiusFor(wide: landscape);
    final margin = DrivePanelClip.marginFor(landscape: landscape);
    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: ValueListenableBuilder<double>(
        valueListenable: topBarHiddenOffset,
        builder: (context, hiddenOffset, panel) {
          final visibleTopInset = (topInset - hiddenOffset)
              .clamp(0.0, topInset)
              .toDouble();
          return Padding(
            padding: EdgeInsets.fromLTRB(
              margin,
              visibleTopInset,
              margin,
              margin,
            ),
            child: panel,
          );
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLowest,
            borderRadius: BorderRadius.all(radius),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.all(radius),
            child: NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (notification.metrics.axis != Axis.vertical) {
                  return false;
                }
                final directDelta = switch (notification) {
                  ScrollUpdateNotification() => directUserScrollDelta(
                    hasDragDetails: notification.dragDetails != null,
                    delta: notification.scrollDelta,
                  ),
                  OverscrollNotification() => directUserScrollDelta(
                    hasDragDetails: notification.dragDetails != null,
                    delta: notification.overscroll,
                  ),
                  _ => null,
                };
                final edge = classifyVerticalScrollEdge(
                  pixels: notification.metrics.pixels,
                  minScrollExtent: notification.metrics.minScrollExtent,
                  maxScrollExtent: notification.metrics.maxScrollExtent,
                );
                if (directDelta != null) {
                  onDirectUserScroll(directDelta);
                }
                if (notification is ScrollEndNotification &&
                    (edge == VerticalScrollEdge.top ||
                        edge == VerticalScrollEdge.topOverscroll)) {
                  onEnsureTopBarVisible();
                }
                return false;
              },
              child: Padding(
                padding: EdgeInsets.only(top: contentTopPadding),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShellContent extends StatelessWidget {
  const _ShellContent({
    required this.pageController,
    required this.searchIntroAnimation,
    required this.searchRouteAnimation,
    required this.favoriteHandoffVisibility,
    required this.animateFileFolders,
    required this.folderHeader,
    required this.devicesPage,
    required this.favoritesPage,
    required this.selectionController,
    required this.selectedItems,
    required this.selectionCount,
    required this.index,
    required this.landscape,
    required this.topBarExtent,
    required this.topBarHiddenOffset,
    required this.onDirectUserScroll,
    required this.onEnsureTopBarVisible,
    required this.onPageChanged,
    required this.onClearSelection,
    required this.onSelectAll,
    required this.onMoveSelected,
    required this.onSelectionAction,
    required this.onMoveToParent,
    required this.onSearch,
    required this.onMenu,
  });

  final PageController pageController;
  final Animation<double> searchIntroAnimation;
  final Animation<double> searchRouteAnimation;
  final Animation<double> favoriteHandoffVisibility;
  final bool animateFileFolders;
  final _FolderHeader? folderHeader;
  final Widget devicesPage;
  final Widget favoritesPage;
  final FileSelectionController selectionController;
  final List<OrganessoniumFile> selectedItems;
  final int selectionCount;
  final int index;
  final bool landscape;
  final double topBarExtent;
  final ValueListenable<double> topBarHiddenOffset;
  final ValueChanged<double> onDirectUserScroll;
  final VoidCallback onEnsureTopBarVisible;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onClearSelection;
  final VoidCallback onSelectAll;
  final VoidCallback onMoveSelected;
  final ValueChanged<_SelectionAction> onSelectionAction;
  final ValueChanged<List<OrganessoniumFile>> onMoveToParent;
  final VoidCallback onSearch;
  final VoidCallback onMenu;

  @override
  Widget build(BuildContext context) {
    final state = AppScope.read(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selectionTabActive = index <= 2;
    final selectionActive = selectionTabActive && selectionCount > 0;
    final warmAdjacentPages =
        !selectionActive &&
        !state.startupLoading &&
        OpeningLogoFlightScope.maybeOf(context)?.active != true;
    final top = selectionActive
        ? _SelectionTopBar(
            items: selectedItems,
            selectedCount: selectionCount,
            onClose: onClearSelection,
            onSelectAll: onSelectAll,
            onMove: onMoveSelected,
            onAction: onSelectionAction,
          )
        : _FolderNavigationHeader(
            folder: folderHeader,
            pageController: pageController,
            duration: AppMotion.duration(context, AppMotion.folderNavigation),
            searchBar: (progress) => _DriveSearchBar(
              onMenu: onMenu,
              onSearch: onSearch,
              searchIntroAnimation: searchIntroAnimation,
              searchRouteAnimation: searchRouteAnimation,
              landscape: landscape,
              folderProgress: progress,
            ),
            folderBar: (folder) => _FolderTopBar(
              title: folder.title,
              folderKey: folder.id,
              onBack: folder.onBack,
              onMoveToParent: folder.page == 0 ? onMoveToParent : null,
              onSearch: onSearch,
              onMenu: folder.onMenu,
            ),
          );

    final topBarContentExtent = topBarExtent - (state.offline ? 30.0 : 0.0);
    final header = KeyedSubtree(
      key: ValueKey<Object>((landscape, scheme.brightness)),
      child: ColoredBox(
        color: theme.scaffoldBackgroundColor,
        child: Column(
          children: [
            SizedBox(height: topBarContentExtent, child: top),
            _OfflineBanner(visible: state.offline),
          ],
        ),
      ),
    );
    final scrollBehavior = ScrollConfiguration.of(context);

    return Stack(
      clipBehavior: Clip.hardEdge,
      children: [
        FolderListingSwitcher.fadeAndScale(
          ScrollConfiguration(
            behavior: scrollBehavior.copyWith(
              dragDevices: {
                ...scrollBehavior.dragDevices,
                PointerDeviceKind.mouse,
              },
            ),
            child: PageView(
              controller: pageController,
              allowImplicitScrolling: warmAdjacentPages,
              // One pixel lays out each neighbor at rest. It avoids bringing
              // a third page into layout halfway through a drag.
              scrollCacheExtent: ScrollCacheExtent.pixels(
                warmAdjacentPages ? 1 : 0,
              ),
              physics: selectionTabActive && selectionController.active
                  ? const NeverScrollableScrollPhysics()
                  : null,
              scrollBehavior: _PageViewScrollBehavior(
                margin: DrivePanelClip.marginFor(landscape: landscape),
                radius: DrivePanelClip.radiusFor(
                  wide:
                      landscape ||
                      (index == 0 && MediaQuery.sizeOf(context).width >= 700),
                ),
                topInset: topBarExtent,
                hiddenOffset: topBarHiddenOffset,
              ),
              onPageChanged: onPageChanged,
              children: [
                FilesHomeScreen(
                  isActive: index == 0,
                  animateFolderChanges: animateFileFolders,
                  selectionController: selectionController,
                  topContentInset: topBarExtent,
                  topBarHiddenOffset: topBarHiddenOffset,
                  onDirectUserScroll: onDirectUserScroll,
                  onEnsureTopBarVisible: onEnsureTopBarVisible,
                ),
                _SecondaryContentPanel(
                  topInset: topBarExtent,
                  landscape: landscape,
                  topBarHiddenOffset: topBarHiddenOffset,
                  onDirectUserScroll: onDirectUserScroll,
                  onEnsureTopBarVisible: onEnsureTopBarVisible,
                  child: devicesPage,
                ),
                _SecondaryContentPanel(
                  topInset: topBarExtent,
                  landscape: landscape,
                  topBarHiddenOffset: topBarHiddenOffset,
                  onDirectUserScroll: onDirectUserScroll,
                  onEnsureTopBarVisible: onEnsureTopBarVisible,
                  contentTopPadding: 0,
                  child: favoritesPage,
                ),
                _SecondaryContentPanel(
                  topInset: topBarExtent,
                  landscape: landscape,
                  topBarHiddenOffset: topBarHiddenOffset,
                  onDirectUserScroll: onDirectUserScroll,
                  onEnsureTopBarVisible: onEnsureTopBarVisible,
                  child: const TransfersScreen(),
                ),
              ],
            ),
          ),
          favoriteHandoffVisibility,
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: topBarExtent,
          child: ValueListenableBuilder<double>(
            valueListenable: topBarHiddenOffset,
            child: RepaintBoundary(child: header),
            builder: (context, hiddenOffset, child) {
              final effectiveOffset = selectionActive ? 0.0 : hiddenOffset;
              return Transform.translate(
                offset: Offset(0, -effectiveOffset),
                child: child,
              );
            },
          ),
        ),
      ],
    );
  }
}

class _PageViewScrollBehavior extends ScrollBehavior {
  const _PageViewScrollBehavior({
    required this.margin,
    required this.radius,
    required this.topInset,
    required this.hiddenOffset,
  });

  final double margin;
  final Radius radius;
  final double topInset;
  final ValueListenable<double> hiddenOffset;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (axisDirectionToAxis(details.direction) == Axis.horizontal) {
      return _TabOverscrollFeedback(
        direction: details.direction,
        margin: margin,
        radius: radius,
        topInset: topInset,
        hiddenOffset: hiddenOffset,
        child: child,
      );
    }
    return ScrollConfiguration.of(
      context,
    ).buildOverscrollIndicator(context, child, details);
  }

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    return ScrollConfiguration.of(
      context,
    ).buildScrollbar(context, child, details);
  }

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    return ScrollConfiguration.of(context).getScrollPhysics(context);
  }
}

class _TabOverscrollFeedback extends StatefulWidget {
  const _TabOverscrollFeedback({
    required this.direction,
    required this.margin,
    required this.radius,
    required this.topInset,
    required this.hiddenOffset,
    required this.child,
  });

  final AxisDirection direction;
  final double margin;
  final Radius radius;
  final double topInset;
  final ValueListenable<double> hiddenOffset;
  final Widget child;

  @override
  State<_TabOverscrollFeedback> createState() => _TabOverscrollFeedbackState();
}

class _TabOverscrollFeedbackState extends State<_TabOverscrollFeedback> {
  final _glowTarget = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 &&
                notification.metrics.axis == Axis.horizontal) {
              // Feed the standard glow without clipping or resizing the pager.
              notification.dispatch(_glowTarget.currentContext);
            }
            return false;
          },
          child: widget.child,
        ),
        IgnorePointer(
          child: DrivePanelClip(
            margin: widget.margin,
            radius: widget.radius,
            topInset: widget.topInset,
            hiddenOffset: widget.hiddenOffset,
            child: NotificationListener<ScrollNotification>(
              onNotification: (_) => true,
              child: GlowingOverscrollIndicator(
                axisDirection: widget.direction,
                color: Theme.of(context).colorScheme.secondary,
                child: SizedBox.expand(key: _glowTarget),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

typedef _FolderHeader = ({
  int page,
  String id,
  String title,
  VoidCallback onBack,
  VoidCallback? onMenu,
});

class _FolderNavigationHeader extends StatefulWidget {
  const _FolderNavigationHeader({
    required this.folder,
    required this.pageController,
    required this.duration,
    required this.searchBar,
    required this.folderBar,
  });

  final _FolderHeader? folder;
  final PageController pageController;
  final Duration duration;
  final Widget Function(double progress) searchBar;
  final Widget Function(_FolderHeader folder) folderBar;

  @override
  State<_FolderNavigationHeader> createState() =>
      _FolderNavigationHeaderState();
}

class _FolderNavigationHeaderState extends State<_FolderNavigationHeader> {
  late _FolderHeader? _lastFolder = widget.folder;

  @override
  void didUpdateWidget(covariant _FolderNavigationHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep the departing folder title visible while the header folds back.
    _lastFolder = widget.folder ?? _lastFolder;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.pageController;
    final folder = _lastFolder;
    final inFolder = widget.folder != null;
    final background = Theme.of(context).scaffoldBackgroundColor;
    return LayoutBuilder(
      builder: (context, constraints) => TweenAnimationBuilder<double>(
        tween: Tween<double>(end: inFolder ? 1 : 0),
        duration: widget.duration,
        curve: Curves.easeInOutCubic,
        child: folder == null ? null : widget.folderBar(folder),
        builder: (context, progress, folderBar) => AnimatedBuilder(
          animation: controller,
          child: folderBar,
          builder: (context, folderBar) {
            final page = controller.hasClients
                ? controller.page ?? controller.initialPage.toDouble()
                : controller.initialPage.toDouble();
            final pageOffset = (page - (folder?.page ?? page)).clamp(-1.0, 1.0);
            final onFolderPage = pageOffset == 0;
            final folderInteractive = inFolder && pageOffset.abs() < 0.5;
            return Stack(
              fit: StackFit.expand,
              clipBehavior: Clip.hardEdge,
              children: [
                ExcludeSemantics(
                  excluding: folderInteractive,
                  child: IgnorePointer(
                    ignoring: folderInteractive,
                    child: widget.searchBar(onFolderPage ? progress : 0),
                  ),
                ),
                if (progress > 0 && pageOffset.abs() < 1)
                  Transform.translate(
                    offset: Offset(-constraints.maxWidth * pageOffset, 0),
                    child: ColoredBox(
                      color: onFolderPage ? Colors.transparent : background,
                      child: ExcludeSemantics(
                        excluding: !folderInteractive,
                        child: IgnorePointer(
                          ignoring: !folderInteractive,
                          child: Opacity(
                            opacity: Curves.easeIn.transform(progress),
                            child: Transform.translate(
                              offset: Offset(12 * (1 - progress), 0),
                              child: folderBar,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

enum _SelectionAction { offline, favorite, copy, download, delete }

class _SelectionTopBar extends StatelessWidget {
  const _SelectionTopBar({
    required this.items,
    required this.selectedCount,
    required this.onClose,
    required this.onSelectAll,
    required this.onMove,
    required this.onAction,
  });

  final List<OrganessoniumFile> items;
  final int selectedCount;
  final VoidCallback onClose;
  final VoidCallback onSelectAll;
  final VoidCallback onMove;
  final ValueChanged<_SelectionAction> onAction;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final allFavorite =
        items.isNotEmpty && items.every((item) => item.favorite);
    final fileItems = items
        .where((item) => item.isFile)
        .toList(growable: false);
    final allOffline =
        fileItems.isNotEmpty &&
        fileItems.every((item) => item.availableOffline);
    final canCopy = items.every((item) => item.isFile);

    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SizedBox(
        height: 68,
        child: Row(
          children: [
            const SizedBox(width: 4),
            IconButton(
              tooltip: strings.cancel,
              onPressed: onClose,
              icon: const Icon(Icons.close),
            ),
            Expanded(
              child: Text(
                strings.selectedCount(selectedCount),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            IconButton(
              tooltip: strings.selectAll,
              onPressed: onSelectAll,
              icon: const Icon(Icons.select_all),
            ),
            IconButton(
              tooltip: strings.move,
              onPressed: onMove,
              icon: const Icon(Icons.drive_file_move_outlined),
            ),
            PopupMenuButton<_SelectionAction>(
              tooltip: strings.moreOptions,
              onSelected: onAction,
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: _SelectionAction.offline,
                  enabled: fileItems.isNotEmpty,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      allOffline
                          ? Icons.offline_pin_outlined
                          : Icons.cloud_download_outlined,
                    ),
                    title: Text(
                      allOffline
                          ? strings.removeOfflineAvailability
                          : strings.makeAvailableOffline,
                    ),
                  ),
                ),
                PopupMenuItem(
                  value: _SelectionAction.favorite,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      allFavorite ? Icons.star_outline : Icons.star_border,
                    ),
                    title: Text(
                      allFavorite
                          ? strings.removeFromFavorites
                          : strings.addToFavorites,
                    ),
                  ),
                ),
                PopupMenuItem(
                  value: _SelectionAction.copy,
                  enabled: canCopy,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.content_copy_outlined),
                    title: Text(strings.makeCopy),
                  ),
                ),
                PopupMenuItem(
                  value: _SelectionAction.download,
                  enabled: items.isNotEmpty,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.download_outlined),
                    title: Text(strings.download),
                  ),
                ),
                PopupMenuItem(
                  value: _SelectionAction.delete,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.delete_outline),
                    title: Text(strings.moveToTrashAction),
                  ),
                ),
              ],
            ),
            const SizedBox(width: 4),
          ],
        ),
      ),
    );
  }
}

class _LandscapeNavigationRail extends StatelessWidget {
  const _LandscapeNavigationRail({
    required this.index,
    required this.showTransferActivity,
    required this.showAdd,
    required this.onMenu,
    required this.onUpload,
    required this.onCreateFolder,
    required this.onCreateMarkdown,
    required this.onDestinationSelected,
  });

  final int index;
  final bool showTransferActivity;
  final bool showAdd;
  final VoidCallback onMenu;
  final VoidCallback onUpload;
  final VoidCallback onCreateFolder;
  final VoidCallback onCreateMarkdown;
  final ValueChanged<int> onDestinationSelected;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 520;
        return SizedBox(
          width: compact ? 72 : 76,
          child: ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Column(
              children: [
                SizedBox(
                  height: compact ? 48 : 56,
                  child: Center(
                    child: IconButton(
                      tooltip: strings.menu,
                      onPressed: onMenu,
                      icon: const Icon(Icons.menu, size: 28),
                    ),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _LandscapeRailItem(
                          compact: compact,
                          selected: index == 0,
                          icon: Icons.folder_outlined,
                          selectedIcon: Icons.folder,
                          label: strings.files,
                          onTap: () => onDestinationSelected(0),
                        ),
                        SizedBox(height: compact ? 2 : 8),
                        _LandscapeRailItem(
                          compact: compact,
                          selected: index == 1,
                          icon: Icons.devices_other_outlined,
                          selectedIcon: Icons.devices_other,
                          label: strings.devices,
                          onTap: () => onDestinationSelected(1),
                        ),
                        SizedBox(height: compact ? 2 : 8),
                        _LandscapeRailItem(
                          compact: compact,
                          selected: index == 2,
                          icon: Icons.star_border_rounded,
                          selectedIcon: Icons.star_rounded,
                          label: strings.favorites,
                          onTap: () => onDestinationSelected(2),
                        ),
                        SizedBox(height: compact ? 2 : 8),
                        _LandscapeRailItem(
                          compact: compact,
                          selected: index == 3,
                          icon: Icons.swap_vert_circle_outlined,
                          selectedIcon: Icons.swap_vert_circle,
                          label: strings.transfers,
                          showBadge: showTransferActivity,
                          onTap: () => onDestinationSelected(3),
                        ),
                      ],
                    ),
                  ),
                ),
                SizedBox(
                  height: compact ? 60 : 72,
                  child: Center(
                    child: Visibility(
                      visible: showAdd,
                      maintainAnimation: true,
                      maintainSize: true,
                      maintainState: true,
                      child: _RailAddButton(
                        compact: compact,
                        tooltip: strings.uploadOrCreate,
                        uploadLabel: strings.uploadFile,
                        folderLabel: strings.createFolder,
                        markdownLabel: strings.createMarkdownFile,
                        onUpload: onUpload,
                        onCreateFolder: onCreateFolder,
                        onCreateMarkdown: onCreateMarkdown,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _LandscapeRailItem extends StatelessWidget {
  const _LandscapeRailItem({
    required this.compact,
    required this.selected,
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.onTap,
    this.showBadge = false,
  });

  final bool compact;
  final bool selected;
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final VoidCallback onTap;
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final iconColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    final textColor = selected ? scheme.primary : scheme.onSurfaceVariant;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: SizedBox(
        width: compact ? 68 : 72,
        height: compact ? 64 : 74,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              duration: AppMotion.duration(
                context,
                const Duration(milliseconds: 160),
              ),
              width: compact ? 58 : 64,
              height: compact ? 34 : 36,
              decoration: BoxDecoration(
                color: selected
                    ? scheme.secondaryContainer
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Center(
                child: Badge(
                  isLabelVisible: showBadge,
                  child: Icon(
                    selected ? selectedIcon : icon,
                    color: iconColor,
                    size: compact ? 24 : 26,
                  ),
                ),
              ),
            ),
            SizedBox(height: compact ? 4 : 6),
            Text(
              label,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: textColor,
                fontWeight: selected ? FontWeight.w800 : FontWeight.w700,
                fontSize: compact ? 11 : 12,
                height: 1.05,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _RailAddAction { upload, folder, markdown }

class _RailAddButton extends StatelessWidget {
  const _RailAddButton({
    required this.compact,
    required this.tooltip,
    required this.uploadLabel,
    required this.folderLabel,
    required this.markdownLabel,
    required this.onUpload,
    required this.onCreateFolder,
    required this.onCreateMarkdown,
  });

  final bool compact;
  final String tooltip;
  final String uploadLabel;
  final String folderLabel;
  final String markdownLabel;
  final VoidCallback onUpload;
  final VoidCallback onCreateFolder;
  final VoidCallback onCreateMarkdown;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopupMenuButton<_RailAddAction>(
      tooltip: tooltip,
      position: PopupMenuPosition.over,
      onSelected: (action) {
        final callback = switch (action) {
          _RailAddAction.upload => onUpload,
          _RailAddAction.folder => onCreateFolder,
          _RailAddAction.markdown => onCreateMarkdown,
        };
        callback();
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _RailAddAction.upload,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.upload_file_outlined),
            title: Text(uploadLabel),
          ),
        ),
        PopupMenuItem(
          value: _RailAddAction.folder,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.create_new_folder_outlined),
            title: Text(folderLabel),
          ),
        ),
        PopupMenuItem(
          value: _RailAddAction.markdown,
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.note_add_outlined),
            title: Text(markdownLabel),
          ),
        ),
      ],
      child: Material(
        color: scheme.primaryContainer,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: SizedBox.square(
          dimension: compact ? 46 : 52,
          child: Icon(Icons.add, color: scheme.onPrimaryContainer, size: 28),
        ),
      ),
    );
  }
}

class _DriveSearchBar extends StatelessWidget {
  const _DriveSearchBar({
    required this.onMenu,
    required this.onSearch,
    required this.searchIntroAnimation,
    required this.searchRouteAnimation,
    required this.landscape,
    required this.folderProgress,
  });

  final VoidCallback onMenu;
  final VoidCallback onSearch;
  final Animation<double> searchIntroAnimation;
  final Animation<double> searchRouteAnimation;
  final bool landscape;
  final double folderProgress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = AppStrings.of(context);
    final foreground = theme.colorScheme.onSurfaceVariant.withValues(
      alpha: 0.92,
    );
    final pillFraction = 1 - folderProgress;
    final searchOpacity = 1 - Curves.easeOut.transform(folderProgress);
    return AnimatedBuilder(
      animation: searchRouteAnimation,
      builder: (context, child) {
        final progress = searchRouteAnimation.value.clamp(0.0, 1.0);
        final chromeOpacity = (1 - progress) * searchOpacity;
        final searchLeft = landscape ? 16.0 : 62 - 54 * progress;
        final searchRight = landscape ? 64 - 48 * progress : 60 - 46 * progress;
        return Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            if (!landscape)
              Positioned(
                top: 12,
                left: 8 - 56 * progress,
                child: IgnorePointer(
                  ignoring: progress > 0,
                  child: Opacity(
                    opacity: chromeOpacity,
                    child: IconButton(
                      tooltip: strings.menu,
                      onPressed: onMenu,
                      color: foreground,
                      icon: const Icon(Icons.menu, size: 30),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: (landscape ? 11.0 : 12.0) * pillFraction,
              bottom: (landscape ? 11.0 : 8.0) * pillFraction,
              left: searchLeft * pillFraction,
              right: searchRight * pillFraction,
              child: Material(
                // Bounds and corners are already interpolated by the folder header.
                animationDuration: Duration.zero,
                color: Color.lerp(
                  theme.colorScheme.surfaceContainerHigh,
                  theme.scaffoldBackgroundColor,
                  folderProgress,
                ),
                borderRadius: BorderRadius.circular(
                  (landscape ? 24.0 : 28.0) * pillFraction,
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onSearch,
                  child: Opacity(
                    opacity: searchOpacity,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Row(
                        children: [
                          Icon(Icons.search, color: foreground, size: 26),
                          const SizedBox(width: 14),
                          Expanded(
                            child: _SearchIntroLabel(
                              animation: searchIntroAnimation,
                              finalLabel: strings.searchDrive,
                              foreground: foreground,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: landscape ? 19 : 24,
              right: landscape ? 16 - 48 * progress : 14 - 54 * progress,
              child: IgnorePointer(
                ignoring: progress > 0,
                child: Opacity(
                  opacity: chromeOpacity,
                  child: OpeningLogoTarget(
                    child: OrganessoniumLogo(size: 32, color: foreground),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _SearchIntroLabel extends StatelessWidget {
  const _SearchIntroLabel({
    required this.animation,
    required this.finalLabel,
    required this.foreground,
  });

  static const _introLabel = 'By Matehfields';

  final Animation<double> animation;
  final String finalLabel;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brandColor = scheme.brightness == Brightness.dark
        ? const Color(0xFFC4B5FD)
        : const Color(0xFF6750A4);
    final textStyle = TextStyle(color: foreground, fontSize: 16);
    List<Text> glyphs(String text) => [
      for (final rune in text.runes)
        Text(String.fromCharCode(rune), style: textStyle),
    ];
    final introGlyphs = glyphs(_introLabel);
    final finalGlyphs = glyphs(finalLabel);
    final introEnd = 0.26 + ((introGlyphs.length - 1) * 0.012) + 0.28;
    final finalEnd = 0.56 + ((finalGlyphs.length - 1) * 0.008) + 0.20;

    return Semantics(
      label: finalLabel,
      child: ExcludeSemantics(
        child: ClipRect(
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: animation,
              child: Align(
                alignment: Alignment.centerLeft,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: finalGlyphs,
                  ),
                ),
              ),
              builder: (context, child) {
                final value = animation.value;
                if (value >= finalEnd) return child!;

                return Stack(
                  fit: StackFit.expand,
                  alignment: Alignment.centerLeft,
                  children: [
                    if (value < introEnd)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _buildGlyphLine(
                          glyphs: introGlyphs,
                          timeline: value,
                          entering: false,
                          accentColor: brandColor,
                        ),
                      ),
                    if (value > 0.56)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _buildGlyphLine(
                          glyphs: finalGlyphs,
                          timeline: value,
                          entering: true,
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGlyphLine({
    required List<Text> glyphs,
    required double timeline,
    required bool entering,
    Color? accentColor,
  }) {
    final auraCycle = (timeline / 0.52).clamp(0.0, 1.0).toDouble();
    final auraPulse = 0.55 + (0.45 * math.sin(math.pi * auraCycle));
    final accentStyle = accentColor == null
        ? null
        : glyphs.first.style!.copyWith(
            color: accentColor,
            fontWeight: FontWeight.w600,
            shadows: [
              Shadow(
                color: accentColor.withValues(alpha: 0.18 + (0.10 * auraPulse)),
                blurRadius: 6.0 + (4.0 * auraPulse),
              ),
            ],
          );

    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: List.generate(glyphs.length, (index) {
          final start = entering
              ? 0.56 + (index * 0.008)
              : 0.26 + (index * 0.012);
          final duration = entering ? 0.20 : 0.28;
          final rawProgress = ((timeline - start) / duration)
              .clamp(0.0, 1.0)
              .toDouble();
          final progress = entering
              ? Curves.easeOutCubic.transform(rawProgress)
              : Curves.easeInOutCubic.transform(rawProgress);
          final travel = entering ? 1.0 - progress : progress;
          final opacity = entering ? progress : 1.0 - progress;
          final direction = index.isEven ? -1.0 : 1.0;
          final verticalDirection = ((index % 3) - 1).toDouble();
          final rotation = entering
              ? -(math.pi / 2.0) * (1.0 - progress)
              : (math.pi / 2.0) * progress;
          final scale = entering
              ? 0.82 + (0.18 * progress)
              : 1.0 - (0.12 * progress);
          final glyph = accentStyle != null && index >= 3
              ? Text(glyphs[index].data!, style: accentStyle)
              : glyphs[index];
          if (travel == 0) return glyph;
          if (opacity == 0) return Opacity(opacity: 0, child: glyph);

          final perspective = Matrix4.identity()
            ..setEntry(3, 2, 0.0014)
            ..rotateY(rotation)
            ..scaleByDouble(scale, scale, 1, 1);
          // The flip and scale share the glyph's center. Apply the translation
          // outside that perspective, just as the separate transforms did.
          final transform = Matrix4.translationValues(
            direction * 4.0 * travel,
            verticalDirection * 5.0 * travel,
            0,
          )..multiply(perspective);
          return Opacity(
            opacity: opacity,
            child: Transform(
              alignment: Alignment.center,
              transform: transform,
              child: glyph,
            ),
          );
        }),
      ),
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({required this.visible});

  final bool visible;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    return AnimatedContainer(
      duration: AppMotion.duration(context, const Duration(milliseconds: 180)),
      height: visible ? 30 : 0,
      curve: Curves.easeOutCubic,
      child: ClipRect(
        child: Align(
          alignment: Alignment.topCenter,
          child: Container(
            height: 30,
            width: double.infinity,
            alignment: Alignment.center,
            color: theme.colorScheme.surfaceContainerHighest.withValues(
              alpha: 0.62,
            ),
            child: Text(
              strings.offlineView,
              style: TextStyle(
                color: theme.colorScheme.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SettingsRoute extends StatelessWidget {
  const _SettingsRoute();

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(strings.settings)),
      body: const SafeArea(child: SettingsScreen()),
    );
  }
}

class _FolderTopBar extends StatefulWidget {
  const _FolderTopBar({
    required this.title,
    required this.folderKey,
    required this.onBack,
    required this.onMoveToParent,
    required this.onSearch,
    required this.onMenu,
  });

  final String title;
  final String folderKey;
  final VoidCallback onBack;
  final ValueChanged<List<OrganessoniumFile>>? onMoveToParent;
  final VoidCallback onSearch;
  final VoidCallback? onMenu;

  @override
  State<_FolderTopBar> createState() => _FolderTopBarState();
}

class _FolderTopBarState extends State<_FolderTopBar> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
      child: Row(
        children: [
          DragTarget<List<OrganessoniumFile>>(
            onWillAcceptWithDetails: (details) =>
                details.data.isNotEmpty && widget.onMoveToParent != null,
            onMove: (_) {
              if (!_hovered) {
                setState(() => _hovered = true);
              }
            },
            onLeave: (_) => setState(() => _hovered = false),
            onAcceptWithDetails: (details) {
              setState(() => _hovered = false);
              widget.onMoveToParent?.call(details.data);
            },
            builder: (context, candidateData, rejectedData) {
              final color = Theme.of(context).colorScheme.primary;
              return AnimatedContainer(
                duration: AppMotion.duration(
                  context,
                  const Duration(milliseconds: 140),
                ),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _hovered ? color.withValues(alpha: 0.16) : null,
                  border: _hovered ? Border.all(color: color, width: 2) : null,
                ),
                child: IconButton(
                  tooltip: strings.back,
                  onPressed: widget.onBack,
                  icon: const Icon(Icons.arrow_back, size: 28),
                ),
              );
            },
          ),
          Expanded(
            child: AnimatedSwitcher(
              duration: AppMotion.duration(context, AppMotion.folderNavigation),
              child: Align(
                key: ValueKey(widget.folderKey),
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: strings.search,
            onPressed: widget.onSearch,
            icon: const Icon(Icons.search, size: 30),
          ),
          IconButton(
            tooltip: strings.moreOptions,
            onPressed: widget.onMenu,
            icon: const Icon(
              Symbols.more_vert_rounded,
              size: 28,
              fill: 0,
              weight: 400,
              opticalSize: 24,
            ),
          ),
        ],
      ),
    );
  }
}

class _NavigationDrawer extends StatelessWidget {
  const _NavigationDrawer({
    required this.onTrash,
    required this.onSynchronization,
    required this.onSettings,
    required this.onAbout,
    required this.onSignOut,
  });

  final VoidCallback onSynchronization;
  final VoidCallback onTrash;
  final VoidCallback onSettings;
  final VoidCallback onAbout;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final state = AppScope.watch(context, AppAspect.librarySummary);
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.drawer);
    final summary = state.librarySummary;
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                    child: Row(
                      children: [
                        const OrganessoniumLogo(size: 26),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Text(
                            strings.appName,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  _LibrarySummaryPanel(summary: summary, state: state),
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(
                      Symbols.delete_rounded,
                      fill: 0,
                      weight: 400,
                      opticalSize: 24,
                    ),
                    title: Text(strings.trash),
                    onTap: () {
                      Navigator.of(context).pop();
                      onTrash();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Symbols.cloud_sync_rounded),
                    title: Text(strings.synchronization),
                    onTap: () {
                      Navigator.of(context).pop();
                      onSynchronization();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.settings_outlined),
                    title: Text(strings.settings),
                    onTap: () {
                      Navigator.of(context).pop();
                      onSettings();
                    },
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: Text(strings.about),
              onTap: () {
                Navigator.of(context).pop();
                onAbout();
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: Text(strings.signOut),
              onTap: () {
                Navigator.of(context).pop();
                onSignOut();
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _LibrarySummaryPanel extends StatefulWidget {
  const _LibrarySummaryPanel({required this.summary, required this.state});

  final LibraryStorageSummary summary;
  final AppState state;

  @override
  State<_LibrarySummaryPanel> createState() => _LibrarySummaryPanelState();
}

class _LibrarySummaryPanelState extends State<_LibrarySummaryPanel>
    with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  bool get _readingServer =>
      widget.state.librarySummaryLoading &&
      !widget.state.librarySummaryReadingLocal;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateRotation();
  }

  @override
  void didUpdateWidget(covariant _LibrarySummaryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateRotation();
  }

  void _updateRotation() {
    if (widget.state.librarySummaryLoading && !AppMotion.reduced(context)) {
      if (!_rotation.isAnimating) _rotation.repeat();
    } else {
      _rotation.reset();
    }
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final summary = widget.summary;
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final typeCounts = summary.typeCounts.take(12).toList();
    final readingLocalSerials =
        state.librarySummaryReadingLocal ||
        (state.startupLoading &&
            state.settings.isConfigured &&
            !state.demoMode);
    final summaryLoading = readingLocalSerials || _readingServer;

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            strings.libraryOverview,
            style: theme.textTheme.labelLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              if (summaryLoading)
                RotationTransition(
                  turns: _rotation,
                  child: Icon(
                    Icons.autorenew,
                    color: theme.colorScheme.primary,
                    size: 20,
                  ),
                )
              else
                Icon(
                  Icons.cloud_done_outlined,
                  color: theme.colorScheme.primary,
                  size: 20,
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _readingServer
                      ? strings.readingServerFiles
                      : readingLocalSerials
                      ? strings.readingLocalSerials
                      : strings.itemCount(summary.totalItems),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (summaryLoading) ...[
            const SizedBox(height: 8),
            Text(strings.itemCount(summary.totalItems)),
          ],
          if (state.settings.isConfigured &&
              !state.demoMode &&
              !state.hasCompleteLibrarySummary &&
              !summaryLoading)
            Text(
              strings.libraryCountsPartial,
              style: theme.textTheme.labelMedium,
            ),
          ...[
            const SizedBox(height: 12),
            _SummaryMetric(
              label: strings.storageUsed,
              value: FileFormatters.bytes(summary.totalBytes),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _PlainSummaryChip(
                  icon: Icons.folder_outlined,
                  label: strings.folders,
                  value: summary.folderCount,
                ),
                _PlainSummaryChip(
                  icon: Icons.insert_drive_file_outlined,
                  label: strings.files,
                  value: summary.fileCount,
                ),
                _PlainSummaryChip(
                  icon: Icons.image_outlined,
                  label: strings.images,
                  value: summary.imageCount,
                ),
                _PlainSummaryChip(
                  icon: Icons.movie_outlined,
                  label: strings.videos,
                  value: summary.videoCount,
                ),
              ],
            ),
            if (typeCounts.isNotEmpty) ...[
              const SizedBox(height: 14),
              Text(
                strings.fileTypes,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  for (final type in typeCounts)
                    _TypeCountText(
                      label: strings.extensionLabel(type.extension),
                      value: type.count,
                    ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _SummaryMetric extends StatelessWidget {
  const _SummaryMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Text(value, style: const TextStyle(fontWeight: FontWeight.w800)),
      ],
    );
  }
}

class _PlainSummaryChip extends StatelessWidget {
  const _PlainSummaryChip({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 5),
        Text(
          AppStrings.of(
            context,
          ).labelWithCount(label, AppStrings.of(context).formatCount(value)),
          style: theme.textTheme.labelMedium,
        ),
      ],
    );
  }
}

class _TypeCountText extends StatelessWidget {
  const _TypeCountText({required this.label, required this.value});

  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      AppStrings.of(
        context,
      ).labelWithCount(label, AppStrings.of(context).formatCount(value)),
      style: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w700,
        color: theme.colorScheme.onSurface,
      ),
    );
  }
}
