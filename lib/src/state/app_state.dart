import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:uuid/uuid.dart';

import '../data/mock_library.dart';
import '../config/phone_verification.dart';
import '../features/library/domain/file_classification.dart';
import '../features/library/domain/library_storage_summary.dart';
import '../l10n/app_locale.dart';
import '../l10n/app_strings.dart';
import '../l10n/localized_error.dart';
import '../models/app_failure.dart';
import '../models/app_settings.dart';
import '../models/backup_queue_item.dart';
import '../models/device_identity.dart';
import '../models/folder_index.dart';
import '../models/file_sort.dart';
import '../models/folder_serial.dart';
import '../models/gallery_backup_settings.dart';
import '../models/metadata_entry.dart';
import '../models/organessonium_file.dart';
import '../models/pending_deletion.dart';
import '../models/persistent_transfer_state.dart';
import '../models/shared_storage_record.dart';
import '../models/transfer_task.dart';
import '../models/trash_metadata.dart';
import '../repositories/backup_queue_repository.dart';
import '../repositories/file_repository.dart';
import '../repositories/folder_serial_repository.dart';
import '../repositories/settings_repository.dart';
import '../repositories/transfer_state_repository.dart';
import '../repositories/video_progress_repository.dart';
import '../services/app_permission_service.dart';
import '../services/auto_start_permission_service.dart';
import '../services/background_sync_service.dart';
import '../services/backup_queue_service.dart';
import '../services/battery_optimization_service.dart';
import '../services/best_effort_upload_transfer_recorder.dart';
import '../services/crypto/custom_encryption_key_manager.dart';
import '../services/crypto/encryption_exceptions.dart';
import '../services/crypto/encryption_key_resolver.dart'
    show StandardMasterKeyProvider;
import '../services/crypto/metadata_codec.dart';
import '../services/crypto/metadata_key_provider.dart';
import '../services/debug_log_service.dart';
import '../services/device_identity_service.dart';
import '../services/discord_gateway_presence_service.dart';
import '../services/discord_rate_limiter.dart';
import '../services/crypto/encryption_service.dart' show EncryptionService;
import '../services/discord_rest_storage_service.dart';
import '../services/discord_storage_service.dart';
import '../services/download_diagnostics.dart';
import '../services/download_service.dart';
import '../services/gallery_backup_service.dart';
import '../services/library_search_catalog.dart';
import '../services/local_cache_manager.dart';
import '../services/maintenance_metadata_snapshot.dart';
import '../services/media_preview_generator.dart';
import '../services/media_scanner_service.dart';
import '../services/media_store_service.dart';
import '../services/metadata_service.dart';
import '../services/native_toast_service.dart';
import '../services/notification_progress_service.dart';
import '../services/performance_manager.dart';
import '../services/picked_file_stager.dart';
import '../services/preview_diagnostics.dart';
import '../services/preview_load_coordinator.dart';
import '../services/runtime_memory_service.dart';
import '../services/serial_index_service.dart';
import '../services/thumbnail_decode_queue.dart';
import '../services/transfer_concurrency_gate.dart';
import '../services/transfer_foreground_notification_service.dart';
import '../services/transfer_manager.dart';
import '../services/transfer_notification_summary.dart';
import '../services/transfer_recorder.dart';
import '../services/trash_service.dart';
import '../services/upload_service.dart';
import '../services/video_network_priority.dart';
import '../services/video_playback.dart';
import '../storage/local_database.dart';
import '../storage/secure_encryption_key_store.dart';
import '../storage/secure_token_store.dart';
import '../utils/path_rules.dart';

export '../features/library/domain/library_storage_summary.dart'
    show FileTypeCount, LibraryStorageSummary;

enum UploadDuplicateAction { keepBoth, ignore, replace }

typedef UploadDuplicateResolver =
    Future<Map<String, UploadDuplicateAction>?> Function(List<String> names);

/// Versioned selection that the permanent deletion dialog can confirm.
class PermanentDeletionPlan {
  const PermanentDeletionPlan._(this._entries, this._connection);

  final List<OrganessoniumFile> _entries;
  final DiscordStorageService? _connection;
}

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  static const int _initialVisibleItemLimit = 40;
  static const int _visibleItemPageSize = 40;
  static const _libraryExcludedSerialIds = {
    organessoniumRootFolderId,
    organessoniumSynchronizedRootFolderId,
    organessoniumTrashFolderId,
    favoritesSerialId,
  };
  static const String _customRecoveryFileName =
      'organessonium-recovery.organessonium-key';
  static const XTypeGroup _customRecoveryType = XTypeGroup(
    label: 'Organessonium recovery key',
    extensions: <String>['organessonium-key'],
    mimeTypes: <String>['application/octet-stream'],
    uniformTypeIdentifiers: <String>['public.data'],
  );

  final LocalDatabase _database = LocalDatabase();
  late final VideoProgressRepository _videoProgress = VideoProgressRepository(
    _database,
  );
  final Set<VideoPlayback> _videoPlaybacks = {};
  final Set<CancelToken> _videoOpeningTokens = {};
  int _videoGeneration = 0;
  final SecureTokenStore _tokenStore = SecureTokenStore();
  late final CustomEncryptionKeyManager _customEncryptionKeyManager =
      CustomEncryptionKeyManager(keyStore: SecureEncryptionKeyStore());
  late final LocalCacheManager _cacheManager = LocalCacheManager(
    accountScope: () => _transferStorageScope,
  );
  String _activeTransferKeyId = '';
  String get _transferStorageScope =>
      _settings.transferScopeFor(_activeTransferKeyId);
  final Uuid _uuid = const Uuid();
  final _searchCatalog = LibrarySearchCatalog();
  final _searchCatalogRevision = ValueNotifier<int>(0);
  Future<void>? _cachedSearchCatalogTask;
  bool _cachedSearchCatalogRead = false;
  ValueListenable<int> get searchCatalogRevision => _searchCatalogRevision;

  late final SettingsRepository _settingsRepository = SettingsRepository(
    _database,
    _tokenStore,
  );
  late final FileRepository _fileRepository = FileRepository(_database);
  late final DeviceIdentityService _deviceIdentityService =
      DeviceIdentityService(_database);
  late final FolderSerialRepository _folderSerialRepository =
      FolderSerialRepository(
        metadataCodec: createMetadataCodec(
          writeKeyMode: () => _settings.fileEncryptionMode,
          customKeyManager: _customEncryptionKeyManager,
        ),
        onFolderChanged: (folderId, serial) {
          if (_notificationDisposed ||
              LibrarySearchCatalog.excludedFolders.contains(folderId)) {
            return;
          }
          _searchCatalog.update(folderId, serial);
          _searchCatalogRevision.value++;
        },
      );
  late final SerialIndexService _serialIndexService = SerialIndexService(
    _folderSerialRepository,
  );
  late final BackupQueueRepository _backupQueueRepository =
      BackupQueueRepository(_database);
  late final TransferStateRepository _transferStateRepository =
      TransferStateRepository();
  late final TransferManager _transferManager = TransferManager(
    _transferStateRepository,
    accountScope: () => _transferStorageScope,
  );
  final AppPermissionService _permissionService = AppPermissionService();
  final BackgroundSyncService _backgroundSyncService = BackgroundSyncService();
  final BatteryOptimizationService _batteryOptimizationService =
      BatteryOptimizationService();
  final AutoStartPermissionService _autoStartPermissionService =
      AutoStartPermissionService();
  late final _notificationService = NotificationProgressService(
    messages: () => _messages,
  );
  late final TransferForegroundNotificationService _transferNotificationService;
  final NativeToastService _nativeToastService = NativeToastService();
  final MediaStoreService _mediaStoreService = MediaStoreService();
  final MediaPreviewGenerator _mediaPreviewGenerator = MediaPreviewGenerator();
  final DebugLogService _debugLog = DebugLogService.instance;
  final PickedFileStager _pickedFileStager = const PickedFileStager();
  final RuntimeMemoryService _runtimeMemoryService = RuntimeMemoryService();
  final ResourceBudgetController _resourceBudget = ResourceBudgetController();

  DiscordStorageService? _discord;
  TrashService? _trashService;
  int _trashRevision = 0;
  final Set<String> _trashFolderIds = {organessoniumTrashFolderId};
  final Map<String, String> _folderParents = {};
  UploadService? _uploadService;
  DownloadService? _downloadService;
  GalleryBackupService? _galleryBackupService;
  final DiscordGatewayPresenceService _presenceService =
      DiscordGatewayPresenceService();
  AppSettings _settings = const AppSettings();
  late final TransferConcurrencyGate _uploadConcurrency =
      TransferConcurrencyGate(maxConcurrent: _settings.maxParallelUploads);
  late final TransferConcurrencyGate _downloadConcurrency =
      TransferConcurrencyGate(maxConcurrent: _settings.downloadThreads);
  final Map<String, Future<void>> _uploadNameTails = {};
  late final PreviewLoadCoordinator _previewCoordinator =
      PreviewLoadCoordinator(maxConcurrency: _settings.previewLoadConcurrency);
  DeviceIdentity _deviceIdentity = DeviceIdentity.platformFallback();
  List<OrganessoniumFile> _files = [];
  List<OrganessoniumFile>? _filesSnapshot;
  List<OrganessoniumFile>? _filesSnapshotSource;
  List<OrganessoniumFile>? _viewItemsCache;
  List<OrganessoniumFile>? _viewItemsCacheSource;
  String? _viewItemsCachePath;
  String? _viewItemsCacheQuery;
  FileSortField? _viewItemsCacheSortField;
  final List<TransferTask> _transfers = [];
  final _entryChangeRetries = <String, Future<void> Function()>{};
  List<PersistentTransferState> _persistentTransfers = [];
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, String> _foregroundTimeoutReasons = {};
  final Map<String, Future<OrganessoniumFile>> _entryDetailTasks = {};
  final Map<String, OrganessoniumFile> _hydratedEntries = {};
  final Map<String, Future<FolderSerial?>> _serialDownloadTasks = {};
  final Map<String, int> _serialDownloadRevisions = {};
  final Map<String, Future<_FolderMetadataRead?>> _folderReconcileTasks = {};
  final Set<String> _strictFolderReconcileIds = {};
  final Map<String, int> _folderMutationRevisions = {};
  Future<void>? _startupIndexTask;
  Object? _initialRootRead;
  Future<void>? _startupMetadataScanTask;
  final _indexAuditProgress = ValueNotifier<MaintenanceAuditProgress?>(null);
  String? _indexAuditError;
  bool _metadataRescanRequested = false;
  bool _startupSerialHydrationAttempted = false;
  final Map<String, PendingDeletionBatch> _pendingDeletionBatches = {};
  final Set<String> _clearedDeletionHistoryIds = {};
  final Set<String> _pendingDeletedIds = {};
  final _pendingEntryChanges = <String, (Object, OrganessoniumFile?)>{};
  Future<void>? _pendingDeletionDrainFuture;
  Future<bool>? _notificationPermissionFuture;
  Future<void> _pendingDeletionPersistenceQueue = Future<void>.value();
  Future<void> _remoteSerialSyncQueue = Future<void>.value();
  final Map<String, String> _pendingRemoteSerialHashes = {};
  Map<String, RemoteSerialDescriptor> _remoteSerialCatalog = const {};
  Future<Map<String, RemoteSerialDescriptor>>? _remoteSerialCatalogTask;
  bool _remoteSerialCatalogLoaded = false;
  int _remoteSerialCatalogVersion = 0;
  final Set<String> _loadedFolderIds = {};
  final Set<String> _requestedFolderIds = {};
  final Map<String, String> _folderIdByPath = {
    '/': organessoniumRootFolderId,
    organessoniumSynchronizedRootPath: organessoniumSynchronizedRootFolderId,
  };
  final Map<String, String> _folderPathById = {
    organessoniumRootFolderId: '/',
    organessoniumSynchronizedRootFolderId: organessoniumSynchronizedRootPath,
  };
  FolderSerial? _rootSerial;
  bool _favoritesSerialRequested = false;
  Future<FolderSerial>? _favoriteRefreshTask;
  final Set<String> _notificationSessionTaskIds = {};
  int? _notificationProgressStep;
  bool _transferNotificationVisible = false;
  bool? _transferNotificationIndeterminate;
  bool _transferNotificationSuppressedByTimeout = false;
  Future<void> _transferNotificationQueue = Future<void>.value();
  Timer? _transferNotificationTimer;
  bool _notificationSyncPending = false;
  bool _notificationDisposed = false;
  String? _notificationBody;
  Future<void>? _refreshFromDiscordFuture;
  Future<void>? _mutationRefreshTask;
  final Set<String> _pendingMutationRefreshFolders = {};
  int _refreshFromDiscordEpoch = 0;
  int _librarySummaryRevision = 0;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Timer? _performanceRefreshTimer;
  Future<void>? _performanceRefreshFuture;
  final _performanceClock = Stopwatch()..start();
  Duration? _lastPerformanceRefreshAt;
  bool _collectingResourceFrames = false;
  int _frameBudgetMicros = 16667;
  int _resourceFrames = 0;
  int _slowUiFrames = 0;
  int _slowRasterFrames = 0;

  bool _initialized = false;
  bool _settingsPreloaded = false;
  bool _startupLoading = true;
  bool _demoMode = false;
  bool _busy = false;
  bool _offline = false;
  String? _startupError;
  String? _settingsReadError;
  String _currentPath = '/';
  String _query = '';
  int _visibleItemLimit = _initialVisibleItemLimit;
  FileSortField _sortField = FileSortField.name;
  FileViewMode _viewMode = FileViewMode.grid;
  BackupQueueSummary _backupSummary = const BackupQueueSummary();
  BackupRunState _backupRunState = BackupRunState.idle;
  bool _backupRunning = false;
  CancelToken? _galleryBackupCancelToken;
  Completer<void>? _galleryBackupCompletion;
  double _backupProgress = 0;
  int _backupPosition = 0;
  int _backupTotal = 0;
  int _backupQueueRevision = 0;
  final Map<String, BackupQueueItem> _backupActiveItems = {};
  String _backupMessage = '';
  String _backupError = '';
  int _favoritesRevision = 0;
  bool _serverLoading = false;
  bool _folderLoading = false;
  String _currentFolderId = organessoniumRootFolderId;
  int _serverScannedMessages = 0;
  int? _serverItemCount;
  int? _serverFileCount;
  LibraryStorageSummary? _completeLibrarySummary;
  LibraryStorageSummary? _partialLibrarySummary;
  bool _librarySummaryLoading = false;
  bool _librarySummaryReadingLocal = false;
  bool _checkSerialsOnResume = false;
  String _serverLoadMessage = '';
  final ValueNotifier<String> _serverLoadMessageNotifier = ValueNotifier('');

  AppState({DiscordStorageService? discord, AppSettings? settings}) {
    _transferNotificationService = TransferForegroundNotificationService(
      () async {
        try {
          await _handleTransferForegroundTimeout();
        } catch (error, stackTrace) {
          await _debugLog.log(
            'transfer.foreground_timeout.error',
            fields: {'error': error.toString()},
            stackTrace: stackTrace,
          );
          Error.throwWithStackTrace(error, stackTrace);
        }
      },
    );
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      _runtimeMemoryService.setMemoryPressureListener(_handleResourcePressure);
    }
    PreviewDiagnostics.instance.start();
    _resourceBudget.addListener(_onResourceBudgetChanged);
    if (settings != null) {
      _settings = settings;
      _settingsPreloaded = true;
    }
    _configurePerformanceFromSettings();
    if (discord != null) {
      _configureDiscordServices(discord);
    } else {
      _updateTransferConcurrencyLimits();
    }
  }

  /// Warms the local settings while the startup splash is already visible.
  /// Initialization retries the load when this early read fails.
  Future<void> preloadSettings() async {
    try {
      _settings = await _settingsRepository.load().timeout(
        _settingsOpenTimeout,
      );
      _settingsPreloaded = true;
    } catch (_) {
      // Keep the existing initialization error handling as the fallback.
    }
  }

  static const _settingsOpenTimeout = Duration(seconds: 30);

  AppSettings get settings => _settings;
  bool get needsBotTokenReentry => _tokenStore.needsReentry;
  int _encryptionKeyRevision = 0;
  int get encryptionKeyRevision => _encryptionKeyRevision;
  List<OrganessoniumFile> get files {
    if (_filesSnapshot != null && identical(_filesSnapshotSource, _files)) {
      return _filesSnapshot!;
    }
    final snapshot = List<OrganessoniumFile>.unmodifiable(_files);
    _filesSnapshotSource = _files;
    _filesSnapshot = snapshot;
    return snapshot;
  }

  List<TransferTask>? _transferSnapshot;
  List<PersistentTransferState>? _checkpointSnapshot;
  List<PersistentTransferState>? _checkpointSnapshotSource;
  List<BackupQueueItem>? _activeBackupSnapshot;
  bool _checkpointHasInterrupted = false;

  List<TransferTask> get transfers =>
      _transferSnapshot ??= List.unmodifiable(_transfers);

  List<PersistentTransferState> get persistentTransfers {
    _updateCheckpointSnapshot();
    return _checkpointSnapshot!;
  }

  void _updateCheckpointSnapshot() {
    if (!identical(_checkpointSnapshotSource, _persistentTransfers)) {
      _checkpointSnapshotSource = _persistentTransfers;
      _checkpointSnapshot = List.unmodifiable(_persistentTransfers);
      _checkpointHasInterrupted = _persistentTransfers.any(
        (transfer) =>
            transfer.status == PersistentTransferStatus.recovering &&
            !transfer.transferId.startsWith('gallery-'),
      );
    }
  }

  bool get hasInterruptedTransfers {
    _updateCheckpointSnapshot();
    return _checkpointHasInterrupted;
  }

  bool get initialized => _initialized;
  bool get startupLoading => _startupLoading;
  bool get libraryLoading =>
      _startupLoading || _serverLoading || _folderLoading;
  bool get hasActiveTransfers => _transfers.any(
    (task) =>
        task.status == TransferStatus.queued ||
        task.status == TransferStatus.active,
  );
  bool get demoMode => _demoMode;
  bool get isBusy => _busy;
  bool get offline => _offline;
  final Map<String, Object> _metadataReadErrors = {};
  String? get currentFolderMetadataError {
    final error = _metadataReadErrors[_currentFolderId];
    return error == null ? null : _messageFrom(error);
  }

  String? get startupError => _startupError;
  String? get settingsReadError => _settingsReadError;
  bool get shouldShowSetup =>
      _settingsReadError == null && !_settings.isConfigured && !_demoMode;
  String get currentPath => _currentPath;
  int get favoritesRevision => _favoritesRevision;
  int get trashRevision => _trashRevision;

  bool isInTrash(OrganessoniumFile entry) {
    if (entry.id == organessoniumTrashFolderId ||
        entry.trash != null ||
        PathRules.isInside(entry.path, organessoniumTrashPath)) {
      return true;
    }
    var parent = entry.parentFolderId;
    final visited = <String>{};
    while (visited.add(parent)) {
      if (_trashFolderIds.contains(parent) ||
          (entry.isFolder && _trashFolderIds.contains(entry.id))) {
        return true;
      }
      if (parent == organessoniumRootFolderId) {
        break;
      }
      parent =
          _folderParents[parent] ??
          _trashService?.parents[parent] ??
          _files
              .where((item) => item.isFolder && item.id == parent)
              .firstOrNull
              ?.parentFolderId ??
          organessoniumRootFolderId;
    }
    return false;
  }

  TrashService get _trash => _trashService ??= TrashService(
    _requireDiscord(),
    _folderSerialRepository,
    _serialIndexService,
  );

  Future<void> _loadTrashFolderIds({
    bool refresh = false,
    bool cachedOnly = false,
  }) async {
    final ids = <String>{organessoniumTrashFolderId};
    if (!cachedOnly && !_offline && _settings.isConfigured && !_demoMode) {
      ids.addAll(await _trash.loadFolderIds(refresh: refresh));
      _folderParents.addAll(_trash.parents);
    } else {
      final pending = [organessoniumTrashFolderId];
      for (var i = 0; i < pending.length; i++) {
        final serial = await _folderSerialRepository.loadFolder(pending[i]);
        if (serial == null) {
          continue;
        }
        _folderParents[serial.folderId] = serial.parentFolderId;
        for (final child in serial.children.where((child) => child.isFolder)) {
          _folderParents[child.id] = serial.folderId;
          if (ids.add(child.id)) {
            pending.add(child.id);
          }
        }
      }
    }
    _trashFolderIds
      ..clear()
      ..addAll(ids);
    _viewItemsCache = null;
  }

  Future<List<OrganessoniumFile>> loadTrashContents({
    String folderId = organessoniumTrashFolderId,
    String folderPath = organessoniumTrashPath,
    bool refresh = false,
  }) async {
    if (refresh && !_offline) {
      await _loadTrashFolderIds(refresh: true);
    }
    final serial = _offline
        ? await _folderSerialRepository.loadFolder(folderId)
        : await _trash.load(folderId);
    if (serial == null) {
      throw StateError(_messages.trashUnavailableOffline);
    }
    if (!refresh || _offline) {
      await _loadTrashFolderIds(cachedOnly: true);
    }
    _folderParents[folderId] = serial.parentFolderId;
    return serial.children
        .where((child) => !_pendingDeletedIds.contains(child.id))
        .map((child) {
          final file = child.toFile(parentPath: folderPath);
          final hydrated = _hydratedEntries[file.id];
          return hydrated != null &&
                  hydrated.namesMessageId == file.namesMessageId &&
                  hydrated.canReusePayloadDetails(file)
              ? hydrated.copyWith(path: folderPath, parentFolderId: folderId)
              : file;
        })
        .toList();
  }

  OrganessoniumFile? get currentFolder {
    if (_currentFolderId == organessoniumRootFolderId) {
      return null;
    }
    for (final entry in _files) {
      if (entry.isFolder && entry.id == _currentFolderId) {
        return entry;
      }
    }
    return null;
  }

  String get query => _query;
  FileSortField get sortField => _sortField;
  FileViewMode get viewMode => _viewMode;
  ThemeMode get themeMode => switch (_settings.themeMode) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };
  PerformanceMode get performanceMode =>
      performanceModeFromStorage(_settings.performanceMode);
  PerformanceMode get performanceBaseMode => _resourceBudget.baseMode;
  PerformanceMode get effectivePerformanceMode => _resourceBudget.effectiveMode;
  PerformanceProfile get performanceProfile => _resourceBudget.profile;
  ResourceBudgetStatus get resourceBudgetStatus => _resourceBudget.status;
  RuntimeMemoryInfo? get runtimeMemoryInfo => _resourceBudget.memoryInfo;
  RuntimeNetworkInfo? get runtimeNetworkInfo => _resourceBudget.networkInfo;
  GalleryBackupSettings get galleryBackupSettings => _settings.galleryBackup;
  DeviceIdentity get deviceIdentity => _deviceIdentity;
  BackupQueueSummary get backupSummary => _backupSummary;
  BackupRunState get backupRunState => _backupRunState;
  bool get backupRunning => _backupRunning;
  double get backupProgress => _backupProgress;
  String get backupMessage => _backupMessage;
  String get backupError => _backupError;
  int get backupPosition => _backupPosition;
  int get backupTotal => _backupTotal;
  int get backupQueueRevision => _backupQueueRevision;
  List<BackupQueueItem> get activeBackupItems =>
      _activeBackupSnapshot ??= List.unmodifiable(_backupActiveItems.values);

  void _clearActiveBackupItems() {
    if (_backupActiveItems.isEmpty) return;
    _backupActiveItems.clear();
    _activeBackupSnapshot = null;
  }

  BackupQueueItem liveBackupItem(BackupQueueItem item) =>
      _backupActiveItems[item.id] ?? item;
  Future<OrganessoniumFile?> uploadedBackupFile(BackupQueueItem item) =>
      _fileRepository.byId(item.uploadedFileId);

  List<OrganessoniumFile> synchronizedItems(String parentFolderId) {
    final items = _files
        .map(_displayEntry)
        .whereType<OrganessoniumFile>()
        .where(
          (file) => file.parentFolderId == parentFolderId && !isInTrash(file),
        )
        .toList(growable: false);
    items.sort(_compareFiles);
    return items;
  }

  bool isFolderLoaded(String folderId) => _loadedFolderIds.contains(folderId);

  bool get currentFolderLoaded => isFolderLoaded(_currentFolderId);
  bool get currentFolderLoading =>
      _folderLoading ||
      (!currentFolderLoaded &&
          ((_initialRootRead != null &&
                  _settings.isConfigured &&
                  !_demoMode &&
                  _currentFolderId == organessoniumRootFolderId) ||
              (!_librarySummaryLoading &&
                  _folderReconcileTasks.containsKey(_currentFolderId))));

  List<OrganessoniumFile> get synchronizedFolders => synchronizedItems(
    organessoniumSynchronizedRootFolderId,
  ).where((entry) => entry.isFolder).toList(growable: false);

  bool get serverLoading => _serverLoading;
  int get serverScannedMessages => _serverScannedMessages;
  int? get serverItemCount => _serverItemCount;
  int? get serverFileCount => _serverFileCount;
  bool get librarySummaryLoading => _librarySummaryLoading;
  bool get librarySummaryReadingLocal => _librarySummaryReadingLocal;
  bool get hasCompleteLibrarySummary => _completeLibrarySummary != null;
  LibraryStorageSummary? get completeLibrarySummary => _completeLibrarySummary;
  int get librarySummaryRevision => _librarySummaryRevision;
  String get serverLoadMessage => _serverLoadMessage;
  ValueNotifier<String> get serverLoadMessageListenable =>
      _serverLoadMessageNotifier;

  Object? _librarySummarySource;
  LibraryStorageSummary? _librarySummarySnapshot;

  LibraryStorageSummary get librarySummary {
    final observed = _completeLibrarySummary ?? _partialLibrarySummary;
    if (observed != null) {
      return observed;
    }
    final aggregate = _rootSerial?.aggregate;
    final Object source = aggregate ?? _files;
    if (!identical(_librarySummarySource, source)) {
      _librarySummarySource = source;
      _librarySummarySnapshot = aggregate == null
          ? LibraryStorageSummary.fromFiles(_files)
          : LibraryStorageSummary.fromSerialAggregate(aggregate);
    }
    return _librarySummarySnapshot!;
  }

  bool get hasMoreVisibleItems =>
      _currentViewItems().length > _visibleItemLimit;

  String _folderIdForPath(String path) {
    final normalized = PathRules.normalize(path);
    final folderId = _folderIdByPath[normalized];
    if (folderId != null) {
      return folderId;
    }
    throw StateError(_messages.currentFolderIdUnresolved);
  }

  String _uploadFolderIdForPath(String path) {
    final normalized = PathRules.normalize(path);
    if (normalized == PathRules.normalize(_currentPath)) {
      return _currentFolderId;
    }
    return _folderIdForPath(normalized);
  }

  Future<FolderSerial?> _downloadAndCacheSerial(
    String serialId, {
    String? expectedSha256,
  }) {
    final normalizedHash = expectedSha256?.trim().toLowerCase() ?? '';
    final taskKey = normalizedHash.isEmpty
        ? serialId
        : '$serialId:$normalizedHash';
    final running = _serialDownloadTasks[taskKey];
    if (running != null) return running;
    final downloadRevision = _serialDownloadRevisions.update(
      serialId,
      (value) => value + 1,
      ifAbsent: () => 1,
    );

    late final Future<FolderSerial?> task;
    task =
        () async {
          final discord = _discord;
          if (discord == null ||
              !_settings.isConfigured ||
              _demoMode ||
              _offline) {
            return null;
          }
          final revision = _folderMutationRevisions[serialId] ?? 0;
          final catalogVersion = _remoteSerialCatalogVersion;
          bool isCurrent() =>
              identical(discord, _discord) &&
              !_notificationDisposed &&
              catalogVersion == _remoteSerialCatalogVersion &&
              _serialDownloadRevisions[serialId] == downloadRevision &&
              (_folderMutationRevisions[serialId] ?? 0) == revision &&
              !_pendingRemoteSerialHashes.containsKey(serialId);
          final bytes = await discord.downloadSerial(
            serialId,
            expectedSha256: normalizedHash.isEmpty ? null : normalizedHash,
          );
          if (bytes == null ||
              !identical(discord, _discord) ||
              _notificationDisposed) {
            return null;
          }
          if (_pendingRemoteSerialHashes.containsKey(serialId) ||
              (_folderMutationRevisions[serialId] ?? 0) != revision) {
            return _folderSerialRepository.loadFolder(serialId);
          }
          return _folderSerialRepository.installDownloadedSerial(
            serialId,
            bytes,
            isCurrent: isCurrent,
            confirmReplacement:
                discord is DiscordRestStorageService &&
                    serialId != favoritesSerialId
                ? (serial) =>
                      _confirmAddedFolderLinks(discord, serial, isCurrent)
                : null,
          );
        }().whenComplete(() {
          if (identical(_serialDownloadTasks[taskKey], task)) {
            _serialDownloadTasks.remove(taskKey);
          }
        });
    _serialDownloadTasks[taskKey] = task;
    return task;
  }

  Future<bool> _confirmAddedFolderLinks(
    DiscordRestStorageService discord,
    FolderSerial incoming,
    bool Function() isCurrent,
  ) async {
    FolderSerial? cached;
    try {
      cached = await _folderSerialRepository.loadFolder(incoming.folderId);
    } on MetadataCodecException {
      // A verified download can still recover an unreadable local serial.
      return isCurrent();
    }
    if (cached == null) return isCurrent();

    final knownLinks = {
      for (final entry in cached.children)
        if (entry.isFolder) entry.id: entry.namesMessageId,
    };
    for (final entry in incoming.children) {
      if (!entry.isFolder ||
          _libraryExcludedSerialIds.contains(entry.id) ||
          knownLinks[entry.id] == entry.namesMessageId) {
        continue;
      }
      if (!isCurrent() ||
          entry.parentFolderId != incoming.folderId ||
          !await discord.confirmSerialFolderLink(entry)) {
        return false;
      }
    }
    return isCurrent();
  }

  Future<FolderSerial?> _ensureRemoteSerialCached(
    RemoteSerialDescriptor descriptor,
  ) async {
    final cached = await _folderSerialRepository.loadCachedSerial(
      descriptor.serialId,
    );
    if (cached != null &&
        (_pendingRemoteSerialHashes.containsKey(descriptor.serialId) ||
            cached.sha256.toLowerCase() == descriptor.sha256.toLowerCase())) {
      return cached.serial;
    }
    return _downloadAndCacheSerial(
      descriptor.serialId,
      expectedSha256: descriptor.sha256,
    );
  }

  Future<Map<String, RemoteSerialDescriptor>> _loadRemoteSerialCatalog({
    bool force = false,
  }) {
    if (!force && _remoteSerialCatalogLoaded) {
      return Future.value(_remoteSerialCatalog);
    }
    final activeTask = _remoteSerialCatalogTask;
    if (activeTask != null) {
      return activeTask;
    }

    final discord = _discord;
    if (discord == null || !_settings.isConfigured || _demoMode || _offline) {
      return Future.value(const <String, RemoteSerialDescriptor>{});
    }

    final version = _remoteSerialCatalogVersion;
    late final Future<Map<String, RemoteSerialDescriptor>> task;
    final load = discord is DiscordRestStorageService
        ? discord.loadSerialCatalog(force: force, initializeIfMissing: true)
        : discord.ensureFolderIndex().then(
            (_) => discord.loadSerialCatalog(force: force),
          );
    task = load
        .then((catalog) {
          if (version == _remoteSerialCatalogVersion &&
              identical(discord, _discord)) {
            _remoteSerialCatalog = catalog;
            _remoteSerialCatalogLoaded = true;
          }
          return catalog;
        })
        .whenComplete(() {
          if (identical(_remoteSerialCatalogTask, task)) {
            _remoteSerialCatalogTask = null;
          }
        });
    _remoteSerialCatalogTask = task;
    return task;
  }

  Future<void> _verifyStartupSerials({bool force = true}) async {
    final discord = _discord;
    if (discord == null ||
        !_settings.isConfigured ||
        _demoMode ||
        _librarySummaryLoading) {
      return;
    }
    _librarySummaryLoading = true;
    _librarySummaryReadingLocal = true;
    notifyListeners();
    try {
      await _restoreCachedLibrarySummary(
        reportProgress: true,
        verified: () => false,
      );
      if (!identical(discord, _discord) || _notificationDisposed || _offline) {
        return;
      }
      _librarySummaryReadingLocal = false;
      notifyListeners();
      await _verifyLibrarySerials(discord, force: force);
    } catch (_) {
      if (identical(discord, _discord) && !_notificationDisposed) {
        await _restoreCachedLibrarySummary(verified: () => false);
      }
      rethrow;
    } finally {
      if (identical(discord, _discord) &&
          !_notificationDisposed &&
          _librarySummaryLoading) {
        _librarySummaryReadingLocal = false;
        _librarySummaryLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> _verifyLibrarySerials(
    DiscordStorageService discord, {
    required bool force,
  }) async {
    final session = _remoteSerialCatalogVersion;
    bool isCurrent() =>
        !_notificationDisposed &&
        !_offline &&
        session == _remoteSerialCatalogVersion &&
        identical(discord, _discord);

    final catalog = await _loadRemoteSerialCatalog(force: force);
    if (!isCurrent()) return;
    final index = await discord.loadFolderIndex();
    if (!isCurrent()) return;
    var allSerialsVerified = true;
    final reads = <String, Future<FolderSerial?>>{};

    Future<FolderSerial?> readFolder(
      String id,
      String path,
      OrganessoniumFile? folder,
    ) => reads.putIfAbsent(id, () async {
      if (!isCurrent()) return null;
      final mutation = _folderMutationRevisions[id] ?? 0;
      final descriptor = catalog[id];
      FolderSerial? serial;
      var downloaded = false;
      try {
        CachedFolderSerial? cached;
        try {
          cached = await _folderSerialRepository.loadCachedSerial(id);
        } on MetadataCodecException {
          // A remote serial can replace an unreadable local generation.
          if (descriptor == null) rethrow;
        }
        serial = cached?.serial;
        if (!isCurrent()) return null;
        if (descriptor != null &&
            !_pendingRemoteSerialHashes.containsKey(id) &&
            cached?.sha256 != descriptor.sha256.toLowerCase()) {
          final remote = await _downloadAndCacheSerial(
            id,
            expectedSha256: descriptor.sha256,
          );
          if (remote == null) {
            allSerialsVerified = false;
          } else {
            serial = remote;
            downloaded = true;
          }
        } else if (serial == null &&
            index[id] != null &&
            (id == organessoniumRootFolderId || id == _currentFolderId)) {
          final reconciled = await _reconcileFolderFromDiscord(
            folderId: id,
            folderPath: path,
            folder: folder,
            notify: id == _currentFolderId,
            reportProgress: false,
            requireCompleteRead: true,
            verifiedMapping: index[id],
          );
          if (reconciled != null) {
            serial = await _folderSerialRepository.loadFolder(id);
          }
        } else if (descriptor == null) {
          // Opening a legacy folder can rebuild its index on demand.
          allSerialsVerified = false;
        }
      } catch (error, stackTrace) {
        allSerialsVerified = false;
        await _debugLog.log(
          'serial.bootstrap.folder_error',
          fields: {'folderId': id},
          error: error,
          stackTrace: stackTrace,
        );
      }
      if (!isCurrent()) return null;
      if (mutation != (_folderMutationRevisions[id] ?? 0)) {
        return _folderSerialRepository.loadFolder(id);
      }
      if (downloaded) {
        if (id == favoritesSerialId) _favoritesRevision++;
        if (_trashFolderIds.contains(id)) _trashRevision++;
      }
      final shouldRender =
          id == organessoniumRootFolderId ||
          id == _currentFolderId ||
          (downloaded && isFolderLoaded(id));
      if (shouldRender && serial != null) {
        await _loadFolderSerial(
          id,
          path,
          preparedSerial: serial,
          notify: false,
        );
        if (!isCurrent()) return null;
        _metadataReadErrors.remove(id);
        if (id == _currentFolderId) notifyListeners();
      }
      return serial;
    });

    // Give the visible folder priority after the root. Later siblings can use
    // the same results without reading or authenticating their serial again.
    if (await readFolder(organessoniumRootFolderId, '/', null) == null) {
      allSerialsVerified = false;
    }
    final active = _currentFolderId;
    if (active != organessoniumRootFolderId) {
      await readFolder(active, _currentPath, currentFolder);
    }
    if (!isCurrent()) return;
    await _restoreCachedLibrarySummary(
      readFolder: readFolder,
      requireTrash: index[organessoniumTrashFolderId] != null,
      verified: () => allSerialsVerified,
    );
    if (!isCurrent()) return;
    _librarySummaryLoading = false;
    _startupSerialHydrationAttempted = true;
    notifyListeners();

    if (catalog.containsKey(favoritesSerialId)) {
      await readFolder(favoritesSerialId, '/', null);
    }
    final pending = [
      if (index[organessoniumSynchronizedRootFolderId] != null)
        (
          id: organessoniumSynchronizedRootFolderId,
          path: organessoniumSynchronizedRootPath,
          folder: null as OrganessoniumFile?,
        ),
    ];
    final visited = <String>{};
    for (var offset = 0; offset < pending.length && isCurrent(); offset++) {
      final target = pending[offset];
      if (!visited.add(target.id)) continue;
      final serial = await readFolder(target.id, target.path, target.folder);
      if (serial == null) continue;
      for (final child in serial.children) {
        if (child.isFolder && child.parentFolderId == target.id) {
          pending.add((
            id: child.id,
            path: PathRules.childPath(
              parentPath: target.path,
              childName: child.name,
            ),
            folder: child.toFile(parentPath: target.path),
          ));
        }
      }
    }
    final remaining = catalog.keys
        .where((id) => !reads.containsKey(id))
        .toList();
    for (
      var offset = 0;
      offset < remaining.length && isCurrent();
      offset += 3
    ) {
      await Future.wait(
        remaining
            .skip(offset)
            .take(3)
            .map((id) => readFolder(id, _folderPathById[id] ?? '/', null)),
      );
    }
  }

  Future<void> _restoreCachedLibrarySummary({
    bool reportProgress = false,
    bool requireTrash = true,
    bool Function()? verified,
    Future<FolderSerial?> Function(
      String id,
      String path,
      OrganessoniumFile? folder,
    )?
    readFolder,
  }) async {
    final root = _rootSerial;
    if (root == null) return;
    final session = _remoteSerialCatalogVersion;
    final revision = _librarySummaryRevision;
    final hidden = Set<String>.of(_pendingDeletedIds);
    final tally = LibrarySummaryAccumulator();
    final progress = Stopwatch()..start();
    var allFoldersRead = true;
    var storageBytes = 0;
    bool isCurrent() =>
        session == _remoteSerialCatalogVersion &&
        revision == _librarySummaryRevision &&
        !_notificationDisposed;

    void publishProgress() {
      if (!reportProgress ||
          !isCurrent() ||
          _completeLibrarySummary != null ||
          (_partialLibrarySummary != null &&
              progress.elapsedMilliseconds < 250)) {
        return;
      }
      tally.totalBytes = storageBytes;
      _setLibrarySummary(tally.toSummary(), complete: false);
      progress.reset();
      notifyListeners();
    }

    Future<FolderSerial?> read(
      String id,
      String path,
      OrganessoniumFile? folder,
    ) async {
      try {
        final serial = readFolder == null
            ? _searchCatalog.serial(id) ??
                  await _folderSerialRepository.loadFolder(id)
            : await readFolder(id, path, folder);
        return serial?.folderId == id ? serial : null;
      } catch (error, stackTrace) {
        await _debugLog.log(
          'serial.bootstrap.local_folder_error',
          fields: {'folderId': id},
          error: error,
          stackTrace: stackTrace,
        );
        return null;
      }
    }

    Future<int> countFolder(FolderSerial serial, String path) async {
      if (!isCurrent()) return 0;
      if (!LibrarySearchCatalog.excludedFolders.contains(serial.folderId)) {
        _searchCatalog.remember(serial);
      }
      var directFiles = 0;
      var directBytes = 0;
      var descendantBytes = 0;
      var excluded = false;
      var missingChild = false;
      final folders = <FolderSerialEntry>[];
      var processed = 0;
      for (final entry in serial.children) {
        if (++processed % 512 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!isCurrent()) return 0;
        }
        if (!entry.isFolder) directFiles++;
        if (entry.parentFolderId != serial.folderId ||
            _libraryExcludedSerialIds.contains(entry.id) ||
            hidden.contains(entry.id) ||
            !tally.add(entry.toFile(parentPath: path))) {
          excluded = true;
          continue;
        }
        if (entry.isFolder) {
          folders.add(entry);
        } else {
          directBytes += entry.sizeBytes;
        }
      }

      // OSER v3 may omit the size of each file. A matching direct aggregate
      // supplies those bytes now, while recursive totals are folded below.
      final aggregate = serial.aggregate;
      final directAggregate =
          !excluded && directFiles > 0 && aggregate.fileCount == directFiles;
      final ownBytes = directAggregate
          ? max(directBytes, aggregate.totalBytes)
          : directBytes;
      storageBytes += ownBytes;
      publishProgress();

      final batchSize = readFolder == null ? 1 : 3;
      for (
        var offset = 0;
        offset < folders.length && isCurrent();
        offset += batchSize
      ) {
        final batch = folders.skip(offset).take(batchSize);
        final loaded = await Future.wait(
          batch.map((entry) async {
            final childPath = PathRules.childPath(
              parentPath: path,
              childName: entry.name,
            );
            return (
              await read(entry.id, childPath, entry.toFile(parentPath: path)),
              childPath,
            );
          }),
        );
        for (final (child, childPath) in loaded) {
          if (child == null) {
            missingChild = true;
            allFoldersRead = false;
          } else {
            descendantBytes += await countFolder(child, childPath);
          }
        }
      }
      final knownBytes = ownBytes + descendantBytes;
      if (excluded || directAggregate || (directFiles == 0 && !missingChild)) {
        return knownBytes;
      }
      final resolved = max(knownBytes, aggregate.totalBytes);
      storageBytes += resolved - knownBytes;
      publishProgress();
      return resolved;
    }

    await countFolder(root, '/');
    if (!isCurrent()) return;
    final trash = await read(
      organessoniumTrashFolderId,
      organessoniumTrashPath,
      null,
    );
    if (trash != null) await countFolder(trash, organessoniumTrashPath);
    if (isCurrent()) {
      tally.totalBytes = storageBytes;
      _setLibrarySummary(
        tally.toSummary(),
        complete:
            (verified?.call() ?? true) &&
            allFoldersRead &&
            (trash != null || !requireTrash),
      );
    }
  }

  Future<_FolderMetadataRead?> _reconcileFolderFromDiscord({
    required String folderId,
    required String folderPath,
    OrganessoniumFile? folder,
    bool notify = true,
    bool reconcileFavorites = true,
    bool reportProgress = true,
    bool allowPartial = false,
    bool requireCompleteRead = false,
    MaintenanceMetadataSnapshot? metadataSnapshot,
    bool confirmedMutation = false,
    bool auditOnly = false,
    FolderIndexEntry? verifiedMapping,
  }) {
    Future<_FolderMetadataRead?> readResult(
      Future<_FolderMetadataRead?> task,
    ) async {
      final read = await task;
      final error = read?.error;
      if (error != null && !allowPartial) throw error;
      return read;
    }

    final running = _folderReconcileTasks[folderId];
    if (running != null) {
      if (!confirmedMutation &&
          (!requireCompleteRead ||
              _strictFolderReconcileIds.contains(folderId))) {
        return readResult(running);
      }
      return running.then(
        (_) => _reconcileFolderFromDiscord(
          folderId: folderId,
          folderPath: folderPath,
          folder: folder,
          notify: notify,
          reconcileFavorites: reconcileFavorites,
          reportProgress: reportProgress,
          allowPartial: allowPartial,
          requireCompleteRead: true,
          metadataSnapshot: metadataSnapshot,
          confirmedMutation: confirmedMutation,
          auditOnly: auditOnly,
          verifiedMapping: verifiedMapping,
        ),
      );
    }

    late final Future<_FolderMetadataRead?> task;
    task =
        () async {
          final discord = _discord;
          if (discord == null ||
              !_settings.isConfigured ||
              _demoMode ||
              _offline) {
            return null;
          }
          final mutationRevision = _folderMutationRevisions[folderId] ?? 0;
          bool isCurrent() =>
              identical(discord, _discord) &&
              !_notificationDisposed &&
              (_folderMutationRevisions[folderId] ?? 0) == mutationRevision;
          String? observedThread;
          final unreadableIds = <String>{};
          Object? readError;
          void onReadError(String messageId, Object error) {
            unreadableIds.add(messageId);
            readError ??= error;
          }

          void onProgress(int scanned, int found) {
            metadataSnapshot?.metadataPageRead(folderId, scanned);
            if (reportProgress && folderId == _currentFolderId) {
              _serverScannedMessages = scanned;
              _serverLoadMessage = _messages.updatingFolderItems(found);
              _serverLoadMessageNotifier.value = _serverLoadMessage;
            }
          }

          final entries = discord is DiscordRestStorageService
              ? await discord.loadFolderEntries(
                  folderId: folderId,
                  onReadError: onReadError,
                  onProgress: onProgress,
                  requireCompleteRead: requireCompleteRead,
                  onAuditEntry: metadataSnapshot?.observeEntry,
                  onVerifiedRead:
                      metadataSnapshot == null && verifiedMapping == null
                      ? null
                      : (threadId, entries) {
                          if (isCurrent()) {
                            observedThread = threadId;
                            metadataSnapshot?.record(
                              folderId,
                              threadId,
                              entries,
                            );
                          }
                        },
                )
              : await discord.loadFolderEntries(
                  folderId: folderId,
                  onReadError: onReadError,
                  onProgress: onProgress,
                );
          if (!identical(discord, _discord) || _notificationDisposed) {
            return null;
          }
          final remote = entries
              .where((entry) => !_pendingDeletedIds.contains(entry.id))
              .toList(growable: false);
          final read = (
            entries: remote,
            unreadableIds: unreadableIds,
            error: readError,
          );
          // A partial scan is useful for counting, but cannot prove a removal.
          if (readError != null || auditOnly) return read;
          if (verifiedMapping != null &&
              discord is DiscordRestStorageService &&
              observedThread != verifiedMapping.threadId) {
            return read;
          }
          FolderSerial? cached;
          try {
            cached = await _folderSerialRepository.loadFolder(folderId);
          } on MetadataCodecException catch (error) {
            return (
              entries: remote,
              unreadableIds: unreadableIds,
              error: error,
            );
          }
          final knownFolder =
              folder ??
              _files
                  .where((entry) => entry.isFolder && entry.id == folderId)
                  .firstOrNull;
          if (verifiedMapping != null &&
              knownFolder == null &&
              cached == null &&
              folderId != organessoniumRootFolderId &&
              folderId != organessoniumTrashFolderId &&
              folderId != organessoniumSynchronizedRootFolderId) {
            // A detached mapping alone does not establish the folder name or parent.
            return read;
          }
          final parentFolderId = folderId == organessoniumRootFolderId
              ? organessoniumRootFolderId
              : folderId == organessoniumSynchronizedRootFolderId
              ? organessoniumRootFolderId
              : knownFolder?.parentFolderId ??
                    cached?.parentFolderId ??
                    organessoniumRootFolderId;
          final folderName = folderId == organessoniumRootFolderId
              ? 'root'
              : folderId == organessoniumSynchronizedRootFolderId
              ? 'synchronized'
              : knownFolder?.name ?? cached?.folderName ?? folderId;
          final knownChildAggregates = <String, FolderSerialAggregate>{};
          for (final child in remote.where((entry) => entry.isFolder)) {
            if (!_loadedFolderIds.contains(child.id)) continue;
            final childSerial = await _folderSerialRepository.loadFolder(
              child.id,
            );
            if (childSerial != null) {
              knownChildAggregates[child.id] = childSerial.aggregate;
            }
          }
          if (!isCurrent()) return null;
          final result = await _serialIndexService.reconcileFolder(
            folderId: folderId,
            parentFolderId: parentFolderId,
            folderName: folderName,
            children: remote,
            knownChildAggregates: knownChildAggregates,
            isCurrent: isCurrent,
          );
          if (!isCurrent()) return null;
          if (reportProgress) {
            _updateSummaryFromFolderChange(result, folderPath);
          }
          if (result.changed &&
              PathRules.isInside(folderPath, organessoniumTrashPath)) {
            _trashRevision++;
          }
          if (reconcileFavorites) {
            await _reconcileFavoriteSerialFromFolder(
              previous: cached,
              remote: remote,
              folderPath: folderPath,
              discord: discord,
            );
          }
          final shouldRender =
              folderId == _currentFolderId ||
              _loadedFolderIds.contains(folderId) ||
              folderId == organessoniumRootFolderId;
          if (shouldRender && (result.changed || !isFolderLoaded(folderId))) {
            await _loadFolderSerial(
              folderId,
              folderPath,
              notify: notify && folderId == _currentFolderId,
            );
          }
          final deletionPending = _pendingDeletionBatches.values.any(
            (batch) => batch.entries.any(
              (entry) =>
                  entry.parentFolderId == folderId &&
                  !batch.completedIds.contains(entry.id),
            ),
          );
          if (deletionPending || !isCurrent()) return read;
          unawaited(
            _queueFolderSerialSync(
              discord,
              result,
              confirmedMutation: confirmedMutation,
              verifiedMapping: verifiedMapping,
            ).catchError((error, stackTrace) {
              return _debugLog.log(
                'serial.folder.sync_error',
                fields: {'folderId': folderId, 'error': error.toString()},
                stackTrace: stackTrace,
              );
            }),
          );
          return read;
        }().whenComplete(() {
          if (identical(_folderReconcileTasks[folderId], task)) {
            _folderReconcileTasks.remove(folderId);
            _strictFolderReconcileIds.remove(folderId);
            if (reportProgress && folderId == _currentFolderId) {
              notifyListeners();
            }
          }
        });
    _folderReconcileTasks[folderId] = task;
    if (requireCompleteRead) _strictFolderReconcileIds.add(folderId);
    if (reportProgress && folderId == _currentFolderId) {
      notifyListeners();
    }
    return readResult(task);
  }

  Future<void> _queueFolderSerialSync(
    DiscordStorageService discord,
    FolderSerialReconcileResult result, {
    bool trashMutation = false,
    bool confirmedMutation = false,
    FolderIndexEntry? verifiedMapping,
  }) {
    if (readOnlyPhoneVerification &&
        !(phoneUploadVerification && confirmedMutation)) {
      return Future<void>.value();
    }
    final id = result.serial.folderId;
    final mutationRevision = _folderMutationRevisions[id] ?? 0;
    final remoteHash =
        (verifiedMapping?.serialSha256 ?? _remoteSerialCatalog[id]?.sha256)
            ?.toLowerCase();
    if ((!result.changed || verifiedMapping != null) &&
        remoteHash == result.sha256.toLowerCase()) {
      if (_pendingRemoteSerialHashes[result.serial.folderId] == result.sha256) {
        _pendingRemoteSerialHashes.remove(result.serial.folderId);
        _trashService?.pendingSerials.remove(result.serial.folderId);
      }
      return Future<void>.value();
    }
    _pendingRemoteSerialHashes[result.serial.folderId] = result.sha256;
    final operation = _remoteSerialSyncQueue.then<void>((_) async {
      if (!identical(_discord, discord) ||
          !_settings.isConfigured ||
          _pendingRemoteSerialHashes[result.serial.folderId] != result.sha256) {
        return;
      }
      if (verifiedMapping != null &&
          (_offline ||
              _notificationDisposed ||
              (_folderMutationRevisions[id] ?? 0) != mutationRevision)) {
        _pendingRemoteSerialHashes.remove(id);
        return;
      }
      try {
        if (verifiedMapping != null && discord is DiscordRestStorageService) {
          await discord.synchronizeSerials({
            id: result.bytes,
          }, verifiedMapping: verifiedMapping);
        } else if (trashMutation) {
          await discord.synchronizeTrashSerials({id: result.bytes});
        } else {
          await discord.synchronizeSerials({id: result.bytes});
        }
      } catch (_) {
        if (verifiedMapping != null &&
            _pendingRemoteSerialHashes[id] == result.sha256) {
          _pendingRemoteSerialHashes.remove(id);
        }
        rethrow;
      }
      final catalog = await discord.loadSerialCatalog();
      if (!identical(discord, _discord) || _notificationDisposed) return;
      _remoteSerialCatalog = catalog;
      _remoteSerialCatalogLoaded = true;
      if (_pendingRemoteSerialHashes[result.serial.folderId] == result.sha256) {
        _pendingRemoteSerialHashes.remove(result.serial.folderId);
        _trashService?.pendingSerials.remove(result.serial.folderId);
      }
    });
    _remoteSerialSyncQueue = operation.catchError((_) {});
    return operation;
  }

  Future<void> _reconcileFavoriteSerialFromFolder({
    required FolderSerial? previous,
    required List<OrganessoniumFile> remote,
    required String folderPath,
    required DiscordStorageService discord,
  }) async {
    if (!_favoritesSerialRequested) return;
    final previousById = <String, FolderSerialEntry>{
      for (final child in previous?.children ?? const <FolderSerialEntry>[])
        child.id: child,
    };
    final remoteById = <String, OrganessoniumFile>{
      for (final entry in remote) entry.id: entry,
    };
    final ids = <String>{...previousById.keys, ...remoteById.keys}.toList()
      ..sort();
    for (final id in ids) {
      final oldEntry = previousById[id];
      final newEntry = remoteById[id];
      if (oldEntry?.favorite != true && newEntry?.favorite != true) {
        continue;
      }
      final source = newEntry ?? oldEntry!.toFile(parentPath: folderPath);
      final result = await _serialIndexService.updateFavorite(
        source,
        favorite:
            (newEntry?.favorite ?? false) &&
            !PathRules.isInside(folderPath, organessoniumTrashPath) &&
            !isInTrash(source),
      );
      if (result.changed) {
        unawaited(_queueFolderSerialSync(discord, result).catchError((_) {}));
      }
    }
  }

  Future<bool> _loadFolderSerial(
    String folderId,
    String folderPath, {
    bool replaceLoaded = false,
    bool notify = true,
    bool allowRemote = false,
    FolderSerial? preparedSerial,
  }) async {
    final normalizedPath = PathRules.normalize(folderPath);
    final session = _remoteSerialCatalogVersion;
    final mutation = _folderMutationRevisions[folderId] ?? 0;
    _requestedFolderIds.add(folderId);
    FolderSerial? serial;
    final pendingRemoteHash = _pendingRemoteSerialHashes[folderId];
    if (preparedSerial != null) {
      serial = preparedSerial;
    } else if (pendingRemoteHash != null) {
      // The local serial is newer than the remote catalog until its queued
      // upload completes. Do not let a stale remote serial hide new devices.
      serial = await _folderSerialRepository.loadFolder(folderId);
    } else if (allowRemote && !_offline) {
      if (!_remoteSerialCatalogLoaded) {
        return false;
      }
      final descriptor = _remoteSerialCatalog[folderId];
      if (descriptor != null) {
        await _ensureRemoteSerialCached(descriptor);
      }
      serial = await _folderSerialRepository.loadFolder(folderId);
    } else {
      serial = await _folderSerialRepository.loadFolder(folderId);
    }
    if (serial == null ||
        _notificationDisposed ||
        session != _remoteSerialCatalogVersion ||
        mutation != (_folderMutationRevisions[folderId] ?? 0)) {
      return false;
    }

    if (replaceLoaded) {
      _files = const [];
      _loadedFolderIds.clear();
      _resetFolderPathMaps();
    } else {
      _files = List<OrganessoniumFile>.of(_files)
        ..removeWhere((entry) => entry.parentFolderId == folderId);
    }

    _folderIdByPath[normalizedPath] = folderId;
    _folderPathById[folderId] = normalizedPath;
    _folderParents[folderId] = serial.parentFolderId;
    final children = <OrganessoniumFile>[];
    for (final child in serial.children) {
      if (_pendingDeletedIds.contains(child.id)) {
        continue;
      }
      final summary = child.toFile(parentPath: normalizedPath);
      final hydrated = _hydratedEntries[summary.id];
      final materialized =
          hydrated != null &&
              hydrated.namesMessageId == summary.namesMessageId &&
              hydrated.canReusePayloadDetails(summary)
          ? hydrated.copyWith(
              name: summary.name,
              path: normalizedPath,
              parentFolderId: summary.parentFolderId,
              uploadedAt: summary.uploadedAt,
              mimeType: summary.mimeType.isEmpty
                  ? hydrated.mimeType
                  : summary.mimeType,
              previewMessageId: summary.previewMessageId.isEmpty
                  ? hydrated.previewMessageId
                  : summary.previewMessageId,
              folderColor: summary.folderColor,
              deviceType: summary.deviceType,
              favorite: summary.favorite,
            )
          : summary;
      children.add(materialized);
      if (summary.isFolder) {
        _folderParents[summary.id] = summary.parentFolderId;
        final childPath = PathRules.childPath(
          parentPath: normalizedPath,
          childName: summary.name,
        );
        _folderIdByPath[childPath] = summary.id;
        _folderPathById[summary.id] = childPath;
      }
    }
    _files = <OrganessoniumFile>[..._files, ...children];
    _loadedFolderIds.add(folderId);
    if (folderId == organessoniumRootFolderId) {
      _rootSerial = serial;
    }
    if (notify) {
      _resetVisibleItemLimit();
      notifyListeners();
    }
    return true;
  }

  Future<bool> loadFolderContents({
    required String folderId,
    required String folderPath,
  }) => DiscordRateLimiter.withPriority(
    DiscordRequestPriority.navigation,
    () => _loadFolderContents(folderId: folderId, folderPath: folderPath),
  );

  Future<bool> _loadFolderContents({
    required String folderId,
    required String folderPath,
  }) async {
    if (_demoMode) {
      return true;
    }
    _requestedFolderIds.add(folderId);

    var loaded = isFolderLoaded(folderId);
    if (!loaded) {
      try {
        loaded = await _loadFolderSerial(folderId, folderPath);
      } on MetadataCodecException catch (error) {
        _startupError = _messageFrom(error);
        _metadataReadErrors[folderId] = error;
        notifyListeners();
        rethrow;
      } catch (error) {
        await _debugLog.log(
          'serial.folder.local_error',
          fields: {'folderId': folderId, 'error': error.toString()},
        );
      }
    }

    if (_offline) {
      return loaded;
    }
    if (loaded) {
      _metadataReadErrors.remove(folderId);
      return true;
    }
    if (!_remoteSerialCatalogLoaded) {
      try {
        await _loadRemoteSerialCatalog();
      } on MetadataCodecException catch (error) {
        _startupError = _messageFrom(error);
        _metadataReadErrors[folderId] = error;
        notifyListeners();
        rethrow;
      } catch (error) {
        await _debugLog.log(
          'serial.folder.catalog_error',
          fields: {'folderId': folderId, 'error': error.toString()},
        );
        return loaded;
      }
    }
    final discord = _discord;
    try {
      final remoteLoaded = await _loadFolderSerial(
        folderId,
        folderPath,
        allowRemote: true,
      );
      if (remoteLoaded) {
        _metadataReadErrors.remove(folderId);
        return true;
      }
    } on DiscordSerialReferenceException catch (error) {
      if (!identical(discord, _discord) || _notificationDisposed) return false;
      _metadataReadErrors[folderId] = error;
    } catch (error, stackTrace) {
      if (!identical(discord, _discord) || _notificationDisposed) return false;
      _metadataReadErrors[folderId] = error;
      notifyListeners();
      await _debugLog.log(
        'serial.folder.remote_error',
        error: error,
        stackTrace: stackTrace,
      );
      if (error is MetadataCodecException) rethrow;
      return false;
    }
    try {
      // Reconcile only the affected folder. A partial result leaves the last
      // valid local generation in place and cannot publish an empty serial.
      await _reconcileFolderFromDiscord(
        folderId: folderId,
        folderPath: folderPath,
        notify: true,
        requireCompleteRead: true,
      );
      if (!identical(discord, _discord) || _notificationDisposed) return false;
      if (await _loadFolderSerial(folderId, folderPath)) {
        _metadataReadErrors.remove(folderId);
        notifyListeners();
        return true;
      }
    } on MetadataCodecException catch (error) {
      _startupError = _messageFrom(error);
      _metadataReadErrors[folderId] = error;
      notifyListeners();
      rethrow;
    } catch (error, stackTrace) {
      if (!identical(discord, _discord) || _notificationDisposed) return false;
      _metadataReadErrors[folderId] = error;
      await _debugLog.log(
        'serial.folder.recovery_error',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!_notificationDisposed) notifyListeners();
    return false;
  }

  Future<({int fileCount, int totalBytes})> loadFolderStatistics(
    OrganessoniumFile folder,
  ) async {
    if (!folder.isFolder) {
      throw ArgumentError.value(folder.id, 'folder', 'Entry is not a folder.');
    }
    final folderPath = PathRules.childPath(
      parentPath: folder.path,
      childName: folder.name,
    );

    if (_demoMode || folder.threadId.startsWith('mock_')) {
      final files = _files
          .where((entry) => entry.isFile)
          .where((entry) => PathRules.isInside(entry.path, folderPath))
          .toList(growable: false);
      return (
        fileCount: files.length,
        totalBytes: files.fold<int>(
          0,
          (total, entry) => total + entry.sizeBytes,
        ),
      );
    }

    final loaded = await loadFolderContents(
      folderId: folder.id,
      folderPath: folderPath,
    );
    if (!loaded) {
      throw StateError(_messages.folderIndexLoadFailed);
    }
    final serial = await _folderSerialRepository.loadFolder(folder.id);
    if (serial == null) {
      throw StateError(_messages.folderSerialMissing);
    }
    return (
      fileCount: serial.aggregate.fileCount,
      totalBytes: serial.aggregate.totalBytes,
    );
  }

  Future<void> _loadCurrentFolderSerial() async {
    final folderId = _currentFolderId;
    final folderPath = _currentPath;
    _folderLoading = true;
    notifyListeners();
    try {
      await loadFolderContents(folderId: folderId, folderPath: folderPath);
    } on MetadataCodecException {
      // loadFolderContents exposes the error in the shell and folder panel.
    } finally {
      if (_currentFolderId == folderId) {
        _folderLoading = false;
        notifyListeners();
      }
    }
  }

  Future<List<OrganessoniumFile>> loadFavoriteSerial({
    bool refresh = false,
  }) async {
    _favoritesSerialRequested = true;
    final discord = _discord;
    final canRefresh = discord != null && !_offline && !_demoMode;
    FolderSerial? serial;
    try {
      serial = await _folderSerialRepository.loadFavorites();
    } on MetadataCodecException {
      if (!canRefresh) rethrow;
    }
    if (canRefresh && (refresh || serial == null)) {
      try {
        serial = await _refreshFavoriteSnapshot(discord);
      } catch (error, stackTrace) {
        if (serial == null) rethrow;
        await _debugLog.log(
          'serial.favorites.refresh_error',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    if (!identical(discord, _discord) || _notificationDisposed) return const [];
    if (serial == null) {
      return const [];
    }
    return serial.children
        .where((entry) => !_pendingDeletedIds.contains(entry.id))
        .map((entry) {
          final parentPath = _folderPathById[entry.parentFolderId] ?? '/';
          return entry.toFile(parentPath: parentPath);
        })
        .map(_displayEntry)
        .whereType<OrganessoniumFile>()
        .where((entry) => !isInTrash(entry))
        .toList(growable: false);
  }

  Future<FolderSerial> _refreshFavoriteSnapshot(DiscordStorageService discord) {
    return _favoriteRefreshTask ??= _readFavoriteSnapshot(discord).whenComplete(
      () {
        if (identical(discord, _discord)) _favoriteRefreshTask = null;
      },
    );
  }

  Future<FolderSerial> _readFavoriteSnapshot(
    DiscordStorageService discord,
  ) async {
    final revision = _favoritesRevision;
    void checkCurrent() {
      if (!identical(discord, _discord) ||
          _notificationDisposed ||
          _offline ||
          revision != _favoritesRevision) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordFolderIndexRevisionConflict),
        );
      }
    }

    Future<FolderIndexManifest> readIndex() =>
        discord is DiscordRestStorageService
        ? discord.readCompleteFolderIndex()
        : discord.loadFolderIndex(force: true);

    final index = await readIndex();
    checkCurrent();
    final mapping = index[favoritesSerialId];
    if (mapping != null && mapping.serialMessageId.isNotEmpty) {
      final serial = await _ensureRemoteSerialCached(
        RemoteSerialDescriptor(
          serialId: favoritesSerialId,
          sha256: mapping.serialSha256,
          messageId: mapping.serialMessageId,
        ),
      );
      checkCurrent();
      if (serial != null) return serial;
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordSerialMappingRemoved),
      );
    }

    // Reachability from the live roots excludes Trash and disconnected folders.
    final pending = [
      organessoniumRootFolderId,
      if (index[organessoniumSynchronizedRootFolderId] != null)
        organessoniumSynchronizedRootFolderId,
    ];
    final visited = <String>{};
    final favorites = <String, OrganessoniumFile>{};
    for (var i = 0; i < pending.length; i++) {
      checkCurrent();
      final folderId = pending[i];
      if (!visited.add(folderId) ||
          folderId == organessoniumTrashFolderId ||
          folderId == storageJournalFolderId) {
        continue;
      }
      if (index[folderId]?.threadId.isNotEmpty != true) {
        throw LocalizedStateError(
          AppFailure(AppFailureCode.discordFolderThreadMissing, [folderId]),
        );
      }
      void failRead(String _, Object error) => throw error;
      final entries = discord is DiscordRestStorageService
          ? await discord.loadFolderEntries(
              folderId: folderId,
              onReadError: failRead,
              requireCompleteRead: true,
            )
          : await discord.loadFolderEntries(
              folderId: folderId,
              onReadError: failRead,
            );
      checkCurrent();
      for (final entry in entries) {
        if (entry.id == organessoniumTrashFolderId ||
            entry.id == organessoniumSynchronizedRootFolderId ||
            entry.id == storageJournalFolderId ||
            _pendingDeletedIds.contains(entry.id)) {
          continue;
        }
        if (entry.isFolder) pending.add(entry.id);
        if (entry.favorite) favorites[entry.id] = entry;
      }
    }
    final latest = await readIndex();
    checkCurrent();
    if (latest[favoritesSerialId]?.serialMessageId.isNotEmpty == true ||
        visited.any((id) {
          final before = index[id];
          final after = latest[id];
          return before?.threadId != after?.threadId ||
              before?.serialMessageId != after?.serialMessageId ||
              before?.serialSha256 != after?.serialSha256;
        })) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordFolderIndexRevisionConflict),
      );
    }
    final result = await _serialIndexService.rebuildFavorites(favorites.values);
    checkCurrent();
    unawaited(
      _queueFolderSerialSync(discord, result).catchError(
        (Object error, StackTrace stackTrace) => _debugLog.log(
          'serial.favorites.sync_error',
          error: error,
          stackTrace: stackTrace,
        ),
      ),
    );
    return result.serial;
  }

  void _resetFolderPathMaps() {
    _folderIdByPath
      ..clear()
      ..['/'] = organessoniumRootFolderId
      ..[organessoniumSynchronizedRootPath] =
          organessoniumSynchronizedRootFolderId;
    _folderPathById
      ..clear()
      ..[organessoniumRootFolderId] = '/'
      ..[organessoniumSynchronizedRootFolderId] =
          organessoniumSynchronizedRootPath;
  }

  Future<void> _resetSerialState({required bool clearDisk}) async {
    ++_refreshFromDiscordEpoch;
    ++_librarySummaryRevision;
    ++_remoteSerialCatalogVersion;
    if (clearDisk) {
      await _folderSerialRepository.clear();
    }
    _files = const [];
    _pendingEntryChanges.clear();
    _rootSerial = null;
    _favoritesSerialRequested = false;
    _favoriteRefreshTask = null;
    _trashService = null;
    _trashFolderIds
      ..clear()
      ..add(organessoniumTrashFolderId);
    _folderParents.clear();
    _trashRevision++;
    _hydratedEntries.clear();
    _entryDetailTasks.clear();
    _serialDownloadTasks.clear();
    _serialDownloadRevisions.clear();
    _folderReconcileTasks.clear();
    _mutationRefreshTask = null;
    _pendingMutationRefreshFolders.clear();
    _strictFolderReconcileIds.clear();
    _folderMutationRevisions.clear();
    _startupIndexTask = null;
    _startupMetadataScanTask = null;
    _indexAuditProgress.value = null;
    _indexAuditError = null;
    _metadataRescanRequested = false;
    _startupSerialHydrationAttempted = false;
    _pendingRemoteSerialHashes.clear();
    _remoteSerialCatalog = const {};
    _remoteSerialCatalogTask = null;
    _remoteSerialCatalogLoaded = false;
    _clearSearchCatalog();
    _loadedFolderIds.clear();
    _requestedFolderIds.clear();
    _currentFolderId = organessoniumRootFolderId;
    _currentPath = '/';
    _serverItemCount = null;
    _serverFileCount = null;
    _completeLibrarySummary = null;
    _partialLibrarySummary = null;
    _librarySummaryLoading = false;
    _librarySummaryReadingLocal = false;
    _serverScannedMessages = 0;
    _serverLoadMessage = '';
    _serverLoadMessageNotifier.value = '';
    _resetFolderPathMaps();
    _resetVisibleItemLimit();
  }

  Future<OrganessoniumFile> loadEntryDetails(OrganessoniumFile entry) async {
    if (entry.isFolder || _demoMode || entry.threadId.startsWith('mock_')) {
      return entry;
    }
    // Historical snapshots carry their own complete metadata, not the current
    // registry message, whose contents may now describe another file ID.
    if (entry.isHistoricalVersion) {
      return entry;
    }
    final current = _files.firstWhere(
      (candidate) => candidate.id == entry.id,
      orElse: () => entry,
    );
    final cached = _hydratedEntries[current.id];
    if (cached != null &&
        cached.namesMessageId == current.namesMessageId &&
        cached.canReusePayloadDetails(current) &&
        cached.hasPayloadChunks) {
      return cached.copyWith(
        name: current.name,
        path: current.path,
        parentFolderId: current.parentFolderId,
        previewMessageId: current.previewMessageId.isEmpty
            ? cached.previewMessageId
            : current.previewMessageId,
        videoPreviewMessageId: current.videoPreviewMessageId.isEmpty
            ? cached.videoPreviewMessageId
            : current.videoPreviewMessageId,
        videoPreviewChunkMessageIds: current.videoPreviewChunkMessageIds.isEmpty
            ? cached.videoPreviewChunkMessageIds
            : current.videoPreviewChunkMessageIds,
        videoPreviewChunkRefs:
            current.videoPreviewChunkRefs ?? cached.videoPreviewChunkRefs,
        videoPreviewSizeBytes: current.videoPreviewSizeBytes > 0
            ? current.videoPreviewSizeBytes
            : cached.videoPreviewSizeBytes,
        favorite: current.favorite,
        cacheLocalPath: current.cacheLocalPath.isEmpty
            ? cached.cacheLocalPath
            : current.cacheLocalPath,
        thumbnailPath: current.thumbnailPath.isEmpty
            ? cached.thumbnailPath
            : current.thumbnailPath,
        availableOffline: current.availableOffline || cached.availableOffline,
      );
    }
    final taskKey =
        '${current.payloadCacheKey}:${current.parentFolderId}:${current.namesMessageId}';
    final existingTask = _entryDetailTasks[taskKey];
    if (existingTask != null) {
      return existingTask;
    }
    late final Future<OrganessoniumFile> task;
    task = _fetchEntryDetails(current).whenComplete(() {
      if (identical(_entryDetailTasks[taskKey], task)) {
        _entryDetailTasks.remove(taskKey);
      }
    });
    _entryDetailTasks[taskKey] = task;
    return task;
  }

  Future<OrganessoniumFile> _fetchEntryDetails(
    OrganessoniumFile summary,
  ) async {
    final discord = _requireDiscord();
    final folderId = summary.parentFolderId;
    final revision = _folderMutationRevisions[folderId] ?? 0;
    final details = await discord.loadEntryDetails(
      namesMessageId: summary.namesMessageId,
      parentFolderId: summary.parentFolderId,
    );
    final current = _files.where((entry) => entry.id == summary.id).firstOrNull;
    if (!identical(discord, _discord) ||
        _notificationDisposed ||
        _pendingDeletedIds.contains(summary.id) ||
        revision != (_folderMutationRevisions[folderId] ?? 0) ||
        (current != null &&
            (current.parentFolderId != folderId ||
                current.namesMessageId != summary.namesMessageId ||
                (current.versionId.isNotEmpty &&
                    details.versionId != current.versionId)))) {
      throw StateError(_messages.previewItemUnavailable);
    }
    if (details.id != summary.id ||
        (summary.versionId.isNotEmpty &&
            details.versionId != summary.versionId)) {
      throw StateError(_messages.loadedMetadataMismatch);
    }
    final hydrated = details.copyWith(
      name: summary.name,
      path: summary.path,
      parentFolderId: summary.parentFolderId,
      previewMessageId: summary.previewMessageId.isEmpty
          ? details.previewMessageId
          : summary.previewMessageId,
      favorite: summary.favorite,
      cacheLocalPath: details.canReusePayloadDetails(summary)
          ? summary.cacheLocalPath
          : '',
      thumbnailPath: details.canReusePayloadDetails(summary)
          ? summary.thumbnailPath
          : '',
      availableOffline:
          details.canReusePayloadDetails(summary) && summary.availableOffline,
      status: summary.cacheLocalPath.isEmpty
          ? OrganessoniumFileStatus.metadataOnly
          : OrganessoniumFileStatus.available,
    );
    _hydratedEntries[hydrated.id] = hydrated;
    _upsertInMemory(hydrated);
    return hydrated;
  }

  Future<void> initialize() async {
    if (_settingsReadError != null) {
      _settingsReadError = null;
      _initialized = false;
      notifyListeners();
    }
    try {
      if (!_settingsPreloaded) {
        _settings = await _settingsRepository.load().timeout(
          _settingsOpenTimeout,
        );
        _settingsPreloaded = true;
      }
    } catch (error, stackTrace) {
      _settingsReadError = _messages.localDataLoadFailed(
        DebugLogService.safeErrorType(error),
      );
      _initialized = true;
      notifyListeners();
      await _debugLog.log(
        'startup.settings_read',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }

    DiscordRestStorageService? configuredService;
    try {
      _activeTransferKeyId = await _readTransferKeyId(_settings);
      _configurePerformanceFromSettings();
      _deviceIdentity = await _deviceIdentityService
          .resolveAndPersist()
          .timeout(
            const Duration(seconds: 2),
            onTimeout: DeviceIdentity.platformFallback,
          );
      _viewMode = _settings.defaultViewMode == 'list'
          ? FileViewMode.list
          : FileViewMode.grid;
      if (_settings.isConfigured && _discord == null) {
        final service = DiscordRestStorageService(_settings);
        _configureDiscordServices(service);
        configuredService = service;
      }
    } catch (error) {
      _configurePerformanceFromSettings();
      _files = const [];
      _startupError = _messageFrom(error);
      _backupError = _messages.localDataLoadFailed(error.toString());
    }
    _initialized = true;
    notifyListeners();

    startResourceMonitoring();

    _runStartupIndexWork(
      _loadStartupData(configuredService: configuredService),
    );
  }

  void _runStartupIndexWork(Future<void> work) {
    late final Future<void> task;
    task = work
        .catchError((Object error, StackTrace stackTrace) {
          return _debugLog.log(
            'serial.bootstrap.error',
            error: error,
            stackTrace: stackTrace,
          );
        })
        .whenComplete(() {
          if (!identical(_startupIndexTask, task)) return;
          _startupIndexTask = null;
          _scheduleBackgroundMaintenance(recoverPending: true);
        });
    _startupIndexTask = task;
    unawaited(task);
  }

  Future<void> _resolveConfiguredSettingsAtStartup(
    DiscordRestStorageService configuredService,
  ) async {
    try {
      final resolved = await configuredService.resolveConfiguredSettings();
      if (!identical(_discord, configuredService) || _notificationDisposed) {
        return;
      }
      await _settingsRepository.save(resolved);
      _settings = resolved;
      _configurePerformanceFromSettings();
      _configureDiscordServices(DiscordRestStorageService(_settings));
      _startupError = null;
    } catch (error) {
      if (!identical(_discord, configuredService) || _notificationDisposed) {
        return;
      }
      _startupError = _messageFrom(error);
      notifyListeners();
    }
    unawaited(_startPresenceIfVisible());
  }

  Future<void> _loadStartupData({
    DiscordRestStorageService? configuredService,
  }) async {
    unawaited(_transferNotificationService.stop());
    try {
      await _loadPendingDeletionState().timeout(const Duration(seconds: 4));
    } catch (error) {
      await _debugLog.log(
        'deletion.restore.error',
        fields: {'error': error.toString()},
      );
    }

    if (_settings.isConfigured && !_demoMode) {
      try {
        await _loadFolderSerial(
          organessoniumRootFolderId,
          '/',
          replaceLoaded: true,
          notify: false,
        ).timeout(const Duration(seconds: 6), onTimeout: () => false);
      } catch (error) {
        _backupError = _messageFrom(error);
        if (error is MetadataCodecException) {
          _startupError = _messageFrom(error);
          _metadataReadErrors[organessoniumRootFolderId] = error;
        }
      }
    }
    if (_notificationDisposed) return;
    _startupLoading = false;
    notifyListeners();

    final configuredSettingsResolution = configuredService == null
        ? null
        : _resolveConfiguredSettingsAtStartup(configuredService);

    try {
      await _recoverPersistentTransfers().timeout(const Duration(seconds: 4));
      await _transferNotificationService.processPendingTimeout().timeout(
        const Duration(seconds: 4),
        onTimeout: () => false,
      );
    } catch (error) {
      _backupError = _messageFrom(error);
      notifyListeners();
    }
    unawaited(_notificationService.initialize());
    unawaited(_notificationService.cancel(BackupQueueService.notificationId));
    try {
      _backupSummary = await _backupQueueRepository.summary();
    } catch (_) {
      _backupSummary = const BackupQueueSummary();
    }
    unawaited(_backgroundSyncService.configure(_settings.galleryBackup));

    try {
      await _updateConnectivity();
    } catch (_) {
      _offline = true;
    }
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      _,
    ) {
      unawaited(_updateConnectivity(refreshWhenBackOnline: true));
    });

    if (configuredSettingsResolution != null) {
      await configuredSettingsResolution;
    }

    final serialCheck = DiscordRateLimiter.withPriority(
      DiscordRequestPriority.hydration,
      _verifyStartupSerials,
    );
    if (_pendingDeletionBatches.isNotEmpty &&
        _settings.isConfigured &&
        !_demoMode &&
        !_offline) {
      unawaited(_resumePendingDeletions());
    }

    unawaited(_updateGalleryWatcher());
    if (_settings.galleryBackup.enabled &&
        !_settings.galleryBackup.paused &&
        _settings.galleryBackup.hasMediaTypes &&
        !_offline) {
      unawaited(_runGalleryBackup(requestPermission: false));
    }
    await serialCheck;
  }

  MaintenanceIndexAudit? get latestIndexAudit => switch (_discord) {
    final DiscordRestStorageService storage => storage.latestIndexAudit,
    _ => null,
  };

  bool get canRunIndexAudit =>
      _discord is DiscordRestStorageService &&
      !_offline &&
      _startupIndexTask == null &&
      !phoneUploadVerification &&
      !readOnlyPhoneVerification;
  bool get indexAuditRunning => _indexAuditProgress.value != null;
  String? get indexAuditError => _indexAuditError;
  ValueListenable<MaintenanceAuditProgress?> get indexAuditProgress =>
      _indexAuditProgress;

  void requestIndexAudit() => _scheduleBackgroundMaintenance(audit: true);

  void _scheduleBackgroundMaintenance({
    bool recoverPending = false,
    bool audit = false,
  }) {
    final discord = _discord;
    if (phoneUploadVerification ||
        discord == null ||
        _offline ||
        _demoMode ||
        _notificationDisposed ||
        _startupIndexTask != null) {
      return;
    }
    if (audit) {
      _metadataRescanRequested = true;
      _indexAuditError = null;
      _indexAuditProgress.value ??= const MaintenanceAuditProgress();
    }
    if (_startupMetadataScanTask != null) {
      return;
    }
    late final Future<void> task;
    task =
        Future<void>(
              () => DiscordRateLimiter.withPriority(
                DiscordRequestPriority.maintenance,
                () async {
                  if (!_startupSerialHydrationAttempted) {
                    await DiscordRateLimiter.withPriority(
                      DiscordRequestPriority.hydration,
                      _verifyStartupSerials,
                    );
                  }
                  do {
                    final runAudit = _metadataRescanRequested;
                    _metadataRescanRequested = false;
                    if (recoverPending && !readOnlyPhoneVerification) {
                      await discord.recoverPendingSerialPublications(
                        shouldYield: () =>
                            !identical(discord, _discord) ||
                            _notificationDisposed ||
                            _offline ||
                            _cancelTokens.isNotEmpty,
                      );
                      await discord.recoverPendingTrashRelocations();
                      await discord.recoverPendingFolderCreations(
                        shouldYield: () =>
                            !identical(discord, _discord) ||
                            _notificationDisposed ||
                            _offline,
                      );
                    }
                    if (!identical(discord, _discord) ||
                        _notificationDisposed) {
                      return;
                    }
                    if (!runAudit) continue;
                    final revision = _librarySummaryRevision;
                    final previousAudit = latestIndexAudit;
                    bool busyWithLibraryWork() =>
                        _busy ||
                        _pendingEntryChanges.isNotEmpty ||
                        _serverLoading ||
                        _backupRunning ||
                        _cancelTokens.isNotEmpty;
                    final metadataSnapshot =
                        !readOnlyPhoneVerification &&
                            discord is DiscordMaintenanceStorage
                        ? MaintenanceMetadataSnapshot(
                            onProgress: (progress) {
                              if (!_notificationDisposed &&
                                  identical(_startupMetadataScanTask, task) &&
                                  identical(discord, _discord)) {
                                _indexAuditProgress.value = progress;
                              }
                            },
                          )
                        : null;
                    await _scanStartupMetadata(metadataSnapshot);
                    if (!identical(discord, _discord) ||
                        _notificationDisposed) {
                      return;
                    }
                    if (!readOnlyPhoneVerification &&
                        discord is DiscordMaintenanceStorage) {
                      await (discord as DiscordMaintenanceStorage).runJanitor(
                        transfers: _persistentTransfers,
                        metadataSnapshot: metadataSnapshot,
                        shouldYield: () =>
                            _notificationDisposed ||
                            !identical(discord, _discord) ||
                            revision != _librarySummaryRevision ||
                            _offline,
                        shouldDeferRepairs: busyWithLibraryWork,
                      );
                      if (!_notificationDisposed &&
                          identical(discord, _discord)) {
                        if (identical(previousAudit, latestIndexAudit)) {
                          _indexAuditError = _messages.indexAuditInterrupted;
                        }
                        if (!_metadataRescanRequested) {
                          _indexAuditProgress.value = null;
                        }
                        notifyListeners();
                      }
                    }
                    if (!_notificationDisposed &&
                        identical(discord, _discord) &&
                        !_offline &&
                        !busyWithLibraryWork() &&
                        !readOnlyPhoneVerification &&
                        discord is SharedStorageTransport) {
                      try {
                        await (discord as SharedStorageTransport)
                            .recoverSharedStorage(_persistentTransfers);
                      } catch (error, stackTrace) {
                        await _debugLog.log(
                          'maintenance.shared_recovery_error',
                          error: error,
                          stackTrace: stackTrace,
                        );
                      }
                    }
                  } while (_metadataRescanRequested && !_offline);
                },
              ),
            )
            .catchError((Object error, StackTrace stackTrace) {
              if (!_notificationDisposed &&
                  identical(discord, _discord) &&
                  _indexAuditProgress.value != null) {
                _indexAuditError = _messageFrom(error);
              }
              return _debugLog.log(
                'maintenance.error',
                error: error,
                stackTrace: stackTrace,
              );
            })
            .whenComplete(() {
              if (identical(_startupMetadataScanTask, task)) {
                _startupMetadataScanTask = null;
                if (!_notificationDisposed) {
                  _indexAuditProgress.value = null;
                  notifyListeners();
                }
              }
            });
    _startupMetadataScanTask = task;
    notifyListeners();
    unawaited(task);
  }

  Future<void> _scanStartupMetadata(
    MaintenanceMetadataSnapshot? metadataSnapshot,
  ) async {
    final discord = _discord;
    if (discord == null || _offline || _notificationDisposed) return;
    try {
      await _scanLibraryMetadata(metadataSnapshot);
    } catch (_) {
      final previous = _completeLibrarySummary;
      if (previous != null && identical(discord, _discord)) {
        _setLibrarySummary(previous, complete: false);
      }
      if (!_notificationDisposed) notifyListeners();
      rethrow;
    }
  }

  Future<void> _scanLibraryMetadata(
    MaintenanceMetadataSnapshot? metadataSnapshot,
  ) async {
    final discord = _discord;
    if (discord == null || _offline) return;
    final summaryRevision = _librarySummaryRevision;
    final favoritesRevision = _favoritesRevision;
    var allFoldersRead = true;
    FolderIndexManifest index;
    try {
      index = discord is DiscordRestStorageService
          ? await discord.readCompleteFolderIndex()
          : await discord.loadFolderIndex();
    } catch (error, stackTrace) {
      allFoldersRead = false;
      await _debugLog.log(
        'serial.startup_catalog_partial',
        error: error,
        stackTrace: stackTrace,
      );
      index = await discord.loadFolderIndex();
    }
    final canRepair = allFoldersRead && !readOnlyPhoneVerification;
    metadataSnapshot?.beginPhase(
      MaintenanceAuditPhase.readingMetadata,
      total: index.entries.values
          .where(
            (mapping) =>
                mapping.threadId.isNotEmpty &&
                !mapping.isFavorites &&
                mapping.folderId != storageJournalFolderId,
          )
          .length,
    );
    var allFavoriteSourcesRead = allFoldersRead;
    var checkedDetachedMappings = false;
    final favorites = <String, OrganessoniumFile>{};
    final pending =
        <
          ({
            String id,
            String path,
            OrganessoniumFile? folder,
            bool countInLibrary,
            bool live,
          })
        >[
          (
            id: organessoniumRootFolderId,
            path: '/',
            folder: null,
            countInLibrary: true,
            live: true,
          ),
          if (index[organessoniumTrashFolderId] != null)
            (
              id: organessoniumTrashFolderId,
              path: organessoniumTrashPath,
              folder: null,
              countInLibrary: true,
              live: false,
            ),
          if (index[organessoniumSynchronizedRootFolderId] != null)
            (
              id: organessoniumSynchronizedRootFolderId,
              path: organessoniumSynchronizedRootPath,
              folder: null,
              countInLibrary: false,
              live: true,
            ),
        ];
    final visited = <String>{};
    final tally = LibrarySummaryAccumulator();
    var countedFolder = false;
    final workers = performanceProfile.maxConcurrentPreviewLoads.clamp(1, 8);

    while ((pending.isNotEmpty || !checkedDetachedMappings) &&
        identical(discord, _discord) &&
        !_notificationDisposed &&
        !_offline) {
      if (pending.isEmpty) {
        checkedDetachedMappings = true;
        for (final mapping in index.entries.values) {
          final id = mapping.folderId;
          if (visited.contains(id) ||
              id == favoritesSerialId ||
              id == storageJournalFolderId ||
              mapping.threadId.isEmpty) {
            continue;
          }
          pending.add((
            id: id,
            path: _folderPathById[id] ?? '/',
            folder: null,
            countInLibrary: false,
            live: false,
          ));
        }
      }
      final batch = List.of(pending);
      pending.clear();
      for (var offset = 0; offset < batch.length; offset += workers) {
        await Future.wait(
          batch.skip(offset).take(workers).map((target) async {
            if (!visited.add(target.id) || !identical(discord, _discord)) {
              return;
            }
            _FolderMetadataRead? read;
            final mapping = index[target.id];
            try {
              if (mapping != null) {
                if (canRepair &&
                    mapping.serialMessageId.isNotEmpty &&
                    _remoteSerialCatalog[target.id]?.sha256 !=
                        mapping.serialSha256) {
                  try {
                    await _ensureRemoteSerialCached(
                      RemoteSerialDescriptor(
                        serialId: target.id,
                        sha256: mapping.serialSha256,
                        messageId: mapping.serialMessageId,
                      ),
                    );
                  } catch (error, stackTrace) {
                    await _debugLog.log(
                      'serial.audit.download_error',
                      fields: {'folderId': target.id},
                      error: error,
                      stackTrace: stackTrace,
                    );
                  }
                }
                if (!identical(discord, _discord) || _notificationDisposed) {
                  return;
                }
                read = await _reconcileFolderFromDiscord(
                  folderId: target.id,
                  folderPath: target.path,
                  folder: target.folder,
                  notify: target.id == _currentFolderId,
                  reportProgress: false,
                  allowPartial: true,
                  requireCompleteRead: true,
                  reconcileFavorites: false,
                  metadataSnapshot: metadataSnapshot,
                  auditOnly: !canRepair,
                  verifiedMapping: canRepair ? mapping : null,
                );
              }
            } catch (error, stackTrace) {
              await _debugLog.log(
                'serial.startup_folder_error',
                fields: {'folderId': target.id, 'error': error.toString()},
                stackTrace: stackTrace,
              );
            }
            if (!identical(discord, _discord) || _notificationDisposed) return;
            if (metadataSnapshot != null &&
                mapping != null &&
                mapping.threadId.isNotEmpty) {
              for (final entry
                  in read?.entries ?? const <OrganessoniumFile>[]) {
                metadataSnapshot.observeEntry(entry);
              }
              metadataSnapshot.finishUnit();
            }
            if (read == null || read.error != null) {
              if (target.countInLibrary) allFoldersRead = false;
              if (target.live) allFavoriteSourcesRead = false;
            }
            FolderSerial? cached;
            if (read == null || read.error != null) {
              try {
                cached = await _folderSerialRepository.loadFolder(target.id);
              } catch (error) {
                await _debugLog.log(
                  'serial.startup_cached_folder_error',
                  error: error,
                );
              }
            }
            if (read == null && cached == null) return;
            final entries = <String, OrganessoniumFile>{
              for (final child
                  in cached?.children ?? const <FolderSerialEntry>[])
                if (child.parentFolderId == target.id &&
                    (read == null ||
                        read.unreadableIds.contains(child.namesMessageId)))
                  child.id: child.toFile(parentPath: target.path),
              for (final entry in read?.entries ?? const <OrganessoniumFile>[])
                entry.id: entry,
            };
            final cachedFileMessages = <String, String>{
              for (final child
                  in cached?.children ?? const <FolderSerialEntry>[])
                if (!child.isFolder) child.id: child.namesMessageId,
            };
            var countedCachedFiles = 0;
            var countedCachedBytes = 0;
            if (target.countInLibrary) countedFolder = true;
            for (final entry in entries.values) {
              if (_libraryExcludedSerialIds.contains(entry.id) ||
                  _pendingDeletedIds.contains(entry.id)) {
                continue;
              }
              if (target.countInLibrary &&
                  tally.add(entry) &&
                  cachedFileMessages[entry.id] == entry.namesMessageId) {
                countedCachedFiles++;
                countedCachedBytes += entry.storedSizeBytes;
              }
              if (target.live && entry.favorite) favorites[entry.id] = entry;
              if (entry.isFolder) {
                pending.add((
                  id: entry.id,
                  path: PathRules.childPath(
                    parentPath: target.path,
                    childName: entry.name,
                  ),
                  folder: entry,
                  countInLibrary: target.countInLibrary,
                  live: target.live,
                ));
              }
            }
            // Older serials carry byte sizes only at folder level. Reuse the
            // direct aggregate if all of those same file messages were counted.
            if (cached != null &&
                countedCachedFiles > 0 &&
                countedCachedFiles == cachedFileMessages.length &&
                countedCachedFiles == cached.aggregate.fileCount) {
              tally.totalBytes += max(
                0,
                cached.aggregate.totalBytes - countedCachedBytes,
              );
            }
            if (read?.error != null) {
              await _debugLog.log(
                'serial.startup_folder_partial',
                fields: {'unreadable': read!.unreadableIds.length},
                error: read.error,
              );
            }
          }),
        );
      }
    }
    if (_notificationDisposed ||
        !identical(discord, _discord) ||
        _offline ||
        summaryRevision != _librarySummaryRevision) {
      return;
    }
    if (countedFolder) {
      _setLibrarySummary(tally.toSummary(), complete: allFoldersRead);
    } else if (_completeLibrarySummary case final previous?) {
      _setLibrarySummary(previous, complete: false);
    }
    notifyListeners();
    final favoritesMapping = index[favoritesSerialId];
    if (canRepair &&
        allFavoriteSourcesRead &&
        favoritesMapping != null &&
        favoritesMapping.serialMessageId.isNotEmpty) {
      bool favoritesAreCurrent() =>
          identical(discord, _discord) &&
          !_notificationDisposed &&
          !_offline &&
          summaryRevision == _librarySummaryRevision &&
          favoritesRevision == _favoritesRevision;
      if (!favoritesAreCurrent()) return;
      final result = await _serialIndexService.rebuildFavorites(
        favorites.values,
        isCurrent: favoritesAreCurrent,
      );
      if (favoritesAreCurrent()) {
        if (result.changed) {
          _favoritesRevision++;
          notifyListeners();
        }
        await _queueFolderSerialSync(
          discord,
          result,
          verifiedMapping: favoritesMapping,
        ).catchError((Object error, StackTrace stackTrace) {
          return _debugLog.log(
            'serial.favorites.sync_error',
            error: error,
            stackTrace: stackTrace,
          );
        });
      }
    }
  }

  List<OrganessoniumFile> get visibleItems {
    final items = _currentViewItems();
    if (items.length <= _visibleItemLimit) {
      return items;
    }
    return items.take(_visibleItemLimit).toList(growable: false);
  }

  List<OrganessoniumFile> get selectableItems => _currentViewItems();

  /// Finds entries in the local folder index without borrowing Discord quota.
  Future<List<OrganessoniumFile>> searchLibrary(
    String query, {
    bool Function()? shouldCancel,
  }) async => (await queryLibrary(query, shouldCancel: shouldCancel)).entries;

  Future<LibrarySearchResult> queryLibrary(
    String query, {
    bool Function()? shouldCancel,
  }) async {
    if (query.trim().isEmpty) {
      return (entries: const <OrganessoniumFile>[], complete: true);
    }
    final parsed = LibrarySearchQuery(query);
    if (!_settings.isConfigured || _demoMode) {
      return (
        entries: [
          for (final entry in files)
            if (!isInTrash(entry) &&
                !_isSynchronizedEntry(entry) &&
                parsed.matchesFile(entry))
              entry,
        ],
        complete: true,
      );
    }
    final version = _remoteSerialCatalogVersion;
    if (!_cachedSearchCatalogRead) {
      await (_cachedSearchCatalogTask ??= _readCachedSearchCatalog(version));
    }
    if (version != _remoteSerialCatalogVersion ||
        _notificationDisposed ||
        shouldCancel?.call() == true) {
      return (entries: const <OrganessoniumFile>[], complete: false);
    }
    final result = _searchCatalog.search(parsed, hiddenIds: _pendingDeletedIds);
    if (_pendingEntryChanges.isEmpty) return result;
    return (
      entries: [
        for (final file in result.entries)
          if (!_pendingEntryChanges.containsKey(file.id)) file,
        for (final (_, projected) in _pendingEntryChanges.values)
          if (projected != null &&
              !isInTrash(projected) &&
              !_isSynchronizedEntry(projected) &&
              parsed.matchesFile(projected))
            projected,
      ],
      complete: result.complete,
    );
  }

  Future<void> _readCachedSearchCatalog(int version) async {
    final pending = [organessoniumRootFolderId];
    final visited = <String>{};
    for (var i = 0; i < pending.length; i++) {
      final id = pending[i];
      if (!visited.add(id)) continue;
      if (_searchCatalog.serial(id) == null) {
        try {
          final cached = await _folderSerialRepository.loadFolder(id);
          if (version != _remoteSerialCatalogVersion || _notificationDisposed) {
            return;
          }
          if (cached != null) _searchCatalog.remember(cached);
        } catch (error, stackTrace) {
          await _debugLog.log(
            'search.catalog.folder_unreadable',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      if (version != _remoteSerialCatalogVersion || _notificationDisposed) {
        return;
      }
      final serial = _searchCatalog.serial(id);
      if (serial == null) continue;
      for (final entry in serial.children) {
        if (entry.isFolder &&
            entry.parentFolderId == id &&
            !LibrarySearchCatalog.excludedFolders.contains(entry.id)) {
          pending.add(entry.id);
        }
      }
    }
    _cachedSearchCatalogRead = true;
  }

  void _clearSearchCatalog() {
    _cachedSearchCatalogRead = false;
    _cachedSearchCatalogTask = null;
    _searchCatalog.clear();
    if (!_notificationDisposed) {
      _searchCatalogRevision.value++;
    }
  }

  List<OrganessoniumFile> _currentViewItems() {
    final normalizedPath = PathRules.normalize(_currentPath);
    final lowerQuery = _query.trim().toLowerCase();
    if (_viewItemsCache != null &&
        identical(_viewItemsCacheSource, _files) &&
        _viewItemsCachePath == normalizedPath &&
        _viewItemsCacheQuery == lowerQuery &&
        _viewItemsCacheSortField == _sortField) {
      return _viewItemsCache!;
    }

    final driveFiles = _files
        .map(_displayEntry)
        .whereType<OrganessoniumFile>()
        .where((file) => !_isSynchronizedEntry(file) && !isInTrash(file));
    final source = lowerQuery.isEmpty
        ? driveFiles.where(
            (file) => _demoMode
                ? PathRules.normalize(file.path) == normalizedPath
                : file.parentFolderId == _currentFolderId,
          )
        : driveFiles.where(
            (file) => file.name.toLowerCase().contains(lowerQuery),
          );
    final items = source.toList();
    items.sort(_compareFiles);
    final result = List<OrganessoniumFile>.unmodifiable(items);
    _viewItemsCacheSource = _files;
    _viewItemsCachePath = normalizedPath;
    _viewItemsCacheQuery = lowerQuery;
    _viewItemsCacheSortField = _sortField;
    _viewItemsCache = result;
    return result;
  }

  bool _isSynchronizedEntry(OrganessoniumFile file) {
    final path = PathRules.normalize(file.path);
    final root = PathRules.normalize(organessoniumSynchronizedRootPath);
    return path == root || path.startsWith('$root/');
  }

  List<OrganessoniumFile> get recentFiles {
    final items = _files.where((file) => file.isFile).toList();
    items.sort((a, b) => b.uploadedAt.compareTo(a.uploadedAt));
    return items.take(30).toList();
  }

  List<String> get breadcrumbs => PathRules.breadcrumbs(_currentPath);

  void enterDemoMode({List<OrganessoniumFile>? fixtureFiles}) {
    _demoMode = true;
    _currentPath = '/';
    _currentFolderId = organessoniumRootFolderId;
    _query = '';
    _files = fixtureFiles ?? MockLibrary.files();
    _resetVisibleItemLimit();
    unawaited(_presenceService.stop());
    notifyListeners();
  }

  void exitDemoMode() {
    _demoMode = false;
    _currentPath = '/';
    _currentFolderId = organessoniumRootFolderId;
    _query = '';
    _files = const [];
    _resetVisibleItemLimit();
    notifyListeners();
    unawaited(
      _loadFolderSerial(organessoniumRootFolderId, '/', replaceLoaded: true),
    );
  }

  Future<void> _startPresenceIfVisible() async {
    if (readOnlyPhoneVerification) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (_settings.isConfigured &&
        !_demoMode &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
      await _presenceService.start(_settings.botToken);
    }
  }

  Future<void> signOut() async {
    _cancelTransfersForStorageChange();
    await _closeVideoPreviews();
    await _presenceService.stop();
    if (Platform.isAndroid) {
      await _galleryBackupService?.stopWatching();
      await _galleryBackupCompletion?.future;
      final cleared = await const MethodChannel(
        'organessonium/app_data',
      ).invokeMethod<bool>('clearUserData');
      if (cleared != true) throw StateError(_messages.signOutClearFailed);
      return;
    }
    await _videoProgress.clearOnLogout();
    final next = _settings.copyWith(
      botToken: '',
      guildId: '',
      namesChannelId: '',
      appsForumId: '',
      foldersForumId: '',
      serialChannelId: '',
      namesChannelName: '',
      appsForumName: '',
      foldersForumName: '',
      serialChannelName: '',
      channelLookupMode: 'auto',
      galleryBackup: GalleryBackupSettings(
        disclosureAccepted: _settings.galleryBackup.disclosureAccepted,
      ),
    );
    _settings = next;
    _galleryBackupCancelToken?.cancel();
    await _galleryBackupCompletion?.future;
    await _settingsRepository.save(next);
    await _backgroundSyncService.configure(next.galleryBackup);
    await _backupQueueRepository.clearAll();
    _backupSummary = const BackupQueueSummary();
    _clearActiveBackupItems();
    _backupPosition = 0;
    _backupTotal = 0;
    _backupQueueRevision++;
    _backupRunState = BackupRunState.idle;
    _backupMessage = '';
    _backupError = '';
    await _notificationService.cancel(BackupQueueService.notificationId);
    await _settingsRepository.clearToken();
    _discord = null;
    _uploadService = null;
    _downloadService = null;
    await _galleryBackupService?.stopWatching();
    _galleryBackupService = null;
    _demoMode = false;
    _startupError = null;
    _query = '';
    await _resetSerialState(clearDisk: true);
    await _clearSessionCache();
    notifyListeners();
  }

  void setQuery(String value) {
    _query = value;
    _resetVisibleItemLimit();
    notifyListeners();
  }

  void setSortField(FileSortField value) {
    _sortField = value;
    _resetVisibleItemLimit();
    notifyListeners();
  }

  void loadMoreVisibleItems() {
    final total = _currentViewItems().length;
    if (_visibleItemLimit >= total) {
      return;
    }
    _visibleItemLimit = (_visibleItemLimit + _visibleItemPageSize).clamp(
      _initialVisibleItemLimit,
      total,
    );
    notifyListeners();
  }

  Future<void> setViewMode(FileViewMode value) async {
    _viewMode = value;
    _settings = _settings.copyWith(defaultViewMode: value.name);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setPreviewEnabled(bool value) async {
    _settings = _settings.copyWith(previewEnabled: value);
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setKeepPreviewThumbnails(bool value) async {
    _settings = _settings.copyWith(keepPreviewThumbnails: value);
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setPreviewLoadConcurrency(int value) async {
    final normalized = value.clamp(1, AppSettings.maxPreviewLoadConcurrency);
    _settings = _settings.copyWith(previewLoadConcurrency: normalized);
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setPerformanceMode(PerformanceMode value) async {
    _settings = _settings.copyWith(performanceMode: value.storageValue);
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setVideoPreviewQuality(String value) async {
    final normalized = value == 'original' ? 'original' : 'low';
    _settings = _settings.copyWith(videoPreviewQuality: normalized);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setGenerateVideoPreviews480p(bool value) async {
    _settings = _settings.copyWith(generateVideoPreviews480p: value);
    _uploadService?.generateVideoPreviews480p = value;
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setVideoPrefetchChunks(int value) async {
    _settings = _settings.copyWith(videoPrefetchChunks: value.clamp(0, 6));
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  /// Android remote playback never calls the disk-based preview downloader.
  Future<VideoPlayback?> openVideoPreview(
    OrganessoniumFile file, {
    required CancelToken cancelToken,
    void Function(double)? onProgress,
  }) async {
    if (!Platform.isAndroid ||
        _demoMode ||
        !_settings.isConfigured ||
        file.threadId.startsWith('mock_')) {
      return null;
    }
    final generation = _videoGeneration;
    final discord = _requireDiscord();
    _videoOpeningTokens.add(cancelToken);
    try {
      file = await _cachedChecksumDetails(file);
      var localPath = '';
      if (_shouldUseVideoPreview(file)) {
        final path = await _cacheManager.videoPreviewPathFor(file);
        if (await _validPreviewFile(File(path))) {
          localPath = path;
        }
      }
      if (localPath.isEmpty &&
          file.cacheLocalPath.isNotEmpty &&
          await _validPreviewFile(File(file.cacheLocalPath))) {
        if (await _validContentCache(file, file.cacheLocalPath)) {
          localPath = file.cacheLocalPath;
        }
      }
      cancelToken.checkVideoCancellation();
      late final VideoPlayback playback;
      if (localPath.isNotEmpty) {
        playback = await VideoPlayback.openLocal(
          path: localPath,
          fileId: file.id,
          progress: _videoProgress,
          cancelToken: cancelToken,
        );
      } else {
        playback = await DiscordRateLimiter.withPriority(
          DiscordRequestPriority.navigation,
          () async {
            final current = await loadEntryDetails(file);
            cancelToken.checkVideoCancellation();
            if (discord is! VideoStreamingStorage) {
              throw UnsupportedError('Native video streaming is unavailable.');
            }
            final streaming = discord as VideoStreamingStorage;
            final source = await streaming.openVideoStream(
              file: current,
              lowQuality: _shouldUseVideoPreview(current),
              cancelToken: cancelToken,
            );
            try {
              return await VideoPlayback.open(
                source: source,
                storage: streaming,
                prefetch: performanceProfile.videoPrefetchChunks,
                progress: _videoProgress,
                cancelToken: cancelToken,
                onProgress: onProgress,
              );
            } finally {
              await source.close();
            }
          },
        );
      }
      if (generation != _videoGeneration || cancelToken.isCancelled) {
        await playback.dispose();
        throw StateError('Video preview is closed.');
      }
      _videoPlaybacks.add(playback);
      return playback;
    } finally {
      _videoOpeningTokens.remove(cancelToken);
    }
  }

  Future<void> closeVideoPreview(VideoPlayback playback) async {
    _videoPlaybacks.remove(playback);
    await playback.dispose();
  }

  Future<void> _closeVideoPreviews() async {
    _videoGeneration++;
    for (final token in _videoOpeningTokens.toList()) {
      if (!token.isCancelled) token.cancel('Video closed');
    }
    final playbacks = _videoPlaybacks.toList();
    _videoPlaybacks.clear();
    await Future.wait(playbacks.map((p) => p.dispose()));
  }

  bool get standardFileProtectionAvailable =>
      StandardMasterKeyProvider.instance.available;

  Future<void> setFileEncryptionMode(
    String value, {
    bool keyChanged = false,
  }) async {
    final normalized = value == 'custom' ? 'custom' : 'standard';
    if ((normalized == 'standard' && !standardFileProtectionAvailable) ||
        (normalized == 'custom' && !await hasActiveCustomEncryptionKey())) {
      throw StateError(_messages.customKeyUnavailable);
    }
    if (_settings.fileEncryptionMode == normalized && !keyChanged) {
      return;
    }
    _cancelTransfersForStorageChange();
    _settings = _settings.copyWith(fileEncryptionMode: normalized);
    _activeTransferKeyId = await _readTransferKeyId(_settings);
    await _settingsRepository.save(_settings);
    final discord = _discord;
    if (discord != null) {
      _configureDiscordServices(DiscordRestStorageService(_settings));
      await _updateGalleryWatcher();
    }
    if (keyChanged) {
      ++_encryptionKeyRevision;
      _startupError = null;
    }
    notifyListeners();
    if (keyChanged && discord != null) {
      try {
        // An in-flight read may still be completing with the previous key.
        await _refreshFromDiscordFuture?.catchError((_) {});
        await refreshFromDiscord();
      } catch (error) {
        _startupError = _messageFrom(error);
        if (error is MetadataCodecException) {
          _metadataReadErrors[_currentFolderId] = error;
        }
        notifyListeners();
      }
    }
  }

  Future<bool> hasActiveCustomEncryptionKey() async {
    final keyId = await _customEncryptionKeyManager.activeKeyId();
    if (keyId == null) {
      return false;
    }
    try {
      final key = await _customEncryptionKeyManager.resolveKey(keyId);
      key.fillRange(0, key.length, 0);
      return true;
    } on EncryptionKeyNotFoundException {
      return false;
    }
  }

  Future<void> createCustomEncryptionKey(String passphrase) async {
    await _customEncryptionKeyManager.deriveAndStore(passphrase: passphrase);
    await setFileEncryptionMode('custom', keyChanged: true);
  }

  Future<bool> importCustomEncryptionKey({
    Future<String?> Function(bool protected)? authorize,
  }) async {
    final selected = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[_customRecoveryType],
    );
    if (selected == null) {
      return false;
    }

    try {
      final length = await selected.length();
      if (!{
        CustomEncryptionKeyManager.recoveryFileLength,
        CustomEncryptionKeyManager.oek1RecoveryFileLength,
        CustomEncryptionKeyManager.legacyRecoveryFileLength,
      }.contains(length)) {
        throw const InvalidEncryptionRecoveryFileException(
          'unexpected file length',
        );
      }

      final password = await authorize?.call(
        length == CustomEncryptionKeyManager.recoveryFileLength,
      );
      if (_notificationDisposed || (authorize != null && password == null)) {
        return false;
      }
      // Android's picker can return read-only bytes. Cleanup owns this copy.
      final recoveryBytes = Uint8List.fromList(await selected.readAsBytes());
      try {
        await _customEncryptionKeyManager.importRecovery(
          recoveryBytes,
          password: password,
        );
        await setFileEncryptionMode('custom', keyChanged: true);
        return true;
      } finally {
        recoveryBytes.fillRange(0, recoveryBytes.length, 0);
      }
    } finally {
      await _deleteAndroidPickerCacheCopy(selected);
    }
  }

  Future<void> _deleteAndroidPickerCacheCopy(XFile selected) async {
    if (!Platform.isAndroid || selected.path.isEmpty) {
      return;
    }
    try {
      final cacheDirectory = await getTemporaryDirectory();
      final candidate = File(selected.path);
      if (!await candidate.exists()) {
        return;
      }
      final cachePath = p.normalize(
        await cacheDirectory.resolveSymbolicLinks(),
      );
      final candidatePath = p.normalize(await candidate.resolveSymbolicLinks());
      if (!p.isWithin(cachePath, candidatePath)) {
        return;
      }
      await candidate.delete();
    } catch (_) {
      // Keep the original selection untouched if cache ownership is uncertain.
    }
  }

  Future<void> exportCustomEncryptionKey(String password) async {
    final keyId = await _customEncryptionKeyManager.activeKeyId();
    if (keyId == null) {
      throw StateError(_messages.customKeyUnavailable);
    }

    final recoveryBytes = await _customEncryptionKeyManager.exportRecovery(
      keyId,
      password: password,
    );
    try {
      await _cacheManager.exportBytesToDownloads(
        bytes: recoveryBytes,
        fileName: _customRecoveryFileName,
        mimeType: 'application/octet-stream',
      );
    } finally {
      recoveryBytes.fillRange(0, recoveryBytes.length, 0);
    }
  }

  Future<void> setDownloadThreads(int value) async {
    _settings = _settings.copyWith(downloadThreads: value.clamp(1, 16).toInt());
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setMaxParallelUploads(int value) async {
    _settings = _settings.copyWith(
      maxParallelUploads: value.clamp(1, 16).toInt(),
    );
    _configurePerformanceFromSettings();
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setAutoResumeTransfers(bool value) async {
    _settings = _settings.copyWith(autoResumeTransfers: value);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<bool> setTransferNotificationsEnabled(bool value) async {
    var enabled = value;
    if (enabled) {
      _notificationPermissionFuture = null;
      enabled = await _ensureTransferNotificationPermission(force: true);
    }
    _settings = _settings.copyWith(transferNotificationsEnabled: enabled);
    await _settingsRepository.save(_settings);

    final notificationTasks = _transfers.where(
      (task) =>
          task.direction == TransferDirection.upload ||
          task.direction == TransferDirection.download,
    );
    if (enabled) {
      _notificationSessionTaskIds.addAll(
        notificationTasks
            .where(
              (task) =>
                  task.status == TransferStatus.queued ||
                  task.status == TransferStatus.active,
            )
            .map((task) => task.id),
      );
      _scheduleTransferNotificationSync();
    } else {
      _notificationSessionTaskIds.clear();
      _notificationProgressStep = null;
      _transferNotificationIndeterminate = null;
      _transferNotificationVisible = false;
      await _transferNotificationService.stop();
      await Future.wait(
        notificationTasks.map(
          (task) =>
              _notificationService.cancel(_notificationService.idFor(task.id)),
        ),
      );
    }
    notifyListeners();
    return enabled;
  }

  Future<void> setKeepTransferHistory(bool value) async {
    _settings = _settings.copyWith(keepTransferHistory: value);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setCleanTemporaryOnCancel(bool value) async {
    _settings = _settings.copyWith(cleanTemporaryOnCancel: value);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode value) async {
    _settings = _settings.copyWith(themeMode: value.name);
    await _settingsRepository.save(_settings);
    notifyListeners();
  }

  Future<void> setLanguage(String value) async {
    final locale = preferredAppLocale(value);
    final normalized = locale == null
        ? 'system'
        : appLanguagePreference(locale);
    if (_settings.language == normalized) return;
    _settings = _settings.copyWith(language: normalized);
    notifyListeners();
    await _settingsRepository.save(_settings);
  }

  Future<bool> updateGalleryBackupSettings(
    GalleryBackupSettings next, {
    bool requestMediaPermission = false,
    bool requestNotificationPermission = false,
  }) async {
    if (requestMediaPermission && next.enabled && next.hasMediaTypes) {
      final granted = await _permissionService.requestGallery(
        photos: next.backupPhotos,
        videos: next.backupVideos,
      );
      if (!granted) {
        _backupError = _messages.galleryAccessDenied;
        notifyListeners();
        return false;
      }
    }
    if (requestNotificationPermission &&
        next.enabled &&
        next.progressNotifications) {
      await _permissionService.requestNotifications();
    }
    final wasEnabled = _settings.galleryBackup.enabled;
    final wasPaused = _settings.galleryBackup.paused;
    final previousAlbums = _settings.galleryBackup.selectedAlbumIds;
    if (!next.enabled) {
      next = next.copyWith(clearLastScanAt: true, paused: false);
    }
    _settings = _settings.copyWith(galleryBackup: next);
    notifyListeners();
    if (!next.enabled || next.paused) {
      await _settingsRepository.save(_settings);
      _galleryBackupCancelToken?.cancel();
      if (!next.enabled) {
        _backupSummary = const BackupQueueSummary();
        _backupProgress = 0;
        _backupMessage = '';
        _backupRunState = BackupRunState.idle;
        _backupPosition = 0;
        _backupTotal = 0;
        _clearActiveBackupItems();
        notifyListeners();
      }
      await _backgroundSyncService.configure(next);
      await _galleryBackupCompletion?.future;
      _backupRunState = next.enabled
          ? BackupRunState.paused
          : BackupRunState.idle;
      _clearActiveBackupItems();
      _backupProgress = 0;
      if (!next.enabled) {
        await _backupQueueRepository.clearAll();
        _backupSummary = const BackupQueueSummary();
        _backupPosition = 0;
        _backupTotal = 0;
        _backupQueueRevision++;
      }
      _backupMessage = '';
      await _notificationService.cancel(BackupQueueService.notificationId);
    } else if (_backupRunState == BackupRunState.paused) {
      _backupRunState = BackupRunState.idle;
    }
    await _settingsRepository.save(_settings);
    if (!_sameStringList(previousAlbums, next.selectedAlbumIds)) {
      await _backupQueueRepository.prunePendingToAlbums(next.selectedAlbumIds);
      _backupSummary = await _backupQueueRepository.summary();
      _backupQueueRevision++;
    }
    await _galleryBackupService?.setPaused(next.paused);
    await _backgroundSyncService.configure(next);
    await _updateGalleryWatcher();
    _backupError = '';
    notifyListeners();
    if (next.enabled &&
        !next.paused &&
        next.hasMediaTypes &&
        (!wasEnabled || wasPaused)) {
      unawaited(_runGalleryBackup(requestPermission: false));
    }
    return true;
  }

  Future<void> syncGalleryNow() async {
    await _runGalleryBackup(requestPermission: true);
  }

  Future<void> clearFailedGalleryBackupItems() async {
    await _galleryBackupService?.clearFailed();
    _backupSummary = await _backupQueueRepository.summary();
    _backupQueueRevision++;
    notifyListeners();
  }

  Future<List<BackupQueueItem>> backupQueueItems({
    Set<BackupQueueStatus>? statuses,
  }) {
    return _backupQueueRepository.list(statuses: statuses);
  }

  Future<List<GalleryAlbum>> listGalleryAlbums() async {
    final backup = _settings.galleryBackup;
    if (!backup.hasMediaTypes) {
      return const [];
    }
    final granted = await _permissionService.requestGallery(
      photos: backup.backupPhotos,
      videos: backup.backupVideos,
    );
    if (!granted) {
      throw StateError(_messages.galleryAccessDenied);
    }
    return _requireGalleryBackupService().listAlbums(backup);
  }

  Future<bool> isIgnoringBatteryOptimizations() {
    return _batteryOptimizationService.isIgnoringOptimizations();
  }

  Future<void> openBatteryOptimizationSettings() {
    return _batteryOptimizationService.openSettings();
  }

  Future<void> openAutoStartSettings() {
    return _autoStartPermissionService.openAppSettings();
  }

  void openFolder(OrganessoniumFile folder) {
    if (!folder.isFolder) {
      return;
    }
    final nextPath = PathRules.childPath(
      parentPath: folder.path,
      childName: folder.name,
    );
    _currentPath = nextPath;
    _currentFolderId = folder.id;
    _folderIdByPath[nextPath] = folder.id;
    _folderPathById[folder.id] = nextPath;
    _query = '';
    _resetVisibleItemLimit();
    notifyListeners();
    unawaited(_loadCurrentFolderSerial());
  }

  void navigateTo(String path) {
    final normalized = PathRules.normalize(path);
    final folderId = _folderIdByPath[normalized];
    if (folderId == null) {
      return;
    }
    _currentPath = normalized;
    _currentFolderId = folderId;
    _query = '';
    _resetVisibleItemLimit();
    notifyListeners();
    unawaited(_loadCurrentFolderSerial());
  }

  Future<void> refreshFiles() => DiscordRateLimiter.withPriority(
    DiscordRequestPriority.navigation,
    _refreshFiles,
  );

  Future<void> _refreshFiles() async {
    await _updateConnectivity();
    if (_offline) {
      await _loadCurrentFolderSerial();
      return;
    }
    if (_settings.isConfigured && !_demoMode) {
      await refreshFromDiscord(countEntireLibrary: true);
      if (_pendingDeletionBatches.isNotEmpty) {
        unawaited(_resumePendingDeletions());
      }
      return;
    }

    await _loadFolderSerial(
      organessoniumRootFolderId,
      '/',
      replaceLoaded: true,
    );
  }

  Future<void> saveSettings(
    AppSettings settings, {
    bool validateRemote = false,
  }) async {
    final normalized = settings.copyWith(
      botToken: settings.botToken.trim().isEmpty
          ? _settings.botToken
          : settings.botToken.trim(),
      namesChannelId: settings.namesChannelId.trim(),
      appsForumId: settings.appsForumId.trim(),
      foldersForumId: settings.foldersForumId.trim(),
      serialChannelId: settings.serialChannelId.trim(),
      namesChannelName: settings.namesChannelName.trim(),
      appsForumName: settings.appsForumName.trim(),
      foldersForumName: settings.foldersForumName.trim(),
      serialChannelName: settings.serialChannelName.trim(),
      channelLookupMode: settings.channelLookupMode == 'id'
          ? 'id'
          : settings.channelLookupMode == 'name'
          ? 'name'
          : 'auto',
      guildId: settings.guildId.trim(),
      language: _normalizeLanguage(settings.language),
      themeMode: _normalizeThemeMode(settings.themeMode),
      performanceMode: performanceModeFromStorage(
        settings.performanceMode,
      ).storageValue,
      downloadThreads: settings.downloadThreads.clamp(1, 16).toInt(),
      maxParallelUploads: settings.maxParallelUploads.clamp(1, 16).toInt(),
      previewLoadConcurrency: settings.previewLoadConcurrency
          .clamp(1, 8)
          .toInt(),
    );

    final nextKeyId = await _readTransferKeyId(normalized);
    final storageChanged =
        normalized.transferScopeFor(nextKeyId) != _transferStorageScope;
    final service = normalized.isConfigured || validateRemote
        ? DiscordRestStorageService(normalized)
        : null;
    if (validateRemote) await service!.validateSettings(normalized);
    if (storageChanged) _cancelTransfersForStorageChange();

    await _settingsRepository.save(normalized);
    _settings = normalized;
    _activeTransferKeyId = nextKeyId;
    if (service != null) _configureDiscordServices(service);
    _configurePerformanceFromSettings();
    startResourceMonitoring();
    _demoMode = false;
    _startupError = null;
    if (storageChanged) {
      await _resetSerialState(clearDisk: true);
      await _recoverPersistentTransfers();
    }
    if (normalized.isConfigured) {
      unawaited(_startPresenceIfVisible());
    } else {
      unawaited(_presenceService.stop());
    }
    await _backgroundSyncService.configure(normalized.galleryBackup);
    await _updateGalleryWatcher();
    notifyListeners();
  }

  Future<void> configureDiscordFromToken(
    String botToken, {
    bool createMissingChannels = false,
    String namesChannelId = '',
    String appsForumId = '',
    String foldersForumId = '',
    String serialChannelId = '',
    String namesChannelName = '',
    String appsForumName = '',
    String foldersForumName = '',
    String serialChannelName = '',
  }) async {
    final token = botToken.trim();
    if (token.isEmpty) {
      throw StateError(_messages.botTokenRequired);
    }

    if (!standardFileProtectionAvailable &&
        (_settings.fileEncryptionMode != 'custom' ||
            !await hasActiveCustomEncryptionKey())) {
      throw StateError(_messages.customKeyUnavailable);
    }

    final base = _settings.copyWith(botToken: token);
    final service = DiscordRestStorageService(base);
    final reuseSavedChannels =
        needsBotTokenReentry &&
        base.isConfigured &&
        !createMissingChannels &&
        [
          namesChannelId,
          appsForumId,
          foldersForumId,
          serialChannelId,
          namesChannelName,
          appsForumName,
          foldersForumName,
          serialChannelName,
        ].every((value) => value.trim().isEmpty);
    final discovered = reuseSavedChannels
        ? await service.resolveConfiguredSettings()
        : await service.discoverStorageSettings(
            createMissingChannels: createMissingChannels,
            namesChannelId: namesChannelId,
            appsForumId: appsForumId,
            foldersForumId: foldersForumId,
            serialChannelId: serialChannelId,
            namesChannelName: namesChannelName,
            appsForumName: appsForumName,
            foldersForumName: foldersForumName,
            serialChannelName: serialChannelName,
          );
    // Saving the configured account exposes Files before hydration starts.
    final initialRootRead = _settings.isConfigured ? null : Object();
    if (initialRootRead != null) _initialRootRead = initialRootRead;
    Future<void>? indexWork;
    try {
      await saveSettings(discovered, validateRemote: false);
      if (_startupIndexTask == null) {
        final discord = _discord;
        _runStartupIndexWork(() async {
          await _updateConnectivity(skipRefreshWhenBackOnline: true);
          if (!identical(discord, _discord) || _notificationDisposed) return;
          await DiscordRateLimiter.withPriority(
            DiscordRequestPriority.hydration,
            _verifyStartupSerials,
          );
        }());
      }
      indexWork = _startupIndexTask;
    } finally {
      if (initialRootRead != null) {
        unawaited(
          (indexWork ?? Future<void>.value()).whenComplete(() {
            if (!identical(_initialRootRead, initialRootRead)) return;
            _initialRootRead = null;
            if (!_notificationDisposed &&
                !isFolderLoaded(organessoniumRootFolderId)) {
              notifyListeners();
            }
          }),
        );
      }
    }
  }

  Future<void> refreshFromDiscord({
    bool scanSerialCatalog = true,
    bool countEntireLibrary = false,
    Set<String> verifyDeletedIds = const {},
    bool publishPendingDeletionChanges = false,
    bool awaitSerialSync = false,
  }) {
    final running = _refreshFromDiscordFuture;
    if (running != null) {
      if (verifyDeletedIds.isEmpty &&
          !publishPendingDeletionChanges &&
          !awaitSerialSync &&
          !countEntireLibrary) {
        return running;
      }
      return running.then(
        (_) => refreshFromDiscord(
          scanSerialCatalog: scanSerialCatalog,
          countEntireLibrary: countEntireLibrary,
          verifyDeletedIds: verifyDeletedIds,
          publishPendingDeletionChanges: publishPendingDeletionChanges,
          awaitSerialSync: awaitSerialSync,
        ),
      );
    }

    late final Future<void> future;
    future =
        _refreshFromDiscordInternal(
          scanSerialCatalog: scanSerialCatalog,
          countEntireLibrary: countEntireLibrary,
          verifyDeletedIds: verifyDeletedIds,
          publishPendingDeletionChanges: publishPendingDeletionChanges,
          awaitSerialSync: awaitSerialSync,
        ).whenComplete(() {
          if (identical(_refreshFromDiscordFuture, future)) {
            _refreshFromDiscordFuture = null;
          }
        });
    _refreshFromDiscordFuture = future;
    return future;
  }

  Future<void> _refreshFromDiscordInternal({
    required bool scanSerialCatalog,
    required bool countEntireLibrary,
    required Set<String> verifyDeletedIds,
    required bool publishPendingDeletionChanges,
    required bool awaitSerialSync,
  }) async {
    final refreshEpoch = ++_refreshFromDiscordEpoch;
    await _updateConnectivity(skipRefreshWhenBackOnline: true);
    if (_offline) return;
    final refreshClock = Stopwatch()..start();
    _setBusy(true);
    _serverLoading = true;
    _serverScannedMessages = 0;
    _serverLoadMessage = _messages.checkingIndexSerials;
    _serverLoadMessageNotifier.value = _serverLoadMessage;
    notifyListeners();

    try {
      final readWholeLibrary =
          countEntireLibrary &&
          verifyDeletedIds.isEmpty &&
          !publishPendingDeletionChanges &&
          !awaitSerialSync;
      final discord = _discord;
      if (readWholeLibrary && discord != null) {
        final startup = _startupIndexTask;
        if (startup != null) {
          await startup;
          if (refreshEpoch != _refreshFromDiscordEpoch) return;
        }
        if ((startup == null || !hasCompleteLibrarySummary) &&
            identical(discord, _discord)) {
          await _verifyStartupSerials(force: scanSerialCatalog);
        }
        if (refreshEpoch != _refreshFromDiscordEpoch) return;
      } else {
        if (scanSerialCatalog || !_remoteSerialCatalogLoaded) {
          await _loadRemoteSerialCatalog(force: scanSerialCatalog);
        }
        final targets = <String, String>{
          organessoniumRootFolderId: '/',
          _currentFolderId: _currentPath,
        };
        for (final batch in _pendingDeletionBatches.values) {
          for (final entry in batch.entries) {
            if (verifyDeletedIds.contains(entry.id)) {
              targets[entry.parentFolderId] =
                  _folderPathById[entry.parentFolderId] ?? '/';
            }
          }
        }
        if (countEntireLibrary) {
          for (final descriptor in _remoteSerialCatalog.values) {
            if (targets.containsKey(descriptor.serialId)) continue;
            final previousHash = await _folderSerialRepository
                .cachedSerialSha256(descriptor.serialId);
            final serial = await _ensureRemoteSerialCached(descriptor);
            if (refreshEpoch != _refreshFromDiscordEpoch) return;
            final path = _folderPathById[descriptor.serialId];
            if (serial != null &&
                path != null &&
                isFolderLoaded(descriptor.serialId) &&
                previousHash != descriptor.sha256) {
              await _loadFolderSerial(descriptor.serialId, path, notify: false);
            }
          }
        }
        for (final target in targets.entries) {
          final descriptor = _remoteSerialCatalog[target.key];
          final previousHash = await _folderSerialRepository.cachedSerialSha256(
            target.key,
          );
          final serial = descriptor == null
              ? null
              : await _ensureRemoteSerialCached(descriptor);
          if (serial == null ||
              verifyDeletedIds.isNotEmpty ||
              publishPendingDeletionChanges ||
              awaitSerialSync) {
            await _reconcileFolderFromDiscord(
              folderId: target.key,
              folderPath: target.value,
              notify: target.key == _currentFolderId,
            );
          } else if (!isFolderLoaded(target.key) ||
              previousHash != descriptor!.sha256) {
            await _loadFolderSerial(
              target.key,
              target.value,
              notify: target.key == _currentFolderId,
            );
          }
          if (refreshEpoch != _refreshFromDiscordEpoch) return;
        }
        if (countEntireLibrary) {
          await _restoreCachedLibrarySummary(reportProgress: true);
          if (refreshEpoch != _refreshFromDiscordEpoch) return;
        }
      }
      final seconds = (refreshClock.elapsedMilliseconds / 1000).toStringAsFixed(
        1,
      );
      _serverLoadMessage = _messages.indexUpdatedIn(seconds);
      _serverLoadMessageNotifier.value = _serverLoadMessage;
      notifyListeners();
    } finally {
      if (refreshEpoch == _refreshFromDiscordEpoch) {
        _serverLoading = false;
        _setBusy(false);
      }
    }
  }

  /// Reads cached serial totals when the drawer has no complete summary yet.
  Future<void> ensureCompleteLibrarySummary() {
    if (_completeLibrarySummary != null ||
        !_settings.isConfigured ||
        _demoMode ||
        _offline) {
      return Future<void>.value();
    }
    return _startupIndexTask ?? _restoreCachedLibrarySummary();
  }

  void _setCompleteLibrarySummary(LibraryStorageSummary summary) {
    _setLibrarySummary(summary, complete: true);
  }

  void _setLibrarySummary(
    LibraryStorageSummary summary, {
    required bool complete,
  }) {
    _completeLibrarySummary = complete ? summary : null;
    _partialLibrarySummary = complete ? null : summary;
    _serverItemCount = summary.totalItems;
    _serverFileCount = summary.fileCount;
  }

  void _validateUploadDestination(String parentFolderId) {
    if (_trashFolderIds.contains(parentFolderId) ||
        PathRules.isInside(
          _folderPathById[parentFolderId] ?? '/',
          organessoniumTrashPath,
        )) {
      throw StateError('Não é possível enviar arquivos para a lixeira.');
    }
  }

  String _uploadNameKey(String name) => UploadService.nameKey(name);

  Map<PickedFileSource, OrganessoniumFile?> _findUploadConflicts(
    Iterable<PickedFileSource> sources, {
    required String parentFolderId,
  }) {
    _validateUploadDestination(parentFolderId);
    final existingByName = <String, OrganessoniumFile>{};
    for (final entry in _files) {
      if (!entry.isFile || entry.parentFolderId != parentFolderId) {
        continue;
      }
      existingByName.putIfAbsent(_uploadNameKey(entry.name), () => entry);
    }
    final pendingNames = {
      for (final transfer in _persistentTransfers)
        if (!transfer.isTerminal &&
            transfer.transferType == PersistentTransferType.upload &&
            transfer.targetFolderId == parentFolderId)
          _uploadNameKey(transfer.fileName),
    };
    final conflicts = <PickedFileSource, OrganessoniumFile?>{};
    final selectedNames = <String>{};
    for (final source in sources) {
      final key = _uploadNameKey(source.displayName);
      final existing = existingByName[key];
      if (!selectedNames.add(key) ||
          existing != null ||
          pendingNames.contains(key)) {
        conflicts[source] = existing;
      }
    }
    return conflicts;
  }

  List<String> _duplicateNames(
    Map<PickedFileSource, OrganessoniumFile?> conflicts,
  ) {
    final names = <String>[];
    final seen = <String>{};
    for (final source in conflicts.keys) {
      final key = _uploadNameKey(source.displayName);
      if (seen.add(key)) {
        names.add(source.displayName);
      }
    }
    return names;
  }

  OrganessoniumFile? _findUploadConflict(
    String name, {
    required String parentFolderId,
  }) {
    final key = _uploadNameKey(name);
    for (final entry in _files) {
      if (entry.isFile &&
          entry.parentFolderId == parentFolderId &&
          _uploadNameKey(entry.name) == key) {
        return entry;
      }
    }
    return null;
  }

  Future<OrganessoniumFile> _publishUploadedReplacement({
    required OrganessoniumFile oldEntry,
    required OrganessoniumFile uploaded,
    TransferProgress? onProgress,
    TransferRetryWait? onRetryWait,
    CancelToken? cancelToken,
  }) async {
    OrganessoniumFile saved;
    final discord = _requireDiscord();
    final scope = _transferStorageScope;
    final checkpoint = _transferManager.stateForVersion(uploaded.versionId);
    final base = checkpoint?.replacementMetadata == null
        ? oldEntry
        : const MetadataService()
              .parseMap(checkpoint!.replacementMetadata!)
              .toOrganessoniumFile(metadataMessageId: oldEntry.namesMessageId);
    try {
      final remoteOld = await discord.loadEntryDetails(
        namesMessageId: oldEntry.namesMessageId,
        parentFolderId: oldEntry.parentFolderId,
      );
      if (!_isRegistrySessionCurrent(discord, scope)) {
        throw StateError(_messages.replacementFileChanged);
      }
      if (remoteOld.versionId == uploaded.versionId &&
          remoteOld.id == uploaded.id) {
        if (remoteOld.contentIdentity != uploaded.contentIdentity) {
          throw StateError(_messages.replacementFileChanged);
        }
        final confirmed = remoteOld.copyWith(path: oldEntry.path);
        await _fileRepository.upsert(confirmed);
        if (!_isRegistrySessionCurrent(discord, scope)) {
          throw StateError(_messages.replacementFileChanged);
        }
        _hydratedEntries[confirmed.id] = confirmed;
        return confirmed;
      }
      if (remoteOld.id != base.id ||
          remoteOld.versionIdentity != base.versionIdentity ||
          remoteOld.contentIdentity != base.contentIdentity) {
        throw StateError(_messages.replacementFileChanged);
      }
      final replacement = uploaded.copyWith(
        uploadedAt: remoteOld.uploadedAt,
        name: remoteOld.name,
        path: oldEntry.path,
        parentFolderId: remoteOld.parentFolderId,
        favorite: remoteOld.favorite,
        previousVersions: [
          remoteOld.archivedSnapshot(uploaded.contentUploadedAt),
          ...remoteOld.previousVersions,
        ],
      );
      saved = await discord.replaceRegistryEntry(
        remoteOld,
        replacement,
        onProgress: onProgress,
        onRetryWait: onRetryWait,
        cancelToken: cancelToken,
      );
    } catch (error, stackTrace) {
      if (!_isRegistrySessionCurrent(discord, scope)) rethrow;
      // A connection failure can arrive after Discord accepted the edit.
      // Never delete either payload after an ambiguous publication outcome.
      await _debugLog.log(
        'upload.duplicate_check.replacement_error',
        fields: {'oldFileId': oldEntry.id, 'newFileId': uploaded.id},
        error: error,
        stackTrace: stackTrace,
      );
      if (uploaded.id != oldEntry.id) {
        _files = List<OrganessoniumFile>.of(_files)
          ..removeWhere((entry) => entry.id == uploaded.id);
      }
      try {
        if (uploaded.id != oldEntry.id) {
          await _fileRepository.delete(uploaded.id);
        }
      } catch (cleanupError, cleanupStackTrace) {
        await _debugLog.log(
          'upload.duplicate_check.local_cleanup_error',
          fields: {'fileId': uploaded.id},
          error: cleanupError,
          stackTrace: cleanupStackTrace,
        );
      }
      rethrow;
    }

    if (!_isRegistrySessionCurrent(discord, scope)) {
      throw StateError(_messages.replacementFileChanged);
    }
    _hydratedEntries.remove(oldEntry.id);
    _files = List<OrganessoniumFile>.of(_files)
      ..removeWhere((entry) => entry.id == oldEntry.id)
      ..removeWhere((entry) => entry.id == saved.id)
      ..add(saved);
    if (saved.id != oldEntry.id) await _fileRepository.delete(oldEntry.id);
    await _fileRepository.upsert(saved);
    if (!_isRegistrySessionCurrent(discord, scope)) {
      throw StateError(_messages.replacementFileChanged);
    }
    if (saved.isFile) {
      _hydratedEntries[saved.id] = saved;
    }
    return saved;
  }

  bool _isRegistrySessionCurrent(DiscordStorageService discord, String scope) =>
      !_notificationDisposed &&
      identical(discord, _discord) &&
      scope == _transferStorageScope;

  Future<OrganessoniumFile> restoreFileVersion(
    OrganessoniumFile current,
    OrganessoniumFile version,
  ) async {
    _ensureConfiguredForNetwork();
    final discord = _requireDiscord();
    final scope = _transferStorageScope;
    final latest = await discord.loadEntryDetails(
      namesMessageId: current.namesMessageId,
      parentFolderId: current.parentFolderId,
    );
    if (!_isRegistrySessionCurrent(discord, scope) || latest.id != current.id) {
      throw StateError(_messages.versionFileChanged);
    }
    final selected = latest.previousVersions
        .where((item) => item.versionIdentity == version.versionIdentity)
        .firstOrNull;
    if (selected == null) {
      throw StateError(_messages.versionUnavailable);
    }
    final restored = selected.copyWith(
      uploadedAt: latest.uploadedAt,
      modifiedAt: DateTime.now().toUtc(),
      isHistoricalVersion: false,
      name: latest.name,
      path: current.path,
      parentFolderId: latest.parentFolderId,
      favorite: latest.favorite,
      previousVersions: [
        latest.archivedSnapshot(DateTime.now().toUtc()),
        ...latest.previousVersions.where(
          (item) => item.versionIdentity != selected.versionIdentity,
        ),
      ],
    );
    final saved = await discord.replaceRegistryEntry(latest, restored);
    if (!_isRegistrySessionCurrent(discord, scope)) {
      throw StateError(_messages.versionFileChanged);
    }
    _hydratedEntries.remove(latest.id);
    _files = List<OrganessoniumFile>.of(_files)
      ..removeWhere((item) => item.id == latest.id || item.id == saved.id)
      ..add(saved);
    if (latest.id != saved.id) await _fileRepository.delete(latest.id);
    await _fileRepository.upsert(saved);
    if (!_isRegistrySessionCurrent(discord, scope)) {
      throw StateError(_messages.versionFileChanged);
    }
    _hydratedEntries[saved.id] = saved;
    notifyListeners();
    await _refreshAfterMutation(folderIds: [saved.parentFolderId]);
    return saved;
  }

  Future<int> pickAndUpload({UploadDuplicateResolver? onDuplicateFiles}) async {
    _ensureConfiguredForNetwork();
    final discord = _requireDiscord();
    final scope = _transferStorageScope;
    final logicalPath = _currentPath;
    final parentFolderId = _uploadFolderIdForPath(logicalPath);
    late final PickedFileBatch selection;
    try {
      selection = await _pickedFileStager.pickMultiple();
    } catch (error, stackTrace) {
      await _debugLog.log(
        'upload.picker.error',
        error: error,
        stackTrace: stackTrace,
      );
      throw UploadBatchException(
        _messages.selectedFilesReadFailed(_messageFrom(error)),
      );
    }
    if (!_isRegistrySessionCurrent(discord, scope)) return 0;

    if (selection.files.isEmpty) {
      if (selection.failures.isEmpty) {
        return 0;
      }
      final error = UploadBatchException(
        _messages.noFilesPrepared(selection.failures.first.message),
      );
      await _debugLog.log(
        'upload.picker.no_readable_files',
        fields: {'failureCount': selection.failures.length},
        error: error,
        stackTrace: StackTrace.current,
      );
      throw error;
    }

    return _uploadPickedBatch(
      selection,
      logicalPath: logicalPath,
      parentFolderId: parentFolderId,
      onDuplicateFiles: onDuplicateFiles,
    );
  }

  Future<int> uploadSharedFiles(
    PickedFileBatch selection, {
    required String path,
    required String parentFolderId,
    UploadDuplicateResolver? onDuplicateFiles,
  }) {
    _ensureConfiguredForNetwork();
    return _uploadPickedBatch(
      selection,
      logicalPath: path,
      parentFolderId: parentFolderId,
      onDuplicateFiles: onDuplicateFiles,
    );
  }

  Future<int> _uploadPickedBatch(
    PickedFileBatch selection, {
    required String logicalPath,
    required String parentFolderId,
    UploadDuplicateResolver? onDuplicateFiles,
  }) async {
    final uploadService = _requireUploadService();
    final discord = _requireDiscord();
    final scope = _transferStorageScope;
    final files = selection.files;
    final conflicts = _findUploadConflicts(
      files,
      parentFolderId: parentFolderId,
    );
    final decisions = conflicts.isEmpty || onDuplicateFiles == null
        ? <String, UploadDuplicateAction>{}
        : await onDuplicateFiles(_duplicateNames(conflicts));
    if (decisions == null || !_isRegistrySessionCurrent(discord, scope)) {
      return 0;
    }
    final actionsByName = {
      for (final decision in decisions.entries)
        _uploadNameKey(decision.key): decision.value,
    };
    UploadDuplicateAction actionFor(PickedFileSource source) =>
        conflicts.containsKey(source)
        ? actionsByName[_uploadNameKey(source.displayName)] ??
              UploadDuplicateAction.keepBoth
        : UploadDuplicateAction.keepBoth;
    final jobs = [
      for (final source in files)
        if (actionFor(source) != UploadDuplicateAction.ignore)
          (
            id: _uuid.v4(),
            source: source,
            cancelToken: CancelToken(),
            replace: actionFor(source) == UploadDuplicateAction.replace,
            existing: conflicts[source],
          ),
    ];
    final totalRequested = jobs.length + selection.failures.length;
    final failures = <_UploadBatchFailure>[];
    final unrecorded = <String>{};
    var nextIndex = 0;
    var uploaded = 0;
    final confirmed = <OrganessoniumFile>[];
    final previousEntries = <OrganessoniumFile>[];

    for (var index = selection.failures.length - 1; index >= 0; index--) {
      final failure = selection.failures[index];
      final error = UploadBatchException(
        '${failure.displayName}: ${failure.message}',
      );
      final id = _uuid.v4();
      _addTransfer(
        TransferTask.create(
          id: id,
          title: failure.displayName,
          direction: TransferDirection.upload,
        ).copyWith(status: TransferStatus.error, message: failure.message),
        announce: false,
      );
      failures.add(
        _UploadBatchFailure(error: error, stackTrace: StackTrace.current),
      );
    }

    for (var index = jobs.length - 1; index >= 0; index--) {
      if (!_isRegistrySessionCurrent(discord, scope)) return 0;
      final job = jobs[index];
      final task = TransferTask.create(
        id: job.id,
        title: job.source.displayName,
        direction: TransferDirection.upload,
        sizeBytes: job.source.sizeBytes,
      );
      try {
        if (Platform.isAndroid) {
          await _transferManager.rememberUploadSelection(
            transferId: job.id,
            fileName: job.source.displayName,
            sizeBytes: job.source.sizeBytes,
            targetFolderId: parentFolderId,
            logicalPath: logicalPath,
          );
        }
        if (!_isRegistrySessionCurrent(discord, scope)) return 0;
        _cancelTokens[job.id] = job.cancelToken;
        _addTransfer(task, announce: index == 0);
      } catch (error, stackTrace) {
        unrecorded.add(job.id);
        failures.add(_UploadBatchFailure(error: error, stackTrace: stackTrace));
        _addTransfer(
          task.copyWith(
            status: TransferStatus.error,
            message: _messageFrom(error),
          ),
          announce: false,
        );
      }
    }

    Future<void> processJob(int index, {bool grouped = false}) async {
      final job = jobs[index];
      if (unrecorded.contains(job.id)) return;
      final source = job.source;
      StagedPickedFile? stagedFile;
      var retainStaging = false;
      void Function()? releaseSlot;
      final nameKey = '$parentFolderId/${_uploadNameKey(source.displayName)}';
      final previousUpload = _uploadNameTails[nameKey];
      final nameDone = Completer<void>();
      _uploadNameTails[nameKey] = nameDone.future;
      try {
        // Serialize only equal destination/name pairs, not unrelated uploads.
        if (previousUpload != null) {
          await Future.any<void>([
            previousUpload,
            job.cancelToken.whenCancel.then<void>((error) => throw error),
          ]).timeout(UploadService.queueWait);
        }
        if (!grouped) {
          releaseSlot = await _uploadConcurrency.acquire(
            cancelToken: job.cancelToken,
            maxWait: UploadService.queueWait,
          );
        }
        if (job.cancelToken.isCancelled) {
          throw job.cancelToken.cancelError!;
        }
        _updateTransfer(
          job.id,
          status: TransferStatus.active,
          progress: 0,
          message: _messages.transferPreparing,
        );
        final currentFile = await source.stage(cancelToken: job.cancelToken);
        stagedFile = currentFile;
        if (!_isRegistrySessionCurrent(discord, scope)) return;
        if (job.cancelToken.isCancelled) {
          throw job.cancelToken.cancelError!;
        }
        final replacing = job.replace
            ? _findUploadConflict(
                    source.displayName,
                    parentFolderId: parentFolderId,
                  ) ??
                  job.existing
            : null;
        final cachedUpload = await _uploadBatchFile(
          transferId: job.id,
          uploadService: uploadService,
          file: currentFile.file,
          logicalPath: logicalPath,
          parentFolderId: parentFolderId,
          replacing: replacing,
          cancelToken: job.cancelToken,
          slotHeld: !grouped,
          onProgress: (progress, message) {
            _updateTransfer(
              job.id,
              status: TransferStatus.active,
              progress: progress,
              message: message,
            );
          },
        );
        uploaded++;
        confirmed.add(cachedUpload);
        if (replacing != null) previousEntries.add(replacing);
        _updateTransfer(
          job.id,
          status: TransferStatus.done,
          progress: 1,
          message: _messages.uploadComplete,
          resultFile: cachedUpload,
        );
      } catch (error, stackTrace) {
        if (stagedFile == null) {
          await _recordUploadTransferFailure(
            job.id,
            error,
            cancelled: _isCancel(error),
            refreshPersistentTransfers: false,
          );
        }
        retainStaging =
            _isForegroundTimeoutCancellation(error) ||
            !_isCancel(error) ||
            !_settings.cleanTemporaryOnCancel;
        failures.add(_UploadBatchFailure(error: error, stackTrace: stackTrace));
        _updateTransfer(
          job.id,
          status: _isCancel(error)
              ? TransferStatus.canceled
              : TransferStatus.error,
          message: _isCancel(error)
              ? _messages.transferCanceled
              : _messageFrom(error),
        );
        await _debugLog.log(
          'upload.batch.file_error',
          fields: {
            'transferId': job.id,
            'name': source.displayName,
            'fileIndex': index,
            'fileCount': jobs.length,
          },
          error: error,
          stackTrace: stackTrace,
        );
      } finally {
        if (stagedFile != null && !retainStaging) {
          await _disposeStagedPickedFile(stagedFile);
        }
        _cancelTokens.remove(job.id);
        _foregroundTimeoutReasons.remove(job.id);
        releaseSlot?.call();
        // A cancelled waiter must leave the earlier same-name upload ordered.
        nameDone.complete(previousUpload);
        unawaited(
          nameDone.future.then((_) {
            if (identical(_uploadNameTails[nameKey], nameDone.future)) {
              _uploadNameTails.remove(nameKey);
            }
          }),
        );
      }
    }

    bool canGroup(int index) {
      final job = jobs[index];
      return !job.replace &&
          !unrecorded.contains(job.id) &&
          UploadService.canGroupFileSize(job.source.sizeBytes);
    }

    Future<void> worker() async {
      while (_isRegistrySessionCurrent(discord, scope) &&
          nextIndex < jobs.length) {
        final first = nextIndex++;
        if (!canGroup(first)) {
          await processJob(first);
          continue;
        }
        final indexes = [first];
        final names = {_uploadNameKey(jobs[first].source.displayName)};
        while (indexes.length < UploadService.smallBatchLimit &&
            nextIndex < jobs.length &&
            canGroup(nextIndex) &&
            names.add(_uploadNameKey(jobs[nextIndex].source.displayName))) {
          indexes.add(nextIndex++);
        }
        if (indexes.length == 1) {
          await processJob(first);
        } else {
          await uploadService.withSmallFileBatch([
            for (final index in indexes) () => processJob(index, grouped: true),
          ]);
        }
      }
    }

    if (jobs.isNotEmpty) {
      unawaited(_refreshPerformanceProfile());
      final workerCount = _uploadConcurrency.maxConcurrent
          .clamp(1, jobs.length)
          .toInt();
      await uploadService.withBatch(
        () => Future.wait(List.generate(workerCount, (_) => worker())),
      );
    }
    if (confirmed.isNotEmpty) {
      unawaited(
        _publishUploadSerials(uploadService, confirmed, previousEntries),
      );
    }
    await _refreshPersistentTransfers();

    final nonCancelFailures = failures
        .where((failure) => !_isCancel(failure.error))
        .toList(growable: false);
    if (nonCancelFailures.isNotEmpty) {
      final firstFailure = nonCancelFailures.first;
      final message = _messages.uploadPartialFailure(
        uploaded,
        totalRequested,
        nonCancelFailures.length,
        _messageFrom(firstFailure.error),
      );
      await _debugLog.log(
        'upload.batch.error',
        fields: {
          'requested': totalRequested,
          'uploaded': uploaded,
          'failed': nonCancelFailures.length,
        },
        error: firstFailure.error,
        stackTrace: firstFailure.stackTrace,
      );
      throw UploadBatchException(message);
    }
    return uploaded;
  }

  Future<OrganessoniumFile> _uploadBatchFile({
    required String transferId,
    required UploadService uploadService,
    required File file,
    required String logicalPath,
    required String parentFolderId,
    required OrganessoniumFile? replacing,
    required CancelToken cancelToken,
    required TransferProgress onProgress,
    required bool slotHeld,
  }) async {
    if (!await file.exists()) {
      throw FileSystemException(_messages.selectedFileMissing, file.path);
    }
    if (await file.length() <= 0) {
      throw FileSystemException(_messages.selectedFileEmpty, file.path);
    }
    try {
      final transferRecorder = await _prepareUploadTransferRecorder(
        transferId: transferId,
        file: file,
        parentFolderId: parentFolderId,
        logicalPath: logicalPath,
        replacing: replacing,
        refreshPersistentTransfers: false,
      );
      final uploaded = await uploadService.upload(
        file: file,
        logicalPath: logicalPath,
        parentFolderId: parentFolderId,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        onRetryWait: (retryAt) => _updateTransfer(
          transferId,
          retryAt: retryAt,
          clearRetry: retryAt == null,
        ),
        cacheSourcePath: false,
        slotHeld: slotHeld,
        publishMetadata: replacing == null,
        onProgress: onProgress,
      );
      final cachedUpload = replacing == null
          ? uploaded
          : await _publishUploadedReplacement(
              oldEntry: replacing,
              uploaded: uploaded,
              onRetryWait: (retryAt) => _updateTransfer(
                transferId,
                retryAt: retryAt,
                clearRetry: retryAt == null,
              ),
              onProgress: onProgress,
              cancelToken: cancelToken,
            );
      _upsertInMemorySilently(cachedUpload);
      await _cacheFolderMutation(cachedUpload, replacedId: replacing?.id);
      await _completeUploadTransferState(
        transferId,
        metadataMessageId: cachedUpload.namesMessageId,
        refreshPersistentTransfers: false,
      );
      return cachedUpload;
    } catch (error) {
      await _recordUploadTransferFailure(
        transferId,
        error,
        cancelled: _isCancel(error),
        refreshPersistentTransfers: false,
      );
      rethrow;
    }
  }

  Future<void> _disposeStagedPickedFile(StagedPickedFile stagedFile) async {
    try {
      await stagedFile.dispose();
    } catch (error, stackTrace) {
      await _debugLog.log(
        'upload.picker.cleanup_error',
        fields: {'name': p.basename(stagedFile.file.path)},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> createMarkdownFile({
    required String name,
    required String content,
    UploadDuplicateResolver? onDuplicateFiles,
  }) async {
    _ensureConfiguredForNetwork();
    var fileName = PathRules.cleanFileName(name);
    if (!fileName.toLowerCase().endsWith('.md')) {
      fileName = '$fileName.md';
    }
    if (fileName.toLowerCase() == '.md') {
      fileName = _messages.markdownFallbackFileName;
    }

    final tempDir = await Directory.systemTemp.createTemp(
      'organessonium_markdown_',
    );
    final tempFile = File(tempDir.path + Platform.pathSeparator + fileName);
    try {
      await tempFile.writeAsString(content.isEmpty ? '\n' : content);
      await uploadFile(
        tempFile,
        cacheSourcePath: false,
        onDuplicateFiles: onDuplicateFiles,
      );
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {
        // Temporary files are disposable and can be cleaned by the OS later.
      }
    }
  }

  Future<void> uploadFile(
    File file, {
    bool refreshAfter = true,
    bool cacheSourcePath = true,
    UploadDuplicateResolver? onDuplicateFiles,
    String? resumeTransferId,
  }) async {
    if (!await file.exists()) {
      throw FileSystemException(_messages.selectedFileMissing, file.path);
    }
    final fileSize = await file.length();
    if (fileSize <= 0) {
      throw FileSystemException(_messages.selectedFileEmpty, file.path);
    }
    final resume = resumeTransferId == null
        ? null
        : _transferManager.stateFor(resumeTransferId);
    if (resumeTransferId != null && !canResumeTransfer(resumeTransferId)) {
      throw StateError(_messages.transferCannotResume);
    }
    final logicalPath = resume == null
        ? _currentPath
        : (resume.logicalPath.isNotEmpty
              ? resume.logicalPath
              : _folderPathById[resume.targetFolderId] ?? '/');
    final parentFolderId =
        resume?.targetFolderId ?? _uploadFolderIdForPath(logicalPath);
    OrganessoniumFile? replacing;
    if (resume?.replacementFileId.isNotEmpty == true) {
      replacing = resume!.replacementMetadata != null
          ? const MetadataService()
                .parseMap(resume.replacementMetadata!)
                .toOrganessoniumFile(
                  metadataMessageId: resume.replacementMetadataMessageId,
                )
                .copyWith(path: logicalPath)
          : await _requireDiscord().loadEntryDetails(
              namesMessageId: resume.replacementMetadataMessageId,
              parentFolderId: parentFolderId,
            );
      if (replacing.id != resume.replacementFileId) {
        throw const FormatException('The replacement destination changed.');
      }
    }
    _validateUploadDestination(parentFolderId);
    if (onDuplicateFiles != null) {
      final existing = _findUploadConflict(
        p.basename(file.path),
        parentFolderId: parentFolderId,
      );
      if (existing != null) {
        final decisions = await onDuplicateFiles([existing.name]);
        final action = decisions?[existing.name];
        if (decisions == null || action == UploadDuplicateAction.ignore) {
          return;
        }
        if (action == UploadDuplicateAction.replace) {
          replacing = existing;
        }
      }
    }
    final uploadService = _requireUploadService();
    final id = resume?.transferId ?? _uuid.v4();
    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;
    _addTransfer(
      TransferTask.create(
        id: id,
        title: file.path.split(Platform.pathSeparator).last,
        direction: TransferDirection.upload,
        sizeBytes: fileSize,
      ),
    );

    void Function()? releaseSlot;
    final nameKey = '$parentFolderId/${_uploadNameKey(p.basename(file.path))}';
    final previousUpload = _uploadNameTails[nameKey];
    final nameDone = Completer<void>();
    _uploadNameTails[nameKey] = nameDone.future;
    try {
      await previousUpload;
      if (replacing != null) {
        replacing =
            _findUploadConflict(
              p.basename(file.path),
              parentFolderId: parentFolderId,
            ) ??
            replacing;
      }
      unawaited(_refreshPerformanceProfile());
      releaseSlot = await _uploadConcurrency.acquire(
        cancelToken: cancelToken,
        maxWait: UploadService.queueWait,
      );
      if (cancelToken.isCancelled) {
        throw cancelToken.cancelError!;
      }
      _updateTransfer(
        id,
        status: TransferStatus.active,
        progress: 0,
        message: _messages.transferPreparing,
      );
      final transferRecorder = await _prepareUploadTransferRecorder(
        transferId: id,
        file: file,
        parentFolderId: parentFolderId,
        logicalPath: logicalPath,
        replacing: replacing,
        resume: resume != null,
      );
      final uploaded = await uploadService.upload(
        file: file,
        logicalPath: logicalPath,
        parentFolderId: parentFolderId,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        onRetryWait: (retryAt) =>
            _updateTransfer(id, retryAt: retryAt, clearRetry: retryAt == null),
        cacheSourcePath: cacheSourcePath,
        slotHeld: true,
        publishMetadata: replacing == null,
        onProgress: (progress, message) {
          _updateTransfer(
            id,
            status: TransferStatus.active,
            progress: progress,
            message: message,
          );
        },
      );
      final cachedUpload = replacing == null
          ? uploaded
          : await _publishUploadedReplacement(
              oldEntry: replacing,
              uploaded: uploaded,
              cancelToken: cancelToken,
              onRetryWait: (retryAt) => _updateTransfer(
                id,
                retryAt: retryAt,
                clearRetry: retryAt == null,
              ),
            );
      _upsertInMemory(cachedUpload);
      await _cacheFolderMutation(cachedUpload, replacedId: replacing?.id);
      await _completeUploadTransferState(
        id,
        metadataMessageId: cachedUpload.namesMessageId,
      );
      _updateTransfer(
        id,
        status: TransferStatus.done,
        progress: 1,
        message: _messages.uploadComplete,
        resultFile: cachedUpload,
      );
      if (refreshAfter) {
        unawaited(
          _publishUploadSerials(uploadService, [cachedUpload], [?replacing]),
        );
      }
    } catch (error) {
      await _recordUploadTransferFailure(
        id,
        error,
        cancelled: _isCancel(error),
      );
      _updateTransfer(
        id,
        status: _isCancel(error)
            ? TransferStatus.canceled
            : TransferStatus.error,
        message: _isCancel(error)
            ? _messages.transferCanceled
            : _messageFrom(error),
      );
      rethrow;
    } finally {
      _cancelTokens.remove(id);
      _foregroundTimeoutReasons.remove(id);
      releaseSlot?.call();
      nameDone.complete();
      if (identical(_uploadNameTails[nameKey], nameDone.future)) {
        _uploadNameTails.remove(nameKey);
      }
    }
  }

  Future<UploadTransferRecorder?> _prepareUploadTransferRecorder({
    required String transferId,
    required File file,
    required String parentFolderId,
    String logicalPath = '',
    OrganessoniumFile? replacing,
    bool resume = false,
    bool refreshPersistentTransfers = true,
  }) async {
    try {
      if (!resume) {
        if (replacing != null) {
          replacing = await _requireDiscord().loadEntryDetails(
            namesMessageId: replacing.namesMessageId,
            parentFolderId: replacing.parentFolderId,
          );
        }
        await _transferManager.createUpload(
          transferId: transferId,
          file: file,
          targetFolderId: parentFolderId,
          logicalPath: logicalPath,
          replacing: replacing,
        );
      }
      if (refreshPersistentTransfers) {
        await _refreshPersistentTransfers();
      }
      return BestEffortUploadTransferRecorder(
        _transferManager.uploadRecorder(
          transferId,
          onBytes: (bytes) =>
              _updateTransfer(transferId, transferredBytes: bytes),
        ),
        onError: (operation, error, stackTrace) {
          return _debugLog.log(
            'upload.transfer_state.record_error',
            fields: {'transferId': transferId, 'operation': operation},
            error: error,
            stackTrace: stackTrace,
          );
        },
      );
    } catch (error, stackTrace) {
      await _debugLog.log(
        'upload.transfer_state.create_error',
        fields: {'transferId': transferId, 'file': file.path},
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Future<void> _completeUploadTransferState(
    String transferId, {
    required String metadataMessageId,
    bool refreshPersistentTransfers = true,
  }) async {
    try {
      await _transferManager.complete(
        transferId,
        metadataMessageId: metadataMessageId,
      );
      if (refreshPersistentTransfers) {
        await _refreshPersistentTransfers();
      }
    } catch (error, stackTrace) {
      await _debugLog.log(
        'upload.transfer_state.complete_error',
        fields: {'transferId': transferId},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _recordUploadTransferFailure(
    String transferId,
    Object uploadError, {
    required bool cancelled,
    bool refreshPersistentTransfers = true,
  }) async {
    if (_isForegroundTimeoutCancellation(uploadError)) {
      return;
    }
    try {
      if (cancelled) {
        await _transferManager.cancel(
          transferId,
          cleanTemporary: _settings.cleanTemporaryOnCancel,
        );
        final state = _transferManager.stateFor(transferId);
        final service = _discord;
        if (state != null &&
            !state.needsUploadSourceSelection &&
            service is SharedStorageTransport) {
          await (service as SharedStorageTransport).cancelSharedTransfer(state);
        }
      } else {
        await _transferManager.fail(transferId, uploadError);
      }
      if (refreshPersistentTransfers) {
        await _refreshPersistentTransfers();
      }
    } catch (error, stackTrace) {
      await _debugLog.log(
        'upload.transfer_state.failure_record_error',
        fields: {'transferId': transferId, 'cancelled': cancelled},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<OrganessoniumFile> duplicateEntry(
    OrganessoniumFile file, {
    String? destinationPath,
    String? destinationFolderId,
  }) async {
    _ensureConfiguredForNetwork();
    if (file.isFolder) {
      throw StateError(_messages.folderCopyUnavailable);
    }

    final sourcePath = await ensureCached(file);
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException(_messages.copySourceMissing, sourcePath);
    }

    final targetPath = PathRules.normalize(destinationPath ?? file.path);
    final targetFolderId = destinationFolderId ?? _folderIdForPath(targetPath);
    final duplicateName = _duplicateFileName(file.name);
    final tempDir = await Directory.systemTemp.createTemp(
      'organessonium_copy_',
    );
    final tempFile = File(
      '${tempDir.path}${Platform.pathSeparator}$duplicateName',
    );
    final uploadService = _requireUploadService();
    final id = _uuid.v4();
    final cancelToken = CancelToken();
    var retainTemporaryForRecovery = false;
    void Function()? releaseSlot;
    _cancelTokens[id] = cancelToken;
    _addTransfer(
      TransferTask.create(
        id: id,
        title: duplicateName,
        direction: TransferDirection.upload,
        sizeBytes: file.sizeBytes,
      ),
    );

    try {
      unawaited(_refreshPerformanceProfile());
      releaseSlot = await _uploadConcurrency.acquire(
        cancelToken: cancelToken,
        maxWait: UploadService.queueWait,
      );
      if (cancelToken.isCancelled) {
        throw cancelToken.cancelError!;
      }
      _updateTransfer(
        id,
        status: TransferStatus.active,
        progress: 0,
        message: _messages.preparingCopy,
      );
      await source.copy(tempFile.path);
      final transferRecorder = await _prepareUploadTransferRecorder(
        transferId: id,
        file: tempFile,
        parentFolderId: targetFolderId,
      );
      final cachedUpload = await uploadService.upload(
        file: tempFile,
        logicalPath: targetPath,
        parentFolderId: targetFolderId,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        onRetryWait: (retryAt) =>
            _updateTransfer(id, retryAt: retryAt, clearRetry: retryAt == null),
        cacheSourcePath: false,
        slotHeld: true,
        onProgress: (progress, message) {
          _updateTransfer(
            id,
            status: TransferStatus.active,
            progress: progress,
            message: message,
          );
        },
      );
      _upsertInMemory(cachedUpload);
      await _cacheFolderMutation(cachedUpload);
      await _completeUploadTransferState(
        id,
        metadataMessageId: cachedUpload.namesMessageId,
      );
      _updateTransfer(
        id,
        status: TransferStatus.done,
        progress: 1,
        message: _messages.copyCreatedStage,
        resultFile: cachedUpload,
      );
      await _refreshAfterMutation(
        folderIds: [targetFolderId],
        background: true,
      );
      return cachedUpload;
    } catch (error) {
      retainTemporaryForRecovery = _isForegroundTimeoutCancellation(error);
      await _recordUploadTransferFailure(
        id,
        error,
        cancelled: _isCancel(error),
      );
      _updateTransfer(
        id,
        status: _isCancel(error)
            ? TransferStatus.canceled
            : TransferStatus.error,
        message: _isCancel(error)
            ? _messages.transferCanceled
            : _messageFrom(error),
      );
      rethrow;
    } finally {
      _cancelTokens.remove(id);
      _foregroundTimeoutReasons.remove(id);
      if (!retainTemporaryForRecovery) {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {
          // Temporary files are disposable and can be cleaned by the OS later.
        }
      }
      releaseSlot?.call();
    }
  }

  Future<OrganessoniumFile> createFolder(String name) {
    return createFolderAt(
      name,
      parentPath: _currentPath,
      parentFolderId: _folderIdForPath(_currentPath),
    );
  }

  Future<OrganessoniumFile> createFolderAt(
    String name, {
    required String parentPath,
    required String parentFolderId,
  }) async {
    if (_trashFolderIds.contains(parentFolderId) ||
        PathRules.isInside(parentPath, organessoniumTrashPath)) {
      throw StateError('Não é possível criar pastas na lixeira.');
    }
    final folder = OrganessoniumFile.folder(
      name,
      parentPath,
      parentFolderId: parentFolderId,
    );
    final saved = _settings.isConfigured && !_demoMode
        ? await _requireDiscord().createFolder(folder)
        : folder.copyWith(
            namesMessageId: folder.id,
            status: OrganessoniumFileStatus.available,
          );
    _upsertInMemory(saved);
    await _fileRepository.upsert(saved);
    await _cacheFolderMutation(saved);
    await _refreshAfterMutation(folderIds: [parentFolderId], background: true);
    return saved;
  }

  Future<void> setFavorite(
    Iterable<OrganessoniumFile> entries,
    bool favorite,
  ) async {
    var changed = false;
    for (final selected in entries) {
      final current = _files.firstWhere(
        (entry) => entry.id == selected.id,
        orElse: () => selected,
      );
      if (current.favorite == favorite) {
        continue;
      }
      final updated = current.copyWith(favorite: favorite);
      final saved = await _replaceRemoteIfNeeded(current, updated);
      if (!changed) {
        _favoritesRevision++;
      }
      changed = true;
      await _replaceLocal(current, saved);
      if (_settings.isConfigured && !_demoMode) {
        _favoritesSerialRequested = true;
        final favorites = await _serialIndexService.updateFavorite(
          saved,
          favorite: favorite,
        );
        final discord = _discord;
        if (discord != null) {
          unawaited(
            _queueFolderSerialSync(discord, favorites).catchError((_) {}),
          );
        }
      }
    }
    await _refreshAfterMutation(
      folderIds: [for (final entry in entries) entry.parentFolderId],
    );
    if (changed) {
      _favoritesRevision++;
      notifyListeners();
    }
  }

  Future<void> makeAvailableOffline(Iterable<OrganessoniumFile> entries) async {
    for (final selected in entries.where((entry) => entry.isFile)) {
      final current = _files.firstWhere(
        (entry) => entry.id == selected.id,
        orElse: () => selected,
      );
      final cachedPath = await ensureCached(current);
      final offlinePath = await _cacheManager.persistOfflineFile(
        current,
        cachedPath,
      );
      var offlineThumbnail = current.thumbnailPath;
      if (_settings.previewEnabled) {
        final thumbnail = await ensureThumbnail(current);
        if (thumbnail != null && thumbnail.isNotEmpty) {
          offlineThumbnail = await _cacheManager.persistOfflineThumbnail(
            current,
            thumbnail,
          );
        }
      }
      final updated = current.copyWith(
        cacheLocalPath: offlinePath,
        thumbnailPath: offlineThumbnail,
        availableOffline: true,
        status: OrganessoniumFileStatus.available,
      );
      _upsertInMemory(updated);
      await _fileRepository.upsert(updated);
    }
  }

  Future<void> removeOfflineAvailability(
    Iterable<OrganessoniumFile> entries,
  ) async {
    for (final selected in entries.where((entry) => entry.isFile)) {
      final current = _files.firstWhere(
        (entry) => entry.id == selected.id,
        orElse: () => selected,
      );
      await _cacheManager.deleteOfflineCopies(current);
      final cachedOffline = await _cacheManager.isOfflinePath(
        current.cacheLocalPath,
      );
      final thumbnailOffline = await _cacheManager.isOfflinePath(
        current.thumbnailPath,
      );
      final updated = current.copyWith(
        cacheLocalPath: cachedOffline ? '' : current.cacheLocalPath,
        thumbnailPath: thumbnailOffline ? '' : current.thumbnailPath,
        availableOffline: false,
        status: cachedOffline
            ? OrganessoniumFileStatus.metadataOnly
            : current.status,
      );
      _upsertInMemory(updated);
      await _fileRepository.upsert(updated);
    }
  }

  Future<void> downloadEntries(Iterable<OrganessoniumFile> entries) =>
      DiscordRateLimiter.withPriority(
        DiscordRequestPriority.navigation,
        () async {
          await _downloadEntriesToDownloads(entries);
        },
      );

  Future<List<String>> _downloadEntriesToDownloads(
    Iterable<OrganessoniumFile> entries,
  ) async {
    final selected = <String, OrganessoniumFile>{};
    for (final entry in entries) {
      selected.putIfAbsent(entry.id, () => entry);
    }
    if (selected.isEmpty) {
      return const [];
    }

    final items = await _collectDownloadItems(selected.values);
    if (items.isEmpty) {
      throw StateError(_messages.folderHasNoDownloads);
    }

    final jobs = [
      for (final item in items)
        (id: _uuid.v4(), item: item, cancelToken: CancelToken()),
    ];
    final exported = List<String?>.filled(jobs.length, null);
    final failures = <_UploadBatchFailure>[];
    var nextIndex = 0;

    for (var index = jobs.length - 1; index >= 0; index--) {
      final job = jobs[index];
      _cancelTokens[job.id] = job.cancelToken;
      _addTransfer(
        TransferTask.create(
          id: job.id,
          title: job.item.file.name,
          direction: TransferDirection.download,
          sizeBytes: job.item.file.sizeBytes,
        ),
        announce: index == 0,
      );
    }

    Future<void> worker() async {
      while (true) {
        final index = nextIndex++;
        if (index >= jobs.length) {
          return;
        }
        final job = jobs[index];
        final item = job.item;
        var lastDownloadProgress = 0.0;
        var lastDownloadMessage = '';
        final progressClock = Stopwatch()..start();
        void Function()? releaseSlot;
        try {
          releaseSlot = await _downloadConcurrency.acquire(
            cancelToken: job.cancelToken,
          );
          if (job.cancelToken.isCancelled) {
            throw job.cancelToken.cancelError!;
          }
          _updateTransfer(
            job.id,
            status: TransferStatus.active,
            progress: 0,
            message: _messages.startingDownload,
          );
          final cachedPath = await ensureCached(
            item.file,
            showTransfer: false,
            cancelToken: job.cancelToken,
            downloadSlotHeld: true,
            retainAuthenticatedMismatch: false,
            onProgress: (progress, message) {
              final reportedProgress = progress.clamp(0, 0.999999).toDouble();
              final downloadProgress = reportedProgress < lastDownloadProgress
                  ? lastDownloadProgress
                  : reportedProgress;
              final stageChanged = message != lastDownloadMessage;
              if (!stageChanged &&
                  downloadProgress - lastDownloadProgress < 0.005 &&
                  progressClock.elapsedMilliseconds < 120) {
                return;
              }
              lastDownloadProgress = downloadProgress;
              lastDownloadMessage = message;
              progressClock
                ..reset()
                ..start();
              _updateTransfer(
                job.id,
                status: TransferStatus.active,
                progress: downloadProgress,
                message: message,
              );
            },
          );
          if (job.cancelToken.isCancelled) {
            throw job.cancelToken.cancelError!;
          }
          _updateTransfer(
            job.id,
            status: TransferStatus.active,
            progress: 0.999999,
            message: _messages.savingToDownloads,
          );
          final destination = await _cacheManager.exportToDownloads(
            item.file,
            cachedPath,
            relativeDirectory: item.relativeDirectory,
          );
          if (job.cancelToken.isCancelled) {
            throw job.cancelToken.cancelError!;
          }
          exported[index] = destination;
          final resultFile = await _releaseExportedDownloadCache(
            item.file,
            cachedPath,
          );
          _updateTransfer(
            job.id,
            status: TransferStatus.done,
            progress: 1,
            message: _messages.downloadComplete,
            resultFile: resultFile,
          );
        } catch (error, stackTrace) {
          failures.add(
            _UploadBatchFailure(error: error, stackTrace: stackTrace),
          );
          final canceled = job.cancelToken.isCancelled || _isCancel(error);
          _updateTransfer(
            job.id,
            status: canceled ? TransferStatus.canceled : TransferStatus.error,
            message: canceled
                ? _messages.transferCanceled
                : _messageFrom(error),
          );
          await _debugLog.log(
            'download.batch.file_error',
            fields: {
              'transferId': job.id,
              'name': item.file.name,
              'fileIndex': index,
              'fileCount': jobs.length,
            },
            error: error,
            stackTrace: stackTrace,
          );
        } finally {
          _cancelTokens.remove(job.id);
          _foregroundTimeoutReasons.remove(job.id);
          releaseSlot?.call();
        }
      }
    }

    final workerCount = performanceProfile.maxConcurrentDownloads
        .clamp(1, jobs.length)
        .toInt();
    await Future.wait(List.generate(workerCount, (_) => worker()));
    final nonCancelFailures = failures
        .where((failure) => !_isCancel(failure.error))
        .toList(growable: false);
    if (nonCancelFailures.isNotEmpty) {
      throw StateError(
        _messages.downloadPartialFailure(
          jobs.length - failures.length,
          jobs.length,
          nonCancelFailures.length,
          _messageFrom(nonCancelFailures.first.error),
        ),
      );
    }
    return exported.whereType<String>().toList(growable: false);
  }

  Future<OrganessoniumFile> _releaseExportedDownloadCache(
    OrganessoniumFile file,
    String cachedPath,
  ) async {
    final current = _files.firstWhere(
      (entry) => entry.id == file.id,
      orElse: () => file,
    );
    if (!await _cacheManager.deleteManagedCacheFile(cachedPath) ||
        current.cacheLocalPath != cachedPath) {
      return current;
    }
    final updated = current.copyWith(
      cacheLocalPath: '',
      status: OrganessoniumFileStatus.metadataOnly,
    );
    _upsertInMemorySilently(updated);
    if (!updated.isHistoricalVersion) await _fileRepository.upsert(updated);
    return updated;
  }

  Future<List<_DownloadItem>> _collectDownloadItems(
    Iterable<OrganessoniumFile> entries,
  ) async {
    final result = <_DownloadItem>[];
    final visitedFolders = <String>{};
    final seenFiles = <String>{};

    for (final entry in entries) {
      if (entry.isFile) {
        if (seenFiles.add(entry.id)) {
          result.add(_DownloadItem(file: entry, relativeDirectory: ''));
        }
        continue;
      }
      await _collectFolderDownloadItems(
        entry,
        relativeDirectory: PathRules.cleanFileName(entry.name),
        result: result,
        visitedFolders: visitedFolders,
        seenFiles: seenFiles,
      );
    }
    return result;
  }

  String _appendDownloadDirectory(String parent, String childName) {
    final child = PathRules.cleanFileName(childName);
    return parent.isEmpty ? child : '$parent/$child';
  }

  Future<void> _collectFolderDownloadItems(
    OrganessoniumFile folder, {
    required String relativeDirectory,
    required List<_DownloadItem> result,
    required Set<String> visitedFolders,
    required Set<String> seenFiles,
  }) async {
    if (!visitedFolders.add(folder.id)) {
      return;
    }

    final folderPath = PathRules.childPath(
      parentPath: folder.path,
      childName: folder.name,
    );
    final loaded = await loadFolderContents(
      folderId: folder.id,
      folderPath: folderPath,
    );
    final children = synchronizedItems(folder.id);
    if (!loaded && children.isEmpty) {
      throw StateError(_messages.folderContentsLoadFailed(folder.name));
    }

    for (final child in children) {
      if (child.isFile) {
        if (seenFiles.add(child.id)) {
          result.add(
            _DownloadItem(file: child, relativeDirectory: relativeDirectory),
          );
        }
        continue;
      }
      await _collectFolderDownloadItems(
        child,
        relativeDirectory: _appendDownloadDirectory(
          relativeDirectory,
          child.name,
        ),
        result: result,
        visitedFolders: visitedFolders,
        seenFiles: seenFiles,
      );
    }
  }

  Future<OrganessoniumFile> _cachedChecksumDetails(
    OrganessoniumFile file,
  ) async {
    if (_demoMode ||
        !_settings.isConfigured ||
        file.isHistoricalVersion ||
        file.status != OrganessoniumFileStatus.metadataOnly) {
      return file;
    }
    final cached =
        _hydratedEntries[file.id] ?? await _fileRepository.byId(file.id);
    if (cached == null ||
        !cached.hasPayloadChunks ||
        !cached.canReusePayloadDetails(file)) {
      return file;
    }
    return cached.copyWith(
      name: file.name,
      path: file.path,
      parentFolderId: file.parentFolderId,
      cacheLocalPath: file.cacheLocalPath.isEmpty
          ? cached.cacheLocalPath
          : file.cacheLocalPath,
      availableOffline: file.availableOffline || cached.availableOffline,
    );
  }

  Future<bool> _validContentCache(OrganessoniumFile file, String path) async {
    return _cacheManager.isValidCachedFile(file, path);
  }

  Future<String> ensureCached(
    OrganessoniumFile file, {
    TransferProgress? onProgress,
    bool showTransfer = true,
    bool forImagePreview = false,
    CancelToken? cancelToken,
    bool retainAuthenticatedMismatch = true,
    bool exportToDownloads = false,
    bool downloadSlotHeld = false,
    String? resumeTransferId,
  }) => DownloadDiagnostics.trace(
    () => _ensureCached(
      file,
      onProgress: onProgress,
      showTransfer: showTransfer,
      forImagePreview: forImagePreview,
      cancelToken: cancelToken,
      retainAuthenticatedMismatch: retainAuthenticatedMismatch,
      exportToDownloads: exportToDownloads,
      downloadSlotHeld: downloadSlotHeld,
      resumeTransferId: resumeTransferId,
    ),
  );

  Future<String> _ensureCached(
    OrganessoniumFile file, {
    required TransferProgress? onProgress,
    required bool showTransfer,
    required bool forImagePreview,
    required CancelToken? cancelToken,
    required bool retainAuthenticatedMismatch,
    required bool exportToDownloads,
    required bool downloadSlotHeld,
    required String? resumeTransferId,
  }) async {
    if (file.isFolder) {
      throw StateError(_messages.folderPreviewUnavailable);
    }

    file = await _cachedChecksumDetails(file);
    Future<String> cachedResult(String path) async {
      if (resumeTransferId != null) {
        final id = resumeTransferId;
        final token = cancelToken ?? CancelToken();
        _cancelTokens[id] = token;
        try {
          _updateTransfer(
            id,
            status: TransferStatus.active,
            progress: .999999,
            message: _messages.finishingDownload,
          );
          var resultPath = path;
          var resultFile = file.copyWith(cacheLocalPath: path);
          if (token.isCancelled) throw token.cancelError!;
          if (exportToDownloads) {
            resultPath = await _cacheManager.exportToDownloads(file, path);
            if (token.isCancelled) throw token.cancelError!;
            resultFile = await _releaseExportedDownloadCache(resultFile, path);
          }
          await _transferManager.complete(id);
          await _refreshPersistentTransfers();
          _updateTransfer(
            id,
            status: TransferStatus.done,
            progress: 1,
            message: _messages.downloadComplete,
            resultFile: resultFile,
          );
          return resultPath;
        } catch (error) {
          if (_isCancel(error)) {
            await _transferManager.cancel(
              id,
              cleanTemporary: _settings.cleanTemporaryOnCancel,
            );
          } else {
            await _transferManager.fail(id, error);
          }
          await _refreshPersistentTransfers();
          _updateTransfer(
            id,
            status: _isCancel(error)
                ? TransferStatus.canceled
                : TransferStatus.error,
            message: _isCancel(error)
                ? _messages.transferCanceled
                : _messageFrom(error),
          );
          rethrow;
        } finally {
          _cancelTokens.remove(id);
        }
      }
      if (!exportToDownloads) return path;
      final destinations = await _downloadEntriesToDownloads([
        file.copyWith(cacheLocalPath: path),
      ]);
      return destinations.single;
    }

    final existing = file.cacheLocalPath;
    if (existing.isNotEmpty &&
        await File(existing).exists() &&
        await _validContentCache(file, existing)) {
      return cachedResult(existing);
    }
    final cachedPath = await _cacheManager.filePathFor(file);
    if (await File(cachedPath).exists() &&
        await _validContentCache(file, cachedPath)) {
      final updated = file.copyWith(
        cacheLocalPath: cachedPath,
        status: OrganessoniumFileStatus.available,
      );
      if (showTransfer) {
        _upsertInMemory(updated);
      } else {
        _upsertInMemorySilently(updated);
      }
      if (!updated.isHistoricalVersion) await _fileRepository.upsert(updated);
      return cachedResult(cachedPath);
    }
    if (_demoMode || file.threadId.startsWith('mock_')) {
      return cachedResult(await _createDemoPreview(file));
    }
    if (!_settings.isConfigured) {
      throw StateError(_messages.previewItemUnavailable);
    }

    final hydratedFile = await DownloadDiagnostics.stage(
      DownloadStage.metadata,
      () => loadEntryDetails(file),
    );
    if (!showTransfer) {
      final updated = await _requireDownloadService().download(
        file: hydratedFile,
        onProgress: onProgress,
        cancelToken: cancelToken,
        slotHeld: downloadSlotHeld,
        forImagePreview: forImagePreview,
        retainAuthenticatedMismatch: retainAuthenticatedMismatch,
      );
      _upsertInMemorySilently(updated);
      return updated.cacheLocalPath;
    }

    final id = resumeTransferId ?? _uuid.v4();
    final transferCancelToken = cancelToken ?? CancelToken();
    _cancelTokens[id] = transferCancelToken;
    _addTransfer(
      TransferTask.create(
        id: id,
        title: file.name,
        direction: TransferDirection.download,
        sizeBytes: hydratedFile.sizeBytes,
      ),
    );

    void Function()? releaseSlot;
    try {
      if (!downloadSlotHeld) {
        releaseSlot = await _downloadConcurrency.acquire(
          cancelToken: transferCancelToken,
        );
      }
      if (transferCancelToken.isCancelled) {
        throw transferCancelToken.cancelError!;
      }
      _updateTransfer(
        id,
        status: TransferStatus.active,
        message: _messages.transferStarting,
      );
      final cachedTarget = await _cacheManager.filePathFor(hydratedFile);
      if (resumeTransferId == null) {
        await _transferManager.createDownload(
          transferId: id,
          file: hydratedFile,
          destinationPath: cachedTarget,
          exportToDownloads: exportToDownloads,
        );
      }
      await _refreshPersistentTransfers();
      var downloadedBytes = 0;
      final updated = await _requireDownloadService().download(
        file: hydratedFile,
        transferRecorder: _transferManager.downloadRecorder(
          id,
          onBytes: (bytes) => downloadedBytes = bytes,
        ),
        cancelToken: transferCancelToken,
        slotHeld: true,
        onProgress: (progress, message) {
          onProgress?.call(progress, message);
          final visibleProgress = exportToDownloads
              ? progress.clamp(0, 0.999999).toDouble()
              : progress;
          _updateTransfer(
            id,
            status: TransferStatus.active,
            progress: visibleProgress,
            transferredBytes: downloadedBytes,
            message: message,
          );
        },
      );
      _upsertInMemory(updated);
      var resultPath = updated.cacheLocalPath;
      var resultFile = updated;
      if (exportToDownloads) {
        _updateTransfer(
          id,
          status: TransferStatus.active,
          progress: 0.999999,
          message: _messages.savingToDownloads,
        );
        resultPath = await _cacheManager.exportToDownloads(
          updated,
          updated.cacheLocalPath,
        );
        if (transferCancelToken.isCancelled) {
          throw transferCancelToken.cancelError!;
        }
        resultFile = await _releaseExportedDownloadCache(
          updated,
          updated.cacheLocalPath,
        );
      }
      await _transferManager.complete(id);
      await _refreshPersistentTransfers();
      _updateTransfer(
        id,
        status: TransferStatus.done,
        progress: 1,
        message: _messages.downloadComplete,
        resultFile: resultFile,
      );
      return resultPath;
    } catch (error) {
      if (!_isForegroundTimeoutCancellation(error)) {
        if (_isCancel(error)) {
          await _transferManager.cancel(
            id,
            cleanTemporary: _settings.cleanTemporaryOnCancel,
          );
        } else {
          await _transferManager.fail(id, error);
        }
        await _refreshPersistentTransfers();
      }
      _updateTransfer(
        id,
        status: _isCancel(error)
            ? TransferStatus.canceled
            : TransferStatus.error,
        message: _isCancel(error)
            ? _messages.transferCanceled
            : _messageFrom(error),
      );
      rethrow;
    } finally {
      _cancelTokens.remove(id);
      _foregroundTimeoutReasons.remove(id);
      releaseSlot?.call();
    }
  }

  Future<Uint8List?> loadMarkdownImage(
    OrganessoniumFile document,
    String reference, {
    required CancelToken cancelToken,
  }) async {
    const drivePrefix = 'organessonium-drive-image://';
    const inlinePrefix = 'organessonium-image://v1/';
    const maxBytes = 8 * 1024 * 1024;
    final discord = _discord;
    if (discord is! DiscordRestStorageService || _offline) return null;
    final scope = _transferStorageScope;
    if (reference.startsWith(inlinePrefix)) {
      final current = await loadEntryDetails(document);
      if (cancelToken.isCancelled ||
          !_isRegistrySessionCurrent(discord, scope)) {
        return null;
      }
      final image = await discord.downloadMarkdownImage(
        current,
        reference.substring(inlinePrefix.length),
        maxBytes,
        cancelToken,
      );
      return _isRegistrySessionCurrent(discord, scope) ? image : null;
    }
    if (!reference.startsWith(drivePrefix)) return null;
    final id = reference.substring(drivePrefix.length);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id)) return null;
    if (!_cachedSearchCatalogRead) {
      await (_cachedSearchCatalogTask ??= _readCachedSearchCatalog(
        _remoteSerialCatalogVersion,
      ));
    }
    final entry = _searchCatalog.findFile(id, hiddenIds: _pendingDeletedIds);
    if (entry == null ||
        _pendingDeletedIds.contains(entry.id) ||
        isInTrash(entry) ||
        cancelToken.isCancelled ||
        !_isRegistrySessionCurrent(discord, scope)) {
      return null;
    }
    final image = await loadEntryDetails(entry);
    if (!_classifyFile(image).isImage ||
        image.sizeBytes <= 0 ||
        image.sizeBytes > maxBytes ||
        cancelToken.isCancelled ||
        !_isRegistrySessionCurrent(discord, scope)) {
      return null;
    }
    final path = await ensurePreviewCached(
      image,
      maxDownloadBytes: maxBytes,
      cancelToken: cancelToken,
    );
    final file = File(path);
    if (cancelToken.isCancelled ||
        !_isRegistrySessionCurrent(discord, scope) ||
        await file.length() > maxBytes) {
      return null;
    }
    final bytes = await file.readAsBytes();
    return bytes.length <= maxBytes && _isRegistrySessionCurrent(discord, scope)
        ? bytes
        : null;
  }

  Future<String> ensurePreviewCached(
    OrganessoniumFile file, {
    TransferProgress? onProgress,
    CancelToken? cancelToken,
    int? maxDownloadBytes,
  }) async {
    onProgress?.call(0, _messages.readingAttachments);
    var current = file.isHistoricalVersion
        ? file
        : _files.firstWhere((entry) => entry.id == file.id, orElse: () => file);
    if (maxDownloadBytes != null) {
      final local = await _cachedChecksumDetails(current);
      for (final path in {
        if (local.cacheLocalPath.isNotEmpty) local.cacheLocalPath,
        await _cacheManager.filePathFor(local),
      }) {
        if (await _validContentCache(local, path)) return path;
      }
    }
    if (!_demoMode &&
        _settings.isConfigured &&
        !current.threadId.startsWith('mock_')) {
      current = await loadEntryDetails(current);
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    if (maxDownloadBytes != null &&
        !_demoMode &&
        !current.threadId.startsWith('mock_') &&
        (current.sizeBytes > maxDownloadBytes ||
            (current.sizeBytes == 0 && current.checksums == null))) {
      throw StateError(_messages.textPreviewNeedsDownload);
    }
    final rawTarget =
        fileFormatForExtension(current.extension) == FileFormat.rawImage
        ? File(await _cacheManager.rawPreviewPathFor(current))
        : null;
    if (rawTarget != null && await _validPreviewFile(rawTarget)) {
      return rawTarget.path;
    }
    if (_shouldUseVideoPreview(current)) {
      final previewPath = await _cacheManager.videoPreviewPathFor(current);
      if (await _validPreviewFile(File(previewPath))) {
        return previewPath;
      }

      try {
        onProgress?.call(0, _messages.downloadingVideoPreview480p);
        final path = await _requireDiscord().downloadVideoPreview(
          file: current,
          targetPath: previewPath,
          onProgress: (progress, message) =>
              onProgress?.call(progress * 0.6, message),
        );
        if (path != null && await _validPreviewFile(File(path))) {
          return path;
        }
      } on EncryptionException {
        rethrow;
      } catch (_) {
        // If the lightweight video preview is not available, fall back to the
        // actual file preview path without polluting the transfers list.
      }
    }

    final sourcePath = await ensureCached(
      current,
      onProgress: _shouldUseVideoPreview(current)
          ? (progress, message) =>
                onProgress?.call(0.6 + progress * 0.4, message)
          : onProgress,
      showTransfer: false,
      forImagePreview: _classifyFile(current).isImage,
      cancelToken: cancelToken,
      retainAuthenticatedMismatch: true,
    );
    if (rawTarget == null) return sourcePath;
    final preview = await _mediaPreviewGenerator.writeRawPreview(
      source: File(sourcePath),
      target: rawTarget,
    );
    if (preview == null) {
      throw StateError(_messages.rawPreviewUnavailable);
    }
    return preview.path;
  }

  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) {
    final classification = _classifyFile(file);
    if (!performanceProfile.previewsEnabled ||
        file.isFolder ||
        !classification.supportsThumbnail) {
      return PreviewLoadHandle.completed();
    }

    final previewVersion = file.previewMessageId.trim();
    final payloadIdentity = previewVersion.isEmpty || file.isHistoricalVersion
        ? file.payloadCacheKey
        : file.threadId;
    final taskKey =
        '$_encryptionKeyRevision:${file.id}:$payloadIdentity:$previewVersion'
        ':${file.encryption.keyId}:${file.encryption.salt}'
        ':${allowLocalSource ? 'source' : 'remote'}'
        '${allowOriginalDownload ? '' : ':thumbnail-only'}';
    return _previewCoordinator.request(
      key: taskKey,
      priority: priority,
      order: order,
      remoteCost: previewVersion.isEmpty && classification.isImage ? 2 : 1,
      localLookup: () =>
          _findLocalThumbnail(file, allowLocalSource: allowLocalSource),
      remoteLoad: (cancelToken) => DiscordRateLimiter.withPriority(
        DiscordRequestPriority.thumbnail,
        () => _downloadThumbnail(
          file,
          cancelToken: cancelToken,
          allowOriginalDownload: allowOriginalDownload,
        ),
      ),
    );
  }

  Future<String?> ensureThumbnail(
    OrganessoniumFile file, {
    bool allowLocalSource = false,
  }) {
    return requestThumbnail(
      file,
      priority: PreviewLoadPriority.visible,
      order: 0,
      allowLocalSource: allowLocalSource,
    ).future;
  }

  Future<String?> _findLocalThumbnail(
    OrganessoniumFile file, {
    required bool allowLocalSource,
  }) async {
    final current = _thumbnailMetadata(file);
    final expectedPath = await _cacheManager.thumbnailPathFor(current);
    final expected = File(expectedPath);
    if (await _validPreviewFile(expected)) {
      return expectedPath;
    }

    final previousPath = await _cacheManager.previousThumbnailPathFor(current);
    if (previousPath != expectedPath &&
        await _validPreviewFile(File(previousPath))) {
      try {
        return (await File(previousPath).rename(expectedPath)).path;
      } on FileSystemException {
        if (await _validPreviewFile(expected)) return expectedPath;
        if (await _validPreviewFile(File(previousPath))) return previousPath;
      }
    }

    final storedPath = current.thumbnailPath.trim();
    if (storedPath.isEmpty) {
      return null;
    }
    final canUseStoredPath =
        current.previewMessageId.trim().isEmpty ||
        allowLocalSource ||
        (current.availableOffline &&
            await _cacheManager.isOfflinePath(storedPath));
    if (!canUseStoredPath) {
      return null;
    }
    final stored = File(storedPath);
    return await _validPreviewFile(stored) ? storedPath : null;
  }

  OrganessoniumFile _thumbnailMetadata(OrganessoniumFile file) {
    final hydrated = _hydratedEntries[file.id];
    return !file.isHistoricalVersion &&
            hydrated != null &&
            hydrated.namesMessageId == file.namesMessageId &&
            hydrated.canReusePayloadDetails(file)
        ? hydrated
        : file;
  }

  Future<String?> _downloadThumbnail(
    OrganessoniumFile file, {
    required CancelToken cancelToken,
    required bool allowOriginalDownload,
  }) async {
    if (cancelToken.isCancelled || !_settings.isConfigured || _demoMode) {
      return null;
    }
    var current = _thumbnailMetadata(file);
    final storage = _requireDiscord();
    final canReadSerialPreview =
        storage is DiscordRestStorageService &&
        current.status == OrganessoniumFileStatus.metadataOnly &&
        current.thumbnailRef == null &&
        !current.encryption.isLegacy &&
        current.previewMessageId.trim().isNotEmpty &&
        current.namesMessageId.trim().isNotEmpty;
    if (canReadSerialPreview) {
      try {
        final path = await _fetchRemoteThumbnail(storage, current, cancelToken);
        if (path != null) return path;
      } on EncryptionException {
        // The full metadata may identify an attachment or key absent in the serial.
      } on DiscordRestException catch (error) {
        if (error.statusCode != 404) rethrow;
      }
    }
    if (cancelToken.isCancelled || !identical(storage, _discord)) return null;
    if ((current.previewMessageId.trim().isEmpty ||
            current.status == OrganessoniumFileStatus.metadataOnly) &&
        current.namesMessageId.trim().isNotEmpty &&
        _settings.isConfigured &&
        !_demoMode) {
      PreviewDiagnostics.instance.event('metadata.thumbnail_hydration');
      current = await loadEntryDetails(current);
      if (cancelToken.isCancelled || !identical(storage, _discord)) return null;
      final cached = await _findLocalThumbnail(
        current,
        allowLocalSource: false,
      );
      if (cached != null) return cached;
      if (canReadSerialPreview &&
          current.thumbnailRef == null &&
          current.previewMessageId == file.previewMessageId &&
          current.encryption == file.encryption) {
        return null;
      }
    }
    if (cancelToken.isCancelled || !_settings.isConfigured || _demoMode) {
      return null;
    }
    final targetPath = await _cacheManager.thumbnailPathFor(current);
    if (current.previewMessageId.trim().isEmpty) {
      if (!_classifyFile(current).isImage) {
        return null;
      }
      const maxImplicitOriginalBytes = 8 * 1024 * 1024;
      String? localSource;
      if (!allowOriginalDownload ||
          current.sizeBytes <= 0 ||
          current.sizeBytes > maxImplicitOriginalBytes) {
        final cached = current.cacheLocalPath.isNotEmpty
            ? current.cacheLocalPath
            : await _cacheManager.filePathFor(current);
        if (!await _validContentCache(current, cached)) {
          PreviewDiagnostics.instance.event('legacy.original_over_budget');
          return null;
        }
        localSource = cached;
      }
      final sourcePath =
          localSource ??
          await ensureCached(
            current,
            showTransfer: false,
            cancelToken: cancelToken,
            retainAuthenticatedMismatch: false,
          );
      if (cancelToken.isCancelled) {
        return null;
      }
      final generated = await _mediaPreviewGenerator.writeImageThumbnail(
        source: File(sourcePath),
        target: File(targetPath),
      );
      if (generated == null || !await _validPreviewFile(generated)) {
        return null;
      }
      final diagnostics = PreviewDiagnostics.instance;
      if (diagnostics.enabled) {
        diagnostics.event(
          'legacy.generated_bytes',
          amount: await generated.length(),
        );
      }
      return generated.path;
    }
    return _fetchRemoteThumbnail(storage, current, cancelToken);
  }

  Future<String?> _fetchRemoteThumbnail(
    DiscordStorageService storage,
    OrganessoniumFile file,
    CancelToken cancelToken,
  ) async {
    final path = await storage.downloadPreview(
      file: file,
      targetPath: await _cacheManager.thumbnailPathFor(file),
      cancelToken: cancelToken,
    );
    if (path == null || cancelToken.isCancelled) {
      return null;
    }
    final output = File(path);
    if (!await _validPreviewFile(output)) {
      return null;
    }
    final diagnostics = PreviewDiagnostics.instance;
    if (diagnostics.enabled) {
      diagnostics.event(
        'download.thumbnail_bytes',
        amount: await output.length(),
      );
    }
    return path;
  }

  Future<bool> _validPreviewFile(File file) async {
    if (!await file.exists()) {
      return false;
    }
    if (await file.length() > 0) {
      return true;
    }
    try {
      await file.delete();
    } catch (_) {
      // A zero-byte cache entry is invalid even if cleanup has to wait.
    }
    return false;
  }

  Future<String> _createDemoPreview(OrganessoniumFile file) async {
    final targetDir = await _cacheManager.filesDirectory;
    await targetDir.create(recursive: true);
    final target = File(await _cacheManager.filePathFor(file));
    if (await target.exists()) {
      return target.path;
    }

    final mime = file.mimeType.toLowerCase();
    if (_classifyFile(file).isImage) {
      await _writeDemoImage(target, file.name);
    } else if (mime == 'application/pdf' || file.extension == 'pdf') {
      await _writeDemoPdf(target, file.name);
    } else if (mime.startsWith('text/') || _isTextExtension(file.extension)) {
      await target.writeAsString(
        '# ${file.name}\n\nPreview demonstrativo do Organess\u00f4nium mobile.\n',
        flush: true,
      );
    } else {
      throw StateError(_messages.internalPreviewUnavailable);
    }

    final updated = file.copyWith(
      cacheLocalPath: target.path,
      status: OrganessoniumFileStatus.available,
    );
    _upsertInMemory(updated);
    await _fileRepository.upsert(updated);
    return target.path;
  }

  Future<void> _writeDemoImage(File target, String name) async {
    const imageWidth = 720;
    const imageHeight = 420;
    const width = 720.0;
    const height = 420.0;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const ui.Rect.fromLTWH(0, 0, width, height),
      ui.Paint()..color = const ui.Color(0xFF0D0D0D),
    );
    canvas.drawRect(
      const ui.Rect.fromLTWH(28, 28, width - 56, height - 56),
      ui.Paint()
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = const ui.Color(0xFF595959),
    );
    final paragraph =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(
              textAlign: ui.TextAlign.center,
              fontSize: 30,
              fontWeight: ui.FontWeight.w700,
              fontFamily: 'serif',
            ),
          )
          ..pushStyle(ui.TextStyle(color: const ui.Color(0xFFF2F2F2)))
          ..addText('\u03A9\n$name');
    final built = paragraph.build()
      ..layout(const ui.ParagraphConstraints(width: width - 80));
    canvas.drawParagraph(built, ui.Offset(40, (height - built.height) / 2));
    final picture = recorder.endRecording();
    final image = await picture.toImage(imageWidth, imageHeight);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    await target.writeAsBytes(bytes!.buffer.asUint8List(), flush: true);
  }

  Future<void> _writeDemoPdf(File target, String name) async {
    String escape(String value) {
      return value
          .replaceAll(RegExp(r'[^\x20-\x7E]'), '?')
          .replaceAll('\\', r'\\')
          .replaceAll('(', r'\(')
          .replaceAll(')', r'\)');
    }

    final title = escape(name);
    final content =
        'BT /F1 24 Tf 72 720 Td (Organessonium preview) Tj '
        '0 -36 Td /F1 14 Tf ($title) Tj ET';
    final objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
          '/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
      '<< /Length ${content.length} >>\nstream\n$content\nendstream',
    ];
    final buffer = StringBuffer('%PDF-1.4\n');
    final offsets = <int>[0];
    for (var i = 0; i < objects.length; i++) {
      offsets.add(latin1.encode(buffer.toString()).length);
      buffer
        ..write('${i + 1} 0 obj\n')
        ..write(objects[i])
        ..write('\nendobj\n');
    }
    final xrefOffset = latin1.encode(buffer.toString()).length;
    buffer
      ..write('xref\n0 ${objects.length + 1}\n')
      ..write('0000000000 65535 f \n');
    for (final offset in offsets.skip(1)) {
      buffer.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
    }
    buffer
      ..write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n')
      ..write('startxref\n$xrefOffset\n%%EOF\n');
    await target.writeAsBytes(latin1.encode(buffer.toString()), flush: true);
  }

  FileClassification _classifyFile(OrganessoniumFile file) =>
      classifyFile(extension: file.extension, mimeType: file.mimeType);

  bool _isTextExtension(String extension) {
    return const {
      'txt',
      'md',
      'markdown',
      'json',
      'xml',
      'yaml',
      'yml',
      'log',
      'csv',
      'js',
      'ts',
      'java',
      'py',
      'html',
      'css',
      'sh',
      'bat',
      'ini',
      'cfg',
      'c',
      'cpp',
      'cs',
      'go',
      'rs',
      'rb',
      'dart',
    }.contains(extension);
  }

  bool _shouldUseVideoPreview(OrganessoniumFile file) {
    return _settings.videoPreviewQuality != 'original' &&
        file.videoPreviewMessageId.isNotEmpty &&
        _settings.isConfigured &&
        !_demoMode &&
        !_offline &&
        _classifyFile(file).isVideo;
  }

  Future<void> shareEntry(OrganessoniumFile file) async {
    final path = await ensureCached(file);
    await SharePlus.instance.share(
      ShareParams(files: [XFile(path)], fileNameOverrides: [file.name]),
    );
  }

  Future<String> saveToDownloads(OrganessoniumFile file) =>
      DiscordRateLimiter.withPriority(
        DiscordRequestPriority.navigation,
        () async {
          if (file.isFile && !await _cacheManager.hasCachedFile(file)) {
            return ensureCached(file, exportToDownloads: true);
          }
          final paths = await _downloadEntriesToDownloads([file]);
          if (paths.isEmpty) {
            throw StateError(_messages.downloadNoFile);
          }
          return paths.first;
        },
      );

  Future<void> openExternally(OrganessoniumFile file) async {
    final path = await ensureCached(file);
    final exportedPath = await _cacheManager.exportToDownloads(file, path);
    await OpenFilex.open(exportedPath);
  }

  Future<String> loadTextPreview(OrganessoniumFile file) async {
    final path = await ensureCached(file);
    final bytes = await File(path).readAsBytes();
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<void> releasePreview(
    OrganessoniumFile file,
    String? path, {
    bool force = false,
  }) async {
    if (path == null || path.isEmpty) {
      return;
    }
    if (!force) {
      return;
    }
    final deleted = await _cacheManager.deleteManagedCacheFile(path);
    if (!deleted) {
      return;
    }
    final current = _files.firstWhere(
      (entry) => entry.id == file.id,
      orElse: () => file,
    );
    if (current.cacheLocalPath != path) {
      return;
    }
    final updated = current.copyWith(
      cacheLocalPath: '',
      status: OrganessoniumFileStatus.metadataOnly,
    );
    _upsertInMemory(updated);
    await _fileRepository.upsert(updated);
  }

  Future<void> clearPreviewCache() async {
    await _cacheManager.clearManagedCache();
    await _cacheManager.clearThumbnailCache();
    var changed = false;
    final updatedFiles = <OrganessoniumFile>[];
    final changedFiles = <OrganessoniumFile>[];
    for (final file in _files) {
      final clearsCache =
          file.cacheLocalPath.isNotEmpty &&
          await _cacheManager.isManagedCachePath(file.cacheLocalPath);
      final clearsThumbnail =
          file.thumbnailPath.isNotEmpty &&
          await _cacheManager.isManagedThumbnailPath(file.thumbnailPath);
      if (!clearsCache && !clearsThumbnail) {
        updatedFiles.add(file);
        continue;
      }
      changed = true;
      final updated = file.copyWith(
        cacheLocalPath: clearsCache ? '' : file.cacheLocalPath,
        thumbnailPath: clearsThumbnail ? '' : file.thumbnailPath,
        status: clearsCache && file.isFile
            ? OrganessoniumFileStatus.metadataOnly
            : file.status,
      );
      updatedFiles.add(updated);
      changedFiles.add(updated);
    }
    if (!changed) {
      return;
    }
    _files = updatedFiles;
    for (final file in changedFiles) {
      await _fileRepository.upsert(file);
    }
    notifyListeners();
  }

  Future<void> clearPreviewCacheFor(OrganessoniumFile file) async {
    final current = _files.firstWhere(
      (entry) => entry.id == file.id,
      orElse: () => file,
    );
    final clearsCache =
        current.cacheLocalPath.isNotEmpty &&
        await _cacheManager.isManagedCachePath(current.cacheLocalPath);
    if (clearsCache) {
      await _cacheManager.deleteManagedCacheFile(current.cacheLocalPath);
    }
    final clearsThumbnail =
        current.thumbnailPath.isNotEmpty &&
        await _cacheManager.isManagedThumbnailPath(current.thumbnailPath);
    if (clearsThumbnail) {
      final thumbnail = File(current.thumbnailPath);
      if (await thumbnail.exists()) {
        await thumbnail.delete();
      }
    }
    final videoPreviewPath = await _cacheManager.videoPreviewPathFor(current);
    final clearsVideoPreview = await File(videoPreviewPath).exists();
    if (clearsVideoPreview) {
      await _cacheManager.deleteManagedCacheFile(videoPreviewPath);
    }
    if (!clearsCache && !clearsThumbnail && !clearsVideoPreview) {
      return;
    }
    final updated = current.copyWith(
      cacheLocalPath: clearsCache ? '' : current.cacheLocalPath,
      thumbnailPath: clearsThumbnail ? '' : current.thumbnailPath,
      status: clearsCache && current.isFile
          ? OrganessoniumFileStatus.metadataOnly
          : current.status,
    );
    _upsertInMemory(updated);
    await _fileRepository.upsert(updated);
  }

  Future<int> previewCacheSizeBytes() {
    return _cacheManager.cacheSizeBytes();
  }

  Future<void> setFolderColor(OrganessoniumFile folder, String color) async {
    final normalized = color.trim().toUpperCase();
    if (!folder.isFolder || !RegExp(r'^#[0-9A-F]{6}$').hasMatch(normalized)) {
      throw ArgumentError('A folder color must use #RRGGBB.');
    }
    final current = _files.firstWhere(
      (entry) => entry.id == folder.id,
      orElse: () => folder,
    );
    if (current.folderColor.toUpperCase() == normalized) return;
    final saved = await _replaceRemoteIfNeeded(
      current,
      current.copyWith(folderColor: normalized),
    );
    await _replaceLocal(current, saved);
    if (saved.favorite && _settings.isConfigured && !_demoMode) {
      final favorites = await _serialIndexService.updateFavorite(
        saved,
        favorite: true,
      );
      final discord = _discord;
      if (discord != null) {
        unawaited(
          _queueFolderSerialSync(discord, favorites).catchError((_) {}),
        );
      }
    }
    await _refreshAfterMutation(folderIds: [saved.parentFolderId]);
    if (saved.favorite) _favoritesRevision++;
    notifyListeners();
  }

  OrganessoniumFile? _displayEntry(OrganessoniumFile entry) {
    final change = _pendingEntryChanges[entry.id];
    return change == null ? entry : change.$2;
  }

  void _invalidatePendingEntryViews() {
    _viewItemsCache = null;
    _favoritesRevision++;
    if (!_notificationDisposed) {
      _searchCatalogRevision.value++;
      notifyListeners();
    }
  }

  Future<T> _trackEntryChange<T>({
    required Map<String, OrganessoniumFile?> changes,
    required String title,
    required TransferDirection direction,
    required String activeMessage,
    required String completedMessage,
    String? transferId,
    required Future<T> Function(String transferId, void Function() checkSession)
    run,
  }) async {
    if (changes.keys.any(_pendingEntryChanges.containsKey)) {
      throw StateError(_messages.entryChangeInProgress);
    }
    final id = transferId ?? _uuid.v4();
    final scope = _transferStorageScope;
    final discord = _discord;
    final operation = Object();
    _entryChangeRetries.remove(id);
    void checkSession() {
      if (_notificationDisposed ||
          !identical(discord, _discord) ||
          scope != _transferStorageScope) {
        throw StateError(_messages.discordConnectionRequired);
      }
    }

    for (final entry in changes.entries) {
      _pendingEntryChanges[entry.key] = (operation, entry.value);
    }
    if (transferId == null) {
      _addTransfer(
        TransferTask.create(
          id: id,
          title: title,
          direction: direction,
        ).copyWith(status: TransferStatus.active, message: activeMessage),
        announce: false,
        notify: false,
      );
    } else {
      _updateTransfer(
        id,
        status: TransferStatus.active,
        message: activeMessage,
      );
    }
    _invalidatePendingEntryViews();
    try {
      final result = discord is DiscordRestStorageService
          ? await discord.prioritizeRegistryMutation(
              () => run(id, checkSession),
            )
          : await run(id, checkSession);
      checkSession();
      _updateTransfer(
        id,
        status: TransferStatus.done,
        progress: 1,
        message: completedMessage,
      );
      return result;
    } catch (error) {
      if (!_notificationDisposed &&
          identical(discord, _discord) &&
          scope == _transferStorageScope) {
        _entryChangeRetries[id] = () async {
          checkSession();
          await _trackEntryChange(
            transferId: id,
            changes: changes,
            title: title,
            direction: direction,
            activeMessage: activeMessage,
            completedMessage: completedMessage,
            run: run,
          );
        };
        _updateTransfer(
          id,
          status: TransferStatus.error,
          message: _messageFrom(error),
        );
      }
      rethrow;
    } finally {
      _pendingEntryChanges.removeWhere(
        (_, change) => identical(change.$1, operation),
      );
      _invalidatePendingEntryViews();
    }
  }

  Future<void> renameEntry(OrganessoniumFile file, String newName) async {
    final clean = PathRules.cleanFileName(newName);
    if (clean == file.name) return;

    final updated = file.copyWith(name: clean);
    await _trackEntryChange(
      changes: {file.id: updated},
      title: updated.name,
      direction: TransferDirection.rename,
      activeMessage: _messages.transferRenaming,
      completedMessage: _messages.transferRenamed,
      run: (_, checkSession) async {
        final saved = await _replaceRemoteIfNeeded(file, updated);
        checkSession();
        await _cacheFolderMutation(saved);
        await _replaceLocal(file, saved);
        checkSession();
        await _refreshAfterMutation(
          folderIds: [file.parentFolderId, if (file.isFolder) file.id],
          background: true,
        );
      },
    );
  }

  Future<void> moveEntry(
    OrganessoniumFile file,
    String newPath, {
    String? destinationFolderId,
  }) async {
    if (isInTrash(file) ||
        destinationFolderId == organessoniumTrashFolderId ||
        _trashFolderIds.contains(destinationFolderId) ||
        PathRules.isInside(newPath, organessoniumTrashPath)) {
      throw StateError(_messages.useRestoreFromTrash);
    }
    final normalized = PathRules.normalize(newPath);
    if (PathRules.normalize(file.path) == normalized) return;
    if (file.isFolder &&
        PathRules.isInside(
          normalized,
          PathRules.childPath(parentPath: file.path, childName: file.name),
        )) {
      throw StateError(_messages.cannotMoveFolderIntoItself);
    }

    final moved = file.copyWith(
      path: normalized,
      parentFolderId: destinationFolderId ?? _folderIdForPath(normalized),
    );
    await _trackEntryChange(
      changes: {file.id: moved},
      title: file.name,
      direction: TransferDirection.move,
      activeMessage: _messages.transferMoving,
      completedMessage: _messages.transferMoved,
      run: (_, checkSession) async {
        final saved = await _replaceRemoteIfNeeded(file, moved);
        checkSession();
        await _cacheFolderMutation(
          saved.copyWith(parentFolderId: file.parentFolderId, path: file.path),
          removed: true,
        );
        await _cacheFolderMutation(saved);
        await _replaceLocal(file, saved);
        checkSession();
        await _refreshAfterMutation(
          folderIds: [
            file.parentFolderId,
            saved.parentFolderId,
            if (saved.isFolder) saved.id,
          ],
          background: true,
        );
      },
    );
  }

  Future<void> deleteEntry(OrganessoniumFile file) async {
    await deleteEntries([file]);
  }

  bool isPendingPermanentDeletion(String id) => _pendingDeletedIds.contains(id);

  Future<int> deleteEntries(List<OrganessoniumFile> files) async {
    return _relocateTrashEntries(files, restore: false);
  }

  Future<int> restoreEntries(List<OrganessoniumFile> files) =>
      _relocateTrashEntries(files, restore: true);

  Future<int> _relocateTrashEntries(
    List<OrganessoniumFile> files, {
    required bool restore,
  }) async {
    if (_demoMode) {
      throw StateError(_messages.trashRequiresConnection);
    }
    if (files.isEmpty) return 0;
    final service = _trash;
    final discord = _requireDiscord();
    final changes = <String, OrganessoniumFile?>{
      for (final file in files) file.id: null,
    };
    List<OrganessoniumFile>? selectedEntries;
    var completed = 0;
    return _trackEntryChange(
      changes: changes,
      title: files.length == 1
          ? files.first.name
          : _messages.itemCount(files.length),
      direction: restore ? TransferDirection.move : TransferDirection.delete,
      activeMessage: restore
          ? _messages.transferRestoring
          : _messages.transferTrashing,
      completedMessage: restore
          ? _messages.transferRestored
          : _messages.transferTrashed,
      run: (transferId, checkSession) async {
        final selected = selectedEntries ??= await service.topLevelSelection(
          files,
        );
        checkSession();
        for (final entry in selected.skip(completed)) {
          ++_librarySummaryRevision;
          for (final id in {entry.parentFolderId, organessoniumTrashFolderId}) {
            _folderMutationRevisions.update(
              id,
              (value) => value + 1,
              ifAbsent: () => 1,
            );
          }
          final result = await service.relocate(entry, restore: restore);
          checkSession();
          final saved = result.entry;
          _hydratedEntries[saved.id] = saved;
          _folderParents.addAll(service.parents);
          _trashFolderIds
            ..clear()
            ..addAll(service.folderIds);
          await _replaceLocal(entry, saved);
          checkSession();
          for (final serial in result.serials) {
            final id = serial.serial.folderId;
            _folderMutationRevisions.update(
              id,
              (value) => value + 1,
              ifAbsent: () => 1,
            );
            _pendingRemoteSerialHashes[id] = serial.sha256;
            if (id == organessoniumRootFolderId) {
              _rootSerial = serial.serial;
            }
          }
          if (saved.isFolder) {
            final paths = {
              saved.id: PathRules.childPath(
                parentPath: saved.path,
                childName: saved.name,
              ),
            };
            for (final id in result.nestedIds.where((id) => id != saved.id)) {
              final serial = await _folderSerialRepository.loadFolder(id);
              final parentPath = serial == null
                  ? null
                  : paths[serial.parentFolderId];
              if (serial != null && parentPath != null) {
                paths[id] = PathRules.childPath(
                  parentPath: parentPath,
                  childName: serial.folderName,
                );
              }
            }
            _files = [
              for (final file in _files)
                if (paths.containsKey(file.parentFolderId))
                  file.copyWith(path: paths[file.parentFolderId])
                else
                  file,
            ];
            _folderPathById.addAll(paths);
          }
          _updateTrashSummary(
            entry,
            saved,
            result.nestedAggregate,
            restore: restore,
          );
          _trashRevision++;
          _favoritesRevision++;
          _viewItemsCache = null;
          notifyListeners();
          for (final serial in result.serials) {
            checkSession();
            if (serial.serial.folderId == favoritesSerialId ||
                (result.standaloneSource &&
                    serial.serial.folderId == entry.parentFolderId)) {
              unawaited(
                _queueFolderSerialSync(
                  discord,
                  serial,
                  trashMutation: true,
                  confirmedMutation: true,
                ).catchError(
                  (Object error, StackTrace stack) => _debugLog.log(
                    'serial.trash.sync_error',
                    error: error,
                    stackTrace: stack,
                  ),
                ),
              );
            }
          }
          await _refreshAfterMutation(
            folderIds: [
              if (!result.standaloneSource) entry.parentFolderId,
              saved.parentFolderId,
              if (saved.isFolder) saved.id,
            ],
            background: true,
          );
          changes.remove(entry.id);
          _updateTransfer(transferId, progress: ++completed / selected.length);
        }
        return completed;
      },
    );
  }

  void _updateTrashSummary(
    OrganessoniumFile oldEntry,
    OrganessoniumFile saved,
    FolderSerialAggregate nested, {
    required bool restore,
  }) {
    final summary = _completeLibrarySummary;
    // Moves between Files and Trash retain the same storage. Only a move
    // across the separately counted synchronized tree changes these totals.
    if (summary == null || !_isSynchronizedEntry(restore ? saved : oldEntry)) {
      return;
    }
    _setCompleteLibrarySummary(
      summary.adjustingSubtree(saved, nested, add: !restore),
    );
  }

  /// Resolves the selected versions before enabling permanent deletion.
  Future<PermanentDeletionPlan> preparePermanentDeletion(
    List<OrganessoniumFile> files,
  ) async {
    if (files.any(
      (entry) =>
          entry.isFolder &&
          {
            organessoniumRootFolderId,
            organessoniumTrashFolderId,
            organessoniumSynchronizedRootFolderId,
            favoritesSerialId,
          }.contains(entry.id),
    )) {
      throw StateError('Esta pasta técnica não pode ser excluída.');
    }
    if (!_demoMode && _offline && files.any(isInTrash)) {
      // Confirm Discord access before relying on a stale connectivity result.
      await _requireDiscord().loadTrashEntry(files.first);
      _offline = false;
    }
    final connection = _discord;
    final selection = await _combinedDeletePlan(files);
    final entries = <OrganessoniumFile>[];
    for (final file in selection) {
      if (_demoMode ||
          !_settings.isConfigured ||
          file.isFolder ||
          file.threadId.startsWith('mock_')) {
        entries.add(file);
        continue;
      }
      if (!identical(_requireDiscord(), connection)) {
        throw StateError(_messages.discordConnectionRequired);
      }
      final current = await connection!.loadEntryDetails(
        namesMessageId: file.namesMessageId,
        parentFolderId: file.parentFolderId,
      );
      if (current.id != file.id ||
          current.type != file.type ||
          ((file.versionId.isNotEmpty || file.hasPayloadChunks) &&
              file.versionIdentity != current.versionIdentity)) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordItemReplacedBeforeDeletion),
        );
      }
      entries.add(
        current.copyWith(path: file.path, versionId: current.versionIdentity),
      );
    }
    return PermanentDeletionPlan._(List.unmodifiable(entries), connection);
  }

  Future<int> permanentlyDeleteEntries(
    List<OrganessoniumFile> files, {
    PermanentDeletionPlan? approval,
  }) async {
    final prepared = approval ?? await preparePermanentDeletion(files);
    if (!identical(prepared._connection, _discord)) {
      throw StateError(_messages.discordConnectionRequired);
    }
    final plan = prepared._entries
        .where((entry) => !_pendingDeletedIds.contains(entry.id))
        .toList(growable: false);
    if (plan.isEmpty) {
      return 0;
    }

    final transferId = _uuid.v4();
    final title = plan.length == 1
        ? plan.first.name
        : _messages.itemCount(plan.length);
    final batch = PendingDeletionBatch(
      transferId: transferId,
      title: title,
      createdAt: DateTime.now().toUtc(),
      entries: List.unmodifiable(plan.map(PendingDeletionEntry.fromFile)),
    );

    await _folderSerialRepository.savePendingDeletion(batch);
    _pendingDeletionBatches[transferId] = batch;
    _rebuildPendingDeletedIds();
    _hydratedEntries.removeWhere((id, _) => _pendingDeletedIds.contains(id));
    _files = List<OrganessoniumFile>.of(_files)
      ..removeWhere((entry) => _pendingDeletedIds.contains(entry.id));
    _trashRevision++;
    _favoritesRevision++;
    _resetVisibleItemLimit();

    _addTransfer(
      TransferTask.create(
        id: transferId,
        title: title,
        direction: TransferDirection.delete,
      ).copyWith(
        status: TransferStatus.active,
        message: _messages.deletingInBackground,
      ),
    );

    for (final entry in plan) {
      unawaited(_videoProgress.remove(entry.id));
      await _cacheFolderMutation(entry, removed: true);
    }

    unawaited(
      _fileRepository
          .deleteAll(plan.map((entry) => entry.id))
          .catchError(
            (Object error) => _debugLog.log(
              'deletion.local_database.error',
              fields: {'error': error.toString()},
            ),
          ),
    );
    unawaited(_resumePendingDeletions());
    return plan.length;
  }

  Future<void> _loadPendingDeletionState() async {
    final batches = await _folderSerialRepository.loadPendingDeletions();
    if (batches.isEmpty) {
      return;
    }
    for (final batch in batches) {
      if (batch.hiddenFromHistory) {
        _clearedDeletionHistoryIds.add(batch.transferId);
      }
      _pendingDeletionBatches[batch.transferId] = batch;
    }
    _rebuildPendingDeletedIds();
    _files = List<OrganessoniumFile>.of(_files)
      ..removeWhere((entry) => _pendingDeletedIds.contains(entry.id));
    await _fileRepository.deleteAll(_pendingDeletedIds);

    for (final batch in batches) {
      if (batch.hiddenFromHistory) continue;
      final progress = batch.entries.isEmpty
          ? 0.0
          : batch.completedCount / batch.entries.length;
      final hasError = batch.lastError.isNotEmpty;
      _addTransfer(
        TransferTask.create(
          id: batch.transferId,
          title: batch.title,
          direction: TransferDirection.delete,
        ).copyWith(
          status: hasError ? TransferStatus.error : TransferStatus.queued,
          progress: progress,
          message: hasError ? batch.lastError : _messages.resumingDeletion,
        ),
        announce: false,
      );
    }
  }

  void _rebuildPendingDeletedIds() {
    _pendingDeletedIds
      ..clear()
      ..addAll(
        _pendingDeletionBatches.values
            .where((batch) => !batch.needsConfirmation)
            .expand((batch) => batch.entries.map((entry) => entry.id)),
      );
    if (!_notificationDisposed) _searchCatalogRevision.value++;
  }

  Future<void> _persistPendingDeletion(PendingDeletionBatch batch) {
    final operation = _pendingDeletionPersistenceQueue.then(
      (_) => _folderSerialRepository.savePendingDeletion(
        batch.copyWith(
          hiddenFromHistory:
              batch.hiddenFromHistory ||
              _clearedDeletionHistoryIds.contains(batch.transferId),
        ),
      ),
    );
    _pendingDeletionPersistenceQueue = operation.catchError((_) {});
    return operation;
  }

  Future<void> _resumePendingDeletions() {
    if (readOnlyPhoneVerification) return Future<void>.value();
    final running = _pendingDeletionDrainFuture;
    if (running != null) {
      return running;
    }
    if (_pendingDeletionBatches.values.every(
          (batch) => batch.needsConfirmation,
        ) ||
        (!_demoMode && (!_settings.isConfigured || _offline))) {
      return Future<void>.value();
    }

    late final Future<void> future;
    future = _drainPendingDeletions().whenComplete(() {
      if (identical(_pendingDeletionDrainFuture, future)) {
        _pendingDeletionDrainFuture = null;
      }
    });
    _pendingDeletionDrainFuture = future;
    return future;
  }

  Future<void> _drainPendingDeletions() async {
    while (true) {
      final batches = _pendingDeletionBatches.values
          .where((batch) => !batch.needsConfirmation)
          .toList(growable: false);
      if (batches.isEmpty) return;
      final jobs = <({String batchId, PendingDeletionEntry entry})>[];
      for (final batch in batches) {
        _updateTransfer(
          batch.transferId,
          status: TransferStatus.active,
          progress: batch.entries.isEmpty
              ? 0
              : batch.completedCount / batch.entries.length,
          message: _messages.deletingInBackground,
        );
        for (final entry in batch.entries) {
          if (!batch.completedIds.contains(entry.id)) {
            jobs.add((batchId: batch.transferId, entry: entry));
          }
        }
      }

      var nextIndex = 0;
      final folderJobs = jobs.where((job) => job.entry.isFolder).toList();
      jobs.removeWhere((job) => job.entry.isFolder);
      final errors = <String, Object>{};
      final conflicts = <String>{};
      final completedByBatch = {
        for (final batch in batches)
          batch.transferId: Set<String>.of(batch.completedIds),
      };

      Future<void> worker() async {
        while (nextIndex < jobs.length) {
          final job = jobs[nextIndex++];
          if (conflicts.contains(job.batchId) ||
              (job.entry.isFolder && errors.containsKey(job.batchId))) {
            continue;
          }
          try {
            await _deletePendingEntry(job.entry);
            final completed = completedByBatch[job.batchId]!;
            completed.add(job.entry.id);
            final current = _pendingDeletionBatches[job.batchId];
            if (current == null) {
              continue;
            }
            final updated = current.copyWith(
              completedIds: Set.unmodifiable(Set<String>.of(completed)),
              lastError: '',
            );
            _pendingDeletionBatches[job.batchId] = updated;
            await _persistPendingDeletion(updated);
            _updateTransfer(
              job.batchId,
              status: TransferStatus.active,
              progress: updated.entries.isEmpty
                  ? 1
                  : updated.completedCount / updated.entries.length,
              message: '${updated.completedCount}/${updated.entries.length}',
            );
          } catch (error) {
            if (error is LocalizableFailure &&
                error.failure?.code ==
                    AppFailureCode.discordItemReplacedBeforeDeletion) {
              conflicts.add(job.batchId);
              errors[job.batchId] = error;
            } else {
              errors.putIfAbsent(job.batchId, () => error);
            }
            await _debugLog.log(
              'deletion.remote.error',
              fields: {
                'transferId': job.batchId,
                'entryId': job.entry.id,
                'error': error.toString(),
              },
            );
          }
          await Future<void>.delayed(Duration.zero);
        }
      }

      final workerCount = jobs.isEmpty
          ? 0
          : performanceProfile.maxConcurrentUploads
                .clamp(1, jobs.length)
                .toInt();
      if (workerCount > 0) {
        await Future.wait(List.generate(workerCount, (_) => worker()));
      }

      // All payload deletions finish before unlinking folders from their parents.
      jobs
        ..clear()
        ..addAll(folderJobs);
      nextIndex = 0;
      await worker();

      if (errors.isNotEmpty) {
        for (final batch in List<PendingDeletionBatch>.of(
          _pendingDeletionBatches.values,
        )) {
          if (batch.needsConfirmation) continue;
          final error = errors[batch.transferId];
          final message = error == null
              ? _messages.waitingDeletionRetry
              : _messageFrom(error);
          final updated = batch.copyWith(
            lastError: message,
            needsConfirmation: conflicts.contains(batch.transferId),
          );
          _pendingDeletionBatches[batch.transferId] = updated;
          await _persistPendingDeletion(updated);
          _updateTransfer(
            batch.transferId,
            status: TransferStatus.error,
            progress: updated.entries.isEmpty
                ? 0
                : updated.completedCount / updated.entries.length,
            message: message,
          );
        }
        if (conflicts.isNotEmpty) {
          _rebuildPendingDeletedIds();
          final affected = {
            for (final id in conflicts)
              for (final entry in _pendingDeletionBatches[id]!.entries)
                entry.parentFolderId,
          };
          await _refreshAfterMutation(folderIds: affected);
          _trashRevision++;
          notifyListeners();
        }
        return;
      }

      if (_pendingDeletionBatches.values.any(
        (batch) => !batch.needsConfirmation && !batch.isComplete,
      )) {
        continue;
      }
      break;
    }

    if (_pendingDeletionBatches.isEmpty) {
      return;
    }

    final completedBatches = _pendingDeletionBatches.values
        .where((batch) => !batch.needsConfirmation)
        .toList(growable: false);
    try {
      if (!_demoMode &&
          completedBatches.any(
            (batch) => batch.entries.any(
              (entry) => entry.parentFolderId == organessoniumTrashFolderId,
            ),
          )) {
        await _trash.load(organessoniumTrashFolderId, refresh: true);
      }
      final transferIds = completedBatches
          .map((batch) => batch.transferId)
          .toList(growable: false);
      await _folderSerialRepository.removePendingDeletions(transferIds);
      for (final transferId in transferIds) {
        _pendingDeletionBatches.remove(transferId);
        _clearedDeletionHistoryIds.remove(transferId);
      }
      _rebuildPendingDeletedIds();
      for (final batch in completedBatches) {
        final storage = _discord;
        final cleanupPending =
            storage is SharedStorageTransport &&
            batch.entries.any(
              (entry) => (storage as SharedStorageTransport)
                  .pendingStorageCleanupFileIds
                  .contains(entry.id),
            );
        _updateTransfer(
          batch.transferId,
          status: TransferStatus.done,
          progress: 1,
          message: cleanupPending
              ? _messages.trashRemovalCleanupPending
              : batch.entries.length == 1
              ? _messages.transferDeleted
              : _messages.itemsDeleted(batch.entries.length),
        );
      }
      notifyListeners();
      final storage = _discord;
      if (storage is SharedStorageTransport && !readOnlyPhoneVerification) {
        unawaited(
          (storage as SharedStorageTransport)
              .recoverSharedStorage(_persistentTransfers)
              .catchError(
                (Object error, StackTrace stack) => _debugLog.log(
                  'storage.cleanup.pending',
                  error: error,
                  stackTrace: stack,
                ),
              ),
        );
      }
      final deletedFolderIds = completedBatches
          .expand((batch) => batch.entries)
          .where((entry) => entry.isFolder)
          .map((entry) => entry.id)
          .toSet();
      await _refreshAfterMutation(
        folderIds: completedBatches
            .expand((batch) => batch.entries)
            .map((entry) => entry.parentFolderId)
            .where((id) => !deletedFolderIds.contains(id)),
        background: true,
      );
    } catch (error) {
      final message = _messageFrom(error);
      for (final batch in completedBatches) {
        final updated = batch.copyWith(lastError: message);
        _pendingDeletionBatches[batch.transferId] = updated;
        await _persistPendingDeletion(updated);
        _updateTransfer(
          batch.transferId,
          status: TransferStatus.error,
          progress: 1,
          message: message,
        );
      }
      await _debugLog.log(
        'deletion.finalize.error',
        fields: {'error': error.toString()},
      );
    }
  }

  Future<void> _deletePendingEntry(PendingDeletionEntry entry) async {
    final file = entry.toFile();
    if (_settings.isConfigured &&
        !_demoMode &&
        !file.threadId.startsWith('mock_')) {
      if (file.isFile && entry.approvedVersion.isEmpty) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordItemReplacedBeforeDeletion),
        );
      }
      await _requireDiscord().deleteEntry(file);
    }
    await _cacheFolderMutation(file, removed: true);
    if (file.isFolder) {
      await _folderSerialRepository.removeFolder(file.id);
      _loadedFolderIds.remove(file.id);
      _folderParents.remove(file.id);
      _trashFolderIds.remove(file.id);
      _folderPathById.remove(file.id);
      _folderIdByPath.removeWhere((_, id) => id == file.id);
    }
    try {
      await _cacheManager.deleteOfflineCopies(file);
    } catch (error) {
      await _debugLog.log(
        'deletion.local_cache.error',
        fields: {'entryId': file.id, 'error': error.toString()},
      );
    }
    try {
      await _fileRepository.delete(file.id);
    } catch (error) {
      await _debugLog.log(
        'deletion.local_database.error',
        fields: {'entryId': file.id, 'error': error.toString()},
      );
    }
  }

  void cancelTransfer(String id) {
    final message = _messages.transferCanceledByUser;
    _foregroundTimeoutReasons.remove(id);
    unawaited(
      _debugLog.log(
        'app.transfer.cancel_requested',
        fields: {'transferId': id},
      ),
    );
    final cancelToken = _cancelTokens[id];
    if (cancelToken != null && !cancelToken.isCancelled) {
      cancelToken.cancel(message);
    }
    _updateTransfer(
      id,
      status: TransferStatus.canceled,
      message: _messages.transferCanceled,
    );
    unawaited(
      _transferManager
          .cancel(id, cleanTemporary: _settings.cleanTemporaryOnCancel)
          .then((_) => _refreshPersistentTransfers()),
    );
  }

  bool canResumeTransfer(String id) {
    if (_entryChangeRetries.containsKey(id)) return true;
    final deletion = _pendingDeletionBatches[id];
    if (deletion != null &&
        !deletion.needsConfirmation &&
        _transfers.any(
          (task) => task.id == id && task.status == TransferStatus.error,
        )) {
      return true;
    }
    final checkpoint = _transferManager.stateFor(id);
    return checkpoint != null &&
        !id.startsWith('gallery-') &&
        !_cancelTokens.containsKey(id) &&
        {
          PersistentTransferStatus.recovering,
          PersistentTransferStatus.paused,
          PersistentTransferStatus.failed,
        }.contains(checkpoint.status) &&
        (checkpoint.transferType == PersistentTransferType.upload
            ? checkpoint.sourcePath.isNotEmpty
            : checkpoint.downloadMetadata != null ||
                  checkpoint.metadataMessageId?.isNotEmpty == true);
  }

  Future<void> resumeTransfer(String id) async {
    if (!canResumeTransfer(id)) return;
    _ensureConfiguredForNetwork();
    if (_entryChangeRetries[id] case final retry?) {
      await retry();
      return;
    }
    if (_pendingDeletionBatches.containsKey(id)) {
      await _resumePendingDeletions();
      return;
    }
    final checkpoint = _transferManager.stateFor(id)!;
    if (checkpoint.transferType == PersistentTransferType.upload) {
      await uploadFile(File(checkpoint.sourcePath), resumeTransferId: id);
    } else {
      final metadata = checkpoint.downloadMetadata != null
          ? const MetadataService()
                .parseMap(checkpoint.downloadMetadata!)
                .toOrganessoniumFile(
                  metadataMessageId: checkpoint.metadataMessageId ?? '',
                )
                .copyWith(isHistoricalVersion: true)
          : await _requireDiscord().loadEntryDetails(
              namesMessageId: checkpoint.metadataMessageId!,
              parentFolderId:
                  checkpoint.targetFolderId ?? organessoniumRootFolderId,
            );
      final file = [
        metadata,
        ...metadata.previousVersions,
      ].where(checkpoint.matchesPayload).firstOrNull;
      if (file == null) {
        throw const FormatException('The download destination changed.');
      }
      await ensureCached(
        file,
        resumeTransferId: id,
        exportToDownloads: checkpoint.exportToDownloads,
      );
    }
  }

  void cancelAllTransfers() {
    final activeIds = transfers
        .where(
          (task) =>
              (task.direction == TransferDirection.upload ||
                  task.direction == TransferDirection.download) &&
              (task.status == TransferStatus.queued ||
                  task.status == TransferStatus.active),
        )
        .map((task) => task.id)
        .toList(growable: false);
    for (final id in activeIds) {
      cancelTransfer(id);
    }
  }

  Future<void> clearCompletedTransfers() async {
    await _transferManager.clearCompleted();
    await _refreshPersistentTransfers();
  }

  Future<void> clearFailedTransfers() async {
    await _transferManager.clearFailed();
    await _refreshPersistentTransfers();
  }

  Future<void> clearTransferHistory() async {
    final clearedIds = _transfers
        .where(
          (task) =>
              task.status == TransferStatus.done ||
              task.status == TransferStatus.error ||
              task.status == TransferStatus.canceled,
        )
        .map((task) => task.id)
        .toSet();
    for (final id in clearedIds) {
      _entryChangeRetries.remove(id);
      final batch = _pendingDeletionBatches[id];
      if (batch == null) continue;
      _clearedDeletionHistoryIds.add(id);
      final hidden = batch.copyWith(hiddenFromHistory: true);
      _pendingDeletionBatches[id] = hidden;
      await _persistPendingDeletion(hidden);
    }
    await _transferManager.clearHistory(transferIds: clearedIds);
    _transfers.removeWhere(
      (task) =>
          task.status == TransferStatus.done ||
          task.status == TransferStatus.error ||
          task.status == TransferStatus.canceled,
    );
    _transferSnapshot = null;
    _persistentTransfers = await _transferManager.loadAll();
    final transferIds = _transfers.map((task) => task.id).toSet();
    _notificationSessionTaskIds.removeWhere(
      (transferId) => !transferIds.contains(transferId),
    );
    _scheduleTransferNotificationSync();
    notifyListeners();
  }

  Future<void> _recoverPersistentTransfers() async {
    final recovered = await _transferManager.recoverInterrupted();
    _persistentTransfers = await _transferManager.loadAll();
    final recoverable = <String, PersistentTransferState>{
      for (final state in recovered) state.transferId: state,
      for (final state in _persistentTransfers.where(
        (s) =>
            s.status == PersistentTransferStatus.failed &&
            (s.needsUploadSourceSelection ||
                s.uploadedChunks.isNotEmpty ||
                s.downloadChunks.any((c) => c.downloaded)),
      ))
        state.transferId: state,
    };
    for (final state in recoverable.values) {
      if (state.transferId.startsWith('gallery-')) continue;
      _addTransfer(
        _transferTaskFromPersistent(state),
        announce: false,
        notify: false,
      );
    }
    if (recoverable.isNotEmpty) {
      notifyListeners();
    }
  }

  Future<void> _refreshPersistentTransfers() async {
    final scope = _transferStorageScope;
    final states = await _transferManager.loadAll();
    if (scope != _transferStorageScope || _notificationDisposed) {
      return;
    }
    _persistentTransfers = states;
    notifyListeners();
  }

  void _cancelTransfersForStorageChange() {
    _entryChangeRetries.clear();
    for (final token in _cancelTokens.values) {
      token.cancel();
    }
    _galleryBackupCancelToken?.cancel();
    _persistentTransfers = [];
    _transfers.removeWhere(
      (transfer) =>
          transfer.direction == TransferDirection.upload ||
          transfer.direction == TransferDirection.download,
    );
    _transferSnapshot = null;
  }

  Future<String> _readTransferKeyId(AppSettings settings) async {
    if (settings.fileEncryptionMode != 'custom') return '';
    try {
      return await _customEncryptionKeyManager.activeKeyId() ?? '';
    } catch (error, stackTrace) {
      await _debugLog.log(
        'transfer.scope.key_unavailable',
        error: error,
        stackTrace: stackTrace,
      );
      return '';
    }
  }

  Future<void> _handleTransferForegroundTimeout() async {
    _transferNotificationSuppressedByTimeout = true;
    final reason = _messages.transferTimeLimit;
    for (final entry in _cancelTokens.entries.toList(growable: false)) {
      if (entry.value.isCancelled) {
        continue;
      }
      _foregroundTimeoutReasons[entry.key] = reason;
      entry.value.cancel(_ForegroundTimeoutCancellation(reason));
    }
    final recovered = await _transferManager.markInterruptedByForegroundTimeout(
      reason: reason,
    );
    _persistentTransfers = await _transferManager.loadAll();

    _transferSnapshot = null;
    for (var index = 0; index < _transfers.length; index++) {
      final task = _transfers[index];
      final isTransfer =
          task.direction == TransferDirection.upload ||
          task.direction == TransferDirection.download;
      final isOngoing =
          task.status == TransferStatus.queued ||
          task.status == TransferStatus.active;
      if (isTransfer && isOngoing) {
        _transfers[index] = task.copyWith(
          status: TransferStatus.queued,
          message: reason,
        );
      }
    }
    for (final state in recovered) {
      if (_transfers.every((task) => task.id != state.transferId)) {
        _addTransfer(
          _transferTaskFromPersistent(state),
          announce: false,
          notify: false,
        );
      }
    }

    await _stopTransferNotification();
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _resumeTransferNotificationAfterTimeout();
    }
    notifyListeners();
  }

  void _resumeTransferNotificationAfterTimeout() {
    if (!_transferNotificationSuppressedByTimeout) {
      return;
    }
    _transferNotificationSuppressedByTimeout = false;
    _notificationSessionTaskIds.addAll(
      _transfers
          .where(
            (task) =>
                (task.direction == TransferDirection.upload ||
                    task.direction == TransferDirection.download) &&
                (task.status == TransferStatus.queued ||
                    task.status == TransferStatus.active),
          )
          .map((task) => task.id),
    );
    _scheduleTransferNotificationSync();
  }

  TransferTask _transferTaskFromPersistent(PersistentTransferState state) {
    final direction = state.transferType == PersistentTransferType.upload
        ? TransferDirection.upload
        : TransferDirection.download;
    OrganessoniumFile? resultFile;
    final candidates = _files.expand((file) {
      final hydrated = _hydratedEntries[file.id] ?? file;
      return [hydrated, ...hydrated.previousVersions];
    });
    for (final file in candidates) {
      if (state.matchesPayload(file)) {
        resultFile = file;
        break;
      }
    }
    return TransferTask(
      id: state.transferId,
      title: state.fileName.isEmpty ? state.transferId : state.fileName,
      direction: direction,
      status: _statusFromPersistent(state.status),
      progress: state.progress.clamp(0, 1).toDouble(),
      message:
          state.needsUploadSourceSelection &&
              state.status == PersistentTransferStatus.failed
          ? _messages.uploadReselectSource
          : state.lastError ?? state.status.name,
      createdAt: state.createdAt,
      sizeBytes: state.sizeBytes,
      transferredBytes: direction == TransferDirection.upload
          ? state.uploadedChunks
                .fold<int>(
                  0,
                  (sum, chunk) =>
                      sum +
                      (chunk.logicalSizeBytes > 0
                          ? chunk.logicalSizeBytes
                          : max(
                              0,
                              chunk.sizeBytes -
                                  EncryptionService.minimumEnvelopeLength,
                            )),
                )
                .clamp(0, state.sizeBytes)
                .toInt()
          : state.downloadChunks
                .where((chunk) => chunk.downloaded)
                .fold(
                  0,
                  (sum, chunk) =>
                      sum +
                      (state.encryption?.isLegacy == false
                          ? chunk.logicalSizeBytes
                          : chunk.sizeBytes),
                ),
      resultFile: resultFile,
    );
  }

  TransferStatus _statusFromPersistent(PersistentTransferStatus status) {
    return switch (status) {
      PersistentTransferStatus.completed => TransferStatus.done,
      PersistentTransferStatus.failed => TransferStatus.error,
      PersistentTransferStatus.cancelled => TransferStatus.canceled,
      PersistentTransferStatus.queued ||
      PersistentTransferStatus.paused ||
      PersistentTransferStatus.recovering => TransferStatus.queued,
      _ => TransferStatus.active,
    };
  }

  Future<OrganessoniumFile> _replaceRemoteIfNeeded(
    OrganessoniumFile oldEntry,
    OrganessoniumFile newEntry,
  ) async {
    if (_settings.isConfigured &&
        !_demoMode &&
        !oldEntry.threadId.startsWith('mock_')) {
      final discord = _requireDiscord();
      final scope = _transferStorageScope;
      var remoteOld = oldEntry;
      var remoteNew = newEntry;
      if (discord is! DiscordRestStorageService &&
          oldEntry.isFile &&
          oldEntry.parentFolderId == newEntry.parentFolderId) {
        remoteOld = await loadEntryDetails(oldEntry);
        remoteNew = remoteOld.copyWith(
          name: newEntry.name,
          path: newEntry.path,
          parentFolderId: newEntry.parentFolderId,
          uploadedAt: newEntry.uploadedAt,
          favorite: newEntry.favorite,
          cacheLocalPath: newEntry.cacheLocalPath,
          thumbnailPath: newEntry.thumbnailPath,
          availableOffline: newEntry.availableOffline,
          status: newEntry.status,
        );
      }
      if (!_isRegistrySessionCurrent(discord, scope)) {
        throw StateError(_messages.discordConnectionRequired);
      }
      final saved = await discord.replaceRegistryEntry(remoteOld, remoteNew);
      if (!_isRegistrySessionCurrent(discord, scope)) {
        throw StateError(_messages.discordConnectionRequired);
      }
      if (saved.isFile) {
        _hydratedEntries[saved.id] = saved;
      }
      return saved;
    }
    return newEntry;
  }

  Future<void> _replaceLocal(
    OrganessoniumFile oldEntry,
    OrganessoniumFile newEntry,
  ) async {
    _files = List<OrganessoniumFile>.of(_files);
    _files.removeWhere((item) => item.id == oldEntry.id);
    _files.add(newEntry);
    if (oldEntry.id != newEntry.id) await _fileRepository.delete(oldEntry.id);
    await _fileRepository.upsert(newEntry);
    notifyListeners();
  }

  Future<List<OrganessoniumFile>> _deletePlan(OrganessoniumFile file) async {
    if (!file.isFolder) {
      return [file];
    }
    final folderPath = PathRules.childPath(
      parentPath: file.path,
      childName: file.name,
    );
    final descendants = <OrganessoniumFile>[];

    if (_demoMode || file.threadId.startsWith('mock_')) {
      descendants.addAll(
        _files
            .where((item) => item.id != file.id)
            .where((item) => PathRules.isInside(item.path, folderPath)),
      );
    } else {
      Future<void> visit(
        String folderId,
        String parentPath,
        Set<String> ancestors,
      ) async {
        if (!ancestors.add(folderId)) {
          throw StateError('Folder cycle detected at $folderId.');
        }
        var serial = await _folderSerialRepository.loadFolder(folderId);
        if (serial == null) {
          await loadFolderContents(folderId: folderId, folderPath: parentPath);
          serial = await _folderSerialRepository.loadFolder(folderId);
        }
        if (serial == null) {
          throw StateError(_messages.folderSerialMissing);
        }
        for (final child in serial.children) {
          final summary = child.toFile(parentPath: parentPath);
          descendants.add(summary);
          if (summary.isFolder) {
            await visit(
              summary.id,
              PathRules.childPath(
                parentPath: parentPath,
                childName: summary.name,
              ),
              Set<String>.of(ancestors),
            );
          }
        }
      }

      await visit(file.id, folderPath, <String>{});
    }

    descendants.sort((a, b) {
      if (a.isFile != b.isFile) {
        return a.isFile ? -1 : 1;
      }
      return b.path.length.compareTo(a.path.length);
    });
    return [...descendants, file];
  }

  Future<List<OrganessoniumFile>> _combinedDeletePlan(
    List<OrganessoniumFile> files,
  ) async {
    final byId = <String, OrganessoniumFile>{};
    for (final file in files) {
      for (final entry in await _deletePlan(file)) {
        byId[entry.id] = entry;
      }
    }
    final plan = byId.values
        .where((entry) => !_pendingDeletedIds.contains(entry.id))
        .toList();
    plan.sort((a, b) {
      if (a.isFile != b.isFile) {
        return a.isFile ? -1 : 1;
      }
      return b.path.length.compareTo(a.path.length);
    });
    return plan;
  }

  void _upsertInMemory(OrganessoniumFile file) {
    _upsertInMemorySilently(file);
    notifyListeners();
  }

  void _upsertInMemorySilently(OrganessoniumFile file) {
    if (file.isHistoricalVersion) return;
    if (_pendingDeletedIds.contains(file.id)) {
      return;
    }
    final index = _files.indexWhere((item) => item.id == file.id);
    final parentPath =
        _folderPathById[file.parentFolderId] ??
        (index >= 0 ? _files[index].path : file.path);
    file = file.copyWith(path: parentPath);
    _hydratedEntries[file.id] = file;
    // Preview/cache updates never materialize an unopened folder in Files.
    if (index < 0 &&
        !_loadedFolderIds.contains(file.parentFolderId) &&
        file.parentFolderId != _currentFolderId &&
        !_demoMode) {
      return;
    }
    _files = List<OrganessoniumFile>.of(_files);
    if (index >= 0) {
      _files[index] = file;
    } else {
      _files.add(file);
    }
  }

  void _addTransfer(
    TransferTask task, {
    bool announce = true,
    bool notify = true,
  }) {
    final existing = _transfers.indexWhere((entry) => entry.id == task.id);
    if (existing >= 0) {
      _transfers[existing] = task;
    } else {
      _transfers.insert(0, task);
    }
    _transferSnapshot = null;

    if (announce) {
      final notice = switch (task.direction) {
        TransferDirection.upload => _messages.uploadStartedNotice,
        TransferDirection.download => _messages.downloadStartedNotice,
        TransferDirection.delete ||
        TransferDirection.move ||
        TransferDirection.rename => '',
      };
      if (notice.isNotEmpty) {
        unawaited(_nativeToastService.show(notice));
      }
    }

    if (announce) {
      _updateTransferNotification(task);
    }
    if (notify) {
      notifyListeners();
    }
  }

  void _updateTransfer(
    String id, {
    TransferStatus? status,
    double? progress,
    int? transferredBytes,
    String? message,
    OrganessoniumFile? resultFile,
    DateTime? retryAt,
    bool clearRetry = false,
  }) {
    final index = _transfers.indexWhere((task) => task.id == id);
    if (index < 0) {
      return;
    }
    final timeoutReason = _foregroundTimeoutReasons[id];
    final wasCanceledByTimeout =
        status == TransferStatus.canceled && timeoutReason != null;
    final updated = _transfers[index].copyWith(
      status: wasCanceledByTimeout ? TransferStatus.queued : status,
      progress: progress?.clamp(0, 1).toDouble(),
      transferredBytes: transferredBytes,
      message: wasCanceledByTimeout ? timeoutReason : message,
      resultFile: resultFile,
      retryAt: retryAt,
      clearRetry:
          clearRetry || (status != null && status != TransferStatus.active),
    );
    _transfers[index] = updated;
    _transferSnapshot = null;
    _updateTransferNotification(updated);
    notifyListeners();
  }

  void _resetVisibleItemLimit() {
    _visibleItemLimit = _initialVisibleItemLimit;
  }

  void _setBusy(bool value) {
    _busy = value;
    notifyListeners();
  }

  Future<void> _cacheFolderMutation(
    OrganessoniumFile file, {
    bool removed = false,
    String? replacedId,
  }) async {
    if (_demoMode) return;
    ++_librarySummaryRevision;
    final folderId = file.parentFolderId;
    _folderMutationRevisions.update(
      folderId,
      (value) => value + 1,
      ifAbsent: () => 1,
    );
    try {
      final removedIds = <String>{
        if (removed) file.id,
        if (replacedId != null && replacedId != file.id) replacedId,
      };
      final result = await _serialIndexService.applyFolderChanges(
        folderId: folderId,
        upserts: removed ? const [] : [file],
        removedIds: removedIds,
        previousEntries: [
          for (final entry in _files)
            if (removedIds.contains(entry.id) || entry.id == file.id) entry,
          for (final entry in _hydratedEntries.values)
            if (removedIds.contains(entry.id) || entry.id == file.id) entry,
          ...file.previousVersions,
          if (removed) file,
        ],
      );
      if (result == null || !result.changed) return;
      _pendingRemoteSerialHashes[folderId] = result.sha256;
      if (folderId == organessoniumRootFolderId) _rootSerial = result.serial;
      final folderPath = _folderPathById[folderId] ?? file.path;
      _updateSummaryFromFolderChange(result, folderPath);
      final favorites = <OrganessoniumFile>[
        for (final child in result.previous!.children)
          if (removedIds.contains(child.id) && child.favorite)
            child.toFile(parentPath: folderPath).copyWith(favorite: false),
        if (!removed && file.favorite && !isInTrash(file)) file,
      ];
      if (favorites.isNotEmpty &&
          (_favoritesSerialRequested ||
              await _folderSerialRepository.loadFavorites() != null)) {
        for (final favorite in favorites) {
          final favoriteResult = await _serialIndexService.updateFavorite(
            favorite,
            favorite: favorite.favorite,
          );
          if (!favoriteResult.changed) continue;
          ++_favoritesRevision;
          final discord = _discord;
          if (discord != null && _settings.isConfigured) {
            unawaited(
              _queueFolderSerialSync(
                discord,
                favoriteResult,
              ).catchError((_) {}),
            );
          }
        }
      }
      notifyListeners();
    } catch (error, stackTrace) {
      if (error is MetadataCodecException) {
        _startupError = _messageFrom(error);
        _metadataReadErrors[folderId] = error;
        notifyListeners();
      }
      await _debugLog.log(
        'serial.folder.mutation_error',
        fields: {'folderId': folderId, 'error': error.toString()},
        stackTrace: stackTrace,
      );
    }
  }

  void _updateSummaryFromFolderChange(
    FolderSerialReconcileResult result,
    String folderPath,
  ) {
    final summary = _completeLibrarySummary;
    final previous = result.previous;
    final path = PathRules.normalize(folderPath);
    final synchronizedPath = PathRules.normalize(
      organessoniumSynchronizedRootPath,
    );
    if (!result.changed ||
        summary == null ||
        previous == null ||
        path == synchronizedPath ||
        path.startsWith('$synchronizedPath/')) {
      return;
    }
    _setCompleteLibrarySummary(
      summary.replacingFolderChildren(previous, result.serial),
    );
  }

  Future<void> _publishUploadSerials(
    UploadService uploads,
    List<OrganessoniumFile> confirmed,
    List<OrganessoniumFile> previousEntries,
  ) async {
    try {
      await uploads.publishConfirmedEntries(
        confirmed,
        previousEntries: previousEntries,
      );
    } catch (error, stackTrace) {
      await _debugLog.log(
        'serial.upload.publication_error',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _refreshAfterMutation({
    Iterable<String> folderIds = const <String>[],
    bool background = false,
  }) async {
    final discord = _discord;
    if (discord == null || !_settings.isConfigured || _demoMode) {
      return;
    }
    ++_librarySummaryRevision;
    final scope = _transferStorageScope;
    final targets = <String>{
      for (final folderId in folderIds)
        if (folderId.trim().isNotEmpty) folderId.trim(),
      if (folderIds.isEmpty) _currentFolderId,
    };
    Future<void> confirm(String folderId) async {
      try {
        await _reconcileFolderFromDiscord(
          folderId: folderId,
          folderPath: _folderPathById[folderId] ?? _currentPath,
          notify: folderId == _currentFolderId,
          confirmedMutation: true,
        );
      } catch (error, stackTrace) {
        await _debugLog.log(
          'serial.mutation_refresh_error',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    if (!background) {
      for (final folderId in targets) {
        if (!_isRegistrySessionCurrent(discord, scope)) return;
        await confirm(folderId);
      }
      return;
    }
    _pendingMutationRefreshFolders.addAll(targets);
    if (_mutationRefreshTask != null) return;
    late final Future<void> task;
    task =
        Future<void>(() async {
          while (_isRegistrySessionCurrent(discord, scope) &&
              _pendingMutationRefreshFolders.isNotEmpty) {
            final folderId = _pendingMutationRefreshFolders.first;
            await _folderReconcileTasks[folderId]?.catchError((_) => null);
            if (!_isRegistrySessionCurrent(discord, scope)) return;
            // This read sees all requests queued for this folder so far.
            _pendingMutationRefreshFolders.remove(folderId);
            await DiscordRateLimiter.withPriority(
              DiscordRequestPriority.maintenance,
              () => confirm(folderId),
            );
          }
        }).whenComplete(() {
          if (identical(_mutationRefreshTask, task)) {
            _mutationRefreshTask = null;
          }
        });
    _mutationRefreshTask = task;
    unawaited(task);
  }

  Future<List<OrganessoniumFile>> loadSynchronizedMetadataFromDiscord() async {
    final entries = await _requireDiscord().loadFolderEntries(
      folderId: organessoniumSynchronizedRootFolderId,
    );
    return List.unmodifiable(entries);
  }

  DiscordStorageService _requireDiscord() {
    final service = _discord;
    if (service == null || !_settings.isConfigured) {
      throw StateError(_messages.discordConnectionRequired);
    }
    return service;
  }

  UploadService _requireUploadService() {
    final service = _uploadService;
    if (service == null || !_settings.isConfigured) {
      _requireDiscord();
      throw StateError('Upload service is not available.');
    }
    return service;
  }

  DownloadService _requireDownloadService() {
    final service = _downloadService;
    if (service == null || !_settings.isConfigured) {
      _requireDiscord();
      throw StateError('Download service is not available.');
    }
    return service;
  }

  GalleryBackupService _requireGalleryBackupService() {
    final service = _galleryBackupService;
    if (service == null || !_settings.isConfigured) {
      _requireDiscord();
      throw StateError('Gallery backup service is not available.');
    }
    return service;
  }

  void _updateTransferConcurrencyLimits() {
    final profile = _resourceBudget.profile;
    _uploadConcurrency.setMaxConcurrent(profile.maxConcurrentUploads);
    _downloadConcurrency.setMaxConcurrent(profile.maxConcurrentDownloads);
    _previewCoordinator.setLimits(
      remote: profile.maxConcurrentPreviewLoads,
      local: profile.localPreviewLoads,
    );
    ThumbnailDecodeQueue.shared.setMaxUnits(profile.thumbnailDecodeUnits);
    _debugLog.setFlushInterval(profile.diagnosticFlushInterval);
    _galleryBackupService?.setMaxConcurrentUploads(
      profile.maxConcurrentUploads,
    );
    final discord = _discord;
    if (discord is DiscordRestStorageService) {
      discord.setResourceBudget(profile);
    }
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.maximumSize = profile.imageCacheMaximumSize;
    imageCache.maximumSizeBytes = profile.imageCacheMaximumSizeBytes;
  }

  void _onResourceBudgetChanged() {
    _updateTransferConcurrencyLimits();
    if (initialized) notifyListeners();
  }

  void _configurePerformanceFromSettings({AppSettings? settings}) {
    final source = settings ?? _settings;
    _resourceBudget.configure(
      mode: performanceModeFromStorage(source.performanceMode),
      settings: source,
    );
  }

  Future<void> _refreshPerformanceProfile() {
    if (!Platform.isAndroid || _notificationDisposed) {
      return Future<void>.value();
    }
    final running = _performanceRefreshFuture;
    if (running != null) {
      return running;
    }
    final now = _performanceClock.elapsed;
    final last = _lastPerformanceRefreshAt;
    if (last != null && now - last < const Duration(seconds: 15)) {
      return Future<void>.value();
    }
    _lastPerformanceRefreshAt = now;
    late final Future<void> task;
    task =
        () async {
          final values = await Future.wait<Object?>(<Future<Object?>>[
            UploadMemorySampler.shared.sample(),
            _runtimeMemoryService.readSignals(),
          ]);
          if (_notificationDisposed) return;
          _resourceBudget.setOnline(!offline);
          _resourceBudget.sample(
            memory: values[0] as RuntimeMemoryInfo?,
            signals: values[1] as RuntimeResourceSignals?,
            workload: (
              uploads: _uploadConcurrency.activeCount,
              downloads: _downloadConcurrency.activeCount,
              previews:
                  _previewCoordinator.activeLocal +
                  _previewCoordinator.activeRemote +
                  ThumbnailDecodeQueue.shared.activeUnits,
              video: _videoPlaybacks.isNotEmpty,
            ),
            frames: (
              frames: _resourceFrames,
              slowUi: _slowUiFrames,
              slowRaster: _slowRasterFrames,
            ),
          );
          _resetResourceFrameCounts();
          if (_collectingResourceFrames) _updateFrameBudget();
        }().whenComplete(() {
          if (identical(_performanceRefreshFuture, task)) {
            _performanceRefreshFuture = null;
          }
        });
    _performanceRefreshFuture = task;
    return task;
  }

  /// Starts amortized Android observations independently of the account.
  void startResourceMonitoring() {
    if (!Platform.isAndroid ||
        _notificationDisposed ||
        _performanceRefreshTimer != null) {
      return;
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final foreground =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _resourceBudget.setForeground(foreground);
    if (foreground) {
      _updateFrameBudget();
      SchedulerBinding.instance.addTimingsCallback(_recordResourceFrames);
      _collectingResourceFrames = true;
    }
    unawaited(_refreshPerformanceProfile());
    _performanceRefreshTimer = Timer.periodic(
      Duration(seconds: foreground ? 15 : 45),
      (_) {
        if (foreground ||
            _uploadConcurrency.activeCount > 0 ||
            _downloadConcurrency.activeCount > 0) {
          unawaited(_refreshPerformanceProfile());
        }
      },
    );
  }

  void _updateFrameBudget() {
    final refreshRate =
        ui.PlatformDispatcher.instance.views.firstOrNull?.display.refreshRate;
    if (refreshRate != null && refreshRate.isFinite && refreshRate >= 24) {
      _frameBudgetMicros = (1000000 / refreshRate).round();
    }
  }

  void _recordResourceFrames(List<ui.FrameTiming> timings) {
    _resourceFrames += timings.length;
    for (final frame in timings) {
      if (frame.buildDuration.inMicroseconds > _frameBudgetMicros) {
        _slowUiFrames++;
      }
      if (frame.rasterDuration.inMicroseconds > _frameBudgetMicros) {
        _slowRasterFrames++;
      }
    }
  }

  void _resetResourceFrameCounts() {
    _resourceFrames = 0;
    _slowUiFrames = 0;
    _slowRasterFrames = 0;
  }

  void _stopResourceMonitoring() {
    _performanceRefreshTimer?.cancel();
    _performanceRefreshTimer = null;
    if (_collectingResourceFrames) {
      SchedulerBinding.instance.removeTimingsCallback(_recordResourceFrames);
      _collectingResourceFrames = false;
      _resetResourceFrameCounts();
    }
  }

  void _configureDiscordServices(DiscordStorageService discord) {
    _metadataReadErrors.clear();
    _favoriteRefreshTask = null;
    final previousBackup = _galleryBackupService;
    if (previousBackup != null) {
      unawaited(previousBackup.stopWatching());
    }
    _discord = discord;
    _librarySummaryLoading = false;
    _librarySummaryReadingLocal = false;
    if (discord is DiscordRestStorageService) {
      discord.setTransferMessages(() => _messages);
    }
    _updateTransferConcurrencyLimits();
    _trashService = null;
    ++_remoteSerialCatalogVersion;
    _clearSearchCatalog();
    _pendingRemoteSerialHashes.clear();
    _remoteSerialCatalog = const {};
    _remoteSerialCatalogTask = null;
    _remoteSerialCatalogLoaded = false;
    final uploads = UploadService(
      discord,
      _fileRepository,
      _cacheManager,
      previews: _mediaPreviewGenerator,
      debugLog: _debugLog,
      concurrency: _uploadConcurrency,
      messages: () => _messages,
      generateVideoPreviews480p: _settings.generateVideoPreviews480p,
      transferManager: _transferManager,
      folderSerials: _folderSerialRepository,
    );
    _uploadService = uploads;
    _downloadService = DownloadService(
      discord,
      _fileRepository,
      _cacheManager,
      isCurrent: () => identical(_discord, discord) && !_notificationDisposed,
      debugLog: _debugLog,
      concurrency: _downloadConcurrency,
    );
    _galleryBackupService = GalleryBackupService(
      scanner: MediaScannerService(_mediaStoreService, _backupQueueRepository),
      queueService: BackupQueueService(
        queue: _backupQueueRepository,
        mediaStore: _mediaStoreService,
        uploads: uploads,
        notifications: _notificationService,
        maxConcurrentUploads: performanceProfile.maxConcurrentUploads,
        deviceIdentity: _deviceIdentity,
        messages: () => _messages,
      ),
      queueRepository: _backupQueueRepository,
      mediaStore: _mediaStoreService,
      messages: () => _messages,
    );
  }

  Future<void> _runGalleryBackup({required bool requestPermission}) async {
    if (readOnlyPhoneVerification) return;
    final backup = _settings.galleryBackup;
    if (!backup.enabled || backup.paused || !backup.hasMediaTypes) {
      return;
    }
    if (requestPermission) {
      final granted = await _permissionService.requestGallery(
        photos: backup.backupPhotos,
        videos: backup.backupVideos,
      );
      if (!granted) {
        throw StateError(_messages.galleryAccessDenied);
      }
      if (backup.progressNotifications) {
        await _permissionService.requestNotifications();
      }
    }
    if (_backupRunning) {
      return;
    }
    if (_offline) {
      _backupRunState = BackupRunState.waitingForNetwork;
      _backupMessage = _messages.waitingNetwork;
      notifyListeners();
      return;
    }
    final cancelToken = CancelToken();
    final completion = Completer<void>();
    _galleryBackupCancelToken = cancelToken;
    _galleryBackupCompletion = completion;
    _backupRunning = true;
    _backupError = '';
    _backupProgress = 0;
    _backupPosition = 0;
    _backupTotal = 0;
    _clearActiveBackupItems();
    notifyListeners();
    try {
      if (requestPermission) await _backupQueueRepository.retryExhausted();
      final result = await _requireGalleryBackupService().run(
        backup,
        cancelToken: cancelToken,
        onQueueChanged: () async {
          final summary = await _backupQueueRepository.summary();
          if (cancelToken.isCancelled) return;
          _backupSummary = summary;
          _backupQueueRevision++;
          notifyListeners();
        },
        onItemProgress: (item, position, total) {
          if (cancelToken.isCancelled) return;
          if (position > _backupPosition) _backupPosition = position;
          _backupTotal = total;
          if (item.status == BackupQueueStatus.uploading) {
            _backupActiveItems[item.id] = item;
            _activeBackupSnapshot = null;
          } else {
            if (_backupActiveItems.remove(item.id) != null) {
              _activeBackupSnapshot = null;
            }
          }
          _backupMessage = _backupActiveItems.isEmpty
              ? ''
              : _backupActiveItems.values.last.fileName;
          notifyListeners();
        },
        onProgress: (state, progress, message) {
          if (cancelToken.isCancelled) return;
          _backupRunState = state;
          _backupProgress = progress.clamp(0, 1).toDouble();
          if (state != BackupRunState.uploading) _backupMessage = message;
          notifyListeners();
        },
      );
      if (cancelToken.isCancelled) return;
      _settings = _settings.copyWith(
        galleryBackup: _settings.galleryBackup.copyWith(
          lastScanAt: result.settings.lastScanAt,
        ),
      );
      await _settingsRepository.save(_settings);
      if (cancelToken.isCancelled) return;
      _backupRunState = result.process.state;
      _backupSummary = await _backupQueueRepository.summary();
      if (result.process.state == BackupRunState.idle ||
          result.process.state == BackupRunState.error) {
        if (!cancelToken.isCancelled &&
            result.process.folderIds.isNotEmpty &&
            _backupSummary.pending == 0) {
          await _uploadService?.archiveBackupFolders(result.process.folderIds);
        }
      }
      _backupMessage = '';
    } catch (error) {
      if (!cancelToken.isCancelled) {
        if (!await _canReachInternet()) {
          _offline = true;
          _backupRunState = BackupRunState.waitingForNetwork;
          _backupMessage = _messages.waitingNetwork;
          await _notificationService.cancel(BackupQueueService.notificationId);
        } else {
          _backupRunState = BackupRunState.error;
          _backupError = _messageFrom(error);
          if (requestPermission) rethrow;
        }
      }
    } finally {
      if (identical(_galleryBackupCancelToken, cancelToken)) {
        _galleryBackupCancelToken = null;
        _galleryBackupCompletion = null;
      }
      _clearActiveBackupItems();
      _backupRunning = false;
      _backupProgress = 0;
      notifyListeners();
      completion.complete();
    }
  }

  Future<void> _updateGalleryWatcher() async {
    if (readOnlyPhoneVerification) return;
    final service = _galleryBackupService;
    if (service == null) {
      return;
    }
    try {
      await service.stopWatching();
    } catch (_) {
      // The watcher may not have been started yet.
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final backup = _settings.galleryBackup;
    if (backup.enabled &&
        !backup.paused &&
        backup.hasMediaTypes &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
      try {
        await service.startWatching(
          () => _runGalleryBackup(requestPermission: false),
        );
      } catch (_) {
        // Permissions are requested only from an explicit user action.
      }
    }
  }

  void _updateTransferNotification(TransferTask task) {
    if (task.direction != TransferDirection.upload &&
        task.direction != TransferDirection.download) {
      return;
    }
    final ongoing =
        task.status == TransferStatus.queued ||
        task.status == TransferStatus.active;
    if (ongoing) {
      _notificationSessionTaskIds.add(task.id);
    } else if (!_notificationSessionTaskIds.contains(task.id)) {
      return;
    }
    _scheduleTransferNotificationSync();
  }

  void _scheduleTransferNotificationSync() {
    if (_notificationDisposed) return;
    _notificationSyncPending = true;
    _transferNotificationTimer ??= Timer(const Duration(milliseconds: 500), () {
      _notificationSyncPending = false;
      _transferNotificationQueue = _transferNotificationQueue
          .then((_) => _syncTransferNotification())
          .catchError((_) {})
          .whenComplete(() {
            _transferNotificationTimer = null;
            if (_notificationSyncPending) _scheduleTransferNotificationSync();
          });
    });
  }

  Future<void> _syncTransferNotification() async {
    if (_transferNotificationSuppressedByTimeout) {
      await _stopTransferNotification();
      return;
    }
    if (!_settings.transferNotificationsEnabled) {
      await _stopTransferNotification();
      return;
    }

    final sessionTasks = _transfers
        .where((task) => _notificationSessionTaskIds.contains(task.id))
        .toList(growable: false);
    final summary = TransferNotificationSummary.fromSession(sessionTasks);
    if (!summary.active) {
      await _stopTransferNotification();
      return;
    }

    if (!await _ensureTransferNotificationPermission()) {
      _settings = _settings.copyWith(transferNotificationsEnabled: false);
      await _settingsRepository.save(_settings);
      notifyListeners();
      await _stopTransferNotification();
      return;
    }

    final step = summary.percent;
    final indeterminate = summary.indeterminate;
    final ongoing = sessionTasks
        .where(
          (task) =>
              task.status == TransferStatus.active ||
              task.status == TransferStatus.queued,
        )
        .toList();
    final current = ongoing.firstWhere(
      (task) => task.status == TransferStatus.active,
      orElse: () => ongoing.first,
    );
    final body =
        '${indeterminate ? '' : '$step% · '}${current.title} · ${current.message}';
    if (_transferNotificationVisible &&
        _notificationProgressStep == step &&
        _transferNotificationIndeterminate == indeterminate &&
        _notificationBody == body) {
      return;
    }

    final shown = await _transferNotificationService.show(
      title: _messages.transferNotificationInProgress,
      body: body,
      progress: summary.progress,
      indeterminate: indeterminate,
    );
    _transferNotificationVisible = shown;
    _notificationBody = shown ? body : null;
    _notificationProgressStep = shown ? step : null;
    _transferNotificationIndeterminate = shown ? indeterminate : null;
  }

  Future<void> _stopTransferNotification() async {
    _notificationBody = null;
    _notificationSessionTaskIds.clear();
    _notificationProgressStep = null;
    _transferNotificationIndeterminate = null;
    _transferNotificationVisible = false;
    await _transferNotificationService.stop();
  }

  Future<bool> _ensureTransferNotificationPermission({bool force = false}) {
    if (!Platform.isAndroid) {
      return Future<bool>.value(false);
    }
    if (force) {
      _notificationPermissionFuture = null;
    }
    final running = _notificationPermissionFuture;
    if (running != null) {
      return running;
    }
    final future = _permissionService.requestNotifications().catchError(
      (_) => false,
    );
    _notificationPermissionFuture = future;
    return future;
  }

  bool _sameStringList(List<String> first, List<String> second) {
    if (first.length != second.length) {
      return false;
    }
    final values = first.toSet();
    return values.length == second.toSet().length && values.containsAll(second);
  }

  void _ensureConfiguredForNetwork() {
    if (!_settings.isConfigured || _demoMode) {
      throw StateError(_messages.discordUploadRequiresConfiguration);
    }
  }

  bool _isCancel(Object error) {
    return error is DioException && error.type == DioExceptionType.cancel;
  }

  bool _isForegroundTimeoutCancellation(Object error) {
    return error is DioException &&
        error.type == DioExceptionType.cancel &&
        error.error is _ForegroundTimeoutCancellation;
  }

  String _duplicateFileName(String name) {
    final cleaned = PathRules.cleanFileName(name);
    final dot = cleaned.lastIndexOf('.');
    final hasExtension = dot > 0 && dot < cleaned.length - 1;
    final base = hasExtension ? cleaned.substring(0, dot) : cleaned;
    final extension = hasExtension ? cleaned.substring(dot) : '';
    return PathRules.cleanFileName(
      _messages.duplicateFileName(base, extension),
    );
  }

  String _messageFrom(Object error) {
    if (error is TimeoutException && error.message != null) {
      return error.message == 'Upload queue wait expired.'
          ? _messages.uploadStalled
          : error.message!;
    }
    if (error is LocalizableFailure && error.failure != null) {
      return localizedError(error, _messages);
    }
    if (error is MetadataCodecException) {
      return switch (error.error) {
        MetadataError.keyUnavailable => _messages.metadataKeyUnavailable,
        MetadataError.keyMismatch => _messages.metadataKeyMismatch,
        MetadataError.authenticationFailed =>
          _messages.metadataAuthenticationFailed,
        _ => _messages.metadataReadFailed(error.error.name),
      };
    }
    if (error is DiscordRestException) {
      return error.message;
    }
    if (error is StateError) {
      return error.message;
    }
    if (error is FileSystemException) {
      return error.message;
    }
    return error.toString();
  }

  AppLocalizations get _messages => appMessages(_settings.language);

  String _normalizeLanguage(String value) {
    if (value == 'system') return value;
    final locale = preferredAppLocale(value);
    return locale == null ? _settings.language : appLanguagePreference(locale);
  }

  String _normalizeThemeMode(String value) {
    return switch (value) {
      'light' || 'dark' || 'system' => value,
      _ => _settings.themeMode,
    };
  }

  Future<void> _clearSessionCache() async {
    try {
      await _cacheManager.clearManagedCache();
      await _cacheManager.clearThumbnailCache();
    } catch (_) {
      // Session cache is disposable; failed cleanup will be retried next launch.
    }
  }

  Future<void> _updateConnectivity({
    bool refreshWhenBackOnline = false,
    bool skipRefreshWhenBackOnline = false,
  }) async {
    final wasOffline = _offline;
    final connectivity = await Connectivity().checkConnectivity();
    final hasNetwork = connectivity.any(
      (result) => result != ConnectivityResult.none,
    );
    final online = hasNetwork && await _canReachInternet();
    _offline = !online;
    _resourceBudget.setOnline(online);
    if (_offline && _settings.galleryBackup.enabled) {
      _galleryBackupCancelToken?.cancel();
      _backupRunState = BackupRunState.waitingForNetwork;
      _backupMessage = _messages.waitingNetwork;
      unawaited(_notificationService.cancel(BackupQueueService.notificationId));
    } else if (wasOffline &&
        !_offline &&
        _backupRunState == BackupRunState.waitingForNetwork) {
      _backupRunState = BackupRunState.idle;
      final currentRun = _galleryBackupCompletion?.future;
      unawaited(() async {
        if (currentRun != null) await currentRun;
        if (!_offline &&
            _settings.isConfigured &&
            _settings.galleryBackup.enabled &&
            !_settings.galleryBackup.paused) {
          await _runGalleryBackup(requestPermission: false);
        }
      }());
    }
    if (wasOffline != _offline) {
      notifyListeners();
    }
    if (refreshWhenBackOnline &&
        !skipRefreshWhenBackOnline &&
        wasOffline &&
        !_offline &&
        _settings.isConfigured &&
        !_demoMode) {
      unawaited(_resumePendingDeletions());
      if (_startupIndexTask == null) {
        _runStartupIndexWork(_verifyStartupSerials());
      }
    }
  }

  Future<bool> _canReachInternet() async {
    try {
      final result = await InternetAddress.lookup(
        'discord.com',
      ).timeout(const Duration(seconds: 3));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  void didHaveMemoryPressure() {
    if (!Platform.isAndroid) _handleResourcePressure();
  }

  void _handleResourcePressure() {
    if (_notificationDisposed) return;
    UploadMemorySampler.shared.onMemoryPressure();
    _resourceBudget.onMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _stopResourceMonitoring();
    if (initialized) startResourceMonitoring();
    if (state == AppLifecycleState.paused) _checkSerialsOnResume = true;
    if (state == AppLifecycleState.resumed) {
      if (_checkSerialsOnResume) {
        _checkSerialsOnResume = false;
        if (initialized &&
            _settings.isConfigured &&
            !_demoMode &&
            _startupIndexTask == null &&
            _startupMetadataScanTask == null) {
          _runStartupIndexWork(
            DiscordRateLimiter.withPriority(
              DiscordRequestPriority.hydration,
              _verifyStartupSerials,
            ),
          );
        }
      }
      _resumeTransferNotificationAfterTimeout();
      unawaited(_startPresenceIfVisible());
      unawaited(_updateGalleryWatcher());
      unawaited(_resumePendingDeletions());
      if (_settings.galleryBackup.enabled &&
          !_settings.galleryBackup.paused &&
          _settings.galleryBackup.hasMediaTypes) {
        unawaited(_runGalleryBackup(requestPermission: false));
      }
      return;
    }
    unawaited(_presenceService.stop());
    unawaited(_galleryBackupService?.stopWatching());
  }

  int _compareFiles(OrganessoniumFile a, OrganessoniumFile b) {
    if (a.isFolder != b.isFolder) {
      return a.isFolder ? -1 : 1;
    }
    return switch (_sortField) {
      FileSortField.name => a.name.toLowerCase().compareTo(
        b.name.toLowerCase(),
      ),
      FileSortField.date => b.uploadedAt.compareTo(a.uploadedAt),
      FileSortField.size => b.sizeBytes.compareTo(a.sizeBytes),
      FileSortField.type => a.extension.compareTo(b.extension),
    };
  }

  @override
  void notifyListeners() {
    if (_notificationDisposed) return;
    PreviewDiagnostics.instance.stateNotification();
    super.notifyListeners();
  }

  @override
  void dispose() {
    _notificationDisposed = true;
    unawaited(_closeVideoPreviews());
    _transferNotificationTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_connectivitySubscription?.cancel());
    _stopResourceMonitoring();
    if (Platform.isAndroid) {
      _runtimeMemoryService.setMemoryPressureListener(null);
    }
    _resourceBudget.dispose();
    unawaited(_galleryBackupService?.stopWatching());
    unawaited(_previewCoordinator.dispose());
    PreviewDiagnostics.instance.stop();
    _presenceService.dispose();
    _transferNotificationService.dispose();
    _serverLoadMessageNotifier.dispose();
    _indexAuditProgress.dispose();
    _searchCatalogRevision.dispose();
    super.dispose();
  }
}

class UploadBatchException implements Exception {
  const UploadBatchException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _ForegroundTimeoutCancellation implements TransferInterruption {
  const _ForegroundTimeoutCancellation(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

class _UploadBatchFailure {
  const _UploadBatchFailure({required this.error, required this.stackTrace});

  final Object error;
  final StackTrace stackTrace;
}

typedef _FolderMetadataRead = ({
  List<OrganessoniumFile> entries,
  Set<String> unreadableIds,
  Object? error,
});

class _DownloadItem {
  const _DownloadItem({required this.file, required this.relativeDirectory});

  final OrganessoniumFile file;
  final String relativeDirectory;
}
