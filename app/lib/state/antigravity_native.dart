// Bridge to the embedded Antigravity native runtime (language_server +
// full-duplex 16 kHz / 24 kHz live voice relay) packaged inside dsh-Go on Android.
//
// Core runtime and native voice audio engine derived from:
// https://github.com/Yhoanes/antigravity-android (Non-Commercial & Attribution;
// see third_party/antigravity-android/LICENSE and NOTICE).
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _appChannel = MethodChannel('dsh/app');

@immutable
class AntigravityNativeStatus {
  const AntigravityNativeStatus({
    required this.running,
    required this.ready,
    required this.installing,
    required this.port,
    required this.version,
    this.error,
  });

  final bool running;
  final bool ready;
  final bool installing;
  final int port;
  final String version;
  final String? error;

  factory AntigravityNativeStatus.fromMap(Map<Object?, Object?> map) => AntigravityNativeStatus(
        running: map['running'] == true,
        ready: map['ready'] == true,
        installing: map['installing'] == true,
        port: (map['port'] as num?)?.toInt() ?? 0,
        version: (map['version'] as String?) ?? '',
        error: map['error'] as String?,
      );
}

abstract final class AntigravityNative {
  static bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<bool> open() async {
    if (!supported) return false;
    try {
      final ok = await _appChannel.invokeMethod<bool>('openNativeAntigravity');
      return ok == true;
    } on PlatformException {
      return false;
    }
  }

  static Future<AntigravityNativeStatus?> status() async {
    if (!supported) return null;
    try {
      final raw = await _appChannel.invokeMapMethod<Object?, Object?>('antigravityNativeStatus');
      if (raw == null) return null;
      return AntigravityNativeStatus.fromMap(raw);
    } on PlatformException {
      return null;
    }
  }

  static Future<bool> stop() async {
    if (!supported) return false;
    try {
      final ok = await _appChannel.invokeMethod<bool>('stopNativeAntigravity');
      return ok == true;
    } on PlatformException {
      return false;
    }
  }
}
