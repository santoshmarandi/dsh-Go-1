import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/speech/local/local_kokoro_tts.dart';
import 'package:dsh_app/speech/local/local_whisper_stt.dart';
import 'package:dsh_app/speech/speech_audio.dart';
import 'package:dsh_app/speech/speech_out.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSpeechAudio implements SpeechAudio {
  final _events = StreamController<SpeechAudioEvent>.broadcast();
  final openedIds = <String>[];
  final writes = <Uint8List>[];
  var ended = false;
  var stopped = false;

  @override
  Stream<SpeechAudioEvent> get events => _events.stream;

  @override
  bool get requiresSpeakerAck => false;

  @override
  Future<bool> open(String id, {int rate = 24000, bool call = false, bool levels = false}) async {
    openedIds.add(id);
    return true;
  }

  @override
  Future<int> write(String id, Uint8List bytes) async {
    writes.add(bytes);
    if (writes.length == 1) {
      _events.add(PlayEvent(id, PlayPhase.start));
    }
    return bytes.length;
  }

  @override
  Future<int> waiting(String id) async => 0;

  @override
  Future<void> end(String id) async {
    ended = true;
    _events.add(PlayEvent(id, PlayPhase.done));
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }

  @override
  Future<void> duck(String id, bool on) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _buildPcm16Wav(List<int> samples, {int sampleRate = 16000, int channels = 1}) {
  final dataBytes = samples.length * 2;
  final total = 44 + dataBytes;
  final out = Uint8List(total);
  final bd = ByteData.sublistView(out);
  void ascii(int off, String s) {
    for (var i = 0; i < s.length; i++) {
      out[off + i] = s.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  bd.setUint32(4, total - 8, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little); // PCM
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * channels * 2, Endian.little);
  bd.setUint16(32, channels * 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bd.setUint32(40, dataBytes, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return out;
}

void main() {
  test('decodeWavPcm16 decodes mono 16kHz PCM16 WAV accurately', () {
    final wav = _buildPcm16Wav([0, 16384, -16384, 32767, -32768]);
    final decoded = decodeWavPcm16(wav);
    expect(decoded.sampleRate, 16000);
    expect(decoded.samples.length, 5);
    expect(decoded.samples[0], closeTo(0.0, 1e-4));
    expect(decoded.samples[1], closeTo(0.5, 1e-4));
    expect(decoded.samples[2], closeTo(-0.5, 1e-4));
    expect(decoded.samples[3], closeTo(1.0, 1e-3));
    expect(decoded.samples[4], closeTo(-1.0, 1e-4));
  });

  test('decodeWavPcm16 rejects invalid header', () {
    expect(() => decodeWavPcm16(Uint8List(10)), throwsFormatException);
    final bad = Uint8List(64);
    expect(() => decodeWavPcm16(bad), throwsFormatException);
  });

  test('LocalWhisperModel and LocalWhisperLang metadata resolve cleanly', () {
    expect(LocalWhisperModel.fromId('small'), LocalWhisperModel.small);
    expect(LocalWhisperModel.fromId('unknown'), LocalWhisperModel.base);
    expect(LocalWhisperModel.base.files.length, 3);
    expect(LocalWhisperModel.small.totalBytes, greaterThan(LocalWhisperModel.base.totalBytes));
    expect(LocalWhisperLang.fromCode('hi'), LocalWhisperLang.hindi);
    expect(LocalWhisperLang.fromCode(''), LocalWhisperLang.auto);
  });

  test('Kokoro voice table uses verified sherpa-onnx speaker IDs and Hindi fallback', () {
    expect(kokoroVoiceById(31).name, 'hf_alpha');
    expect(kokoroVoiceById(31).lang, 'hi');
    expect(kokoroVoiceById(32).name, 'hf_beta');
    expect(kokoroVoiceById(33).name, 'hm_omega');
    expect(kokoroVoiceById(34).name, 'hm_psi');
    expect(kokoroVoiceById(3).name, 'af_heart');
    expect(kokoroVoiceById(21).lang, 'en-gb');
    // Devanagari forces Hindi phonemization even with an English voice selected.
    expect(resolveKokoroLang(3, 'नमस्ते bhai'), 'hi');
    expect(resolveKokoroLang(3, 'Hello world'), 'en-us');
    expect(resolveKokoroLang(21, 'Good evening'), 'en-gb');
  });

  test('float32ToPcm16Bytes clamps and encodes little-endian PCM16', () {
    final pcm = float32ToPcm16Bytes(Float32List.fromList([-2.0, -0.5, 0.0, 0.5, 2.0]));
    final bd = ByteData.sublistView(pcm);
    expect(pcm.length, 10);
    expect(bd.getInt16(0, Endian.little), -32768);
    expect(bd.getInt16(2, Endian.little), -16384);
    expect(bd.getInt16(4, Endian.little), 0);
    expect(bd.getInt16(6, Endian.little), 16384);
    expect(bd.getInt16(8, Endian.little), 32767);
  });

  test('CompanionVoiceSettings round-trips Kokoro voice id and speed', () {
    const settings = CompanionVoiceSettings(
      source: CompanionVoiceSource.kokoro,
      kokoroVoiceId: 33,
      kokoroSpeed: 1.15,
    );
    expect(settings.configured, isTrue);
    final restored = CompanionVoiceSettings.fromPlain(settings.plain());
    expect(restored.source, CompanionVoiceSource.kokoro);
    expect(restored.kokoroVoiceId, 33);
    expect(restored.kokoroSpeed, closeTo(1.15, 1e-6));
  });

  test('SpeechChunker splits Devanagari danda sentences', () {
    final chunker = SpeechChunker(first: 10, target: 20, max: 160);
    chunker.add('यह पहला वाक्य है। यह दूसरा वाक्य है। यह तीसरा वाक्य है॥ धन्यवाद।');
    final pieces = [...chunker.take(), ...chunker.take(final_: true)];
    expect(pieces.length, greaterThanOrEqualTo(3));
    expect(pieces.first, contains('यह पहला वाक्य है'));
    expect(pieces.join(' '), contains('तीसरा वाक्य'));
    expect(pieces.join(' '), contains('धन्यवाद'));
  });

  test('normalizeForKokoro and splitKokoroChunks handle Hindi, Hinglish, and long clauses', () {
    final normalized = normalizeForKokoro('नमस्ते॥ यह पहला वाक्य है। Hello world…');
    expect(normalized, isNot(contains('।')));
    expect(normalized, isNot(contains('॥')));
    expect(normalized, isNot(contains('…')));

    final chunks = splitKokoroChunks('नमस्ते भाई। This is sentence two! ये तीसरा वाक्य है? Final line.');
    expect(chunks.length, 4);
    expect(chunks[0], contains('नमस्ते भाई'));
    expect(chunks[1], 'This is sentence two!');
    expect(chunks[2], contains('तीसरा वाक्य'));
    expect(chunks[3], 'Final line.');

    final long = List.filled(40, 'bahut_lamba_shabd').join(' ');
    final splitLong = splitKokoroChunks(long, maxChars: 120);
    expect(splitLong.length, greaterThan(1));
    expect(splitLong.every((c) => c.length <= 120), isTrue);
  });

  test('KokoroOut reads every sentence even when one chunk returns empty or switches language', () async {
    final audio = _FakeSpeechAudio();
    final seen = <(String text, String lang)>[];
    final done = Completer<SpeechOutEvent>();

    final out = KokoroOut(
      audio,
      speakerId: 3, // English voice + Devanagari forces hi -> en-us switching
      installedCheck: () async => true,
      synthesize: ({required text, required speakerId, required speed, required lang}) async {
        seen.add((text, lang));
        if (seen.length == 2) {
          // Simulate one bad/empty chunk; remaining sentences MUST still play.
          return (pcm: Uint8List(0), sampleRate: 24000);
        }
        return (pcm: Uint8List(4800), sampleRate: 24000);
      },
    );

    out.events.listen((event) {
      if ((event is SpeechOutDone || event is SpeechOutFailed) && !done.isCompleted) {
        done.complete(event);
      }
    });

    out
      ..add('नमस्ते दोस्त। ')
      ..add('Second sentence skipped. ')
      ..add('Third sentence plays! ')
      ..add('चौथा वाक्य भी चलेगा।')
      ..finish();

    final terminal = await done.future.timeout(const Duration(seconds: 5));
    expect(terminal, isA<SpeechOutDone>());
    expect(seen.length, 4);
    expect(seen[0].$2, 'hi');
    expect(seen[1].$2, 'en-us');
    expect(seen[2].$2, 'en-us');
    expect(seen[3].$2, 'hi');
    expect(audio.openedIds.length, 1);
    expect(audio.writes.length, 3);
    expect(audio.ended, isTrue);
  });
}
