// Floating live voice chat panel modeled after Antigravity's voice bar:
// sits above the composer in agent chats, drives [VoiceCallController] +
// [AgentCallConversation], and returns a compact [AgentVoiceSummary] for the
// post-call "Voice transcript" card.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../companion/companion_voice.dart';
import '../../../companion/companion_voice_source.dart';
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../speech/call/agent_call.dart';
import '../../../speech/call/thinking_cue.dart';
import '../../../speech/call/voice_call.dart';
import '../../../speech/deepseek_speech.dart';
import '../../../speech/read_aloud.dart';
import '../../../speech/speech_audio.dart';
import '../../../speech/speech_out.dart';
import '../../../speech/speech_settings.dart';
import '../../../speech/voice_cloud.dart';
import '../../../state/antigravity_native.dart';
import '../../../state/app_notes.dart';
import '../../../state/voice_state.dart';
import '../../common/app_sheet.dart';
import '../../settings/voice_settings_page.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../voice/voice_bridge.dart';

/// Snapshot kept after a voice chat ends so the chat can show the transcript card.
@immutable
class AgentVoiceSummary {
  const AgentVoiceSummary({
    required this.endedAt,
    required this.duration,
    required this.turns,
  });

  final DateTime endedAt;
  final Duration duration;
  final List<CallTurn> turns;

  String get preview {
    final last = turns.lastOrNull;
    if (last == null) return 'Voice session completed.';
    final raw = last.her.trim().isNotEmpty ? last.her.trim() : last.you.trim();
    return raw.length > 140 ? '${raw.substring(0, 137)}…' : raw;
  }
}

class AgentVoicePanel extends ConsumerStatefulWidget {
  const AgentVoicePanel({
    super.key,
    required this.label,
    required this.onClosed,
  });

  final String label;
  final ValueChanged<AgentVoiceSummary?> onClosed;

  @override
  ConsumerState<AgentVoicePanel> createState() => _AgentVoicePanelState();
}

class _AgentVoicePanelState extends ConsumerState<AgentVoicePanel> {
  late final VoiceCallController _call;
  late CompanionVoiceSettings _voice;
  CallPause _pause = CallPause.normal;
  DateTime? _startedAt;
  bool _collapsed = false;
  bool _closing = false;
  int _settling = 0;

  @override
  void initState() {
    super.initState();
    ref.read(readAloudProvider.notifier).stop();
    final container = ProviderScope.containerOf(context, listen: false);
    final callSettings = ref.read(callSettingsProvider.notifier);
    final voices = ref.read(speechVoiceSettingsProvider.notifier);
    _voice = ref.read(speechVoiceSettingsProvider) ?? voices.defaults;
    final speaker = ref.read(speechSpeakerProvider);
    final audio = ref.read(speechAudioProvider);
    final deepseek = ref.read(deepSeekSpeechProvider);
    final bridge = ref.read(voiceBridgeProvider);

    _call = VoiceCallController(
      audio: audio,
      conversation: AgentCallConversation(container),
      recognizer: () async {
        await _settleVoice(warm: _call.phase == CallPhase.starting);
        if (!mounted) return null;
        return ref.read(callRecognizerProvider)();
      },
      voice: () => speechOutFor(
        _voice,
        deepseek: deepseek,
        audio: audio,
        speaker: speaker,
        call: true,
        levels: true,
        gap: ref.read(deepSeekSpeechGapProvider),
      ),
      choices: () async {
        final saved = await callSettings.ready();
        _pause = saved.pause;
        return (
          bargeIn: saved.bargeIn,
          speaker: saved.speaker,
          spokenHint: saved.spoken ? appNote(appL10n.speechCallHint) : null,
          pause: saved.pause,
        );
      },
      permission: () async => await bridge.requestPermission() == VoicePermission.granted,
      cutNote: (heard) => appNote(heard.isEmpty ? appL10n.speechCallCutEarly : appL10n.speechCallCutNote(heard)),
      thinkingCue: () async {
        if ((await callSettings.ready()).cue && _call.cueStill) await playThinkingCue(audio);
      },
      keepInBackground: () async => (await callSettings.ready()).background,
      callTitle: widget.label,
    )..addListener(_onCallChanged);

    _startedAt = DateTime.now();
    Feel.haptic(Haptic.press);
    unawaited(_call.start());
  }

  Future<void> _settleVoice({bool warm = false}) async {
    final mine = ++_settling;
    var next = await ref.read(speechVoiceSettingsProvider.notifier).ready();
    if (!mounted) return;
    if (next.source == CompanionVoiceSource.deepseek) {
      final speech = await ref.read(deepSeekSpeechProvider)();
      if (speech == null) {
        next = next.copyWith(source: CompanionVoiceSource.system);
      } else {
        speech.close();
      }
    }
    if (!mounted || mine != _settling) return;
    if (next.source != CompanionVoiceSource.deepseek) {
      final speaker = ref.read(speechSpeakerProvider);
      unawaited(warm ? speaker.ready(next) : speaker.warmPhone());
    }
    _voice = next;
  }

  void _onCallChanged() {
    if (!mounted) return;
    setState(() {});
    if (_call.phase == CallPhase.ended && _call.ended == CallEnd.hungUp && !_closing) {
      _finish();
    }
  }

  void _finish() {
    if (_closing) return;
    _closing = true;
    final turns = _call.turns;
    final summary = turns.isEmpty
        ? null
        : AgentVoiceSummary(
            endedAt: DateTime.now(),
            duration: DateTime.now().difference(_startedAt ?? DateTime.now()),
            turns: turns,
          );
    Feel.tick();
    widget.onClosed(summary);
  }

  void _hangUp() {
    if (_call.phase != CallPhase.ended) {
      _call.hangUp();
    } else {
      _finish();
    }
  }

  void _cyclePause() {
    final next = switch (_pause) {
      CallPause.quick => CallPause.normal,
      CallPause.normal => CallPause.patient,
      CallPause.patient => CallPause.quick,
    };
    setState(() => _pause = next);
    _call.setPause(next);
    Feel.tick();
  }

  String _pauseLabel() => switch (_pause) {
    CallPause.quick => 'Fast',
    CallPause.normal => 'Normal',
    CallPause.patient => 'Slow',
  };

  String _endMessage(CallEnd? end) => switch (end) {
    CallEnd.noRecognizer => 'Voice recognizer is not configured yet. Open Voice settings to pick one.',
    CallEnd.permission => 'Microphone permission was denied. Allow mic access to talk live.',
    CallEnd.microphone => 'Could not open the microphone on this device.',
    CallEnd.background => 'Voice chat paused in the background.',
    CallEnd.failed => 'Voice chat stopped unexpectedly.',
    _ => 'Voice chat ended.',
  };

  @override
  void dispose() {
    _call.removeListener(_onCallChanged);
    _call.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final glowColor = isDark ? const Color(0x3338BDF8) : const Color(0x40A7E0FF);
    final level = math.max(_call.micLevel, _call.voiceLevel).clamp(0.0, 1.0);
    final ended = _call.phase == CallPhase.ended;
    final isListening = _call.phase == CallPhase.listening || _call.phase == CallPhase.hearing;
    final caption = _call.caption.trim();
    final heard = _call.heard.trim();

    Widget body;
    if (ended && _call.ended != CallEnd.hungUp) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        children: [
          Text(
            _endMessage(_call.ended),
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 15, height: 1.4),
          ),
          if (_call.ended == CallEnd.noRecognizer)
            FilledButton.tonal(
              onPressed: () => unawaited(
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const VoiceSettingsPage())),
              ),
              child: const Text('Voice settings'),
            ),
        ],
      );
    } else if (_call.phase == CallPhase.starting) {
      body = Text(
        'Starting voice chat…',
        style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 16),
      );
    } else if (_call.phase == CallPhase.speaking && caption.isNotEmpty) {
      body = Text(
        caption,
        maxLines: 5,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: scheme.onSurface, fontSize: 16, height: 1.45),
      );
    } else if (_call.phase == CallPhase.thinking) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          if (heard.isNotEmpty)
            Text(
              heard,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurface, fontSize: 15, height: 1.35),
            ),
          Text(
            'Thinking…',
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 14),
          ),
        ],
      );
    } else {
      body = Text(
        heard.isNotEmpty ? heard : (_call.muted ? 'Microphone muted.' : 'Listening. Ask anything.'),
        maxLines: 4,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: heard.isNotEmpty ? scheme.onSurface : scheme.onSurfaceVariant,
          fontSize: 16,
          height: 1.4,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.55)),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              scheme.surface,
              Color.alphaBlend(glowColor, scheme.surface),
            ],
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.08),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _VoiceBars(active: isListening || _call.phase == CallPhase.speaking, level: level, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _RoundIconButton(
                    tooltip: _call.muted ? 'Unmute mic' : 'Mute mic',
                    icon: _call.muted ? AppIcons.micMuted : AppIcons.voice,
                    active: _call.muted,
                    onPressed: () {
                      Feel.tick();
                      _call.setMuted(!_call.muted);
                    },
                  ),
                  const SizedBox(width: 6),
                  _RoundIconButton(
                    tooltip: _call.speaker ? 'Switch to earpiece' : 'Switch to speaker',
                    icon: _call.speaker ? AppIcons.readAloud : AppIcons.earpiece,
                    onPressed: () {
                      Feel.tick();
                      unawaited(_call.setSpeaker(!_call.speaker));
                    },
                  ),
                  const SizedBox(width: 6),
                  _PaceChip(label: _pauseLabel(), onPressed: _cyclePause),
                  const SizedBox(width: 2),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                    padding: EdgeInsets.zero,
                    tooltip: _collapsed ? 'Expand' : 'Collapse',
                    icon: Icon(
                      _collapsed ? AppIcons.collapse : AppIcons.expand,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: () => setState(() => _collapsed = !_collapsed),
                  ),
                  const SizedBox(width: 4),
                  Material(
                    color: colors.danger,
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: _hangUp,
                      child: const SizedBox.square(
                        dimension: 30,
                        child: Icon(AppIcons.close, size: 16, color: Colors.white),
                      ),
                    ),
                  ),
                ],
              ),
              if (!_collapsed) ...[
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.only(right: 8, bottom: 10),
                  child: body,
                ),
                if (AntigravityNative.supported)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      icon: const Icon(AppIcons.voice, size: 15),
                      label: const Text(
                        'Native Gemini Voice (no STT/TTS)',
                        style: TextStyle(fontSize: 12.5),
                      ),
                      onPressed: () {
                        Feel.tick();
                        _hangUp();
                        unawaited(AntigravityNative.open());
                      },
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _VoiceBars extends StatelessWidget {
  const _VoiceBars({required this.active, required this.level, required this.color});

  final bool active;
  final double level;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final boost = active ? (0.35 + level * 0.65) : 0.25;
    final heights = [8 + 6 * boost, 12 + 8 * boost, 7 + 5 * boost];
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        for (final h in heights)
          AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: 3,
            height: h,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    );
  }
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: active
            ? scheme.errorContainer
            : scheme.surfaceContainerHighest.withValues(alpha: 0.75),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 30,
            child: Icon(
              icon,
              size: 16,
              color: active ? scheme.onErrorContainer : scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class _PaceChip extends StatelessWidget {
  const _PaceChip({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onPressed,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.75),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 3,
          children: [
            Text(
              label,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: scheme.onSurface),
            ),
            Icon(AppIcons.expand, size: 12, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// Post-call "Voice transcript" card shown above the dock after hanging up.
class AgentVoiceTranscriptCard extends StatelessWidget {
  const AgentVoiceTranscriptCard({
    super.key,
    required this.summary,
    required this.onDismiss,
  });

  final AgentVoiceSummary summary;
  final VoidCallback onDismiss;

  String _formatDuration(Duration d) {
    final secs = d.inSeconds;
    if (secs < 60) return '${secs}s';
    final mins = d.inMinutes;
    final rem = secs % 60;
    return '${mins}m ${rem}s';
  }

  String _formatTime(DateTime t) {
    final hour = t.hour == 0 ? 12 : (t.hour > 12 ? t.hour - 12 : t.hour);
    final minute = t.minute.toString().padLeft(2, '0');
    final period = t.hour >= 12 ? 'PM' : 'AM';
    return '$hour:$minute $period';
  }

  void _open(BuildContext context) {
    unawaited(
      showAppSheet<void>(
        context,
        heightFactor: 0.72,
        builder: (sheet) {
          final scheme = Theme.of(sheet).colorScheme;
          return ListView.separated(
            padding: const EdgeInsets.all(20),
            itemCount: summary.turns.length,
            separatorBuilder: (_, _) => const SizedBox(height: 16),
            itemBuilder: (_, index) {
              final turn = summary.turns[index];
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  Align(
                    alignment: Alignment.centerRight,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(turn.you, style: TextStyle(color: scheme.onPrimaryContainer)),
                    ),
                  ),
                  if (turn.her.trim().isNotEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(turn.her, style: TextStyle(color: scheme.onSurface)),
                      ),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Expanded(child: Divider(thickness: 0.5)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  'Stopped voice chat · ${_formatDuration(summary.duration)}',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
              ),
              const Expanded(child: Divider(thickness: 0.5)),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: scheme.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.5)),
            ),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(AppIcons.document, size: 18, color: scheme.onSurface),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Voice transcript',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: scheme.onSurface),
                          ),
                          Text(
                            _formatTime(summary.endedAt),
                            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                      ),
                      onPressed: () => _open(context),
                      child: const Text('Open'),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                      padding: EdgeInsets.zero,
                      icon: Icon(AppIcons.close, size: 15, color: scheme.onSurfaceVariant),
                      onPressed: onDismiss,
                    ),
                  ],
                ),
                Text(
                  summary.preview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, color: scheme.onSurface, height: 1.4),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
