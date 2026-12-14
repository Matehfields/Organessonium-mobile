part of 'discord_rest_storage_service.dart';

const _serialPublicationPrefix = 'serial_publication_';

extension _DiscordSerialPublication on DiscordRestStorageService {
  Future<void> _publishSerialGeneration(
    FolderIndexEntry base,
    Uint8List bytes, {
    required String folderName,
    String? auditedRevision,
    bool Function()? auditIsCurrent,
  }) {
    final hash = sha256.convert(bytes).toString();
    final generation = _trashDocumentHash({
      'folder': base.folderId,
      'sha256': hash,
    });
    final key = '$_serialPublicationPrefix$generation';
    final store = _shared.local;
    return store.exclusive(_trashMoveScope, () async {
      final intent =
          await store.read(_trashMoveScope, key) ??
          {
            'base': base.toMappingJson(),
            'baseMessage': base.namesMessageId,
            'sha256': hash,
            'name': folderName,
            'bytes': base64Encode(bytes),
            'nonce': newStorageId().substring(0, 24),
            'auditRevision': ?auditedRevision,
          };
      await _advanceSerialPublication(
        key,
        intent,
        auditIsCurrent: auditIsCurrent,
      );
    });
  }

  Future<void> _resumeSerialPublications(bool Function() shouldYield) async {
    final store = _shared.local;
    final pending = await store.intents(
      _trashMoveScope,
      prefix: _serialPublicationPrefix,
    );
    for (final key in pending.keys) {
      if (shouldYield()) return;
      try {
        await store.exclusive(_trashMoveScope, () async {
          final intent = await store.read(_trashMoveScope, key);
          if (intent != null && !shouldYield()) {
            await _advanceSerialPublication(
              key,
              intent,
              auditIsCurrent: () => !shouldYield(),
            );
          }
        });
      } catch (error, stackTrace) {
        await _debugLog.log(
          'serial.publication.recovery_error',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  Future<void> _advanceSerialPublication(
    String key,
    Map<String, dynamic> intent, {
    bool Function()? auditIsCurrent,
  }) async {
    final base = FolderIndexEntry.fromMappingJson(
      Map<String, dynamic>.from(intent['base'] as Map),
      namesMessageId: intent['baseMessage'] as String,
    );
    final hash = intent['sha256'] as String;
    final auditRevision = intent['auditRevision'] as String?;
    Future<void> verifyAuditRevision() async {
      if (auditRevision != null &&
          (auditIsCurrent?.call() == false ||
              !await matchesSerialAuditHead(base, auditRevision) ||
              auditIsCurrent?.call() == false)) {
        throw _folderIndexRevisionConflict();
      }
    }

    final store = _shared.local;
    final channel = settings.serialChannelId.trim();
    final before = base.namesMessageId.isEmpty
        ? (await ensureFolderIndex())[base.folderId]
        : (await _readSerialMapping(base)).entry;
    if (before == null) throw _folderIndexRevisionConflict();
    if (before.serialSha256 == hash && before.serialMessageId.isNotEmpty) {
      await _downloadMappedSerial(base.folderId, before);
      _folderIndex = _folderIndex?.upsert(before);
      await store.remove(_trashMoveScope, key);
      return;
    }
    if (!_sameFolderIndexMapping(before, base)) {
      throw _folderIndexRevisionConflict();
    }

    await verifyAuditRevision();
    var messageId = intent['messageId'] as String?;
    final sentAt = DateTime.tryParse(intent['sentAt']?.toString() ?? '');
    if (messageId == null && sentAt != null) {
      messageId = await _findSerialGeneration(channel, base.folderId, hash);
    }
    if (messageId == null) {
      if (sentAt != null) {
        throw _folderIndexRevisionConflict();
      }
      final bytes = base64Decode(intent['bytes'] as String);
      if (sha256.convert(bytes).toString() != hash) {
        throw const FormatException('Invalid pending serial digest.');
      }
      intent['sentAt'] = (sentAt ?? DateTime.now()).toUtc().toIso8601String();
      await store.write(_trashMoveScope, key, intent);
      final DiscordMessageDto message;
      try {
        message = await _sendBinaryAttachmentMessage(
          channelId: channel,
          content: SerialMessageEnvelope.named(
            folderId: base.folderId,
            folderName: intent['name'] as String? ?? base.folderId,
            sha256: hash,
          ).encode(),
          fileName: _serialFileName(base.folderId),
          bytes: bytes,
          retryTransient: false,
          nonce: intent['nonce'] as String,
        );
      } on DiscordRestException catch (error) {
        if (const {400, 401, 403, 429}.contains(error.statusCode)) {
          intent.remove('sentAt');
          await store.write(_trashMoveScope, key, intent);
        }
        rethrow;
      }
      messageId = message.id;
      if (messageId.isEmpty) throw _folderIndexRevisionConflict();
    }
    intent['messageId'] = messageId;
    intent.remove('bytes');
    await store.write(_trashMoveScope, key, intent);
    await _downloadMappedSerial(
      base.folderId,
      base.copyWith(serialMessageId: messageId, serialSha256: hash),
    );
    await _installSerialReference(
      base,
      messageId: messageId,
      sha256: hash,
      beforeWrite: auditRevision == null ? null : verifyAuditRevision,
    );
    await store.remove(_trashMoveScope, key);
  }

  Future<String?> _findSerialGeneration(
    String channel,
    String folderId,
    String hash,
  ) async {
    String? before;
    while (true) {
      final page = await _getMessagePage(channel, before: before);
      for (final message in page) {
        final envelope = SerialMessageEnvelope.tryParse(message.content);
        if (message.authorIsBot &&
            envelope?.folderId == folderId &&
            envelope?.sha256 == hash) {
          return message.id;
        }
      }
      if (page.length < DiscordLimits.messagesPerPage) return null;
      if (page.last.id == before) throw _folderIndexRevisionConflict();
      before = page.last.id;
    }
  }

  Future<({FolderIndexEntry entry, Map<String, dynamic> document})>
  _readSerialMapping(FolderIndexEntry base) async {
    final trace = _MutationTrace(_debugLog);
    final message = await _readMutationMessage(
      settings.namesChannelId.trim(),
      base.namesMessageId,
      trace,
    );
    final json = message == null || !message.authorIsBot
        ? null
        : await _readMutationJson(message, trace);
    if (json == null) throw _folderIndexRevisionConflict();
    final entry = FolderIndexEntry.fromMappingJson(
      json,
      namesMessageId: base.namesMessageId,
    );
    if (entry.folderId != base.folderId || entry.threadId != base.threadId) {
      throw _folderIndexRevisionConflict();
    }
    return (entry: entry, document: json);
  }

  Future<void> _installSerialReference(
    FolderIndexEntry base, {
    required String messageId,
    required String sha256,
    Future<void> Function()? beforeWrite,
  }) async {
    final next = base.copyWith(
      serialMessageId: messageId,
      serialSha256: sha256,
    );
    if (base.namesMessageId.isEmpty || _legacyFolderIndexMessageId != null) {
      await beforeWrite?.call();
      await _mutateFolderIndex((current) {
        final observed = current[base.folderId];
        if (observed == null || !_sameFolderIndexMapping(base, observed)) {
          throw _folderIndexRevisionConflict();
        }
        return current.upsert(next);
      });
      return;
    }
    await _queueFolderIndexWrite(() async {
      final before = await _readSerialMapping(base);
      if (_sameFolderIndexMapping(before.entry, next)) return;
      if (!_sameFolderIndexMapping(before.entry, base)) {
        throw _folderIndexRevisionConflict();
      }
      final revision = _trashDocumentHash(before.document);
      final document = Map<String, dynamic>.of(before.document)
        ..remove('serialMessageId')
        ..remove('serialSha256')
        ..addAll(next.toMappingJson());
      final payload = await _metadataService.serializeJsonForDiscord(document);
      DiscordRestException? uncertain;
      try {
        await _replaceMetadataMessage(
          channelId: settings.namesChannelId.trim(),
          messageId: base.namesMessageId,
          payload: payload,
          retryTransient: false,
          beforeWrite: () async {
            final latest = await _readSerialMapping(base);
            if (_trashDocumentHash(latest.document) != revision) {
              throw _folderIndexRevisionConflict();
            }
            await beforeWrite?.call();
          },
        );
      } on DiscordRestException catch (error) {
        uncertain = error;
      }
      final observed = await _readSerialMapping(base);
      if (!_sameFolderIndexMapping(observed.entry, next)) {
        throw uncertain ?? _folderIndexRevisionConflict();
      }
      _folderIndex = _folderIndex?.upsert(observed.entry);
      _folderIndexDocuments[base.folderId] = observed.document;
    });
  }
}
