// AI Pilot（0.2.9）：常见失败的中文说明——余额不足 / 密钥失效 / 网络连不上 / 403，
// 一句人话 + 可展开的原文详情；不属于这几类的返回 null，交给别的处理。
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/aip/aip_friendly_error.dart';
import 'package:Kelivo/core/services/network/provider_http_exception.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  ProviderHttpException httpErr(int code, String body) =>
      ProviderHttpException(http.Response.bytes(utf8.encode(body), code), body);

  group('AipFriendlyErrors.classify', () {
    test('402 / insufficient_quota / 余额不足 → 额度不足', () {
      for (final e in [
        httpErr(402, 'payment required'),
        httpErr(400, 'insufficient_quota'),
        httpErr(400, 'exceeded your current quota'),
        httpErr(400, '余额不足'),
      ]) {
        final f = AipFriendlyErrors.classify(e);
        expect(f?.kind, AipFriendlyKind.balance, reason: e.toString());
        expect(f!.summary, contains('额度不足'));
      }
    });

    test('401 / invalid_api_key → 密钥失效', () {
      for (final e in [
        httpErr(401, 'unauthorized'),
        httpErr(400, 'invalid_api_key'),
        httpErr(400, 'authentication_error'),
      ]) {
        final f = AipFriendlyErrors.classify(e);
        expect(f?.kind, AipFriendlyKind.invalidKey, reason: e.toString());
        expect(f!.summary, contains('密钥'));
      }
    });

    test('403 → 分组权限', () {
      final f = AipFriendlyErrors.classify(httpErr(403, 'forbidden'));
      expect(f?.kind, AipFriendlyKind.forbidden);
      expect(f!.summary, contains('分组'));
    });

    test('网络类错误 → 网络连不上', () {
      for (final e in <Object>[
        const SocketException('failed host lookup'),
        const HandshakeException('handshake error'),
        const HttpException('connection closed'),
      ]) {
        final f = AipFriendlyErrors.classify(e);
        expect(f?.kind, AipFriendlyKind.network, reason: e.toString());
        expect(f!.summary, contains('网络'));
      }
    });

    test('其他 HTTP 错误不抢（交给 AipUpstreamErrors / 通用处理）', () {
      expect(AipFriendlyErrors.classify(httpErr(500, 'oops')), isNull);
      expect(AipFriendlyErrors.classify(httpErr(429, 'rate limit')), isNull);
      expect(AipFriendlyErrors.classify(StateError('boom')), isNull);
    });
  });

  group('AipFriendlyError.message', () {
    test('一句人话 + 可展开详情（原文进代码块），空原文只有人话', () {
      final f = AipFriendlyError(AipFriendlyKind.balance, 'insufficient_quota: 余额不足');
      final msg = f.message();
      expect(msg, startsWith('账号额度不足或已用完。'));
      expect(msg, contains('<details>'));
      expect(msg, contains('insufficient_quota: 余额不足'));
      expect(msg, contains('```'));

      expect(AipFriendlyError(AipFriendlyKind.network, '  ').message(), '网络连不上服务器。请检查网络（或代理）后点“重新生成”。');
    });
  });
}
