import '../features/library/domain/library_storage_summary.dart';
import '../models/folder_index.dart';
import '../models/organessonium_file.dart';

class AuditedSerialFolder {
  AuditedSerialFolder({
    required this.mapping,
    required this.revision,
    required this.parentFolderId,
    required this.name,
    required this.entries,
  });

  final FolderIndexEntry mapping;
  final String revision, parentFolderId, name;
  final List<OrganessoniumFile> entries;
}

class MaintenanceIndexAudit {
  const MaintenanceIndexAudit({
    required this.completedAt,
    required this.folders,
    required this.files,
    required this.filesWithPayload,
    required this.duplicateRecords,
    required this.wrongDestinations,
    required this.orphanRecords,
    required this.serialDifferences,
    required this.unverified,
    required this.pendingOperations,
    required this.journalMessages,
    this.serialsRepaired = 0,
    this.serialsPending = 0,
    this.itemsFound = 0,
  });

  final DateTime completedAt;
  final int folders, files, filesWithPayload;
  final int duplicateRecords, wrongDestinations, orphanRecords;
  final int serialDifferences, unverified, pendingOperations;
  final int? journalMessages;
  final int serialsRepaired, serialsPending, itemsFound;
}

enum MaintenanceAuditPhase {
  preparing,
  readingMetadata,
  repairingSerials,
  checkingSerials,
  listingThreads,
  checkingThreads,
}

class MaintenanceAuditProgress {
  const MaintenanceAuditProgress({
    this.phase = MaintenanceAuditPhase.preparing,
    this.processed = 0,
    this.total = 0,
    this.items = 0,
    this.files = 0,
    this.storedBytes = 0,
    this.metadataMessages = 0,
    this.serialsRepaired = 0,
    this.serialsPending = 0,
  });

  final MaintenanceAuditPhase phase;
  final int processed, total, items, files, storedBytes, metadataMessages;
  final int serialsRepaired, serialsPending;
}

/// Compact references from complete reads in the current maintenance pass.
/// These observations are for the audit only and never authorize deletion.
class MaintenanceMetadataSnapshot {
  MaintenanceMetadataSnapshot({this.onProgress});

  final void Function(MaintenanceAuditProgress)? onProgress;
  final _folders =
      <String, ({String threadId, MaintenanceMetadataReferences references})>{};
  final _seenItems = <String>{};
  final _messagesByFolder = <String, int>{};
  final _updateClock = Stopwatch()..start();
  var _phase = MaintenanceAuditPhase.preparing;
  var _processed = 0;
  var _total = 0;
  var _files = 0;
  var _storedBytes = 0;
  var _metadataMessages = 0;
  final _checkedSerials = <String>{};
  final _pendingSerials = <String>{};
  var _serialsRepaired = 0;

  int get serialsRepaired => _serialsRepaired;
  int get serialsPending => _pendingSerials.length;

  int get itemsFound => _seenItems.length;

  bool hasSerialOutcome(String folderId) =>
      _checkedSerials.contains(folderId) || _pendingSerials.contains(folderId);

  void markSerialPending(String folderId) => _pendingSerials.add(folderId);

  void markSerialChecked(String folderId, {bool repaired = false}) {
    _checkedSerials.add(folderId);
    _pendingSerials.remove(folderId);
    if (repaired) _serialsRepaired++;
  }

  void beginPhase(MaintenanceAuditPhase phase, {int total = 0}) {
    _phase = phase;
    _processed = 0;
    _total = total;
    _reportProgress(immediate: true);
  }

  void observeEntry(OrganessoniumFile entry) {
    if (onProgress == null ||
        !_seenItems.add(libraryEntryIdentity(entry.isFolder, entry.id)) ||
        !entry.isFile) {
      return;
    }
    _files++;
    _storedBytes += entry.storedSizeBytes;
  }

  void metadataPageRead(String folderId, int scanned) {
    final previous = _messagesByFolder[folderId] ?? 0;
    if (scanned > previous) {
      _messagesByFolder[folderId] = scanned;
      _metadataMessages += scanned - previous;
    }
    _reportProgress();
  }

  void finishUnit() {
    _processed++;
    _reportProgress(immediate: _processed == _total);
  }

  void _reportProgress({bool immediate = false}) {
    if (onProgress == null ||
        (!immediate && _updateClock.elapsedMilliseconds < 120)) {
      return;
    }
    _updateClock.reset();
    onProgress!(
      MaintenanceAuditProgress(
        phase: _phase,
        processed: _processed,
        total: _total,
        items: _seenItems.length,
        files: _files,
        storedBytes: _storedBytes,
        metadataMessages: _metadataMessages,
        serialsRepaired: serialsRepaired,
        serialsPending: serialsPending,
      ),
    );
  }

  void record(
    String folderId,
    String threadId,
    List<OrganessoniumFile> entries,
  ) {
    final references = MaintenanceMetadataReferences();
    for (final entry in entries) {
      references.add(entry);
    }
    _folders[folderId] = (threadId: threadId, references: references);
  }

  MaintenanceMetadataReferences? forMapping(FolderIndexEntry mapping) {
    final observed = _folders[mapping.folderId];
    return observed?.threadId == mapping.threadId ? observed?.references : null;
  }
}

class MaintenanceMetadataReferences {
  final folderIds = <String>{};
  final folders = <String, OrganessoniumFile>{};
  final entries = <String, String>{};
  final files =
      <
        String,
        ({
          String threadId,
          List<String> messages,
          Map<String, Set<String>> attachments,
        })
      >{};
  final messages = <String, Set<String>>{};
  final attachments = <String, Map<String, Set<String>>>{};

  void add(OrganessoniumFile entry) {
    entries.putIfAbsent(entry.id, () => entry.namesMessageId);
    if (entry.isFolder) {
      folderIds.add(entry.id);
      folders.putIfAbsent(entry.id, () => entry);
      return;
    }
    final chunks = <String, Set<String>>{};
    for (final ref in entry.chunkRefs ?? const []) {
      chunks.putIfAbsent(ref.messageId, () => {}).add(ref.attachmentId);
    }
    files.putIfAbsent(
      entry.id,
      () => (
        threadId: entry.threadId,
        messages: entry.chunkRefs == null ? entry.chunkMessageIds : const [],
        attachments: chunks,
      ),
    );
    for (final version in [entry, ...entry.previousVersions]) {
      if (version.threadId.isEmpty) continue;
      messages.putIfAbsent(version.threadId, () => {}).addAll([
        ...version.chunkMessageIds,
        if (version.previewMessageId.isNotEmpty) version.previewMessageId,
        if (version.videoPreviewMessageId.isNotEmpty)
          version.videoPreviewMessageId,
        ...version.videoPreviewChunkMessageIds,
      ]);
      final byMessage = attachments.putIfAbsent(version.threadId, () => {});
      for (final ref in [
        ...?version.chunkRefs,
        ...?version.videoPreviewChunkRefs,
      ]) {
        byMessage.putIfAbsent(ref.messageId, () => {}).add(ref.attachmentId);
      }
      if (version.thumbnailRef case final thumbnail?) {
        byMessage
            .putIfAbsent(thumbnail.messageId, () => {})
            .add(thumbnail.attachmentId);
      }
    }
  }

  void merge(MaintenanceMetadataReferences other) {
    folderIds.addAll(other.folderIds);
    folders.addAll(other.folders);
    files.addAll(other.files);
    for (final entry in other.messages.entries) {
      messages.putIfAbsent(entry.key, () => {}).addAll(entry.value);
    }
    for (final thread in other.attachments.entries) {
      final byMessage = attachments.putIfAbsent(thread.key, () => {});
      for (final message in thread.value.entries) {
        byMessage.putIfAbsent(message.key, () => {}).addAll(message.value);
      }
    }
  }
}
