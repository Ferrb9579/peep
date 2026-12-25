import 'package:flutter/material.dart';

import 'peep_theme.dart';

/// Account presentation owns form state; authentication stays in the controller.
class AccountScreen extends StatefulWidget {
  const AccountScreen({
    super.key,
    required this.signalingController,
    required this.emailController,
    required this.usernameController,
    required this.passwordController,
    required this.busy,
    required this.onCreateAccount,
    required this.onSignIn,
    this.error,
  });

  final TextEditingController signalingController;
  final TextEditingController emailController;
  final TextEditingController usernameController;
  final TextEditingController passwordController;
  final bool busy;
  final VoidCallback onCreateAccount;
  final VoidCallback onSignIn;
  final String? error;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  final _formKey = GlobalKey<FormState>();
  final _passwordFocus = FocusNode(debugLabel: 'Password');
  bool _createAccount = false;
  bool _showPassword = false;

  @override
  void initState() {
    super.initState();
    _passwordFocus.addListener(_refresh);
  }

  @override
  void dispose() {
    _passwordFocus.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {});

  void _submit() {
    if (widget.busy || !_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    (_createAccount ? widget.onCreateAccount : widget.onSignIn)();
  }

  void _switchMode() => setState(() {
    _createAccount = !_createAccount;
    _formKey.currentState?.reset();
  });

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 400),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // It looks away politely while a password is typed.
          PeepMark(
            width: 104,
            eyesClosed: _passwordFocus.hasFocus && !_showPassword,
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(24, 28, 24, 12),
            decoration: BoxDecoration(
              color: context.peep.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: context.peep.ink, width: 2),
            ),
            child: AutofillGroup(
              child: Form(key: _formKey, child: _fields(context)),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _fields(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        _createAccount ? 'Join Peep' : 'Sign in to Peep',
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 4),
      Text(
        'Private messages and calls.',
        style: TextStyle(color: context.peep.muted),
      ),
      const SizedBox(height: 22),
      if (_createAccount) ...[
        TextFormField(
          controller: widget.emailController,
          enabled: !widget.busy,
          keyboardType: TextInputType.emailAddress,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.email],
          validator: (value) =>
              value == null ||
                  !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(value.trim())
              ? 'Enter a valid email address.'
              : null,
          decoration: const InputDecoration(labelText: 'Email address'),
        ),
        const SizedBox(height: 14),
      ],
      TextFormField(
        controller: widget.usernameController,
        enabled: !widget.busy,
        autocorrect: false,
        textInputAction: TextInputAction.next,
        autofillHints: const [AutofillHints.username],
        validator: (value) =>
            value == null ||
                !RegExp(r'^[a-zA-Z0-9_-]{3,32}$').hasMatch(value.trim())
            ? 'Use 3–32 letters, numbers, underscores or hyphens.'
            : null,
        decoration: const InputDecoration(labelText: 'Username'),
      ),
      const SizedBox(height: 14),
      TextFormField(
        controller: widget.passwordController,
        focusNode: _passwordFocus,
        enabled: !widget.busy,
        obscureText: !_showPassword,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _submit(),
        autofillHints: [
          _createAccount ? AutofillHints.newPassword : AutofillHints.password,
        ],
        validator: (value) => value == null || value.isEmpty
            ? 'Enter your password.'
            : _createAccount && value.length < 8
            ? 'Use at least 8 characters.'
            : null,
        decoration: InputDecoration(
          labelText: 'Password',
          helperText: _createAccount ? 'At least 8 characters' : null,
          suffixIcon: IconButton(
            tooltip: _showPassword ? 'Hide password' : 'Show password',
            onPressed: () => setState(() => _showPassword = !_showPassword),
            icon: Icon(
              _showPassword
                  ? Icons.visibility_off_outlined
                  : Icons.visibility_outlined,
            ),
          ),
        ),
      ),
      if (widget.error != null) ...[
        const SizedBox(height: 14),
        Semantics(
          liveRegion: true,
          child: Text(
            widget.error!,
            style: TextStyle(
              color: context.peep.danger,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
      const SizedBox(height: 20),
      FilledButton(
        onPressed: widget.busy ? null : _submit,
        child: widget.busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(_createAccount ? 'Create account' : 'Sign in'),
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: widget.busy ? null : _switchMode,
        child: Text(
          _createAccount ? 'I already have an account' : 'New here? Join Peep',
        ),
      ),
      ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 4),
        childrenPadding: const EdgeInsets.only(top: 8, bottom: 12),
        shape: const Border(),
        collapsedShape: const Border(),
        title: Text(
          'Connection settings',
          style: TextStyle(fontSize: 13, color: context.peep.muted),
        ),
        children: [
          TextFormField(
            controller: widget.signalingController,
            enabled: !widget.busy,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(labelText: 'Server address'),
            validator: (value) {
              final uri = Uri.tryParse(value?.trim() ?? '');
              return uri == null ||
                      !['ws', 'wss'].contains(uri.scheme) ||
                      uri.host.isEmpty
                  ? 'Enter a ws:// or wss:// server address.'
                  : null;
            },
          ),
        ],
      ),
    ],
  );
}
