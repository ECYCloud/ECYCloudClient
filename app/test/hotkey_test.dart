import 'dart:io' show Platform;

import 'package:ecycloud_client/data/store/settings_store.dart';
import 'package:ecycloud_client/domain/platform/hotkey.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final HotkeyKey keyA = HotkeyKey.of(PhysicalKeyboardKey.keyA)!;
  final HotkeyKey keyF5 = HotkeyKey.of(PhysicalKeyboardKey.f5)!;

  test('默认预置 Ctrl+Alt+Shift 键位，全局开关默认开启', () {
    const AppSettings settings = AppSettings.defaults();
    expect(settings.hotkeysGlobal, isTrue);
    expect(settings.hotkeys.keys, HotkeyAction.values);
    expect(
      settings.hotkeys.values.toSet(),
      hasLength(HotkeyAction.values.length),
    );
    for (final Hotkey hotkey in settings.hotkeys.values) {
      expect(hotkey.modifiers, Hotkey.control | Hotkey.alt | Hotkey.shift);
      expect(hotkey.isValid, isTrue);
      // 预设键位的三端键码与按键表一致
      final HotkeyKey key = HotkeyKey.byUsage[hotkey.key.usage]!;
      expect(
        (
          hotkey.key.label,
          hotkey.key.windows,
          hotkey.key.macos,
          hotkey.key.x11,
        ),
        (key.label, key.windows, key.macos, key.x11),
      );
    }
  });

  test('普遍另有用途的组合给出提醒，预设键位不提醒', () {
    final HotkeyKey keyT = HotkeyKey.of(PhysicalKeyboardKey.keyT)!;
    expect(Hotkey(modifiers: 0, key: keyF5).conflict, isNotNull);
    final int primary = Platform.isMacOS ? Hotkey.meta : Hotkey.control;
    expect(Hotkey(modifiers: primary, key: keyA).conflict, isNotNull);
    expect(
      Hotkey(modifiers: primary | Hotkey.shift, key: keyT).conflict,
      isNotNull,
    );
    for (final Hotkey hotkey in Hotkey.defaults.values) {
      expect(hotkey.conflict, isNull);
    }
  });

  test('按键表给出三端各自的键码', () {
    expect((keyA.windows, keyA.macos, keyA.x11), (0x41, 0, 0x61));
    expect((keyF5.windows, keyF5.macos, keyF5.x11), (0x74, 96, 0xffc2));
    final HotkeyKey nine = HotkeyKey.of(PhysicalKeyboardKey.digit9)!;
    expect((nine.windows, nine.macos, nine.x11), (0x39, 25, 0x39));
    expect(HotkeyKey.of(PhysicalKeyboardKey.escape), isNull);
    expect(HotkeyKey.of(PhysicalKeyboardKey.controlLeft), isNull);
  });

  test('字母数字键必须带 Ctrl / Alt / Win，F 键可单独使用', () {
    expect(Hotkey(modifiers: 0, key: keyA).isValid, isFalse);
    expect(Hotkey(modifiers: Hotkey.shift, key: keyA).isValid, isFalse);
    expect(Hotkey(modifiers: Hotkey.control, key: keyA).isValid, isTrue);
    expect(Hotkey(modifiers: 0, key: keyF5).isValid, isTrue);
  });

  test('快捷键落盘后原样读回', () {
    final AppSettings settings = const AppSettings.defaults().copyWith(
      hotkeys: <HotkeyAction, Hotkey>{
        HotkeyAction.toggleConnection: Hotkey(
          modifiers: Hotkey.control | Hotkey.alt,
          key: keyA,
        ),
        HotkeyAction.window: Hotkey(modifiers: 0, key: keyF5),
      },
    );
    final Map<String, dynamic> json = settings.toJson();
    expect(json['hotkeys'], <String, dynamic>{
      'toggle': <String, dynamic>{'modifiers': 3, 'key': 4},
      'window': <String, dynamic>{'modifiers': 0, 'key': 0x3e},
    });
    expect(AppSettings.fromJson(json).hotkeys, settings.hotkeys);
  });

  test('读盘时丢弃无效键位，同一键位只留给先出现的动作', () {
    final AppSettings settings = AppSettings.fromJson(<String, dynamic>{
      'hotkeys': <String, dynamic>{
        'toggle': <String, dynamic>{'modifiers': 1, 'key': 4},
        'tun': <String, dynamic>{'modifiers': 1, 'key': 4},
        'system_proxy': <String, dynamic>{'modifiers': 0, 'key': 4},
        'mode_rule': <String, dynamic>{'modifiers': 1, 'key': 0x29},
        'mode_global': 'ctrl+g',
        'unknown': <String, dynamic>{'modifiers': 1, 'key': 5},
      },
    });
    expect(settings.hotkeys.keys, <HotkeyAction>[
      HotkeyAction.toggleConnection,
    ]);
  });

  test('没有 hotkeys 字段时用预设，清除过的动作不再补回', () {
    expect(AppSettings.fromJson(<String, dynamic>{}).hotkeys, Hotkey.defaults);
    final AppSettings cleared = const AppSettings.defaults().copyWith(
      hotkeys: <HotkeyAction, Hotkey>{
        HotkeyAction.window: Hotkey.defaults[HotkeyAction.window]!,
      },
      hotkeysGlobal: false,
    );
    final AppSettings restored = AppSettings.fromJson(cleared.toJson());
    expect(restored.hotkeys, cleared.hotkeys);
    expect(restored.hotkeysGlobal, isFalse);
  });
}
