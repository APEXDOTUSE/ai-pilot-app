// AI Pilot（0.2.9）：号池额度客户端（aip_pool.dart）与卡片（aip_pool_card.dart）的测试。
// 规则对齐桌面版：30 秒节流、ETag/304 缓存、失败退避（60 → 120 → 240…最长 30 分钟）、
// 429 按 Retry-After（60–3600 秒）、3 次坏 JSON 或 401/403/404/405/410/501 停 6 小时、
// 逐项校验、只显示有数据的平台。
import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/aip/aip_pool.dart';
import 'package:Kelivo/aip/pages/aip_pool_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  Map<String, dynamic> body({
    List<Map<String, dynamic>>? pools,
    int nextS = 180,
    bool stale = false,
  }) => {
    'ok': true,
    'updated_at': '2026-12-20T08:00:00Z',
    'stale': stale,
    'next_s': nextS,
    'pools':
        pools ??
        [
          {
            'id': 'claude',
            'name': 'Claude',
            'state': 'ok',
            'h5': {'remain': 80, 'reset_at': '2026-12-20T12:00:00Z'},
            'week': {'remain': 40, 'reset_at': '2026-12-25T00:00:00Z'},
          },
        ],
  };

  group('校验', () {
    test('窗口：remain 只认数字或数字字符串，null / false / [] 不能当 0', () {
      expect(AipPoolClient.validWindow({'remain': 42})?.remain, 42);
      expect(AipPoolClient.validWindow({'remain': '42.4'})?.remain, 42);
      expect(AipPoolClient.validWindow({'remain': 120})?.remain, 100);
      expect(AipPoolClient.validWindow({'remain': -5})?.remain, 0);
      expect(AipPoolClient.validWindow({'remain': null}), isNull);
      expect(AipPoolClient.validWindow({'remain': false}), isNull);
      expect(AipPoolClient.validWindow({'remain': []}), isNull);
      expect(AipPoolClient.validWindow({'remain': ''}), isNull);
      expect(AipPoolClient.validWindow('x'), isNull);
      final w = AipPoolClient.validWindow({
        'remain': 10,
        'reset_at': '2026-12-20T12:00:00Z',
      })!;
      expect(w.resetAt, DateTime.utc(2026, 12, 20, 12));
      expect(
        AipPoolClient.validWindow({'remain': 10, 'reset_at': 'tomorrow'})
            ?.resetAt,
        isNull,
      );
    });

    test('平台：id 不合规或两个窗口都没有就丢掉；名字去控制字符并截到 20 字', () {
      expect(AipPoolClient.validPool({'id': 'Bad Id', 'h5': {'remain': 1}}), isNull);
      expect(AipPoolClient.validPool({'id': 'ok', 'h5': null, 'week': null}), isNull);
      final p = AipPoolClient.validPool({
        'id': 'p1',
        'name': '  A\u0001B ${'很长' * 20}',
        'state': 'low',
        'week': {'remain': 5},
      })!;
      expect(p.name, startsWith('AB '));
      expect(p.name.length, 20);
      expect(p.state, 'low');
      expect(p.h5, isNull);
      expect(p.week?.remain, 5);
      expect(p.hasData, isTrue);
      final unknown = AipPoolClient.validPool({
        'id': 'p2',
        'state': 'weird',
        'h5': {'remain': 1},
      })!;
      expect(unknown.state, 'unknown');
      expect(unknown.name, 'p2');
    });

    test('整个回应：ok 不是 true / pools 不是数组 → null；去重、最多 8 个；next_s 夹在 60–1800', () {
      expect(AipPoolClient.validBody({'ok': false}), isNull);
      expect(AipPoolClient.validBody({'ok': true, 'pools': 'x'}), isNull);
      final many = [
        for (var i = 0; i < 12; i++)
          {
            'id': 'p$i',
            'h5': {'remain': i},
          },
        {'id': 'p0', 'h5': {'remain': 99}},
      ];
      final data = AipPoolClient.validBody({
        'ok': true,
        'pools': many,
        'next_s': 5,
      })!;
      expect(data.pools, hasLength(8));
      expect(data.pools.first.id, 'p0');
      expect(data.pools.first.h5?.remain, 0, reason: '重复的 id 只留第一个');
      expect(data.nextS, 60);
      expect(
        AipPoolClient.validBody({'ok': true, 'pools': [], 'next_s': 99999})!
            .nextS,
        1800,
      );
      expect(AipPoolClient.validBody({'ok': true, 'pools': []})!.nextS, 180);
    });
  });

  group('请求规则', () {
    late DateTime now;
    DateTime clock() => now;

    setUp(() => now = DateTime.utc(2026, 12, 20, 8));

    AipPoolClient client(
      Future<http.Response> Function(http.Request req) handler,
    ) => AipPoolClient(
      client: MockClient(handler),
      origin: 'https://pool.test',
      now: clock,
      version: '0.2.9',
    );

    test('200 带 ETag：30 秒内不再请求；之后带 If-None-Match，304 沿用数据并刷新 okAt', () async {
      final reqs = <http.BaseRequest>[];
      var n = 0;
      final c = client((req) async {
        reqs.add(req);
        n++;
        if (n == 1) {
          return http.Response(
            jsonEncode(body()),
            200,
            headers: {'etag': '"v1"'},
          );
        }
        return http.Response('', 304);
      });
      final r1 = await c.get();
      expect(r1.ok, isTrue);
      expect(r1.error, isEmpty);
      expect(r1.data!.pools.single.name, 'Claude');
      expect(reqs.single.url.toString(), 'https://pool.test/aip-report/pool');
      expect(reqs.single.headers['X-AIP-Version'], '0.2.9');
      expect(reqs.single.headers.containsKey('If-None-Match'), isFalse);

      // 30 秒内：直接给缓存，不发请求
      now = now.add(const Duration(seconds: 29));
      await c.get();
      expect(reqs, hasLength(1));
      expect(c.result.nextTry, now.add(const Duration(seconds: 1)));

      // 过了 30 秒：带 ETag；304 不算失败，okAt 刷新，数据还在
      now = now.add(const Duration(seconds: 2));
      final r2 = await c.get();
      expect(reqs, hasLength(2));
      expect(reqs.last.headers['If-None-Match'], '"v1"');
      expect(r2.ok, isTrue);
      expect(r2.data!.pools.single.h5!.remain, 80);
      expect(r2.okAt, now);
      expect(r2.error, isEmpty);
    });

    test('失败退避：60 → 120 → 240 秒；退避期内不发请求，成功后清零', () async {
      final reqs = <http.BaseRequest>[];
      var fail = true;
      final c = client((req) async {
        reqs.add(req);
        return fail
            ? http.Response('oops', 500)
            : http.Response(jsonEncode(body()), 200);
      });
      final r1 = await c.get();
      expect(r1.ok, isFalse);
      expect(r1.error, 'http 500');
      expect(r1.nextTry, now.add(const Duration(seconds: 60)));

      now = now.add(const Duration(seconds: 59));
      await c.get();
      expect(reqs, hasLength(1), reason: '退避期内不发');

      now = now.add(const Duration(seconds: 2));
      final r2 = await c.get();
      expect(reqs, hasLength(2));
      expect(r2.nextTry, now.add(const Duration(seconds: 120)));

      now = now.add(const Duration(seconds: 121));
      await c.get();
      expect(reqs, hasLength(3));
      expect(c.result.nextTry, now.add(const Duration(seconds: 240)));

      now = now.add(const Duration(seconds: 241));
      fail = false;
      final r4 = await c.get();
      expect(r4.ok, isTrue);
      expect(r4.error, isEmpty);
      expect(r4.nextTry, now.add(const Duration(seconds: 30)));
    });

    test('429：按 Retry-After（夹在 60–3600 秒）等；没给就等 60 秒', () async {
      final reqs = <http.BaseRequest>[];
      var first = true;
      final c = client((req) async {
        reqs.add(req);
        if (first) {
          first = false;
          return http.Response('slow down', 429, headers: {'retry-after': '120'});
        }
        return http.Response('slow down', 429, headers: {'retry-after': '5'});
      });
      final r1 = await c.get();
      expect(r1.error, 'http 429');
      expect(r1.nextTry, now.add(const Duration(seconds: 120)));
      now = now.add(const Duration(seconds: 60));
      await c.get();
      expect(reqs, hasLength(1), reason: 'Retry-After 120 秒内不发');
      now = now.add(const Duration(seconds: 61));
      await c.get();
      expect(reqs, hasLength(2));
      expect(c.result.nextTry, now.add(const Duration(seconds: 60)), reason: '最少 60 秒');
    });

    test('401 / 404：6 小时内不再请求，旧数据也清掉', () async {
      for (final code in [401, 403, 404, 405, 410, 501]) {
        now = DateTime.utc(2026, 12, 20, 8);
        final reqs = <http.BaseRequest>[];
        final c = client((req) async {
          reqs.add(req);
          return http.Response('no', code);
        });
        final r = await c.get();
        expect(r.ok, isFalse);
        expect(r.error, 'http $code');
        expect(r.nextTry, now.add(const Duration(hours: 6)));
        now = now.add(const Duration(hours: 5, minutes: 59));
        await c.get();
        expect(reqs, hasLength(1), reason: '$code 后 6 小时内不发');
        now = now.add(const Duration(minutes: 2));
        await c.get();
        expect(reqs, hasLength(2));
      }
    });

    test('连续 3 次坏 JSON：停 6 小时；中间有成功会清零', () async {
      final reqs = <http.BaseRequest>[];
      final c = client((req) async {
        reqs.add(req);
        return http.Response('not json', 200);
      });
      await c.get(); // 第 1 次：60 秒退避
      expect(c.result.nextTry, now.add(const Duration(seconds: 60)));
      now = now.add(const Duration(seconds: 61));
      await c.get(); // 第 2 次：120 秒
      expect(c.result.nextTry, now.add(const Duration(seconds: 120)));
      now = now.add(const Duration(seconds: 121));
      final r3 = await c.get(); // 第 3 次：停 6 小时
      expect(r3.error, 'bad_json');
      expect(r3.nextTry, now.add(const Duration(hours: 6)));
      now = now.add(const Duration(hours: 5));
      await c.get();
      expect(reqs, hasLength(3));
    });

    test('同时调用只发一个请求；回应异常不抛出', () async {
      final gate = Completer<void>();
      var calls = 0;
      final c = client((req) async {
        calls++;
        await gate.future;
        throw const SocketExceptionLike();
      });
      final a = c.get();
      final b = c.get();
      gate.complete();
      final ra = await a;
      final rb = await b;
      expect(calls, 1);
      expect(ra.error, 'network');
      expect(rb.error, 'network');
    });

    test('0.2.15 force：30 秒内也真的再取一次；之后照样按 30 秒节流', () async {
      final reqs = <http.BaseRequest>[];
      final c = client((req) async {
        reqs.add(req);
        return http.Response(jsonEncode(body()), 200);
      });
      await c.get();
      expect(reqs, hasLength(1));
      now = now.add(const Duration(seconds: 5));
      await c.get();
      expect(reqs, hasLength(1), reason: '普通调用 30 秒内不发');
      final r = await c.get(force: true);
      expect(reqs, hasLength(2), reason: '刷新按钮 force 跳过 30 秒节流');
      expect(r.ok, isTrue);
      expect(r.error, isEmpty);
      now = now.add(const Duration(seconds: 5));
      await c.get();
      expect(reqs, hasLength(2), reason: 'force 之后重新计 30 秒');
    });

    test('0.2.15 force：失败退避和 429 封锁期内也能立刻再取；成功后恢复', () async {
      final reqs = <http.BaseRequest>[];
      var n = 0;
      final c = client((req) async {
        reqs.add(req);
        n++;
        if (n == 1) return http.Response('oops', 500);
        if (n == 2) {
          return http.Response('slow down', 429, headers: {'retry-after': '120'});
        }
        return http.Response(jsonEncode(body()), 200);
      });
      await c.get();
      expect(reqs, hasLength(1));
      now = now.add(const Duration(seconds: 10));
      await c.get();
      expect(reqs, hasLength(1), reason: '退避期内普通调用不发');
      await c.get(force: true);
      expect(reqs, hasLength(2), reason: 'force 跳过失败退避');
      expect(c.result.error, 'http 429');
      expect(c.result.nextTry, now.add(const Duration(seconds: 120)));
      now = now.add(const Duration(seconds: 10));
      final r = await c.get(force: true);
      expect(reqs, hasLength(3), reason: 'force 跳过 429 封锁');
      expect(r.ok, isTrue);
      expect(r.error, isEmpty);
      expect(r.nextTry, now.add(const Duration(seconds: 30)), reason: '成功后封锁解除');
      now = now.add(const Duration(seconds: 5));
      await c.get();
      expect(reqs, hasLength(3));
    });

    test('0.2.15 force：无接口 6 小时窗口内也能立刻再取，取到后恢复正常', () async {
      final reqs = <http.BaseRequest>[];
      var n = 0;
      final c = client((req) async {
        reqs.add(req);
        n++;
        return n == 1
            ? http.Response('no', 404)
            : http.Response(jsonEncode(body()), 200);
      });
      final r1 = await c.get();
      expect(r1.ok, isFalse);
      expect(r1.nextTry, now.add(const Duration(hours: 6)));
      now = now.add(const Duration(hours: 1));
      await c.get();
      expect(reqs, hasLength(1), reason: '6 小时内普通调用不发');
      final r2 = await c.get(force: true);
      expect(reqs, hasLength(2), reason: 'force 跳过 6 小时停用窗口');
      expect(r2.ok, isTrue);
      expect(r2.error, isEmpty);
      expect(r2.nextTry, now.add(const Duration(seconds: 30)));
    });

    test('0.2.15 force：同时调用仍然只发一个请求', () async {
      final gate = Completer<void>();
      var calls = 0;
      final c = client((req) async {
        calls++;
        await gate.future;
        return http.Response(jsonEncode(body()), 200);
      });
      final a = c.get(force: true);
      final b = c.get(force: true);
      gate.complete();
      final ra = await a;
      final rb = await b;
      expect(calls, 1);
      expect(ra.ok, isTrue);
      expect(rb.ok, isTrue);
    });
  });

  group('卡片', () {
    Future<void> pumpCard(
      WidgetTester tester,
      AipPoolClient client,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AipPoolCard(client: client)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('有数据：每个平台两条进度条（5 小时 / 每周），显示剩余百分比', (tester) async {
      final c = AipPoolClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode(
              body(
                pools: [
                  {
                    'id': 'claude',
                    'name': 'Claude',
                    'state': 'ok',
                    'h5': {'remain': 80},
                    'week': {'remain': 40},
                  },
                  {
                    'id': 'gpt',
                    'name': 'GPT',
                    'state': 'low',
                    'h5': {'remain': 12},
                    'week': null,
                  },
                  {'id': 'empty', 'name': 'Empty', 'h5': null, 'week': null},
                ],
              ),
            ),
            200,
          ),
        ),
        origin: 'https://pool.test',
      );
      await pumpCard(tester, c);
      expect(find.byKey(const ValueKey('aip-pool-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-pool-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-pool-gpt')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-pool-empty')), findsNothing);
      expect(find.byKey(const ValueKey('aip-pool-bar-5 小时-80')), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-pool-bar-每周-40')), findsOneWidget);
      expect(find.text('80%'), findsOneWidget);
      expect(find.text('40%'), findsOneWidget);
      expect(find.text('12%'), findsOneWidget);
      expect(find.byKey(const ValueKey('aip-pool-note')), findsOneWidget);
    });

    testWidgets('没有数据 / 平台都为空：卡片收起来（不占位置）', (tester) async {
      final c = AipPoolClient(
        client: MockClient(
          (_) async => http.Response(jsonEncode(body(pools: [])), 200),
        ),
        origin: 'https://pool.test',
      );
      await pumpCard(tester, c);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('aip-pool-card')), findsNothing);
    });

    testWidgets('0.2.15 号池卡片刷新按钮：30 秒内点也能立刻再取一次', (tester) async {
      var calls = 0;
      final c = AipPoolClient(
        client: MockClient((_) async {
          calls++;
          return http.Response(jsonEncode(body()), 200);
        }),
        origin: 'https://pool.test',
        version: '0.2.15',
      );
      await pumpCard(tester, c);
      expect(calls, 1);
      await tester.tap(find.byKey(const ValueKey('aip-pool-refresh')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 2, reason: '刷新按钮走 force，不受 30 秒节流限制');
    });

    testWidgets('失败且没有旧数据：卡片收起来', (tester) async {
      final c = AipPoolClient(
        client: MockClient((_) async => http.Response('oops', 500)),
        origin: 'https://pool.test',
      );
      await pumpCard(tester, c);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('aip-pool-card')), findsNothing);
    });
  });
}

class SocketExceptionLike implements Exception {
  const SocketExceptionLike();
  @override
  String toString() => 'SocketException: network is unreachable';
}
