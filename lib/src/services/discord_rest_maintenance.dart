part of 'discord_rest_storage_service.dart';

extension _DiscordMaintenance on DiscordRestStorageService {
  Future<void> _runJanitor(
    List<PersistentTransferState> transfers,
    bool Function() shouldYield,
    MaintenanceMetadataSnapshot? metadataSnapshot,
    bool Function()? shouldDeferRepairs,
  ) async {
    bool repairsBlocked() =>
        shouldYield() || shouldDeferRepairs?.call() == true;
    if (shouldYield()) return;
    final index = await loadFolderIndex();
    final protectedThreads = {
      for (final transfer in transfers.where((t) => !t.isTerminal))
        if (transfer.threadId.isNotEmpty) transfer.threadId,
    };
    final references = MaintenanceMetadataReferences();
    final referenced = references.messages;
    final exactAttachments = references.attachments;
    final folderIds = references.folderIds;
    final registered = <String>{};
    final locations = <String, ({String thread, String message})>{};
    final ambiguous = <String>{};
    final verifiedHeaders = <String>{};
    final observedMessages = <String, Set<String>>{};
    final observedAttachments = <String, Map<String, Set<String>>>{};
    var orphanMetadata = 0;
    var orphanPayloads = 0;
    var archived = 0;
    var reusedFolderReads = 0;
    var duplicateRecords = 0;
    var wrongDestinations = 0;
    var serialDifferences = metadataSnapshot?.serialsPending ?? 0;
    var unverified = 0;
    var completeRegistry = true;

    metadataSnapshot?.beginPhase(
      MaintenanceAuditPhase.checkingSerials,
      total: index.entries.values
          .where(
            (mapping) =>
                mapping.folderId != storageJournalFolderId &&
                !mapping.isFavorites,
          )
          .length,
    );

    // Inspect every mapped folder, including Trash and disconnected folders.
    // Keep unreadable records distinct from confirmed inconsistent records.
    for (final mapping in index.entries.values) {
      if (shouldYield()) return;
      if (mapping.folderId == storageJournalFolderId || mapping.isFavorites) {
        if (mapping.folderId == storageJournalFolderId) {
          if (await _hasFolderHeader(mapping)) {
            verifiedHeaders.add(mapping.folderId);
          } else {
            wrongDestinations++;
          }
        }
        continue;
      }
      final verified = metadataSnapshot?.forMapping(mapping);
      final folder = verified ?? MaintenanceMetadataReferences();
      var complete = true;
      try {
        if (await _hasFolderHeader(mapping)) {
          verifiedHeaders.add(mapping.folderId);
        } else {
          wrongDestinations++;
          complete = false;
        }
        if (verified != null) {
          reusedFolderReads++;
        } else {
          await for (final message in _shared.allMessages(mapping.threadId)) {
            if (shouldYield()) return;
            if (!message.authorIsBot || message.id == mapping.threadId) {
              continue;
            }
            try {
              var data = await _shared.json(message);
              if (data?['entryType'] == 'syncRevision' &&
                  data?['payload'] is Map) {
                data = Map<String, dynamic>.from(data!['payload'] as Map);
              }
              if (data?['entryType'] != 'file' &&
                  data?['entryType'] != 'folder') {
                wrongDestinations++;
                complete = false;
                continue;
              }
              final entry = _metadataService
                  .parseMap(data!)
                  .toOrganessoniumFile(metadataMessageId: message.id);
              if (entry.parentFolderId != mapping.folderId) {
                wrongDestinations++;
                complete = false;
                continue;
              }
              if (folder.entries.containsKey(entry.id)) {
                duplicateRecords++;
                ambiguous.add(entry.id);
                complete = false;
              }
              folder.add(entry);
              metadataSnapshot?.observeEntry(entry);
            } catch (_) {
              unverified++;
              complete = false;
            }
          }
        }
      } on DiscordRestException catch (error) {
        if (error.statusCode != 404) rethrow;
        orphanMetadata++;
        complete = false;
      }
      references.merge(folder);
      completeRegistry &= complete;
      orphanMetadata += folder.folderIds
          .where((id) => index[id] == null)
          .length;
      for (final id in folder.entries.keys) {
        if (!registered.add(id)) {
          duplicateRecords++;
          ambiguous.add(id);
        }
        locations[id] = (
          thread: mapping.threadId,
          message: folder.entries[id]!,
        );
      }
      if (shouldYield()) return;
      if (metadataSnapshot?.hasSerialOutcome(mapping.folderId) == true) {
        // The repair pass already authenticated or flagged this generation.
      } else if (mapping.serialMessageId.isEmpty) {
        serialDifferences++;
      } else if (complete) {
        try {
          final bytes = await _downloadMappedSerial(mapping.folderId, mapping);
          final serial = await _serialTransport.decodeFolder(bytes);
          if (serial.folderId != mapping.folderId ||
              serial.kind != FolderSerialKind.folder ||
              serial.children.length != folder.entries.length ||
              serial.children.any(
                (child) =>
                    child.parentFolderId != mapping.folderId ||
                    folder.entries[child.id] != child.namesMessageId,
              )) {
            serialDifferences++;
          }
        } on DiscordSerialReferenceException {
          serialDifferences++;
        } on DiscordRestException catch (error) {
          if (error.statusCode == 404) {
            serialDifferences++;
          } else {
            unverified++;
          }
        } catch (_) {
          unverified++;
        }
      }
      metadataSnapshot?.finishUnit();
    }
    for (final mapping in index.entries.values) {
      if (![
            organessoniumRootFolderId,
            organessoniumSynchronizedRootFolderId,
            organessoniumTrashFolderId,
            storageJournalFolderId,
            favoritesSerialId,
          ].contains(mapping.folderId) &&
          !folderIds.contains(mapping.folderId)) {
        orphanMetadata++;
      }
    }
    if (shouldYield()) return;
    metadataSnapshot?.beginPhase(MaintenanceAuditPhase.listingThreads);
    final journalMapping = index[storageJournalFolderId];
    if (journalMapping == null ||
        verifiedHeaders.contains(storageJournalFolderId)) {
      final token = CancelToken();
      _janitorJournalRead = token;
      try {
        await runZoned(
          () => _shared.locked(() => _shared.refresh()),
          zoneValues: {_SharedStorage.cancellationZone: token},
        );
      } on DioException catch (error) {
        if (CancelToken.isCancel(error)) return;
        rethrow;
      } finally {
        _janitorJournalRead = null;
      }
    }
    for (final record in _shared.view.references.values) {
      if (record.json['state'] != 'live') {
        continue;
      }
      if (record.text('scope').startsWith('file:')) {
        final fileId = record.text('fileId');
        final location = locations[fileId];
        if (location == null && completeRegistry) {
          orphanMetadata++;
        } else if (location != null &&
            !ambiguous.contains(fileId) &&
            (location.thread != record.json['metadataThreadId'] ||
                location.message != record.json['metadataMessageId'])) {
          wrongDestinations++;
        }
        continue;
      }
      for (final payload in record.json['payloads'] as List? ?? const []) {
        if (payload is! Map) continue;
        final thread = payload['threadId']?.toString() ?? '';
        if (thread.isEmpty) continue;
        protectedThreads.add(thread);
      }
    }
    for (final row in _shared.view.catalog.values) {
      if ((row.json['members'] as List).any(
        (m) => (m['pendingVersions'] as List).isNotEmpty,
      )) {
        protectedThreads.add(row.text('threadId'));
      }
    }

    final threads = <String, Map<String, dynamic>>{};
    final active = await _request<Map<String, dynamic>>(
      () => _dio.get('guilds/${settings.guildId}/threads/active'),
    );
    void collect(dynamic values) {
      for (final thread in values as List? ?? const []) {
        if (thread is Map &&
            [
              settings.appsForumId,
              settings.foldersForumId,
            ].contains(thread['parent_id']?.toString())) {
          threads[thread['id'].toString()] = Map<String, dynamic>.from(thread);
        }
      }
    }

    collect(active.data?['threads']);
    for (final forum in {settings.appsForumId, settings.foldersForumId}) {
      String? before;
      do {
        if (shouldYield()) return;
        final page = await _request<Map<String, dynamic>>(
          () => _dio.get(
            'channels/$forum/threads/archived/public',
            queryParameters: {'limit': 100, 'before': ?before},
          ),
        );
        final values = page.data?['threads'] as List? ?? const [];
        collect(values);
        if (page.data?['has_more'] != true || values.isEmpty) break;
        final next =
            values.last['thread_metadata']?['archive_timestamp'] as String?;
        if (next == null || next == before) {
          throw const FormatException('Thread pagination did not advance.');
        }
        before = next;
      } while (true);
    }

    final mappingsByThread = {
      for (final mapping in index.entries.values) mapping.threadId: mapping,
    };
    final poolThreads = _shared.view.catalog.values
        .map((r) => r.text('threadId'))
        .toSet();
    final missingReferencedThreads = referenced.keys
        .where((id) => !threads.containsKey(id))
        .toList(growable: false);
    metadataSnapshot?.beginPhase(
      MaintenanceAuditPhase.checkingThreads,
      total: threads.length + missingReferencedThreads.length,
    );
    for (final entry in threads.entries) {
      if (shouldYield()) return;
      final id = entry.key;
      final mapping = mappingsByThread[id];
      if (mapping != null &&
          verifiedHeaders.contains(mapping.folderId) &&
          !ambiguous.contains(mapping.folderId) &&
          !protectedThreads.contains(id)) {
        final folderId = mapping.folderId;
        final label =
            references.folders[folderId]?.name ??
            (const {
                  organessoniumRootFolderId,
                  organessoniumTrashFolderId,
                  organessoniumSynchronizedRootFolderId,
                  storageJournalFolderId,
                }.contains(folderId)
                ? folderId
                : null);
        if (label != null &&
            entry.value['name'] != _folderThreadTitle(folderId, label)) {
          try {
            final folder = references.folders[folderId];
            final parent = folder == null ? null : index[folder.parentFolderId];
            final actual = folder == null || parent == null
                ? null
                : await _readExactTrashDocument(
                    parent.threadId,
                    folder.namesMessageId,
                    _MutationTrace(_debugLog),
                  );
            if (!repairsBlocked() &&
                (folder == null ||
                    (verifiedHeaders.contains(folder.parentFolderId) &&
                        actual?.entry.id == folderId &&
                        actual?.entry.name == label &&
                        actual?.entry.parentFolderId ==
                            folder.parentFolderId))) {
              final live = await _mappedFolderForRename(folderId);
              if (!repairsBlocked() && live.threadId == id) {
                await _setFolderThreadTitle(live, label);
              }
            }
          } catch (error, stackTrace) {
            await _debugLog.log(
              'index.title.repair_pending',
              error: error,
              stackTrace: stackTrace,
            );
          }
        }
      }
      var recognized =
          mappingsByThread.containsKey(id) ||
          referenced.containsKey(id) ||
          poolThreads.contains(id);
      if (!recognized) {
        try {
          final first = await _getMessage(id, id);
          if (first.authorIsBot) {
            final control = await _shared.json(first);
            recognized =
                control?['entryType'] == 'storageControl' ||
                control?['entryType'] == folderIndexHeaderEntryType ||
                RegExp(r'^file:[a-zA-Z0-9_-]+ role:').hasMatch(first.content);
          }
        } on DiscordRestException catch (error) {
          if (error.statusCode != 404) rethrow;
        }
      }
      if (!recognized) {
        metadataSnapshot?.finishUnit();
        continue;
      }
      // Recent remote activity may belong to another client. Defer it.
      final snowflake = BigInt.tryParse(
        entry.value['last_message_id']?.toString() ?? id,
      );
      final recent =
          snowflake != null &&
          DateTime.now().millisecondsSinceEpoch -
                  ((snowflake >> 22).toInt() + 1420070400000) <
              120000;
      if (entry.value['parent_id']?.toString() == settings.appsForumId) {
        final missingMessages = {...?referenced[id]};
        final byMessage = exactAttachments[id] ?? const <String, Set<String>>{};
        final missingAttachments = {
          for (final message in byMessage.entries)
            for (final attachment in message.value)
              '${message.key}/$attachment',
        };
        await for (final message in _shared.allMessages(id)) {
          if (shouldYield()) return;
          if (!message.authorIsBot || message.attachments.isEmpty) continue;
          if (referenced[id]?.contains(message.id) == true) {
            observedMessages.putIfAbsent(id, () => {}).add(message.id);
          }
          missingMessages.remove(message.id);
          final exact = byMessage[message.id];
          final legacy = referenced[id]?.contains(message.id) == true;
          for (final attachment in message.attachments) {
            missingAttachments.remove('${message.id}/${attachment.id}');
            if (exact?.contains(attachment.id) == true) {
              observedAttachments
                  .putIfAbsent(id, () => {})
                  .putIfAbsent(message.id, () => {})
                  .add(attachment.id);
            }
            // Legacy references identify a whole message; exact V2 references
            // identify individual attachments. Both remain supported.
            if (exact == null ? !legacy : !exact.contains(attachment.id)) {
              orphanPayloads++;
            }
          }
        }
        if (recent || protectedThreads.contains(id)) {
          unverified += missingMessages.length + missingAttachments.length;
        } else {
          orphanMetadata += missingMessages.length + missingAttachments.length;
        }
      }
      if (!recent &&
          !protectedThreads.contains(id) &&
          entry.value['thread_metadata']?['archived'] != true &&
          await _archiveIdleThread(id, repairsBlocked)) {
        archived++;
      }
      metadataSnapshot?.finishUnit();
    }
    for (final thread in missingReferencedThreads) {
      if (shouldYield()) return;
      try {
        await _request(() => _dio.get('channels/$thread'));
      } on DiscordRestException catch (error) {
        if (error.statusCode != 404) rethrow;
        orphanMetadata++;
      }
      metadataSnapshot?.finishUnit();
    }
    if (shouldYield()) return;
    final localMutations = await _shared.local.intents(_trashMoveScope);
    final localStorage = await _shared.local.intents(
      _shared.account,
      prefix: 'registry_post_',
    );
    final filesWithPayload = references.files.values.where((file) {
      if (file.messages.isEmpty && file.attachments.isEmpty) return false;
      return file.messages.every(
            (id) => observedMessages[file.threadId]?.contains(id) == true,
          ) &&
          file.attachments.entries.every(
            (entry) =>
                observedAttachments[file.threadId]?[entry.key]?.containsAll(
                  entry.value,
                ) ==
                true,
          );
    }).length;
    _latestIndexAudit = MaintenanceIndexAudit(
      completedAt: DateTime.now(),
      folders: verifiedHeaders
          .where((id) => id != storageJournalFolderId)
          .length,
      files: references.files.length,
      filesWithPayload: filesWithPayload,
      duplicateRecords: duplicateRecords,
      wrongDestinations: wrongDestinations,
      orphanRecords: orphanMetadata,
      serialDifferences: serialDifferences,
      itemsFound:
          metadataSnapshot?.itemsFound ??
          references.files.length + references.folders.length,
      serialsRepaired: metadataSnapshot?.serialsRepaired ?? 0,
      serialsPending: metadataSnapshot?.serialsPending ?? 0,
      unverified: unverified,
      journalMessages:
          threads[index[storageJournalFolderId]?.threadId]?['message_count']
              as int?,
      pendingOperations:
          transfers.where((transfer) => !transfer.isTerminal).length +
          localMutations.values
              .where((intent) => intent['phase'] != 'completed')
              .length +
          localStorage.length +
          _shared.view.mutations.length +
          _shared.view.cleanups.keys
              .where((id) => !_shared.view.applied.contains(id))
              .length,
    );
    await _debugLog.writeBatch([
      {
        'ts': DateTime.now().toUtc().toIso8601String(),
        'event': 'maintenance.complete',
        'archivedThreads': archived,
        'reusedFolderReads': reusedFolderReads,
        'orphanMetadataCandidates': orphanMetadata,
        'orphanPayloadCandidates': orphanPayloads,
        'duplicateRecords': duplicateRecords,
        'wrongDestinations': wrongDestinations,
        'serialDifferences': serialDifferences,
        'unverified': unverified,
        'filesWithPayload': filesWithPayload,
      },
    ]);
  }

  Future<bool> _archiveIdleThread(
    String id,
    bool Function() shouldYield,
  ) async {
    final key = '${_shared.account}/$id';
    if (shouldYield() ||
        _shared._producers > 0 ||
        _SharedStorage._leases.containsKey(key)) {
      return false;
    }
    final done = Completer<void>();
    final lease = _ThreadWriters()
      ..ready = Future<void>.value()
      ..closing = done.future;
    _SharedStorage._leases[key] = lease;
    try {
      if (shouldYield()) return false;
      await _request(
        () => _dio.patch('channels/$id', data: {'archived': true}),
      );
      return true;
    } finally {
      if (identical(_SharedStorage._leases[key], lease)) {
        _SharedStorage._leases.remove(key);
      }
      done.complete();
    }
  }
}
