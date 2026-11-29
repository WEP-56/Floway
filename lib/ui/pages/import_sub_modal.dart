import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/operation_cancellation.dart';

import '../design/theme_scope.dart';
import '../store/store_scope.dart';
import '../widgets/controls.dart';
import '../widgets/feedback.dart';

class FlvpImportSubModal extends StatefulWidget {
  const FlvpImportSubModal({
    super.key,
    required this.platform,
    required this.onClose,
  });
  final FlvpPlatform platform;
  final VoidCallback onClose;
  @override
  State<FlvpImportSubModal> createState() => _FlvpImportSubModalState();
}

class _FlvpImportSubModalState extends State<FlvpImportSubModal> {
  String _name = '', _url = '', _server = '', _port = '';
  String _kind = 'remote', _protocol = 'http';
  String? _error;
  bool _busy = false;
  OperationCancellation? _operation;

  @override
  void dispose() {
    _operation?.cancel();
    super.dispose();
  }

  void _close() {
    if (!_busy || (_operation?.cancel() ?? true)) widget.onClose();
  }

  bool get _valid =>
      !_busy &&
      _name.trim().isNotEmpty &&
      switch (_kind) {
        'file' => true,
        'manual' => _server.trim().isNotEmpty && int.tryParse(_port) != null,
        _ => RegExp(
          r'^https?://\S+$',
          caseSensitive: false,
        ).hasMatch(_url.trim()),
      };

  Future<void> _submit() async {
    if (!_valid) return;
    final store = FlvpStoreScope.read(context);
    final operation = _operation = OperationCancellation();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await switch (_kind) {
        'file' => store.importFileConfiguration(
          _name.trim(),
          cancellation: operation,
        ),
        'manual' => store.createManualConfiguration(
          _name.trim(),
          _protocol,
          _server.trim(),
          _port,
          cancellation: operation,
        ),
        _ => store.importRemoteConfiguration(
          _name.trim(),
          _url.trim(),
          cancellation: operation,
        ),
      };
      if (!mounted) return;
      if (ok) {
        widget.onClose();
      } else if (!operation.cancelled) {
        setState(() => _error = store.toast?.message ?? '未导入配置');
      }
    } catch (_) {
      if (mounted) setState(() => _error = '导入失败，原配置保持不变');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _operation = null;
        });
      }
    }
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    setState(() => _url = data?.text?.trim() ?? '');
  }

  @override
  Widget build(BuildContext context) {
    final colors = FlvpThemeScope.colorsOf(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _close();
      },
      child: FlvpModal(
        platform: widget.platform,
        title: '导入订阅',
        subtitle: '链接 / 本地文件 / 手动配置',
        onClose: _close,
        footer: [
          FlvpButton(
            variant: FlvpButtonVariant.text,
            label: '取消',
            onPressed: _close,
          ),
          FlvpButton(
            label: _busy
                ? '处理中…'
                : (_kind == 'file'
                      ? '选择文件并导入'
                      : (_kind == 'manual' ? '创建' : '导入')),
            onPressed: _valid ? _submit : null,
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 16,
          children: [
            FlvpSegmented<String>(
              full: true,
              value: _kind,
              options: const [
                FlvpSegmentedOption('remote', '订阅链接'),
                FlvpSegmentedOption('file', '本地文件'),
                FlvpSegmentedOption('manual', '手动创建'),
              ],
              onChanged: (v) {
                if (!_busy) {
                  setState(() {
                    _kind = v;
                    _error = null;
                  });
                }
              },
            ),
            FlvpField(
              label: '名称',
              value: _name,
              placeholder: '为这份配置命名',
              onChanged: (v) {
                if (!_busy) setState(() => _name = v);
              },
            ),
            if (_kind == 'remote') ...[
              FlvpField(
                label: '订阅链接',
                value: _url,
                placeholder: 'https://',
                mono: true,
                onChanged: (v) {
                  if (!_busy) setState(() => _url = v);
                },
              ),
              FlvpTileButton(
                icon: 'ClipboardPaste',
                label: '从剪贴板粘贴',
                onTap: () {
                  if (!_busy) _paste();
                },
              ),
            ],
            if (_kind == 'manual') ...[
              FlvpSegmented<String>(
                value: _protocol,
                options: const [
                  FlvpSegmentedOption('http', 'HTTP'),
                  FlvpSegmentedOption('socks5', 'SOCKS5'),
                ],
                onChanged: (v) {
                  if (!_busy) setState(() => _protocol = v);
                },
              ),
              FlvpField(
                label: '服务器',
                value: _server,
                placeholder: 'IP 或域名',
                mono: true,
                onChanged: (v) {
                  if (!_busy) setState(() => _server = v);
                },
              ),
              FlvpField(
                label: '端口',
                value: _port,
                placeholder: '1–65535',
                mono: true,
                onChanged: (v) {
                  if (!_busy) setState(() => _port = v);
                },
              ),
            ],
            Text(
              _kind == 'manual' ? '当前支持无认证 HTTP / SOCKS5。默认通过此节点代理。' : '支持 Clash 配置、节点分享链接列表（含 Base64）和 Floway 配置。文件会保存为应用内快照。部分不支持的节点或字段会跳过并显示兼容提示；没有可用节点或配置结构错误时不会导入。',
              style: flvpText(12, weight: FontWeight.w400, color: colors.ink3),
            ),
            if (_error != null)
              Text(_error!, style: flvpText(12, color: colors.warn)),
          ],
        ),
      ),
    );
  }
}
