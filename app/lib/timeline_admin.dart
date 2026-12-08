import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'form_routes.dart';

String _message(Object error) =>
    error is ClaraApiException ? error.message : '操作失败，请稍后再试。';

String _date(DateTime date) => '${date.year}年${date.month}月${date.day}日';

class TimelineEditorSheet extends StatefulWidget {
  const TimelineEditorSheet({this.timeline, required this.save, super.key});

  final Timeline? timeline;
  final Future<void> Function(String name, DateTime date) save;

  @override
  State<TimelineEditorSheet> createState() => _TimelineEditorSheetState();
}

class _TimelineEditorSheetState extends State<TimelineEditorSheet> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.timeline?.name);
  late DateTime _startDate = widget.timeline?.countingStart ?? DateTime.now();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final earliest = DateTime(1900);
    final initialDate = _startDate.isAfter(now)
        ? now
        : _startDate.isBefore(earliest)
        ? earliest
        : _startDate;
    final date = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: earliest,
      lastDate: now,
    );
    if (date != null && mounted) setState(() => _startDate = date);
  }

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.save(_name.text.trim(), _startDate);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _message(error);
      });
    }
  }

  @override
  Widget build(BuildContext context) => ClaraFormSheet(
    title: widget.timeline == null ? '新建时间线' : '编辑时间线',
    actionLabel: _busy ? '正在保存…' : '保存',
    onSubmit: _submit,
    busy: _busy,
    child: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: _name,
            enabled: !_busy,
            maxLength: 60,
            textInputAction: TextInputAction.done,
            onFieldSubmitted: (_) => _submit(),
            decoration: const InputDecoration(
              labelText: '时间线名称',
              border: OutlineInputBorder(),
            ),
            validator: (value) =>
                (value ?? '').trim().isEmpty ? '请输入时间线名称' : null,
          ),
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: ListTile(
              leading: const Icon(Icons.calendar_month_outlined),
              title: const Text('开始日期'),
              subtitle: Text(_date(_startDate)),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : _pickDate,
            ),
          ),
          if (_error case final error?) ClaraFormError(error),
        ],
      ),
    ),
  );
}

class TimelineInvitePage extends StatefulWidget {
  const TimelineInvitePage({
    required this.api,
    required this.timeline,
    super.key,
  });

  final ClaraApi api;
  final Timeline timeline;

  @override
  State<TimelineInvitePage> createState() => _TimelineInvitePageState();
}

class _TimelineInvitePageState extends State<TimelineInvitePage> {
  String _role = 'viewer';
  String? _token;
  String? _error;
  bool _busy = false;

  Future<void> _generate() async {
    if (_busy || _token != null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final token = await widget.api.createInvitation(
        widget.timeline.id,
        role: _role,
      );
      if (mounted) setState(() => _token = token);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy(String token) async {
    try {
      await Clipboard.setData(ClipboardData(text: token));
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('邀请口令已复制')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final token = _token;
    return ClaraFormPage(
      title: '邀请家人',
      actionLabel: token != null
          ? '复制邀请口令'
          : _busy
          ? '正在生成…'
          : '生成邀请口令',
      onSubmit: token != null ? () => _copy(token) : _generate,
      busy: _busy,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.timeline.name,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 14),
          if (token == null)
            RadioGroup<String>(
              groupValue: _role,
              onChanged: (value) {
                if (value != null) setState(() => _role = value);
              },
              child: Column(
                children: [
                  Card(
                    child: RadioListTile<String>(
                      value: 'viewer',
                      enabled: !_busy,
                      title: const Text('查看者'),
                      subtitle: const Text('可以查看胶囊和参与互动'),
                    ),
                  ),
                  Card(
                    child: RadioListTile<String>(
                      value: 'editor',
                      enabled: !_busy,
                      title: const Text('编辑者'),
                      subtitle: const Text('还可以发布和编辑自己的胶囊'),
                    ),
                  ),
                ],
              ),
            )
          else
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_role == 'viewer' ? '查看者邀请口令' : '编辑者邀请口令'),
                    const SizedBox(height: 10),
                    SelectableText(token),
                    const SizedBox(height: 12),
                    const Text('家人注册时输入口令即可加入。口令 7 天内有效，只能使用一次。'),
                  ],
                ),
              ),
            ),
          if (_error case final error?) ClaraFormError(error),
        ],
      ),
    );
  }
}

enum _MemberAction { editor, viewer, transfer, remove }

class TimelineMembersPage extends StatefulWidget {
  const TimelineMembersPage({
    required this.api,
    required this.timeline,
    required this.userId,
    super.key,
  });

  final ClaraApi api;
  final Timeline timeline;
  final String userId;

  @override
  State<TimelineMembersPage> createState() => _TimelineMembersPageState();
}

class _TimelineMembersPageState extends State<TimelineMembersPage> {
  late var _members = widget.api.timelineMembers(widget.timeline.id);
  bool _busy = false;
  bool _changed = false;
  String? _error;

  Future<void> _apply(Map<String, dynamic> member, _MemberAction action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final id = '${member['id']}';
    final name = '${member['name'] ?? member['login']}';
    try {
      if (action == _MemberAction.transfer || action == _MemberAction.remove) {
        final transfer = action == _MemberAction.transfer;
        final accepted = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(transfer ? '移交时间线所有权？' : '移除成员？'),
            content: Text(
              transfer ? '移交给「$name」后，你将成为时间线编辑者。' : '「$name」将无法再访问这条时间线。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(transfer ? '确认移交' : '移除成员'),
              ),
            ],
          ),
        );
        if (!mounted || accepted != true) return;
      }
      switch (action) {
        case _MemberAction.transfer:
          await widget.api.transferTimelineOwnership(widget.timeline.id, id);
          if (mounted) Navigator.pop(context, true);
          return;
        case _MemberAction.remove:
          await widget.api.removeTimelineMember(widget.timeline.id, id);
        case _MemberAction.editor:
        case _MemberAction.viewer:
          await widget.api.updateTimelineMember(
            widget.timeline.id,
            id,
            action.name,
          );
      }
      if (mounted) {
        setState(() {
          _changed = true;
          _members = widget.api.timelineMembers(widget.timeline.id);
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy && !_changed,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && !_busy && _changed) Navigator.pop(context, true);
    },
    child: Scaffold(
      appBar: AppBar(title: const Text('成员管理')),
      body: _TimelineAdminList(
        timeline: widget.timeline,
        future: _members,
        error: _error,
        empty: '还没有成员',
        retry: () => setState(
          () => _members = widget.api.timelineMembers(widget.timeline.id),
        ),
        item: (context, member) {
          final role = member['role'];
          final isSelf = member['id'] == widget.userId;
          final label = switch (role) {
            'owner' => '所有者',
            'editor' => '编辑者',
            _ => '查看者',
          };
          return Card(
            child: ListTile(
              leading: const Icon(Icons.person_outline),
              title: Text('${member['name'] ?? member['login']}'),
              subtitle: Text(isSelf ? '$label · 你' : label),
              trailing: isSelf || widget.timeline.role != 'owner'
                  ? null
                  : PopupMenuButton<_MemberAction>(
                      enabled: !_busy,
                      tooltip: '管理成员',
                      onSelected: (action) => _apply(member, action),
                      itemBuilder: (context) => [
                        if (role != 'editor')
                          const PopupMenuItem(
                            value: _MemberAction.editor,
                            child: Text('设为编辑者'),
                          ),
                        if (role != 'viewer')
                          const PopupMenuItem(
                            value: _MemberAction.viewer,
                            child: Text('设为查看者'),
                          ),
                        const PopupMenuItem(
                          value: _MemberAction.transfer,
                          child: Text('移交所有权'),
                        ),
                        const PopupMenuItem(
                          value: _MemberAction.remove,
                          child: Text('移除成员'),
                        ),
                      ],
                    ),
            ),
          );
        },
      ),
    ),
  );
}

class TimelineInvitationsPage extends StatefulWidget {
  const TimelineInvitationsPage({
    required this.api,
    required this.timeline,
    super.key,
  });

  final ClaraApi api;
  final Timeline timeline;

  @override
  State<TimelineInvitationsPage> createState() =>
      _TimelineInvitationsPageState();
}

class _TimelineInvitationsPageState extends State<TimelineInvitationsPage> {
  late var _invitations = widget.api.timelineInvitations(widget.timeline.id);
  bool _busy = false;
  String? _error;

  void _refresh() => setState(
    () => _invitations = widget.api.timelineInvitations(widget.timeline.id),
  );

  Future<void> _copy(String token) async {
    try {
      await Clipboard.setData(ClipboardData(text: token));
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('邀请口令已复制')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  Future<void> _revoke(String token) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.revokeInvitation(token);
      if (mounted) _refresh();
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('邀请管理'),
      actions: [
        if (!widget.timeline.archived)
          IconButton(
            tooltip: '邀请家人',
            icon: const Icon(Icons.person_add_alt_1_outlined),
            onPressed: _busy
                ? null
                : () async {
                    await Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => TimelineInvitePage(
                          api: widget.api,
                          timeline: widget.timeline,
                        ),
                      ),
                    );
                    if (mounted) _refresh();
                  },
          ),
      ],
    ),
    body: _TimelineAdminList(
      timeline: widget.timeline,
      future: _invitations,
      error: _error,
      empty: '还没有邀请记录',
      retry: _refresh,
      item: (context, invitation) {
        final token = invitation['token'] as String? ?? '';
        final expires = DateTime.fromMillisecondsSinceEpoch(
          (invitation['expiresAt'] as num?)?.toInt() ?? 0,
        );
        final used = invitation['used'] == true;
        final expired = !expires.isAfter(DateTime.now());
        final role = invitation['role'] == 'viewer' ? '查看者' : '编辑者';
        final status = used
            ? '已接受'
            : expired
            ? '已过期'
            : '待接受 · 有效至 ${_date(expires)}';
        final label = token.length > 8 ? '${token.substring(0, 8)}…' : token;
        return Card(
          child: ListTile(
            leading: const Icon(Icons.vpn_key_outlined),
            title: Text('$role邀请 · $label'),
            subtitle: Text(status),
            trailing: !used && !expired && token.isNotEmpty
                ? PopupMenuButton<String>(
                    enabled: !_busy,
                    tooltip: '管理邀请',
                    onSelected: (action) =>
                        action == 'copy' ? _copy(token) : _revoke(token),
                    itemBuilder: (context) => const [
                      PopupMenuItem(value: 'copy', child: Text('复制邀请口令')),
                      PopupMenuItem(value: 'revoke', child: Text('撤销邀请')),
                    ],
                  )
                : null,
          ),
        );
      },
    ),
  );
}

class _TimelineAdminList extends StatelessWidget {
  const _TimelineAdminList({
    required this.timeline,
    required this.future,
    required this.empty,
    required this.retry,
    required this.item,
    this.error,
  });

  final Timeline timeline;
  final Future<List<Map<String, dynamic>>> future;
  final String empty;
  final VoidCallback retry;
  final String? error;
  final Widget Function(BuildContext, Map<String, dynamic>) item;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: future,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting &&
          !snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      final items = snapshot.data ?? const [];
      return SafeArea(
        top: false,
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          itemCount: items.length + 1,
          itemBuilder: (context, index) {
            if (index > 0) return item(context, items[index - 1]);
            return Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    timeline.name,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (error case final message?) ClaraFormError(message),
                  if (snapshot.hasError) ...[
                    ClaraFormError(_message(snapshot.error!)),
                    TextButton(onPressed: retry, child: const Text('重试')),
                  ] else if (items.isEmpty) ...[
                    const SizedBox(height: 16),
                    Text(empty),
                  ],
                ],
              ),
            );
          },
        ),
      );
    },
  );
}

class TimelineAlbumPeoplePage extends StatefulWidget {
  const TimelineAlbumPeoplePage({
    required this.api,
    required this.timeline,
    required this.people,
    required this.initialSelection,
    super.key,
  });

  final ClaraApi api;
  final Timeline timeline;
  final List<Map<String, dynamic>> people;
  final Set<int> initialSelection;

  @override
  State<TimelineAlbumPeoplePage> createState() =>
      _TimelineAlbumPeoplePageState();
}

class _TimelineAlbumPeoplePageState extends State<TimelineAlbumPeoplePage> {
  late final _selected = {...widget.initialSelection};
  String _query = '';
  String? _error;
  bool _busy = false;

  Future<void> _save() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.bindTimelineAIPeople(
        widget.timeline.id,
        _selected.toList(),
      );
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _message(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final people = widget.people
        .where((person) => '${person['name']}'.toLowerCase().contains(_query))
        .toList();
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('关联相册人物')),
        body: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.timeline.name,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                TextField(
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    hintText: '搜索人物',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: people.isEmpty
                      ? Center(
                          child: Text(
                            widget.people.isEmpty ? '相册还没有已识别的人物' : '没有找到匹配的人物',
                          ),
                        )
                      : ListView.builder(
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          itemCount: people.length,
                          itemBuilder: (context, index) {
                            final person = people[index];
                            final id = (person['id'] as num).toInt();
                            return CheckboxListTile(
                              key: ValueKey(id),
                              value: _selected.contains(id),
                              title: Text('${person['name']}'),
                              subtitle: Text('${person['mediaCount']} 项素材'),
                              onChanged: _busy
                                  ? null
                                  : (checked) => setState(() {
                                      if (checked == true) {
                                        _selected.add(id);
                                      } else {
                                        _selected.remove(id);
                                      }
                                    }),
                            );
                          },
                        ),
                ),
                if (_error case final error?) ClaraFormError(error),
                FilledButton(
                  onPressed: _busy ? null : _save,
                  child: Text(_busy ? '正在保存…' : '保存关联（${_selected.length}）'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class TimelineDeleteSheet extends StatefulWidget {
  const TimelineDeleteSheet({
    required this.timeline,
    required this.remove,
    super.key,
  });

  final Timeline timeline;
  final Future<void> Function(String name) remove;

  @override
  State<TimelineDeleteSheet> createState() => _TimelineDeleteSheetState();
}

class _TimelineDeleteSheetState extends State<TimelineDeleteSheet> {
  String _name = '';
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    if (_busy || _name != widget.timeline.name) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.remove(_name);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _message(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => ClaraFormSheet(
    title: '确认彻底删除',
    actionLabel: _busy ? '正在删除…' : '彻底删除',
    danger: true,
    busy: _busy,
    onSubmit: _name == widget.timeline.name ? _submit : null,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('请输入「${widget.timeline.name}」确认删除。此操作无法恢复。'),
        const SizedBox(height: 14),
        TextField(
          enabled: !_busy,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: '时间线名称',
            border: OutlineInputBorder(),
          ),
          onChanged: (value) => setState(() => _name = value),
          onSubmitted: (_) => _submit(),
        ),
        if (_error case final error?) ClaraFormError(error),
      ],
    ),
  );
}
