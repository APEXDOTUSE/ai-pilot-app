// “关于”页：应用信息、开源许可（AGPL-3.0）和源码地址。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/providers/settings_provider.dart';
import '../../shared/widgets/section_card.dart';
import '../../shared/widgets/snackbar.dart';
import '../aip_config.dart';
import '../aip_telemetry.dart';
import 'aip_telemetry_section.dart';

class AipAboutPage extends StatefulWidget {
  const AipAboutPage({super.key});

  @override
  State<AipAboutPage> createState() => _AipAboutPageState();
}

class _AipAboutPageState extends State<AipAboutPage> {
  String _version = '';

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((p) {
      if (mounted) setState(() => _version = '${p.version}（${p.buildNumber}）');
    });
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showAppSnackBar(context, message: '已复制', type: NotificationType.success);
  }

  /// 用系统浏览器打开（由用户点击触发；App 自己不访问这个地址）。
  Future<void> _open(String url) async {
    final ok = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!ok) await _copy(url);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurface.withValues(alpha: 0.6);
    const hasSource = AipConfig.sourceRepo != '';

    Widget header(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 6),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: cs.onSurface.withValues(alpha: 0.8),
        ),
      ),
    );

    Widget row({
      required IconData icon,
      required String label,
      String? detail,
      VoidCallback? onTap,
    }) {
      return InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(
            children: [
              SizedBox(
                width: 36,
                child: Icon(icon, size: 20, color: cs.onSurface),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(fontSize: 15, color: cs.onSurface),
                    ),
                    if (detail != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        detail,
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  ],
                ),
              ),
              if (onTap != null)
                Icon(LucideIcons.chevronRight, size: 16, color: muted),
            ],
          ),
        ),
      );
    }

    Widget paragraph(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, height: 1.6, color: cs.onSurface),
      ),
    );

    return Scaffold(
      appBar: AppBar(title: const Text('关于')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const SizedBox(height: 12),
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Image.asset(
                'assets/app_icon.png',
                width: 76,
                height: 76,
                errorBuilder: (_, _, _) => Icon(
                  LucideIcons.messageCircle,
                  size: 56,
                  color: cs.primary,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text(
              AipConfig.appName,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 4),
          Center(
            child: Text(
              _version.isEmpty ? '' : '版本 $_version',
              style: TextStyle(fontSize: 13, color: muted),
            ),
          ),

          header('开源许可'),
          SectionCard(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              paragraph(
                '本应用是自由软件，基于开源项目 ${AipConfig.upstreamName} 修改而来，'
                '按 GNU Affero 通用公共许可证第 3 版（AGPL-3.0）发布，不提供任何担保。'
                '您有权获得本应用的完整源码，并在同一许可证下使用、修改和再分发。',
              ),
              row(
                icon: LucideIcons.code,
                label: '本应用源码',
                detail: hasSource
                    ? AipConfig.sourceRepo
                    : AipConfig.sourceRepoPlaceholder,
                onTap: hasSource ? () => _open(AipConfig.sourceRepo) : null,
              ),
              row(
                icon: LucideIcons.gitFork,
                label: '上游项目 ${AipConfig.upstreamName}',
                detail:
                    '${AipConfig.upstreamRepo}\n${AipConfig.upstreamCopyright}',
                onTap: () => _open(AipConfig.upstreamRepo),
              ),
              row(
                icon: LucideIcons.scale,
                label: '许可证全文（AGPL-3.0）',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const AipLicenseTextPage(),
                  ),
                ),
              ),
              row(
                icon: LucideIcons.package,
                label: '第三方开源组件',
                onTap: () => showLicensePage(
                  context: context,
                  applicationName: AipConfig.appName,
                  applicationVersion: _version,
                ),
              ),
            ],
          ),

          header('相对上游的修改'),
          SectionCard(
            crossAxisAlignment: CrossAxisAlignment.start,
            child: paragraph(
              '2026 年 11 月起，在 ${AipConfig.upstreamName} 1.3.7 的基础上修改：\n'
              '· 增加登录页（平台账号 / API 密钥），登录后才能使用；\n'
              '· 服务商固定为本平台的网关，自动准备密钥和模型清单，增加余额和今日用量；\n'
              '· 去掉更新检查、内置服务商、内置搜索等对其他服务器的连接，应用只连接本平台的网关；\n'
              '· 收起工作区、MCP、搜索、语音、备份等功能；\n'
              '· 更换名称和图标。',
            ),
          ),

          if (AipTelemetry.instance != null) header('使用情况与更新'),
          const AipTelemetrySection(),

          header('排查问题'),
          SectionCard(
            crossAxisAlignment: CrossAxisAlignment.start,
            child: SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              title: const Text('记录请求日志', style: TextStyle(fontSize: 15)),
              subtitle: Text(
                '打开后把发给平台的请求和返回记在这台手机上（含对话内容，密钥会打码），'
                '可在“设置 → 日志”里查看。日志不会上传；排查完请关闭。',
                style: TextStyle(fontSize: 12, height: 1.4, color: muted),
              ),
              value: context.watch<SettingsProvider>().requestLogEnabled,
              onChanged: (v) =>
                  context.read<SettingsProvider>().setRequestLogEnabled(v),
            ),
          ),

          header('数据'),
          SectionCard(
            crossAxisAlignment: CrossAxisAlignment.start,
            child: paragraph(
              '聊天记录只保存在这台手机上，按登录的账号分开存放。'
              '登录凭证和 API 密钥加密保存在系统密钥库中，退出登录时清除。',
            ),
          ),
        ],
      ),
    );
  }
}

class AipLicenseTextPage extends StatelessWidget {
  const AipLicenseTextPage({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('GNU AGPL-3.0')),
      body: FutureBuilder<String>(
        future: rootBundle.loadString('LICENSE'),
        builder: (context, snap) {
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            child: SelectableText(
              snap.data!,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                fontFamily: 'monospace',
                color: cs.onSurface,
              ),
            ),
          );
        },
      ),
    );
  }
}
