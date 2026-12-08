import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'api.dart';
import 'avatar_crop.dart';
import 'cached_avatar.dart';
import 'form_routes.dart';

class AccountAvatar extends StatelessWidget {
  const AccountAvatar({
    required this.api,
    required this.user,
    this.radius = 20,
    super.key,
  });

  final ClaraApi api;
  final Map<String, dynamic> user;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final version = user['avatarVersion'];
    final placeholder = Icon(Icons.person_outline, size: radius);
    return CircleAvatar(
      radius: radius,
      child: version is String && version.isNotEmpty
          ? ClipOval(
              child: CachedAvatarImage(
                api: api,
                url: api.avatarUrl('${user['id']}', version),
                size: radius * 2,
                cacheWidth: (radius * 4).round(),
                errorBuilder: (_, _, _) => placeholder,
              ),
            )
          : placeholder,
    );
  }
}

class AccountProfilePage extends StatefulWidget {
  const AccountProfilePage({
    required this.api,
    required this.user,
    required this.onChanged,
    super.key,
  });

  final ClaraApi api;
  final Map<String, dynamic> user;
  final Future<void> Function(Map<String, dynamic>) onChanged;

  @override
  State<AccountProfilePage> createState() => _AccountProfilePageState();
}

class _AccountProfilePageState extends State<AccountProfilePage> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(
    text: '${widget.user['name'] ?? ''}',
  );
  late final _login = TextEditingController(
    text: '${widget.user['login'] ?? ''}',
  );
  late Map<String, dynamic> _user = widget.user;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _login.dispose();
    super.dispose();
  }

  Future<void> _update(
    Future<Map<String, dynamic>?> Function() action,
    String done,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final user = await action();
      if (user == null || !mounted) return;
      setState(() => _user = user);
      await widget.onChanged(user);
      if (mounted) _snack(done);
    } catch (error) {
      if (mounted) _snack(_profileError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _snack(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  Future<void> _pickAvatar() => _update(() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['jpg', 'jpeg', 'png'],
    );
    final path = result?.files.single.path;
    if (path == null || !mounted) return null;
    final crop = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(builder: (_) => AvatarCropPage(path: path)),
    );
    if (crop == null || !mounted) return null;
    final staging = await Directory.systemTemp.createTemp('clara-avatar-');
    try {
      final file = await File('${staging.path}/avatar.png').writeAsBytes(crop);
      if (!mounted) return null;
      return await widget.api.updateAvatar(file.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }, '头像已更新');

  String? _validateText(String? value) =>
      (value ?? '').trim().isEmpty ? '此项为必填' : null;

  Future<void> _saveProfile() async {
    if (!_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    await _update(() => widget.api.updateProfile(_name.text.trim()), '资料已保存');
  }

  Future<void> _openChangePassword() async {
    final updated = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => _ChangePasswordPage(api: widget.api)),
    );
    if (updated == true && mounted) _snack('密码已更新');
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: Scaffold(
      appBar: AppBar(title: const Text('个人资料')),
      body: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              children: [
                _profileCard(context),
                const SizedBox(height: 12),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    leading: const Icon(Icons.lock_outline),
                    title: const Text('修改密码'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy ? null : _openChangePassword,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _profileCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  AccountAvatar(api: widget.api, user: _user, radius: 32),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('头像', style: theme.textTheme.titleMedium),
                        Wrap(
                          spacing: 4,
                          children: [
                            TextButton(
                              onPressed: _busy ? null : _pickAvatar,
                              child: const Text('更换头像'),
                            ),
                            if (_user['avatarVersion'] != null)
                              TextButton(
                                onPressed: _busy
                                    ? null
                                    : () => _update(
                                        widget.api.removeAvatar,
                                        '头像已移除',
                                      ),
                                child: const Text('移除头像'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Divider(),
              const SizedBox(height: 12),
              TextFormField(
                controller: _login,
                readOnly: true,
                showCursor: false,
                decoration: InputDecoration(
                  labelText: '登录账号',
                  filled: true,
                  fillColor: theme.colorScheme.surfaceContainerLow,
                  border: const OutlineInputBorder(
                    borderSide: BorderSide.none,
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                  ),
                  suffixIcon: const Icon(Icons.lock_outline, size: 18),
                ),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _name,
                enabled: !_busy,
                maxLength: 80,
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _saveProfile(),
                decoration: const InputDecoration(
                  labelText: '称呼',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                  ),
                ),
                validator: _validateText,
              ),
              const SizedBox(height: 4),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton(
                  onPressed: _busy ? null : _saveProfile,
                  child: const Text('保存资料'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChangePasswordPage extends StatefulWidget {
  const _ChangePasswordPage({required this.api});

  final ClaraApi api;

  @override
  State<_ChangePasswordPage> createState() => _ChangePasswordPageState();
}

class _ChangePasswordPageState extends State<_ChangePasswordPage> {
  final _form = GlobalKey<FormState>();
  final _current = TextEditingController();
  final _next = TextEditingController();
  final _confirm = TextEditingController();
  final _visiblePasswords = <TextEditingController>{};
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || !_form.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.changePassword(_current.text, _next.text);
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      if (mounted) setState(() => _error = _profileError(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ClaraFormPage(
    title: '修改密码',
    actionLabel: _saving ? '保存中…' : '保存密码',
    busy: _saving,
    onSubmit: _submit,
    child: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _password(
            _current,
            '当前密码',
            (value) => (value ?? '').isEmpty ? '请输入当前密码' : null,
          ),
          const SizedBox(height: 12),
          _password(
            _next,
            '新密码',
            (value) => (value ?? '').length < 6 ? '密码至少需要 6 位' : null,
          ),
          const SizedBox(height: 12),
          _password(
            _confirm,
            '确认新密码',
            (value) => value != _next.text ? '两次输入的密码不一致' : null,
          ),
          if (_error case final message?) ClaraFormError(message),
        ],
      ),
    ),
  );

  Widget _password(
    TextEditingController controller,
    String label,
    String? Function(String?) validator,
  ) {
    final visible = _visiblePasswords.contains(controller);
    return TextFormField(
      controller: controller,
      enabled: !_saving,
      obscureText: !visible,
      autocorrect: false,
      enableSuggestions: false,
      textInputAction: controller == _confirm
          ? TextInputAction.done
          : TextInputAction.next,
      onFieldSubmitted: controller == _confirm ? (_) => _submit() : null,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(14)),
        ),
        suffixIcon: IconButton(
          tooltip: visible ? '隐藏$label' : '显示$label',
          onPressed: _saving
              ? null
              : () => setState(() {
                  if (visible) {
                    _visiblePasswords.remove(controller);
                  } else {
                    _visiblePasswords.add(controller);
                  }
                }),
          icon: Icon(
            visible ? Icons.visibility_off_outlined : Icons.visibility_outlined,
          ),
        ),
      ),
      validator: validator,
    );
  }
}

String _profileError(Object error) =>
    error is HttpException ? error.message : '暂时无法保存，请检查网络后重试';
