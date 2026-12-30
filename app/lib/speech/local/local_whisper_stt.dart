// Handy-style offline Whisper STT powered by the already-bundled sherpa_onnx
// (1.13.4) runtime. Mirrors Handy's Whisper + Silero VAD architecture locally
// on-device for free Hindi, English, and Hinglish transcription.
//
// Models are downloaded as int8 ONNX files directly from HuggingFace
// (`csukuangfj/sherpa-onnx-whisper-*`) so no extra native libraries are needed
// and downloads stay compact (~160 MB for Base, ~375 MB for Small).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../deepseek_speech.dart';
import '../voice_cloud.dart';

/// Quantized Whisper models supported by the Handy-style offline recognizer.
enum LocalWhisperModel {
  base(
    id: 'base',
    label: 'Whisper Base',
    summary: 'Fast · ~160 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-base',
    encoderFile: 'base-encoder.int8.onnx',
    encoderBytes: 29120534,
    decoderFile: 'base-decoder.int8.onnx',
    decoderBytes: 130672026,
    tokensFile: 'base-tokens.txt',
    tokensBytes: 816730,
  ),
  small(
    id: 'small',
    label: 'Whisper Small (Handy default)',
    summary: 'Best Hindi / Hinglish · ~375 MB',
    repo: 'csukuangfj/sherpa-onnx-whisper-small',
    encoderFile: 'small-encoder.int8.onnx',
    encoderBytes: 112442483,
    decoderFile: 'small-decoder.int8.onnx',
    decoderBytes: 262226114,
    tokensFile: 'small-tokens.txt',
    tokensBytes: 816730,
  );

  const LocalWhisperModel({
    required this.id,
    required this.label,
    required this.summary,
    required this.repo,
    required this.encoderFile,
    required this.encoderBytes,
    required this.decoderFile,
    required this.decoderBytes,
    required this.tokensFile,
    required this.tokensBytes,
  });

  final String id;
  final String label;
  final String summary;
  final String repo;
  final String encoderFile;
  final int encoderBytes;
  final String decoderFile;
  final int decoderBytes;
  final String tokensFile;
  final int tokensBytes;

  int get totalBytes => encoderBytes + decoderBytes + tokensBytes;

  String get _baseUrl => 'https://huggingface.co/$repo/resolve/main';

  List<({String name, String url, int bytes})> get files => [
    (name: encoderFile, url: '$_baseUrl/$encoderFile', bytes: encoderBytes),
    (name: decoderFile, url: '$_baseUrl/$decoderFile', bytes: decoderBytes),
    (name: tokensFile, url: '$_baseUrl/$tokensFile', bytes: tokensBytes),
  ];

  static LocalWhisperModel fromId(String? id) =>
      values.firstWhere((m) => m.id == id, orElse: () => base);
}

/// Language hint passed to Whisper (`''` lets Whisper auto-detect per turn).
enum LocalWhisperLang {
  auto(code: '', label: 'Auto (Hindi / English / Hinglish)'),
  hindi(code: 'hi', label: 'Hindi'),
  english(code: 'en', label: 'English');

  const LocalWhisperLang({required this.code, required this.label});

  final String code;
  final String label;

  static LocalWhisperLang fromCode(String? code) =>
      values.firstWhere((l) => l.code == code, orElse: () => auto);
}

/// Parsed 16-bit mono PCM WAV payload ready for sherpa-onnx.
final class DecodedWavPcm {
  const DecodedWavPcm({required this.samples, required this.sampleRate});

  final Float32List samples;
  final int sampleRate;
}

/// Parses a standard RIFF/WAVE PCM16 file into normalized float samples.
/// Throws [FormatException] if the payload is not a valid PCM16 WAV.
DecodedWavPcm decodeWavPcm16(Uint8List bytes) {
  if (bytes.length < 44) {
    throw const FormatException('WAV too short');
  }
  final data = ByteData.sublistView(bytes);
  String tag(int offset) => String.fromCharCodes(bytes.sublist(offset, offset + 4));
  if (tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw const FormatException('Not a RIFF/WAVE file');
  }

  var audioFormat = 0;
  var channels = 0;
  var sampleRate = 0;
  var bitsPerSample = 0;
  int? dataOffset;
  var dataLength = 0;

  var pos = 12;
  while (pos + 8 <= bytes.length) {
    final chunkId = tag(pos);
    final chunkSize = data.getUint32(pos + 4, Endian.little);
    final bodyStart = pos + 8;
    if (bodyStart > bytes.length) break;
    if (chunkId == 'fmt ' && bodyStart + 16 <= bytes.length) {
      audioFormat = data.getUint16(bodyStart, Endian.little);
      channels = data.getUint16(bodyStart + 2, Endian.little);
      sampleRate = data.getUint32(bodyStart + 4, Endian.little);
      bitsPerSample = data.getUint16(bodyStart + 14, Endian.little);
    } else if (chunkId == 'data') {
      dataOffset = bodyStart;
      dataLength = chunkSize;
      if (dataOffset + dataLength > bytes.length) {
        dataLength = bytes.length - dataOffset;
      }
      break;
    }
    pos = bodyStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
  }

  if (audioFormat != 1 || bitsPerSample != 16 || channels < 1 || sampleRate <= 0 || dataOffset == null) {
    throw const FormatException('Unsupported WAV format (expected PCM16)');
  }

  final frameBytes = channels * 2;
  final frameCount = dataLength ~/ frameBytes;
  final out = Float32List(frameCount);
  for (var i = 0; i < frameCount; i++) {
    final baseOff = dataOffset + i * frameBytes;
    if (channels == 1) {
      out[i] = data.getInt16(baseOff, Endian.little) / 32768.0;
    } else {
      var sum = 0.0;
      for (var ch = 0; ch < channels; ch++) {
        sum += data.getInt16(baseOff + ch * 2, Endian.little) / 32768.0;
      }
      out[i] = sum / channels;
    }
  }
  return DecodedWavPcm(samples: out, sampleRate: sampleRate);
}

/// Persistent background isolate keeping Whisper loaded across call turns.
class _WhisperWorker {
  Isolate? _isolate;
  SendPort? _send;
  Completer<void>? _ready;
  int _nextId = 1;
  final _pending = <int, Completer<String>>{};
  String _loadedKey = '';

  Future<void> _ensureStarted() async {
    if (_isolate != null && _send != null) return;
    final receive = ReceivePort();
    _ready = Completer<void>();
    _isolate = await Isolate.spawn(_workerMain, receive.sendPort, debugName: 'handy-whisper');
    receive.listen((message) {
      if (message is SendPort) {
        _send = message;
        if (_ready != null && !_ready!.isCompleted) _ready!.complete();
      } else if (message is Map) {
        final id = message['id'] as int?;
        if (id == null) return;
        final waiter = _pending.remove(id);
        if (waiter == null) return;
        final err = message['error'] as String?;
        if (err != null) {
          waiter.completeError(StateError(err));
        } else {
          waiter.complete(message['text'] as String? ?? '');
        }
      }
    });
    await _ready!.future;
  }

  Future<String> transcribe({
    required String encoderPath,
    required String decoderPath,
    required String tokensPath,
    required String language,
    required Uint8List wavBytes,
  }) async {
    await _ensureStarted();
    final key = '$encoderPath|$decoderPath|$tokensPath|$language';
    final id = _nextId++;
    final waiter = Completer<String>();
    _pending[id] = waiter;
    _send!.send({
      'op': 'transcribe',
      'id': id,
      'reload': key != _loadedKey,
      'encoder': encoderPath,
      'decoder': decoderPath,
      'tokens': tokensPath,
      'language': language,
      'wav': TransferableTypedData.fromList([wavBytes]),
    });
    _loadedKey = key;
    return waiter.future;
  }

  void dispose() {
    _send?.send({'op': 'dispose'});
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _send = null;
    _loadedKey = '';
    for (final waiter in _pending.values) {
      if (!waiter.isCompleted) waiter.completeError(StateError('Whisper worker disposed'));
    }
    _pending.clear();
  }

  static void _workerMain(SendPort parent) {
    final inbox = ReceivePort();
    parent.send(inbox.sendPort);
    sherpa.OfflineRecognizer? recognizer;
    var initialized = false;

    inbox.listen((message) {
      if (message is! Map) return;
      final op = message['op'];
      if (op == 'dispose') {
        recognizer?.free();
        recognizer = null;
        inbox.close();
        return;
      }
      if (op != 'transcribe') return;
      final id = message['id'] as int;
      try {
        if (!initialized) {
          sherpa.initBindings();
          initialized = true;
        }
        final reload = message['reload'] == true;
        if (reload || recognizer == null) {
          recognizer?.free();
          final threads = Platform.numberOfProcessors.clamp(2, 4);
          recognizer = sherpa.OfflineRecognizer(
            sherpa.OfflineRecognizerConfig(
              model: sherpa.OfflineModelConfig(
                whisper: sherpa.OfflineWhisperModelConfig(
                  encoder: message['encoder'] as String,
                  decoder: message['decoder'] as String,
                  language: message['language'] as String,
                  task: 'transcribe',
                ),
                tokens: message['tokens'] as String,
                numThreads: threads,
                debug: false,
                provider: 'cpu',
              ),
            ),
          );
        }
        final ttd = message['wav'] as TransferableTypedData;
        final wavBytes = ttd.materialize().asUint8List();
        final decoded = decodeWavPcm16(wavBytes);
        final stream = recognizer!.createStream();
        try {
          stream.acceptWaveform(samples: decoded.samples, sampleRate: decoded.sampleRate);
          recognizer!.decode(stream);
          final text = recognizer!.getResult(stream).text.trim();
          parent.send({'id': id, 'text': text});
        } finally {
          stream.free();
        }
      } on Object catch (error) {
        parent.send({'id': id, 'error': error.toString()});
      }
    });
  }
}

final _sharedWhisperWorker = _WhisperWorker();

Future<Directory> localWhisperDir(LocalWhisperModel model) async {
  final root = await getApplicationSupportDirectory();
  return Directory('${root.path}/voice_models/whisper_${model.id}');
}

Future<bool> isLocalWhisperInstalled(LocalWhisperModel model) async {
  final dir = await localWhisperDir(model);
  for (final f in model.files) {
    final file = File('${dir.path}/${f.name}');
    if (!await file.exists()) return false;
    final len = await file.length();
    if (len < f.bytes) return false;
  }
  return true;
}

/// [VoiceCloud] adapter that transcribes utterances offline with Whisper.
class LocalWhisperVoiceCloud implements VoiceCloud {
  LocalWhisperVoiceCloud({
    required this.model,
    required this.language,
    required this.dirPath,
  });

  final LocalWhisperModel model;
  final LocalWhisperLang language;
  final String dirPath;

  @override
  int get maxSeconds => 60;

  @override
  Future<String> transcribe(Uint8List wav) async {
    try {
      return await _sharedWhisperWorker.transcribe(
        encoderPath: '$dirPath/${model.encoderFile}',
        decoderPath: '$dirPath/${model.decoderFile}',
        tokensPath: '$dirPath/${model.tokensFile}',
        language: language.code,
        wavBytes: wav,
      );
    } on Object catch (error) {
      throw DeepSeekSpeechError(DeepSeekSpeechFailure.busy, error.toString().split('\n').first);
    }
  }
}

enum LocalModelPhase { idle, downloading, ready, error }

class LocalWhisperState {
  const LocalWhisperState({
    this.enabled = false,
    this.model = LocalWhisperModel.base,
    this.language = LocalWhisperLang.auto,
    this.phase = LocalModelPhase.idle,
    this.doneBytes = 0,
    this.totalBytes = 0,
    this.error,
  });

  final bool enabled;
  final LocalWhisperModel model;
  final LocalWhisperLang language;
  final LocalModelPhase phase;
  final int doneBytes;
  final int totalBytes;
  final String? error;

  double get progress => totalBytes > 0 ? (doneBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  LocalWhisperState copyWith({
    bool? enabled,
    LocalWhisperModel? model,
    LocalWhisperLang? language,
    LocalModelPhase? phase,
    int? doneBytes,
    int? totalBytes,
    String? error,
    bool clearError = false,
  }) => LocalWhisperState(
    enabled: enabled ?? this.enabled,
    model: model ?? this.model,
    language: language ?? this.language,
    phase: phase ?? this.phase,
    doneBytes: doneBytes ?? this.doneBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    error: clearError ? null : (error ?? this.error),
  );
}

class LocalWhisperController extends Notifier<LocalWhisperState> {
  static const _prefsKey = 'local_whisper_stt_v1';
  http.Client? _client;
  bool _cancelled = false;
  late Future<void> _loaded;

  @override
  LocalWhisperState build() {
    ref.onDispose(() {
      _cancelled = true;
      _client?.close();
    });
    _loaded = _load();
    return const LocalWhisperState();
  }

  Future<LocalWhisperState> ready() async {
    await _loaded;
    return state;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      final json = raw == null ? null : jsonDecode(raw);
      final model = json is Map ? LocalWhisperModel.fromId(json['model'] as String?) : LocalWhisperModel.base;
      final lang = json is Map ? LocalWhisperLang.fromCode(json['lang'] as String?) : LocalWhisperLang.auto;
      final enabled = json is Map && json['enabled'] == true;
      final installed = await isLocalWhisperInstalled(model);
      if (!ref.mounted) return;
      state = LocalWhisperState(
        enabled: enabled,
        model: model,
        language: lang,
        phase: installed ? LocalModelPhase.ready : LocalModelPhase.idle,
        doneBytes: installed ? model.totalBytes : 0,
        totalBytes: model.totalBytes,
      );
    } on Object {
      // Keep defaults.
    }
  }

  Future<void> _save(LocalWhisperState next) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode({
        'enabled': next.enabled,
        'model': next.model.id,
        'lang': next.language.code,
      }),
    );
  }

  Future<void> setEnabled(bool enabled) async {
    await _loaded;
    if (!ref.mounted) return;
    final next = state.copyWith(enabled: enabled);
    state = next;
    await _save(next);
  }

  Future<void> setModel(LocalWhisperModel model) async {
    await _loaded;
    if (!ref.mounted || state.phase == LocalModelPhase.downloading) return;
    final installed = await isLocalWhisperInstalled(model);
    if (!ref.mounted) return;
    final next = state.copyWith(
      model: model,
      phase: installed ? LocalModelPhase.ready : LocalModelPhase.idle,
      doneBytes: installed ? model.totalBytes : 0,
      totalBytes: model.totalBytes,
      clearError: true,
    );
    state = next;
    await _save(next);
  }

  Future<void> setLanguage(LocalWhisperLang language) async {
    await _loaded;
    if (!ref.mounted) return;
    final next = state.copyWith(language: language);
    state = next;
    await _save(next);
  }

  Future<void> refresh() async {
    await _loaded;
    if (!ref.mounted || state.phase == LocalModelPhase.downloading) return;
    final installed = await isLocalWhisperInstalled(state.model);
    if (!ref.mounted) return;
    state = state.copyWith(
      phase: installed ? LocalModelPhase.ready : LocalModelPhase.idle,
      doneBytes: installed ? state.model.totalBytes : 0,
      totalBytes: state.model.totalBytes,
      clearError: true,
    );
  }

  Future<void> download() async {
    await _loaded;
    if (!ref.mounted || state.phase == LocalModelPhase.downloading) return;
    final model = state.model;
    _cancelled = false;
    final client = http.Client();
    _client = client;

    state = state.copyWith(
      phase: LocalModelPhase.downloading,
      doneBytes: 0,
      totalBytes: model.totalBytes,
      clearError: true,
    );

    try {
      final dir = await localWhisperDir(model);
      await dir.create(recursive: true);
      var completedBytes = 0;

      for (final item in model.files) {
        if (_cancelled) break;
        final dest = File('${dir.path}/${item.name}');
        if (await dest.exists() && await dest.length() == item.bytes) {
          completedBytes += item.bytes;
          if (ref.mounted) state = state.copyWith(doneBytes: completedBytes);
          continue;
        }
        final part = File('${dest.path}.part');
        final request = http.Request('GET', Uri.parse(item.url));
        final response = await client.send(request);
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode} downloading ${item.name}');
        }
        final sink = part.openWrite();
        var fileBytes = 0;
        try {
          await for (final chunk in response.stream) {
            if (_cancelled) break;
            sink.add(chunk);
            fileBytes += chunk.length;
            if (ref.mounted) {
              state = state.copyWith(doneBytes: completedBytes + fileBytes);
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        if (_cancelled) {
          if (await part.exists()) await part.delete();
          break;
        }
        if (await dest.exists()) await dest.delete();
        await part.rename(dest.path);
        completedBytes += fileBytes;
      }

      if (_cancelled) {
        final installed = await isLocalWhisperInstalled(model);
        if (ref.mounted) {
          state = state.copyWith(
            phase: installed ? LocalModelPhase.ready : LocalModelPhase.idle,
            doneBytes: installed ? model.totalBytes : 0,
            clearError: true,
          );
        }
        return;
      }

      final installed = await isLocalWhisperInstalled(model);
      if (!installed) {
        throw const FileSystemException('Downloaded Whisper files are incomplete');
      }
      if (!ref.mounted) return;
      final next = state.copyWith(
        enabled: true,
        phase: LocalModelPhase.ready,
        doneBytes: model.totalBytes,
        totalBytes: model.totalBytes,
        clearError: true,
      );
      state = next;
      await _save(next);
    } on Object catch (error) {
      if (!ref.mounted) return;
      state = state.copyWith(
        phase: _cancelled ? LocalModelPhase.idle : LocalModelPhase.error,
        error: _cancelled ? null : error.toString(),
      );
    } finally {
      client.close();
      if (identical(_client, client)) _client = null;
    }
  }

  void cancelDownload() {
    _cancelled = true;
    _client?.close();
  }

  Future<void> deleteModel() async {
    await _loaded;
    if (!ref.mounted) return;
    _sharedWhisperWorker.dispose();
    final dir = await localWhisperDir(state.model);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    if (!ref.mounted) return;
    final next = state.copyWith(
      enabled: false,
      phase: LocalModelPhase.idle,
      doneBytes: 0,
      totalBytes: state.model.totalBytes,
      clearError: true,
    );
    state = next;
    await _save(next);
  }
}

final localWhisperProvider = NotifierProvider<LocalWhisperController, LocalWhisperState>(
  LocalWhisperController.new,
);

/// Builds a ready [LocalWhisperVoiceCloud] when enabled and downloaded, else null.
Future<LocalWhisperVoiceCloud?> resolveLocalWhisper(Ref ref) async {
  final state = await ref.read(localWhisperProvider.notifier).ready();
  if (!state.enabled) return null;
  final installed = await isLocalWhisperInstalled(state.model);
  if (!installed) return null;
  final dir = await localWhisperDir(state.model);
  return LocalWhisperVoiceCloud(
    model: state.model,
    language: state.language,
    dirPath: dir.path,
  );
}
