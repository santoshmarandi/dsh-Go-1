// Offline Kokoro-82M multilingual TTS powered by the already-bundled
// sherpa_onnx (1.13.4) runtime. Streams 24 kHz mono PCM16 straight into
// dsh-Go's native SpeechAudio output with zero extra native libraries.
//
// Model archive: official k2-fsa `kokoro-int8-multi-lang-v1_0.tar.bz2`
// (~132 MB), including Hindi (`hf_alpha`, `hf_beta`, `hm_omega`, `hm_psi`) and
// English voices plus `espeak-ng-data/`.

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../speech_audio.dart';
import '../speech_out.dart';

const kokoroArchiveUrl =
    'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_0.tar.bz2';
const kokoroArchiveBytes = 132371493;
const kokoroArchiveFolder = 'kokoro-int8-multi-lang-v1_0';
const kokoroDefaultVoiceId = 31; // hf_alpha (Hindi female)

@immutable
class KokoroVoice {
  const KokoroVoice({
    required this.id,
    required this.name,
    required this.label,
    required this.lang,
  });

  final int id;
  final String name;
  final String label;
  final String lang;
}

/// Verified speaker IDs from k2-fsa/sherpa-onnx `scripts/kokoro/v1.0/generate_voices_bin.py`.
const kokoroVoices = <KokoroVoice>[
  KokoroVoice(id: 31, name: 'hf_alpha', label: 'Hindi · Alpha (Female)', lang: 'hi'),
  KokoroVoice(id: 32, name: 'hf_beta', label: 'Hindi · Beta (Female)', lang: 'hi'),
  KokoroVoice(id: 33, name: 'hm_omega', label: 'Hindi · Omega (Male)', lang: 'hi'),
  KokoroVoice(id: 34, name: 'hm_psi', label: 'Hindi · Psi (Male)', lang: 'hi'),
  KokoroVoice(id: 3, name: 'af_heart', label: 'English US · Heart (Female)', lang: 'en-us'),
  KokoroVoice(id: 2, name: 'af_bella', label: 'English US · Bella (Female)', lang: 'en-us'),
  KokoroVoice(id: 11, name: 'am_adam', label: 'English US · Adam (Male)', lang: 'en-us'),
  KokoroVoice(id: 21, name: 'bf_emma', label: 'English UK · Emma (Female)', lang: 'en-gb'),
  KokoroVoice(id: 26, name: 'bm_george', label: 'English UK · George (Male)', lang: 'en-gb'),
];

KokoroVoice kokoroVoiceById(int id) =>
    kokoroVoices.firstWhere((v) => v.id == id, orElse: () => kokoroVoices.first);

final _devanagari = RegExp(r'[\u0900-\u097F]');

/// Selects the eSpeak-NG phonemizer language for a given voice + text.
/// Devanagari always selects Hindi (`hi`) so mixed replies pronounce Hindi cleanly.
String resolveKokoroLang(int speakerId, String text) {
  if (_devanagari.hasMatch(text)) return 'hi';
  return kokoroVoiceById(speakerId).lang;
}

/// Converts normalized float32 samples (`[-1, 1]`) into little-endian PCM16 bytes.
Uint8List float32ToPcm16Bytes(Float32List samples) {
  final out = Uint8List(samples.length * 2);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < samples.length; i++) {
    final s = samples[i].clamp(-1.0, 1.0);
    final v = (s < 0 ? s * 32768.0 : s * 32767.0).round().clamp(-32768, 32767);
    view.setInt16(i * 2, v, Endian.little);
  }
  return out;
}

/// Computes normalized RMS loudness (0–1) for a chunk of float32 samples.
double float32Rms(Float32List samples) {
  if (samples.isEmpty) return 0;
  var sum = 0.0;
  for (final s in samples) {
    sum += s * s;
  }
  final rms = sum / samples.length;
  return (rms <= 0 ? 0.0 : (rms > 0.04 ? 1.0 : rms / 0.04));
}

Future<Directory> localKokoroDir() async {
  final root = await getApplicationSupportDirectory();
  return Directory('${root.path}/voice_models/$kokoroArchiveFolder');
}

Future<bool> isLocalKokoroInstalled() async {
  final dir = await localKokoroDir();
  return await File('${dir.path}/model.int8.onnx').exists() &&
      await File('${dir.path}/voices.bin').exists() &&
      await File('${dir.path}/tokens.txt').exists() &&
      await Directory('${dir.path}/espeak-ng-data').exists();
}

/// Normalizes punctuation and strips unsupported symbols before Kokoro synthesis.
/// Notably converts Devanagari danda (`।` / `॥`) into `.` because sherpa-onnx
/// v1.13.4's Kokoro lexicon mapper does not convert them.
String normalizeForKokoro(String text) {
  var s = text
      .replaceAll('॥', '. ')
      .replaceAll('।', '. ')
      .replaceAll('“', '"')
      .replaceAll('”', '"')
      .replaceAll('‘', "'")
      .replaceAll('’', "'")
      .replaceAll('—', ', ')
      .replaceAll('–', ', ')
      .replaceAll('…', '. ')
      .replaceAll(RegExp(r'[\u200B-\u200F\uFEFF]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  // Collapse repeated ASCII periods created by normalization.
  s = s.replaceAll(RegExp(r'\.\s*\.+'), '.');
  return s;
}

final _kokoroSentenceBoundary = RegExp(r'(?<=[.!?।॥;\n])\s+');
final _kokoroClauseBoundary = RegExp(r'(?<=[,:])\s+');
final _kokoroWordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// Splits normalized text into individual speakable sentences capped at [maxChars]
/// so Kokoro-82M synthesizes every sentence reliably and never truncates long replies.
List<String> splitKokoroChunks(String text, {int maxChars = 160}) {
  final cleaned = normalizeForKokoro(text);
  if (cleaned.isEmpty) return const [];

  final out = <String>[];
  void push(String piece) {
    final trimmed = piece.trim();
    if (trimmed.isEmpty || !_kokoroWordChar.hasMatch(trimmed)) return;
    if (trimmed.length <= maxChars) {
      out.add(trimmed);
      return;
    }
    // Split overly long sentence on commas/colons first, then spaces.
    final clauses = trimmed.split(_kokoroClauseBoundary);
    final buf = StringBuffer();
    for (final clause in clauses) {
      final c = clause.trim();
      if (c.isEmpty) continue;
      if (buf.isEmpty) {
        if (c.length <= maxChars) {
          buf.write(c);
        } else {
          _splitByWords(c, maxChars, out);
        }
      } else if (buf.length + 1 + c.length <= maxChars) {
        buf
          ..write(' ')
          ..write(c);
      } else {
        out.add(buf.toString());
        buf.clear();
        if (c.length <= maxChars) {
          buf.write(c);
        } else {
          _splitByWords(c, maxChars, out);
        }
      }
    }
    if (buf.isNotEmpty) out.add(buf.toString());
  }

  for (final sentence in cleaned.split(_kokoroSentenceBoundary)) {
    push(sentence);
  }
  return out;
}

void _splitByWords(String text, int maxChars, List<String> out) {
  final words = text.split(RegExp(r'\s+'));
  final buf = StringBuffer();
  for (final word in words) {
    if (word.isEmpty) continue;
    if (buf.isEmpty) {
      buf.write(word);
    } else if (buf.length + 1 + word.length <= maxChars) {
      buf
        ..write(' ')
        ..write(word);
    } else {
      final s = buf.toString().trim();
      if (s.isNotEmpty && _kokoroWordChar.hasMatch(s)) out.add(s);
      buf
        ..clear()
        ..write(word);
    }
  }
  final tail = buf.toString().trim();
  if (tail.isNotEmpty && _kokoroWordChar.hasMatch(tail)) out.add(tail);
}

/// Persistent background isolate keeping Kokoro-82M loaded across sentences.
///
/// The model is initialized ONCE per directory with `lexicon: ''` and a default
/// `lang` (`'hi'` so eSpeak-NG is always active). Per-utterance language (`'hi'`,
/// `'en-us'`, `'en-gb'`) is supplied via `OfflineTtsGenerationConfig.extra['lang']`
/// so Hinglish / mixed replies NEVER free and reload the 114 MB model mid-reply.
class _KokoroWorker {
  Isolate? _isolate;
  SendPort? _send;
  Completer<void>? _ready;
  int _nextId = 1;
  final _pending = <int, Completer<({Uint8List pcm, int sampleRate})>>{};

  Future<void> _ensureStarted() async {
    if (_isolate != null && _send != null) return;
    final receive = ReceivePort();
    _ready = Completer<void>();
    _isolate = await Isolate.spawn(_workerMain, receive.sendPort, debugName: 'kokoro-tts');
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
          final ttd = message['pcm'] as TransferableTypedData;
          waiter.complete((
            pcm: ttd.materialize().asUint8List(),
            sampleRate: message['sampleRate'] as int? ?? 24000,
          ));
        }
      }
    });
    await _ready!.future;
  }

  Future<({Uint8List pcm, int sampleRate})> synthesize({
    required String dirPath,
    required String text,
    required int speakerId,
    required double speed,
    required String lang,
  }) async {
    await _ensureStarted();
    final id = _nextId++;
    final waiter = Completer<({Uint8List pcm, int sampleRate})>();
    _pending[id] = waiter;
    _send!.send({
      'op': 'synthesize',
      'id': id,
      'dir': dirPath,
      'lang': lang,
      'text': text,
      'sid': speakerId,
      'speed': speed,
    });
    return waiter.future;
  }

  void dispose() {
    _send?.send({'op': 'dispose'});
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _send = null;
    for (final waiter in _pending.values) {
      if (!waiter.isCompleted) waiter.completeError(StateError('Kokoro worker disposed'));
    }
    _pending.clear();
  }

  static void _workerMain(SendPort parent) {
    final inbox = ReceivePort();
    parent.send(inbox.sendPort);
    sherpa.OfflineTts? tts;
    String? loadedDir;
    var initialized = false;

    inbox.listen((message) {
      if (message is! Map) return;
      final op = message['op'];
      if (op == 'dispose') {
        tts?.free();
        tts = null;
        loadedDir = null;
        inbox.close();
        return;
      }
      if (op != 'synthesize') return;
      final id = message['id'] as int;
      try {
        if (!initialized) {
          sherpa.initBindings();
          initialized = true;
        }
        final dir = message['dir'] as String;
        final lang = message['lang'] as String;
        // Initialize once per directory; per-sentence lang rides in extra['lang'].
        if (tts == null || loadedDir != dir) {
          tts?.free();
          tts = null;
          loadedDir = null;
          final threads = Platform.numberOfProcessors.clamp(2, 4);
          final created = sherpa.OfflineTts(
            sherpa.OfflineTtsConfig(
              model: sherpa.OfflineTtsModelConfig(
                kokoro: sherpa.OfflineTtsKokoroModelConfig(
                  model: '$dir/model.int8.onnx',
                  voices: '$dir/voices.bin',
                  tokens: '$dir/tokens.txt',
                  dataDir: '$dir/espeak-ng-data',
                  lexicon: '',
                  lang: 'hi',
                ),
                numThreads: threads,
                debug: false,
                provider: 'cpu',
              ),
            ),
          );
          tts = created;
          loadedDir = dir;
        }
        final generated = tts!.generateWithConfig(
          text: message['text'] as String,
          config: sherpa.OfflineTtsGenerationConfig(
            sid: message['sid'] as int,
            speed: (message['speed'] as num).toDouble().clamp(0.5, 2.0),
            silenceScale: 0.2,
            extra: {'lang': lang},
          ),
        );
        final pcm = float32ToPcm16Bytes(generated.samples);
        parent.send({
          'id': id,
          'pcm': TransferableTypedData.fromList([pcm]),
          'sampleRate': generated.sampleRate > 0 ? generated.sampleRate : 24000,
        });
      } on Object catch (error) {
        parent.send({'id': id, 'error': error.toString()});
      }
    });
  }
}

final _sharedKokoroWorker = _KokoroWorker();

/// Quick one-shot synthesis used by the Voice Settings preview button.
Future<bool> previewKokoroVoice({
  required SpeechAudio audio,
  required int speakerId,
  required double speed,
  String? text,
}) async {
  if (!await isLocalKokoroInstalled()) return false;
  final dir = await localKokoroDir();
  final voice = kokoroVoiceById(speakerId);
  final rawText = text ??
      (voice.lang == 'hi'
          ? 'नमस्ते, मैं Kokoro ऑफ़लाइन आवाज़ हूँ। अब मैं पूरा जवाब पढ़ सकती हूँ।'
          : 'Hello, I am Kokoro running offline on your phone. I can read your full reply now.');
  final chunks = splitKokoroChunks(rawText);
  if (chunks.isEmpty) return false;
  final id = 'kokoro-preview-${DateTime.now().microsecondsSinceEpoch}';
  var opened = false;
  for (final chunk in chunks) {
    final result = await _sharedKokoroWorker.synthesize(
      dirPath: dir.path,
      text: chunk,
      speakerId: speakerId,
      speed: speed,
      lang: resolveKokoroLang(speakerId, chunk),
    );
    if (result.pcm.isEmpty) continue;
    if (!opened) {
      opened = true;
      if (!await audio.open(id, rate: result.sampleRate, call: false, levels: false)) return false;
    }
    await audio.write(id, result.pcm);
  }
  if (!opened) return false;
  await audio.end(id);
  return true;
}

typedef KokoroSynthesizeFn = Future<({Uint8List pcm, int sampleRate})> Function({
  required String text,
  required int speakerId,
  required double speed,
  required String lang,
});

int _kokoroStreams = 0;

/// [SpeechOut] implementation that synthesizes sentences offline via Kokoro-82M
/// and streams 24 kHz mono PCM16 into [SpeechAudio].
class KokoroOut implements SpeechOut {
  KokoroOut(
    this._audio, {
    required this.speakerId,
    this.speed = 1.0,
    this.call = false,
    this.levels = false,
    @visibleForTesting KokoroSynthesizeFn? synthesize,
    @visibleForTesting Future<bool> Function()? installedCheck,
  }) : _synthesizeOverride = synthesize,
       _installedCheck = installedCheck {
    _sub = _audio.events.listen(_onAudioEvent);
  }

  final SpeechAudio _audio;
  final int speakerId;
  final double speed;
  final bool call;
  final bool levels;
  final KokoroSynthesizeFn? _synthesizeOverride;
  final Future<bool> Function()? _installedCheck;

  final String id = 'kokoro-${++_kokoroStreams}';
  final _chunker = SpeechChunker(first: 10, target: 45, max: 160);
  final _queue = Queue<String>();
  final _heardPieces = <String>[];
  final _events = StreamController<SpeechOutEvent>.broadcast();
  late final StreamSubscription<SpeechAudioEvent> _sub;

  bool _finished = false;
  bool _stopped = false;
  bool _ended = false;
  bool _opened = false;
  bool _writing = false;
  bool _endSent = false;
  int _spokenChunks = 0;
  Object? _lastSynthError;

  @override
  Stream<SpeechOutEvent> get events => _events.stream;

  @override
  bool get ended => _ended;

  @override
  String get heard => _heardPieces.join(' ');

  @override
  bool get canDuck => true;

  void _enqueuePieces(Iterable<String> pieces) {
    for (final piece in pieces) {
      _queue.addAll(splitKokoroChunks(piece));
    }
  }

  @override
  void add(String text) {
    if (_stopped || _ended || _finished) return;
    _chunker.add(text);
    _enqueuePieces(_chunker.take());
    unawaited(_drain());
  }

  @override
  void finish() {
    if (_stopped || _ended || _finished) return;
    _finished = true;
    _enqueuePieces(_chunker.take(final_: true));
    unawaited(_drain());
  }

  @override
  void duck(bool on) {
    if (_opened && !_stopped) unawaited(_audio.duck(id, on));
  }

  @override
  void stop() {
    if (_stopped || _ended) return;
    _stopped = true;
    _queue.clear();
    if (_opened) unawaited(_audio.stop());
    _close(const SpeechOutDone());
  }

  Future<void> _drain() async {
    if (_writing || _stopped || _ended) return;
    _writing = true;
    try {
      final ready = await (_installedCheck?.call() ?? isLocalKokoroInstalled());
      if (!ready) {
        _fail(StateError('Kokoro-82M model is not downloaded yet'));
        return;
      }
      final dirPath = _synthesizeOverride == null ? (await localKokoroDir()).path : '';
      while (_queue.isNotEmpty && !_stopped) {
        final piece = _queue.removeFirst();
        final lang = resolveKokoroLang(speakerId, piece);
        ({Uint8List pcm, int sampleRate}) result;
        try {
          result = _synthesizeOverride != null
              ? await _synthesizeOverride(
                  text: piece,
                  speakerId: speakerId,
                  speed: speed,
                  lang: lang,
                )
              : await _sharedKokoroWorker.synthesize(
                  dirPath: dirPath,
                  text: piece,
                  speakerId: speakerId,
                  speed: speed,
                  lang: lang,
                );
        } on Object catch (error) {
          _lastSynthError = error;
          debugPrint('KokoroOut: skipped chunk after synthesis error: $error');
          continue;
        }
        if (_stopped) return;
        if (result.pcm.isEmpty) {
          debugPrint('KokoroOut: empty PCM for chunk (${piece.length} chars, lang=$lang)');
          continue;
        }
        if (!_opened) {
          _opened = true;
          if (!await _audio.open(id, rate: result.sampleRate, call: call, levels: levels)) {
            _fail(StateError('Unable to open audio output for Kokoro-82M'));
            return;
          }
        }
        _heardPieces.add(piece);
        _spokenChunks++;
        var waiting = await _audio.write(id, result.pcm);
        if (waiting < 0 && !_stopped) {
          _fail(StateError('Audio stream closed while playing Kokoro-82M'));
          return;
        }
        while (waiting > 24000 * 2 * 2 && !_stopped) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          waiting = await _audio.waiting(id);
          if (waiting < 0) break;
        }
      }
    } on Object catch (error) {
      _fail(error);
      return;
    } finally {
      _writing = false;
    }
    if (_finished && _queue.isEmpty && !_stopped) {
      if (_endSent) return;
      _endSent = true;
      if (_opened) {
        unawaited(_audio.end(id));
      } else if (_spokenChunks == 0 && _lastSynthError != null) {
        _close(SpeechOutFailed(_lastSynthError!));
      } else {
        _close(const SpeechOutDone());
      }
    }
  }

  void _onAudioEvent(SpeechAudioEvent event) {
    switch (event) {
      case PlayEvent(id: final which, :final phase) when which == id:
        switch (phase) {
          case PlayPhase.start:
            if (!_events.isClosed) _events.add(const SpeechOutStarted());
          case PlayPhase.done:
          case PlayPhase.stopped:
            _close(const SpeechOutDone());
          case PlayPhase.error:
            _close(SpeechOutFailed(StateError('Kokoro playback failed')));
        }
      case PlayLevel(id: final which, :final value) when which == id && levels:
        if (!_events.isClosed) _events.add(SpeechOutLevel(value));
      default:
        break;
    }
  }

  void _fail(Object error) {
    if (_ended) return;
    _stopped = true;
    _queue.clear();
    if (_opened) unawaited(_audio.stop());
    _close(SpeechOutFailed(error));
  }

  void _close(SpeechOutEvent event) {
    if (_ended) return;
    _ended = true;
    if (!_events.isClosed) {
      _events.add(event);
      unawaited(_events.close());
    }
    unawaited(_sub.cancel());
  }
}

enum KokoroPhase { idle, downloading, extracting, ready, error }

class LocalKokoroState {
  const LocalKokoroState({
    this.phase = KokoroPhase.idle,
    this.doneBytes = 0,
    this.totalBytes = kokoroArchiveBytes,
    this.error,
  });

  final KokoroPhase phase;
  final int doneBytes;
  final int totalBytes;
  final String? error;

  double get progress => totalBytes > 0 ? (doneBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  LocalKokoroState copyWith({
    KokoroPhase? phase,
    int? doneBytes,
    int? totalBytes,
    String? error,
    bool clearError = false,
  }) => LocalKokoroState(
    phase: phase ?? this.phase,
    doneBytes: doneBytes ?? this.doneBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    error: clearError ? null : (error ?? this.error),
  );
}

/// Streams a `.tar.bz2` archive into [destParent] inside a background isolate
/// with path-traversal protection and bounded RAM usage.
Future<void> _extractTarBz2(String archivePath, String destParent) async {
  await Isolate.run(() {
    final tarPath = '$archivePath.tar';
    final bzInput = InputFileStream(archivePath);
    final tarOutput = OutputFileStream(tarPath);
    try {
      final ok = BZip2Decoder().decodeStream(bzInput, tarOutput);
      if (!ok) {
        throw const FormatException('Failed to decompress Kokoro bz2 archive');
      }
    } finally {
      bzInput.closeSync();
      tarOutput.closeSync();
    }

    final tarInput = InputFileStream(tarPath);
    try {
      final baseDir = Directory(destParent).absolute.path;
      TarDecoder().decodeStream(
        tarInput,
        storeData: true,
        keepEntries: false,
        callback: (entry) {
          final rawName = entry.name.replaceAll('\\', '/');
          if (rawName.isEmpty || rawName.startsWith('/') || rawName.split('/').contains('..')) {
            return;
          }
          final targetPath = '$baseDir/$rawName';
          if (entry.isDirectory) {
            Directory(targetPath).createSync(recursive: true);
          } else if (entry.isFile) {
            final outFile = File(targetPath);
            outFile.parent.createSync(recursive: true);
            final outStream = OutputFileStream(outFile.path);
            try {
              entry.writeContent(outStream);
            } finally {
              outStream.closeSync();
            }
          }
        },
      );
    } finally {
      tarInput.closeSync();
      final tarFile = File(tarPath);
      if (tarFile.existsSync()) tarFile.deleteSync();
    }
  });
}

class LocalKokoroController extends Notifier<LocalKokoroState> {
  static const _prefsKey = 'local_kokoro_tts_v1';
  http.Client? _client;
  bool _cancelled = false;
  late Future<void> _loaded;

  @override
  LocalKokoroState build() {
    ref.onDispose(() {
      _cancelled = true;
      _client?.close();
    });
    _loaded = _check();
    return const LocalKokoroState();
  }

  Future<void> _check() async {
    try {
      final installed = await isLocalKokoroInstalled();
      if (!ref.mounted) return;
      state = LocalKokoroState(
        phase: installed ? KokoroPhase.ready : KokoroPhase.idle,
        doneBytes: installed ? kokoroArchiveBytes : 0,
        totalBytes: kokoroArchiveBytes,
      );
    } on Object {
      // Leave idle.
    }
  }

  Future<void> refresh() async {
    await _loaded;
    if (!ref.mounted || state.phase == KokoroPhase.downloading || state.phase == KokoroPhase.extracting) return;
    await _check();
  }

  Future<void> download() async {
    await _loaded;
    if (!ref.mounted || state.phase == KokoroPhase.downloading || state.phase == KokoroPhase.extracting) return;
    _cancelled = false;
    final client = http.Client();
    _client = client;

    state = state.copyWith(
      phase: KokoroPhase.downloading,
      doneBytes: 0,
      totalBytes: kokoroArchiveBytes,
      clearError: true,
    );

    File? archiveFile;
    try {
      final root = await getApplicationSupportDirectory();
      final modelsParent = Directory('${root.path}/voice_models');
      await modelsParent.create(recursive: true);
      archiveFile = File('${modelsParent.path}/$kokoroArchiveFolder.tar.bz2');

      final request = http.Request('GET', Uri.parse(kokoroArchiveUrl));
      final response = await client.send(request);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode} downloading Kokoro-82M');
      }
      final total = response.contentLength ?? kokoroArchiveBytes;
      if (ref.mounted) state = state.copyWith(totalBytes: total);

      final sink = archiveFile.openWrite();
      var done = 0;
      try {
        await for (final chunk in response.stream) {
          if (_cancelled) break;
          sink.add(chunk);
          done += chunk.length;
          if (ref.mounted) state = state.copyWith(doneBytes: done);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (_cancelled) {
        if (await archiveFile.exists()) await archiveFile.delete();
        if (ref.mounted) state = const LocalKokoroState(phase: KokoroPhase.idle);
        return;
      }

      if (ref.mounted) state = state.copyWith(phase: KokoroPhase.extracting);
      await _extractTarBz2(archiveFile.path, modelsParent.path);
      if (await archiveFile.exists()) await archiveFile.delete();

      final installed = await isLocalKokoroInstalled();
      if (!installed) {
        throw const FileSystemException('Kokoro-82M archive extracted without expected model files');
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsKey, true);
      if (!ref.mounted) return;
      state = const LocalKokoroState(
        phase: KokoroPhase.ready,
        doneBytes: kokoroArchiveBytes,
        totalBytes: kokoroArchiveBytes,
      );
    } on Object catch (error) {
      if (archiveFile != null && await archiveFile.exists()) {
        await archiveFile.delete();
      }
      if (!ref.mounted) return;
      state = state.copyWith(
        phase: _cancelled ? KokoroPhase.idle : KokoroPhase.error,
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
    _sharedKokoroWorker.dispose();
    final dir = await localKokoroDir();
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefsKey);
    if (!ref.mounted) return;
    state = const LocalKokoroState(phase: KokoroPhase.idle);
  }
}

final localKokoroProvider = NotifierProvider<LocalKokoroController, LocalKokoroState>(
  LocalKokoroController.new,
);
