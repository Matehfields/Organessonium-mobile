import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/app_failure.dart';
import 'package:organessonium/src/models/metadata_entry.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/services/app_error_capture.dart';
import 'package:organessonium/src/services/crypto/custom_encryption_key_manager.dart';
import 'package:organessonium/src/services/crypto/metadata_key_provider.dart';
import 'package:organessonium/src/services/crypto/serial_metadata_transport.dart';
import 'package:organessonium/src/services/discord_rest_storage_service.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/storage/secure_encryption_key_store.dart';

// Only the disposable Discord regression APK uses this entry point.
void main() {
  runWithAppErrorCapture(() {
    final state = AppState();
    runApp(AppScope(notifier: state, child: const OrganessoniumApp()));
    unawaited(_configure(state));
  });
}

Future<void> _configure(AppState state) async {
  final connection = await Socket.connect(
    InternetAddress.loopbackIPv4,
    17682,
    timeout: const Duration(seconds: 15),
  );
  final lines = StreamIterator(
    utf8.decoder.bind(connection).transform(const LineSplitter()),
  );
  var stage = 'configuration';
  try {
    connection.writeln('organessonium-discord-ci-v3');
    await connection.flush();
    if (!await lines.moveNext().timeout(const Duration(seconds: 15))) {
      throw const FormatException('Missing CI configuration');
    }
    final config = jsonDecode(lines.current) as Map<String, dynamic>;
    final channels = config['channels'] as Map<String, dynamic>;
    final folderName = config['folderName'] as String;
    final folderId = config['folderId'] as String?;

    await state.initialize();
    if (state.settings.isConfigured) {
      throw StateError('Expected fresh app data');
    }
    stage = 'recovery';
    final keyManager = CustomEncryptionKeyManager(
      keyStore: SecureEncryptionKeyStore(),
    );
    final recovery = base64Decode(config['recovery'] as String);
    try {
      await keyManager.importRecovery(
        recovery,
        password: config['password'] as String,
      );
    } finally {
      recovery.fillRange(0, recovery.length, 0);
    }
    await state.setFileEncryptionMode('custom', keyChanged: true);

    stage = 'authentication';
    await state.configureDiscordFromToken(
      config['token'] as String,
      namesChannelId: channels['names'] as String? ?? '',
      appsForumId: channels['files'] as String? ?? '',
      foldersForumId: channels['folders'] as String? ?? '',
      serialChannelId: channels['serial'] as String? ?? '',
    );

    final OrganessoniumFile folder;
    if (folderId == null) {
      stage = 'folder_create';
      folder = await state.createFolder(folderName);
    } else {
      stage = 'folder_read';
      final loaded = await state.loadFolderContents(
        folderId: organessoniumRootFolderId,
        folderPath: '/',
      );
      if (!loaded) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordFolderIndexRootMissing),
        );
      }
      final found = state.files
          .where((entry) => entry.isFolder && entry.id == folderId)
          .firstOrNull;
      if (found == null || found.name != folderName) {
        throw LocalizedStateError(
          const AppFailure(AppFailureCode.discordFolderIndexMissing),
        );
      }
      folder = found;
    }
    state.openFolder(folder);
    connection.writeln('ready:${folder.id}');
    await connection.flush();

    if (folderId == null) {
      stage = 'upload_index';
      if (!await lines.moveNext().timeout(const Duration(minutes: 5))) {
        throw const FormatException('Missing upload verification request');
      }
      final names = (jsonDecode(lines.current) as List<dynamic>)
          .cast<String>()
          .toSet();
      if (names.length != 2) {
        throw const FormatException('Expected two uploaded files');
      }
      await _verifyRemoteSerial(state, keyManager, folder.id, names);
      connection.writeln('uploads_verified');
    }
  } on LocalizableFailure catch (error) {
    connection.writeln('$stage:${error.failure?.code.name ?? 'failed'}');
  } on Object catch (error) {
    connection.writeln('$stage:${error.runtimeType}');
  } finally {
    try {
      await connection.flush();
    } finally {
      await lines.cancel();
      connection.destroy();
    }
  }
}

Future<void> _verifyRemoteSerial(
  AppState state,
  CustomEncryptionKeyManager keyManager,
  String folderId,
  Set<String> expectedNames,
) async {
  final codec = createMetadataCodec(
    writeKeyMode: () => state.settings.fileEncryptionMode,
    customKeyManager: keyManager,
  );
  final remote = DiscordRestStorageService(
    state.settings,
    metadataCodec: codec,
  );
  final transport = SerialMetadataTransport(codec);
  var checkedSha = '';
  // The transfer card can complete before the app publishes its folder serial.
  for (final delay in [0, 1, 2, 4, 8, 12, 12, 12]) {
    if (delay > 0) await Future<void>.delayed(Duration(seconds: delay));
    final index = await remote.loadFolderIndex(force: true);
    final mapping = index[folderId];
    if (mapping == null || mapping.serialSha256 == checkedSha) continue;
    final bytes = await remote.downloadSerial(
      folderId,
      expectedSha256: mapping.serialSha256,
    );
    if (bytes == null) continue;
    final serial = await transport.decodeFolder(bytes);
    if (serial.folderId != folderId) {
      throw LocalizedStateError(
        const AppFailure(AppFailureCode.discordSerialIdMismatch),
      );
    }
    final publishedNames = {
      for (final child in serial.children)
        if (!child.isFolder) child.name,
    };
    if (publishedNames.containsAll(expectedNames)) return;
    checkedSha = mapping.serialSha256;
  }
  throw TimeoutException('The folder serial did not publish both uploads');
}
