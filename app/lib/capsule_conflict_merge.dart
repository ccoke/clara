import 'package:flutter/material.dart';

import 'form_routes.dart';

class CapsuleConflictMergePage extends StatefulWidget {
  const CapsuleConflictMergePage({
    required this.initialTitle,
    required this.initialBody,
    required this.serverTitle,
    required this.serverBody,
    super.key,
  });

  final String initialTitle;
  final String initialBody;
  final String serverTitle;
  final String serverBody;

  @override
  State<CapsuleConflictMergePage> createState() =>
      _CapsuleConflictMergePageState();
}

class _CapsuleConflictMergePageState extends State<CapsuleConflictMergePage> {
  final _form = GlobalKey<FormState>();
  late final _title = TextEditingController(text: widget.initialTitle);
  late final _body = TextEditingController(text: widget.initialBody);

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState!.validate()) {
      Navigator.pop(context, (title: _title.text.trim(), body: _body.text));
    }
  }

  @override
  Widget build(BuildContext context) => ClaraFormPage(
    title: '手动合并内容',
    actionLabel: '继续合并',
    onSubmit: _submit,
    child: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('服务器版本', style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 8),
                  Text(widget.serverTitle),
                  if (widget.serverBody.isNotEmpty)
                    SelectableText(widget.serverBody),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _title,
            decoration: const InputDecoration(
              labelText: '合并后的标题',
              border: OutlineInputBorder(),
            ),
            validator: (value) => (value ?? '').trim().isEmpty ? '请输入标题' : null,
          ),
          const SizedBox(height: 14),
          TextFormField(
            controller: _body,
            minLines: 4,
            maxLines: 8,
            decoration: const InputDecoration(
              labelText: '合并后的正文',
              alignLabelWithHint: true,
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
    ),
  );
}
