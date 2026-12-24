# Modifications / 修改说明

本仓库是 **AI Pilot 安卓客户端** 的源码，由开源项目 [Kelivo](https://github.com/Chevey339/kelivo)
（AGPL-3.0）修改而来。按 AGPL-3.0 第 5 条 a 款，这里说明哪些文件被修改过、修改的时间。

This repository contains the source of the **AI Pilot Android app**, a modified version of
[Kelivo](https://github.com/Chevey339/kelivo) (AGPL-3.0). As required by AGPL-3.0 section 5(a),
this file states which files were modified and when.

- 上游基线 / Upstream base: Kelivo commit `fe41aaf5fd54e17a6c1727ba65f3dbeb803daac2` (2026-11-22, after v1.3.7+89)
- 修改时间 / Modification period: 2026-11-25 – 2026-12-24
- 对应版本 / Corresponds to: AI Pilot Android 0.2.15 (pubspec `0.2.15+29`, versionCode 2029)
- 修改方 / Modified by: AI Pilot (claude-gpt.cc)

被修改的上游源码文件，第一行（XML 文件在声明之后）都加了一行注释说明“此文件由 Kelivo 修改而来”；
文件内具体改动处多有以 `AI Pilot：` 开头的注释。图片、`.arb` 翻译文件（JSON，不能写注释）和
`pubspec.lock` 没有加注释，以本文件的清单为准。

Every modified upstream source file carries a one-line notice at the top (after the XML
declaration for XML files). Most individual changes are marked with comments starting with
`AI Pilot：`. Images, `.arb` files (JSON, no comments) and `pubspec.lock` carry no in-file notice;
the lists below are authoritative.

## 主要改动 / Summary of changes

- 新增 `lib/aip/`：登录（平台账号 / API 密钥）、网关接口、余额和用量、网络白名单、语音输入、对比回答、应用更新、关于页、分组切换、设置中的“Pilot 配置”二级页等；
  `test/aip/` 是对应测试，`tool/aip/` 是图标和文案脚本。
- 服务商固定为 claude-gpt.cc 网关（Claude 走 Anthropic 原生格式，GPT 走 OpenAI 兼容格式），去掉其他服务商入口。
- 发往本平台网关的 Claude 请求附带可选的“Claude Code 模拟”开关（设置 → Pilot 配置，默认开）：按 Claude Code CLI 的请求格式补充请求头、system 计费归因块和 `metadata.user_id`（`device_id` 固定、`session_id` 按聊天会话生成，不持久化）。
- 自动压缩或上下文超限重试时保留请求中原有的 system 计费归因块。
- 0.2.9：内置生图工具 `image_gen`（账号有 GPT 分组时声明，由模型按需调用，结果返回给模型；删除旧的按关键词拦截并二次确认的生图请求路径）；Pilot 配置新增号池额度卡片（只读、公开接口）、“对比回答”样式与“后台运行”开关；常见失败（余额、密钥、网络、分组权限）给出中文说明；思考卡片中文耗时并记住展开/折叠；空回复提示，接收超时与空回复计入错误统计。
- 0.2.9：按住说话按微信安卓方式改版（固定位置的取消/转文字目标、松手与取消过渡、太短提示、60 秒上限、触感）；对比回答卡片旁快捷切换、展开/收起不跳动；手机上 Claude 可选带 `claude_code_only` 标记的 Anthropic 分组（分组清单标注需开启“Claude Code 模拟”，默认仍优先不带此标记的分组）。
- 0.2.10：思考过程默认不显示（设置 → Pilot 配置 → Claude 请求里的“显示思考过程”开关，默认关），首次遇到思考内容时提示一次、可一键开启；开启后思考卡片默认折叠成一行（“思考了 N 秒”），点一下展开、再点折叠。手机输入栏改为单行圆角胶囊（附件、输入、麦克风、发送），会话标题栏显示「模型名 · 强度 ▾」，点开面板可选模型和该模型支持的全部思考强度档位；长按整行输入区进入按住说话；AI 生成中也能语音输入、键盘输入并排队发送。
- 0.2.11：手机输入栏去掉麦克风按钮，长按输入框即可按住说话；按住说话改成微信式浮层（主题主色大气泡实时显示识别文字、底部“取消 / 编辑”胶囊和白色声波圆），松手取消时文字碎裂消散；修复设置里手动“检查更新”误报“已是最新”以及失败没有提示的问题。
- 0.2.12：按住说话浮层按设计评审重做（识别气泡与聊天里自己发送的消息气泡同色，底部两枚弧形胶囊“取消 / 编辑”和白色大圆，取消时文字碎裂消散，实时文字逐字平滑出现）；修复键盘收不回去、松手后后半句丢失、弱网下识别出错；松手后继续采集并发送剩余音频；手机横屏压缩标题栏和输入栏；新增 Grok 第三个服务商（账号模式 / 密钥模式、模型列表与设置、模型面板和对比回答）。
- 0.2.13：修复连续按住说话时，第二次按住会先闪出上一次识别结果的问题（新一次识别会话开始前浮层显示空态“说话中…”）；修复上一次收尾动画还没结束又按住时，旧浮层和旧定时器干扰新浮层的问题。
- 0.2.14：按住说话的识别气泡字体与发送消息气泡一致（不再又大又粗）；会话标题栏的模型标签整行可点，模型分组新增 Mythos / Image / Grok Imagine（Image、Video）等，顺序更清楚，回到前台时自动刷新模型列表；标题栏更紧凑，去掉点击时的方形高亮，改为贴字的圆角胶囊反馈；生图模型可在设置 → Pilot 配置里选择（默认偏好与桌面版一致），并接入 Grok 生图模型；`vendor/` 前缀、点号版本和日期后缀的模型名也能正确归类和显示。
- 0.2.15：修复号池额度卡片的刷新按钮在等待时间（30 秒节流 / 失败退避 / 限流 / 无接口窗口）内点按无效的问题；清理登录状态时只删自己的会话，不再影响备份加密密码等其他安全存储内容；登录失效提示点“稍后”后，后续再次失效还会再提示；对比回答里把模型全部去掉时回到原来的模型并照常生效；几处页面关闭后才完成的异步操作不再更新界面；退出更新模块时停掉下载并释放连接；去掉未使用的依赖 `reorderable_grid_view` 和未用的代码。
- 去掉对上游作者和第三方服务器的连接（更新检查、内置服务商、内置搜索、模型资料联网更新、在线字体等），去掉 `mobile_scanner` 依赖。
- 用 `AipFeatures` 开关收起工作区、MCP、工具、技能、搜索、备份、记忆等功能（代码保留）。
- 更换应用名、包名（`cc.claudegpt.aipilot`，Kotlin/Java 源码目录随之从 `com/psyche/kelivo` 移到 `cc/claudegpt/aipilot`）、图标、启动画面和安卓权限清单。
- `android/gradle.properties` 关闭 Dart AOT 编译的 LICM 优化（规避 Dart 3.12–3.13 的一个崩溃，见 `docs/aot-null-load-crash.md`）。

English: adds `lib/aip/` (sign-in, gateway API, usage, network allow-list, voice input, answer
comparison, in-app update, about page, group switching, and a "Pilot settings" sub-page);
locks providers to the claude-gpt.cc gateway; Claude requests to the platform gateway can
optionally include the "Claude Code simulation" headers, billing attribution block and
`metadata.user_id` (fixed `device_id`, per-conversation `session_id`); the billing attribution
block is preserved when a conversation is compressed; 0.2.9 adds a built-in image generation
tool (`image_gen`, declared when a GPT group is available), a pool quota card, friendly Chinese
messages for common failures, Chinese thinking-card timers, an empty-reply notice, a WeChat-style
hold-to-talk input, a quick layout toggle for answer comparison, and lets Claude use
`claude_code_only` Anthropic groups (labeled as needing "Claude Code simulation");
0.2.10 hides the thinking process by default (a one-time prompt can enable it; when enabled, thinking is collapsed to one line), replaces the phone input bar with a single rounded capsule row, shows model and thinking strength in the title bar with a picker panel listing all supported strength levels, lets the whole input row start hold-to-talk, and allows voice/text input and queued sending while a reply is streaming;
0.2.11 removes the microphone button from the phone input bar (long-press the input box to talk), redesigns hold-to-talk as a WeChat-style overlay (large theme-colored bubble with live recognized text, "Cancel / Edit" pills and a white sound-wave circle at the bottom) with a shatter effect when a recording is cancelled, and fixes the manual "Check for updates" in settings (no more false "already up to date" and a message when the check fails);
0.2.12 redesigns the hold-to-talk overlay after a design review (the recognized-text bubble uses the same colors as the user's own chat bubbles, two arc-shaped "Cancel / Edit" pills and a white circle at the bottom, text shatters when cancelled, live text appears smoothly glyph by glyph); fixes the keyboard not closing, the second half of a phrase being lost on release, and recognition errors on slow networks; keeps capturing and sends the remaining audio after release; compacts the title bar and input bar in phone landscape; and adds Grok as a third provider (account and API-key modes, model list and settings, model panel and answer comparison);
0.2.13 fixes the hold-to-talk overlay briefly showing the previous recognition result when holding again for a second recording (the overlay shows an empty "listening" state until the new session starts), and fixes a previous closing animation and its timer interfering with a new hold;
0.2.14 matches the hold-to-talk bubble text font to the sent chat bubble; makes the whole model label row in the title bar tappable, adds Mythos / Image / Grok Imagine (Image, Video) model families with a clearer order, and refreshes the model list when the app returns to the foreground; compacts the title bar and replaces the square tap highlight with a rounded pill feedback; adds an image-generation model preference in Pilot settings (default the same as the desktop app) and supports the Grok image models;
0.2.15 fixes the pool quota card's refresh button doing nothing during the wait periods (30 s throttle, failure backoff, rate limit, no-API window); clearing the login state now deletes only its own session and no longer affects other secure-storage entries such as the backup encryption password; after tapping "Later" on the session-expired prompt, a later failure prompts again; removing every model in answer comparison falls back to the original model and is applied; several async completions after a page is closed no longer update the UI; disposing the updater cancels downloads and closes its connections; removes the unused `reorderable_grid_view` dependency and dead code;
removes connections to upstream and third-party servers; hides several features behind `AipFeatures`; renames the app, package and
icons; disables the LICM compiler pass to work around a Dart AOT crash.

## 本次发布未包含的文件 / Not included in this release

- 内部开发记录 `PROGRESS*.md`，以及内部设计 / 调查文档 `docs/mobile-telemetry.md`、
  `docs/crash-0.1.1-login.md`、`docs/voice-input-plan.md`。部分代码注释提到了这些文档，代码本身是完整的，
  上报和更新协议以 `lib/aip/aip_telemetry.dart`、`lib/aip/aip_update.dart` 为准。
- 上游的 `.github/`（CI、赞助、Kelivo 的 issue 模板）和上游误提交的 `android/build/` 构建报告。
- 上游的 `README.md` / `README_ZH_CN.md` 原文保留为 `README_KELIVO.md` / `README_KELIVO_ZH_CN.md`。

Internal notes and design documents, upstream `.github/` and an upstream build report are not
included; none of them is needed to build the app.

## 新增文件 / Added files (131)

- `android/app/src/main/kotlin/cc/claudegpt/aipilot/AipUpdateInstaller.kt`
- `android/app/src/main/kotlin/cc/claudegpt/aipilot/KelivoApplication.kt`
- `android/app/src/main/res/drawable/aip_logo.xml`
- `android/app/src/main/res/drawable/aip_logo_fg.xml`
- `android/app/src/main/res/drawable/aip_splash_anim.xml`
- `android/app/src/main/res/values-night/colors.xml`
- `android/app/src/main/res/xml/aip_update_paths.xml`
- `docs/aot-null-load-crash.md`
- `docs/aot-null-load-repro/aot_null_load_repro.dart`
- `docs/aot-null-load-repro/build_arm64.sh`
- `integration_test/aip_voice_phone_test.dart`
- `lib/aip/aip_asr.dart`
- `lib/aip/aip_background.dart`
- `lib/aip/aip_bt_mic.dart`
- `lib/aip/aip_claude_identity.dart`
- `lib/aip/aip_claude_mimicry.dart`
- `lib/aip/aip_compare.dart`
- `lib/aip/aip_config.dart`
- `lib/aip/aip_device.dart`
- `lib/aip/aip_diag.dart`
- `lib/aip/aip_error_sink.dart`
- `lib/aip/aip_friendly_error.dart`
- `lib/aip/aip_image_gen.dart`
- `lib/aip/aip_image_limit.dart`
- `lib/aip/aip_image_wire.dart`
- `lib/aip/aip_logo.dart`
- `lib/aip/aip_logo_data.dart`
- `lib/aip/aip_model_categories.dart`
- `lib/aip/aip_network_guard.dart`
- `lib/aip/aip_pinned_models.dart`
- `lib/aip/aip_pool.dart`
- `lib/aip/aip_precapture.dart`
- `lib/aip/aip_provider_sync.dart`
- `lib/aip/aip_secure_store.dart`
- `lib/aip/aip_selftest.dart`
- `lib/aip/aip_selftest_asr.dart`
- `lib/aip/aip_selftest_bg.dart`
- `lib/aip/aip_session.dart`
- `lib/aip/aip_stall.dart`
- `lib/aip/aip_telemetry.dart`
- `lib/aip/aip_telemetry_binding.dart`
- `lib/aip/aip_thinking.dart`
- `lib/aip/aip_titles.dart`
- `lib/aip/aip_update.dart`
- `lib/aip/aip_update_binding.dart`
- `lib/aip/aip_upstream_error.dart`
- `lib/aip/aip_usage.dart`
- `lib/aip/gateway_api.dart`
- `lib/aip/pages/aip_about_page.dart`
- `lib/aip/pages/aip_account_card.dart`
- `lib/aip/pages/aip_background_section.dart`
- `lib/aip/pages/aip_claude_identity_section.dart`
- `lib/aip/pages/aip_compare_entry.dart`
- `lib/aip/pages/aip_compare_layout_section.dart`
- `lib/aip/pages/aip_compare_ui.dart`
- `lib/aip/pages/aip_group_section.dart`
- `lib/aip/pages/aip_image_model_section.dart`
- `lib/aip/pages/aip_login_page.dart`
- `lib/aip/pages/aip_model_picker.dart`
- `lib/aip/pages/aip_pilot_settings_page.dart`
- `lib/aip/pages/aip_pool_card.dart`
- `lib/aip/pages/aip_reasoning_strength_footer.dart`
- `lib/aip/pages/aip_telemetry_section.dart`
- `lib/aip/pages/aip_update_ui.dart`
- `lib/aip/pages/aip_voice_section.dart`
- `test/aip/aip_account_name_test.dart`
- `test/aip/aip_asr_mock_test.dart`
- `test/aip/aip_asr_test.dart`
- `test/aip/aip_background_test.dart`
- `test/aip/aip_bt_mic_test.dart`
- `test/aip/aip_camera_test.dart`
- `test/aip/aip_claude_headers_test.dart`
- `test/aip/aip_claude_history_test.dart`
- `test/aip/aip_claude_identity_test.dart`
- `test/aip/aip_claude_mimicry_test.dart`
- `test/aip/aip_claude_real_check_test.dart`
- `test/aip/aip_claude_validator_mirror_test.dart`
- `test/aip/aip_compare_delete_ui_test.dart`
- `test/aip/aip_compare_engine_test.dart`
- `test/aip/aip_compare_flow_test.dart`
- `test/aip/aip_compare_test.dart`
- `test/aip/aip_compare_ui_test.dart`
- `test/aip/aip_conversation_extras_race_test.dart`
- `test/aip/aip_end_to_end_capture_test.dart`
- `test/aip/aip_friendly_error_test.dart`
- `test/aip/aip_grok_test.dart`
- `test/aip/aip_group_section_test.dart`
- `test/aip/aip_hold_test.dart`
- `test/aip/aip_image_entries_test.dart`
- `test/aip/aip_image_gen_test.dart`
- `test/aip/aip_image_model_section_test.dart`
- `test/aip/aip_image_viewer_test.dart`
- `test/aip/aip_image_wire_test.dart`
- `test/aip/aip_landscape_compact_test.dart`
- `test/aip/aip_login_page_test.dart`
- `test/aip/aip_logo_test.dart`
- `test/aip/aip_model_categories_test.dart`
- `test/aip/aip_model_picker_test.dart`
- `test/aip/aip_model_refresh_test.dart`
- `test/aip/aip_multi_image_input_test.dart`
- `test/aip/aip_multi_image_test.dart`
- `test/aip/aip_network_guard_test.dart`
- `test/aip/aip_pilot_settings_page_test.dart`
- `test/aip/aip_pinned_models_test.dart`
- `test/aip/aip_pool_test.dart`
- `test/aip/aip_precapture_test.dart`
- `test/aip/aip_provider_lock_test.dart`
- `test/aip/aip_reasoning_default_test.dart`
- `test/aip/aip_session_test.dart`
- `test/aip/aip_session_watcher_test.dart`
- `test/aip/aip_stall_test.dart`
- `test/aip/aip_streaming_test.dart`
- `test/aip/aip_telemetry_live_test.dart`
- `test/aip/aip_telemetry_test.dart`
- `test/aip/aip_thinking_test.dart`
- `test/aip/aip_thinking_visibility_test.dart`
- `test/aip/aip_title_strength_test.dart`
- `test/aip/aip_titles_test.dart`
- `test/aip/aip_update_test.dart`
- `test/aip/aip_upstream_error_test.dart`
- `test/aip/aip_voice_input_test.dart`
- `test/aip/fake_asr_server.dart`
- `test/aip/fake_gateway.dart`
- `test/aip/support/s2a_claude_code_validator.dart`
- `tool/aip/icon.svg`
- `tool/aip/logo/build_geom.py`
- `tool/aip/logo/geom.json`
- `tool/aip/logo/logo.svg`
- `tool/aip/logo/make_logo.py`
- `tool/aip/logo/svgpath.py`
- `tool/aip/rename_l10n.py`

## 修改的上游文件 / Modified upstream files (123)

- `android/app/build.gradle.kts`
- `android/app/src/main/AndroidManifest.xml`
- `android/app/src/main/cpp/termux_pty.cpp`
- `android/app/src/main/jniLibs/NOTICE`
- `android/app/src/main/res/drawable/launch_background.xml`
- `android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml`
- `android/app/src/main/res/mipmap-hdpi/ic_launcher.png`
- `android/app/src/main/res/mipmap-mdpi/ic_launcher.png`
- `android/app/src/main/res/mipmap-xhdpi/ic_launcher.png`
- `android/app/src/main/res/mipmap-xxhdpi/ic_launcher.png`
- `android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png`
- `android/app/src/main/res/values-ko/phone_control.xml`
- `android/app/src/main/res/values-night-v31/styles.xml`
- `android/app/src/main/res/values-ru/phone_control.xml`
- `android/app/src/main/res/values-tr/phone_control.xml`
- `android/app/src/main/res/values-v31/styles.xml`
- `android/app/src/main/res/values-zh-rCN/phone_control.xml`
- `android/app/src/main/res/values-zh-rTW/phone_control.xml`
- `android/app/src/main/res/values/colors.xml`
- `android/app/src/main/res/values/phone_control.xml`
- `android/gradle.properties`
- `assets/app_icon.ico`
- `assets/app_icon.png`
- `assets/app_icon_2.png`
- `assets/app_icon_dark.png`
- `assets/app_icon_macos.png`
- `assets/app_icon_macos2.png`
- `assets/icon_mac.png`
- `assets/start.png`
- `lib/core/database/chat_database_repository.dart`
- `lib/core/providers/asr_provider.dart`
- `lib/core/providers/model_provider.dart`
- `lib/core/providers/settings_provider.dart`
- `lib/core/providers/update_provider.dart`
- `lib/core/providers/user_provider.dart`
- `lib/core/services/api/chat_api_helpers.dart`
- `lib/core/services/api/chat_api_service.dart`
- `lib/core/services/api/providers/claude/claude_history.dart`
- `lib/core/services/api/providers/claude_official.dart`
- `lib/core/services/api/reasoning/reasoning_level_options.dart`
- `lib/core/services/api/reasoning/reasoning_selection.dart`
- `lib/core/services/api/request_history_context.dart`
- `lib/core/services/api/request_image_context.dart`
- `lib/core/services/api/stream/retrying_stream.dart`
- `lib/core/services/api/stream/stream_chunk.dart`
- `lib/core/services/chat/chat_service.dart`
- `lib/core/services/mobile_background.dart`
- `lib/core/services/model_spec/model_defaults_guesser.dart`
- `lib/core/services/network/dio_http_client.dart`
- `lib/core/services/network/provider_http_client.dart`
- `lib/core/services/network/provider_http_exception.dart`
- `lib/core/services/notification_service.dart`
- `lib/core/services/workspace/workspace_runtime_bootstrap.dart`
- `lib/features/assistant/pages/assistant_settings_edit_basic_tab.dart`
- `lib/features/assistant/pages/assistant_settings_edit_page.dart`
- `lib/features/browser/browser_navigation.dart`
- `lib/features/chat/pages/image_viewer_page.dart`
- `lib/features/chat/widgets/bottom_tools_sheet.dart`
- `lib/features/chat/widgets/chat_message_widget.dart`
- `lib/features/chat/widgets/chat_surface.dart`
- `lib/features/chat/widgets/message_more_sheet.dart`
- `lib/features/home/controllers/active_streaming_message_store.dart`
- `lib/features/home/controllers/chat_actions.dart`
- `lib/features/home/controllers/chat_controller.dart`
- `lib/features/home/controllers/home_page_controller.dart`
- `lib/features/home/controllers/home_view_model.dart`
- `lib/features/home/controllers/scroll_controller.dart`
- `lib/features/home/controllers/stream_controller.dart`
- `lib/features/home/controllers/streaming_content_notifier.dart`
- `lib/features/home/pages/home_mobile_layout.dart`
- `lib/features/home/pages/home_page.dart`
- `lib/features/home/services/file_upload_service.dart`
- `lib/features/home/services/message_generation_service.dart`
- `lib/features/home/services/tool_handler_service.dart`
- `lib/features/home/widgets/chat_input_bar.dart`
- `lib/features/home/widgets/chat_input_section.dart`
- `lib/features/home/widgets/message_list_view.dart`
- `lib/features/home/widgets/scroll_nav_buttons.dart`
- `lib/features/home/widgets/side_drawer.dart`
- `lib/features/model/widgets/model_select_sheet.dart`
- `lib/features/provider/widgets/import_provider_sheet.dart`
- `lib/features/scan/pages/qr_scan_page.dart`
- `lib/features/settings/pages/display_settings_page.dart`
- `lib/features/settings/pages/settings_page.dart`
- `lib/features/settings/pages/sponsor_page.dart`
- `lib/features/settings/pages/storage_space_page.dart`
- `lib/icons/lucide_adapter.dart`
- `lib/l10n/app_en.arb`
- `lib/l10n/app_ko.arb`
- `lib/l10n/app_localizations.dart`
- `lib/l10n/app_localizations_en.dart`
- `lib/l10n/app_localizations_ko.dart`
- `lib/l10n/app_localizations_ru.dart`
- `lib/l10n/app_localizations_tr.dart`
- `lib/l10n/app_localizations_zh.dart`
- `lib/l10n/app_ru.arb`
- `lib/l10n/app_tr.arb`
- `lib/l10n/app_zh.arb`
- `lib/l10n/app_zh_Hans.arb`
- `lib/l10n/app_zh_Hant.arb`
- `lib/main.dart`
- `lib/shared/markdown/kelivo_markdown_extensions.dart`
- `lib/shared/markdown/markdown_actions.dart`
- `lib/shared/widgets/mermaid_bridge_stub.dart`
- `lib/utils/app_directories.dart`
- `lib/utils/kelivo_file_uri.dart`
- `lib/utils/svg_preview_html.dart`
- `pubspec.lock`
- `pubspec.yaml`
- `test/core/services/api/reasoning/reasoning_selection_test.dart`
- `test/core/services/mobile_background_test.dart`
- `test/core/services/model_spec/fixtures/model_registry_infer_golden.json`
- `test/core/services/model_spec/model_defaults_guesser_test.dart`
- `test/features/chat/pages/image_viewer_draft_test.dart`
- `test/features/chat/pages/image_viewer_page_test.dart`
- `test/features/chat/widgets/chat_bubble_style_overrides_test.dart`
- `test/features/home/controllers/chat_send_race_test.dart`
- `test/features/home/controllers/stream_controller_content_split_test.dart`
- `test/features/home/controllers/stream_controller_typewriter_parts_test.dart`
- `test/features/home/services/file_upload_service_test.dart`
- `test/features/home/widgets/chat_input_bar_queue_test.dart`
- `test/features/home/widgets/scroll_nav_buttons_test.dart`
- `test/features/settings/pages/mobile_background_settings_page_test.dart`

## 移动并修改的上游文件 / Moved (and modified) upstream files (76)

- `android/app/src/main/java/com/psyche/kelivo/input/CharSequenceCharacterIterator.java` -> `android/app/src/main/java/cc/claudegpt/aipilot/input/CharSequenceCharacterIterator.java`
- `android/app/src/main/java/com/psyche/kelivo/input/MirrorConnection.java` -> `android/app/src/main/java/cc/claudegpt/aipilot/input/MirrorConnection.java`
- `android/app/src/main/java/com/psyche/kelivo/input/NativeMessageInputPlugin.java` -> `android/app/src/main/java/cc/claudegpt/aipilot/input/NativeMessageInputPlugin.java`
- `android/app/src/main/java/com/psyche/kelivo/input/SessionInputConnection.java` -> `android/app/src/main/java/cc/claudegpt/aipilot/input/SessionInputConnection.java`
- `android/app/src/main/kotlin/com/psyche/kelivo/AndroidSelectionMenu.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/AndroidSelectionMenu.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/DeviceLocalToolsHandler.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/DeviceLocalToolsHandler.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/HighRefreshRateController.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/HighRefreshRateController.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/IncomingShareHandler.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/IncomingShareHandler.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/LocationToolHandler.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/LocationToolHandler.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/MainActivity.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/MainActivity.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/OAuthAuthorizationActivity.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/OAuthAuthorizationActivity.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/OAuthBrowserService.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/OAuthBrowserService.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/OAuthCallbackActivity.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/OAuthCallbackActivity.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/OAuthHandler.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/OAuthHandler.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/PhoneControlService.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/PhoneControlService.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/SystemBars.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/SystemBars.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/background/BackgroundOverlay.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/background/BackgroundOverlay.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/background/BackgroundOverlayAppearance.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/background/BackgroundOverlayAppearance.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/background/BackgroundRuntime.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/background/BackgroundRuntime.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/background/GenerationForegroundService.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/background/GenerationForegroundService.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/scheduled/ScheduleTime.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/scheduled/ScheduleTime.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/scheduled/ScheduledTaskReceiver.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/scheduled/ScheduledTaskReceiver.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/scheduled/ScheduledTasks.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/scheduled/ScheduledTasks.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/EnvironmentDirectoryCleaner.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/EnvironmentDirectoryCleaner.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/ExecRunner.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/ExecRunner.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/MountWriteGuards.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/MountWriteGuards.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/ProotCommand.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/ProotCommand.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/ProotShutdown.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/ProotShutdown.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/PtyJni.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/PtyJni.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/PtySession.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/PtySession.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/RootfsCertificates.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/RootfsCertificates.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/RootfsExtractor.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/RootfsExtractor.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/RootfsInfo.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/RootfsInfo.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/RootfsPatcher.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/RootfsPatcher.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/Sha256.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/Sha256.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceDirectoryAccess.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDirectoryAccess.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceDocumentPaths.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDocumentPaths.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceDocumentsProvider.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDocumentsProvider.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceDocumentsStore.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDocumentsStore.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceEvents.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceEvents.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspacePlugin.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspacePlugin.kt`
- `android/app/src/main/kotlin/com/psyche/kelivo/workspace/WorkspaceProcessOwner.kt` -> `android/app/src/main/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceProcessOwner.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/AndroidSelectionMenuTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/AndroidSelectionMenuTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/BrowserWebViewHostTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/BrowserWebViewHostTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/CachedNotificationLaunchTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/CachedNotificationLaunchTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/CachedProcessTextLaunchTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/CachedProcessTextLaunchTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/FileSaveEngineHandoffTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/FileSaveEngineHandoffTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/FileSaveLifecycleTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/FileSaveLifecycleTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/FileSaveMimeTypeTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/FileSaveMimeTypeTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/HighRefreshRateControllerTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/HighRefreshRateControllerTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/IncomingShareHandlerTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/IncomingShareHandlerTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/OAuthBrowserSelectionTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/OAuthBrowserSelectionTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/OAuthLifecycleTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/OAuthLifecycleTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/PhoneControlServiceTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/PhoneControlServiceTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/SystemBarsTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/SystemBarsTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/background/BackgroundRuntimeTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/background/BackgroundRuntimeTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/input/MirrorConnectionSelectionTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/input/MirrorConnectionSelectionTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/scheduled/ScheduleTimeTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/scheduled/ScheduleTimeTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/scheduled/ScheduledTasksTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/scheduled/ScheduledTasksTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/AptSourcesTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/AptSourcesTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/EnvironmentDirectoryCleanerTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/EnvironmentDirectoryCleanerTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/ExecShutdownTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/ExecShutdownTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/GroupGidInjectionTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/GroupGidInjectionTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/GuestCwdTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/GuestCwdTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/MountWriteGuardsTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/MountWriteGuardsTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/ProotArgvTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/ProotArgvTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/ProotShutdownTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/ProotShutdownTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/PtyShutdownTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/PtyShutdownTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/RootfsCertificatesTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/RootfsCertificatesTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/RootfsInfoTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/RootfsInfoTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/TarPathEscapeTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/TarPathEscapeTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/WorkspaceAbiTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceAbiTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/WorkspaceDirectoryAccessTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDirectoryAccessTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/WorkspaceDirectoryPathsTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDirectoryPathsTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/WorkspaceDocumentsProviderTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceDocumentsProviderTest.kt`
- `android/app/src/test/kotlin/com/psyche/kelivo/workspace/WorkspaceProcessOwnerTest.kt` -> `android/app/src/test/kotlin/cc/claudegpt/aipilot/workspace/WorkspaceProcessOwnerTest.kt`

## 删除的上游文件 / Removed upstream files (33)

- `android/app/src/main/kotlin/com/psyche/kelivo/KelivoApplication.kt`
- `android/app/src/main/res/drawable-hdpi/android12splash.png`
- `android/app/src/main/res/drawable-hdpi/ic_launcher_foreground.png`
- `android/app/src/main/res/drawable-hdpi/splash.png`
- `android/app/src/main/res/drawable-mdpi/android12splash.png`
- `android/app/src/main/res/drawable-mdpi/ic_launcher_foreground.png`
- `android/app/src/main/res/drawable-mdpi/splash.png`
- `android/app/src/main/res/drawable-night-hdpi/android12splash.png`
- `android/app/src/main/res/drawable-night-hdpi/splash.png`
- `android/app/src/main/res/drawable-night-mdpi/android12splash.png`
- `android/app/src/main/res/drawable-night-mdpi/splash.png`
- `android/app/src/main/res/drawable-night-v21/background.png`
- `android/app/src/main/res/drawable-night-v21/launch_background.xml`
- `android/app/src/main/res/drawable-night-xhdpi/android12splash.png`
- `android/app/src/main/res/drawable-night-xhdpi/splash.png`
- `android/app/src/main/res/drawable-night-xxhdpi/android12splash.png`
- `android/app/src/main/res/drawable-night-xxhdpi/splash.png`
- `android/app/src/main/res/drawable-night-xxxhdpi/android12splash.png`
- `android/app/src/main/res/drawable-night-xxxhdpi/splash.png`
- `android/app/src/main/res/drawable-night/background.png`
- `android/app/src/main/res/drawable-night/launch_background.xml`
- `android/app/src/main/res/drawable-v21/background.png`
- `android/app/src/main/res/drawable-v21/launch_background.xml`
- `android/app/src/main/res/drawable-xhdpi/android12splash.png`
- `android/app/src/main/res/drawable-xhdpi/ic_launcher_foreground.png`
- `android/app/src/main/res/drawable-xhdpi/splash.png`
- `android/app/src/main/res/drawable-xxhdpi/android12splash.png`
- `android/app/src/main/res/drawable-xxhdpi/ic_launcher_foreground.png`
- `android/app/src/main/res/drawable-xxhdpi/splash.png`
- `android/app/src/main/res/drawable-xxxhdpi/android12splash.png`
- `android/app/src/main/res/drawable-xxxhdpi/ic_launcher_foreground.png`
- `android/app/src/main/res/drawable-xxxhdpi/splash.png`
- `android/app/src/main/res/drawable/background.png`
