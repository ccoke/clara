import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';

Future<({CapsuleLocation? location})?> showCapsuleLocationPicker(
  BuildContext context, {
  required CapsuleLocation? current,
  required Future<List<CapsuleLocation>> recent,
}) => showModalBottomSheet(
  context: context,
  useSafeArea: true,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (_) => _CapsuleLocationPicker(current: current, recent: recent),
);

class _CapsuleLocationPicker extends StatefulWidget {
  const _CapsuleLocationPicker({required this.current, required this.recent});

  final CapsuleLocation? current;
  final Future<List<CapsuleLocation>> recent;

  @override
  State<_CapsuleLocationPicker> createState() => _CapsuleLocationPickerState();
}

class _CapsuleLocationPickerState extends State<_CapsuleLocationPicker> {
  static const _locationChannel = MethodChannel('clara/location');

  late final _name = TextEditingController(text: widget.current?.label);
  late CapsuleLocation? _point = widget.current;
  bool _locating = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _choose(CapsuleLocation location) {
    setState(() {
      _point = location;
      _name.text = location.label;
      _error = null;
    });
  }

  Future<void> _locate() async {
    setState(() {
      _locating = true;
      _error = null;
    });
    try {
      final data = await _locationChannel.invokeMethod<Object?>(
        'getCurrentLocation',
      );
      final location = CapsuleLocation.fromJson(data);
      if (!mounted) return;
      if (location == null) {
        setState(() => _error = '暂时无法获取当前位置，可以手动输入地点。');
      } else {
        _choose(location);
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _error = error.message ?? '暂时无法获取当前位置。');
      }
    } on MissingPluginException {
      if (mounted) setState(() => _error = '此设备可手动输入或选择最近地点。');
    } finally {
      if (mounted) setState(() => _locating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final coordinates = _point?.coordinates ?? '';
    final label = _name.text.trim();
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('胶囊地点', style: theme.textTheme.titleLarge),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _locating ? null : _locate,
                icon: _locating
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.my_location_outlined),
                label: Text(_locating ? '正在定位…' : '使用当前位置'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                maxLength: 120,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: '地点名称',
                  hintText: '手动输入或修改名称',
                  prefixIcon: Icon(Icons.place_outlined),
                  counterText: '',
                ),
              ),
              if (coordinates.isNotEmpty)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        coordinates,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: _locating
                          ? null
                          : () => setState(() => _point = null),
                      child: const Text('清除坐标'),
                    ),
                  ],
                ),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              const SizedBox(height: 16),
              Text('最近地点', style: theme.textTheme.titleSmall),
              FutureBuilder<List<CapsuleLocation>>(
                future: widget.recent,
                builder: (_, snapshot) {
                  final recent = snapshot.data;
                  if (recent == null && !snapshot.hasError) {
                    return const LinearProgressIndicator();
                  }
                  if (recent == null || recent.isEmpty) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Text('最近 7 条胶囊暂无可选地点'),
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final location in recent)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.history),
                          title: Text(location.displayName),
                          onTap: _locating ? null : () => _choose(location),
                        ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (widget.current != null)
                    TextButton(
                      onPressed: _locating
                          ? null
                          : () => Navigator.pop(context, (
                              location: null as CapsuleLocation?,
                            )),
                      child: const Text('移除地点'),
                    ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed:
                        _locating || (label.isEmpty && coordinates.isEmpty)
                        ? null
                        : () => Navigator.pop(context, (
                            location: CapsuleLocation(
                              label,
                              latitude: _point?.latitude,
                              longitude: _point?.longitude,
                            ),
                          )),
                    child: const Text('保存地点'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
