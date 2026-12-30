// Live voice chat adapter for external agents (Antigravity `acp:agy`,
// `antigravity-ls`, Claude, Codex, custom ACP). Mirrors ChatCallConversation:
// each recognized utterance is sent as a normal message through
// [agentChatProvider], and every assistant reply step in the turn streams out
// so TTS speaks while the agent writes.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/agent_backend_state.dart';
import 'voice_call.dart';

class AgentCallConversation implements CallConversation {
  AgentCallConversation(this._container);

  final ProviderContainer _container;
  final _replies = StreamController<CallReply>.broadcast();
  ProviderSubscription<AgentChatView>? _sub;
  Set<String> _before = const {};
  bool _tracking = false;
  bool _sawRunning = false;
  bool _disposed = false;
  String _last = '';
  Timer? _idle;

  @override
  Stream<CallReply> get replies => _replies.stream;

  @override
  bool get waiting {
    final view = _container.read(agentChatProvider);
    return view.approvals.isNotEmpty || view.questions.isNotEmpty;
  }

  void _ensureListening() {
    if (_sub != null || _disposed) return;
    _sub = _container.listen<AgentChatView>(agentChatProvider, (_, next) => _changed(next));
  }

  @override
  Future<bool> send(String text) async {
    if (_disposed) return false;
    _ensureListening();
    final view = _container.read(agentChatProvider);
    final controller = _container.read(agentChatProvider.notifier);
    _before = {
      for (final item in view.items)
        if (item is AssistantChatItem) item.key,
    };
    _tracking = true;
    _sawRunning = view.running;
    _last = '';

    final bool ok;
    if (view.questions.length == 1 && view.questions.single.questions.length == 1 && view.approvals.isEmpty) {
      final request = view.questions.single;
      await controller.answer(request, [QuestionAnswer(request.questions.single.id, custom: text)]);
      ok = true;
    } else {
      ok = await controller.send(text);
    }

    if (!ok) {
      _tracking = false;
      return false;
    }
    if (_disposed) return true;
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 90), () {
      if (_tracking && !_sawRunning) _done();
    });
    return true;
  }

  void _changed(AgentChatView view) {
    if (!_tracking) return;
    if (view.running) _sawRunning = true;
    final steps = [
      for (final item in view.items)
        if (item is AssistantChatItem && !_before.contains(item.key) && item.text.trim().isNotEmpty) item.text.trim(),
    ];
    final text = steps.join('\n');
    if (text != _last && text.length >= _last.length) {
      _last = text;
      if (!_replies.isClosed) _replies.add(CallReply(text, done: false));
    }
    if (_sawRunning && !view.running) _done();
  }

  void _done() {
    if (!_tracking) return;
    _tracking = false;
    _idle?.cancel();
    if (!_replies.isClosed) _replies.add(CallReply(_last, done: true));
  }

  @override
  Future<void> interrupt() async {
    _tracking = false;
    _idle?.cancel();
    if (_container.read(agentChatProvider).running) {
      await _container.read(agentChatProvider.notifier).stop();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _idle?.cancel();
    _sub?.close();
    _sub = null;
    unawaited(_replies.close());
  }
}
