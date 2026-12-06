import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/platform/hotkey.dart';
import '../../domain/platform/platform_service.dart';
import '../../l10n/l10n.dart';
import '../../state/connection_controller.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'app_alert_dialog.dart';
import 'app_scaffold.dart';
import 'switch_tile.dart';

// Linux 的 Wayland 会话里键位由系统弹框确认，没注册上也可能是用户在那里点了取消
String get _failure => Platform.isLinux
    ? L10n.t('注册失败，系统未确认该组合键或它已被其它程序占用')
    : L10n.t('注册失败，该组合键已被系统或其它程序占用');

Future<void> openHotkeys(BuildContext context) =>
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            HotkeysPage(connection: AppScope.of(context).connection),
      ),
    );

class HotkeysPage extends StatelessWidget {
  const HotkeysPage({super.key, required this.connection});

  final ConnectionController connection;

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      appBar: AppBar(title: Text(L10n.t('快捷键'))),
      body: ListenableBuilder(
        listenable: connection,
        builder: (BuildContext context, _) => _list(context),
      ),
    );
  }

  Widget _list(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Map<HotkeyAction, Hotkey> hotkeys = connection.settings.hotkeys;
    final HotkeyRegistration registration = connection.hotkeyRegistration;
    final List<Widget> rows = <Widget>[
      SwitchTile(
        title: L10n.t('全局快捷键'),
        subtitle: L10n.t(
          '开启后客户端在后台或窗口隐藏时也能使用快捷键，其它软件中相同的快捷键将失效；关闭后只在客户端窗口处于前台时生效',
        ),
        value: connection.settings.hotkeysGlobal,
        onChanged: (bool value) => unawaited(
          connection.updateSettings(
            connection.settings.copyWith(hotkeysGlobal: value),
          ),
        ),
      ),
      if (connection.hotkeysDeclined && !connection.settings.hotkeysGlobal)
        ListTile(
          title: Text(
            L10n.t('系统未允许注册全局快捷键，已改为只在客户端窗口处于前台时生效'),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: AppTheme.warning,
            ),
          ),
        ),
      for (final HotkeyAction action in HotkeyAction.values)
        ListTile(
          title: Text(action.label),
          subtitle: registration.failed.contains(action)
              ? Text(_failure, style: TextStyle(color: scheme.error))
              : switch (hotkeys[action]?.conflict) {
                  final String conflict => Text(
                    conflict,
                    style: const TextStyle(color: AppTheme.warning),
                  ),
                  null => null,
                },
          trailing: TextButton(
            onPressed: () => unawaited(_record(context, action)),
            child: Text(
              registration.replaced[action] ??
                  hotkeys[action]?.label ??
                  L10n.t('未设置'),
            ),
          ),
        ),
      ListTile(
        title: Text(L10n.t('恢复默认')),
        subtitle: Text(L10n.t('恢复为预设键位；系统代理与 TUN 模式两项仅在已连接时生效')),
        trailing: TextButton(
          onPressed: mapEquals(hotkeys, Hotkey.defaults)
              ? null
              : () => unawaited(
                  connection.updateSettings(
                    connection.settings.copyWith(hotkeys: Hotkey.defaults),
                  ),
                ),
          child: Text(L10n.t('恢复默认')),
        ),
      ),
    ];

    return ListView(
      padding: AppTheme.pageScrollPadding,
      children: <Widget>[
        Card(
          child: ListTileTheme.merge(
            shape: AppTheme.sectionRowShape,
            child: Column(
              children: <Widget>[
                for (int i = 0; i < rows.length; i++) ...<Widget>[
                  if (i > 0) const Divider(),
                  rows[i],
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  // 输入法开着时字母键会先被它拿去组词，对话框收不到按键
  Future<void> _record(BuildContext context, HotkeyAction action) async {
    final PlatformService platform = AppScope.of(context).platform;
    await platform.setImeEnabled(enabled: false);
    await connection.suspendHotkeys();
    if (context.mounted) {
      await showDialog<void>(
        context: context,
        builder: (_) => _HotkeyDialog(connection: connection, action: action),
      );
    }
    await platform.setImeEnabled(enabled: true);
    await connection.resumeHotkeys();
  }
}

class _HotkeyDialog extends StatefulWidget {
  const _HotkeyDialog({required this.connection, required this.action});

  final ConnectionController connection;
  final HotkeyAction action;

  @override
  State<_HotkeyDialog> createState() => _HotkeyDialogState();
}

class _HotkeyDialogState extends State<_HotkeyDialog> {
  Hotkey? _pressed;
  String? _error;
  String? _conflict;
  bool _busy = false;

  // 不挂在焦点节点上：窗口被别的程序抢走焦点再点回来后焦点不一定落回对话框，按键就收不到了
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      return false;
    }
    if (event is! KeyDownEvent || _busy) {
      return true;
    }
    final HotkeyKey? key = HotkeyKey.of(event.physicalKey);
    if (key == null) {
      return true;
    }
    final HardwareKeyboard keyboard = HardwareKeyboard.instance;
    unawaited(
      _apply(
        Hotkey(
          modifiers:
              (keyboard.isControlPressed ? Hotkey.control : 0) |
              (keyboard.isAltPressed ? Hotkey.alt : 0) |
              (keyboard.isShiftPressed ? Hotkey.shift : 0) |
              (keyboard.isMetaPressed ? Hotkey.meta : 0),
          key: key,
        ),
      ),
    );
    return true;
  }

  // 普遍另有用途的组合先提醒，用户点「仍然使用」才保存
  Future<void> _apply(Hotkey? hotkey, {bool confirmed = false}) async {
    final ConnectionController connection = widget.connection;
    String? error;
    if (hotkey != null) {
      if (!hotkey.isValid) {
        error = L10n.t('须包含 {0}，F1–F12 可单独使用', <Object>[_modifiers]);
      }
      for (final MapEntry<HotkeyAction, Hotkey> entry
          in connection.settings.hotkeys.entries) {
        if (entry.key != widget.action && entry.value == hotkey) {
          error = L10n.t('已分配给「{0}」', <Object>[entry.key.label]);
        }
      }
    }
    final String? conflict = error != null || confirmed
        ? null
        : hotkey?.conflict;
    setState(() {
      _pressed = hotkey;
      _error = error;
      _conflict = conflict;
      _busy = error == null && conflict == null;
    });
    if (!_busy) {
      return;
    }
    final bool registered = await connection.setHotkey(widget.action, hotkey);
    if (!mounted) {
      return;
    }
    if (registered) {
      Navigator.of(context).pop();
      return;
    }
    await connection.suspendHotkeys();
    if (mounted) {
      setState(() {
        _busy = false;
        _error = _failure;
      });
    }
  }

  String get _modifiers => L10n.t(
    '{0}、{1} 或 {2}',
    Platform.isMacOS
        ? <Object>['⌃', '⌥', '⌘']
        : <Object>['Ctrl', 'Alt', Platform.isWindows ? 'Win' : 'Super'],
  );

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Hotkey? current =
        _pressed ?? widget.connection.settings.hotkeys[widget.action];

    return AppAlertDialog(
      title: Text(widget.action.label),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(L10n.t('请直接按下新的组合键，须包含 {0}，F1–F12 可单独使用', <Object>[_modifiers])),
          const SizedBox(height: 12),
          InputDecorator(
            decoration: AppTheme.controlDecoration(),
            child: Text(
              current?.label ?? L10n.t('未设置'),
              textAlign: TextAlign.center,
            ),
          ),
          if (_busy && Platform.isLinux) ...<Widget>[
            const SizedBox(height: 8),
            Text(L10n.t('如果系统弹出确认框，请在其中确认')),
          ],
          if (_error != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
          ],
          if (_conflict != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(_conflict!, style: const TextStyle(color: AppTheme.warning)),
          ],
        ],
      ),
      actions: <Widget>[
        if (_conflict != null)
          TextButton(
            onPressed: () => unawaited(_apply(_pressed, confirmed: true)),
            child: Text(L10n.t('仍然使用')),
          ),
        TextButton(
          onPressed:
              _busy || widget.connection.settings.hotkeys[widget.action] == null
              ? null
              : () => unawaited(_apply(null)),
          child: Text(L10n.t('清除')),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(L10n.t('取消')),
        ),
      ],
    );
  }
}
