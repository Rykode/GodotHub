import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../api/git_auth.dart';
import '../../design/design.dart';
import '../../modals/git_auth_modal.dart';
import '../../src/rust/api/types.dart';
import '../../ui/controls/text_input.dart';
import '../../ui/core/i18n.dart';
import '../../ui/core/ui_settings.dart';
import '../../ui/feedback/confirm_dialog.dart';
import '../../ui/feedback/toast.dart';
import '../../versions/version_settings.dart';
import '../settings_icon_action.dart';
import '../settings_parts.dart';
import 'settings_buttons.dart';

String _ts(String key, {Map<String, Object?> args = const {}}) => ghTr('settings:$key', args: args);

void _toastError(Object error) => ghToasts.reportError(error);

/// GitHub and GitLab sign-in, self-hosted GitLab and personal access tokens. First block of the Git category.
class GitAccountsSection extends ConsumerStatefulWidget {
  const GitAccountsSection({super.key});

  @override
  ConsumerState<GitAccountsSection> createState() => _GitAccountsSectionState();
}

class _GitAccountsSectionState extends ConsumerState<GitAccountsSection> {
  GitAuthState? _gitAuth;

  final _gitlabUrl = TextEditingController();
  final _gitlabClientId = TextEditingController();
  bool _patOpen = false;
  final _patHost = TextEditingController();
  final _patUser = TextEditingController();
  final _patToken = TextEditingController();
  String? _patMessage;
  bool _patSaving = false;
  bool _accountBusy = false;

  @override
  void initState() {
    super.initState();
    _refreshGitAuth();
    for (final controller in [_gitlabUrl, _gitlabClientId]) {
      controller.addListener(_rebuild);
    }
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final controller in [_gitlabUrl, _gitlabClientId, _patHost, _patUser, _patToken]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _refreshGitAuth() async {
    try {
      final state = await GitAuthApi.getState();
      if (mounted) setState(() => _gitAuth = state);
    } catch (_) {}
  }

  void _signIn(String provider, {String? baseUrl, String? clientId}) {
    showGitAuthModal(context, provider: provider, baseUrl: baseUrl, clientId: clientId, onConnected: (_) => _refreshGitAuth()).ignore();
  }

  Future<void> _withAccountBusy(Future<void> Function() action) async {
    if (_accountBusy) return;
    setState(() => _accountBusy = true);
    try {
      try {
        await action();
      } catch (e) {
        _toastError(e);
      }
      await _refreshGitAuth();
    } finally {
      if (mounted) setState(() => _accountBusy = false);
    }
  }

  Future<void> _disconnect(String provider) async {
    final ok = await showGhConfirmDialog(
      context,
      title: _ts('git_disconnect_confirm_title'),
      description: _ts('git_disconnect_confirm_desc'),
      confirmLabel: _ts('git_disconnect'),
      variant: GhConfirmVariant.danger,
    );
    if (ok && mounted) await _withAccountBusy(() => GitAuthApi.disconnect(provider));
  }

  Future<void> _savePat() async {
    if (_patSaving) return;
    setState(() {
      _patSaving = true;
      _patMessage = null;
    });
    try {
      await GitAuthApi.savePat(_patHost.text, _patUser.text, _patToken.text);
      _patHost.clear();
      _patUser.clear();
      _patToken.clear();
      if (mounted) setState(() => _patOpen = false);
      await _refreshGitAuth();
    } catch (e) {
      if (mounted) setState(() => _patMessage = settingsErrorText(e));
    } finally {
      if (mounted) setState(() => _patSaving = false);
    }
  }

  Future<void> _removePat(String host) async {
    final ok = await showGhConfirmDialog(
      context,
      title: _ts('git_pat_remove_confirm_title'),
      description: _ts('git_pat_remove_confirm_desc', args: {'host': host}),
      confirmLabel: _ts('git_pat_remove'),
      variant: GhConfirmVariant.danger,
    );
    if (ok && mounted) await _withAccountBusy(() => GitAuthApi.removePat(host));
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return SettingsSubsection(
      id: 'git-accounts',
      title: _ts('git_accounts_title'),
      searchText:
          '${_ts('git_accounts_title')} ${_ts('git_sign_in_github')} ${_ts('git_sign_in_gitlab')} ${_ts('git_pat_title')} ${_ts('github_token_title')} ${_ts('test')}',
      child: _git(theme, _gitAuth?.github),
    );
  }

  Widget _card(GhTheme theme, List<Widget> children) => Container(
    padding: EdgeInsets.all(theme.space(4)),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(theme.radiusItem),
      border: Border.all(color: theme.outline.withValues(alpha: 0.5)),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: theme.space(2.5), children: children),
  );

  Widget _cardHeading(GhTheme theme, FaIconData icon, Color color, String label, {Widget? chip}) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: theme.space(2),
    children: [
      GhIcon(icon, size: theme.space(4), color: color),
      Text(
        label,
        style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
      ),
      ?chip,
    ],
  );

  Widget _connectedChip(GhTheme theme, String text) => Container(
    padding: EdgeInsets.symmetric(horizontal: theme.space(1.5), vertical: theme.space(0.5)),
    decoration: BoxDecoration(
      color: theme.mint.withValues(alpha: 0.15),
      borderRadius: BorderRadius.circular(theme.radiusMd),
      border: Border.all(color: theme.mint.withValues(alpha: 0.3)),
    ),
    child: Text(
      text,
      style: theme.text(size: GhTextSize.x3s, weight: GhWeight.semibold, color: theme.mintText),
    ),
  );

  Widget _providerCard(GhTheme theme, {required String provider, required FaIconData icon, required Color color, required String name}) {
    final account = provider == 'github' ? _gitAuth?.github : _gitAuth?.gitlab;
    final host = account?.host;
    return _card(theme, [
      Row(
        spacing: theme.space(4),
        children: [
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: _cardHeading(
                theme,
                icon,
                color,
                name,
                chip: account == null
                    ? null
                    : _connectedChip(
                        theme,
                        host != null && host.isNotEmpty
                            ? _ts('git_connected_to', args: {'host': host, 'username': account.username})
                            : _ts('git_connected_as', args: {'username': account.username}),
                      ),
              ),
            ),
          ),
          if (account != null)
            SettingsButton(
              onPressed: _accountBusy ? null : () => _disconnect(provider),
              label: _ts('git_disconnect'),
              tone: SettingsButtonTone.dangerQuiet,
              compact: true,
            )
          else
            SettingsButton(
              onPressed: () => _signIn(provider),
              label: _ts(provider == 'github' ? 'git_sign_in_github' : 'git_sign_in_gitlab'),
              tone: SettingsButtonTone.accent,
              compact: true,
            ),
        ],
      ),
    ]);
  }

  Widget _input(
    GhTheme theme,
    TextEditingController controller,
    String placeholder, {
    bool obscure = false,
    bool mono = true,
    Color? background,
    GhTextSize size = GhTextSize.xs,
    double padX = 3.5,
    double padY = 2.5,
    ValueChanged<String>? onSubmitted,
  }) => GhTextInput(
    controller: controller,
    placeholder: placeholder,
    semanticLabel: placeholder,
    obscureText: obscure,
    mono: mono,
    size: size,
    onSubmitted: onSubmitted,
    background: background ?? theme.overlay,
    borderColor: theme.outline.withValues(alpha: 0.5),
    focusBorderColor: theme.accentDim,
    borderRadius: BorderRadius.circular(theme.radiusItem),
    padding: EdgeInsets.symmetric(horizontal: theme.space(padX), vertical: theme.space(padY)),
  );

  Widget _git(GhTheme theme, GitAccountInfo? github) {
    final pats = _gitAuth?.pats ?? const <GitPatInfo>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: theme.space(3),
      children: [
        _providerCard(theme, provider: 'github', icon: GhIcons.github, color: theme.ink, name: 'GitHub'),
        _providerCard(theme, provider: 'gitlab', icon: GhIcons.gitlab, color: theme.amber, name: 'GitLab'),
        _card(theme, [
          _cardHeading(theme, GhIcons.plug, theme.accentBright, _ts('git_self_hosted_title')),
          Text(
            _ts('git_self_hosted_desc'),
            style: theme.text(size: GhTextSize.x2s, color: theme.muted, lineHeight: 1.625),
          ),
          Row(
            spacing: theme.space(2),
            children: [
              Expanded(child: _input(theme, _gitlabUrl, _ts('git_self_hosted_url_placeholder'))),
              Expanded(child: _input(theme, _gitlabClientId, _ts('git_self_hosted_client_id'))),
            ],
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: SettingsButton(
              onPressed: _gitlabUrl.text.trim().isEmpty || _gitlabClientId.text.trim().isEmpty
                  ? null
                  : () => _signIn('gitlab', baseUrl: _gitlabUrl.text.trim(), clientId: _gitlabClientId.text.trim()),
              label: _ts('git_sign_in_self_hosted'),
              tone: SettingsButtonTone.quiet,
              compact: true,
            ),
          ),
        ]),
        _card(theme, [
          _cardHeading(theme, GhIcons.code, theme.danger, _ts('git_pat_title')),
          if (pats.isEmpty && !_patOpen)
            Text(
              _ts('git_pat_empty'),
              style: theme.text(size: GhTextSize.xs, color: theme.mutedText(0.6)),
            ),
          if (pats.isNotEmpty)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: theme.space(2),
              children: [for (final pat in pats) _patRow(theme, pat)],
            ),
          if (_patOpen) _patForm(theme) else _addPatButton(theme),
        ]),
        if (github == null)
          Container(
            padding: EdgeInsets.only(top: theme.space(5)),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: theme.line)),
            ),
            child: const GithubTokenField(),
          ),
      ],
    );
  }

  Widget _patRow(GhTheme theme, GitPatInfo pat) => Container(
    padding: EdgeInsets.symmetric(horizontal: theme.space(3.5), vertical: theme.space(2.5)),
    decoration: BoxDecoration(
      color: theme.overlay,
      borderRadius: BorderRadius.circular(theme.radiusBtn),
      border: Border.all(color: theme.outline.withValues(alpha: 0.5)),
    ),
    child: Row(
      spacing: theme.space(3),
      children: [
        Expanded(
          child: Row(
            spacing: theme.space(2),
            children: [
              Text(
                pat.host,
                style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, mono: true, color: theme.ink),
              ),
              Flexible(
                child: Text(
                  pat.username,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x2s, color: theme.muted),
                ),
              ),
            ],
          ),
        ),
        SettingsIconAction(
          icon: GhIcons.trash,
          label: _ts('git_pat_remove'),
          onPressed: _accountBusy ? null : () => _removePat(pat.host),
          radius: theme.radiusBtn,
          box: null,
          padding: theme.space(1.5),
          idle: theme.muted.withValues(alpha: 0.6),
          tooltipSide: GhSide.left,
        ),
      ],
    ),
  );

  Widget _patForm(GhTheme theme) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: theme.space(2.5),
    children: [
      Row(
        spacing: theme.space(2),
        children: [
          Expanded(child: _input(theme, _patHost, _ts('git_pat_host_placeholder'), onSubmitted: (_) => FocusScope.of(context).nextFocus())),
          Expanded(child: _input(theme, _patUser, _ts('git_pat_username'), onSubmitted: (_) => FocusScope.of(context).nextFocus())),
        ],
      ),
      _input(theme, _patToken, _ts('git_pat_token'), obscure: true, onSubmitted: (_) => _savePat()),
      if (_patMessage != null)
        Text(
          _patMessage!,
          style: theme.text(size: GhTextSize.x2s, color: theme.dangerText),
        ),
      Row(
        spacing: theme.space(2),
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          SettingsButton(
            onPressed: () => setState(() {
              _patOpen = false;
              _patMessage = null;
            }),
            label: ghTr('cancel'),
            tone: SettingsButtonTone.quiet,
            compact: true,
            radius: theme.radiusItem,
            paddingX: 3.5,
          ),
          SettingsButton(
            onPressed: _patSaving ? null : _savePat,
            label: _ts('git_pat_save'),
            tone: SettingsButtonTone.accent,
            compact: true,
            radius: theme.radiusItem,
          ),
        ],
      ),
    ],
  );

  Widget _addPatButton(GhTheme theme) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: SettingsButton(
      onPressed: () => setState(() => _patOpen = true),
      label: _ts('git_pat_add'),
      icon: GhIcons.plus,
      tone: SettingsButtonTone.quiet,
      compact: true,
      radius: theme.radiusItem,
    ),
  );
}
