import 'package:material_ui/material_ui.dart';

import '../design/design.dart';
import '../src/rust/api/types.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/interaction.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/feedback/toast.dart';
import 'git_actions.dart';
import 'git_controller.dart';
import 'git_tags_section.dart' show InputBox;

/// Opens the identity form. [prompt] is the "before the first commit" wording. Returns whether an identity was saved.
Future<bool> showGitIdentityModal(BuildContext context, {required GitRepoController controller, bool prompt = false}) async {
  final saved = await showGhModal<bool>(
    context,
    (modal) => GitIdentityModal(controller: controller, prompt: prompt, onClose: (saved) => Navigator.of(modal).pop(saved)),
  );
  return saved ?? false;
}

/// Makes sure git has an identity before an action that makes a commit (commit, merge, revert, cherry-pick, continue).
/// The identity may have been set outside the app, so it is read again before asking. Returns false when the user
/// backs out, and the action must not run.
Future<bool> gitEnsureIdentity(BuildContext context, GitRepoController git) async {
  if (git.identityMissing) await git.reloadIdentity();
  if (!context.mounted) return false;
  if (!git.identityMissing) return true;
  return showGitIdentityModal(context, controller: git, prompt: true);
}

/// Sets the name and email git puts on commits, for every repository or for this one only. Validation lives in the
/// core; a refusal is shown inside the form.
class GitIdentityModal extends StatefulWidget {
  const GitIdentityModal({super.key, required this.controller, required this.onClose, this.prompt = false});

  final GitRepoController controller;
  final bool prompt;
  final ValueChanged<bool> onClose;

  @override
  State<GitIdentityModal> createState() => _GitIdentityModalState();
}

class _GitIdentityModalState extends State<GitIdentityModal> {
  late final TextEditingController _name = TextEditingController(text: widget.controller.identity?.name ?? '');
  late final TextEditingController _email = TextEditingController(text: widget.controller.identity?.email ?? '');
  IdentityScope _scope = IdentityScope.global;
  String? _error;
  bool _saving = false;
  bool _edited = false;

  @override
  void initState() {
    super.initState();
    _name.addListener(_onEdit);
    _email.addListener(_onEdit);
    _loadRepoScope();
  }

  @override
  void dispose() {
    _name.dispose();
    _email.dispose();
    super.dispose();
  }

  void _onEdit() {
    _edited = true;
    if (mounted) setState(() {});
  }

  /// An identity already set for this repository only is what the user is most likely changing.
  Future<void> _loadRepoScope() async {
    try {
      final local = await widget.controller.readIdentity(IdentityScope.repo);
      if (!mounted || local.name.isEmpty && local.email.isEmpty) return;
      setState(() {
        _scope = IdentityScope.repo;
        if (!_edited) {
          _name.removeListener(_onEdit);
          _email.removeListener(_onEdit);
          _name.text = local.name;
          _email.text = local.email;
          _name.addListener(_onEdit);
          _email.addListener(_onEdit);
        }
      });
    } catch (_) {}
  }

  bool get _canSave => !_saving && widget.controller.busy == null && _name.text.trim().isNotEmpty && _email.text.trim().isNotEmpty;

  Future<void> _save() async {
    if (!_canSave) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.controller.setIdentity(_scope, _name.text.trim(), _email.text.trim());
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = isBusyError(e) ? null : gitShortError(e);
        });
      }
      return;
    }
    ghToasts.pushToast(GhToastType.success, gitTr('identity_saved'));
    if (mounted) widget.onClose(true);
  }

  Widget _scopeCard(GhTheme theme, IdentityScope scope, String title) {
    final selected = _scope == scope;
    return GhPressable(
      key: ValueKey('git-identity-scope-${scope.name}'),
      onPressed: () => setState(() => _scope = scope),
      selected: selected,
      semanticLabel: title,
      borderRadius: BorderRadius.circular(theme.radiusItem),
      builder: (context, states) => GhAnimatedBox(
        color: selected ? theme.accent.withValues(alpha: 0.1) : (states.highlighted ? theme.raised : theme.base.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(theme.radiusItem),
        border: Border.all(color: selected ? theme.accent.withValues(alpha: 0.6) : theme.line.withValues(alpha: 0.6)),
        padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(2.5)),
        child: Row(
          spacing: theme.space(2),
          children: [
            GhIcon(GhIcons.check, size: theme.space(3.5), color: selected ? theme.accent : theme.muted.withValues(alpha: 0.2)),
            Expanded(
              child: Text(
                title,
                style: theme.text(size: GhTextSize.xs, weight: GhWeight.medium, color: theme.ink),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhModalShell(
      icon: GhIcon(GhIcons.user, size: theme.space(5), color: theme.accent),
      title: gitTr('identity_title'),
      maxWidth: GhModalWidth.md,
      onClose: _saving ? null : () => widget.onClose(false),
      footer: [
        const Spacer(),
        GhButton(onPressed: _saving ? null : () => widget.onClose(false), label: ghTr('cancel')),
        GhButton(
          key: const ValueKey('git-identity-save'),
          onPressed: _canSave ? _save : null,
          label: gitTr('identity_save'),
          variant: GhButtonVariant.primary,
          paddingX: 4,
        ),
      ],
      child: Padding(
        padding: EdgeInsets.fromLTRB(theme.space(6), 0, theme.space(6), theme.space(6)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: theme.space(2.5),
          children: [
            Text(
              widget.prompt ? gitTr('identity_prompt_desc') : gitTr('identity_desc'),
              style: theme.text(size: GhTextSize.xs, color: theme.muted, lineHeight: 1.625),
            ),
            InputBox(
              key: const ValueKey('git-identity-name'),
              controller: _name,
              placeholder: gitTr('identity_name_placeholder'),
              autofocus: true,
            ),
            InputBox(
              key: const ValueKey('git-identity-email'),
              controller: _email,
              placeholder: gitTr('identity_email_placeholder'),
              mono: true,
              onSubmitted: (_) => _save(),
            ),
            _scopeCard(theme, IdentityScope.global, gitTr('identity_scope_global')),
            _scopeCard(theme, IdentityScope.repo, gitTr('identity_scope_repo')),
            if (_error != null)
              Text(
                _error!,
                key: const ValueKey('git-identity-error'),
                style: theme.text(size: GhTextSize.xs, color: theme.dangerText),
              ),
          ],
        ),
      ),
    );
  }
}
