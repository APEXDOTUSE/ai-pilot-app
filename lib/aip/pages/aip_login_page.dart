// 登录页：打开 App 先到这里，登录之前进不了任何功能。
// 两种方式：平台账号（邮箱 + 密码，支持两步验证），或直接填 API 密钥。
// 密码只在这一页的输入框里，登录完就丢弃，不保存。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../theme/palettes.dart';
import '../../theme/theme_factory.dart';
import '../aip_config.dart';
import '../aip_logo.dart';
import '../aip_diag.dart';
import '../aip_selftest.dart';
import '../aip_session.dart';
import '../aip_telemetry.dart';
import '../gateway_api.dart';
import 'aip_update_ui.dart';

/// 登录之前的整个应用：只有登录页，不打开数据库，不创建任何业务对象。
class AipLoginApp extends StatelessWidget {
  const AipLoginApp({
    super.key,
    required this.session,
    required this.onLoggedIn,
    this.notice,
  });

  final AipSession session;
  final VoidCallback onLoggedIn;

  /// 进入登录页时先显示的一句说明（例如“登录已过期”）。
  final String? notice;

  static final GlobalKey<NavigatorState> _navigatorKey =
      GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    final palette = ThemePalettes.defaultPalette;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: AipConfig.appName,
      navigatorKey: _navigatorKey,
      // 没登录也能收到更新提示：登录本身出了问题时，更新往往就是解法
      builder: (context, child) => AipUpdateGate(
        navigatorKey: _navigatorKey,
        child: child ?? const SizedBox.shrink(),
      ),
      locale: const Locale('zh', 'CN'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: buildLightThemeForScheme(palette.light),
      darkTheme: buildDarkThemeForScheme(palette.dark),
      home: AipLoginPage(
        session: session,
        onLoggedIn: onLoggedIn,
        notice: notice,
      ),
    );
  }
}

/// 登录成功后、主界面出来之前的过渡画面（这时在打开这个账号的本地数据）。
class AipEnteringApp extends StatelessWidget {
  const AipEnteringApp({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = ThemePalettes.defaultPalette;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: AipConfig.appName,
      theme: buildLightThemeForScheme(palette.light),
      darkTheme: buildDarkThemeForScheme(palette.dark),
      // 和系统启动画面同一个标志、同样大小、同样居中；等待期间高光沿环流动。
      home: const Scaffold(body: Center(child: AipLogoLoader(width: 160))),
    );
  }
}

enum _Tab { account, key }

class AipLoginPage extends StatefulWidget {
  const AipLoginPage({
    super.key,
    required this.session,
    required this.onLoggedIn,
    this.notice,
  });

  final AipSession session;
  final VoidCallback onLoggedIn;
  final String? notice;

  @override
  State<AipLoginPage> createState() => _AipLoginPageState();
}

class _AipLoginPageState extends State<AipLoginPage> {
  _Tab _tab = _Tab.account;
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();
  final _key1 = TextEditingController();
  final _key2 = TextEditingController();
  final _key3 = TextEditingController();
  bool _showPassword = false;
  bool _showKeys = false;
  bool _secondKey = false;
  bool _thirdKey = false;
  bool _busy = false;
  String? _busyText;
  String? _error;

  /// 非空表示正在等两步验证码。
  String? _tempToken;

  @override
  void initState() {
    super.initState();
    _error = widget.notice;
    if (kAipSelfTest) {
      // 自检包：到时间后填好假的邮箱和密码，走和用户点“登录”完全相同的处理函数
      AipSelfTest.armPage(() {
        _email.text = 'selftest@example.com';
        _password.text = 'x';
        return _loginAccount();
      });
    }
  }

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _code.dispose();
    _key1.dispose();
    _key2.dispose();
    _key3.dispose();
    super.dispose();
  }

  Future<void> _run(String busyText, Future<void> Function() action) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _busyText = busyText;
      _error = null;
    });
    try {
      await action();
    } on ApiError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '登录没有完成，请稍后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _done() {
    // 密码不留在内存里的输入框中
    _password.clear();
    _code.clear();
    aipDiag('ui:done', {'keyMode': widget.session.keyMode});
    unawaited(
      AipTelemetry.instance?.reportLogin(
        keyMode: widget.session.keyMode,
        newKeys: widget.session.keyMode ? 0 : widget.session.lastNewKeys,
      ),
    );
    widget.onLoggedIn();
  }

  Future<void> _loginAccount() async {
    final email = _email.text.trim();
    final password = _password.text;
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _error = '请填写注册平台账号时使用的邮箱。');
      return;
    }
    if (password.isEmpty) {
      setState(() => _error = '请填写密码。');
      return;
    }
    await _run('正在登录，并为这台手机准备专用密钥…', () async {
      aipDiag('ui:login-tap');
      final temp = await widget.session.login(email, password);
      aipDiag('ui:login-returned', {'need2fa': temp != null});
      if (!mounted) return;
      if (temp != null) {
        setState(() {
          _tempToken = temp;
          _code.clear();
        });
        return;
      }
      _done();
    });
  }

  Future<void> _submitCode() async {
    final code = _code.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _error = '请输入验证器上的 6 位数字验证码。');
      return;
    }
    await _run('正在验证，并为这台手机准备专用密钥…', () async {
      aipDiag('ui:2fa-tap');
      await widget.session.login2fa(_tempToken!, code, _email.text.trim());
      aipDiag('ui:2fa-returned');
      if (mounted) _done();
    });
  }

  Future<void> _loginKey() async {
    final keys = [
      _key1.text.trim(),
      if (_secondKey) _key2.text.trim(),
      if (_thirdKey) _key3.text.trim(),
    ];
    if (keys.first.isEmpty) {
      setState(() => _error = '请粘贴 API 密钥（以 sk- 开头）。');
      return;
    }
    await _run('正在检查密钥…', () async {
      aipDiag('ui:keys-tap', {'count': keys.length});
      await widget.session.loginWithKeys(keys);
      aipDiag('ui:keys-returned');
      if (mounted) _done();
    });
  }

  Future<void> _paste(TextEditingController c) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    // 0.2.15：读剪贴板期间页面可能已经关闭，先查 mounted 再 setState
    if (!mounted) return;
    final t = data?.text?.trim() ?? '';
    if (t.isNotEmpty) setState(() => c.text = t);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(20),
                      child: Image.asset(
                        'assets/app_icon.png',
                        width: 84,
                        height: 84,
                        errorBuilder: (_, _, _) => Icon(
                          LucideIcons.messageCircle,
                          size: 56,
                          color: cs.primary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    AipConfig.appName,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '登录后开始聊天',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (_tempToken == null) ...[
                    _tabs(cs),
                    const SizedBox(height: 18),
                    if (_tab == _Tab.account)
                      ..._accountForm(cs)
                    else
                      ..._keyForm(cs),
                  ] else
                    ..._codeForm(cs),
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    _message(_error!, cs.error, cs.errorContainer),
                  ],
                  if (_busy && _busyText != null) ...[
                    const SizedBox(height: 14),
                    Text(
                      _busyText!,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ],
                  const SizedBox(height: 28),
                  Text(
                    '聊天记录只保存在这台手机上。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.45),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tabs(ColorScheme cs) {
    Widget tab(_Tab t, String label) {
      final on = _tab == t;
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _busy
              ? null
              : () => setState(() {
                  _tab = t;
                  _error = null;
                }),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: on ? cs.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
              boxShadow: on
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 6,
                        offset: const Offset(0, 1),
                      ),
                    ]
                  : null,
            ),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                color: on ? cs.onSurface : cs.onSurface.withValues(alpha: 0.6),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Row(
        children: [tab(_Tab.account, '平台账号'), tab(_Tab.key, 'API 密钥')],
      ),
    );
  }

  InputDecoration _decoration(
    ColorScheme cs,
    String label, {
    String? hint,
    Widget? suffix,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      suffixIcon: suffix,
      filled: true,
      fillColor: cs.onSurface.withValues(alpha: 0.04),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: cs.primary, width: 1.4),
      ),
    );
  }

  Widget _primaryButton(String label, VoidCallback onTap) {
    return SizedBox(
      height: 48,
      child: FilledButton(
        onPressed: _busy ? null : onTap,
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: _busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              )
            : Text(label, style: const TextStyle(fontSize: 16)),
      ),
    );
  }

  Widget _message(String text, Color fg, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(text, style: TextStyle(fontSize: 13, color: fg, height: 1.4)),
    );
  }

  List<Widget> _accountForm(ColorScheme cs) => [
    TextField(
      key: const ValueKey('aip-login-email'),
      controller: _email,
      enabled: !_busy,
      keyboardType: TextInputType.emailAddress,
      textInputAction: TextInputAction.next,
      autocorrect: false,
      enableSuggestions: false,
      autofillHints: const [AutofillHints.email],
      decoration: _decoration(cs, '邮箱'),
    ),
    const SizedBox(height: 12),
    TextField(
      key: const ValueKey('aip-login-password'),
      controller: _password,
      enabled: !_busy,
      obscureText: !_showPassword,
      textInputAction: TextInputAction.done,
      autocorrect: false,
      enableSuggestions: false,
      onSubmitted: (_) => _loginAccount(),
      decoration: _decoration(
        cs,
        '密码',
        suffix: IconButton(
          tooltip: _showPassword ? '隐藏密码' : '显示密码',
          icon: Icon(
            _showPassword ? LucideIcons.eyeOff : LucideIcons.eye,
            size: 18,
          ),
          onPressed: () => setState(() => _showPassword = !_showPassword),
        ),
      ),
    ),
    const SizedBox(height: 18),
    _primaryButton('登录', _loginAccount),
    const SizedBox(height: 12),
    Text(
      '使用平台账号登录。登录后会自动为这台手机准备专用密钥，不保存密码。',
      style: TextStyle(
        fontSize: 12,
        height: 1.5,
        color: cs.onSurface.withValues(alpha: 0.55),
      ),
    ),
  ];

  List<Widget> _codeForm(ColorScheme cs) => [
    Text(
      '该账号开启了两步验证',
      style: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: cs.onSurface,
      ),
    ),
    const SizedBox(height: 6),
    Text(
      '请输入验证器应用上显示的 6 位验证码。',
      style: TextStyle(
        fontSize: 13,
        color: cs.onSurface.withValues(alpha: 0.6),
      ),
    ),
    const SizedBox(height: 14),
    TextField(
      key: const ValueKey('aip-login-code'),
      controller: _code,
      enabled: !_busy,
      autofocus: true,
      keyboardType: TextInputType.number,
      maxLength: 6,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      onSubmitted: (_) => _submitCode(),
      style: const TextStyle(fontSize: 20, letterSpacing: 6),
      decoration: _decoration(cs, '验证码').copyWith(counterText: ''),
    ),
    const SizedBox(height: 18),
    _primaryButton('验证并登录', _submitCode),
    const SizedBox(height: 4),
    TextButton(
      onPressed: _busy
          ? null
          : () => setState(() {
              _tempToken = null;
              _error = null;
            }),
      child: const Text('返回'),
    ),
  ];

  Widget _keyField(
    ColorScheme cs,
    TextEditingController c,
    String label,
    String fieldKey,
  ) {
    return TextField(
      key: ValueKey(fieldKey),
      controller: c,
      enabled: !_busy,
      obscureText: !_showKeys,
      autocorrect: false,
      enableSuggestions: false,
      textInputAction: TextInputAction.done,
      decoration: _decoration(
        cs,
        label,
        hint: 'sk-…',
        suffix: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: '粘贴',
              icon: const Icon(LucideIcons.clipboardPaste, size: 18),
              onPressed: _busy ? null : () => _paste(c),
            ),
            IconButton(
              tooltip: _showKeys ? '隐藏密钥' : '显示密钥',
              icon: Icon(
                _showKeys ? LucideIcons.eyeOff : LucideIcons.eye,
                size: 18,
              ),
              onPressed: () => setState(() => _showKeys = !_showKeys),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _keyForm(ColorScheme cs) => [
    _keyField(cs, _key1, 'API 密钥', 'aip-login-key1'),
    if (_secondKey) ...[
      const SizedBox(height: 12),
      _keyField(cs, _key2, '第二把 API 密钥（可选）', 'aip-login-key2'),
    ],
    if (_thirdKey) ...[
      const SizedBox(height: 12),
      _keyField(cs, _key3, '第三把 API 密钥（可选）', 'aip-login-key3'),
    ],
    const SizedBox(height: 18),
    _primaryButton('登录', _loginKey),
    const SizedBox(height: 4),
    if (!_thirdKey)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: _busy
              ? null
              : () => setState(() {
                  if (!_secondKey) {
                    _secondKey = true;
                  } else {
                    _thirdKey = true;
                  }
                }),
          child: Text(
            _secondKey ? '再添加一把（三把各一把时）' : '再添加一把（Claude、GPT、Grok 各一把时）',
          ),
        ),
      ),
    const SizedBox(height: 4),
    Text(
      '在平台的“API 密钥”页面复制密钥后粘贴到这里。Claude、GPT、Grok 模型的密钥属于不同分组，'
      '只填一把时只能使用它所在分组的模型。密钥加密保存在这台手机上。',
      style: TextStyle(
        fontSize: 12,
        height: 1.5,
        color: cs.onSurface.withValues(alpha: 0.55),
      ),
    ),
  ];
}
