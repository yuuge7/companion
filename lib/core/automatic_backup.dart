import 'dart:io';

import 'package:flutter/services.dart';

import 'atomic_file.dart';
import 'companion_backup.dart';
import 'companion_data.dart';

/// Native scheduling owns folder grants and retention. Dart always uses the same
/// serializer and validation as a manual complete backup, including cover files.
class AutomaticBackup {
  static const channel = MethodChannel('io.github.yuuge7.companion/backups');

  static Future<Map<String, dynamic>> status() async =>
      Map<String, dynamic>.from(
        await channel.invokeMapMethod<String, dynamic>('status') ?? {},
      );
  static Future<bool> chooseFolder() async =>
      await channel.invokeMethod<bool>('chooseFolder') ?? false;
  static Future<void> setFrequency(int hours) =>
      channel.invokeMethod('setFrequency', hours);
  static Future<void> disable() => channel.invokeMethod('disable');
  static Future<void> backupNow() => channel.invokeMethod('backupNow');

  static Future<void> prepare(CompanionData data, String path) async {
    // Never publish an archive which the restore flow cannot read.
    final bytes = await CompanionBackup(data).createVerified();
    await atomicWrite(File(path), bytes);
  }

  /// [prepare] for the native scheduler, which shows the message to the user.
  static Future<bool> prepareForNative(CompanionData data, String path) async {
    try {
      await prepare(data, path);
      return true;
    } on FormatException catch (e) {
      throw PlatformException(code: 'backup_invalid', message: e.message);
    } on FileSystemException {
      throw PlatformException(
        code: 'backup_invalid',
        message: 'Could not read or save the libraries for this backup. Check available storage and try again.',
      );
    }
  }

  static void attach(CompanionData data) {
    channel.setMethodCallHandler((call) async {
      if (call.method != 'prepare') throw MissingPluginException();
      return prepareForNative(data, call.arguments as String);
    });
  }

  static void detach() => channel.setMethodCallHandler(null);
}
