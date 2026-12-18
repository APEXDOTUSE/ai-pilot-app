// “同时问两个模型”的规则（lib/aip/aip_compare.dart）：
//   开关存在对话自己的 extras 里（只对这个对话生效，新对话默认关）、
//   默认配哪个模型、两个版本怎么变成两个带模型名的标签、完成通知上的字、两家的颜色。
import 'package:Kelivo/aip/aip_background.dart';
import 'package:Kelivo/aip/aip_compare.dart';
import 'package:Kelivo/aip/aip_config.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const AipModelRef _opus = (
  providerKey: AipConfig.claudeProviderKey,
  modelId: 'claude-opus-5-5',
);
const AipModelRef _sonnet = (
  providerKey: AipConfig.claudeProviderKey,
  modelId: 'claude-sonnet-5-5',
);
const AipModelRef _gpt = (
  providerKey: AipConfig.gptProviderKey,
  modelId: 'gpt-6.1-sol',
);

ChatMessage _answer(
  int version,
  AipModelRef model, {
  String id = '',
  String content = '',
  bool streaming = false,
}) => ChatMessage(
  id: id.isEmpty ? 'a$version' : id,
  role: 'assistant',
  content: content,
  conversationId: 'c1',
  groupId: 'a0',
  version: version,
  providerId: model.providerKey,
  modelId: model.modelId,
  isStreaming: streaming,
);

void main() {
  group('开关的作用范围', () {
    test('新对话默认是关的', () {
      expect(
        AipCompare.partnerOf(Conversation(id: 'c1', title: '新对话')),
        isNull,
      );
      expect(AipCompare.partnerOf(null), isNull);
      expect(AipCompare.partnerIn(const <String, dynamic>{}), isNull);
    });

    test('打开只改这个对话的 extras；别的对话、别的 extras 项都不动', () {
      final first = Conversation(
        id: 'c1',
        title: '一',
        extras: const {'别的功能': 1},
      );
      final second = Conversation(id: 'c2', title: '二');
      final opened = first.copyWith(
        extras: AipCompare.withPartner(first.extras, _gpt),
      );
      expect(AipCompare.partnerOf(opened), _gpt);
      expect(opened.extras['别的功能'], 1);
      expect(AipCompare.partnerOf(first), isNull, reason: '原来的 extras 没被改');
      expect(AipCompare.partnerOf(second), isNull);
    });

    test('存取：过一遍 JSON 还认得；一键关掉后这一项就没了', () {
      final extras = AipCompare.withPartner(const {}, _gpt);
      final again = Conversation.decodeExtras(
        Conversation(id: 'c', title: 't', extras: extras).toJson()['extras'],
      );
      expect(AipCompare.partnerIn(again), _gpt);
      final closed = AipCompare.without(again);
      expect(closed.containsKey(AipCompare.extrasKey), isFalse);
      expect(AipCompare.partnerIn(closed), isNull);
    });

    test('坏数据当成没开', () {
      expect(AipCompare.partnerIn({AipCompare.extrasKey: '乱写的'}), isNull);
      expect(
        AipCompare.partnerIn({
          AipCompare.extrasKey: {'provider': 'GPT'},
        }),
        isNull,
      );
      expect(
        AipCompare.partnerIn({
          AipCompare.extrasKey: {'provider': ' ', 'model': 'x'},
        }),
        isNull,
      );
    });

    test('最多两个；真正发出去时：和主模型一样的、已经不可用的不算', () {
      expect(AipCompare.maxModels, 2);
      expect(AipCompare.effectivePartner(partner: _gpt, primary: _opus), _gpt);
      expect(
        AipCompare.effectivePartner(partner: _opus, primary: _opus),
        isNull,
        reason: '不允许两个完全一样的模型',
      );
      expect(
        AipCompare.effectivePartner(partner: null, primary: _opus),
        isNull,
      );
      expect(
        AipCompare.effectivePartner(
          partner: _gpt,
          primary: _opus,
          isAvailable: (m) => m.providerKey != AipConfig.gptProviderKey,
        ),
        isNull,
        reason: 'GPT 那边退出登录后，开着的对比不再发第二路',
      );
    });
  });

  group('默认配哪个模型', () {
    final all = [_opus, _sonnet, _gpt];

    test('当前是 Claude → 默认的 GPT；当前是 GPT → 默认的 Claude', () {
      expect(AipCompare.suggestPartner(current: _opus, available: all), _gpt);
      expect(AipCompare.suggestPartner(current: _sonnet, available: all), _gpt);
      expect(AipCompare.suggestPartner(current: _gpt, available: all), _opus);
    });

    test('另一家没有可用的模型 → 同一家的另一个（先从常用里挑）', () {
      expect(
        AipCompare.suggestPartner(current: _opus, available: [_opus, _sonnet]),
        _sonnet,
      );
      const haiku = (
        providerKey: AipConfig.claudeProviderKey,
        modelId: 'claude-haiku-5-5',
      );
      expect(
        AipCompare.suggestPartner(
          current: _opus,
          available: [_opus, _sonnet, haiku],
          preferred: [haiku],
        ),
        haiku,
      );
    });

    test('另一家的主力不在清单里时，用那一家清单里有的', () {
      const mini = (
        providerKey: AipConfig.gptProviderKey,
        modelId: 'gpt-6.1-mini',
      );
      expect(
        AipCompare.suggestPartner(current: _opus, available: [_opus, mini]),
        mini,
      );
    });

    test('只有一个模型：没得配', () {
      expect(
        AipCompare.suggestPartner(current: _opus, available: [_opus]),
        isNull,
      );
    });
  });

  group('两个版本 → 两个带模型名的标签', () {
    test('同一条回答的两个版本各带自己的模型；当前显示的那个是选中的标签', () {
      final versions = [_answer(0, _opus), _answer(1, _gpt)];
      expect(AipCompare.isCompareGroup(versions), isTrue);
      final tabs = AipCompare.tabsFor(versions, selectedVersion: 0);
      expect(tabs, hasLength(2));
      expect(tabs[0].modelId, 'claude-opus-5-5');
      expect(tabs[0].providerKey, AipConfig.claudeProviderKey);
      expect(tabs[0].selected, isTrue);
      expect(tabs[0].version, 0);
      expect(tabs[1].modelId, 'gpt-6.1-sol');
      expect(tabs[1].providerKey, AipConfig.gptProviderKey);
      expect(tabs[1].selected, isFalse);
      expect(tabs[1].version, 1);

      final switched = AipCompare.tabsFor(versions, selectedVersion: 1);
      expect(switched[0].selected, isFalse);
      expect(switched[1].selected, isTrue);
    });

    test('同一个模型重新生成出来的几个版本不算对比（还是原来的 1/2 切换）', () {
      final versions = [_answer(0, _opus), _answer(1, _opus, id: 'b')];
      expect(AipCompare.isCompareGroup(versions), isFalse);
      expect(AipCompare.tabsFor(versions, selectedVersion: 1), isEmpty);
    });

    test('某个标签重新生成过：还是一个模型一个标签，标签代表这个模型选中的（或最新的）那次', () {
      final versions = [
        _answer(0, _opus),
        _answer(1, _gpt),
        _answer(2, _opus, id: 'again'),
      ];
      // 正在看 Claude 第二次的回答
      var tabs = AipCompare.tabsFor(versions, selectedVersion: 2);
      expect(tabs, hasLength(2));
      expect(tabs[0].message.id, 'again');
      expect(tabs[0].ordinal, 2);
      expect(tabs[0].count, 2);
      expect(tabs[0].selected, isTrue);
      expect(AipCompare.ordinalMark(tabs[0].ordinal, tabs[0].count), ' ②');
      expect(tabs[1].count, 1);
      expect(AipCompare.ordinalMark(tabs[1].ordinal, tabs[1].count), '');
      // 切到 GPT：Claude 的标签指向它最新的那次
      tabs = AipCompare.tabsFor(versions, selectedVersion: 1);
      expect(tabs[0].selected, isFalse);
      expect(tabs[0].message.id, 'again');
      expect(tabs[1].selected, isTrue);
      // 切回 Claude 第一次的回答
      tabs = AipCompare.tabsFor(versions, selectedVersion: 0);
      expect(tabs[0].message.id, 'a0');
      expect(tabs[0].ordinal, 1);
    });

    test('标签上的短名字：Claude 省掉开头，GPT 不变', () {
      expect(AipCompare.shortName(_opus, 'Claude Opus 5.5'), 'Opus 5.5');
      expect(AipCompare.shortName(_gpt, 'GPT 6.1 sol'), 'GPT 6.1 sol');
      expect(
        AipCompare.stripText('Opus 5.5', 'GPT 6.1 sol'),
        '对比中：Opus 5.5 + GPT 6.1 sol',
      );
      expect(AipCompare.askAlsoLabel('GPT 6.1 sol'), '这一句同时问 GPT 6.1 sol');
    });

    test('用户消息、没有模型信息的版本不参与', () {
      final versions = [
        ChatMessage(role: 'user', content: '你好', conversationId: 'c1'),
        ChatMessage(
          id: 'old',
          role: 'assistant',
          content: '没有模型信息的老回答',
          conversationId: 'c1',
        ),
        _answer(1, _gpt),
      ];
      expect(AipCompare.distinctModels(versions), 1);
      expect(AipCompare.isCompareGroup(versions), isFalse);
    });
  });

  group('完成通知与常驻通知上的字', () {
    test('两个都好了 / 一成一败 / 都没成功（用普通的失败文案）', () {
      expect(
        AipBackground.compareOutcomeText(completed: 2, failed: 0),
        '两个回答都好了',
      );
      expect(
        AipBackground.compareOutcomeText(completed: 1, failed: 1),
        '1 个回答好了，另一个没成功',
      );
      expect(AipBackground.compareOutcomeText(completed: 0, failed: 2), isNull);
      expect(
        AipBackground.compareOutcomeText(completed: 1, failed: 0),
        isNull,
        reason: '只有一路时用原来的文案',
      );
    });

    test('常驻通知：一个对话的两路说“两个模型正在回答”，多个对话才说“N 个对话”', () {
      expect(AipBackground.compareDetail(2), '两个模型正在回答…');
      expect(AipBackground.multiTitle(2), '2 个对话正在回复');
    });
  });

  group('颜色与文案', () {
    test('Claude 和 GPT 的强调色不一样，亮色暗色各有一套；别的家用主题色', () {
      const fallback = Color(0xFF123456);
      for (final brightness in Brightness.values) {
        final claude = AipCompare.accent(
          _opus,
          brightness: brightness,
          fallback: fallback,
        );
        final gpt = AipCompare.accent(
          _gpt,
          brightness: brightness,
          fallback: fallback,
        );
        expect(claude, isNot(gpt));
        expect(claude, isNot(fallback));
        expect(gpt, isNot(fallback));
        // Claude 偏暖（红多于蓝），GPT 偏冷（绿多于红）
        expect(claude.r, greaterThan(claude.b));
        expect(gpt.g, greaterThan(gpt.r));
      }
      expect(
        AipCompare.accent(
          (providerKey: '别家', modelId: 'gemini-9'),
          brightness: Brightness.light,
          fallback: fallback,
        ),
        fallback,
      );
    });

    test('费用提醒说清三件事：每句问两个模型、费用大约翻倍、只对当前对话', () {
      expect(AipCompare.costNoticeBody, contains('每句会问两个模型'));
      expect(AipCompare.costNoticeBody, contains('费用大约翻倍'));
      expect(AipCompare.costNoticeBody, contains('只对当前对话生效'));
      expect(AipCompare.switchHint, contains('费用大约翻倍'));
    });

    test('排法设置：认不出来的值当成默认的标签切换', () {
      expect(AipCompareLayout.parse('cards'), AipCompareLayout.cards);
      expect(AipCompareLayout.parse('tabs'), AipCompareLayout.tabs);
      expect(AipCompareLayout.parse(null), AipCompareLayout.tabs);
      expect(AipCompareLayout.parse('别的'), AipCompareLayout.tabs);
    });
  });
}
