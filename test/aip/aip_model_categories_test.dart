// 模型面板的分类规则（lib/aip/aip_model_categories.dart）。
import 'package:Kelivo/aip/aip_model_categories.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String cat(String provider, String id) =>
      AipModelCategories.of(provider, id).id;

  test('按模型名前缀分：claude-… 归 Claude，gpt / chatgpt / o 系列 / codex 归 GPT', () {
    expect(cat('Claude', 'claude-opus-5-5'), 'claude');
    expect(cat('Claude', 'claude-haiku-4-5-20251001'), 'claude');
    expect(cat('GPT', 'gpt-6.1-sol'), 'gpt');
    expect(cat('GPT', 'gpt-5.3-codex'), 'gpt');
    expect(cat('GPT', 'chatgpt-4o-latest'), 'gpt');
    expect(cat('GPT', 'o3'), 'gpt');
    expect(cat('GPT', 'o4-mini'), 'gpt');
    expect(cat('GPT', 'codex-mini-latest'), 'gpt');
    // 大小写不影响
    expect(cat('GPT', 'GPT-6.1-SOL'), 'gpt');
  });

  test('前缀优先于服务商：挂错服务商的模型也按名字分', () {
    expect(cat('GPT', 'claude-sonnet-5-5'), 'claude');
    expect(cat('Claude', 'gpt-6.1-sol'), 'gpt');
  });

  test('前缀认不出来时看服务商；都认不出来归“其他”', () {
    expect(cat('Claude', 'sonnet-latest'), 'claude');
    expect(cat('GPT', 'davinci-002'), 'gpt');
    expect(cat('别家', 'gemini-3-pro'), 'other');
    expect(AipModelCategories.other.label, '其他');
  });

  test('前缀后面紧跟字母的不算（opus 不是 o 系列，gptx 不是 gpt）', () {
    expect(AipModelCategories.gpt.matchesId('o1'), isTrue);
    expect(AipModelCategories.gpt.matchesId('o1-preview'), isTrue);
    expect(AipModelCategories.gpt.matchesId('opus-x'), isFalse);
    expect(AipModelCategories.gpt.matchesId('gptx'), isFalse);
    expect(AipModelCategories.claude.matchesId('claudette'), isFalse);
  });

  test('面板上只出现有模型的分类，顺序固定，“其他”排最后', () {
    expect(
      AipModelCategories.present([
        (providerKey: 'GPT', modelId: 'gpt-6.1-sol'),
        (providerKey: 'Claude', modelId: 'claude-opus-5-5'),
      ]).map((c) => c.label),
      ['Claude', 'GPT'],
    );
    expect(
      AipModelCategories.present([
        (providerKey: 'x', modelId: 'gemini-3'),
        (providerKey: 'GPT', modelId: 'gpt-6.1-sol'),
      ]).map((c) => c.id),
      ['gpt', 'other'],
    );
    expect(AipModelCategories.present(const []), isEmpty);
  });

  test('“常用”里的短名字：Claude 的省掉开头，GPT 的不变', () {
    expect(
      AipModelCategories.shortName(
        AipModelCategories.claude,
        'Claude Opus 5.5',
      ),
      'Opus 5.5',
    );
    expect(
      AipModelCategories.shortName(AipModelCategories.gpt, 'GPT 6.1 sol'),
      'GPT 6.1 sol',
    );
    // 认不出友好名称（原样显示模型 ID）的不动
    expect(
      AipModelCategories.shortName(AipModelCategories.claude, 'claude-x'),
      'claude-x',
    );
  });
}
