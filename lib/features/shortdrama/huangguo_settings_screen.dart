import 'package:flutter/material.dart';

import '../../core/theme/cineo_theme.dart';
import '../../data/huangguo/huangguo_client.dart';
import '../../data/huangguo/huangguo_settings_store.dart';

/// Lets the user type the 红果短剧 address and key on this phone.
/// A config pushed from the Hub takes priority and is shown read-only.
class HuangguoSettingsScreen extends StatefulWidget {
  const HuangguoSettingsScreen(
      {super.key, required this.store, this.onChanged});

  final HuangguoSettingsStore store;
  final VoidCallback? onChanged;

  @override
  State<HuangguoSettingsScreen> createState() => _HuangguoSettingsScreenState();
}

class _HuangguoSettingsScreenState extends State<HuangguoSettingsScreen> {
  final _baseController = TextEditingController();
  final _keyController = TextEditingController();
  bool _hasLocal = false;
  bool _hasCloud = false;
  String? _cloudBaseUrl;
  bool _busy = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseController.dispose();
    _keyController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final local = await widget.store.localConfig();
    final cloud = await widget.store.cloudConfig();
    if (!mounted) return;
    setState(() {
      _hasLocal = local != null;
      _hasCloud = cloud != null;
      _cloudBaseUrl = cloud?.baseUrl;
      _baseController.text = local?.baseUrl ?? '';
    });
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.store.saveLocal(
        baseUrl: _baseController.text,
        apiKey: _keyController.text,
      );
      _keyController.clear();
      widget.onChanged?.call();
      await _load();
      if (mounted) setState(() => _message = '已保存');
    } on HuangguoException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    await widget.store.clearLocal();
    _keyController.clear();
    _baseController.clear();
    widget.onChanged?.call();
    await _load();
    if (mounted) setState(() => _message = '已清除本机配置');
  }

  @override
  Widget build(BuildContext context) {
    final status = _hasCloud
        ? '已启用（来自 Hub）：“短剧”使用红果短剧'
        : _hasLocal
            ? '已在本机配置'
            : '未配置。配置后片库会出现“短剧”分类';
    return Scaffold(
      appBar: AppBar(title: const Text('红果短剧')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(status),
          const SizedBox(height: 20),
          if (_hasCloud)
            // Managed by Hub: read-only panel like TMDB, no local inputs.
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: CineoColors.surface,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('红果短剧由云端管理',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  const Text('请在 Cineo Hub 管理页修改地址和密钥。'),
                  const SizedBox(height: 12),
                  Text('接口地址：${_cloudBaseUrl ?? ''}'),
                  const Text('密钥已由 Hub 下发，本机加密保存，不回显。'),
                ],
              ),
            )
          else ...[
            TextField(
              controller: _baseController,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                  labelText: '接口地址', hintText: 'https://…'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _keyController,
              enabled: !_busy,
              obscureText: true,
              decoration: InputDecoration(
                labelText: _hasLocal ? '密钥（留空则保留已保存的密钥）' : '密钥',
              ),
            ),
            const SizedBox(height: 16),
            if (_message != null) Text(_message!),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _save,
              child: const Text('保存'),
            ),
            if (_hasLocal) ...[
              const SizedBox(height: 8),
              TextButton(
                onPressed: _busy ? null : _clear,
                child: const Text('清除本机配置'),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
