// 设置页里“语音输入”那一块：连着蓝牙耳机时用耳机麦克风（开关，默认开）。
import 'package:flutter/material.dart';

import '../../shared/widgets/section_card.dart';
import '../../icons/lucide_adapter.dart';
import '../aip_asr.dart';
import '../aip_bt_mic.dart';

class AipVoiceSection extends StatefulWidget {
  const AipVoiceSection({super.key});

  @override
  State<AipVoiceSection> createState() => _AipVoiceSectionState();
}

class _AipVoiceSectionState extends State<AipVoiceSection> {
  bool _checking = false;
  String? _status;

  Future<void> _check() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      await AipAsrSession.checkAccess();
      _status = '语音服务已就绪';
    } on AipAsrException catch (error) {
      _status = error.code == 'not_enabled'
          ? '当前手机的语音输入尚未开通，请联系管理员。'
          : error.message;
    } catch (_) {
      _status = '检查失败，请稍后重试。';
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = AipVoiceSettings.instance;
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) => SectionCard(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Material(
            type: MaterialType.transparency,
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: const Text('检查语音服务', style: TextStyle(fontSize: 15)),
              subtitle: Text(
                _checking ? '正在连接…' : _status ?? '仅检查连接和使用资格，不录音',
                style: TextStyle(fontSize: 12, height: 1.4, color: muted),
              ),
              trailing: _checking
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Lucide.RefreshCw, size: 18),
              onTap: _checking ? null : _check,
            ),
          ),
          // 卡片有底色：开关行的点按效果要画在它自己的 Material 上
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: const Text(
                '连着蓝牙耳机时用耳机麦克风',
                style: TextStyle(fontSize: 15),
              ),
              subtitle: Text(
                '用麦克风按钮说话时，如果连着带麦克风的蓝牙耳机，就用耳机的麦克风录，说完马上恢复。'
                '没连耳机、或者切不过去时，用手机自己的麦克风。',
                style: TextStyle(fontSize: 12, height: 1.4, color: muted),
              ),
              value: settings.bluetoothMic,
              onChanged: settings.setBluetoothMic,
            ),
          ),
        ],
      ),
    );
  }
}
