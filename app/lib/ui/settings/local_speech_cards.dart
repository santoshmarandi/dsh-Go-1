// Settings cards for the two free, offline, on-device speech engines bundled
// via sherpa_onnx (1.13.4):
//   - HandyOfflineSttCard: Whisper Base / Small (Hindi, English, Hinglish)
//   - KokoroTtsSettingsSection: Kokoro-82M multilingual TTS (Hindi & English)

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_voice_source.dart';
import '../../speech/local/local_kokoro_tts.dart';
import '../../speech/local/local_whisper_stt.dart';
import '../../speech/speech_audio.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

String _formatMb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(0)} MB';

class HandyOfflineSttCard extends ConsumerWidget {
  const HandyOfflineSttCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(localWhisperProvider);
    final ctrl = ref.read(localWhisperProvider.notifier);
    final colors = Theme.of(context).colorScheme;
    final busy = s.phase == LocalModelPhase.downloading;
    final ready = s.phase == LocalModelPhase.ready;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SettingsSwitchTile(
          key: const ValueKey('handy-whisper-enabled'),
          title: 'Use Handy Offline Whisper',
          subtitle: ready
              ? 'Active in voice calls · ${s.model.label} (${s.language.label})'
              : 'Download a model below to run free offline STT',
          value: s.enabled && ready,
          onChanged: ready ? (on) => unawaited(ctrl.setEnabled(on)) : null,
        ),
        SettingsTile(
          key: const ValueKey('handy-whisper-model'),
          title: 'Whisper model',
          subtitle: s.model.summary,
          chevron: false,
          trailing: DropdownButtonHideUnderline(
            child: DropdownButton<LocalWhisperModel>(
              value: s.model,
              onChanged: busy
                  ? null
                  : (next) {
                      if (next != null) unawaited(ctrl.setModel(next));
                    },
              items: [
                for (final m in LocalWhisperModel.values)
                  DropdownMenuItem(value: m, child: Text(m == LocalWhisperModel.base ? 'Base (160 MB)' : 'Small (375 MB)')),
              ],
            ),
          ),
        ),
        SettingsTile(
          key: const ValueKey('handy-whisper-lang'),
          title: 'Language',
          subtitle: 'Auto detects Hindi, English, and Hinglish per turn',
          chevron: false,
          trailing: DropdownButtonHideUnderline(
            child: DropdownButton<LocalWhisperLang>(
              value: s.language,
              onChanged: (next) {
                if (next != null) unawaited(ctrl.setLanguage(next));
              },
              items: [
                for (final l in LocalWhisperLang.values)
                  DropdownMenuItem(
                    value: l,
                    child: Text(switch (l) {
                      LocalWhisperLang.auto => 'Auto',
                      LocalWhisperLang.hindi => 'Hindi',
                      LocalWhisperLang.english => 'English',
                    }),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (busy) ...[
                LinearProgressIndicator(value: s.progress),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Downloading… ${_formatMb(s.doneBytes)} / ${_formatMb(s.totalBytes)}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    TextButton(
                      onPressed: ctrl.cancelDownload,
                      child: const Text('Cancel'),
                    ),
                  ],
                ),
              ] else if (ready) ...[
                Row(
                  children: [
                    Icon(AppIcons.selected, size: 18, color: colors.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Installed locally (${_formatMb(s.totalBytes)}) · Free & offline',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    TextButton(
                      onPressed: () => unawaited(ctrl.deleteModel()),
                      child: const Text('Delete'),
                    ),
                  ],
                ),
              ] else ...[
                if (s.phase == LocalModelPhase.error && s.error != null) ...[
                  Text(
                    s.error!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  key: const ValueKey('handy-whisper-download'),
                  onPressed: () => unawaited(ctrl.download()),
                  icon: const Icon(AppIcons.download, size: 18),
                  label: Text('Download ${s.model.label} (${_formatMb(s.model.totalBytes)})'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class KokoroTtsSettingsSection extends ConsumerStatefulWidget {
  const KokoroTtsSettingsSection({
    super.key,
    required this.settings,
    required this.onChanged,
  });

  final CompanionVoiceSettings settings;
  final ValueChanged<CompanionVoiceSettings> onChanged;

  @override
  ConsumerState<KokoroTtsSettingsSection> createState() => _KokoroTtsSettingsSectionState();
}

class _KokoroTtsSettingsSectionState extends ConsumerState<KokoroTtsSettingsSection> {
  bool _previewing = false;
  String? _previewError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(localKokoroProvider.notifier).refresh());
    });
  }

  Future<void> _preview() async {
    setState(() {
      _previewing = true;
      _previewError = null;
    });
    try {
      final audio = ref.read(speechAudioProvider);
      final ok = await previewKokoroVoice(
        audio: audio,
        speakerId: widget.settings.kokoroVoiceId,
        speed: widget.settings.kokoroSpeed,
      );
      if (!ok && mounted) {
        setState(() => _previewError = 'Download Kokoro-82M first to preview.');
      }
    } on Object catch (error) {
      if (mounted) setState(() => _previewError = error.toString());
    } finally {
      if (mounted) setState(() => _previewing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = ref.watch(localKokoroProvider);
    final ctrl = ref.read(localKokoroProvider.notifier);
    final colors = Theme.of(context).colorScheme;
    final busy = k.phase == KokoroPhase.downloading || k.phase == KokoroPhase.extracting;
    final ready = k.phase == KokoroPhase.ready;

    return SettingsSection(
      title: 'Kokoro-82M (Offline Hindi / English)',
      footer: const Text('Free on-device neural TTS via sherpa-onnx (~132 MB download, 24 kHz audio).'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (busy) ...[
                LinearProgressIndicator(value: k.phase == KokoroPhase.extracting ? null : k.progress),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        k.phase == KokoroPhase.extracting
                            ? 'Extracting Kokoro-82M…'
                            : 'Downloading… ${_formatMb(k.doneBytes)} / ${_formatMb(k.totalBytes)}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    if (k.phase == KokoroPhase.downloading)
                      TextButton(
                        onPressed: ctrl.cancelDownload,
                        child: const Text('Cancel'),
                      ),
                  ],
                ),
              ] else if (ready) ...[
                Row(
                  children: [
                    Icon(AppIcons.selected, size: 18, color: colors.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Ready offline (${_formatMb(kokoroArchiveBytes)})',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    TextButton(
                      onPressed: _previewing ? null : () => unawaited(_preview()),
                      child: Text(_previewing ? 'Playing…' : 'Test'),
                    ),
                    TextButton(
                      onPressed: () => unawaited(ctrl.deleteModel()),
                      child: const Text('Delete'),
                    ),
                  ],
                ),
              ] else ...[
                if (k.phase == KokoroPhase.error && k.error != null) ...[
                  Text(
                    k.error!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  key: const ValueKey('kokoro-download'),
                  onPressed: () => unawaited(ctrl.download()),
                  icon: const Icon(AppIcons.download, size: 18),
                  label: const Text('Download Kokoro-82M (132 MB)'),
                ),
              ],
              if (_previewError != null) ...[
                const SizedBox(height: 6),
                Text(
                  _previewError!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        SettingsTile(
          key: const ValueKey('kokoro-speed'),
          title: 'Speech speed',
          subtitle: '${widget.settings.kokoroSpeed.toStringAsFixed(2)}×',
          chevron: false,
          trailing: SizedBox(
            width: 150,
            child: Slider(
              value: widget.settings.kokoroSpeed.clamp(0.75, 1.5),
              min: 0.75,
              max: 1.5,
              divisions: 15,
              onChanged: (value) => widget.onChanged(widget.settings.copyWith(kokoroSpeed: value)),
            ),
          ),
        ),
        for (final voice in kokoroVoices)
          SettingsTile(
            key: ValueKey('kokoro-voice-${voice.id}'),
            title: voice.label,
            subtitle: '${voice.name} · ${voice.lang}',
            chevron: false,
            trailing: widget.settings.kokoroVoiceId == voice.id ? const Icon(AppIcons.selected, size: 20) : null,
            onTap: () => widget.onChanged(widget.settings.copyWith(kokoroVoiceId: voice.id)),
          ),
      ],
    );
  }
}
