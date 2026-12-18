// 0.2.4：推理档位默认 xhigh；不支持 xhigh 的模型退到它支持的最高一档；用户选过的不动。
// 同时核对真正发给网关的请求体里写的是什么（Claude /v1/messages、GPT chat/completions 与 responses）。
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/models/model_spec.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_dialects.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_level_options.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_selection.dart';
import 'package:Kelivo/core/services/model_spec/model_spec_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/business_test_harness.dart';

ProviderConfig _claude() => ProviderConfig(
  id: AipConfig.claudeProviderKey,
  enabled: true,
  name: AipConfig.claudeProviderKey,
  apiKey: '',
  baseUrl: AipConfig.apiBase,
  providerType: ProviderKind.claude,
  models: AipConfig.presetClaudeModels,
);

ProviderConfig _gpt({bool responses = false}) => ProviderConfig(
  id: AipConfig.gptProviderKey,
  enabled: true,
  name: AipConfig.gptProviderKey,
  apiKey: '',
  baseUrl: AipConfig.apiBase,
  providerType: ProviderKind.openai,
  chatPath: '/chat/completions',
  useResponseApi: responses,
  models: const ['gpt-6.1-sol', 'gpt-5.4', 'gpt-4o'],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('退档顺序：xhigh → high → medium → low → minimal；只能开关的不给', () {
    expect(
      aipDefaultReasoningLevel(const [
        ReasoningLevel.low,
        ReasoningLevel.high,
        ReasoningLevel.xhigh,
        ReasoningLevel.max,
      ]),
      ReasoningLevel.xhigh,
    );
    // 有 max 没有 xhigh：不往上跳到 max，取 high
    expect(
      aipDefaultReasoningLevel(const [
        ReasoningLevel.low,
        ReasoningLevel.medium,
        ReasoningLevel.high,
        ReasoningLevel.max,
      ]),
      ReasoningLevel.high,
    );
    expect(
      aipDefaultReasoningLevel(const [
        ReasoningLevel.low,
        ReasoningLevel.medium,
      ]),
      ReasoningLevel.medium,
    );
    expect(aipDefaultReasoningLevel(const []), isNull);
  });

  test('我们的每个预置模型：默认档位 = 支持的最高档（≤ xhigh），请求体里写的就是这一档', () async {
    final harness = await createBusinessTestHarness(initial: {});
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    final rows = <String>[];

    void check(ProviderConfig config, String model, ReasoningTransport t) {
      final spec = ModelSpecResolver.instance.spec(config, model);
      final selected = selectReasoningRequest(
        settings: settings,
        config: config,
        modelId: model,
      );
      final levels = spec.reasoning.levels;
      final expected = aipDefaultReasoningLevel(levels);
      if (expected != null) {
        expect(selected.level, expected, reason: model);
        // 不会选到模型不支持的档位
        expect(levels, contains(selected.level), reason: model);
      }
      final body = applyReasoning(
        <String, dynamic>{'model': model},
        spec,
        selected,
        transport: t,
      )..remove('model');
      rows.add('$model  levels=${levels.map((l) => l.name).join(',')}  '
          'default=${selected.level.name}  body=$body');
      if (!spec.supportsReasoning) return;
      // 发给网关的写法：xhigh 只出现在支持 xhigh 的模型上
      final text = body.toString();
      if (!levels.contains(ReasoningLevel.xhigh)) {
        expect(text.contains('xhigh'), isFalse, reason: '$model $text');
      }
    }

    for (final m in AipConfig.presetClaudeModels) {
      check(_claude(), m, ReasoningTransport.anthropicMessages);
    }
    for (final m in _gpt().models) {
      check(_gpt(), m, ReasoningTransport.chatCompletions);
      check(_gpt(responses: true), m, ReasoningTransport.responses);
    }
    // 方便写报告：把每个模型的默认档位与请求体打印出来
    // ignore: avoid_print
    print(rows.join('\n'));

    // 主力模型核对具体写法
    final opus = applyReasoning(
      <String, dynamic>{},
      ModelSpecResolver.instance.spec(_claude(), AipConfig.defaultClaudeModel),
      selectReasoningRequest(
        settings: settings,
        config: _claude(),
        modelId: AipConfig.defaultClaudeModel,
      ),
      transport: ReasoningTransport.anthropicMessages,
    );
    expect(opus['output_config'], isA<Map>());
    expect((opus['output_config'] as Map)['effort'], 'xhigh');
  });

  test('用户选过的档位不动：按模型记住的选择、助手里设的都优先于默认', () async {
    final harness = await createBusinessTestHarness(initial: {});
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    final config = _claude();
    const model = 'claude-opus-5-5';
    expect(
      selectReasoningRequest(settings: settings, config: config, modelId: model)
          .level,
      ReasoningLevel.xhigh,
    );
    await commitReasoningChoice(
      settings,
      config,
      model,
      null,
      const ReasoningRequest(ReasoningLevel.low),
    );
    expect(
      selectReasoningRequest(settings: settings, config: config, modelId: model)
          .level,
      ReasoningLevel.low,
    );
  });

  test('不是我们服务商的配置：沿用上游默认，不套 xhigh', () async {
    final harness = await createBusinessTestHarness(initial: {});
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    final other = ProviderConfig(
      id: 'SomeoneElse',
      enabled: true,
      name: 'SomeoneElse',
      apiKey: '',
      baseUrl: 'https://example.invalid/v1',
      providerType: ProviderKind.claude,
      models: const ['claude-opus-5-5'],
    );
    final spec = ModelSpecResolver.instance.spec(other, 'claude-opus-5-5');
    expect(
      selectReasoningRequest(
        settings: settings,
        config: other,
        modelId: 'claude-opus-5-5',
      ).level,
      spec.reasoning.defaultLevel,
    );
  });
}
