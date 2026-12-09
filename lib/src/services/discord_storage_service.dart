import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../models/app_settings.dart';
import '../models/folder_index.dart';
import '../models/organessonium_file.dart';
import '../models/video_stream_source.dart';
import '../models/persistent_transfer_state.dart';
import 'maintenance_metadata_snapshot.dart';
import 'transfer_recorder.dart';

typedef TransferProgress = void Function(double progress, String message);
typedef TransferRetryWait = void Function(DateTime? retryAt);
typedef VideoPreviewPreparation =
    Future<File?> Function(void Function(double progress) onProgress);
typedef RegistryLoadProgress =
    void Function(int scannedMessages, int foundEntries);
typedef RegistryReadError = void Function(String messageId, Object error);

abstract interface class DiscordMaintenanceStorage {
  Future<void> runJanitor({
    required List<PersistentTransferState> transfers,
    required bool Function() shouldYield,
    bool Function()? shouldDeferRepairs,
    MaintenanceMetadataSnapshot? metadataSnapshot,
  });
}

abstract interface class SharedStorageTransport {
  Set<String> get pendingStorageCleanupFileIds;
  Future<T> withUploadProducer<T>(
    Future<T> Function() action, {
    CancelToken? cancelToken,
  });
  Future<void> recoverSharedStorage(List<PersistentTransferState> transfers);
  Future<void> cancelSharedTransfer(PersistentTransferState transfer);
}

class RemoteSerialDescriptor {
  const RemoteSerialDescriptor({
    required this.serialId,
    required this.sha256,
    this.messageId = '',
  });

  final String serialId;
  final String sha256;
  final String messageId;
}

abstract interface class VideoStreamingStorage {
  Future<VideoStreamSource> openVideoStream({
    required OrganessoniumFile file,
    required bool lowQuality,
    CancelToken? cancelToken,
  }) =>
      Future.error(UnsupportedError('Native video streaming is unavailable.'));

  Future<String> refreshVideoChunk({
    required VideoStreamSource source,
    required int index,
    CancelToken? cancelToken,
  }) =>
      Future.error(UnsupportedError('Native video streaming is unavailable.'));
}

abstract class DiscordStorageService {
  Future<void> validateSettings(AppSettings settings);

  Future<FolderIndexManifest> ensureFolderIndex();

  Future<FolderIndexManifest> loadFolderIndex({bool force = false});

  Future<List<OrganessoniumFile>> loadFolderEntries({
    required String folderId,
    RegistryLoadProgress? onProgress,
    RegistryReadError? onReadError,
  });

  /// Streams one folder for search without retaining unrelated file metadata.
  Future<void> scanFolderEntries({
    required String folderId,
    required void Function(OrganessoniumFile entry) onEntry,
    Set<String> knownMessageIds = const {},
    bool Function()? shouldCancel,
  }) async {
    for (final entry in await loadFolderEntries(folderId: folderId)) {
      if (shouldCancel?.call() == true) return;
      if (knownMessageIds.contains(entry.namesMessageId)) continue;
      onEntry(entry);
    }
  }

  Future<OrganessoniumFile> loadEntryDetails({
    required String namesMessageId,
    String parentFolderId = 'root',
  });

  Future<Map<String, RemoteSerialDescriptor>> loadSerialCatalog({
    bool force = false,
  });

  Future<Uint8List?> downloadSerial(String serialId, {String? expectedSha256});

  Future<void> synchronizeSerials(
    Map<String, Uint8List> serials, {
    Set<String> removedSerialIds = const <String>{},
  });

  /// Restores pending publications for the configured serial channel.
  Future<void> recoverPendingSerialPublications({
    required bool Function() shouldYield,
  }) async {}

  Future<OrganessoniumFile> createFolder(
    OrganessoniumFile folder, {
    bool publishSerial = true,
  });

  /// Resumes creations saved for this configuration at safe write boundaries.
  Future<void> recoverPendingFolderCreations({
    required bool Function() shouldYield,
  }) async {}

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
  });

  Future<String> downloadFile({
    required OrganessoniumFile file,
    required Directory targetDirectory,
    TransferProgress? onProgress,
    DownloadTransferRecorder? transferRecorder,
    CancelToken? cancelToken,
    bool forImagePreview = false,
  });

  Future<void> deleteEntry(OrganessoniumFile file);

  Future<void> ensureTrashIndex();

  Future<Uint8List?> downloadTrashSerial(String folderId) =>
      downloadSerial(folderId);

  Future<void> synchronizeTrashSerials(Map<String, Uint8List> serials) =>
      synchronizeSerials(serials);

  /// Always hydrates recovery data from the current metadata message.
  Future<OrganessoniumFile> loadTrashEntry(OrganessoniumFile entry);

  /// Resumes a previously recorded move when the source locator still matches.
  Future<OrganessoniumFile?> resumeTrashRelocation(
    OrganessoniumFile entry, {
    required bool restore,
  }) async => null;

  /// Replays pending metadata moves for the current storage configuration.
  Future<void> recoverPendingTrashRelocations() async {}

  /// Confirms the destination metadata before removing the source reference.
  Future<OrganessoniumFile> relocateTrashEntry(
    OrganessoniumFile entry, {
    required String destinationFolderId,
    required String destinationPath,
    required bool restore,
  });

  Future<String?> downloadPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  });

  Future<String?> downloadVideoPreview({
    required OrganessoniumFile file,
    required String targetPath,
    TransferProgress? onProgress,
    CancelToken? cancelToken,
  });

  Future<OrganessoniumFile> replaceRegistryEntry(
    OrganessoniumFile oldEntry,
    OrganessoniumFile newEntry, {
    TransferProgress? onProgress,
    TransferRetryWait? onRetryWait,
    CancelToken? cancelToken,
  });

  Future<void> archiveFolderThreads(Set<String> folderIds) async {}
}
