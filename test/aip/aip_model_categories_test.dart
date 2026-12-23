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

  test('0.2.14 Mythos 在 Claude 分类里独立成组，不再落到“其他”', () {
    expect(cat('Claude', 'claude-mythos-1'), 'claude');
    expect(cat('GPT', 'claude-mythos-1'), 'claude', reason: '前缀 claude- 仍归 Claude 分类');
    String fam(String id) => AipModelCategories.family(AipModelCategories.claude, id);
    expect(fam('claude-mythos-1'), 'Mythos');
    expect(fam('claude-mythos-1-0'), 'Mythos');
    expect(fam('claude-mythos-preview'), 'Mythos');
    expect(fam('claude-opus-5-6'), 'Opus');
    expect(fam('claude-opus-5.6'), 'Opus');
    expect(fam('anthropic/claude-mythos-1'), 'Mythos', reason: '带服务商前缀也能认');
  });

  test('0.2.14 GPT 的生图模型单独成组“Image”（gpt-image-* / chatgpt-image-* / dall-e-*）', () {
    for (final id in [
      'gpt-image-1',
      'gpt-image-2',
      'gpt-image-1-mini',
      'chatgpt-image-latest',
      'dall-e-3',
      'dall-e-2',
    ]) {
      expect(cat('GPT', id), 'gpt', reason: id);
      expect(
        AipModelCategories.family(AipModelCategories.gpt, id),
        'Image',
        reason: id,
      );
    }
    expect(cat('别家', 'gpt-image-2'), 'gpt');
  });

  test('0.2.14 Grok 的 grok-imagine-image* / grok-imagine-video* 分别归 Image / Video 分组，不落“其他”', () {
    String fam(String id) =>
        AipModelCategories.family(AipModelCategories.grok, id);
    for (final id in [
      'grok-imagine-image',
      'grok-imagine-image-2.0',
      'grok-imagine-image-quality',
      'xai/grok-imagine-image',
    ]) {
      expect(cat('Grok', id), 'grok', reason: id);
      expect(cat('GPT', id), 'grok', reason: '$id：前缀 grok- 仍归 Grok 分类');
      expect(fam(id), 'Image', reason: id);
    }
    for (final id in ['grok-imagine-video', 'grok-imagine-video-1.5']) {
      expect(cat('Grok', id), 'grok', reason: id);
      expect(fam(id), 'Video', reason: id);
    }
    // 普通 Grok 聊天模型不受影响
    expect(fam('grok-4.7'), 'Grok 4');
    expect(fam('grok-build-0.1'), 'Grok Build');
    expect(fam('grok-composer-2.5-fast'), 'Grok Composer');
    // 分组顺序：Grok 4 → Build → Composer → Image → Video → 其他
    const grok = AipModelCategories.grok;
    int rank(String f) => AipModelCategories.familyRank(grok, f);
    expect(rank('Grok 4'), lessThan(rank('Grok Build')));
    expect(rank('Grok Build'), lessThan(rank('Grok Composer')));
    expect(rank('Grok Composer'), lessThan(rank('Image')));
    expect(rank('Image'), lessThan(rank('Video')));
    expect(rank('Video'), lessThan(rank('其他')));
  });

  test('0.2.14 常见模型都不会落到“其他”；只有真认不出时才是“其他”', () {
    const known = {
      'Claude': [
        'claude-opus-5-5',
        'claude-opus-5-6',
        'claude-opus-5.6',
        'claude-sonnet-5-5',
        'claude-haiku-4-5-20251001',
        'claude-fable-5-1',
        'claude-mythos-1',
      ],
      'GPT': [
        'gpt-6.1-sol',
        'gpt-5.6',
        'gpt-5.3-codex',
        'codex-mini-latest',
        'o3',
        'o4-mini',
        'chatgpt-4o-latest',
        'gpt-image-2',
        'chatgpt-image-latest',
        'dall-e-3',
      ],
      'Grok': [
        'grok-4.7',
        'grok-build-0.1',
        'grok-composer-2.5-fast',
        'grok-imagine-image',
        'grok-imagine-image-2.0',
        'grok-imagine-video',
        'grok-imagine-video-1.5',
      ],
    };
    for (final entry in known.entries) {
      final category = AipModelCategories.of(entry.key, entry.value.first);
      for (final id in entry.value) {
        expect(
          AipModelCategories.family(category, id),
          isNot('其他'),
          reason: id,
        );
      }
    }
    // 真认不出来的才是“其他”
    expect(
      AipModelCategories.family(AipModelCategories.gpt, 'davinci-002'),
      '其他',
    );
    expect(
      AipModelCategories.family(AipModelCategories.claude, 'claude-legacy-x'),
      '其他',
    );
  });

  test('0.2.14 分组顺序：Claude Opus/Sonnet/Haiku/Fable/Mythos；GPT 版本/Codex/o 系列/Image/其他', () {
    int rank(AipModelCategory c, String f) => AipModelCategories.familyRank(c, f);
    const claude = AipModelCategories.claude;
    expect(rank(claude, 'Opus'), lessThan(rank(claude, 'Sonnet')));
    expect(rank(claude, 'Sonnet'), lessThan(rank(claude, 'Haiku')));
    expect(rank(claude, 'Haiku'), lessThan(rank(claude, 'Fable')));
    expect(rank(claude, 'Fable'), lessThan(rank(claude, 'Mythos')));
    expect(rank(claude, 'Mythos'), lessThan(rank(claude, '其他')));

    const gpt = AipModelCategories.gpt;
    expect(rank(gpt, 'GPT 6.1'), lessThan(rank(gpt, 'Codex')));
    expect(rank(gpt, 'Codex'), lessThan(rank(gpt, 'o3')));
    expect(rank(gpt, 'o3'), lessThan(rank(gpt, 'o4')));
    expect(rank(gpt, 'o4'), lessThan(rank(gpt, 'Image')));
    expect(rank(gpt, 'Image'), lessThan(rank(gpt, '其他')));

    const grok = AipModelCategories.grok;
    expect(rank(grok, 'Grok 4'), lessThan(rank(grok, 'Grok Build')));
    expect(rank(grok, 'Grok Build'), lessThan(rank(grok, 'Grok Composer')));
    expect(rank(grok, 'Grok Composer'), lessThan(rank(grok, '其他')));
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
