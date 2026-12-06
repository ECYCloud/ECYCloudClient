import 'dart:async';
import 'dart:io' show Platform;

import 'package:ecycloud_client/data/store/panel_response_cache.dart';
import 'package:ecycloud_client/data/store/settings_store.dart';
import 'package:ecycloud_client/domain/kernel/kernel_controller.dart';
import 'package:ecycloud_client/domain/platform/hotkey.dart';
import 'package:ecycloud_client/domain/platform/platform_service.dart';
import 'package:ecycloud_client/state/announcement_controller.dart';
import 'package:ecycloud_client/state/auth_controller.dart';
import 'package:ecycloud_client/state/connection_controller.dart';
import 'package:ecycloud_client/state/update_controller.dart';
import 'package:ecycloud_client/ui/app_scope.dart';
import 'package:ecycloud_client/ui/theme.dart';
import 'package:ecycloud_client/ui/widgets/hotkey_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> press(
    WidgetTester tester,
    List<LogicalKeyboardKey> modifiers,
    LogicalKeyboardKey key,
  ) async {
    for (final LogicalKeyboardKey modifier in modifiers) {
      await tester.sendKeyDownEvent(modifier);
    }
    await tester.sendKeyEvent(key);
    for (final LogicalKeyboardKey modifier in modifiers.reversed) {
      await tester.sendKeyUpEvent(modifier);
    }
    await tester.pump();
  }

  const List<LogicalKeyboardKey> preset = <LogicalKeyboardKey>[
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.shiftLeft,
  ];

  Future<(ConnectionController, _Platform)> start(WidgetTester tester) async {
    final _Platform platform = _Platform();
    final ConnectionController connection = ConnectionController(
      platform: platform,
      kernel: _Kernel(),
      settingsStore: _Settings(),
      panelCache: PanelResponseCache(),
    );
    addTearDown(connection.dispose);
    await connection.syncPlatformSettings();
    await tester.pumpWidget(
      AppScope(
        auth: _Auth(),
        connection: connection,
        announcements: _Announcements(),
        update: _Update(),
        platform: platform,
        settingsStore: _Settings(),
        child: MaterialApp(
          theme: AppTheme.light(),
          home: HotkeysPage(connection: connection),
        ),
      ),
    );
    return (connection, platform);
  }

  testWidgets('全局开启时交给系统注册，窗口内按键不重复触发', (WidgetTester tester) async {
    final (ConnectionController connection, _Platform platform) = await start(
      tester,
    );
    expect(platform.registered.last, Hotkey.defaults);
    await press(tester, preset, LogicalKeyboardKey.keyO);
    expect(platform.toggles, 0);
    expect(connection.settings.routeMode, 'rule');
  });

  testWidgets('关闭全局后系统侧全部注销，只在窗口内按键时生效，录键期间暂停', (WidgetTester tester) async {
    final (ConnectionController connection, _Platform platform) = await start(
      tester,
    );
    await connection.updateSettings(
      connection.settings.copyWith(hotkeysGlobal: false),
    );
    expect(platform.registered.last, isEmpty);

    await press(tester, preset, LogicalKeyboardKey.keyO);
    expect(platform.toggles, 1);
    await press(tester, preset, LogicalKeyboardKey.keyG);
    expect(connection.settings.routeMode, 'global');
    // 少按一个修饰键不算
    await press(tester, preset.sublist(0, 2), LogicalKeyboardKey.keyD);
    expect(connection.settings.routeMode, 'global');

    await connection.suspendHotkeys();
    await press(tester, preset, LogicalKeyboardKey.keyD);
    expect(connection.settings.routeMode, 'global');
    await connection.resumeHotkeys();
    await press(tester, preset, LogicalKeyboardKey.keyD);
    expect(connection.settings.routeMode, 'direct');

    await connection.updateSettings(
      connection.settings.copyWith(hotkeysGlobal: true),
    );
    expect(platform.registered.last, Hotkey.defaults);
    await press(tester, preset, LogicalKeyboardKey.keyO);
    expect(platform.toggles, 1);
  });

  test('系统确认框未应答时不挡启动，晚到的旧结果不覆盖新注册', () async {
    final _Platform platform = _Platform()
      ..pending = <Completer<HotkeyRegistration>>[];
    final ConnectionController connection = ConnectionController(
      platform: platform,
      kernel: _Kernel(),
      settingsStore: _Settings(),
      panelCache: PanelResponseCache(),
    );
    addTearDown(connection.dispose);
    await connection.syncPlatformSettings().timeout(const Duration(seconds: 1));
    expect(platform.registered.last, Hotkey.defaults);

    final Future<bool> saving = connection.setHotkey(
      HotkeyAction.toggleConnection,
      null,
    );
    platform.pending![1].complete(const HotkeyRegistration());
    expect(await saving, isTrue);
    platform.pending![0].complete(
      HotkeyRegistration(failed: Hotkey.defaults.keys.toSet()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(connection.hotkeyRegistration.failed, isEmpty);
  });

  testWidgets('系统拒绝注册后改为只在窗口内生效，不再向系统申请；手动再开启才重新申请', (
    WidgetTester tester,
  ) async {
    final _Platform platform = _Platform()..declines = true;
    final ConnectionController connection = ConnectionController(
      platform: platform,
      kernel: _Kernel(),
      settingsStore: _Settings(),
      panelCache: PanelResponseCache(),
    );
    addTearDown(connection.dispose);
    await connection.syncPlatformSettings();
    await tester.pump();
    expect(platform.registered.first, Hotkey.defaults);
    expect(connection.settings.hotkeysGlobal, isFalse);
    expect(connection.hotkeysDeclined, isTrue);
    expect(platform.registered.last, isEmpty);
    expect(connection.hotkeyRegistration.failed, isEmpty);
    await press(tester, preset, LogicalKeyboardKey.keyO);
    expect(platform.toggles, 1);

    final int requests = platform.registered.length;
    await connection.syncPlatformSettings();
    await tester.pump();
    expect(platform.registered.length, requests);

    await connection.updateSettings(
      connection.settings.copyWith(hotkeysGlobal: true),
    );
    await tester.pump();
    expect(platform.registered[requests], Hotkey.defaults);
    expect(connection.settings.hotkeysGlobal, isFalse);

    platform.declines = false;
    await connection.updateSettings(
      connection.settings.copyWith(hotkeysGlobal: true),
    );
    await tester.pump();
    expect(connection.settings.hotkeysGlobal, isTrue);
    expect(connection.hotkeysDeclined, isFalse);
  });

  testWidgets('页面列出预设键位；按下常用组合先提醒，点「仍然使用」才保存', (WidgetTester tester) async {
    final (ConnectionController connection, _) = await start(tester);
    final String label = Hotkey.defaults[HotkeyAction.toggleConnection]!.label;
    expect(find.text(label), findsOneWidget);

    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
    final LogicalKeyboardKey primary = Platform.isMacOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await press(tester, <LogicalKeyboardKey>[primary], LogicalKeyboardKey.keyK);
    expect(find.text('仍然使用'), findsOneWidget);
    expect(
      connection.settings.hotkeys[HotkeyAction.toggleConnection],
      Hotkey.defaults[HotkeyAction.toggleConnection],
    );

    await tester.tap(find.text('仍然使用'));
    await tester.pumpAndSettle();
    final Hotkey saved =
        connection.settings.hotkeys[HotkeyAction.toggleConnection]!;
    expect(saved.key.label, 'K');
    expect(find.text('仍然使用'), findsNothing);
    expect(find.text(saved.label), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(TextButton, '恢复默认'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '恢复默认'));
    await tester.pumpAndSettle();
    expect(connection.settings.hotkeys, Hotkey.defaults);
    expect(find.text(saved.label), findsNothing);
  });
}

class _Settings extends SettingsStore {
  @override
  AppSettings load() =>
      const AppSettings.defaults().copyWith(systemProxyEnabled: false);

  @override
  void save(AppSettings settings) {}
}

class _Platform implements PlatformService {
  final List<Map<HotkeyAction, Hotkey>> registered =
      <Map<HotkeyAction, Hotkey>>[];
  // 设了就模拟门户：每次注册都等测试手动应答
  List<Completer<HotkeyRegistration>>? pending;
  // 模拟用户在系统确认框里点取消：非空的注册一律被拒
  bool declines = false;
  int toggles = 0;

  @override
  Future<HotkeyRegistration> setHotkeys(
    Map<HotkeyAction, Hotkey> hotkeys,
  ) async {
    registered.add(hotkeys);
    if (declines && hotkeys.isNotEmpty) {
      return HotkeyRegistration(failed: hotkeys.keys.toSet(), declined: true);
    }
    final List<Completer<HotkeyRegistration>>? queue = pending;
    if (queue == null) {
      return const HotkeyRegistration();
    }
    final Completer<HotkeyRegistration> reply = Completer<HotkeyRegistration>();
    queue.add(reply);
    return reply.future;
  }

  @override
  Future<void> toggleWindow() async => toggles++;
  @override
  Future<void> setImeEnabled({required bool enabled}) async {}
  @override
  Future<void> setCloseToTray({required bool enabled}) async {}
  @override
  Future<void> setTrayState(TrayState state) async {}
  @override
  String get platformId => Platform.operatingSystem;
  @override
  bool get supportsLaunchAtLogin => false;
  @override
  bool get supportsSystemProxy => false;
  @override
  bool get supportsTray => true;
  @override
  bool get requiresTun => false;
  @override
  Stream<TrayAction> get trayActions => const Stream<TrayAction>.empty();
  @override
  Future<void> restoreSystemProxy() async {}
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Kernel implements KernelController {
  @override
  Stream<KernelStatus> get statusStream => const Stream<KernelStatus>.empty();
  @override
  Stream<String> get kernelLog => const Stream<String>.empty();
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Auth implements AuthController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Announcements implements AnnouncementController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Update implements UpdateController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
