import 'dart:io';

import 'package:flutter/material.dart';

import 'api.dart';
import 'form_routes.dart';

class RegisterPage extends StatefulWidget {
  const RegisterPage({required this.api, super.key});

  final ClaraApi api;

  @override
  State<RegisterPage> createState() => _RegisterPageState();
}

class _RegisterPageState extends State<RegisterPage> {
  final _form = GlobalKey<FormState>();
  final _account = TextEditingController();
  final _name = TextEditingController();
  final _password = TextEditingController();
  final _invite = TextEditingController();
  bool _saving = false;
  String? _inviteError;
  String? _error;

  @override
  void dispose() {
    _account.dispose();
    _name.dispose();
    _password.dispose();
    _invite.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || !_form.currentState!.validate()) return;
    final account = _account.text.trim();
    final password = _password.text;
    setState(() {
      _saving = true;
      _error = null;
      _inviteError = null;
    });
    try {
      await widget.api.register(
        account,
        password,
        _name.text.trim(),
        _invite.text.trim(),
      );
      if (mounted) {
        Navigator.of(context).pop((account: account, password: password));
      }
    } catch (error) {
      if (!mounted) return;
      final message = error is HttpException
          ? error.message
          : '无法创建账号，请检查连接后重试';
      setState(() {
        if (error is ClaraApiException &&
            (error.data?['code'] == 'invalid_invite' ||
                (message.startsWith('邀请') &&
                    (error.statusCode == 400 || error.statusCode == 409)))) {
          _inviteError = message;
        } else {
          _error = message;
        }
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String? _required(String? value) =>
      (value ?? '').trim().isEmpty ? '请输入内容' : null;

  @override
  Widget build(BuildContext context) => ClaraFormPage(
    title: '创建 Clara 账号',
    actionLabel: _saving ? '创建中…' : '创建账号',
    busy: _saving,
    onSubmit: _submit,
    child: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: _name,
            enabled: !_saving,
            decoration: const InputDecoration(labelText: '你的称呼'),
            validator: _required,
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _account,
            enabled: !_saving,
            decoration: const InputDecoration(labelText: '账号'),
            validator: _required,
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _password,
            enabled: !_saving,
            obscureText: true,
            decoration: const InputDecoration(labelText: '密码（至少 6 位）'),
            validator: (value) =>
                (value?.length ?? 0) < 6 ? '密码至少需要 6 位' : null,
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _invite,
            enabled: !_saving,
            decoration: const InputDecoration(labelText: '邀请口令'),
            forceErrorText: _inviteError,
            validator: _required,
            onChanged: (_) {
              if (_inviteError != null) setState(() => _inviteError = null);
            },
            onFieldSubmitted: (_) => _submit(),
          ),
          if (_error case final message?) ClaraFormError(message),
        ],
      ),
    ),
  );
}
