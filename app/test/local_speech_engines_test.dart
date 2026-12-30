import 'dart:typed_data';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/speech/local/local_kokoro_tts.dart';
import 'package:dsh_app/speech/local/local_whisper_stt.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
