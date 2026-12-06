import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import 'platform_service.dart' show TrayAction;

// id 与原生托盘动作同名：除 window 由原生直接显隐窗口外，其余经 tray.action 回到 Dart
enum HotkeyAction {
  toggleConnection('toggle'),
  systemProxy('system_proxy'),
  tun('tun'),
  modeRule('mode_rule'),
  modeGlobal('mode_global'),
  modeDirect('mode_direct'),
  window('window');

  const HotkeyAction(this.id);

  final String id;

  String get label => switch (this) {
    toggleConnection => L10n.t('连接 / 断开连接'),
    systemProxy => L10n.t('开启 / 关闭系统代理'),
    tun => L10n.t('开启 / 关闭 TUN 模式'),
    modeRule => L10n.t('切换到规则模式'),
    modeGlobal => L10n.t('切换到全局模式'),
    modeDirect => L10n.t('切换到直连模式'),
    window => L10n.t('显示 / 隐藏主界面'),
  };

  // window 不经 Dart 的托盘动作，由原生显隐窗口
  TrayAction? get trayAction => switch (this) {
    toggleConnection => TrayAction.toggle,
    systemProxy => TrayAction.toggleSystemProxy,
    tun => TrayAction.toggleTun,
    modeRule => TrayAction.modeRule,
    modeGlobal => TrayAction.modeGlobal,
    modeDirect => TrayAction.modeDirect,
    window => null,
  };

  static HotkeyAction? byId(Object? id) {
    for (final HotkeyAction action in values) {
      if (action.id == id) {
        return action;
      }
    }
    return null;
  }
}

class HotkeyKey {
  const HotkeyKey(this.usage, this.label, this.windows, this.macos, this.x11);

  // USB HID 键盘页用途码，即 PhysicalKeyboardKey.usbHidUsage 的低 16 位
  final int usage;
  final String label;
  final int windows;
  final int macos;
  final int x11;

  bool get isFunction => usage >= 0x3a && usage <= 0x45;

  static const List<int> _macLetters = <int>[
    0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, //
    45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
  ];
  static const List<int> _macDigits = <int>[18, 19, 20, 21, 23, 22, 26, 28, 25];
  static const List<int> _macFunctions = <int>[
    122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, //
  ];

  static final Map<int, HotkeyKey> byUsage = <int, HotkeyKey>{
    for (final HotkeyKey key in <HotkeyKey>[
      for (int i = 0; i < 26; i++)
        HotkeyKey(
          0x04 + i,
          String.fromCharCode(0x41 + i),
          0x41 + i,
          _macLetters[i],
          0x61 + i,
        ),
      for (int i = 0; i < 9; i++)
        HotkeyKey(0x1e + i, '${i + 1}', 0x31 + i, _macDigits[i], 0x31 + i),
      const HotkeyKey(0x27, '0', 0x30, 29, 0x30),
      for (int i = 0; i < 12; i++)
        HotkeyKey(
          0x3a + i,
          'F${i + 1}',
          0x70 + i,
          _macFunctions[i],
          0xffbe + i,
        ),
      const HotkeyKey(0x2c, 'Space', 0x20, 49, 0x20),
      const HotkeyKey(0x2d, '-', 0xbd, 27, 0x2d),
      const HotkeyKey(0x2e, '=', 0xbb, 24, 0x3d),
      const HotkeyKey(0x2f, '[', 0xdb, 33, 0x5b),
      const HotkeyKey(0x30, ']', 0xdd, 30, 0x5d),
      const HotkeyKey(0x31, r'\', 0xdc, 42, 0x5c),
      const HotkeyKey(0x33, ';', 0xba, 41, 0x3b),
      const HotkeyKey(0x34, "'", 0xde, 39, 0x27),
      const HotkeyKey(0x35, '`', 0xc0, 50, 0x60),
      const HotkeyKey(0x36, ',', 0xbc, 43, 0x2c),
      const HotkeyKey(0x37, '.', 0xbe, 47, 0x2e),
      const HotkeyKey(0x38, '/', 0xbf, 44, 0x2f),
      const HotkeyKey(0x4a, 'Home', 0x24, 115, 0xff50),
      const HotkeyKey(0x4b, 'PgUp', 0x21, 116, 0xff55),
      const HotkeyKey(0x4c, 'Delete', 0x2e, 117, 0xffff),
      const HotkeyKey(0x4d, 'End', 0x23, 119, 0xff57),
      const HotkeyKey(0x4e, 'PgDn', 0x22, 121, 0xff56),
      const HotkeyKey(0x4f, '→', 0x27, 124, 0xff53),
      const HotkeyKey(0x50, '←', 0x25, 123, 0xff51),
      const HotkeyKey(0x51, '↓', 0x28, 125, 0xff54),
      const HotkeyKey(0x52, '↑', 0x26, 126, 0xff52),
    ])
      key.usage: key,
  };

  static HotkeyKey? of(PhysicalKeyboardKey key) =>
      key.usbHidUsage >> 16 == 0x07 ? byUsage[key.usbHidUsage & 0xffff] : null;
}

@immutable
class Hotkey {
  const Hotkey({required this.modifiers, required this.key});

  static const int control = 1;
  static const int alt = 2;
  static const int shift = 4;
  static const int meta = 8;

  final int modifiers;
  final HotkeyKey key;

  // 预设：Ctrl+Alt+Shift（macOS 为 ⌃⌥⇧）加字母。不用 R：GNOME 用 Ctrl+Alt+Shift+R 录屏，按键到不了客户端
  static const Map<HotkeyAction, Hotkey> defaults = <HotkeyAction, Hotkey>{
    HotkeyAction.toggleConnection: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x06, 'C', 0x43, 8, 0x63),
    ),
    HotkeyAction.systemProxy: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x13, 'P', 0x50, 35, 0x70),
    ),
    HotkeyAction.tun: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x17, 'T', 0x54, 17, 0x74),
    ),
    HotkeyAction.modeRule: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x09, 'F', 0x46, 3, 0x66),
    ),
    HotkeyAction.modeGlobal: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x0a, 'G', 0x47, 5, 0x67),
    ),
    HotkeyAction.modeDirect: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x07, 'D', 0x44, 2, 0x64),
    ),
    HotkeyAction.window: Hotkey(
      modifiers: control | alt | shift,
      key: HotkeyKey(0x12, 'O', 0x4f, 31, 0x6f),
    ),
  };

  /// 这类组合键普遍另有用途时返回提示；软件窗口内的快捷键不向系统登记，注册时不会报错
  String? get conflict {
    final bool ctrl = modifiers & control != 0;
    final bool option = modifiers & alt != 0;
    final bool command = modifiers & meta != 0;
    if (modifiers == 0) {
      return L10n.t('单独的 F 键在多数软件里有各自功能（如 F5 刷新、F11 全屏），全局生效时会被本客户端截走');
    }
    if (Platform.isMacOS) {
      if (command && !ctrl) {
        return L10n.t('⌘ 组合键是各软件最常用的快捷键（如复制、保存、新建标签页），全局生效时会被本客户端截走');
      }
      if (!ctrl && !command) {
        return L10n.t('⌥ 组合键用于输入特殊字符，全局生效时这些字符将无法输入');
      }
      if (ctrl && !option && !command) {
        return L10n.t('⌃ 组合键用于终端和文本编辑（如 ⌃A、⌃E），全局生效时会被本客户端截走');
      }
      return null;
    }
    if (command) {
      return L10n.t('{0} 组合键多数已被系统占用', <Object>[
        Platform.isWindows ? 'Win' : 'Super',
      ]);
    }
    if (!ctrl) {
      return L10n.t('Alt 组合键用于打开软件菜单（如 Alt+F），全局生效时会被本客户端截走');
    }
    if (!option) {
      return L10n.t('Ctrl 组合键是各软件最常用的快捷键（如复制、保存、新建标签页），全局生效时会被本客户端截走');
    }
    if (!Platform.isWindows && key.isFunction) {
      return L10n.t('Ctrl+Alt+F1–F12 用于切换 Linux 虚拟终端');
    }
    return null;
  }

  // 不带 Ctrl / Alt / Win(⌘) 的字母数字键全局注册后，这个键在任何程序里都打不出字
  bool get isValid => modifiers & (control | alt | meta) != 0 || key.isFunction;

  String get label {
    final bool mac = Platform.isMacOS;
    final List<String> parts = <String>[
      if (modifiers & control != 0) mac ? '⌃' : 'Ctrl',
      if (modifiers & alt != 0) mac ? '⌥' : 'Alt',
      if (modifiers & shift != 0) mac ? '⇧' : 'Shift',
      if (modifiers & meta != 0)
        mac ? '⌘' : (Platform.isWindows ? 'Win' : 'Super'),
      key.label,
    ];
    return parts.join(mac ? '' : '+');
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'modifiers': modifiers,
    'key': key.usage,
  };

  static Hotkey? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      return null;
    }
    final Object? modifiers = json['modifiers'];
    final HotkeyKey? key = HotkeyKey.byUsage[json['key']];
    if (modifiers is! int || key == null) {
      return null;
    }
    final Hotkey hotkey = Hotkey(modifiers: modifiers & 15, key: key);
    return hotkey.isValid ? hotkey : null;
  }

  Map<String, dynamic> toNative(HotkeyAction action) => <String, dynamic>{
    'action': action.id,
    'label': action.label,
    'modifiers': modifiers,
    'code': Platform.isWindows
        ? key.windows
        : (Platform.isMacOS ? key.macos : key.x11),
  };

  @override
  bool operator ==(Object other) =>
      other is Hotkey &&
      other.modifiers == modifiers &&
      other.key.usage == key.usage;

  @override
  int get hashCode => Object.hash(modifiers, key.usage);
}

class HotkeyRegistration {
  const HotkeyRegistration({
    this.failed = const <HotkeyAction>{},
    this.replaced = const <HotkeyAction, String>{},
    this.declined = false,
  });

  // 被系统或其它程序占用、或系统未予确认而没注册上的动作
  final Set<HotkeyAction> failed;

  // Wayland 下键位归系统管：用户在系统的确认框或系统设置里改过时，这里是系统实际使用的键位文字
  final Map<HotkeyAction, String> replaced;

  // Wayland 下用户在系统确认框里点了取消，或桌面没有全局快捷键门户
  final bool declined;
}
