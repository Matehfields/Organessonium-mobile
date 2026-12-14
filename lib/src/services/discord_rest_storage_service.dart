import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/discord_limits.dart';
import '../config/phone_verification.dart';
import '../l10n/app_locale.dart';
import '../l10n/app_strings.dart';
import '../models/app_failure.dart';
import '../models/app_settings.dart';
import '../models/chunk_reference.dart';
import '../features/library/domain/library_storage_summary.dart';
import '../models/discord_dtos.dart';
import '../models/encryption_metadata.dart';
import '../models/folder_index.dart';
import '../models/folder_serial.dart';
import '../models/metadata_entry.dart';
import '../models/organessonium_file.dart';
import '../models/trash_metadata.dart';
import '../models/persistent_transfer_state.dart';
import '../models/serial_message_envelope.dart';
import '../models/storage_layout.dart';
import '../models/shared_storage_record.dart';
import '../models/content_checksums.dart';
import 'content_checksum_service.dart';
import '../storage/shared_storage_local_store.dart';
import '../repositories/transfer_state_repository.dart';
import '../models/video_stream_source.dart';
import '../storage/secure_encryption_key_store.dart';
import '../utils/camera_raw.dart';
import '../utils/path_rules.dart';
import 'crypto/custom_encryption_key_manager.dart';
import 'crypto/encryption_service.dart';
import 'crypto/metadata_codec.dart';
import 'crypto/metadata_key_provider.dart';
import 'crypto/serial_metadata_transport.dart';
import 'discord_storage_service.dart';
import 'discord_rate_limiter.dart';
import 'debug_log_service.dart';
import 'download_diagnostics.dart';
import 'folder_serial_codec.dart';
import 'maintenance_metadata_snapshot.dart';
import 'metadata_service.dart';
import 'performance_manager.dart';
import 'preview_diagnostics.dart';
import 'transfer_recorder.dart';
import 'transfer_concurrency_gate.dart';
import 'runtime_memory_service.dart';
import 'upload_preparation_gate.dart';
import 'upload_diagnostics.dart';
import 'video_network_priority.dart';
import 'payload_message_cache.dart';
import 'transfer_manager.dart';

part 'discord_rest_multi_attachment.dart';
part 'discord_rest_shared_storage.dart';
part 'discord_rest_shared_upload.dart';
part 'discord_rest_upload_batcher.dart';
part 'discord_rest_small_uploads.dart';
part 'discord_rest_maintenance.dart';
part 'discord_rest_download.dart';
part 'discord_rest_trash_mutations.dart';
part 'discord_rest_folder_creation.dart';
part 'discord_rest_serial_publication.dart';
part 'discord_rest_folder_routing.dart';

typedef ActiveCustomEncryptionKeyIdProvider = Future<String?> Function();

enum _DiscordRetryReason { rateLimit, timeout, transientFailure }

enum _FolderIndexStorageFormat { mappingMessages, legacyManifest }

typedef _NamesJournalRead = ({
  BigInt frontier,
  DateTime completedAt,
  List<SharedStorageRecord> records,
});

typedef _DiscordRetryWait =
    void Function(_DiscordRetryReason reason, Duration delay);

class DiscordRestStorageService
    implements
        DiscordStorageService,
        VideoStreamingStorage,
        SharedStorageTransport,
        DiscordMaintenanceStorage {
  static final CustomEncryptionKeyManager _defaultCustomKeyManager =
      CustomEncryptionKeyManager(keyStore: SecureEncryptionKeyStore());
  static final EncryptionService _defaultEncryptionService = EncryptionService(
    keyResolver: HkdfEncryptionKeyResolver(
      customMasterKeyProvider: CustomEncryptionKeyManagerMasterKeyProvider(
        _defaultCustomKeyManager,
      ),
    ),
  );

  DiscordRestStorageService(
    this.settings, {
    EncryptionService? encryptionService,
    ActiveCustomEncryptionKeyIdProvider? activeCustomEncryptionKeyIdProvider,
    MetadataCodec? metadataCodec,
    Dio? dio,
    Dio? cdnDio,
    SharedStorageLocalStore? sharedStorageLocalStore,
    UploadMemorySampler? uploadMemory,
  }) : _uploadMemory = uploadMemory ?? UploadMemorySampler.shared,
       _encryptionService = encryptionService ?? _defaultEncryptionService,
       _activeCustomEncryptionKeyIdProvider =
           activeCustomEncryptionKeyIdProvider ??
           _defaultCustomKeyManager.activeKeyId,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               baseUrl: 'https://discord.com/api/v10/',
               headers: {
                 'Authorization': 'Bot ${settings.botToken.trim()}',
                 'User-Agent': 'Organessonium-Flutter/0.1',
               },
               connectTimeout: const Duration(seconds: 30),
               receiveTimeout: const Duration(minutes: 3),
               sendTimeout: const Duration(minutes: 3),
             ),
           ),
       _cdnDio =
           cdnDio ??
           Dio(
             BaseOptions(
               headers: {'User-Agent': 'Organessonium-Flutter/0.1'},
               connectTimeout: const Duration(seconds: 30),
               receiveTimeout: const Duration(minutes: 3),
               sendTimeout: const Duration(minutes: 3),
             ),
           ) {
    _metadataService = MetadataService(
      codec:
          metadataCodec ??
          createMetadataCodec(
            writeKeyMode: () => settings.fileEncryptionMode,
            customKeyManager: _defaultCustomKeyManager,
          ),
    );
    _serialTransport = SerialMetadataTransport(_metadataService.codec);
    _shared = _SharedStorage(
      this,
      sharedStorageLocalStore ?? SqliteSharedStorageLocalStore(),
    );
    DownloadDiagnostics.instrument(_dio);
    DownloadDiagnostics.instrument(_cdnDio);
    _cdnDio.interceptors.insert(
      0,
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final target = options.uri;
          if (target.scheme != 'https' ||
              target.port != 443 ||
              target.authority.contains('@') ||
              !const {
                'cdn.discordapp.com',
                'media.discordapp.net',
                'cdn.discord.com',
              }.contains(target.host)) {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.badCertificate,
              ),
            );
            return;
          }
          options.headers.removeWhere(
            (name, _) => name.toLowerCase() == 'authorization',
          );
          options.followRedirects = false;
          options.maxRedirects = 0;
          options.validateStatus = (status) =>
              status != null && status >= 200 && status < 300;
          handler.next(options);
        },
      ),
    );
    if (readOnlyPhoneVerification && !phoneUploadVerification) {
      _dio.interceptors.insert(
        0,
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.method == 'GET' || options.method == 'HEAD') {
              handler.next(options);
            } else {
              handler.reject(
                DioException(
                  requestOptions: options,
                  type: DioExceptionType.cancel,
                  message: 'Write disabled in phone verification.',
                ),
              );
            }
          },
        ),
      );
    }
    if (!_dio.interceptors.any((item) => item is DiscordRateLimiter)) {
      _dio.interceptors.add(DiscordRateLimiter(settings.botToken));
    }
  }

  final AppSettings settings;
  final Dio _dio;
  final Dio _cdnDio;
  final UploadMemorySampler _uploadMemory;
  PerformanceProfile? _resourceBudget;
  AppLocalizations Function()? _transferMessages;
  final EncryptionService _encryptionService;
  final ActiveCustomEncryptionKeyIdProvider?
  _activeCustomEncryptionKeyIdProvider;

  late final MetadataService _metadataService;
  late final SerialMetadataTransport _serialTransport;
  late final _SharedStorage _shared;
  final _payloadMessages = PayloadMessageCache();
  final _thumbnailCryptoGate = TransferConcurrencyGate(maxConcurrent: 2);
  late final _payloadLookupGate = TransferConcurrencyGate(
    maxConcurrent: settings.downloadThreads.clamp(1, 16),
  );
  late final _downloadPayloadGate = TransferConcurrencyGate(
    maxConcurrent: settings.downloadThreads.clamp(1, 16),
  );
  static const _downloadCryptoSlots = 2;
  final _downloadCryptoGate = TransferConcurrencyGate(
    maxConcurrent: _downloadCryptoSlots,
  );
  late final _downloadStagingGate = TransferConcurrencyGate(
    maxConcurrent: settings.downloadThreads.clamp(1, 16) + _downloadCryptoSlots,
  );
  late final _uploadPayloadSlots = TransferConcurrencyGate(
    maxConcurrent: settings.maxParallelUploads.clamp(1, 16),
  );

  /// Sets ceilings for later requests without replacing the Discord session.
  void setResourceBudget(PerformanceProfile profile) {
    _resourceBudget = profile;
    _payloadLookupGate.setMaxConcurrent(profile.maxConcurrentDownloads);
    _downloadPayloadGate.setMaxConcurrent(profile.maxConcurrentDownloadParts);
    _downloadStagingGate.setMaxConcurrent(
      profile.maxConcurrentDownloadParts + _downloadCryptoSlots,
    );
    _uploadPayloadSlots.setMaxConcurrent(profile.maxConcurrentUploadParts);
  }

  /// Supplies current human-readable transfer stages at the application boundary.
  void setTransferMessages(AppLocalizations Function() messages) {
    _transferMessages = messages;
  }

  final DebugLogService _debugLog = DebugLogService.instance;
  FolderIndexManifest? _folderIndex;
  Map<String, Map<String, dynamic>> _folderIndexDocuments = {};
  _FolderIndexStorageFormat? _folderIndexStorageFormat;
  String? _legacyFolderIndexMessageId;
  String? _legacyFolderIndexHash;
  Future<FolderIndexManifest>? _folderIndexTask;
  Future<FolderIndexManifest>? _folderIndexInitializationTask;
  _NamesJournalRead? _namesJournalRead;
  Future<void> _folderIndexWriteQueue = Future<void>.value();
  Future<void> _serialSyncQueue = Future<void>.value();
  Future<void>? _janitorTask;
  Future<void>? _trashRecoveryTask;
  late final String _trashMoveScope = _computeTrashMoveScope();
  DateTime _rateLimitUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Random _random = Random.secure();
  int _attachmentBatchLimit = DiscordLimits.attachmentsPerMessage;
  @override
  Set<String> get pendingStorageCleanupFileIds =>
      Set.unmodifiable(_shared.pendingCleanupFileIds);

  @override
  Future<T> withUploadProducer<T>(
    Future<T> Function() action, {
    CancelToken? cancelToken,
  }) => _shared.withProducer(action, cancelToken: cancelToken);

  Future<T> keepUploadThreadsOpen<T>(
    Future<T> Function() action, {
    CancelToken? cancelToken,
  }) => _shared.keepUploadThreadsOpen(action, cancelToken: cancelToken);

  /// Let interactive metadata writes take precedence over deferred cleanup.
  Future<T> prioritizeRegistryMutation<T>(Future<T> Function() action) {
    _janitorJournalRead?.cancel('Metadata operation takes priority over audit');
    return _shared.keepUploadThreadsOpen(action);
  }

  CancelToken? _janitorJournalRead;

  @override
  Future<void> recoverSharedStorage(
    List<PersistentTransferState> transfers,
  ) async {
    final pendingShared = transfers.any(
      (item) =>
          !item.isTerminal &&
          (item.payloadLayoutVersion == 3 || item.storage?.isShared == true),
    );
    if (!pendingShared) {
      const prefixes = [
        'allocation_',
        'batch_',
        'creation_',
        'claim_',
        'cleanup_',
        'read_',
      ];
      for (final prefix in prefixes) {
        if ((await _shared.local.intents(
          _shared.account,
          prefix: prefix,
        )).isNotEmpty) {
          return _shared.recover(transfers);
        }
      }
      return;
    }
    await _shared.recover(transfers);
  }

  @override
  Future<void> cancelSharedTransfer(PersistentTransferState transfer) =>
      _shared.cancelTransfer(transfer);

  MaintenanceIndexAudit? get latestIndexAudit => _latestIndexAudit;
  MaintenanceIndexAudit? _latestIndexAudit;

  @override
  Future<void> runJanitor({
    required List<PersistentTransferState> transfers,
    required bool Function() shouldYield,
    bool Function()? shouldDeferRepairs,
    MaintenanceMetadataSnapshot? metadataSnapshot,
  }) {
    final running = _janitorTask;
    if (running != null) return running;
    late final Future<void> task;
    task =
        _runJanitor(
          transfers,
          shouldYield,
          metadataSnapshot,
          shouldDeferRepairs,
        ).whenComplete(() {
          if (identical(_janitorTask, task)) _janitorTask = null;
        });
    return _janitorTask = task;
  }

  @override
  Future<VideoStreamSource> openVideoStream({
    required OrganessoniumFile file,
    required bool lowQuality,
    CancelToken? cancelToken,
  }) async {
    final read = await _shared.beginRead(file, 'preview:${newStorageId()}');
    try {
      final source = await _openVideoStream(
        file: file,
        lowQuality: lowQuality,
        cancelToken: cancelToken,
      );
      source.releaseRead = read?.close;
      return source;
    } catch (_) {
      await read?.close();
      rethrow;
    }
  }

  Future<VideoStreamSource> _openVideoStream({
    required OrganessoniumFile file,
    required bool lowQuality,
    CancelToken? cancelToken,
  }) async {
    final usePreview = lowQuality && file.hasVideoPreview;
    final refs = usePreview ? file.videoPreviewChunkRefs : file.chunkRefs;
    final ids = usePreview
        ? (file.videoPreviewChunkMessageIds.isNotEmpty
              ? file.videoPreviewChunkMessageIds
              : [file.videoPreviewMessageId])
        : file.chunkMessageIds;
    final count = refs?.length ?? ids.length;
    if (!usePreview) {
      file.checksums?.validate(file.sizeBytes, chunkCount: count);
    }
    if (refs != null) {
      ChunkReference.validate(
        refs,
        legacyMessages: usePreview
            ? file.videoPreviewChunkMessageIds
            : file.chunkMessageIds,
      );
    }
    if (file.threadId.isEmpty ||
        count == 0 ||
        (refs == null && ids.toSet().length != ids.length) ||
        (!usePreview && file.chunkCount > 0 && file.chunkCount != count)) {
      throw const FormatException(
        'Video metadata has an incomplete chunk index.',
      );
    }
    final encrypted = !file.encryption.isLegacy;
    final chunks = List<VideoStreamChunk?>.filled(count, null);
    final referenced = refs == null
        ? null
        : await _resolveChunkRefs(
            file.threadId,
            refs,
            cancelToken: cancelToken,
          );
    var next = 0;
    DiscordAttachmentDto? firstAttachment;
    Future<void> worker() async {
      while (next < count) {
        _throwIfCancelled(cancelToken);
        final i = next++;
        late final DiscordAttachmentDto a;
        if (referenced != null) {
          final part = referenced[i];
          a = DiscordAttachmentDto(
            id: part.attachmentId,
            fileName: part.name,
            url: part.url,
            proxyUrl: part.proxyUrl,
            size: part.size,
          );
        } else {
          final message = await _getMessage(
            file.threadId,
            ids[i],
            cancelToken: cancelToken,
          );
          if (message.attachments.length != 1) {
            throw const FormatException(
              'Video chunk has ambiguous or missing attachments.',
            );
          }
          a = message.attachments.single;
        }
        if (i == 0) firstAttachment = a;
        final length =
            a.size - (encrypted ? EncryptionService.minimumEnvelopeLength : 0);
        if (length <= 0 || a.url.isEmpty) {
          throw const FormatException(
            'Video attachment has an invalid size or URL.',
          );
        }
        if (!usePreview &&
            file.checksums != null &&
            length != file.checksums!.chunkLength(i, file.sizeBytes)) {
          throw const FormatException(
            'Video checksum chunk sizes do not match metadata.',
          );
        }
        chunks[i] = VideoStreamChunk(
          messageId: referenced == null ? ids[i] : referenced[i].messageId,
          attachmentId: refs == null ? '' : a.id,
          name: a.fileName,
          url: a.url,
          attachmentBytes: a.size,
          plaintextBytes: length,
          sha256: usePreview ? null : file.checksums?.chunks[i],
        );
      }
    }

    await Future.wait(
      List.generate(
        min(count, settings.previewLoadConcurrency.clamp(1, 8)),
        (_) => worker(),
      ),
    );
    _throwIfCancelled(cancelToken);
    final result = chunks.cast<VideoStreamChunk>();
    final length = result.fold<int>(0, (n, c) => n + c.plaintextBytes);
    if (!usePreview && (file.sizeBytes <= 0 || length != file.sizeBytes)) {
      throw const FormatException(
        'Video chunk sizes do not match the original metadata.',
      );
    }
    if (usePreview &&
        file.videoPreviewSizeBytes > 0 &&
        length != file.videoPreviewSizeBytes) {
      throw const FormatException(
        'Video preview sizes do not match the metadata.',
      );
    }
    final first = result.first;
    final needsKeyProbe =
        encrypted &&
        (await _encryptionService.historicalReadKeyIds(
          file.encryption,
        )).isNotEmpty;
    final firstChunk = needsKeyProbe
        ? await _downloadAttachmentBytes(
            first.url,
            fallbackUrl: firstAttachment?.proxyUrl ?? '',
            expectedBytes: first.attachmentBytes,
            byteLimit: discordMaxChunkSizeBytes,
            cancelToken: cancelToken,
            renewAttachment: firstAttachment?.id.isNotEmpty == true
                ? () => _renewPayloadAttachment(
                    file.threadId,
                    first.messageId,
                    firstAttachment!.id,
                    first.attachmentBytes,
                    cancelToken,
                  )
                : null,
          )
        : null;
    _throwIfCancelled(cancelToken);
    final key = encrypted
        ? await _encryptionService.resolveVideoStreamingKey(
            fileId: file.id,
            metadata: file.encryption,
            firstChunk: firstChunk,
            role: usePreview
                ? EncryptionPayloadRole.videoPreview
                : EncryptionPayloadRole.original,
            chunkCount: count,
          )
        : null;
    if (cancelToken?.isCancelled == true) {
      key?.fillRange(0, key.length, 0);
      _throwIfCancelled(cancelToken);
    }
    return VideoStreamSource(
      fileId: file.id,
      threadId: file.threadId,
      chunks: result,
      mimeType: usePreview ? 'video/mp4' : file.mimeType,
      role: usePreview ? 3 : 1,
      key: key,
      salt: encrypted
          ? _encryptionService.videoStreamingSalt(file.encryption)
          : null,
    );
  }

  @override
  Future<String> refreshVideoChunk({
    required VideoStreamSource source,
    required int index,
    CancelToken? cancelToken,
  }) async {
    final old = source.chunks[index];
    final message = await _payloadMessageCached(
      source.threadId,
      old.messageId,
      fresh: true,
      cancelToken: cancelToken,
    );
    final matches = message.attachments
        .where(
          (a) =>
              (old.attachmentId.isNotEmpty
                  ? a.id == old.attachmentId
                  : a.fileName == old.name) &&
              a.size == old.attachmentBytes,
        )
        .toList();
    if (matches.length != 1 || matches.single.url.isEmpty) {
      throw const FormatException('Video attachment changed while playing.');
    }
    return matches.single.url;
  }

  Future<AppSettings> discoverStorageSettings({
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
    final manualNamesId = namesChannelId.trim();
    final manualForumId = appsForumId.trim();
    final manualFoldersForumId = foldersForumId.trim();
    final manualSerialId = serialChannelId.trim();
    final manualNamesName = namesChannelName.trim();
    final manualForumName = appsForumName.trim();
    final manualFoldersForumName = foldersForumName.trim();
    final manualSerialName = serialChannelName.trim();

    if (manualNamesId.isNotEmpty ||
        manualForumId.isNotEmpty ||
        manualFoldersForumId.isNotEmpty ||
        manualSerialId.isNotEmpty) {
      if (manualNamesId.isEmpty ||
          manualForumId.isEmpty ||
          manualFoldersForumId.isEmpty ||
          manualSerialId.isEmpty) {
        throw DiscordSetupException(
          'Enter all four IDs: names channel, files forum, folders forum and serial channel.',
          failure: const AppFailure(
            AppFailureCode.discordAllChannelIdsRequired,
          ),
        );
      }
      final names = await _getChannel(manualNamesId);
      final forum = await _getChannel(manualForumId);
      final foldersForum = await _getChannel(manualFoldersForumId);
      final serial = await _getChannel(manualSerialId);
      _validateStorageChannels(names, forum, foldersForum, serial);
      return settings.copyWith(
        namesChannelId: names.id,
        appsForumId: forum.id,
        foldersForumId: foldersForum.id,
        serialChannelId: serial.id,
        guildId: names.guildId.isNotEmpty
            ? names.guildId
            : (forum.guildId.isNotEmpty
                  ? forum.guildId
                  : (foldersForum.guildId.isNotEmpty
                        ? foldersForum.guildId
                        : serial.guildId)),
        namesChannelName: '',
        appsForumName: '',
        foldersForumName: '',
        serialChannelName: '',
        channelLookupMode: 'id',
      );
    }

    if (manualNamesName.isNotEmpty ||
        manualForumName.isNotEmpty ||
        manualFoldersForumName.isNotEmpty ||
        manualSerialName.isNotEmpty) {
      return _discoverStorageSettingsByNames(
        manualNamesName,
        manualForumName,
        manualFoldersForumName,
        manualSerialName,
      );
    }

    final guilds = await _getCurrentGuilds();
    if (guilds.isEmpty) {
      throw DiscordSetupException(
        'The bot is not in any server.',
        failure: const AppFailure(AppFailureCode.discordBotHasNoServer),
      );
    }

    final matches = <_StorageChannelMatch>[];
    for (final guild in guilds) {
      final channels = await _getGuildChannels(guild.id);
      final names = _findStorageChannel(
        channels,
        expectedName: 'names',
        validTypes: const {0, 5},
      );
      final forum = _findStorageChannel(
        channels,
        expectedName: 'files',
        validTypes: const {15, 16},
      );
      final foldersForum = _findStorageChannel(
        channels,
        expectedName: 'folders',
        validTypes: const {15, 16},
      );
      final serial = _findStorageChannel(
        channels,
        expectedName: 'serial',
        validTypes: const {0, 5},
      );
      if (names != null &&
          forum != null &&
          foldersForum != null &&
          serial != null) {
        matches.add(
          _StorageChannelMatch(guild.id, names, forum, foldersForum, serial),
        );
      }
    }

    if (matches.length == 1) {
      final match = matches.single;
      return settings.copyWith(
        guildId: match.guildId,
        namesChannelId: match.names.id,
        appsForumId: match.forum.id,
        foldersForumId: match.foldersForum.id,
        serialChannelId: match.serial.id,
        namesChannelName: match.names.name,
        appsForumName: match.forum.name,
        foldersForumName: match.foldersForum.name,
        serialChannelName: match.serial.name,
        channelLookupMode: 'auto',
      );
    }
    if (matches.length > 1) {
      throw DiscordSetupException(
        'I found names/files/folders/serial channels in more than one server. Enter the IDs manually to avoid configuring the wrong server.',
        failure: const AppFailure(
          AppFailureCode.discordDefaultChannelsAmbiguous,
        ),
      );
    }

    if (!createMissingChannels) {
      throw DiscordChannelsNotFoundException(
        'I could not find the names, files, folders and serial channels.',
        failure: const AppFailure(AppFailureCode.discordDefaultChannelsMissing),
      );
    }
    if (guilds.length != 1) {
      throw DiscordSetupException(
        'The bot is in more than one server. Enter the IDs manually or keep the bot in only one server before creating channels automatically.',
        failure: const AppFailure(AppFailureCode.discordBotServersAmbiguous),
      );
    }

    final guild = guilds.single;
    final channels = await _getGuildChannels(guild.id);
    final existingNames = _findStorageChannel(
      channels,
      expectedName: 'names',
      validTypes: const {0, 5},
    );
    final existingForum = _findStorageChannel(
      channels,
      expectedName: 'files',
      validTypes: const {15, 16},
    );
    final existingFoldersForum = _findStorageChannel(
      channels,
      expectedName: 'folders',
      validTypes: const {15, 16},
    );
    final existingSerial = _findStorageChannel(
      channels,
      expectedName: 'serial',
      validTypes: const {0, 5},
    );
    final names =
        existingNames ?? await _createGuildChannel(guild.id, 'names', 0);
    final forum =
        existingForum ?? await _createGuildChannel(guild.id, 'files', 15);
    final foldersForum =
        existingFoldersForum ??
        await _createGuildChannel(guild.id, 'folders', 15);
    final serial =
        existingSerial ?? await _createGuildChannel(guild.id, 'serial', 0);
    _validateStorageChannels(names, forum, foldersForum, serial);
    return settings.copyWith(
      guildId: guild.id,
      namesChannelId: names.id,
      appsForumId: forum.id,
      foldersForumId: foldersForum.id,
      serialChannelId: serial.id,
      namesChannelName: names.name,
      appsForumName: forum.name,
      foldersForumName: foldersForum.name,
      serialChannelName: serial.name,
      channelLookupMode: 'auto',
    );
  }

  Future<AppSettings> resolveConfiguredSettings() async {
    if (!settings.isConfigured) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordConfigurationIncomplete),
      );
    }

    try {
      final channels = await Future.wait<DiscordChannelDto>([
        _getChannel(settings.namesChannelId.trim()),
        _getChannel(settings.appsForumId.trim()),
        _getChannel(settings.foldersForumId.trim()),
        _getChannel(settings.serialChannelId.trim()),
      ]);
      final names = channels[0];
      final forum = channels[1];
      final foldersForum = channels[2];
      final serial = channels[3];
      _validateStorageChannels(names, forum, foldersForum, serial);
      if (settings.channelLookupMode == 'id') {
        return settings;
      }
      return settings.copyWith(
        namesChannelName: names.name,
        appsForumName: forum.name,
        foldersForumName: foldersForum.name,
        serialChannelName: serial.name,
      );
    } on DiscordRestException catch (error) {
      if (error.statusCode != 404 || !_hasStoredChannelNames) {
        rethrow;
      }
      return _discoverStorageSettingsByNames(
        settings.namesChannelName.trim(),
        settings.appsForumName.trim(),
        settings.foldersForumName.trim(),
        settings.serialChannelName.trim(),
      );
    }
  }

  bool get _hasStoredChannelNames =>
      settings.namesChannelName.trim().isNotEmpty &&
      settings.appsForumName.trim().isNotEmpty &&
      settings.foldersForumName.trim().isNotEmpty &&
      settings.serialChannelName.trim().isNotEmpty &&
      settings.channelLookupMode != 'id';

  Future<AppSettings> _discoverStorageSettingsByNames(
    String namesChannelName,
    String appsForumName,
    String foldersForumName,
    String serialChannelName,
  ) async {
    if (namesChannelName.isEmpty ||
        appsForumName.isEmpty ||
        foldersForumName.isEmpty ||
        serialChannelName.isEmpty) {
      throw DiscordSetupException(
        'Enter all four names: names channel, files forum, folders forum and serial channel.',
        failure: const AppFailure(
          AppFailureCode.discordAllChannelNamesRequired,
        ),
      );
    }

    final guilds = await _getCurrentGuilds();
    if (guilds.isEmpty) {
      throw DiscordSetupException(
        'The bot is not in any server.',
        failure: const AppFailure(AppFailureCode.discordBotHasNoServer),
      );
    }

    final matches = <_StorageChannelMatch>[];
    for (final guild in guilds) {
      final channels = await _getGuildChannels(guild.id);
      final names = _findStorageChannel(
        channels,
        expectedName: namesChannelName,
        validTypes: const {0, 5},
      );
      final forum = _findStorageChannel(
        channels,
        expectedName: appsForumName,
        validTypes: const {15, 16},
      );
      final foldersForum = _findStorageChannel(
        channels,
        expectedName: foldersForumName,
        validTypes: const {15, 16},
      );
      final serial = _findStorageChannel(
        channels,
        expectedName: serialChannelName,
        validTypes: const {0, 5},
      );
      if (names != null &&
          forum != null &&
          foldersForum != null &&
          serial != null) {
        matches.add(
          _StorageChannelMatch(guild.id, names, forum, foldersForum, serial),
        );
      }
    }

    if (matches.length == 1) {
      final match = matches.single;
      _validateStorageChannels(
        match.names,
        match.forum,
        match.foldersForum,
        match.serial,
      );
      return settings.copyWith(
        guildId: match.guildId,
        namesChannelId: match.names.id,
        appsForumId: match.forum.id,
        foldersForumId: match.foldersForum.id,
        serialChannelId: match.serial.id,
        namesChannelName: match.names.name,
        appsForumName: match.forum.name,
        foldersForumName: match.foldersForum.name,
        serialChannelName: match.serial.name,
        channelLookupMode: 'name',
      );
    }

    if (matches.length > 1) {
      throw DiscordSetupException(
        'I found channels with these names in more than one server. Enter the IDs to avoid configuring the wrong server.',
        failure: const AppFailure(AppFailureCode.discordNamedChannelsAmbiguous),
      );
    }

    throw DiscordChannelsNotFoundException(
      'I could not find all four channels with these names in the same bot server.',
      failure: const AppFailure(AppFailureCode.discordNamedChannelsMissing),
    );
  }

  @override
  Future<void> validateSettings(AppSettings settings) async {
    if (!settings.isConfigured) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordConfigurationRequired),
      );
    }
    final names = await _getChannel(settings.namesChannelId.trim());
    final forum = await _getChannel(settings.appsForumId.trim());
    final foldersForum = await _getChannel(settings.foldersForumId.trim());
    final serial = await _getChannel(settings.serialChannelId.trim());
    _validateStorageChannels(names, forum, foldersForum, serial);
  }

  @override
  Future<FolderIndexManifest> ensureFolderIndex() async {
    final cached = _folderIndex;
    if (cached != null) {
      return cached;
    }
    final running = _folderIndexInitializationTask;
    if (running != null) {
      return running;
    }

    late final Future<FolderIndexManifest> task;
    task =
        () async {
          try {
            return await loadFolderIndex();
          } on _FolderIndexNotFoundException {
            final root = await _createFolderIndexThread(
              folderId: organessoniumRootFolderId,
              parentFolderId: organessoniumRootFolderId,
              title: 'root',
            );
            _CreatedForumPost? synchronized;
            final createdMappings = <FolderIndexEntry>[];
            try {
              synchronized = await _createFolderIndexThread(
                folderId: organessoniumSynchronizedRootFolderId,
                parentFolderId: organessoniumRootFolderId,
                title: 'synchronized',
              );
              final rootEntry = await _createFolderIndexMapping(
                FolderIndexEntry(
                  folderId: organessoniumRootFolderId,
                  threadId: root.threadId,
                ),
              );
              createdMappings.add(rootEntry);
              final synchronizedEntry = await _createFolderIndexMapping(
                FolderIndexEntry(
                  folderId: organessoniumSynchronizedRootFolderId,
                  threadId: synchronized.threadId,
                ),
              );
              createdMappings.add(synchronizedEntry);
              final manifest = FolderIndexManifest([
                rootEntry,
                synchronizedEntry,
                const FolderIndexEntry(
                  folderId: favoritesSerialId,
                  threadId: '',
                ),
              ]);
              _validateFolderIndex(manifest);
              _folderIndex = manifest;
              _folderIndexStorageFormat =
                  _FolderIndexStorageFormat.mappingMessages;
              _legacyFolderIndexMessageId = null;
              return manifest;
            } catch (_) {
              for (final mapping in createdMappings) {
                try {
                  await _deleteMessage(
                    settings.namesChannelId.trim(),
                    mapping.namesMessageId,
                  );
                } catch (_) {}
              }
              final synchronizedThread = synchronized;
              if (synchronizedThread != null) {
                try {
                  await _deleteChannel(synchronizedThread.threadId);
                } catch (_) {}
              }
              try {
                await _deleteChannel(root.threadId);
              } catch (_) {}
              rethrow;
            }
          }
        }().whenComplete(() {
          if (identical(_folderIndexInitializationTask, task)) {
            _folderIndexInitializationTask = null;
          }
        });
    _folderIndexInitializationTask = task;
    return task;
  }

  @override
  Future<FolderIndexManifest> loadFolderIndex({bool force = false}) {
    if (!force) {
      final cached = _folderIndex;
      if (cached != null) {
        return Future.value(cached);
      }
      final running = _folderIndexTask;
      if (running != null) {
        return running;
      }
    }

    late final Future<FolderIndexManifest> task;
    task = _readFolderIndex().whenComplete(() {
      if (identical(_folderIndexTask, task)) {
        _folderIndexTask = null;
      }
    });
    _folderIndexTask = task;
    return task;
  }

  /// Reads the current mappings and fails if any index record is unreadable.
  Future<FolderIndexManifest> readCompleteFolderIndex({
    void Function(OrganessoniumFile entry)? onLegacyEntry,
  }) => _queueFolderIndexWrite(
    () => _readFolderIndex(strict: true, onLegacyEntry: onLegacyEntry),
  );

  Future<FolderIndexManifest> _readFolderIndex({
    bool strict = false,
    void Function(OrganessoniumFile entry)? onLegacyEntry,
  }) async {
    final mappings = <String, FolderIndexEntry>{};
    final documents = <String, Map<String, dynamic>>{};
    FolderIndexManifest? legacyManifest;
    String? legacyMessageId;
    String? legacyHash;
    var legacyManifestCount = 0;
    MetadataCodecException? firstReadError;
    final unreadable = <String>{};
    final namesChannel = settings.namesChannelId.trim();
    final journalRecords = <SharedStorageRecord>[];
    var journalReadUsable = true;
    var namesFrontier = BigInt.zero;
    String? before;
    while (true) {
      final messages = await _getMessagePage(
        namesChannel,
        before: before,
        decodeContent: false,
        requireCompletePage: true,
      );
      if (messages.isEmpty) {
        break;
      }
      for (final message in messages) {
        final position = BigInt.tryParse(message.id);
        if (position == null || position <= BigInt.zero) {
          journalReadUsable = false;
        } else if (position > namesFrontier) {
          namesFrontier = position;
        }
        if (!message.authorIsBot) {
          continue;
        }
        Map<String, dynamic>? json;
        try {
          json = await _metadataService.readJsonMessage(
            content: message.content,
            attachments: _metadataAttachments(message),
            loadAttachment: _downloadMetadataAttachment,
          );
        } on MetadataCodecException catch (error) {
          if (strict) rethrow;
          firstReadError ??= error;
          unreadable.add(message.id);
          continue;
        }
        if (journalReadUsable &&
            json?['entryType'] is String &&
            (json!['entryType'] as String).startsWith('storage')) {
          try {
            journalRecords.add(
              SharedStorageRecord(
                json,
                messageId: message.id,
                channelId: namesChannel,
              ),
            );
            // Cap the optional replay cache. The journal can still read older
            // accounts with more records directly.
            journalReadUsable = journalRecords.length < 4096;
          } on FormatException {
            journalReadUsable = false;
          }
        }
        if (json == null) continue;
        final entryType = json['entryType'];
        if (onLegacyEntry != null &&
            (entryType == 'file' || entryType == 'folder')) {
          final entry = _metadataService
              .parseMap(json)
              .toOrganessoniumFile(metadataMessageId: message.id);
          onLegacyEntry(entry);
        }
        if (entryType != folderIndexEntryType) continue;
        try {
          final mapping = FolderIndexEntry.fromMappingJson(
            json,
            namesMessageId: message.id,
          );
          final existing = mappings[mapping.folderId];
          if (existing == null ||
              _isNewerDiscordMessage(
                mapping.namesMessageId,
                existing.namesMessageId,
              )) {
            mappings[mapping.folderId] = mapping;
            documents[mapping.folderId] = Map<String, dynamic>.of(json);
          }
          continue;
        } on FolderIndexValidationException {
          // The old aggregate manifest is parsed below. Other malformed index
          // messages are ignored like the desktop client ignores bad metadata.
        }
        try {
          final manifest = FolderIndexManifest.fromJson(json);
          legacyManifestCount++;
          legacyManifest ??= manifest;
          legacyMessageId ??= message.id;
          legacyHash ??= _trashDocumentHash(json);
        } on FolderIndexValidationException {
          if (strict) rethrow;
          // A malformed message in names must not hide valid folder mappings.
        }
      }
      if (before == messages.last.id) {
        throw const FormatException('Folder index pagination did not advance.');
      }
      before = messages.last.id;
      if (messages.length < 100) {
        break;
      }
      await Future<void>.delayed(Duration.zero);
    }
    for (final entry
        in _folderIndex?.entries.values ?? const <FolderIndexEntry>[]) {
      if (unreadable.contains(entry.namesMessageId) &&
          !mappings.containsKey(entry.folderId)) {
        mappings[entry.folderId] = entry;
        final document = _folderIndexDocuments[entry.folderId];
        if (document != null) documents[entry.folderId] = document;
      }
    }
    // An unreadable root is an authentication/format error, never an empty
    // account eligible for creation of new indexes.
    if (firstReadError != null &&
        mappings[organessoniumRootFolderId] == null &&
        legacyManifest?[organessoniumRootFolderId] == null) {
      throw firstReadError;
    }
    final namesRead =
        journalReadUsable && unreadable.isEmpty && namesFrontier > BigInt.zero
        ? (
            frontier: namesFrontier,
            completedAt: DateTime.now(),
            records: List<SharedStorageRecord>.unmodifiable(journalRecords),
          )
        : null;
    if (legacyManifest != null && legacyMessageId != null) {
      if (legacyManifestCount > 1) {
        throw _FolderIndexInvalidException(
          'The names channel contains more than one legacy folder index manifest.',
          failure: const AppFailure(AppFailureCode.discordDuplicateFolderIndex),
        );
      }
      // Read through an interrupted conversion. The aggregate retains entries
      // whose individual mappings have not been written yet.
      final combined = Map<String, FolderIndexEntry>.of(legacyManifest.entries);
      for (final mapping in mappings.values) {
        final legacy = combined[mapping.folderId];
        if (legacy != null && legacy.threadId != mapping.threadId) {
          throw _folderIndexRevisionConflict();
        }
        combined[mapping.folderId] = mapping;
      }
      final manifest = FolderIndexManifest(combined.values);
      _validateFolderIndex(manifest);
      _folderIndex = manifest;
      _folderIndexDocuments = documents;
      _namesJournalRead = namesRead;
      _folderIndexStorageFormat = _FolderIndexStorageFormat.legacyManifest;
      _legacyFolderIndexMessageId = legacyMessageId;
      _legacyFolderIndexHash = legacyHash;
      return manifest;
    }
    if (mappings.isNotEmpty) {
      final manifest = FolderIndexManifest(mappings.values);
      _validateFolderIndex(manifest);
      _folderIndex = manifest;
      _folderIndexDocuments = documents;
      _namesJournalRead = namesRead;
      _folderIndexStorageFormat = _FolderIndexStorageFormat.mappingMessages;
      _legacyFolderIndexMessageId = null;
      _legacyFolderIndexHash = null;
      return manifest;
    }
    throw _FolderIndexNotFoundException(
      'The names channel does not contain folder index mappings.',
      failure: const AppFailure(AppFailureCode.discordFolderIndexMissing),
    );
  }

  void _validateFolderIndex(FolderIndexManifest manifest) {
    final root = manifest[organessoniumRootFolderId];
    if (root == null || root.threadId.trim().isEmpty) {
      throw _FolderIndexInvalidException(
        'The index is missing the required root folder.',
        failure: const AppFailure(AppFailureCode.discordFolderIndexRootMissing),
      );
    }
  }

  bool _isNewerDiscordMessage(String candidate, String current) {
    final candidateSnowflake = BigInt.tryParse(candidate);
    final currentSnowflake = BigInt.tryParse(current);
    if (candidateSnowflake != null && currentSnowflake != null) {
      return candidateSnowflake > currentSnowflake;
    }
    return candidate.compareTo(current) > 0;
  }

  String _serialAuditHead(DiscordMessageDto message) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            message.id,
            message.editedTimestamp,
            message.content,
            for (final attachment in message.attachments) attachment.id,
          ]),
        ),
      )
      .toString();

  Future<bool> matchesSerialAuditHead(
    FolderIndexEntry mapping,
    String revision,
  ) async {
    final page = await _getMessagePage(
      mapping.threadId,
      limit: 1,
      decodeContent: false,
      requireCompletePage: true,
    );
    return page.isNotEmpty && _serialAuditHead(page.first) == revision;
  }

  Future<bool> isSerialAuditThreadMissing(String threadId) async {
    try {
      await _request(() => _dio.get('channels/$threadId'));
      return false;
    } on DiscordRestException catch (error) {
      final data = error.responseData;
      if (error.statusCode == 404 && data is Map && data['code'] == 10003) {
        return true;
      }
      rethrow;
    }
  }

  /// Reads the generation from the mapping observed during the audit.
  Future<Uint8List> readPublishedAuditSerial(FolderIndexEntry mapping) =>
      _downloadMappedSerial(mapping.folderId, mapping);

  Future<AuditedSerialFolder> readFolderForSerialAudit(
    FolderIndexEntry mapping, {
    RegistryLoadProgress? onProgress,
    void Function(OrganessoniumFile entry)? onEntry,
  }) async {
    String? revision;
    Map<String, dynamic>? header;
    Object? unreadable;
    final entries = await loadFolderEntries(
      folderId: mapping.folderId,
      auditedMapping: mapping,
      requireCompleteRead: true,
      onProgress: onProgress,
      onAuditEntry: onEntry,
      onReadError: (_, error) => unreadable ??= error,
      onAuditedRead: (observedRevision, observedHeader) {
        revision = observedRevision;
        header = observedHeader;
      },
    );
    if (unreadable case final error?) throw error;
    if (header == null || revision == null) {
      throw const FormatException('Folder index header could not be verified.');
    }
    return AuditedSerialFolder(
      mapping: mapping,
      revision: revision!,
      parentFolderId: header!['parentFolderId']?.toString() ?? '',
      name: header!['name']?.toString() ?? '',
      entries: entries.toList(),
    );
  }

  @override
  Future<List<OrganessoniumFile>> loadFolderEntries({
    required String folderId,
    RegistryLoadProgress? onProgress,
    RegistryReadError? onReadError,
    bool requireCompleteRead = false,
    void Function(OrganessoniumFile entry)? onAuditEntry,
    void Function(String threadId, List<OrganessoniumFile> entries)?
    onVerifiedRead,
    FolderIndexEntry? auditedMapping,
    void Function(String revision, Map<String, dynamic> header)? onAuditedRead,
  }) async {
    if (folderId == storageJournalFolderId) {
      throw StateError('The storage journal is not a user folder.');
    }
    final normalizedFolderId = folderId.trim();
    final index = await _indexForFolder(normalizedFolderId);
    final threadId = _folderThreadId(index, normalizedFolderId);
    final auditing = auditedMapping != null;
    if (auditedMapping != null &&
        !_sameFolderIndexMapping(index[normalizedFolderId]!, auditedMapping)) {
      throw _folderIndexRevisionConflict();
    }
    final entries = <String, OrganessoniumFile>{};
    String? revision;
    Map<String, dynamic>? auditHeader;
    String? before;
    var scanned = 0;
    var historyConfirmed = false;
    var unreadable = false;
    while (true) {
      final batch = await _getMessagePage(
        threadId,
        before: before,
        decodeContent: false,
        requireCompletePage: requireCompleteRead,
      );
      if (batch.isEmpty) {
        break;
      }
      if (auditing) revision ??= _serialAuditHead(batch.first);
      for (final message in batch) {
        scanned++;
        if (!message.authorIsBot) {
          continue;
        }
        try {
          final json = await _metadataService.readJsonMessage(
            content: message.content,
            attachments: _metadataAttachments(message),
            loadAttachment: _downloadMetadataAttachment,
          );
          if (json?['entryType'] != 'file' && json?['entryType'] != 'folder') {
            final header =
                json?['entryType'] == folderIndexHeaderEntryType &&
                json?['folderId'] == normalizedFolderId &&
                message.id == threadId;
            if (requireCompleteRead && !header) {
              throw const FormatException('Unclassified folder metadata.');
            }
            if (auditing && header) {
              if (auditHeader != null) {
                throw const FormatException(
                  'More than one folder index header.',
                );
              }
              auditHeader = json;
            }
            historyConfirmed |= header;
            continue;
          }
          final document = _metadataService
              .parseMap(json!)
              .toOrganessoniumFile(metadataMessageId: message.id);
          final explicitParentId = json['parentFolderId']?.toString().trim();
          final parentMatches = auditing
              ? explicitParentId == null ||
                    explicitParentId.isEmpty ||
                    explicitParentId == normalizedFolderId
              : document.parentFolderId == normalizedFolderId;
          if (!parentMatches ||
              (!auditing &&
                  requireCompleteRead &&
                  entries.containsKey(document.id))) {
            throw const FormatException('Ambiguous folder metadata.');
          }
          historyConfirmed = true;
          var entry = document.copyWith(
            parentFolderId: normalizedFolderId,
            path: normalizedFolderId == organessoniumSynchronizedRootFolderId
                ? organessoniumSynchronizedRootPath
                : '/',
          );
          if (entry.isFolder) {
            entry = entry.copyWith(threadId: index[entry.id]?.threadId ?? '');
          }
          final key = auditing
              ? libraryEntryIdentity(entry.isFolder, entry.id)
              : entry.id;
          final prior = entries[key];
          if (prior == null ||
              (auditing &&
                  _isNewerDiscordMessage(
                    entry.namesMessageId,
                    prior.namesMessageId,
                  ))) {
            entries[key] = entry;
            if (prior == null) onAuditEntry?.call(entry);
          }
        } catch (error) {
          unreadable = true;
          if (onReadError == null &&
              (requireCompleteRead || error is MetadataCodecException)) {
            rethrow;
          }
          onReadError?.call(message.id, error);
        }
      }
      onProgress?.call(scanned, entries.length);
      if (before == batch.last.id) {
        throw const FormatException('Folder pagination did not advance.');
      }
      before = batch.last.id;
      if (batch.length < 100) {
        break;
      }
      await Future<void>.delayed(Duration.zero);
    }
    if (requireCompleteRead && !historyConfirmed) {
      throw const FormatException('Folder history could not be confirmed.');
    }
    final values = entries.values.toList(growable: false)
      ..sort(_compareFolderEntries);
    final result = List<OrganessoniumFile>.unmodifiable(values);
    if (requireCompleteRead && !unreadable) {
      onVerifiedRead?.call(threadId, result);
      if (revision != null && auditHeader != null) {
        onAuditedRead?.call(revision, auditHeader);
      }
    }
    return result;
  }

  @override
  Future<void> scanFolderEntries({
    required String folderId,
    required void Function(OrganessoniumFile entry) onEntry,
    Set<String> knownMessageIds = const {},
    bool Function()? shouldCancel,
  }) async {
    if (folderId == storageJournalFolderId) {
      return;
    }
    final normalizedFolderId = folderId.trim();
    final index = await _indexForFolder(normalizedFolderId);
    final threadId = _folderThreadId(index, normalizedFolderId);
    String? before;
    while (shouldCancel?.call() != true) {
      final batch = await _getMessagePage(threadId, before: before);
      if (batch.isEmpty) {
        break;
      }
      for (final message in batch) {
        if (shouldCancel?.call() == true) {
          return;
        }
        if (!message.authorIsBot) {
          continue;
        }
        if (knownMessageIds.contains(message.id)) {
          continue;
        }
        try {
          final metadata = await _metadataService.readMessage(
            content: message.content,
            attachments: _metadataAttachments(message),
            loadAttachment: _downloadMetadataAttachment,
          );
          if (metadata == null) {
            continue;
          }
          var entry = metadata.toOrganessoniumFile(
            metadataMessageId: message.id,
          );
          if (entry.parentFolderId != normalizedFolderId) continue;
          entry = entry.copyWith(
            path: normalizedFolderId == organessoniumSynchronizedRootFolderId
                ? organessoniumSynchronizedRootPath
                : '/',
          );
          if (entry.isFolder) {
            entry = entry.copyWith(threadId: index[entry.id]?.threadId ?? '');
          }
          onEntry(entry);
        } on MetadataCodecException {
          rethrow;
        } catch (_) {
          // A malformed child does not block the rest of the folder.
        }
      }
      before = batch.last.id;
      if (batch.length < 100) {
        break;
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  String _folderThreadId(FolderIndexManifest index, String folderId) {
    final entry = index[folderId];
    if (entry == null || entry.threadId.trim().isEmpty) {
      throw _FolderIndexMappingNotFoundException(
        'Folder $folderId does not have a metadata thread in the index.',
        failure: AppFailure(AppFailureCode.discordFolderThreadMissing, [
          folderId,
        ]),
      );
    }
    return entry.threadId.trim();
  }

  Future<FolderIndexManifest> _indexForFolder(String folderId) async {
    final normalizedFolderId = folderId.trim();
    final index = await ensureFolderIndex();
    final entry = index[normalizedFolderId];
    if (entry != null && entry.threadId.trim().isNotEmpty) {
      return index;
    }
    final refreshed = await loadFolderIndex(force: true);
    final refreshedEntry = refreshed[normalizedFolderId];
    if (refreshedEntry != null && refreshedEntry.threadId.trim().isNotEmpty) {
      return refreshed;
    }
    if (normalizedFolderId == organessoniumSynchronizedRootFolderId) {
      return _ensureSpecialFolderIndex(
        folderId: normalizedFolderId,
        title: 'synchronized',
      );
    }
    if (normalizedFolderId == organessoniumTrashFolderId) {
      return _ensureSpecialFolderIndex(
        folderId: normalizedFolderId,
        title: 'trash',
      );
    }
    return refreshed;
  }

  Future<FolderIndexManifest> _ensureSpecialFolderIndex({
    required String folderId,
    required String title,
  }) async {
    final current = await ensureFolderIndex();
    final existing = current[folderId];
    if (existing != null && existing.threadId.trim().isNotEmpty) {
      return current;
    }
    final createdThread = await _createFolderIndexThread(
      folderId: folderId,
      parentFolderId: organessoniumRootFolderId,
      title: title,
    );
    try {
      final updated = await _mutateFolderIndex((index) {
        final latest = index[folderId];
        if (latest != null && latest.threadId.trim().isNotEmpty) {
          return index;
        }
        return index.upsert(
          FolderIndexEntry(
            folderId: folderId,
            threadId: createdThread.threadId,
          ),
        );
      });
      if (updated[folderId]?.threadId != createdThread.threadId) {
        await _deleteChannel(createdThread.threadId);
      }
      return updated;
    } catch (_) {
      await _deleteChannel(createdThread.threadId);
      rethrow;
    }
  }

  List<MetadataAttachmentReference> _metadataAttachments(
    DiscordMessageDto message,
  ) {
    return [
      for (final attachment in message.attachments)
        MetadataAttachmentReference(
          fileName: attachment.fileName,
          url: attachment.url,
          proxyUrl: attachment.proxyUrl,
          sizeBytes: attachment.hasReportedSize ? attachment.size : null,
        ),
    ];
  }

  int _compareFolderEntries(OrganessoniumFile left, OrganessoniumFile right) {
    if (left.isFolder != right.isFolder) {
      return left.isFolder ? -1 : 1;
    }
    final name = left.name.toLowerCase().compareTo(right.name.toLowerCase());
    return name != 0 ? name : left.id.compareTo(right.id);
  }

  @override
  Future<OrganessoniumFile> loadEntryDetails({
    required String namesMessageId,
    String parentFolderId = organessoniumRootFolderId,
  }) => DownloadDiagnostics.stage(DownloadStage.metadata, () async {
    final messageId = namesMessageId.trim();
    if (messageId.isEmpty) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordMetadataMessageIdMissing),
      );
    }
    final index = await _indexForFolder(parentFolderId.trim());
    final metadataThreadId = _folderThreadId(index, parentFolderId.trim());
    late final DiscordMessageDto message;
    try {
      message = await _getMessage(metadataThreadId, messageId);
    } on DiscordRestException catch (error) {
      if (error.statusCode == 404) {
        throw _MetadataMessageNotFoundException(error.message);
      }
      rethrow;
    }
    if (message.id != messageId) {
      throw const FormatException(
        'Discord returned a different metadata message.',
      );
    }
    if (!message.authorIsBot) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordMetadataAuthorMismatch),
      );
    }
    final entry = await _metadataService.readMessage(
      content: message.content,
      attachments: _metadataAttachments(message),
      loadAttachment: _downloadMetadataAttachment,
    );
    if (entry == null) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordMetadataInvalid),
      );
    }
    var resolved = entry
        .toOrganessoniumFile(metadataMessageId: messageId)
        .copyWith(parentFolderId: parentFolderId.trim());
    if (resolved.isFolder) {
      resolved = resolved.copyWith(
        threadId: index[resolved.id]?.threadId ?? '',
      );
    }
    return resolved;
  });

  @override
  Future<Map<String, RemoteSerialDescriptor>> loadSerialCatalog({
    bool force = false,
    bool initializeIfMissing = false,
  }) async {
    FolderIndexManifest index;
    try {
      index = await loadFolderIndex(force: force);
    } on _FolderIndexNotFoundException {
      if (!initializeIfMissing) rethrow;
      index = await ensureFolderIndex();
    }
    final catalog = <String, RemoteSerialDescriptor>{};
    for (final entry in index.entries.values) {
      if (entry.folderId == storageJournalFolderId) {
        continue;
      }
      if (entry.serialMessageId.isEmpty || entry.serialSha256.isEmpty) {
        continue;
      }
      catalog[entry.folderId] = RemoteSerialDescriptor(
        serialId: entry.folderId,
        sha256: entry.serialSha256,
        messageId: entry.serialMessageId,
      );
    }
    return Map.unmodifiable(catalog);
  }

  @override
  Future<Uint8List?> downloadSerial(
    String serialId, {
    String? expectedSha256,
  }) async {
    final normalizedId = serialId.trim();
    if (normalizedId.isEmpty) {
      throw ArgumentError.value(serialId, 'serialId');
    }
    final expectedHash = expectedSha256?.trim().toLowerCase() ?? '';
    var descriptor = (await ensureFolderIndex())[normalizedId];
    final hasExpectedSerial =
        expectedHash.isNotEmpty ||
        (descriptor?.serialMessageId.isNotEmpty ?? false);
    var refreshed = false;
    if (descriptor == null ||
        (hasExpectedSerial && descriptor.serialMessageId.isEmpty) ||
        (expectedHash.isNotEmpty && descriptor.serialSha256 != expectedHash)) {
      descriptor = (await loadFolderIndex(force: true))[normalizedId];
      refreshed = true;
    }
    if (descriptor == null || descriptor.serialMessageId.isEmpty) {
      if (hasExpectedSerial) {
        throw const DiscordSerialReferenceException(
          'The published serial mapping disappeared.',
          failure: AppFailure(AppFailureCode.discordSerialMappingRemoved),
        );
      }
      return null;
    }
    try {
      return await _downloadMappedSerial(normalizedId, descriptor);
    } on DiscordSerialReferenceException {
      if (refreshed) rethrow;
      final latest = (await loadFolderIndex(force: true))[normalizedId];
      if (latest == null || latest.serialMessageId.isEmpty) rethrow;
      return _downloadMappedSerial(normalizedId, latest);
    }
  }

  Future<Uint8List> _downloadMappedSerial(
    String normalizedId,
    FolderIndexEntry descriptor,
  ) async {
    late final DiscordMessageDto message;
    try {
      message = await _getMessage(
        settings.serialChannelId.trim(),
        descriptor.serialMessageId,
      );
    } on DiscordRestException catch (error) {
      if (error.statusCode == 404) {
        throw DiscordSerialReferenceException(
          'The serial for folder $normalizedId no longer exists on Discord.',
          failure: AppFailure(AppFailureCode.discordFolderSerialMissing, [
            normalizedId,
          ]),
          statusCode: 404,
        );
      }
      rethrow;
    }
    final envelope = SerialMessageEnvelope.tryParse(message.content);
    if (message.id != descriptor.serialMessageId ||
        !message.authorIsBot ||
        envelope == null ||
        envelope.folderId != normalizedId) {
      throw const DiscordSerialReferenceException(
        'The index points to an invalid serial message.',
        failure: AppFailure(AppFailureCode.discordIndexSerialMessageInvalid),
      );
    }
    if (descriptor.serialSha256.isNotEmpty &&
        descriptor.serialSha256 != envelope.sha256) {
      throw const DiscordSerialReferenceException(
        'The index checksum does not match the remote serial.',
        failure: AppFailure(AppFailureCode.discordSerialChecksumMismatch),
      );
    }
    DiscordAttachmentDto? attachment;
    for (final candidate in message.attachments) {
      if (candidate.fileName.toLowerCase().endsWith('.bin')) {
        attachment = candidate;
        break;
      }
    }
    if (attachment == null) {
      throw const DiscordSerialReferenceException(
        'The serial message has no binary attachment.',
        failure: AppFailure(AppFailureCode.discordSerialBinaryMissing),
      );
    }
    final bytes = await _downloadAttachmentBytes(
      attachment.url,
      fallbackUrl: attachment.proxyUrl,
      expectedBytes: attachment.hasReportedSize ? attachment.size : null,
    );
    final actualHash = sha256.convert(bytes).toString();
    if (actualHash != envelope.sha256) {
      throw const DiscordSerialReferenceException(
        'The downloaded serial has the wrong checksum.',
        failure: AppFailure(AppFailureCode.discordSerialCorrupt),
      );
    }
    return bytes;
  }

  /// Confirms a folder link by its exact metadata message before a serial can
  /// reintroduce it into an already cached parent listing.
  Future<bool> confirmSerialFolderLink(FolderSerialEntry link) async {
    final messageId = link.namesMessageId.trim();
    final mapping = (await loadFolderIndex())[link.parentFolderId];
    if (messageId.isEmpty || mapping == null || mapping.threadId.isEmpty) {
      return false;
    }
    final trace = _MutationTrace(_debugLog);
    final source =
        await _readExactTrashDocument(mapping.threadId, messageId, trace) ??
        await _readExactTrashDocument(
          settings.namesChannelId.trim(),
          messageId,
          trace,
        );
    final entry = source?.entry;
    return entry != null &&
        entry.isFolder &&
        entry.id == link.id &&
        entry.parentFolderId == link.parentFolderId;
  }

  @override
  Future<void> synchronizeSerials(
    Map<String, Uint8List> serials, {
    Set<String> removedSerialIds = const <String>{},
    FolderIndexEntry? verifiedMapping,
    String? auditedRevision,
    bool Function()? auditIsCurrent,
  }) async {
    if (auditedRevision != null && verifiedMapping == null) {
      throw ArgumentError(
        'An audited serial must identify its verified mapping.',
      );
    }
    final channelId = settings.serialChannelId.trim();
    if (channelId.isEmpty) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordSerialChannelMissing),
      );
    }

    late final Future<void> task;
    task = _serialSyncQueue.then((_) async {
      for (final serialId in removedSerialIds) {
        final index = await ensureFolderIndex();
        final existing = index[serialId.trim()];
        if (existing == null || existing.serialMessageId.isEmpty) {
          continue;
        }
        await _installSerialReference(existing, messageId: '', sha256: '');
      }

      for (final entry in serials.entries) {
        final serialId = entry.key.trim();
        final serial = await _serialTransport.decodeFolder(entry.value);
        final validKind = serialId == favoritesSerialId
            ? serial.kind == FolderSerialKind.favorites
            : serial.kind == FolderSerialKind.folder;
        if (serial.folderId != serialId || !validKind) {
          throw LocalizedStateError(
            const AppFailure(AppFailureCode.discordSerialIdMismatch),
          );
        }
        var index = await ensureFolderIndex();
        var existing = index[serialId];
        if ((existing == null || existing.threadId.trim().isEmpty) &&
            (serialId == favoritesSerialId ||
                serialId == organessoniumTrashFolderId ||
                serialId == organessoniumSynchronizedRootFolderId)) {
          index = await _ensureSpecialFolderIndex(
            folderId: serialId,
            title: serialId,
          );
          existing = index[serialId];
        }
        final resolvedExisting = existing;
        if (resolvedExisting == null) {
          throw _FolderIndexMappingNotFoundException(
            'There is no index entry for serial $serialId.',
            failure: AppFailure(AppFailureCode.discordSerialMappingMissing, [
              serialId,
            ]),
          );
        }
        if (resolvedExisting.serialSha256 ==
                sha256.convert(entry.value).toString() &&
            resolvedExisting.serialMessageId.isNotEmpty) {
          continue;
        }
        if (verifiedMapping != null) {
          if (!_sameFolderIndexMapping(verifiedMapping, resolvedExisting)) {
            throw _folderIndexRevisionConflict();
          }
          if (serialId != favoritesSerialId &&
              !await _hasFolderHeader(verifiedMapping)) {
            await _rejectFolderRoute('serial.header');
          }
        }
        final bytes = _isRawSerial(entry.value)
            ? await _serialTransport.encode(
                const FolderSerialCodec().encodeFolder(
                  serial,
                  schemaVersion: 3,
                ),
              )
            : entry.value;
        await _publishSerialGeneration(
          verifiedMapping ?? resolvedExisting,
          bytes,
          folderName: serial.folderName,
          auditedRevision: auditedRevision,
          auditIsCurrent: auditIsCurrent,
        );
      }
    });
    _serialSyncQueue = task.catchError((_) {});
    return task;
  }

  String _serialFileName(String serialId) {
    return 'serial.bin';
  }

  @override
  Future<void> recoverPendingSerialPublications({
    required bool Function() shouldYield,
  }) => _resumeSerialPublications(shouldYield);

  @override
  Future<OrganessoniumFile> createFolder(
    OrganessoniumFile folder, {
    bool publishSerial = true,
  }) => _createFolderWithIntent(folder, publishSerial: publishSerial);

  @override
  Future<void> recoverPendingFolderCreations({
    required bool Function() shouldYield,
  }) => _recoverFolderCreations(shouldYield);

  @override
  Future<OrganessoniumFile> uploadFile({
    required File file,
    required String logicalPath,
    required String parentFolderId,
    File? previewFile,
    Future<File?> Function()? prepareThumbnail,
    File? videoPreviewFile,
    VideoPreviewPreparation? prepareVideoPreview,
    UploadTransferRecorder? transferRecorder,
    TransferProgress? onProgress,
    TransferRetryWait? onRetryWait,
    CancelToken? cancelToken,
    bool publishMetadata = true,
  }) async {
    if (!await file.exists()) {
      throw LocalizedFileSystemException(
        const AppFailure(AppFailureCode.uploadSourceNotFound),
        file.path,
      );
    }

    _throwIfCancelled(cancelToken);
    final cleanName = PathRules.cleanFileName(p.basename(file.path));
    final originalSize = await file.length();
    final checkpoint = transferRecorder is PayloadUploadTransferRecorder
        ? (transferRecorder as PayloadUploadTransferRecorder).resumeState
        : null;
    final participant = _SmallUploadParticipant.current;
    final smallUpload =
        participant?.selected == true && participant?.group.manager == _shared
        ? participant
        : null;
    if (checkpoint?.payloadLayoutVersion == 3 || smallUpload != null) {
      return _shared.withProducer(
        () => _uploadSharedFile(
          file: file,
          logicalPath: logicalPath,
          parentFolderId: parentFolderId,
          previewFile: previewFile,
          prepareThumbnail: prepareThumbnail,
          videoPreviewFile: videoPreviewFile,
          prepareVideoPreview: prepareVideoPreview,
          transferRecorder: transferRecorder,
          onProgress: onProgress,
          onRetryWait: onRetryWait,
          cancelToken: cancelToken,
          publishMetadata: publishMetadata,
          smallUpload: smallUpload,
        ),
        cancelToken: cancelToken,
      );
    }
    var thumbnailSource = previewFile != null && await previewFile.exists()
        ? previewFile
        : null;
    var videoPreviewSource =
        videoPreviewFile != null && await videoPreviewFile.exists()
        ? videoPreviewFile
        : null;
    final payloadRecorder = transferRecorder is PayloadUploadTransferRecorder
        ? transferRecorder as PayloadUploadTransferRecorder
        : null;
    var resume = payloadRecorder?.resumeState;
    if (resume != null &&
        resume.uploadedChunks.isNotEmpty &&
        (resume.fileId.isEmpty || resume.encryption == null)) {
      resume = await _recoverLegacyUpload(file, resume, cancelToken);
    }
    final layout = resume?.payloadLayoutVersion ?? 2;
    if (layout != 1 && layout != 2) {
      throw const PayloadLayoutException('Unsupported upload layout.');
    }
    const maxChunkSize = EncryptionService.maximumPlaintextLength;
    final chunkSize = (resume?.chunkSizeBytes ?? 0) > 0
        ? resume!.chunkSizeBytes
        : maxChunkSize;
    final originalPartCount = max(
      1,
      (originalSize + chunkSize - 1) ~/ chunkSize,
    );
    if ((resume?.totalChunks ?? 0) > 0 &&
        resume!.totalChunks != originalPartCount) {
      throw const FormatException(
        'The source no longer matches the upload checkpoint.',
      );
    }
    final prepareLabel = _messages.preparingFile;
    onProgress?.call(0, prepareLabel);
    final fileId = resume?.fileId.isNotEmpty == true
        ? resume!.fileId
        : _newId(32);
    final encryption =
        resume?.encryption ?? await _newUploadEncryptionMetadata();
    if (encryption.isLegacy) {
      throw const FormatException('New uploads require encrypted chunks.');
    }
    final batchId = resume?.batchId.isNotEmpty == true
        ? resume!.batchId
        : _newId(10);
    final tempBase = await getTemporaryDirectory();
    final directoryId = sha256
        .convert(utf8.encode('$fileId/$batchId'))
        .toString()
        .substring(0, 24);
    final encryptedTempDirectory = await Directory(
      p.join(tempBase.path, 'organessonium_encrypt_$directoryId'),
    ).create(recursive: true);
    try {
      final startWithFirstPart =
          layout == 2 &&
          originalPartCount > 1 &&
          resume?.checksums == null &&
          (resume?.checksum.isEmpty ?? true) &&
          (resume?.uploadedChunks.isEmpty ?? true);
      final staged = await _stagedUploadStamp(file);
      final firstHash = startWithFirstPart ? Completer<String>() : null;
      final hashing = firstHash == null
          ? null
          : UploadDiagnostics.measure(
              UploadStage.checksums,
              () => const ContentChecksumService().compute(
                file,
                chunkSize,
                onFirstChunk: firstHash.complete,
              ),
            ).then(
              (manifest) => manifest,
              onError: (Object error, StackTrace stack) {
                if (!firstHash.isCompleted) {
                  firstHash.completeError(error, stack);
                }
                Error.throwWithStackTrace(error, stack);
              },
            );
      firstHash?.future.ignore();
      hashing?.ignore();
      Future<T> waitForHash<T>(Future<T> result) {
        if (cancelToken == null) return result;
        return Future.any([
          result,
          cancelToken.whenCancel.then<T>((error) => throw error),
        ]);
      }

      final firstPart = firstHash == null
          ? null
          : waitForHash(firstHash.future);
      firstPart?.ignore();
      var checksums = hashing == null
          ? await _prepareContentChecksums(
              file,
              chunkSize,
              resume,
              transferRecorder,
              encryptedTempDirectory,
              cancelToken,
            )
          : null;
      var checksum = hashing != null
          ? ''
          : checksums?.sha256 ?? await _sourceChecksum(file);
      if (resume != null &&
          resume.checksum.isNotEmpty &&
          resume.checksum != checksum) {
        throw const FormatException(
          'The source changed since this upload was started.',
        );
      }
      Future<void> recordPreparation() async {
        await payloadRecorder?.payloadPrepared(
          fileId: fileId,
          encryption: encryption,
          payloadLayoutVersion: layout,
          checksum: checksum,
          tempPath: encryptedTempDirectory.path,
        );
        await transferRecorder?.prepared(
          batchId: batchId,
          totalChunks: originalPartCount,
          chunkSizeBytes: chunkSize,
          checksum: checksum,
        );
      }

      await recordPreparation();
      _throwIfCancelled(cancelToken);
      if (publishMetadata && resume?.metadataMessageId?.isNotEmpty == true) {
        final existing = await loadEntryDetails(
          namesMessageId: resume!.metadataMessageId!,
          parentFolderId: parentFolderId,
        );
        if (existing.id != fileId ||
            (resume.replacementMetadata != null &&
                existing.versionId !=
                    (resume.versionId.isEmpty
                        ? resume.transferId
                        : resume.versionId))) {
          throw const FormatException('The confirmed metadata changed.');
        }
        await _archiveCompletedThread(
          existing.threadId,
          cancelToken: cancelToken,
          onRetryWait: onRetryWait,
        );
        onProgress?.call(1, _messages.transferDone);
        return existing;
      }
      final generatePreview =
          prepareVideoPreview != null && videoPreviewSource == null;
      final generateThumbnail =
          prepareThumbnail != null &&
          thumbnailSource == null &&
          resume?.thumbnailMessageId?.isNotEmpty != true;
      var videoPreviewPartCount = videoPreviewSource == null
          ? 0
          : _uploadPartCount(await videoPreviewSource.length());
      final progress = _LinearUploadProgress(
        onProgress,
        totalUnits:
            originalPartCount * 2 +
            (generateThumbnail
                ? 3
                : thumbnailSource == null
                ? 0
                : 2) +
            (generatePreview
                ? 4
                : videoPreviewSource == null
                ? 0
                : 1 + videoPreviewPartCount * 2) +
            (publishMetadata ? 1 : 0),
      );
      if (resume?.storage?.isShared == true) {
        throw const FormatException(
          'A shared upload requires its saved layout.',
        );
      }
      final original = await _uploadChunkPayloads(
        source: file,
        directory: encryptedTempDirectory,
        fileId: fileId,
        encryption: encryption,
        role: EncryptionPayloadRole.original,
        roleLabel: 'original',
        byteCounter: _UploadByteCounter.forRecorder(transferRecorder),
        checksums: () => checksums,
        firstChunkHash: firstPart,
        pendingChecksums: hashing,
        chunkSize: chunkSize,
        chunkCount: originalPartCount,
        layout: layout,
        progress: progress,
        initialBatchId: batchId,
        initialCreatedAt: resume?.createdAt,
        threadId: resume?.threadId ?? '',
        confirmed: resume?.uploadedChunks ?? const [],
        onThreadCreated: (id) async => transferRecorder?.threadCreated(id),
        onConfirmed: (chunks) async {
          if (hashing != null && checksums == null) {
            // The starter digest is already durable. Confirm its locator only
            // after the complete manifest is available for normal recovery.
            final manifest = await waitForHash(hashing);
            if (manifest.chunks.first != await firstPart) {
              throw const FormatException('The first upload chunk changed.');
            }
            _throwIfCancelled(cancelToken);
            await _recordContentChecksums(
              manifest,
              transferRecorder,
              encryptedTempDirectory,
            );
            checksums = manifest;
            checksum = manifest.sha256;
            await recordPreparation();
          }
          if (payloadRecorder != null) {
            await payloadRecorder.chunksUploaded(chunks);
          } else {
            for (final c in chunks) {
              await transferRecorder?.chunkUploaded(
                index: c.index,
                messageId: c.messageId,
                sizeBytes: c.sizeBytes,
              );
            }
          }
        },
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
      );
      final threadId = original.threadId;
      if (generateThumbnail) {
        final label = _messages.generatingThumbnail;
        progress.begin(label);
        thumbnailSource = await prepareThumbnail();
        _throwIfCancelled(cancelToken);
        progress.complete(label);
        if (thumbnailSource == null) progress.skip(2);
      }
      if (generatePreview) {
        final label = _messages.generatingVideoPreview;
        progress.begin(label);
        videoPreviewSource = await prepareVideoPreview((value) {
          _throwIfCancelled(cancelToken);
          progress.update(value, label);
        });
        _throwIfCancelled(cancelToken);
        progress.complete(label);
        if (videoPreviewSource != null && await videoPreviewSource.exists()) {
          videoPreviewPartCount = _uploadPartCount(
            await videoPreviewSource.length(),
          );
          progress.totalUnits += (videoPreviewPartCount - 1) * 2;
        } else {
          videoPreviewSource = null;
          progress.skip(3);
        }
      }

      var previewMessageId = resume?.thumbnailMessageId ?? '';
      if (thumbnailSource != null && previewMessageId.isNotEmpty) {
        progress.skip(2);
      }
      if (thumbnailSource != null && previewMessageId.isEmpty) {
        var remainingThumbnailUnits = 2;
        try {
          _throwIfCancelled(cancelToken);
          final encryptionLabel = _messages.encryptingThumbnail;
          progress.begin(encryptionLabel);
          final encryptedPreview = await _encryptUploadPayload(
            source: thumbnailSource,
            directory: encryptedTempDirectory,
            fileId: fileId,
            encryption: encryption,
            role: EncryptionPayloadRole.preview,
            chunkIndex: 1,
            chunkCount: 1,
            fileName: 'preview.bin',
          );
          progress.complete(encryptionLabel);
          remainingThumbnailUnits--;
          final uploadLabel = _messages.uploadingThumbnail;
          progress.begin(uploadLabel);
          late final DiscordMessageDto previewMessage;
          try {
            previewMessage = await _sendFileMessage(
              channelId: threadId,
              content: _payloadContent(fileId, 'preview', 1, 1),
              file: encryptedPreview,
              cancelToken: cancelToken,
              onRetryWait: (reason, delay) {
                onRetryWait?.call(
                  delay > Duration.zero ? DateTime.now().add(delay) : null,
                );
                progress.update(0, _uploadRetryMessage(reason, delay));
              },
              onSendProgress: (sent, total) {
                progress.update(_sendProgress(sent, total), uploadLabel);
              },
            );
          } finally {
            await _deleteTemporaryPayload(encryptedPreview);
          }
          previewMessageId = previewMessage.id;
          await transferRecorder?.thumbnailUploaded(previewMessage.id);
          progress.complete(uploadLabel);
          remainingThumbnailUnits--;
        } catch (error, stackTrace) {
          if ((cancelToken?.isCancelled ?? false) ||
              (error is DioException && CancelToken.isCancel(error))) {
            rethrow;
          }
          progress.skip(remainingThumbnailUnits);
          await _debugLog.log(
            'discord.upload.thumbnail_error',
            fields: {'name': cleanName, 'threadId': threadId},
            error: error,
            stackTrace: stackTrace,
          );
        }
      }

      final videoPreviewMessageIds = <String>[
        if (layout == 1)
          ...?resume?.videoPreview480pChunks.map((c) => c.messageId),
      ];
      List<ChunkReference>? videoPreviewRefs =
          resume?.videoPreview480pChunkRefs;
      var videoPreviewSize = resume?.videoPreviewSizeBytes ?? 0;
      if (videoPreviewSource != null) {
        final alreadyComplete =
            videoPreviewRefs != null ||
            (layout == 1 &&
                videoPreviewMessageIds.length == videoPreviewPartCount);
        if (alreadyComplete) {
          progress.skip(1 + videoPreviewPartCount * 2);
        } else {
          final label = _messages.preparingVideoPreview;
          progress.begin(label);
          videoPreviewSize = await videoPreviewSource.length();
          progress.complete(label);
          final preview = await _uploadChunkPayloads(
            source: videoPreviewSource,
            directory: encryptedTempDirectory,
            fileId: fileId,
            encryption: encryption,
            role: EncryptionPayloadRole.videoPreview,
            roleLabel: layout == 2 ? 'video480p' : 'video-preview',
            chunkSize: EncryptionService.maximumPlaintextLength,
            chunkCount: videoPreviewPartCount,
            layout: layout,
            progress: progress,
            threadId: threadId,
            onConfirmed: (chunks) async {
              if (layout == 1) {
                for (final c in chunks) {
                  await transferRecorder?.videoPreviewChunkUploaded(
                    index: c.index,
                    messageId: c.messageId,
                    sizeBytes: c.sizeBytes,
                  );
                }
              }
            },
            cancelToken: cancelToken,
            onRetryWait: onRetryWait,
          );
          if (layout == 2) {
            videoPreviewRefs = preview.refs;
            await payloadRecorder?.videoPreviewUploaded(
              chunkRefs: videoPreviewRefs,
              sizeBytes: videoPreviewSize,
            );
          } else {
            videoPreviewMessageIds
              ..clear()
              ..addAll(preview.chunks.map((c) => c.messageId));
          }
        }
      }

      if (!await _uploadSourceUnchanged(
        file,
        checksum,
        checksums == null ? null : staged,
      )) {
        throw const FormatException(
          'The source changed during upload; metadata was not published.',
        );
      }
      final size = await file.length();
      final uploadedAt = DateTime.now().toUtc();
      final uploaded = OrganessoniumFile(
        id: fileId,
        name: cleanName,
        threadId: threadId,
        namesMessageId: '',
        path: PathRules.normalize(logicalPath),
        parentFolderId: parentFolderId,
        type: OrganessoniumEntryType.file,
        sizeBytes: size,
        uploadedAt: uploadedAt,
        versionId: resume?.versionId.isNotEmpty == true
            ? resume!.versionId
            : resume?.transferId ?? newStorageId(),
        storage:
            resume?.storage ??
            (resume == null ? const StorageLayout.dedicated() : null),
        versionUploadedAt: uploadedAt,
        modifiedAt: uploadedAt,
        mimeType:
            cameraRawMimeTypes[p
                .extension(file.path)
                .toLowerCase()
                .replaceFirst('.', '')] ??
            lookupMimeType(file.path) ??
            'application/octet-stream',
        chunkCount: originalPartCount,
        batchId: batchId,
        checksums: checksums,
        chunkRefs: layout == 2 ? original.refs : null,
        chunkMessageIds: layout == 1
            ? original.chunks.map((c) => c.messageId).toList()
            : const [],
        previewMessageId: previewMessageId,
        videoPreviewMessageId:
            videoPreviewRefs?.first.messageId ??
            (videoPreviewMessageIds.isEmpty
                ? ''
                : videoPreviewMessageIds.first),
        videoPreviewChunkMessageIds: videoPreviewMessageIds,
        videoPreviewChunkRefs: videoPreviewRefs,
        videoPreviewSizeBytes: videoPreviewSize,
        encryption: encryption,
        status: OrganessoniumFileStatus.available,
      );
      _throwIfCancelled(cancelToken);
      if (!publishMetadata) {
        if (resume?.replacementMetadata == null) {
          await _archiveCompletedThread(
            threadId,
            cancelToken: cancelToken,
            onRetryWait: onRetryWait,
          );
        }
        return uploaded;
      }
      final metadataLabel = _messages.uploadingMetadata;
      progress.begin(metadataLabel);
      final saved = await _addFolderEntry(
        uploaded,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        onRetryWait: (reason, delay) {
          onRetryWait?.call(
            delay > Duration.zero ? DateTime.now().add(delay) : null,
          );
          progress.update(0, _uploadRetryMessage(reason, delay));
        },
      );
      await _archiveCompletedThread(
        threadId,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
      );
      progress.complete(metadataLabel, allowComplete: true);
      return saved;
    } finally {
      onRetryWait?.call(null);
      if (await encryptedTempDirectory.exists()) {
        await encryptedTempDirectory.delete(recursive: true);
      }
    }
  }

  @override
  Future<String> downloadFile({
    required OrganessoniumFile file,
    required Directory targetDirectory,
    TransferProgress? onProgress,
    DownloadTransferRecorder? transferRecorder,
    CancelToken? cancelToken,
    bool forImagePreview = false,
  }) => DownloadDiagnostics.trace(() async {
    DownloadDiagnostics.setChunkCount(file.chunkCount);
    _throwIfCancelled(cancelToken);
    final state = transferRecorder is PayloadDownloadTransferRecorder
        ? (transferRecorder as PayloadDownloadTransferRecorder).resumeState
        : null;
    if (state != null &&
        ((state.fileId.isNotEmpty && state.fileId != file.id) ||
            (state.versionId.isNotEmpty && state.versionId != file.versionId) ||
            (state.threadId.isNotEmpty && state.threadId != file.threadId) ||
            (state.storage != null && state.storage != file.storage) ||
            (state.encryption != null && state.encryption != file.encryption) ||
            (state.checksums != null && state.checksums != file.checksums))) {
      throw const FormatException(
        'The saved download describes different content.',
      );
    }
    if (file.threadId.isEmpty || file.threadId.startsWith('folder_')) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordFileThreadMissing),
      );
    }
    final parts = _readDownloadParts(file);
    // Start with a single locator while establishing the read lease. Later
    // locators are resolved by the disk-backed workers as they need them.
    final needsRead = !forImagePreview || transferRecorder != null;
    final hasSavedPrefix =
        state?.downloadChunks.any((chunk) => chunk.downloaded) ?? false;
    final firstPart = hasSavedPrefix ? null : parts.read(0, cancelToken);
    firstPart?.ignore();
    _StorageRead? read;
    var keep = false;
    try {
      if (needsRead) {
        read = await DownloadDiagnostics.stage(
          DownloadStage.journal,
          () => _shared.beginRead(
            file,
            state == null
                ? 'preview:${newStorageId()}'
                : 'download:${state.transferId}',
            resuming:
                state != null &&
                state.status != PersistentTransferStatus.preparing,
          ),
        );
      }
      _throwIfCancelled(cancelToken);
      return await _downloadFile(
        file: file,
        targetDirectory: targetDirectory,
        onProgress: onProgress,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        parts: parts,
        firstPart: firstPart,
      );
    } catch (_) {
      keep =
          state != null &&
          (cancelToken?.isCancelled != true ||
              cancelToken?.cancelError?.error is TransferInterruption);
      rethrow;
    } finally {
      final scope = read;
      if (scope != null) {
        await DownloadDiagnostics.stage(
          DownloadStage.journal,
          keep ? scope.recoverable : scope.close,
        );
      }
    }
  });

  Future<String> _downloadFile({
    required OrganessoniumFile file,
    required Directory targetDirectory,
    TransferProgress? onProgress,
    DownloadTransferRecorder? transferRecorder,
    CancelToken? cancelToken,
    required _DownloadPartReader parts,
    Future<_Part>? firstPart,
  }) async {
    if (!file.encryption.isLegacy) {
      return _downloadEncryptedFile(
        file: file,
        targetDirectory: targetDirectory,
        onProgress: onProgress,
        transferRecorder: transferRecorder,
        cancelToken: cancelToken,
        parts: parts,
        firstPart: firstPart,
      );
    }

    await targetDirectory.create(recursive: true);
    _throwIfCancelled(cancelToken);
    final downloadProgress = _originalDownloadProgress(
      onProgress,
      transferRecorder,
    );
    downloadProgress.report(0, _messages.readingAttachments, force: true);
    final tempDir = await Directory(
      p.join(targetDirectory.path, 'organessonium_download_${_newId(8)}'),
    ).create(recursive: true);
    final assembled = File(p.join(tempDir.path, 'assembled.part'));
    try {
      await transferRecorder?.prepared(chunks: parts.chunks);
      final sink = await assembled.open(mode: FileMode.write);
      try {
        await _writeDownloadParts(
          file: file,
          parts: parts,
          directory: tempDir,
          sink: sink,
          prefix: (count: 0, bytes: 0),
          progress: downloadProgress,
          firstPart: firstPart,
          cancelToken: cancelToken,
          onCommit: (part, _, size, _) async {
            await transferRecorder?.chunkDownloaded(
              index: part.index,
              messageId: part.messageId,
              sizeBytes: size,
              tempChunkPath: '',
            );
          },
        );
      } finally {
        await sink.close();
      }
      final outputName = _cacheFileName(file);
      final output = File(p.join(targetDirectory.path, outputName));
      final outputSize = await assembled.length();
      if ((file.chunkRefs != null || file.sizeBytes > 0) &&
          outputSize != file.sizeBytes) {
        throw const FormatException(
          'The rebuilt file size does not match the metadata.',
        );
      }
      if (outputSize <= 0 && !(file.checksums != null && file.sizeBytes == 0)) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordRebuiltFileEmpty),
        );
      }
      if (file.checksums != null) {
        downloadProgress.report(.97, _messages.verifyingIntegrity, force: true);
      }
      await _publishDownloadFile(
        assembled,
        output,
        file.checksums,
        cancelToken,
      );
      downloadProgress.report(1, _messages.finalizingDownload, force: true);
      await _debugLog.log(
        'discord.download.success',
        fields: {
          'fileId': file.id,
          'name': file.name,
          'path': output.path,
          'outputBytes': outputSize,
          'parts': parts.length,
        },
      );
      return output.path;
    } finally {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  }

  Future<Directory> _createDownloadPartsDirectory(Directory fallback) async {
    var base = fallback;
    if (Platform.isAndroid) {
      final downloads = await getExternalStorageDirectories(
        type: StorageDirectory.downloads,
      );
      base = downloads?.firstOrNull ?? fallback;
    }
    return Directory(
      p.join(base.path, 'organessonium_parts_${_newId(8)}'),
    ).create(recursive: true);
  }

  _MonotonicTransferProgress _originalDownloadProgress(
    TransferProgress? progress,
    DownloadTransferRecorder? recorder,
  ) => _MonotonicTransferProgress(
    progress,
    onBytes: recorder is TransferByteProgressRecorder
        ? (recorder as TransferByteProgressRecorder).transferBytes
        : null,
  );

  Future<void> _writeDownloadParts({
    required OrganessoniumFile file,
    required _DownloadPartReader parts,
    required Directory directory,
    required RandomAccessFile sink,
    required ({int count, int bytes}) prefix,
    required _MonotonicTransferProgress progress,
    required CancelToken? cancelToken,
    required Future<void> Function(_Part, int, int, String) onCommit,
    Future<_Part>? firstPart,
    bool checksumForResume = false,
  }) async {
    _throwIfCancelled(cancelToken);
    final encrypted = !file.encryption.isLegacy;
    final header = encrypted ? EncryptionService.envelopeHeaderLength : 0;
    final overhead = encrypted ? EncryptionService.minimumEnvelopeLength : 0;
    final received = <int, int>{};
    var committed = prefix.count;
    var committedBytes = prefix.bytes;
    var next = committed;
    var receiving = false;

    void report({bool force = false}) {
      final bytes =
          committedBytes + received.values.fold<int>(0, (sum, n) => sum + n);
      final total = file.sizeBytes;
      progress.report(
        0.95 *
            (total > 0 ? bytes / total : committed / parts.length).clamp(0, 1),
        '',
        bytesReceived: total > 0 ? min(bytes, total) : bytes,
        force: force,
      );
    }

    report(force: true);
    if (committed == parts.length) return;

    final batchCancel = CancelToken();
    unawaited(
      cancelToken?.whenCancel.then((error) {
        if (!batchCancel.isCancelled) batchCancel.cancel(error.error);
      }),
    );
    final staging = await _createDownloadPartsDirectory(directory);
    final pending =
        <
          int,
          Future<
            ({
              _Part part,
              File payload,
              String checksum,
              void Function() release,
            })
          >
        >{};

    Future<void> discard(File payload, void Function() release) async {
      try {
        await _deleteTemporaryPayload(payload);
      } finally {
        release();
      }
    }

    void schedule() {
      if (batchCancel.isCancelled) return;
      final window = receiving
          ? _downloadStagingGate.maxConcurrent
          : _downloadPayloadGate.maxConcurrent;
      while (next < parts.length && next - committed < window) {
        final index = next++;
        pending[index] = () async {
          final release = await _downloadStagingGate.acquire(
            cancelToken: batchCancel,
          );
          final wire = File(p.join(staging.path, 'wire-$index.part'));
          final payload = encrypted
              ? File(p.join(staging.path, 'plain-$index.part'))
              : wire;
          try {
            final part =
                await ((index == 0 ? firstPart : null) ??
                    parts.read(index, batchCancel));
            final plaintextSize = part.size - overhead;
            Future<void> fetch() => _downloadPayloadGate.run(
              () => _downloadAttachment(
                part.url,
                wire.path,
                fallbackUrl: part.proxyUrl,
                expectedBytes: part.size,
                requireExactSize: true,
                allowEmpty:
                    !encrypted && file.sizeBytes == 0 && file.checksums != null,
                attemptsPerUrl: encrypted ? 1 : 3,
                onReceiveProgress: (value, _) {
                  received[index] = max(
                    received[index] ?? 0,
                    (value - header).clamp(0, plaintextSize),
                  );
                  report();
                  if (!receiving && value > 0) {
                    receiving = true;
                    schedule();
                  }
                },
                renewAttachment: part.attachmentId.isEmpty
                    ? null
                    : () => _renewPayloadAttachment(
                        file.threadId,
                        part.messageId,
                        part.attachmentId,
                        part.size,
                        batchCancel,
                      ),
                cancelToken: batchCancel,
              ),
              cancelToken: batchCancel,
            );
            if (encrypted) {
              await fetch();
              await _downloadCryptoGate.run(
                () => _encryptionService.decryptFile(
                  source: wire,
                  destination: payload,
                  fileId: file.id,
                  metadata: file.encryption,
                  expectedRole: EncryptionPayloadRole.original,
                  expectedChunkIndex: index + 1,
                  expectedChunkCount: parts.length,
                  expectedPlaintextSha256: file.checksums?.chunks[index],
                ),
                cancelToken: batchCancel,
              );
              await _deleteTemporaryPayload(wire);
            } else {
              await _withPlaintextChecksum(
                file,
                part.index,
                wire,
                batchCancel,
                fetch,
              );
            }
            _throwIfCancelled(batchCancel);
            received[index] = plaintextSize;
            report();
            final checksum =
                file.checksums?.chunks[index] ??
                (checksumForResume ? await _sourceChecksum(payload) : '');
            return (
              part: part,
              payload: payload,
              checksum: checksum,
              release: release,
            );
          } catch (_) {
            try {
              if (encrypted) await _deleteTemporaryPayload(wire);
            } finally {
              await discard(payload, release);
            }
            rethrow;
          }
        }()..ignore();
      }
    }

    try {
      schedule();
      while (committed < parts.length) {
        _throwIfCancelled(batchCancel);
        final result = await pending.remove(committed)!;
        try {
          _throwIfCancelled(batchCancel);
          var logicalSize = 0;
          await for (final block in result.payload.openRead()) {
            _throwIfCancelled(batchCancel);
            await sink.writeFrom(block);
            logicalSize += block.length;
          }
          await onCommit(
            result.part,
            logicalSize,
            result.part.size,
            result.checksum,
          );
          committedBytes += logicalSize;
          received.remove(committed++);
          report(force: committed == parts.length);
        } finally {
          await discard(result.payload, result.release);
        }
        schedule();
      }
    } catch (error) {
      if (!batchCancel.isCancelled) batchCancel.cancel(error);
      rethrow;
    } finally {
      await Future.wait(
        pending.values.map((future) async {
          try {
            final result = await future;
            await discard(result.payload, result.release);
          } catch (_) {
            // The ordered writer propagates the transfer failure after cleanup.
          }
        }),
      );
      if (await staging.exists()) {
        await staging.delete(recursive: true);
      }
    }
  }

  Future<String> _downloadEncryptedFile({
    required OrganessoniumFile file,
    required Directory targetDirectory,
    TransferProgress? onProgress,
    DownloadTransferRecorder? transferRecorder,
    CancelToken? cancelToken,
    required _DownloadPartReader parts,
    Future<_Part>? firstPart,
  }) async {
    await targetDirectory.create(recursive: true);
    _throwIfCancelled(cancelToken);
    final downloadProgress = _originalDownloadProgress(
      onProgress,
      transferRecorder,
    );
    downloadProgress.report(0, _messages.readingAttachments, force: true);
    final payloadRecorder = transferRecorder is PayloadDownloadTransferRecorder
        ? transferRecorder as PayloadDownloadTransferRecorder
        : null;
    Directory? assemblyDirectory;
    var transferPrepared = false;
    Object? lastError;
    for (var attempt = 1; attempt <= 3; attempt++) {
      Directory? attemptDirectory;
      var finished = false;
      try {
        if (!transferPrepared) {
          await transferRecorder?.prepared(chunks: parts.chunks);
          transferPrepared = true;
        }

        if (assemblyDirectory == null &&
            payloadRecorder?.resumeState?.tempPath.isNotEmpty == true) {
          final saved = payloadRecorder!.resumeState!;
          final directory = Directory(saved.tempPath);
          if (saved.fileId != file.id || saved.encryption != file.encryption) {
            throw const FormatException('Download encryption context changed.');
          }
          if (p.isWithin(
                targetDirectory.absolute.path,
                directory.absolute.path,
              ) &&
              p.basename(directory.path).startsWith('organessonium_decrypt_') &&
              await directory.exists()) {
            assemblyDirectory = directory;
          }
        }
        assemblyDirectory ??= await Directory(
          p.join(targetDirectory.path, 'organessonium_decrypt_${_newId(8)}'),
        ).create(recursive: true);
        attemptDirectory = assemblyDirectory;
        await payloadRecorder?.assemblyPrepared(attemptDirectory.path);
        final reconstructed = File(
          p.join(attemptDirectory.path, 'reconstructed.part'),
        );
        if (!await reconstructed.exists()) {
          await reconstructed.writeAsBytes(const [], flush: true);
        }
        final prefix = await _downloadPrefix(
          reconstructed,
          payloadRecorder?.resumeState,
          parts,
          cancelToken,
        );
        final sink = await reconstructed.open(mode: FileMode.append);
        try {
          await _writeDownloadParts(
            file: file,
            parts: parts,
            directory: attemptDirectory,
            sink: sink,
            prefix: prefix,
            progress: downloadProgress,
            firstPart: attempt == 1 ? firstPart : null,
            cancelToken: cancelToken,
            checksumForResume: payloadRecorder != null,
            onCommit: (part, logicalSize, size, checksum) async {
              if (payloadRecorder != null) {
                await sink.flush();
                await payloadRecorder.payloadChunkDownloaded(
                  TransferChunkState(
                    index: part.index,
                    messageId: part.messageId,
                    attachmentId: file.chunkRefs == null
                        ? ''
                        : part.attachmentId,
                    sizeBytes: size,
                    logicalSizeBytes: logicalSize,
                    checksum: checksum,
                    downloaded: true,
                  ),
                );
              } else {
                await transferRecorder?.chunkDownloaded(
                  index: part.index,
                  messageId: part.messageId,
                  sizeBytes: size,
                  tempChunkPath: '',
                );
              }
            },
          );
        } finally {
          await sink.close();
        }
        final actualBytes = await reconstructed.length();
        if (actualBytes != file.sizeBytes) {
          if (file.checksums != null) {
            throw const ContentChecksumMismatch(part: false);
          }
          if (attempt < 3) {
            throw const EncryptionSizeException(
              'Authenticated content size differs from metadata.',
            );
          }

          final recovered = File(
            _authenticatedRecoveryPath(targetDirectory, file),
          );
          await _replaceWithValidatedFile(reconstructed, recovered);
          finished = true;
          throw AuthenticatedContentSizeMismatchException(
            message:
                'The content was authenticated, but its size differs from metadata.',
            recoveredPath: recovered.path,
            expectedBytes: file.sizeBytes,
            actualBytes: actualBytes,
          );
        }

        final output = File(p.join(targetDirectory.path, _cacheFileName(file)));
        if (file.checksums != null) {
          downloadProgress.report(
            .97,
            _messages.verifyingIntegrity,
            force: true,
          );
        }
        await _publishDownloadFile(
          reconstructed,
          output,
          file.checksums,
          cancelToken,
        );
        finished = true;
        downloadProgress.report(1, _messages.finalizingDownload, force: true);
        await _debugLog.log(
          'discord.download.encrypted_success',
          fields: {
            'fileId': file.id,
            'path': output.path,
            'outputBytes': actualBytes,
            'parts': parts.length,
          },
        );
        return output.path;
      } catch (error) {
        if (_isCancelledDownload(error, cancelToken)) {
          rethrow;
        }
        if (error is ContentChecksumMismatch && !error.part) {
          finished = true;
          rethrow;
        }
        if (error is EncryptionKeyException) {
          throw _encryptionKeyFailure(file, error);
        }
        if (error is EncryptionAuthenticationException) {
          throw _encryptedDownloadFailure(file, error);
        }
        if (error is AuthenticatedContentSizeMismatchException ||
            !_isRetryableEncryptedDownloadError(error)) {
          rethrow;
        }
        lastError = error;
        await _debugLog.log(
          'discord.download.encrypted_attempt_failed',
          fields: {
            'fileId': file.id,
            'attempt': attempt,
            'attempts': 3,
            'errorType': error.runtimeType.toString(),
          },
        );
      } finally {
        if (attemptDirectory != null && await attemptDirectory.exists()) {
          final cancellation = cancelToken?.cancelError?.error;
          final canceled =
              cancelToken?.isCancelled == true &&
              cancellation != 'pause' &&
              cancellation is! TransferInterruption;
          if (payloadRecorder?.resumeState == null || finished || canceled) {
            await attemptDirectory.delete(recursive: true);
            assemblyDirectory = null;
          } else {
            await for (final item in attemptDirectory.list()) {
              if (item is File &&
                  p.basename(item.path) != 'reconstructed.part') {
                await item.delete();
              }
            }
          }
        }
      }
      if (attempt < 3) {
        await Future<void>.delayed(Duration(milliseconds: 180 * attempt));
      }
    }

    if (lastError is ContentChecksumMismatch) throw lastError;
    throw _encryptedDownloadFailure(file, lastError);
  }

  @override
  Future<void> deleteEntry(OrganessoniumFile file) async {
    if (file.isFolder &&
        {
          organessoniumTrashFolderId,
          organessoniumRootFolderId,
          organessoniumSynchronizedRootFolderId,
          favoritesSerialId,
          storageJournalFolderId,
        }.contains(file.id)) {
      throw StateError('Esta pasta técnica não pode ser excluída.');
    }
    if (file.isFolder) {
      await _deleteEmptyFolder(file);
      return;
    }
    var resolved = file;
    if (file.namesMessageId.trim().isNotEmpty) {
      try {
        resolved = await _confirmDeletionTarget(file);
      } on _MetadataMessageNotFoundException {
        // The metadata is deleted last. A missing message can be a retry of
        // an already completed deletion; preserve the persisted checkpoint.
      }
    }
    await _shared.deleteFile(resolved);
  }

  LocalizedStateError _deletionTargetChanged() => LocalizedStateError(
    const AppFailure(AppFailureCode.discordItemReplacedBeforeDeletion),
  );

  Future<OrganessoniumFile> _confirmDeletionTarget(
    OrganessoniumFile approved, {
    String? metadataThread,
  }) async {
    if (metadataThread != null) {
      final index = await _indexForFolder(approved.parentFolderId);
      if (_folderThreadId(index, approved.parentFolderId) != metadataThread) {
        throw _deletionTargetChanged();
      }
    }
    final remote = await loadEntryDetails(
      namesMessageId: approved.namesMessageId,
      parentFolderId: approved.parentFolderId,
    );
    if (remote.id != approved.id ||
        remote.type != approved.type ||
        ((approved.versionId.isNotEmpty || approved.hasPayloadChunks) &&
            remote.versionIdentity != approved.versionIdentity)) {
      throw _deletionTargetChanged();
    }
    return remote;
  }

  @override
  Future<void> ensureTrashIndex() async {
    final index = await _indexForFolder(organessoniumTrashFolderId);
    _folderThreadId(index, organessoniumTrashFolderId);
  }

  final Map<String, RemoteSerialDescriptor> _standaloneTrashSerials = {};

  @override
  Future<Uint8List?> downloadTrashSerial(String folderId) async {
    if ((await ensureFolderIndex())[folderId] != null) {
      return downloadSerial(folderId);
    }
    String? before;
    while (true) {
      final messages = await _getMessagePage(
        settings.serialChannelId.trim(),
        before: before,
      );
      for (final message in messages) {
        if (!message.authorIsBot) {
          continue;
        }
        final envelope = SerialMessageEnvelope.tryParse(message.content);
        if (envelope == null || envelope.folderId != folderId) {
          continue;
        }
        final attachment = message.attachments
            .where((item) => item.fileName.toLowerCase().endsWith('.bin'))
            .firstOrNull;
        if (attachment == null) {
          continue;
        }
        final bytes = await _downloadAttachmentBytes(
          attachment.url,
          fallbackUrl: attachment.proxyUrl,
          expectedBytes: attachment.hasReportedSize ? attachment.size : null,
        );
        if (sha256.convert(bytes).toString() != envelope.sha256) {
          throw StateError('O serial da pasta está corrompido.');
        }
        final serial = await _serialTransport.decodeFolder(bytes);
        if (serial.folderId != folderId ||
            serial.kind != FolderSerialKind.folder) {
          throw StateError('O serial não corresponde à pasta de origem.');
        }
        _standaloneTrashSerials[folderId] = RemoteSerialDescriptor(
          serialId: folderId,
          messageId: message.id,
          sha256: envelope.sha256,
        );
        return bytes;
      }
      if (messages.length < 100) {
        return null;
      }
      before = messages.last.id;
    }
  }

  @override
  Future<void> synchronizeTrashSerials(Map<String, Uint8List> serials) async {
    final mappings = await ensureFolderIndex();
    for (final entry in serials.entries) {
      if (mappings[entry.key] != null || entry.key == favoritesSerialId) {
        await synchronizeSerials({entry.key: entry.value});
        continue;
      }
      final descriptor = _standaloneTrashSerials[entry.key];
      if (descriptor == null) {
        throw StateError(
          'O serial da origem não possui uma referência remota válida.',
        );
      }
      final serial = await _serialTransport.decodeFolder(entry.value);
      if (serial.folderId != entry.key) {
        throw const FormatException(
          'Serial identifier does not match payload.',
        );
      }
      if (descriptor.sha256 == sha256.convert(entry.value).toString()) {
        continue;
      }
      final bytes = _isRawSerial(entry.value)
          ? await _serialTransport.encode(
              const FolderSerialCodec().encodeFolder(serial, schemaVersion: 3),
            )
          : entry.value;
      final hash = sha256.convert(bytes).toString();
      final envelope = SerialMessageEnvelope.named(
        folderId: entry.key,
        folderName: serial.folderName,
        sha256: hash,
      );
      await _replaceBinaryAttachmentMessage(
        channelId: settings.serialChannelId.trim(),
        messageId: descriptor.messageId,
        content: envelope.encode(),
        fileName: _serialFileName(entry.key),
        bytes: bytes,
      );
      _standaloneTrashSerials[entry.key] = RemoteSerialDescriptor(
        serialId: entry.key,
        messageId: descriptor.messageId,
        sha256: hash,
      );
    }
  }

  Future<_TrashDocument> _readTrashMetadata(
    OrganessoniumFile summary, {
    _MutationTrace? trace,
  }) async {
    if (summary.namesMessageId.trim().isEmpty) {
      throw StateError(
        'Os metadados completos não foram encontrados; nenhuma exclusão foi realizada.',
      );
    }
    final index = await loadFolderIndex();
    final mappedThread = index[summary.parentFolderId]?.threadId ?? '';
    final channels = {
      if (mappedThread.isNotEmpty) mappedThread,
      settings.namesChannelId.trim(),
    };
    for (final channel in channels) {
      late final DiscordMessageDto message;
      try {
        if (trace == null) {
          message = await _getMessage(channel, summary.namesMessageId);
        } else {
          final exact = await _readMutationMessage(
            channel,
            summary.namesMessageId,
            trace,
          );
          if (exact == null) continue;
          message = exact;
        }
      } on DiscordRestException catch (error) {
        if (trace == null && error.statusCode == 404) {
          continue;
        }
        rethrow;
      }
      if (!message.authorIsBot) {
        continue;
      }
      final json = trace == null
          ? await _metadataService.readJsonMessage(
              content: message.content,
              attachments: _metadataAttachments(message),
              loadAttachment: _downloadMetadataAttachment,
            )
          : await _readMutationJson(message, trace);
      if (json == null ||
          (json['entryType'] != 'file' && json['entryType'] != 'folder')) {
        continue;
      }
      var entry = _metadataService
          .parseMap(json)
          .toOrganessoniumFile(metadataMessageId: message.id);
      if (entry.id != summary.id || entry.type != summary.type) {
        continue;
      }
      if (entry.parentFolderId != summary.parentFolderId) {
        throw StateError(
          'A pasta do item mudou no servidor. Atualize a lista antes de continuar.',
        );
      }
      if (entry.isFile && entry.sizeBytes > 0 && !entry.hasPayloadChunks) {
        throw StateError(
          'Os metadados não contêm os chunks; nenhuma exclusão foi realizada.',
        );
      }
      if (entry.isFolder) {
        entry = entry.copyWith(
          threadId: index[entry.id]?.threadId ?? summary.threadId,
        );
      }
      return (
        entry: entry.copyWith(path: summary.path),
        json: json,
        channelId: channel,
      );
    }
    throw StateError(
      'Os metadados completos não foram encontrados; nenhuma exclusão foi realizada.',
    );
  }

  @override
  Future<OrganessoniumFile> loadTrashEntry(OrganessoniumFile entry) async =>
      (await _readTrashMetadata(entry)).entry;

  @override
  Future<OrganessoniumFile> relocateTrashEntry(
    OrganessoniumFile entry, {
    required String destinationFolderId,
    required String destinationPath,
    required bool restore,
  }) async {
    if (!restore && destinationFolderId == organessoniumTrashFolderId) {
      await ensureTrashIndex();
    }
    return _runRelocation(
      entry,
      destinationFolderId: destinationFolderId,
      destinationPath: destinationPath,
      restore: restore,
    );
  }

  @override
  Future<OrganessoniumFile?> resumeTrashRelocation(
    OrganessoniumFile entry, {
    required bool restore,
  }) => _resumeTrashMove(entry, restore: restore);

  @override
  Future<void> recoverPendingTrashRelocations() {
    final running = _trashRecoveryTask;
    if (running != null) return running;
    late final Future<void> task;
    task = _recoverRelocations().whenComplete(() {
      if (identical(_trashRecoveryTask, task)) _trashRecoveryTask = null;
    });
    return _trashRecoveryTask = task;
  }

  @override
  Future<String?> downloadPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    final reference = file.thumbnailRef;
    final messageId = reference?.messageId ?? file.previewMessageId;
    if (file.threadId.isEmpty || messageId.isEmpty) {
      return null;
    }
    PreviewDiagnostics.instance.event(
      'metadata.resolve_start',
      key: file.id,
      fields: {'messageId': messageId},
    );
    final message = await _payloadMessages.get(
      file.threadId,
      messageId,
      () => _getMessage(file.threadId, messageId, decodeContent: false),
      cancelToken: cancelToken,
    );
    if (message.id != messageId) {
      throw const FormatException(
        'Discord returned a different thumbnail message.',
      );
    }
    PreviewDiagnostics.instance.event(
      'metadata.resolve_end',
      key: file.id,
      fields: {'attachments': message.attachments.length},
    );
    final candidates = reference == null
        ? message.attachments
        : message.attachments
              .where((a) => a.id == reference.attachmentId)
              .toList();
    if (candidates.length != 1) {
      // A folder serial only names the message. A shared message needs the
      // attachment ID from the full file metadata.
      if (reference == null &&
          file.status == OrganessoniumFileStatus.metadataOnly &&
          !file.encryption.isLegacy) {
        return null;
      }
      throw const FormatException(
        'Thumbnail has ambiguous or missing attachments.',
      );
    }

    final attachment = candidates.single;
    const inMemoryLimit = 2 * 1024 * 1024;
    if (!file.encryption.isLegacy) {
      if (attachment.hasReportedSize &&
          attachment.size > 0 &&
          attachment.size <= inMemoryLimit) {
        try {
          return await _downloadSmallEncryptedThumbnail(
            file: file,
            messageId: messageId,
            attachment: attachment,
            targetPath: targetPath,
            byteLimit: inMemoryLimit,
            onProgress: onProgress,
            cancelToken: cancelToken,
          );
        } on DiscordRestException catch (error) {
          if (!_isRetryableEncryptedDownloadError(error)) rethrow;
          _throwIfCancelled(cancelToken);
        }
      }
      return _downloadEncryptedPreview(
        file: file,
        targetPath: targetPath,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }

    final target = File(targetPath);
    final partial = File('$targetPath.${_newId(8)}.part');
    await target.parent.create(recursive: true);
    try {
      PreviewDiagnostics.instance.event(
        'disk.write_start',
        key: file.id,
        fields: {'expectedBytes': attachment.size},
      );
      await _downloadAttachment(
        attachment.url,
        partial.path,
        fallbackUrl: attachment.proxyUrl,
        expectedBytes: attachment.size,
        renewAttachment: reference == null
            ? null
            : () => _renewPayloadAttachment(
                file.threadId,
                messageId,
                reference.attachmentId,
                attachment.size,
                cancelToken,
              ),
        cancelToken: cancelToken,
        onReceiveProgress: (received, total) {
          final progress = total <= 0 ? 0.0 : received / total;
          onProgress?.call(
            progress.clamp(0, 1).toDouble(),
            _messages.downloadingPreview,
          );
        },
      );
      if (cancelToken?.isCancelled == true) {
        return null;
      }
      await partial.rename(targetPath);
      PreviewDiagnostics.instance.event(
        'disk.write_end',
        key: file.id,
        fields: {'bytes': await target.length()},
      );
      return targetPath;
    } finally {
      if (await partial.exists()) {
        await partial.delete();
      }
    }
  }

  Future<String> _downloadSmallEncryptedThumbnail({
    required OrganessoniumFile file,
    required String messageId,
    required DiscordAttachmentDto attachment,
    required String targetPath,
    required int byteLimit,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    await VideoNetworkPriority.wait(cancelToken);
    onProgress?.call(0, _messages.downloadingPreview);
    final ciphertext = await _downloadAttachmentBytes(
      attachment.url,
      fallbackUrl: attachment.proxyUrl,
      expectedBytes: attachment.size,
      byteLimit: byteLimit,
      cancelToken: cancelToken,
      renewAttachment: attachment.id.isEmpty
          ? null
          : () => _renewPayloadAttachment(
              file.threadId,
              messageId,
              attachment.id,
              attachment.size,
              cancelToken,
            ),
    );
    late final Uint8List plaintext;
    try {
      plaintext = await _thumbnailCryptoGate.run(
        () => _encryptionService.decryptBytes(
          ciphertext,
          fileId: file.id,
          metadata: file.encryption,
          expectedRole: EncryptionPayloadRole.preview,
          expectedChunkIndex: 1,
          expectedChunkCount: 1,
        ),
        cancelToken: cancelToken,
      );
    } on EncryptionKeyException catch (error) {
      throw _encryptionKeyFailure(file, error);
    }
    _throwIfCancelled(cancelToken);
    final partial = File('$targetPath.${_newId(8)}.part');
    await partial.parent.create(recursive: true);
    try {
      await partial.writeAsBytes(plaintext);
      _throwIfCancelled(cancelToken);
      await partial.rename(targetPath);
      onProgress?.call(1, _messages.downloadingPreview);
      return targetPath;
    } finally {
      await _deleteTemporaryPayload(partial);
    }
  }

  @override
  Future<String?> downloadVideoPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    final read = await _shared.beginRead(file, 'preview:${newStorageId()}');
    try {
      return await _downloadVideoPreview(
        file: file,
        targetPath: targetPath,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    } finally {
      await read?.close();
    }
  }

  Future<String?> _downloadVideoPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    final refs = file.videoPreviewChunkRefs;
    if (refs != null) {
      ChunkReference.validate(
        refs,
        legacyMessages: file.videoPreviewChunkMessageIds,
      );
    }
    final ids = refs != null
        ? ChunkReference.validate(refs).map((r) => r.messageId).toList()
        : file.videoPreviewChunkMessageIds.isNotEmpty
        ? file.videoPreviewChunkMessageIds
        : file.videoPreviewMessageId.isEmpty
        ? const <String>[]
        : <String>[file.videoPreviewMessageId];
    if (file.threadId.isEmpty || ids.isEmpty) {
      return null;
    }
    if (!file.encryption.isLegacy) {
      await _downloadEncryptedMessagePayloads(
        file: file,
        messageIds: ids,
        chunkRefs: refs,
        expectedSize: file.videoPreviewSizeBytes,
        targetPath: targetPath,
        role: EncryptionPayloadRole.videoPreview,
        label: _messages.downloadingVideo480p,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
      return targetPath;
    }
    await _downloadMessageIdsToFile(
      threadId: file.threadId,
      messageIds: ids,
      chunkRefs: refs,
      expectedSize: file.videoPreviewSizeBytes,
      targetPath: targetPath,
      label: _messages.downloadingVideo480p,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    return targetPath;
  }

  Future<String?> _downloadEncryptedPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (file.threadId.isEmpty || file.previewMessageId.isEmpty) {
      return null;
    }
    PreviewDiagnostics.instance.event(
      'metadata.resolve_start',
      key: file.id,
      fields: {'messageId': file.previewMessageId},
    );
    await _downloadEncryptedMessagePayloads(
      file: file,
      messageIds: <String>[file.previewMessageId],
      chunkRefs: file.thumbnailRef == null
          ? null
          : [
              ChunkReference(
                index: 0,
                messageId: file.thumbnailRef!.messageId,
                attachmentId: file.thumbnailRef!.attachmentId,
              ),
            ],
      targetPath: targetPath,
      role: EncryptionPayloadRole.preview,
      label: _messages.downloadingPreview,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    final target = File(targetPath);
    PreviewDiagnostics.instance.event(
      'disk.write_end',
      key: file.id,
      fields: {'bytes': await target.length()},
    );
    return targetPath;
  }

  Future<void> _downloadEncryptedMessagePayloads({
    required OrganessoniumFile file,
    required List<String> messageIds,
    required String targetPath,
    required EncryptionPayloadRole role,
    required String label,
    List<ChunkReference>? chunkRefs,
    int expectedSize = 0,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    final target = File(targetPath);
    await target.parent.create(recursive: true);
    final progress = _MonotonicTransferProgress(onProgress);
    final totalUnits = messageIds.length * 3 + 1;
    progress.report(0, _messages.readingAttachments, force: true);
    Object? lastError;

    for (var attempt = 1; attempt <= 3; attempt++) {
      Directory? attemptDirectory;
      try {
        final referenced = chunkRefs == null
            ? null
            : await _resolveChunkRefs(
                file.threadId,
                chunkRefs,
                cancelToken: cancelToken,
              );
        attemptDirectory = await Directory(
          p.join(
            target.parent.path,
            'organessonium_preview_decrypt_${file.id}_${_newId(8)}',
          ),
        ).create(recursive: true);
        final validatedOutput = File(
          p.join(attemptDirectory.path, 'validated-output.part'),
        );
        final sink = validatedOutput.openWrite();
        try {
          for (var index = 0; index < messageIds.length; index++) {
            _throwIfCancelled(cancelToken);
            late final DiscordAttachmentDto attachment;
            if (referenced != null) {
              final a = referenced[index];
              attachment = DiscordAttachmentDto(
                id: a.attachmentId,
                fileName: a.name,
                url: a.url,
                proxyUrl: a.proxyUrl,
                size: a.size,
              );
            } else {
              final message = await _getMessage(
                file.threadId,
                messageIds[index],
                cancelToken: cancelToken,
              );
              if (message.attachments.length != 1) {
                throw EncryptionFormatException(
                  'Encrypted preview chunk ${index + 1} is missing.',
                );
              }
              attachment = message.attachments.single;
            }
            progress.report(
              (index * 3 + 1) / totalUnits,
              _messages.readingAttachments,
              force: true,
            );
            final cipherFile = File(
              p.join(
                attemptDirectory.path,
                'cipher-${(index + 1).toString().padLeft(4, '0')}.bin',
              ),
            );
            await _downloadAttachment(
              attachment.url,
              cipherFile.path,
              fallbackUrl: attachment.proxyUrl,
              expectedBytes: attachment.size,
              renewAttachment: referenced == null
                  ? null
                  : () => _renewPayloadAttachment(
                      file.threadId,
                      referenced[index].messageId,
                      attachment.id,
                      attachment.size,
                      cancelToken,
                    ),
              cancelToken: cancelToken,
              attemptsPerUrl: 1,
              onReceiveProgress: (received, total) {
                final chunkProgress = total <= 0 ? 0.0 : received / total;
                progress.report(
                  (index * 3 + 1 + chunkProgress) / totalUnits,
                  label,
                );
              },
            );
            final downloadedSize = await cipherFile.length();
            if (downloadedSize <= 0 ||
                (attachment.size > 0 && downloadedSize < attachment.size)) {
              throw EncryptionSizeException(
                'Encrypted preview chunk ${index + 1} is incomplete.',
              );
            }
            progress.report((index * 3 + 2) / totalUnits, label, force: true);

            final plaintextFile = File(
              p.join(
                attemptDirectory.path,
                'plain-${(index + 1).toString().padLeft(4, '0')}.part',
              ),
            );
            try {
              await _encryptionService.decryptFile(
                source: cipherFile,
                destination: plaintextFile,
                fileId: file.id,
                metadata: file.encryption,
                expectedRole: role,
                expectedChunkIndex: index + 1,
                expectedChunkCount: messageIds.length,
              );
            } finally {
              await _deleteTemporaryPayload(cipherFile);
            }
            progress.report(
              (index * 3 + 2.5) / totalUnits,
              _messages.decryptingPreview,
              force: true,
            );
            await _concatenateFiles(sink, plaintextFile);
            progress.report(
              (index * 3 + 3) / totalUnits,
              _messages.rebuildingFile,
              force: true,
            );
          }
        } finally {
          await sink.close();
        }

        if (expectedSize > 0 &&
            await validatedOutput.length() != expectedSize) {
          throw const EncryptionSizeException(
            'Preview size does not match its metadata.',
          );
        }
        await _replaceWithValidatedFile(validatedOutput, target);
        progress.report(1, label, force: true);
        return;
      } catch (error) {
        if (_isCancelledDownload(error, cancelToken)) {
          rethrow;
        }
        if (error is EncryptionKeyException) {
          throw _encryptionKeyFailure(file, error);
        }
        if (!_isRetryableEncryptedDownloadError(error)) {
          rethrow;
        }
        lastError = error;
      } finally {
        if (attemptDirectory != null && await attemptDirectory.exists()) {
          await attemptDirectory.delete(recursive: true);
        }
      }
      if (attempt < 3) {
        await Future<void>.delayed(Duration(milliseconds: 180 * attempt));
      }
    }

    throw _encryptedDownloadFailure(file, lastError);
  }

  @override
  Future<OrganessoniumFile> replaceRegistryEntry(
    OrganessoniumFile oldEntry,
    OrganessoniumFile newEntry, {
    TransferProgress? onProgress,
    TransferRetryWait? onRetryWait,
    CancelToken? cancelToken,
  }) async {
    final previousParent = _registryParentId(oldEntry);
    final nextParent = _registryParentId(newEntry);
    if (previousParent != nextParent) {
      onProgress?.call(0.999999, _messages.uploadingMetadata);
      return _runRelocation(
        oldEntry.copyWith(parentFolderId: previousParent),
        destinationFolderId: nextParent,
        destinationPath: newEntry.path,
        replacement: newEntry.copyWith(parentFolderId: nextParent),
        cancelToken: cancelToken,
        onRetryWait: (reason, delay) {
          onRetryWait?.call(
            delay > Duration.zero ? DateTime.now().add(delay) : null,
          );
          onProgress?.call(0.999999, _uploadRetryMessage(reason, delay));
        },
      );
    }
    final trace = _MutationTrace(_debugLog);
    final source = await _readTrashMetadata(oldEntry, trace: trace);
    final claim = await _shared.claim(source.entry);
    try {
      final saved = await _replaceRegistryEntry(
        oldEntry,
        newEntry,
        source: source,
        trace: trace,
        onProgress: onProgress,
        onRetryWait: onRetryWait,
        cancelToken: cancelToken,
      );
      await _shared.publishFile(saved);
      return saved;
    } finally {
      await claim?.close();
    }
  }

  String _registryParentId(OrganessoniumFile entry) {
    final parent = entry.parentFolderId.trim();
    return parent.isEmpty ? organessoniumRootFolderId : parent;
  }

  OrganessoniumFile _applyLatestOrganizationChange(
    OrganessoniumFile previous,
    OrganessoniumFile requested,
    OrganessoniumFile latest,
  ) {
    if (!previous.isFile ||
        requested.contentIdentity != previous.contentIdentity ||
        requested.versionId != previous.versionId) {
      return requested;
    }
    // Organization edits must not republish a stale content snapshot.
    final reusable =
        latest.contentIdentity == previous.contentIdentity &&
        latest.versionId == previous.versionId;
    return latest.copyWith(
      name: requested.name != previous.name ? requested.name : latest.name,
      parentFolderId: requested.parentFolderId != previous.parentFolderId
          ? requested.parentFolderId
          : latest.parentFolderId,
      favorite: requested.favorite != previous.favorite
          ? requested.favorite
          : latest.favorite,
      path: requested.path,
      cacheLocalPath: reusable ? requested.cacheLocalPath : '',
      thumbnailPath: reusable ? requested.thumbnailPath : '',
      availableOffline: reusable && requested.availableOffline,
    );
  }

  bool _sameRegistryVersion(OrganessoniumFile a, OrganessoniumFile b) =>
      a.versionIdentity == b.versionIdentity &&
      a.contentIdentity == b.contentIdentity;

  Future<OrganessoniumFile> _replaceRegistryEntry(
    OrganessoniumFile oldEntry,
    OrganessoniumFile newEntry, {
    required _TrashDocument source,
    required _MutationTrace trace,
    TransferProgress? onProgress,
    TransferRetryWait? onRetryWait,
    CancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    onProgress?.call(0.999999, _messages.uploadingMetadata);
    final messageId = oldEntry.namesMessageId.trim();
    if (messageId.isEmpty) {
      throw StateError('Cannot replace an entry without its metadata message.');
    }
    final parentId = _registryParentId(oldEntry);
    final latest = source.entry;
    if (oldEntry.isFile && !_sameRegistryVersion(oldEntry, newEntry)) {
      if (newEntry.versionId.isNotEmpty &&
          newEntry.versionId != oldEntry.versionId &&
          latest.versionId == newEntry.versionId) {
        if (!_sameRegistryVersion(latest, newEntry)) {
          throw _registryRevisionConflict(trace);
        }
        await _archiveCompletedThread(
          latest.threadId,
          cancelToken: cancelToken,
          onRetryWait: onRetryWait,
        );
        return latest.copyWith(path: newEntry.path);
      }
      final observedHistory = latest.previousVersions;
      final expectedHistory = oldEntry.previousVersions;
      if (!_sameRegistryVersion(latest, oldEntry) ||
          observedHistory.length != expectedHistory.length ||
          observedHistory.indexed.any(
            (item) => !_sameRegistryVersion(item.$2, expectedHistory[item.$1]),
          )) {
        throw _registryRevisionConflict(trace);
      }
      // Keep organization changes made since the caller read the version.
      newEntry = newEntry.copyWith(
        name: newEntry.name == oldEntry.name ? latest.name : newEntry.name,
        favorite: newEntry.favorite == oldEntry.favorite
            ? latest.favorite
            : newEntry.favorite,
        uploadedAt: latest.uploadedAt,
      );
    } else {
      newEntry = _applyLatestOrganizationChange(oldEntry, newEntry, latest);
    }
    final updatedJson = _metadataService.mergeEntryJson(
      source.json,
      _metadataService.metadataFromFile(newEntry),
    );
    if (source.channelId != settings.namesChannelId.trim()) {
      await _verifyFolderWrite(parentId, source.channelId, updatedJson);
    }
    final renamingFolder = newEntry.isFolder && oldEntry.name != newEntry.name;
    final renameMapping = renamingFolder
        ? await _mappedFolderForRename(newEntry.id)
        : null;
    final baseHash = _trashDocumentHash(source.json);
    final updatedHash = _trashDocumentHash(updatedJson);
    final payload = await _metadataService.serializeJsonForDiscord(updatedJson);

    Future<_TrashDocument?> readCurrent() =>
        _readExactTrashDocument(source.channelId, messageId, trace);

    try {
      await _replaceMetadataMessage(
        channelId: source.channelId,
        messageId: messageId,
        payload: payload,
        cancelToken: cancelToken,
        retryTransient: false,
        beforeWrite: () async {
          final observed = await readCurrent();
          if (observed == null ||
              _trashDocumentHash(observed.json) != baseHash) {
            throw _registryRevisionConflict(trace);
          }
        },
        onRetryWait: (reason, delay) {
          onRetryWait?.call(
            delay > Duration.zero ? DateTime.now().add(delay) : null,
          );
          onProgress?.call(0.999999, _uploadRetryMessage(reason, delay));
        },
      );
    } on DiscordRestException catch (error) {
      final status = error.statusCode;
      if (status == 409) throw _registryRevisionConflict(trace);
      // A timeout or server error can occur after Discord accepted the PATCH.
      // Confirm that write by reading it back before any caller retries.
      if (status != null && status != 408 && status < 500) rethrow;
    }
    final confirmed = await readCurrent();
    if (confirmed == null ||
        _trashDocumentHash(confirmed.json) != updatedHash) {
      throw _registryRevisionConflict(trace);
    }
    trace.record('registry.revision.confirmed');
    if (renameMapping != null) {
      await _setFolderThreadTitle(renameMapping, newEntry.name);
    }
    if (newEntry.isFile &&
        newEntry.versionId.isNotEmpty &&
        oldEntry.versionId != newEntry.versionId) {
      await _archiveCompletedThread(
        newEntry.threadId,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
      );
    }
    return newEntry.copyWith(
      parentFolderId: parentId,
      namesMessageId: messageId,
      status: OrganessoniumFileStatus.available,
    );
  }

  LocalizedStateError _registryRevisionConflict(_MutationTrace trace) {
    trace.record('registry.revision.conflict');
    return LocalizedStateError(
      const AppFailure(AppFailureCode.discordRegistryRevisionConflict),
    );
  }

  Future<OrganessoniumFile> _addFolderEntry(
    OrganessoniumFile entry, {
    Map<String, dynamic>? completeJson,
    UploadTransferRecorder? transferRecorder,
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
  }) async {
    _throwIfCancelled(cancelToken);
    final metadata = _metadataService.metadataFromFile(entry);
    _metadataService.validate(metadata);
    final document = completeJson ?? metadata.toJson();
    final index = await ensureFolderIndex();
    final parentId = _registryParentId(entry);
    final channel = _folderThreadId(index, parentId);
    final id = await _publishFolderEntryOnce(
      entry,
      parentId,
      channel,
      document,
      recorder: transferRecorder,
      cancelToken: cancelToken,
      onRetryWait: onRetryWait,
    );
    return entry.copyWith(
      namesMessageId: id,
      status: OrganessoniumFileStatus.available,
    );
  }

  Future<DiscordChannelDto> _getChannel(String channelId) async {
    final response = await _request<Map<String, dynamic>>(
      () => _dio.get<Map<String, dynamic>>('channels/$channelId'),
    );
    return DiscordChannelDto.fromJson(response.data ?? {});
  }

  Future<List<_DiscordGuild>> _getCurrentGuilds() async {
    final response = await _request<List<dynamic>>(
      () => _dio.get<List<dynamic>>('users/@me/guilds'),
    );
    return (response.data ?? const [])
        .whereType<Map>()
        .map(
          (item) => _DiscordGuild.fromJson(
            item.map((key, value) => MapEntry(key.toString(), value)),
          ),
        )
        .where((guild) => guild.id.isNotEmpty)
        .toList();
  }

  Future<List<DiscordChannelDto>> _getGuildChannels(String guildId) async {
    final response = await _request<List<dynamic>>(
      () => _dio.get<List<dynamic>>('guilds/$guildId/channels'),
    );
    return (response.data ?? const [])
        .whereType<Map>()
        .map(
          (item) => DiscordChannelDto.fromJson(
            item.map((key, value) => MapEntry(key.toString(), value)),
          ),
        )
        .where((channel) => channel.id.isNotEmpty)
        .toList();
  }

  Future<DiscordChannelDto> _createGuildChannel(
    String guildId,
    String name,
    int type,
  ) async {
    final response = await _request<Map<String, dynamic>>(
      () => _dio.post<Map<String, dynamic>>(
        'guilds/$guildId/channels',
        data: {'name': name, 'type': type},
      ),
    );
    return DiscordChannelDto.fromJson(response.data ?? {});
  }

  DiscordChannelDto? _findStorageChannel(
    List<DiscordChannelDto> channels, {
    required String expectedName,
    required Set<int> validTypes,
  }) {
    final normalized = _normalizeChannelName(expectedName);
    for (final channel in channels) {
      if (!validTypes.contains(channel.type)) {
        continue;
      }
      if (_normalizeChannelName(channel.name) == normalized) {
        return channel;
      }
    }
    return null;
  }

  void _validateStorageChannels(
    DiscordChannelDto names,
    DiscordChannelDto forum,
    DiscordChannelDto foldersForum,
    DiscordChannelDto serial,
  ) {
    if (names.type != 0 && names.type != 5) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordNamesChannelType),
      );
    }
    if (forum.type != 15 && forum.type != 16) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordFilesChannelType),
      );
    }
    if (foldersForum.type != 15 && foldersForum.type != 16) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordFoldersChannelType),
      );
    }
    if (serial.type != 0 && serial.type != 5) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordSerialChannelType),
      );
    }
    final guildIds = {
      names.guildId,
      forum.guildId,
      foldersForum.guildId,
      serial.guildId,
    }..removeWhere((id) => id.isEmpty);
    if (guildIds.length > 1) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordChannelsDifferentServers),
      );
    }
  }

  String _normalizeChannelName(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
  }

  Future<List<DiscordMessageDto>> _getMessagePage(
    String channelId, {
    String? before,
    CancelToken? cancelToken,
    bool decodeContent = true,
    bool requireCompletePage = false,
    bool retryRateLimit = true,
    int limit = DiscordLimits.messagesPerPage,
  }) async {
    cancelToken ??= _SharedStorage.currentCancellation;
    var url = 'channels/$channelId/messages?limit=$limit';
    if (before != null && before.isNotEmpty) {
      url += '&before=$before';
    }
    final response = await _request<List<dynamic>>(
      () => _dio.get<List<dynamic>>(url, cancelToken: cancelToken),
      cancelToken: cancelToken,
      retryRateLimit: retryRateLimit,
    );
    final data = response.data;
    if (requireCompletePage &&
        (data == null ||
            data.length > limit ||
            data.any(
              (row) =>
                  row is! Map ||
                  row['id'] is! String ||
                  (row['id'] as String).isEmpty ||
                  row['content'] is! String ||
                  row['author'] is! Map ||
                  row['attachments'] is! List,
            ))) {
      throw const FormatException('Incomplete Discord message page.');
    }
    final messages = (data ?? const [])
        .whereType<Map>()
        .map(
          (item) => DiscordMessageDto.fromJson(
            item.map((key, value) => MapEntry(key.toString(), value)),
          ),
        )
        .toList();
    return decodeContent
        ? Future.wait(messages.map(_decodeRemoteMessage))
        : messages;
  }

  Future<DiscordMessageDto> _getMessage(
    String channelId,
    String messageId, {
    CancelToken? cancelToken,
    bool decodeContent = true,
  }) async {
    cancelToken ??= _SharedStorage.currentCancellation;
    final response = await _request<Map<String, dynamic>>(
      () => _dio.get<Map<String, dynamic>>(
        'channels/$channelId/messages/$messageId',
        cancelToken: cancelToken,
      ),
      cancelToken: cancelToken,
    );
    final message = DiscordMessageDto.fromJson(response.data ?? {});
    return decodeContent ? _decodeRemoteMessage(message) : message;
  }

  Future<DiscordMessageDto> _decodeRemoteMessage(
    DiscordMessageDto message,
  ) async {
    if (!message.authorIsBot || !message.content.trimLeft().startsWith('{')) {
      return message;
    }
    final json = await _metadataService.readJsonContent(message.content);
    if (json == null) {
      return message;
    }
    String content;
    if (json['entryType'] == 'payloadReference') {
      if (json['schemaVersion'] != 1 || json['content'] is! String) {
        throw const MetadataCodecException(MetadataError.invalidPlaintextJson);
      }
      content = json['content'] as String;
    } else {
      content = jsonEncode(json);
    }
    return DiscordMessageDto(
      id: message.id,
      content: content,
      authorIsBot: message.authorIsBot,
      attachments: message.attachments,
    );
  }

  bool _isRawSerial(List<int> bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x4f &&
      bytes[1] == 0x53 &&
      bytes[2] == 0x45 &&
      bytes[3] == 0x52;

  Future<String> _encodeRemoteContent(String content) {
    if (content.trimLeft().startsWith('{')) {
      final json = MetadataCodec.parseObject(content);
      if (MetadataCodec.declaresEncryption(json)) {
        return Future.value(content);
      }
      if (json['entryType'] == SerialMessageEnvelope.entryType) {
        if (SerialMessageEnvelope.tryParse(content) == null) {
          throw const FormatException('Invalid serial caption.');
        }
        return Future.value(content);
      }
      return _metadataService.codec.encode(jsonEncode(json));
    }
    return _metadataService.codec.encode(
      jsonEncode({
        'schemaVersion': 1,
        'entryType': 'payloadReference',
        'content': content,
      }),
    );
  }

  Future<DiscordMessageDto> _createMessage(
    String channelId,
    String content, {
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    bool retryTransient = true,
  }) async {
    final response = await _request<Map<String, dynamic>>(
      () => _dio.post<Map<String, dynamic>>(
        'channels/$channelId/messages',
        data: {'content': content},
        cancelToken: cancelToken,
      ),
      cancelToken: cancelToken,
      onRetryWait: onRetryWait,
      retryTransient: retryTransient,
    );
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<DiscordMessageDto> _createMetadataMessage(
    String channelId,
    MetadataSendPayload payload, {
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    bool retryTransient = true,
  }) async {
    if (_shared._journal == null && _shared.view.catalog.isEmpty) {
      return _createMetadataMessageUnleased(
        channelId,
        payload,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
        retryTransient: retryTransient,
      );
    }
    return _shared.withThread(
      channelId,
      () => _createMetadataMessageUnleased(
        channelId,
        payload,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
        retryTransient: retryTransient,
      ),
    );
  }

  Future<DiscordMessageDto> _createMetadataMessageUnleased(
    String channelId,
    MetadataSendPayload payload, {
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    required bool retryTransient,
  }) async {
    Future<DiscordMessageDto> send() async {
      if (!payload.usesAttachment) {
        return _createMessage(
          channelId,
          payload.content,
          cancelToken: cancelToken,
          onRetryWait: onRetryWait,
          retryTransient: retryTransient,
        );
      }
      return _sendTextAttachmentMessage(
        channelId: channelId,
        content: payload.content,
        fileName: payload.attachmentFileName,
        body: payload.attachmentBody,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
        retryTransient: retryTransient,
      );
    }

    try {
      return await send();
    } on DiscordRestException catch (error) {
      if (error.statusCode != 400 || !error.message.contains('50083')) {
        rethrow;
      }
      await _request<Map<String, dynamic>>(
        () => _dio.patch<Map<String, dynamic>>(
          'channels/$channelId',
          data: {'archived': false},
          cancelToken: cancelToken,
        ),
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
      );
      return send();
    }
  }

  Future<FolderIndexManifest> _mutateFolderIndex(
    FolderIndexManifest Function(FolderIndexManifest current) mutate,
  ) async {
    await ensureFolderIndex();
    return _queueFolderIndexWrite(() async {
      final current = _legacyFolderIndexMessageId != null
          ? await _readFolderIndex(strict: true)
          : _folderIndex ?? await _readFolderIndex();
      final next = mutate(current);
      _validateFolderIndex(next);
      final format =
          _folderIndexStorageFormat ??
          (_legacyFolderIndexMessageId == null
              ? _FolderIndexStorageFormat.mappingMessages
              : _FolderIndexStorageFormat.legacyManifest);
      if (format == _FolderIndexStorageFormat.legacyManifest) {
        final messageId = _legacyFolderIndexMessageId;
        final baseHash = _legacyFolderIndexHash;
        if (messageId == null || messageId.isEmpty) {
          throw const _FolderIndexInvalidException(
            'The legacy folder index does not have a manifest message ID.',
          );
        }
        // Confirm the converted set from Discord before retiring its source.
        await _writeFolderIndexMappings(current, next);
        final observed = await _readFolderIndex(strict: true);
        final confirmed = next.entries.values.every((entry) {
          if (entry.isFavorites && entry.threadId.isEmpty) return true;
          final mapping = observed[entry.folderId];
          return mapping != null &&
              mapping.namesMessageId.isNotEmpty &&
              _sameFolderIndexMapping(entry, mapping);
        });
        if (!confirmed ||
            (_legacyFolderIndexMessageId != null &&
                (_legacyFolderIndexMessageId != messageId ||
                    _legacyFolderIndexHash != baseHash))) {
          throw _folderIndexRevisionConflict();
        }
        if (_legacyFolderIndexMessageId != null) {
          await _retireLegacyFolderIndex(messageId, baseHash);
          return _readFolderIndex();
        }
        return observed;
      }
      final persisted = await _writeFolderIndexMappings(current, next);
      _folderIndex = persisted;
      _folderIndexStorageFormat = _FolderIndexStorageFormat.mappingMessages;
      _legacyFolderIndexMessageId = null;
      return persisted;
    });
  }

  LocalizedStateError _folderIndexRevisionConflict() => LocalizedStateError(
    const AppFailure(AppFailureCode.discordFolderIndexRevisionConflict),
  );

  Future<void> _retireLegacyFolderIndex(
    String id,
    String? confirmedHash,
  ) async {
    final trace = _MutationTrace(_debugLog);
    final channel = settings.namesChannelId.trim();
    final current = await _readMutationMessage(channel, id, trace);
    if (current == null) return;
    final json = current.authorIsBot
        ? await _readMutationJson(current, trace)
        : null;
    if (json == null || _trashDocumentHash(json) != confirmedHash) {
      throw _folderIndexRevisionConflict();
    }
    try {
      await _deleteMessage(channel, id, verifyMissing: true);
    } on DiscordRestException {
      if (await _readMutationMessage(channel, id, trace) != null) rethrow;
    }
  }

  Future<T> _queueFolderIndexWrite<T>(Future<T> Function() write) {
    final operation = _folderIndexWriteQueue.then((_) => write());
    _folderIndexWriteQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<FolderIndexManifest> _writeFolderIndexMappings(
    FolderIndexManifest current,
    FolderIndexManifest next,
  ) async {
    final persisted = <FolderIndexEntry>[];
    for (final entry in next.entries.values) {
      if (entry.folderId == favoritesSerialId &&
          entry.threadId.trim().isEmpty) {
        persisted.add(entry);
        continue;
      }
      final previous = current[entry.folderId];
      if (previous != null && previous.namesMessageId.isNotEmpty) {
        if (_sameFolderIndexMapping(previous, entry)) {
          persisted.add(
            entry.copyWith(namesMessageId: previous.namesMessageId),
          );
          continue;
        }
        final updated = entry.toMappingJson();
        final json = <String, dynamic>{
          ...?_folderIndexDocuments[entry.folderId],
          ...updated,
        };
        for (final field in ['threadId', 'serialMessageId', 'serialSha256']) {
          if (!updated.containsKey(field)) {
            json.remove(field);
          }
        }
        final message = await _replaceMetadataMessage(
          channelId: settings.namesChannelId.trim(),
          messageId: previous.namesMessageId,
          payload: await _metadataService.serializeJsonForDiscord(json),
        );
        _folderIndexDocuments[entry.folderId] = json;
        persisted.add(entry.copyWith(namesMessageId: message.id));
        continue;
      }
      persisted.add(await _createFolderIndexMapping(entry));
    }
    for (final entry in current.entries.values) {
      if (next[entry.folderId] == null && entry.namesMessageId.isNotEmpty) {
        await _deleteMessage(
          settings.namesChannelId.trim(),
          entry.namesMessageId,
        );
        _folderIndexDocuments.remove(entry.folderId);
      }
    }
    return FolderIndexManifest(persisted);
  }

  bool _sameFolderIndexMapping(FolderIndexEntry left, FolderIndexEntry right) {
    return left.folderId == right.folderId &&
        left.threadId == right.threadId &&
        left.serialMessageId == right.serialMessageId &&
        left.serialSha256 == right.serialSha256;
  }

  Future<FolderIndexEntry> _createFolderIndexMapping(
    FolderIndexEntry entry,
  ) async {
    final message = await _createMetadataMessage(
      settings.namesChannelId.trim(),
      await _metadataService.serializeJsonForDiscord(entry.toMappingJson()),
    );
    _folderIndexDocuments[entry.folderId] = Map<String, dynamic>.from(
      entry.toMappingJson(),
    );
    return entry.copyWith(namesMessageId: message.id);
  }

  Future<DiscordMessageDto> _replaceMetadataMessage({
    required String channelId,
    required String messageId,
    required MetadataSendPayload payload,
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    bool retryTransient = true,
    Future<void> Function()? beforeWrite,
  }) async {
    if (_shared._journal == null && _shared.view.catalog.isEmpty) {
      return _replaceMetadataMessageUnleased(
        channelId: channelId,
        messageId: messageId,
        payload: payload,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
        retryTransient: retryTransient,
        beforeWrite: beforeWrite,
      );
    }
    final result = await _shared.withThread(
      channelId,
      () => _replaceMetadataMessageUnleased(
        channelId: channelId,
        messageId: messageId,
        payload: payload,
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
        retryTransient: retryTransient,
        beforeWrite: beforeWrite,
      ),
    );
    _payloadMessages.invalidate(channelId, messageId);
    return result;
  }

  Future<DiscordMessageDto> _replaceMetadataMessageUnleased({
    required String channelId,
    required String messageId,
    required MetadataSendPayload payload,
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    required bool retryTransient,
    required Future<void> Function()? beforeWrite,
  }) async {
    Future<Response<Map<String, dynamic>>> replace() =>
        _request<Map<String, dynamic>>(
          () async {
            await beforeWrite?.call();
            _throwIfCancelled(cancelToken);
            final body = <String, Object?>{
              'content': payload.content,
              'allowed_mentions': {'parse': <String>[]},
              'attachments': [
                if (payload.usesAttachment)
                  {'id': '0', 'filename': payload.attachmentFileName},
              ],
            };
            final data = payload.usesAttachment
                ? FormData.fromMap({
                    'payload_json': jsonEncode(body),
                    'files[0]': MultipartFile.fromString(
                      payload.attachmentBody,
                      filename: payload.attachmentFileName,
                      contentType: DioMediaType('application', 'json'),
                    ),
                  })
                : body;
            return _dio.patch<Map<String, dynamic>>(
              'channels/$channelId/messages/$messageId',
              data: data,
              cancelToken: cancelToken,
            );
          },
          cancelToken: cancelToken,
          onRetryWait: onRetryWait,
          retryTransient: retryTransient,
        );
    late final Response<Map<String, dynamic>> response;
    try {
      response = await replace();
    } on DiscordRestException catch (error) {
      if (error.statusCode != 400 || !error.message.contains('50083')) {
        rethrow;
      }
      await _request<Map<String, dynamic>>(
        () => _dio.patch<Map<String, dynamic>>(
          'channels/$channelId',
          data: {'archived': false},
          cancelToken: cancelToken,
        ),
        cancelToken: cancelToken,
      );
      response = await replace();
    }
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<_CreatedForumPost> _createFolderIndexThread({
    required String folderId,
    required String parentFolderId,
    required String title,
    String? opaqueTitle,
    bool retryTransient = true,
  }) {
    return _createForumPost(
      forumId: settings.foldersForumId.trim(),
      title: title,
      content: jsonEncode(
        _folderHeaderDocument(folderId, parentFolderId, title),
      ),
      opaqueTitle: opaqueTitle ?? _folderThreadTitle(folderId, title),
      retryTransient: retryTransient,
    );
  }

  Future<_CreatedForumPost> _createForumPost({
    required String forumId,
    required String title,
    required String content,
    String? opaqueTitle,
    bool retryTransient = true,
  }) async {
    final encryptedContent = await _encodeRemoteContent(content);
    final useAttachment =
        encryptedContent.length > DiscordLimits.messageContentCharacters;
    final payload = {
      'name': opaqueTitle ?? _newId(32),
      'message': {
        'content': useAttachment ? 'metadata' : encryptedContent,
        'allowed_mentions': {'parse': <String>[]},
        if (useAttachment)
          'attachments': [
            {'id': '0', 'filename': 'metadata.json'},
          ],
      },
    };
    final response = await _request<Map<String, dynamic>>(
      () => _dio.post<Map<String, dynamic>>(
        'channels/$forumId/threads',
        data: useAttachment
            ? FormData.fromMap({
                'payload_json': jsonEncode(payload),
                'files[0]': MultipartFile.fromString(
                  encryptedContent,
                  filename: 'metadata.json',
                  contentType: DioMediaType('application', 'json'),
                ),
              })
            : payload,
      ),
      retryTransient: retryTransient,
    );
    final responseData = response.data ?? {};
    final message = responseData['message'];
    return _CreatedForumPost(
      threadId: DiscordChannelDto.fromJson(responseData).id,
      messageId: message is Map
          ? DiscordMessageDto.fromJson(
              message.map((key, value) => MapEntry(key.toString(), value)),
            ).id
          : '',
      message: message is Map
          ? DiscordMessageDto.fromJson(Map<String, dynamic>.from(message))
          : null,
    );
  }

  Future<DiscordMessageDto> _sendTextAttachmentMessage({
    required String channelId,
    required String content,
    required String fileName,
    required String body,
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    bool retryTransient = true,
  }) async {
    final response = await _request<Map<String, dynamic>>(
      () {
        final formData = FormData.fromMap({
          'payload_json': jsonEncode({
            'content': content,
            'attachments': [
              {'id': '0', 'filename': fileName},
            ],
          }),
          'files[0]': MultipartFile.fromString(
            body,
            filename: fileName,
            contentType: DioMediaType('application', 'json'),
          ),
        });
        return _dio.post<Map<String, dynamic>>(
          'channels/$channelId/messages',
          data: formData,
          cancelToken: cancelToken,
        );
      },
      cancelToken: cancelToken,
      onRetryWait: onRetryWait,
      retryTransient: retryTransient,
    );
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<DiscordMessageDto> _sendBinaryAttachmentMessage({
    required String channelId,
    required String content,
    required String fileName,
    required Uint8List bytes,
    bool retryTransient = true,
    String? nonce,
  }) async {
    final encryptedContent = await _encodeRemoteContent(content);
    final response = await _request<Map<String, dynamic>>(() {
      final formData = FormData.fromMap({
        'payload_json': jsonEncode({
          'content': encryptedContent,
          'nonce': ?nonce,
          if (nonce != null) 'enforce_nonce': true,
          'attachments': [
            {'id': '0', 'filename': fileName},
          ],
        }),
        'files[0]': MultipartFile.fromBytes(
          bytes,
          filename: fileName,
          contentType: DioMediaType('application', 'octet-stream'),
        ),
      });
      return _dio.post<Map<String, dynamic>>(
        'channels/$channelId/messages',
        data: formData,
      );
    }, retryTransient: retryTransient);
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<DiscordMessageDto> _replaceBinaryAttachmentMessage({
    required String channelId,
    required String messageId,
    required String content,
    required String fileName,
    required Uint8List bytes,
  }) async {
    final encryptedContent = await _encodeRemoteContent(content);
    final response = await _request<Map<String, dynamic>>(() {
      final formData = FormData.fromMap({
        'payload_json': jsonEncode({
          'content': encryptedContent,
          'attachments': [
            {'id': '0', 'filename': fileName},
          ],
        }),
        'files[0]': MultipartFile.fromBytes(
          bytes,
          filename: fileName,
          contentType: DioMediaType('application', 'octet-stream'),
        ),
      });
      return _dio.patch<Map<String, dynamic>>(
        'channels/$channelId/messages/$messageId',
        data: formData,
      );
    });
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<void> _deleteMessage(
    String channelId,
    String messageId, {
    bool verifyMissing = false,
  }) async {
    if (_shared._journal == null && _shared.view.catalog.isEmpty) {
      try {
        return await _deleteMessageUnleased(
          channelId,
          messageId,
          verifyMissing: verifyMissing,
        );
      } finally {
        _payloadMessages.invalidate(channelId, messageId);
      }
    }
    try {
      await _shared.withThread(
        channelId,
        () => _deleteMessageUnleased(
          channelId,
          messageId,
          verifyMissing: verifyMissing,
        ),
      );
    } finally {
      _payloadMessages.invalidate(channelId, messageId);
    }
  }

  Future<void> _deleteMessageUnleased(
    String channelId,
    String messageId, {
    required bool verifyMissing,
  }) async {
    Future<void> remove() => _request<void>(
      () => _dio.delete<void>('channels/$channelId/messages/$messageId'),
      retryTransient: !verifyMissing,
      retryRateLimit: !verifyMissing,
    );
    try {
      try {
        await remove();
      } on DiscordRestException catch (error) {
        if (verifyMissing ||
            error.statusCode != 400 ||
            !error.message.contains('50083')) {
          rethrow;
        }
        await _request<Map<String, dynamic>>(
          () => _dio.patch<Map<String, dynamic>>(
            'channels/$channelId',
            data: {'archived': false},
          ),
        );
        await remove();
      }
    } on DiscordRestException catch (error) {
      if (verifyMissing || error.statusCode != 404) {
        rethrow;
      }
    }
  }

  Future<void> _deleteChannel(String channelId) async {
    try {
      await _request<void>(() => _dio.delete<void>('channels/$channelId'));
    } on DiscordRestException catch (error) {
      if (error.statusCode != 404) {
        rethrow;
      }
    }
  }

  @override
  Future<void> archiveFolderThreads(Set<String> folderIds) async {
    final index = await ensureFolderIndex();
    for (final folderId in folderIds) {
      final threadId = index[folderId]?.threadId ?? '';
      if (threadId.isNotEmpty) {
        await _archiveCompletedThread(threadId);
      }
    }
  }

  Future<void> _archiveCompletedThread(
    String threadId, {
    CancelToken? cancelToken,
    TransferRetryWait? onRetryWait,
  }) async {
    if (_shared.view.catalog.values.any(
      (r) => r.json['threadId'] == threadId,
    )) {
      return;
    }
    try {
      await _request<Map<String, dynamic>>(
        () => _dio.patch<Map<String, dynamic>>(
          'channels/$threadId',
          data: {'archived': true},
          cancelToken: cancelToken,
        ),
        cancelToken: cancelToken,
        onRetryWait: (reason, delay) => onRetryWait?.call(
          delay > Duration.zero ? DateTime.now().add(delay) : null,
        ),
      );
    } catch (error, stackTrace) {
      if (cancelToken?.isCancelled == true) {
        rethrow;
      }
      // A published file stays successful even if this bot cannot archive its post.
      await _debugLog.log(
        'discord.upload.archive_error',
        fields: {'threadId': threadId},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<_CreatedForumPost> _createForumPostWithFile({
    required String forumId,
    required String title,
    required String content,
    required File file,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    _DiscordRetryWait? onRetryWait,
  }) async {
    final encryptedContent = await _encodeRemoteContent(content);
    final payload = {
      'name': title,
      'message': {
        'content': encryptedContent,
        'attachments': [
          {'id': '0', 'filename': p.basename(file.path)},
        ],
      },
    };
    final response = await _request<Map<String, dynamic>>(
      () async {
        final formData = await _fileFormData(payload: payload, file: file);
        return _dio.post<Map<String, dynamic>>(
          'channels/$forumId/threads',
          data: formData,
          cancelToken: cancelToken,
          onSendProgress: onSendProgress,
        );
      },
      cancelToken: cancelToken,
      onRetryWait: onRetryWait,
      retryTransient: false,
    );
    final responseData = response.data ?? {};
    final rawMessage = responseData['message'];
    final message = rawMessage is Map
        ? _payloadMessage(Map<String, dynamic>.from(rawMessage))
        : null;
    return _CreatedForumPost(
      threadId: DiscordChannelDto.fromJson(responseData).id,
      messageId: message?.id ?? '',
      message: message,
    );
  }

  Future<DiscordMessageDto> _sendFileMessage({
    required String channelId,
    required String content,
    required File file,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    _DiscordRetryWait? onRetryWait,
  }) async {
    final encryptedContent = await _encodeRemoteContent(content);
    final payload = {
      'content': encryptedContent,
      'attachments': [
        {'id': '0', 'filename': p.basename(file.path)},
      ],
    };
    final response = await _retryArchivedPayloadThread(
      channelId,
      () => _request<Map<String, dynamic>>(
        () async {
          final data = await _fileFormData(payload: payload, file: file);
          return _dio.post<Map<String, dynamic>>(
            'channels/$channelId/messages',
            data: data,
            cancelToken: cancelToken,
            onSendProgress: onSendProgress,
          );
        },
        cancelToken: cancelToken,
        onRetryWait: onRetryWait,
      ),
      cancelToken: cancelToken,
    );
    return DiscordMessageDto.fromJson(response.data ?? {});
  }

  Future<T> _retryArchivedPayloadThread<T>(
    String channel,
    Future<T> Function() send, {
    CancelToken? cancelToken,
  }) async {
    try {
      return await send();
    } on DiscordRestException catch (error) {
      final data = error.responseData;
      if (error.statusCode != 400 || data is! Map || data['code'] != 50083) {
        rethrow;
      }
      await _request(
        () => _dio.patch(
          'channels/$channel',
          data: {'archived': false},
          cancelToken: cancelToken,
        ),
        cancelToken: cancelToken,
      );
      return send();
    }
  }

  Future<FormData> _fileFormData({
    required Map<String, dynamic> payload,
    required File file,
  }) async {
    return FormData.fromMap({
      'payload_json': jsonEncode(payload),
      'files[0]': await MultipartFile.fromFile(
        file.path,
        filename: p.basename(file.path),
        contentType: DioMediaType('application', 'octet-stream'),
      ),
    });
  }

  Future<void> _downloadAttachment(
    String url,
    String targetPath, {
    String fallbackUrl = '',
    int expectedBytes = 0,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
    int attemptsPerUrl = 3,
    bool allowEmpty = false,
    bool requireExactSize = false,
    Future<DiscordAttachmentDto> Function()? renewAttachment,
  }) async {
    if (attemptsPerUrl < 1) {
      throw ArgumentError.value(attemptsPerUrl, 'attemptsPerUrl');
    }
    final primaryUrl = url.trim();
    final secondaryUrl = fallbackUrl.trim();
    final candidates = <String>{
      if (primaryUrl.isNotEmpty) primaryUrl,
      if (secondaryUrl.isNotEmpty) secondaryUrl,
    }.toList(growable: false);
    if (candidates.isEmpty) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordAttachmentUrlMissing),
      );
    }

    Object? lastError;
    var lastDownloadedSize = 0;
    var maxReportedBytes = 0;
    final target = File(targetPath);

    for (final candidate in candidates) {
      var attempt = 0;
      var rateLimitAttempt = 0;
      while (attempt < attemptsPerUrl) {
        _throwIfCancelled(cancelToken);
        await VideoNetworkPriority.wait(cancelToken);
        await _waitForRateLimit(cancelToken: cancelToken);
        if (await target.exists()) {
          await target.delete();
        }
        try {
          await DownloadDiagnostics.stage(
            DownloadStage.cdn,
            () => _cdnDio.download(
              candidate,
              targetPath,
              cancelToken: cancelToken,
              deleteOnError: true,
              options: Options(
                headers: const {
                  'Accept-Encoding': 'identity',
                  'Cache-Control': 'no-cache',
                },
              ),
              onReceiveProgress: (received, total) {
                if (received <= maxReportedBytes) {
                  return;
                }
                maxReportedBytes = received;
                onReceiveProgress?.call(
                  received,
                  expectedBytes > 0 ? expectedBytes : total,
                );
              },
            ),
          );
          _throwIfCancelled(cancelToken);
          lastDownloadedSize = await target.exists()
              ? await target.length()
              : 0;
          final complete =
              (lastDownloadedSize > 0 || allowEmpty) &&
              (requireExactSize
                  ? lastDownloadedSize == expectedBytes
                  : expectedBytes <= 0 || lastDownloadedSize >= expectedBytes);
          if (complete) {
            return;
          }
          lastError = StateError(
            expectedBytes > 0
                ? 'Unexpected Discord attachment size: $lastDownloadedSize/$expectedBytes bytes.'
                : 'Empty Discord attachment.',
          );
        } on DioException catch (error) {
          if (CancelToken.isCancel(error)) {
            rethrow;
          }
          lastError = error;
          if (error.type == DioExceptionType.badCertificate) break;
          if (renewAttachment != null &&
              [403, 404].contains(error.response?.statusCode)) {
            final renewed = await renewAttachment();
            return _downloadAttachment(
              renewed.url,
              targetPath,
              fallbackUrl: renewed.proxyUrl,
              expectedBytes: expectedBytes,
              cancelToken: cancelToken,
              onReceiveProgress: onReceiveProgress,
              attemptsPerUrl: attemptsPerUrl,
              allowEmpty: allowEmpty,
              requireExactSize: requireExactSize,
            );
          }
          if (error.response?.statusCode == 429) {
            if (rateLimitAttempt >= DiscordLimits.maxRateLimitRetries) {
              break;
            }
            rateLimitAttempt++;
            final delay = _rateLimitDelay(error.response);
            _pauseForRateLimit(delay);
            await _delayForRateLimit(delay, cancelToken);
            continue;
          }
        }

        attempt++;
        if (attempt < attemptsPerUrl) {
          await Future<void>.delayed(
            Duration(milliseconds: 180 * (attempt + 1)),
          );
        }
      }
    }

    if (await target.exists()) {
      await target.delete();
    }
    if (lastError is DioException) {
      throw DiscordRestException.fromDio(lastError);
    }
    throw LocalizedStateError(
      expectedBytes > 0
          ? AppFailure(AppFailureCode.discordAttachmentRetriesLength, [
              lastDownloadedSize,
              expectedBytes,
            ])
          : const AppFailure(AppFailureCode.discordAttachmentRetriesEmpty),
    );
  }

  Future<String?> _downloadMetadataAttachment(
    MetadataAttachmentReference attachment,
  ) async {
    final bytes = await _downloadAttachmentBytes(
      attachment.url,
      fallbackUrl: attachment.proxyUrl,
      expectedBytes: attachment.sizeBytes,
    );
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } on FormatException {
      throw const MetadataCodecException(MetadataError.invalidFormat);
    }
  }

  Future<Uint8List?> downloadMarkdownImage(
    OrganessoniumFile document,
    String reference,
    int byteLimit,
    CancelToken cancelToken,
  ) async {
    if (reference.length > 512) return null;
    final parts = reference.split('/');
    final id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
    if (parts.length != 5 ||
        !id.hasMatch(parts[0]) ||
        !RegExp(r'^\d{1,20}$').hasMatch(parts[3])) {
      return null;
    }
    final mode = switch (parts[1]) {
      'standard' => EncryptionMode.standard,
      'custom' => EncryptionMode.custom,
      _ => null,
    };
    if (mode == null) return null;
    final salt = utf8
        .decode(base64Url.decode(base64Url.normalize(parts[2])))
        .replaceAll('+', '-')
        .replaceAll('/', '_');
    final mime = utf8.decode(base64Url.decode(base64Url.normalize(parts[4])));
    final encryption = EncryptionMetadata(version: 1, mode: mode, salt: salt);
    if (!encryption.isValid || !mime.startsWith('image/')) return null;
    final threads = {
      document.threadId,
      for (final previous in document.previousVersions) previous.threadId,
    };
    for (final thread in threads) {
      _throwIfCancelled(cancelToken);
      if (!RegExp(r'^\d{1,20}$').hasMatch(thread)) continue;
      try {
        final message = await _getMessage(
          thread,
          parts[3],
          cancelToken: cancelToken,
        );
        if (!message.authorIsBot ||
            message.id != parts[3] ||
            message.attachments.length != 1) {
          return null;
        }
        final attachment = message.attachments.single;
        final bytes = await _downloadAttachmentBytes(
          attachment.url,
          fallbackUrl: attachment.proxyUrl,
          expectedBytes: attachment.hasReportedSize ? attachment.size : null,
          byteLimit: byteLimit + EncryptionService.minimumEnvelopeLength,
          cancelToken: cancelToken,
          renewAttachment:
              attachment.id.isNotEmpty && attachment.hasReportedSize
              ? () => _renewPayloadAttachment(
                  thread,
                  message.id,
                  attachment.id,
                  attachment.size,
                  cancelToken,
                )
              : null,
        );
        _throwIfCancelled(cancelToken);
        return _encryptionService.decryptBytes(
          bytes,
          fileId: parts[0],
          metadata: encryption,
          expectedRole: EncryptionPayloadRole.preview,
          expectedChunkIndex: 1,
          expectedChunkCount: 1,
        );
      } on DiscordRestException catch (error) {
        if (error.statusCode != 404) rethrow;
      }
    }
    return null;
  }

  Future<Uint8List> _downloadAttachmentBytes(
    String url, {
    String fallbackUrl = '',
    int? expectedBytes,
    int byteLimit = MetadataCryptoParameters.maxEnvelopeBytes,
    CancelToken? cancelToken,
    Future<DiscordAttachmentDto> Function()? renewAttachment,
  }) async {
    if (expectedBytes != null && expectedBytes > byteLimit) {
      throw const MetadataCodecException(MetadataError.tooLarge);
    }
    final primaryUrl = url.trim();
    final secondaryUrl = fallbackUrl.trim();
    if (primaryUrl.isEmpty && secondaryUrl.isEmpty) {
      throw StateError('Serial attachment URL is empty.');
    }

    Future<Uint8List> get(String target) async {
      _throwIfCancelled(cancelToken);
      final token = CancelToken();
      if (cancelToken != null) {
        unawaited(
          cancelToken.whenCancel.then((error) => token.cancel(error.error)),
        );
      }
      var oversized = false;
      try {
        final response = await _cdnDio.get<ResponseBody>(
          target,
          cancelToken: token,
          // Cancel the adapter as bytes arrive. Dio starts reading before the
          // caller can subscribe to the exposed stream.
          onReceiveProgress: (received, _) {
            if (received > byteLimit && !oversized) {
              oversized = true;
              token.cancel();
            }
          },
          options: Options(
            responseType: ResponseType.stream,
            receiveDataWhenStatusError: false,
          ),
        );
        final body = response.data;
        if (body == null) {
          throw const MetadataCodecException(MetadataError.invalidFormat);
        }
        final encoding = response.headers.value(Headers.contentEncodingHeader);
        final advertised = encoding == null || encoding == 'identity'
            ? int.tryParse(
                response.headers.value(Headers.contentLengthHeader) ?? '',
              )
            : null;
        final expected = expectedBytes != null && expectedBytes > 0
            ? expectedBytes
            : advertised;
        if (advertised != null && advertised > byteLimit) {
          token.cancel();
          throw const MetadataCodecException(MetadataError.tooLarge);
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in body.stream) {
          final length = bytes.length + chunk.length;
          if (length > byteLimit) {
            token.cancel();
            throw const MetadataCodecException(MetadataError.tooLarge);
          }
          if (expected != null && length > expected) {
            token.cancel();
            throw const MetadataCodecException(MetadataError.invalidFormat);
          }
          bytes.add(chunk);
        }
        if (bytes.isEmpty || (expected != null && bytes.length != expected)) {
          throw const MetadataCodecException(MetadataError.invalidFormat);
        }
        return bytes.takeBytes();
      } on DioException {
        if (oversized) {
          throw const MetadataCodecException(MetadataError.tooLarge);
        }
        rethrow;
      }
    }

    Future<Uint8List> getWithRateLimit(String target) async {
      var rateLimitAttempt = 0;
      while (true) {
        await _waitForRateLimit(cancelToken: cancelToken);
        try {
          return await get(target);
        } on DioException catch (error) {
          if (error.response?.statusCode != 429 ||
              rateLimitAttempt >= DiscordLimits.maxRateLimitRetries) {
            rethrow;
          }
          rateLimitAttempt++;
          final delay = _rateLimitDelay(error.response);
          _pauseForRateLimit(delay);
          await _delayForRateLimit(delay, cancelToken);
        }
      }
    }

    Future<Uint8List> readUrls() async {
      try {
        return await getWithRateLimit(
          primaryUrl.isEmpty ? secondaryUrl : primaryUrl,
        );
      } on DioException {
        _throwIfCancelled(cancelToken);
        if (primaryUrl.isNotEmpty &&
            secondaryUrl.isNotEmpty &&
            secondaryUrl != primaryUrl) {
          return await getWithRateLimit(secondaryUrl);
        }
        rethrow;
      }
    }

    try {
      return await readUrls();
    } on DioException catch (error) {
      _throwIfCancelled(cancelToken);
      if (renewAttachment != null &&
          const {403, 404}.contains(error.response?.statusCode)) {
        final renewed = await renewAttachment();
        return _downloadAttachmentBytes(
          renewed.url,
          fallbackUrl: renewed.proxyUrl,
          expectedBytes: expectedBytes,
          byteLimit: byteLimit,
          cancelToken: cancelToken,
        );
      }
      throw DiscordRestException.fromDio(error);
    }
  }

  Future<void> _downloadMessageIdsToFile({
    required String threadId,
    required List<String> messageIds,
    required String targetPath,
    required String label,
    List<ChunkReference>? chunkRefs,
    int expectedSize = 0,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    final output = File(targetPath);
    await output.parent.create(recursive: true);
    final tempDir = await Directory(
      p.join(output.parent.path, 'organessonium_preview_${_newId(8)}'),
    ).create(recursive: true);

    final progress = _MonotonicTransferProgress(onProgress);
    final totalUnits = messageIds.length * 3 + 1;
    progress.report(0, _messages.readingAttachments, force: true);
    final assembled = File(p.join(tempDir.path, 'assembled.part'));
    try {
      final referenced = chunkRefs == null
          ? null
          : await _resolveChunkRefs(
              threadId,
              chunkRefs,
              cancelToken: cancelToken,
            );
      final sink = assembled.openWrite();
      try {
        for (var i = 0; i < messageIds.length; i++) {
          late final DiscordAttachmentDto attachment;
          if (referenced != null) {
            final a = referenced[i];
            attachment = DiscordAttachmentDto(
              id: a.attachmentId,
              fileName: a.name,
              url: a.url,
              proxyUrl: a.proxyUrl,
              size: a.size,
            );
          } else {
            final message = await _getMessage(
              threadId,
              messageIds[i],
              cancelToken: cancelToken,
            );
            if (message.attachments.length != 1) {
              throw StateError('Preview chunk ${i + 1} is missing.');
            }
            attachment = message.attachments.single;
          }
          progress.report(
            (i * 3 + 1) / totalUnits,
            _messages.readingAttachments,
            force: true,
          );
          final target = File(
            p.join(tempDir.path, i.toString().padLeft(4, '0')),
          );
          await _downloadAttachment(
            attachment.url,
            target.path,
            fallbackUrl: attachment.proxyUrl,
            expectedBytes: attachment.size,
            cancelToken: cancelToken,
            onReceiveProgress: (received, total) {
              final chunkProgress = total <= 0 ? 0.0 : received / total;
              progress.report((i * 3 + 1 + chunkProgress) / totalUnits, label);
            },
          );
          progress.report((i * 3 + 2) / totalUnits, label, force: true);
          await _concatenateFiles(sink, target);
          await _deleteTemporaryPayload(target);
          progress.report(
            (i * 3 + 3) / totalUnits,
            _messages.rebuildingFile,
            force: true,
          );
        }
      } finally {
        await sink.close();
      }
      if (expectedSize > 0 && await assembled.length() != expectedSize) {
        throw const FormatException(
          'Preview size does not match its metadata.',
        );
      }
      await _replaceWithValidatedFile(assembled, output);
      progress.report(1, label, force: true);
    } finally {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  }

  Future<Response<T>> _request<T>(
    Future<Response<T>> Function() run, {
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
    bool retryTransient = true,
    bool retryRateLimit = true,
  }) async {
    var transientAttempt = 0;
    var rateLimitAttempt = 0;
    while (true) {
      _throwIfCancelled(cancelToken);
      try {
        return await runZoned(
          run,
          zoneValues: {
            DiscordRateLimiter.waitCallbackZoneKey: (Duration delay) {
              onRetryWait?.call(_DiscordRetryReason.rateLimit, delay);
            },
          },
        );
      } on DioException catch (error) {
        if (CancelToken.isCancel(error)) {
          rethrow;
        }
        if (error.response?.statusCode == 429) {
          if (!retryRateLimit ||
              rateLimitAttempt >= DiscordLimits.maxRateLimitRetries) {
            throw DiscordRestException.fromDio(error);
          }
          rateLimitAttempt++;
          final delay = _rateLimitDelay(error.response);
          await _waitForRetry(
            _DiscordRetryReason.rateLimit,
            delay,
            cancelToken,
            onRetryWait,
          );
          continue;
        }
        if (!retryTransient ||
            transientAttempt >= DiscordLimits.maxTransientRetries ||
            !_isTransientRequestFailure(error)) {
          throw DiscordRestException.fromDio(error);
        }
        final delay = Duration(milliseconds: 450 * (1 << transientAttempt));
        await _waitForRetry(
          _isTimeoutFailure(error)
              ? _DiscordRetryReason.timeout
              : _DiscordRetryReason.transientFailure,
          delay,
          cancelToken,
          onRetryWait,
        );
        transientAttempt++;
      }
    }
  }

  Future<void> _waitForRateLimit({
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
  }) async {
    while (true) {
      _throwIfCancelled(cancelToken);
      final delay = _rateLimitUntil.difference(DateTime.now());
      if (delay <= Duration.zero) {
        return;
      }
      await _waitForRetry(
        _DiscordRetryReason.rateLimit,
        delay,
        cancelToken,
        onRetryWait,
      );
    }
  }

  Future<void> _waitForRetry(
    _DiscordRetryReason reason,
    Duration delay,
    CancelToken? cancelToken,
    _DiscordRetryWait? onRetryWait,
  ) async {
    final until = DateTime.now().add(delay);
    var remaining = delay;
    while (remaining > Duration.zero) {
      onRetryWait?.call(reason, remaining);
      await _delayForRateLimit(
        onRetryWait != null && remaining > const Duration(seconds: 1)
            ? const Duration(seconds: 1)
            : remaining,
        cancelToken,
      );
      remaining = until.difference(DateTime.now());
    }
    _throwIfCancelled(cancelToken);
    onRetryWait?.call(reason, Duration.zero);
  }

  Future<void> _delayForRateLimit(
    Duration delay,
    CancelToken? cancelToken,
  ) async {
    if (delay <= Duration.zero) {
      return;
    }
    if (cancelToken == null) {
      await Future<void>.delayed(delay);
      return;
    }
    await Future.any<void>([
      Future<void>.delayed(delay),
      cancelToken.whenCancel.then<void>((error) => throw error),
    ]);
  }

  Duration _rateLimitDelay(Response<dynamic>? response) {
    return _retryAfter(response) + Duration(milliseconds: _random.nextInt(250));
  }

  void _pauseForRateLimit(Duration delay) {
    final until = DateTime.now().add(delay);
    if (until.isAfter(_rateLimitUntil)) {
      _rateLimitUntil = until;
    }
  }

  bool _isTransientRequestFailure(DioException error) {
    final status = error.response?.statusCode;
    if (status == 408 ||
        status == 425 ||
        status == 500 ||
        status == 502 ||
        status == 503 ||
        status == 504) {
      return true;
    }
    if (error.response != null) {
      return false;
    }
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.connectionError ||
      DioExceptionType.unknown => true,
      _ => false,
    };
  }

  bool _isTimeoutFailure(DioException error) {
    return error.response?.statusCode == 408 ||
        error.response?.statusCode == 504 ||
        error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.type == DioExceptionType.receiveTimeout;
  }

  String _uploadRetryMessage(_DiscordRetryReason reason, Duration delay) {
    if (delay <= Duration.zero) {
      return _messages.resumingDiscordUpload;
    }
    final seconds = max(1, (delay.inMilliseconds / 1000).ceil());
    return switch (reason) {
      _DiscordRetryReason.rateLimit => _messages.discordRateLimitRetry(seconds),
      _DiscordRetryReason.timeout => _messages.discordTimeoutRetry(seconds),
      _DiscordRetryReason.transientFailure => _messages.discordUnavailableRetry(
        seconds,
      ),
    };
  }

  void _throwIfCancelled(CancelToken? cancelToken) {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw cancelToken.cancelError!;
    }
  }

  Duration _retryAfter(Response<dynamic>? response) {
    final data = response?.data;
    if (data is Map && data['retry_after'] is num) {
      return Duration(
        milliseconds: max(250, ((data['retry_after'] as num) * 1000).round()),
      );
    }
    final header =
        response?.headers.value('retry-after') ??
        response?.headers.value('x-ratelimit-reset-after');
    final seconds = double.tryParse(header ?? '');
    if (seconds != null) {
      return Duration(milliseconds: max(250, (seconds * 1000).round()));
    }
    return DiscordLimits.rateLimitFallback;
  }

  String _newId(int length) {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    return List.generate(
      length,
      (_) => chars[random.nextInt(chars.length)],
    ).join();
  }

  Future<void> _concatenateFiles(IOSink sink, File part) async {
    await sink.addStream(part.openRead());
    await part.delete();
  }

  Future<void> _replaceWithValidatedFile(File source, File target) async {
    final expectedLength = await source.length();
    await target.parent.create(recursive: true);
    if (await target.exists()) {
      await target.delete();
    }
    try {
      File result;
      try {
        result = await source.rename(target.path);
      } on FileSystemException {
        result = await source.copy(target.path);
      }
      final actualLength = await result.length();
      if (actualLength != expectedLength) {
        throw FileSystemException(
          'Validated file copy was incomplete.',
          target.path,
        );
      }
    } catch (_) {
      if (await target.exists()) {
        await target.delete();
      }
      rethrow;
    }
  }

  String _authenticatedRecoveryPath(
    Directory targetDirectory,
    OrganessoniumFile file,
  ) {
    final safeName = PathRules.cleanFileName(file.name);
    final extension = p.extension(safeName);
    final stem = p.basenameWithoutExtension(safeName);
    final safeId = file.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return p.join(
      targetDirectory.path,
      '${safeId}_${stem}_authenticated_${_newId(6)}$extension',
    );
  }

  bool _isCancelledDownload(Object error, CancelToken? cancelToken) {
    return cancelToken?.isCancelled == true ||
        (error is DioException && CancelToken.isCancel(error));
  }

  bool _isRetryableEncryptedDownloadError(Object error) {
    if (error is DiscordRestException) {
      final status = error.statusCode;
      return status == null
          ? error.failure?.arguments.firstOrNull !=
                DioExceptionType.badCertificate.name
          : status == 408 || status >= 500;
    }
    if (error is DioException) {
      return error.type != DioExceptionType.badCertificate &&
          error.type != DioExceptionType.cancel;
    }
    return (error is ContentChecksumMismatch && error.part) ||
        error is EncryptionFormatException ||
        error is EncryptionSizeException;
  }

  EncryptionException _encryptedDownloadFailure(
    OrganessoniumFile file,
    Object? lastError,
  ) {
    if (lastError is EncryptionAuthenticationException) {
      if (file.encryption.mode == EncryptionMode.custom) {
        return EncryptionAuthenticationException(
          'Authentication failed. Verify that the correct custom key was imported.',
          failure: const AppFailure(
            AppFailureCode.downloadCustomKeyAuthenticationFailed,
          ),
        );
      }
      return EncryptionAuthenticationException(
        'Authentication failed. The encrypted content is corrupted or was tampered with.',
        failure: const AppFailure(AppFailureCode.downloadAuthenticationFailed),
      );
    }
    return EncryptionFormatException(
      'The encrypted content could not be downloaded and validated after 3 complete attempts.',
      failure: const AppFailure(
        AppFailureCode.downloadEncryptedValidationFailed,
      ),
    );
  }

  EncryptionKeyException _encryptionKeyFailure(
    OrganessoniumFile file,
    EncryptionKeyException original,
  ) {
    if (file.encryption.mode != EncryptionMode.custom) {
      return original;
    }
    return EncryptionKeyException(
      'The custom key required by this file is unavailable. Import the correct recovery file.',
      failure: const AppFailure(AppFailureCode.downloadCustomKeyRequired),
    );
  }

  Future<EncryptionMetadata> _newUploadEncryptionMetadata() async {
    final salt = _encryptionService.generateFileSalt();
    if (settings.fileEncryptionMode != 'custom') {
      return EncryptionMetadata(
        version: EncryptionService.envelopeVersion,
        mode: EncryptionMode.standard,
        salt: salt,
      );
    }

    final provider = _activeCustomEncryptionKeyIdProvider;
    if (provider == null) {
      throw const EncryptionKeyException(
        'No custom encryption key provider is configured.',
      );
    }

    late final String keyId;
    try {
      keyId = (await provider())?.trim() ?? '';
    } catch (_) {
      throw const EncryptionKeyException(
        'The active custom encryption key could not be loaded.',
      );
    }
    if (keyId.isEmpty) {
      throw const EncryptionKeyException(
        'Custom encryption is selected, but no active key is configured.',
      );
    }
    return EncryptionMetadata(
      version: EncryptionService.envelopeVersion,
      mode: EncryptionMode.custom,
      salt: salt,
      keyId: keyId,
    );
  }

  Future<File> _encryptUploadPayload({
    required File source,
    required Directory directory,
    required String fileId,
    required EncryptionMetadata encryption,
    required EncryptionPayloadRole role,
    required int chunkIndex,
    required int chunkCount,
    required String fileName,
  }) {
    final destination = File(p.join(directory.path, fileName));
    return _serializeUploadPayloadPreparation(
      () => _encryptionService.encryptFile(
        source: source,
        destination: destination,
        fileId: fileId,
        metadata: encryption,
        role: role,
        chunkIndex: chunkIndex,
        chunkCount: chunkCount,
      ),
    );
  }

  Future<T> _serializeUploadPayloadPreparation<T>(
    Future<T> Function() operation, {
    CancelToken? cancelToken,
  }) => UploadDiagnostics.measure(
    UploadStage.preparationGate,
    () => UploadPreparationGate.run(
      () => UploadDiagnostics.measure(UploadStage.encryption, operation),
      cancelToken: cancelToken ?? _SharedStorage.currentCancellation,
    ),
  );

  Future<void> _deleteTemporaryPayload(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // The enclosing upload directory is deleted after the operation.
    }
  }

  String _payloadContent(String fileId, String role, int part, int total) {
    return 'file:$fileId role:$role chunk:$part/$total encryption:v1';
  }

  int _uploadPartCount(int length) {
    if (length <= 0) {
      return 1;
    }
    final maximumPartBytes = EncryptionService.maximumPlaintextLength;
    return (length + maximumPartBytes - 1) ~/ maximumPartBytes;
  }

  double _sendProgress(int sent, int total) {
    if (total <= 0) {
      return 0;
    }
    return (sent / total).clamp(0, 1).toDouble();
  }

  String _cacheFileName(OrganessoniumFile file) {
    final safeName = PathRules.cleanFileName(file.name);
    final prefix = file.payloadCacheKey;
    final safePrefix = prefix.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return '${safePrefix}_$safeName';
  }

  AppLocalizations get _messages =>
      _transferMessages?.call() ?? appMessages(settings.language);
}

class _MonotonicTransferProgress {
  _MonotonicTransferProgress(this._onProgress, {this.onBytes});

  final TransferProgress? _onProgress;
  final void Function(int)? onBytes;
  final Stopwatch _emitClock = Stopwatch()..start();
  double _lastProgress = -1;
  String _lastMessage = '';
  int _lastBytes = 0;

  void report(
    double value,
    String message, {
    bool force = false,
    int? bytesReceived,
  }) {
    final requested = value.clamp(0, 1).toDouble();
    final next = requested < _lastProgress ? _lastProgress : requested;
    final stageChanged = message != _lastMessage;
    final bytes = max(_lastBytes, bytesReceived ?? 0);
    if (next == _lastProgress && !stageChanged && bytes == _lastBytes) {
      return;
    }
    if (!force &&
        !stageChanged &&
        next - _lastProgress < 0.005 &&
        _emitClock.elapsedMilliseconds < 120) {
      return;
    }
    _lastProgress = next;
    _lastMessage = message;
    _lastBytes = bytes;
    onBytes?.call(bytes);
    _emitClock
      ..reset()
      ..start();
    _onProgress?.call(next, message);
  }
}

class _LinearUploadProgress {
  _LinearUploadProgress(this._onProgress, {required this.totalUnits})
    : assert(totalUnits > 0);

  final TransferProgress? _onProgress;
  int totalUnits;
  int _completedUnits = 0;
  bool _unitOpen = false;
  int _openUnits = 1;
  double _lastProgress = -1;
  String _lastMessage = '';
  final Stopwatch _emitClock = Stopwatch()..start();

  void begin(String message, {int units = 1}) {
    assert(!_unitOpen);
    _unitOpen = true;
    _openUnits = units;
    _emit(_completedUnits / totalUnits, message, force: true);
  }

  void update(double fraction, String message) {
    if (!_unitOpen) {
      begin(message);
    }
    final unitProgress = fraction.clamp(0, 1).toDouble();
    _emit((_completedUnits + unitProgress * _openUnits) / totalUnits, message);
  }

  void complete(String message, {bool allowComplete = false}) {
    if (!_unitOpen) {
      begin(message);
    }
    _completedUnits = (_completedUnits + _openUnits)
        .clamp(0, totalUnits)
        .toInt();
    _unitOpen = false;
    _emit(
      _completedUnits / totalUnits,
      message,
      allowComplete: allowComplete,
      force: true,
    );
  }

  void reportConcurrent(double inFlightUnits, String message) {
    _emit((_completedUnits + inFlightUnits) / totalUnits, message);
  }

  void skip(int units) {
    if (units <= 0) {
      return;
    }
    _completedUnits = (_completedUnits + units).clamp(0, totalUnits).toInt();
    _unitOpen = false;
  }

  void _emit(
    double value,
    String message, {
    bool allowComplete = false,
    bool force = false,
  }) {
    var next = value.clamp(0, 1).toDouble();
    if (!allowComplete && next >= 1) {
      next = 0.999999;
    }
    if (next < _lastProgress) {
      next = _lastProgress;
    }
    final stageChanged = message != _lastMessage;
    if (next == _lastProgress && !stageChanged) {
      return;
    }
    if (!force &&
        !stageChanged &&
        next - _lastProgress < 0.005 &&
        _emitClock.elapsedMilliseconds < 120) {
      return;
    }
    _lastProgress = next;
    _lastMessage = message;
    _emitClock
      ..reset()
      ..start();
    _onProgress?.call(next, message);
  }
}

class DiscordRestException implements Exception, LocalizableFailure {
  const DiscordRestException(
    this.message, {
    this.statusCode,
    this.responseData,
    this.failure,
  });

  final String message;
  final int? statusCode;
  final Object? responseData;
  @override
  final AppFailure? failure;

  factory DiscordRestException.fromDio(DioException error) {
    final response = error.response;
    final status = response?.statusCode;
    if (status == 401) {
      return DiscordRestException(
        'Invalid or expired token.',
        statusCode: status,
        failure: const AppFailure(AppFailureCode.discordInvalidToken),
      );
    }
    if (status == 429) {
      return DiscordRestException(
        'Discord temporarily rate-limited the bot.',
        statusCode: status,
        failure: const AppFailure(AppFailureCode.discordTemporarilyRateLimited),
      );
    }
    if (status == null) {
      final details = error.type.name;
      return DiscordRestException(
        'Network failure: $details',
        failure: AppFailure(AppFailureCode.discordNetworkFailure, [details]),
      );
    }
    final data = response?.data;
    final code = data is Map && data['code'] is int
        ? data['code'] as int
        : null;
    final description = code == null ? '$status' : '$status ($code)';
    return DiscordRestException(
      'Discord HTTP $description',
      statusCode: status,
      responseData: data,
      failure: AppFailure(AppFailureCode.discordHttpFailure, [description]),
    );
  }

  @override
  String toString() => message;
}

class _MetadataMessageNotFoundException extends DiscordRestException {
  const _MetadataMessageNotFoundException(super.message)
    : super(statusCode: 404);
}

class _FolderIndexNotFoundException extends DiscordRestException {
  const _FolderIndexNotFoundException(super.message, {super.failure})
    : super(statusCode: 404);
}

class _FolderIndexMappingNotFoundException extends DiscordRestException {
  const _FolderIndexMappingNotFoundException(super.message, {super.failure})
    : super(statusCode: 404);
}

/// A missing, mismatched or damaged serial reference that may be rebuilt.
class DiscordSerialReferenceException extends DiscordRestException {
  const DiscordSerialReferenceException(
    super.message, {
    super.statusCode,
    required AppFailure super.failure,
  });
}

class _FolderIndexInvalidException extends DiscordRestException {
  const _FolderIndexInvalidException(super.message, {super.failure})
    : super(statusCode: 409);
}

class DiscordSetupException implements Exception, LocalizableFailure {
  const DiscordSetupException(this.message, {this.failure});

  final String message;
  @override
  final AppFailure? failure;

  @override
  String toString() => message;
}

class DiscordChannelsNotFoundException extends DiscordSetupException {
  const DiscordChannelsNotFoundException(super.message, {super.failure});
}

class _DiscordGuild {
  const _DiscordGuild({required this.id, required this.name});

  final String id;
  final String name;

  factory _DiscordGuild.fromJson(Map<String, dynamic> json) {
    return _DiscordGuild(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
    );
  }
}

class _StorageChannelMatch {
  const _StorageChannelMatch(
    this.guildId,
    this.names,
    this.forum,
    this.foldersForum,
    this.serial,
  );

  final String guildId;
  final DiscordChannelDto names;
  final DiscordChannelDto forum;
  final DiscordChannelDto foldersForum;
  final DiscordChannelDto serial;
}

class _CreatedForumPost {
  const _CreatedForumPost({
    required this.threadId,
    required this.messageId,
    this.message,
  });

  final String threadId;
  final String messageId;
  final DiscordMessageDto? message;
}

class _Part {
  const _Part({
    required this.index,
    required this.messageId,
    required this.url,
    required this.proxyUrl,
    required this.name,
    required this.size,
    this.attachmentId = '',
  });

  final int index;
  final String messageId;
  final String url;
  final String proxyUrl;
  final String name;
  final int size;
  final String attachmentId;
}
