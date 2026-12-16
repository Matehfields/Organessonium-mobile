import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/app_failure.dart';
import 'package:organessonium/src/services/app_error_capture.dart';
import 'package:organessonium/src/services/crypto/custom_encryption_key_manager.dart';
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
  var result = 'ready';
  try {
    connection.writeln('organessonium-discord-ci-v1');
    await connection.flush();
    if (!await lines.moveNext().timeout(const Duration(seconds: 15))) {
      throw const FormatException('Missing CI configuration');
    }
    final config = jsonDecode(lines.current) as Map<String, dynamic>;
    final channels = config['channels'] as Map<String, dynamic>;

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
  } on LocalizableFailure catch (error) {
    result = '$stage:${error.failure?.code.name ?? 'failed'}';
  } on Object catch (error) {
    result = '$stage:${error.runtimeType}';
  } finally {
    try {
      connection.writeln(result);
      await connection.flush();
    } finally {
      await lines.cancel();
      connection.destroy();
    }
  }
}
