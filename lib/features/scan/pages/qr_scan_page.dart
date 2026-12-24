// AI Pilot: this file was modified from Kelivo (AGPL-3.0, https://github.com/Chevey339/kelivo) between 2026-11-25 and 2026-12-24. See MODIFICATIONS.md.
import 'package:flutter/material.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';

/// AI Pilot：上游在这里用 mobile_scanner（Google ML Kit）扫二维码导入服务商。
/// ML Kit 自带向 Google 上报用量的组件，而导入服务商这个功能这一版已经收起，
/// 所以把这个依赖整个去掉，页面只留一个空壳，保证引用它的代码还能编译。
class QrScanPage extends StatelessWidget {
  const QrScanPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Lucide.ArrowLeft),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(l10n.qrScanPageTitle),
      ),
      body: const SizedBox.shrink(),
    );
  }
}
