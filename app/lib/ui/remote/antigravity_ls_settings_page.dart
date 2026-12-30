// Settings screen for connecting `antigravity-ls` to a live standalone/headless
// Antigravity `language_server` over Connect RPC.
//
// The Host stores `config.json` with mode 0600 and never sends the saved CSRF
// token back; this page only receives `hasToken` and `tokenTail`.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../state/agent_backend_state.dart';
import '../common/masked_text_controller.dart';
import '../features/feature_widgets.dart';
import '../providers/provider_widgets.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

const antigravityLsBackendId = 'antigravity-ls';

class AntigravityLsSettingsPage extends ConsumerStatefulWidget {
  const AntigravityLsSettingsPage({super.key});

  static Route<void> route() =>
      MaterialPageRoute<void>(builder: (_) => const AntigravityLsSettingsPage());

  @override
  ConsumerState<AntigravityLsSettingsPage> createState() => _AntigravityLsSettingsPageState();
}

class _AntigravityLsSettingsPageState extends ConsumerState<AntigravityLsSettingsPage> {
  final _address = TextEditingController();
  final _token = MaskedTextController();
  final _model = TextEditingController();
  AgentAntigravityLsConfig? _loaded;
  bool _loading = true;
  bool _saving = false;
  bool _clearToken = false;
  String? _addressError;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _address.dispose();
    _token.dispose();
    _model.dispose();
    super.dispose();
  }

  AgentChannel? _openChannel() {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null) return null;
    return connection.client.openAgentChannel();
  }

  Future<void> _load() async {
    final channel = _openChannel();
    if (!mounted) {
      if (channel != null) unawaited(channel.dispose());
      return;
    }
    if (channel == null) {
      setState(() {
        _loading = false;
        _error = 'Not connected to a Host.';
      });
      return;
    }
    try {
      final config = await channel.antigravityLsConfig();
      if (!mounted) return;
      setState(() {
        _loaded = config;
        _address.text = config.address ?? '';
        _model.text = config.model ?? '';
        _clearToken = false;
        _loading = false;
        _error = null;
      });
    } on DshException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } finally {
      unawaited(channel.dispose());
    }
  }

  Future<void> _save() async {
    final rawAddress = _address.text.trim();
    if (rawAddress.isEmpty) {
      setState(() => _addressError = 'Enter http://127.0.0.1:<PORT> or host:port');
      return;
    }
    setState(() {
      _saving = true;
      _addressError = null;
      _error = null;
    });
    final channel = _openChannel();
    if (!mounted) {
      if (channel != null) unawaited(channel.dispose());
      return;
    }
    if (channel == null) {
      setState(() {
        _saving = false;
        _error = 'Not connected to a Host.';
      });
      return;
    }
    try {
      final result = await channel.saveAntigravityLsConfig(
        address: rawAddress,
        csrfToken: _token.text,
        clearToken: _clearToken && _token.text.trim().isEmpty,
        model: _model.text,
      );
      if (!mounted) return;
      Feel.finished();
      _token.clear();
      setState(() {
        _loaded = result.config;
        _address.text = result.config.address ?? rawAddress;
        _model.text = result.config.model ?? '';
        _clearToken = false;
        _saving = false;
      });
      unawaited(ref.read(agentBackendsScanProvider.notifier).rescan());
      final item = result.item;
      final message = item == null
          ? 'Saved Antigravity Live LS settings.'
          : item.installed && item.auth == 'ok'
          ? 'Connected to live language server (${item.version ?? 'live'}).'
          : item.auth == 'missing'
          ? 'Server reached, but CSRF token was rejected.'
          : 'Saved, but could not reach the language server.';
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
    } on DshException catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        if (error is DshRemoteException && error.code == 'agent-backends/bad-request') {
          _addressError = error.message;
        } else {
          _error = error.message;
        }
      });
    } finally {
      unawaited(channel.dispose());
    }
  }

  Future<void> _clear() async {
    setState(() {
      _saving = true;
      _error = null;
      _addressError = null;
    });
    final channel = _openChannel();
    if (!mounted) {
      if (channel != null) unawaited(channel.dispose());
      return;
    }
    if (channel == null) {
      setState(() {
        _saving = false;
        _error = 'Not connected to a Host.';
      });
      return;
    }
    try {
      final result = await channel.clearAntigravityLsConfig();
      if (!mounted) return;
      Feel.tick();
      _token.clear();
      setState(() {
        _loaded = result.config;
        _address.text = result.config.address ?? '';
        _model.text = result.config.model ?? '';
        _clearToken = false;
        _saving = false;
      });
      unawaited(ref.read(agentBackendsScanProvider.notifier).rescan());
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Cleared saved Live LS config.')),
      );
    } on DshException catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error.message;
      });
    } finally {
      unawaited(channel.dispose());
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final colors = DshColors.of(context);
    final mono = AppType.mono(size: 15, color: scheme.onSurface, height: 1.4);
    final loaded = _loaded;
    final tokenHint = _clearToken
        ? 'Will clear saved token on save'
        : loaded?.hasToken == true
        ? 'Saved (${loaded!.tokenTail != null ? '…${loaded.tokenTail}' : 'set'}) — leave blank to keep'
        : 'Optional x-codeium-csrf-token';
    final fromEnv = loaded?.source == 'env';

    return AppPage.list(
      title: 'Antigravity Live LS',
      children: [
        if (_loading)
          const FeatureLoading()
        else ...[
          if (fromEnv)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: FeatureNote(
                'Currently overridden by ANTIGRAVITY_LS_ADDRESS on the Host. Saving here writes config.json, which takes effect once the env var is unset.',
              ),
            ),
          SettingsSection(
            title: 'Connection',
            children: [
              FormFieldGroup(
                children: [
                  FormFieldBlock(
                    label: 'Language server address',
                    child: TextField(
                      key: const ValueKey('antigravity-ls-address'),
                      controller: _address,
                      enabled: !_saving,
                      autocorrect: false,
                      keyboardType: TextInputType.url,
                      style: mono,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        hintText: 'http://127.0.0.1:42100',
                        errorText: _addressError,
                      ),
                      onChanged: (_) {
                        if (_addressError != null) setState(() => _addressError = null);
                      },
                    ),
                  ),
                  FormFieldBlock(
                    label: 'CSRF token',
                    child: TextField(
                      key: const ValueKey('antigravity-ls-token'),
                      controller: _token,
                      enabled: !_saving,
                      autocorrect: false,
                      enableSuggestions: false,
                      style: mono,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        hintText: tokenHint,
                        suffixIcon: IconButton(
                          tooltip: _token.masked ? 'Show token' : 'Hide token',
                          icon: Icon(_token.masked ? AppIcons.showSecret : AppIcons.hideSecret),
                          onPressed: () => setState(() => _token.masked = !_token.masked),
                        ),
                      ),
                      onChanged: (value) {
                        if (_clearToken && value.trim().isNotEmpty) {
                          setState(() => _clearToken = false);
                        }
                      },
                    ),
                  ),
                  if (loaded?.hasToken == true && loaded?.source == 'config')
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: _saving
                            ? null
                            : () => setState(() {
                                _clearToken = !_clearToken;
                                if (_clearToken) _token.clear();
                              }),
                        child: Text(_clearToken ? 'Keep saved token' : 'Remove saved token'),
                      ),
                    ),
                  FormFieldBlock(
                    label: 'Default model (optional)',
                    child: TextField(
                      key: const ValueKey('antigravity-ls-model'),
                      controller: _model,
                      enabled: !_saving,
                      autocorrect: false,
                      style: mono,
                      textInputAction: TextInputAction.done,
                      decoration: const InputDecoration(hintText: 'MODEL_GOOGLE_GEMINI_2_5_PRO'),
                      onSubmitted: (_) => unawaited(_save()),
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(_error!, style: TextStyle(color: colors.danger, fontSize: 13)),
            ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                FilledButton(
                  key: const ValueKey('antigravity-ls-save'),
                  onPressed: _saving ? null : () => unawaited(_save()),
                  child: Text(_saving ? 'Saving & checking…' : 'Save & connect'),
                ),
                if (loaded?.source == 'config')
                  OutlinedButton(
                    key: const ValueKey('antigravity-ls-clear'),
                    onPressed: _saving ? null : () => unawaited(_clear()),
                    child: const Text('Clear saved config'),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          const FeatureNote(
            'Runs against a standalone/headless Antigravity language_server speaking Connect RPC over HTTP/HTTPS. '
            'The token is stored on the Host with mode 0600 and never returned in full. '
            'Antigravity Desktop 2.34+ keeps its private token isolated; use `acp:agy` or a headless language_server for live two-way control.',
          ),
        ],
      ],
    );
  }
}
