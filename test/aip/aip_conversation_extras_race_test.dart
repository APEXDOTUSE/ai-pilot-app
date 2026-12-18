// 对话的 extras（对比模型等开关）和标题 / 摘要这类整行保存互相覆盖的问题。
//
// 以前：起标题时拿着缓存里的旧对话对象整行写回，会把刚刚关掉的对比开关
// （extras 里的 aip_compare）又写回去——关了对比，下一句还是问两个。
import 'dart:io';

import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/conversation_mcp_settings.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;
  late PathProviderPlatform previousPaths;
  late ChatDatabaseRepository repository;
  late ChatService chatService;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('aip_extras_race_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    repository = ChatDatabaseRepository.open(
      file: File('${directory.path}/kelivo.db'),
    );
    await repository.ensureReady();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPaths;
    await chatService.close();
    await repository.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('整行保存一个旧的对话对象：不把已经改掉的 extras 写回去', () async {
    final convo = await chatService.createConversation(title: '新对话');
    await chatService.updateConversationExtras(
      convo.id,
      (extras) => {...extras, 'aip_test_flag': 'on'},
    );
    final stale = (await repository.getConversation(convo.id))!;
    expect(stale.extras['aip_test_flag'], 'on');

    // 开关被关掉
    await chatService.updateConversationExtras(
      convo.id,
      (extras) => Map.of(extras)..remove('aip_test_flag'),
    );
    // 拿着关之前的对象改标题、整行写回
    stale.title = '起好的标题';
    await repository.putConversation(stale);

    final row = (await repository.getConversation(convo.id))!;
    expect(row.title, '起好的标题');
    expect(row.extras.containsKey('aip_test_flag'), isFalse);
  });

  // 缓存里的标题在这个时间窗里可能晚一拍（上游 _refreshConversation 的老问题，
  // 下次读库就对了）；这里只管开关不能被写回来，标题以数据库为准。
  test('改标题和关开关同时进行：开关不会被写回来，标题落库', () async {
    final convo = await chatService.createConversation(title: '新对话');
    await chatService.updateConversationExtras(
      convo.id,
      (extras) => {...extras, 'aip_test_flag': 'on'},
    );

    final rename = chatService.renameConversation(convo.id, '起好的标题');
    await chatService.updateConversationExtras(
      convo.id,
      (extras) => Map.of(extras)..remove('aip_test_flag'),
    );
    await rename;

    final cached = chatService.getConversation(convo.id)!;
    expect(cached.extras.containsKey('aip_test_flag'), isFalse);
    final row = (await repository.getConversation(convo.id))!;
    expect(row.title, '起好的标题');
    expect(row.extras.containsKey('aip_test_flag'), isFalse);
  });

  test('整行保存一个旧的对话对象：不把 MCP 列表写回去（和 extras 里的开关保持一致）', () async {
    final convo = await chatService.createConversation(title: '新对话');
    final stale = (await repository.getConversation(convo.id))!;
    expect(stale.mcpServerIds, isEmpty);

    await chatService.setConversationMcpServers(convo.id, ['srv-a']);
    stale.title = '起好的标题';
    await repository.putConversation(stale);

    final row = (await repository.getConversation(convo.id))!;
    expect(row.title, '起好的标题');
    expect(ConversationMcpSettings.isOverridden(row), isTrue);
    expect(row.mcpServerIds, ['srv-a']);
  });

  test('改标题和改 MCP 同时进行：开关和列表一致，缓存和数据库一致', () async {
    final convo = await chatService.createConversation(title: '新对话');

    final rename = chatService.renameConversation(convo.id, '起好的标题');
    await chatService.setConversationMcpServers(convo.id, ['srv-a']);
    await rename;

    final cached = chatService.getConversation(convo.id)!;
    expect(ConversationMcpSettings.isOverridden(cached), isTrue);
    expect(cached.mcpServerIds, ['srv-a']);
    final row = (await repository.getConversation(convo.id))!;
    expect(row.title, '起好的标题');
    expect(ConversationMcpSettings.isOverridden(row), isTrue);
    expect(row.mcpServerIds, ['srv-a']);

    // 反过来：先改 MCP、改到一半再起标题
    final mcp = chatService.setConversationMcpServers(convo.id, null);
    await chatService.renameConversation(convo.id, '第二个标题');
    await mcp;
    final cached2 = chatService.getConversation(convo.id)!;
    expect(ConversationMcpSettings.isOverridden(cached2), isFalse);
    expect(cached2.mcpServerIds, isEmpty);
    final row2 = (await repository.getConversation(convo.id))!;
    expect(row2.title, '第二个标题');
    expect(ConversationMcpSettings.isOverridden(row2), isFalse);
    expect(row2.mcpServerIds, isEmpty);
  });

  test('新建对话时 extras 照常写进去', () async {
    final convo = await chatService.createConversation(title: '新对话');
    final row = (await repository.getConversation(convo.id))!;
    expect(row.extras, convo.extras);
  });
}
