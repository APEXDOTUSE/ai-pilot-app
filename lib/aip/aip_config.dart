// AI Pilot：品牌与网关的固定配置。
//
// 这个 App 只连接这一个网关。地址写死在这里，界面不显示、用户不能改；
// 网络白名单（aip_network_guard.dart）也只放行这里的主机名。

/// 这一版里被整体收起的上游功能。界面入口统一看这些开关，
/// 以后要放出某个功能时改这里，不用到处找。
abstract final class AipFeatures {
  /// 联网搜索（上游内置搜索和第三方搜索服务）。
  static const bool search = false;

  /// MCP、工具调用、技能。
  static const bool tools = false;

  /// 工作区、终端、手机上的 Linux 环境。
  static const bool workspace = false;

  /// 朗读（TTS）和上游的各种第三方语音识别服务、离线模型。
  static const bool voice = false;

  /// 语音输入（0.2.0 起）：输入栏的麦克风按钮，走我们自己的语音中转（lib/aip/aip_asr.dart）。
  static const bool voiceInput = true;

  /// 把录音当音频附件直接发给模型（上游功能，不转文字）。
  static const bool voiceAsAudio = false;

  /// WebDAV / S3 / 本地备份与恢复。
  static const bool backup = false;

  /// 记忆、世界书、指令注入、定时任务、操控手机、内置浏览器。
  static const bool extras = false;

  /// 多服务商管理（添加、导入、编辑地址和密钥）。
  static const bool providerManagement = false;

  /// 网络代理设置。
  static const bool proxy = false;

  /// 上游的更新检查、赞助页、文档站、在线字体。
  static const bool upstreamOnline = false;
}

abstract final class AipConfig {
  /// 应用名（临时名，正式分发前由负责人确认）。
  static const String appName = 'AI Pilot';

  /// 网关主机名：App 唯一允许连接的外部主机。
  static const String gatewayHost = 'claude-gpt.cc';

  /// 网关地址（账号接口在 /api/v1 下，模型接口在 /v1 下）。
  static const String gatewayOrigin = 'https://$gatewayHost';

  /// 两个固定服务商共用的接口根地址。
  static const String apiBase = '$gatewayOrigin/v1';

  /// 语音输入（边说边出字）的地址。**只在这里改。**协议见 aip-asr/docs/protocol.md。
  static const String asrUrl = 'wss://$gatewayHost/aip-asr/v1/stream';

  /// 仅自检包（编译时带 AIP_SELFTEST=true）生效：联调时把语音输入改接到局域网里的 mock，
  /// 例如 --dart-define=AIP_ASR_URL=ws://192.168.1.100:8797/aip-asr/v1/stream，
  /// 并用 mock 认的假凭证（--dart-define=AIP_ASR_TOKEN=sk-aaaa…）。正式包里这两项永远是空的。
  static const String debugAsrUrl = String.fromEnvironment('AIP_ASR_URL');
  static const String debugAsrCredential = String.fromEnvironment(
    'AIP_ASR_TOKEN',
  );

  /// 固定的三个服务商（键名同时是界面上的名称）。
  /// 0.2.12 起加入第三个：Grok（xAI，走 OpenAI 兼容接口）。
  static const String claudeProviderKey = 'Claude';
  static const String gptProviderKey = 'GPT';
  static const String grokProviderKey = 'Grok';
  static const List<String> providerKeys = [
    claudeProviderKey,
    gptProviderKey,
    grokProviderKey,
  ];

  static bool isOurProvider(String key) => providerKeys.contains(key);

  /// 专用密钥名称的前缀：AI Pilot · 手机 · Claude · <机型>。
  /// 和桌面端的“AI Pilot · Claude · <计算机名> · <编号>”同一前缀，
  /// 用户在平台“API 密钥”页面能一眼分出手机和电脑。
  static const String keyNamePrefix = 'AI Pilot';
  static const String keyNameDevice = '手机';

  /// 平台对密钥名称的限制是 100 字节，留出余量。
  static const int keyNameMaxBytes = 90;

  /// 取不到网关模型清单时用的预置清单。
  static const List<String> presetClaudeModels = [
    'claude-opus-5-5',
    'claude-sonnet-5-5',
    'claude-haiku-5-5',
    'claude-fable-5-1',
    'claude-fable-5',
    'claude-opus-5',
    'claude-sonnet-5',
    'claude-opus-4-8',
    'claude-sonnet-4-6',
    'claude-haiku-4-5-20251001',
  ];
  static const List<String> presetGptModels = ['gpt-6.1-sol'];
  static const List<String> presetGrokModels = [
    'grok-4.7',
    'grok-4.6',
    'grok-4.5',
    'grok-4.3',
    'grok-build-0.1',
    'grok-composer-2.5-fast',
  ];

  static const String defaultClaudeModel = 'claude-opus-5-5';
  static const String defaultGptModel = 'gpt-6.1-sol';
  static const String defaultGrokModel = 'grok-4.7';

  /// AGPL-3.0：上游项目和我们改造版的源码地址。
  static const String upstreamName = 'Kelivo';
  static const String upstreamRepo = 'https://github.com/Chevey339/kelivo';
  static const String upstreamCopyright = 'Copyright (C) Kelivo 作者及贡献者';

  /// 改造版源码的公开地址（AGPL-3.0 要求用户能拿到完整源码）。“关于”页那一行是可点的链接；
  /// 留空时显示 [sourceRepoPlaceholder]。
  static const String sourceRepo = 'https://github.com/APEXDOTUSE/ai-pilot-app';
  static const String sourceRepoPlaceholder =
      'AI Pilot 的 GitLab 仓库（ai-pilot），分支 mobile';
}
