import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart' show ThemeMode;

import '../../core/app_paths.dart';
import '../../core/logger.dart' show LogLevel, LogLevelName;
import '../../domain/config/local_template.dart';
import '../../domain/config/network_bypass.dart';
import '../../domain/platform/hotkey.dart';
import 'json_file_store.dart';

class AppSettings {
  const AppSettings({
    required this.tunEnabled,
    required this.tunStrictRoute,
    required this.systemProxyEnabled,
    required this.mixedPort,
    required this.allowLan,
    required this.ipv6Enabled,
    required this.region,
    required this.logLevel,
    required this.routeMode,
    required this.autoConnect,
    required this.launchAtLogin,
    required this.closeToTray,
    required this.themeMode,
    required this.locale,
    required this.systemProxyBypass,
    required this.tunExcludeAddresses,
    required this.hotkeys,
    required this.hotkeysGlobal,
  });

  const AppSettings.defaults()
    : tunEnabled = false,
      // 默认关：Windows 上 strict-route 靠 WFP 拦 53 并让不支持的网络不可达，会打断回环/IPv6 IPC
      tunStrictRoute = false,
      systemProxyEnabled = true,
      mixedPort = 10203,
      allowLan = false,
      ipv6Enabled = false,
      region = regionChina,
      logLevel = LogLevel.warn,
      routeMode = 'rule',
      autoConnect = false,
      launchAtLogin = false,
      closeToTray = true,
      themeMode = ThemeMode.system,
      locale = '',
      systemProxyBypass = const <String>[],
      tunExcludeAddresses = const <String>[],
      hotkeys = Hotkey.defaults,
      hotkeysGlobal = true;

  final bool tunEnabled;
  final bool tunStrictRoute;
  final bool systemProxyEnabled;
  final int mixedPort;
  final bool allowLan;
  final bool ipv6Enabled;
  final String region;
  final LogLevel logLevel;
  final String routeMode;
  final bool autoConnect;
  final bool launchAtLogin;
  final bool closeToTray;
  final ThemeMode themeMode;
  final String locale;
  final List<String> systemProxyBypass;
  final List<String> tunExcludeAddresses;
  final Map<HotkeyAction, Hotkey> hotkeys;
  final bool hotkeysGlobal;

  AppSettings copyWith({
    bool? tunEnabled,
    bool? tunStrictRoute,
    bool? systemProxyEnabled,
    int? mixedPort,
    bool? allowLan,
    bool? ipv6Enabled,
    String? region,
    LogLevel? logLevel,
    String? routeMode,
    bool? autoConnect,
    bool? launchAtLogin,
    bool? closeToTray,
    ThemeMode? themeMode,
    String? locale,
    List<String>? systemProxyBypass,
    List<String>? tunExcludeAddresses,
    Map<HotkeyAction, Hotkey>? hotkeys,
    bool? hotkeysGlobal,
  }) => AppSettings(
    tunEnabled: tunEnabled ?? this.tunEnabled,
    tunStrictRoute: tunStrictRoute ?? this.tunStrictRoute,
    systemProxyEnabled: systemProxyEnabled ?? this.systemProxyEnabled,
    mixedPort: mixedPort ?? this.mixedPort,
    allowLan: allowLan ?? this.allowLan,
    ipv6Enabled: ipv6Enabled ?? this.ipv6Enabled,
    region: region ?? this.region,
    logLevel: logLevel ?? this.logLevel,
    routeMode: routeMode ?? this.routeMode,
    autoConnect: autoConnect ?? this.autoConnect,
    launchAtLogin: launchAtLogin ?? this.launchAtLogin,
    closeToTray: closeToTray ?? this.closeToTray,
    themeMode: themeMode ?? this.themeMode,
    locale: locale ?? this.locale,
    systemProxyBypass: systemProxyBypass ?? this.systemProxyBypass,
    tunExcludeAddresses: tunExcludeAddresses ?? this.tunExcludeAddresses,
    hotkeys: hotkeys ?? this.hotkeys,
    hotkeysGlobal: hotkeysGlobal ?? this.hotkeysGlobal,
  );

  bool affectsKernel(AppSettings other) =>
      tunEnabled != other.tunEnabled ||
      tunStrictRoute != other.tunStrictRoute ||
      mixedPort != other.mixedPort ||
      allowLan != other.allowLan ||
      ipv6Enabled != other.ipv6Enabled ||
      region != other.region ||
      kernelLogLevel != other.kernelLogLevel ||
      !listEquals(tunExcludeAddresses, other.tunExcludeAddresses);

  // 内核日志固定 info：低于 info（warning/error/silent）看不到规则集下载进度；
  // debug 会让内核在控制面端口挂上不鉴权的 /debug/pprof（安全审计 AUD-21），
  // 该端点无法单独关闭，故一律不把 debug 下发给内核
  String get kernelLogLevel => LogLevel.info.label;

  /// takeover 为假时内核常驻但不接管出口：关掉 TUN，只留控制面与 mixed 口
  LocalTemplateOptions toTemplateOptions({
    required String tunInterfaceName,
    bool tunSetsSystemDns = false,
    bool strictRouteNeedsTunIPv6 = false,
    bool lanNamesViaSystemDns = false,
    required bool takeover,
    required bool supportsSystemProxy,
    List<String> extraTunExcludeAddresses = const <String>[],
  }) => LocalTemplateOptions(
    tunEnabled: takeover && tunEnabled,
    tunStrictRoute: tunStrictRoute,
    mixedPort: mixedPort,
    allowLan: allowLan,
    ipv6Enabled: ipv6Enabled,
    proxyChina: region == regionOverseas,
    logLevel: kernelLogLevel,
    authenticateMixedPort: !supportsSystemProxy && !allowLan,
    routeMode: routeMode,
    tunInterfaceName: tunInterfaceName,
    tunSetsSystemDns: tunSetsSystemDns,
    strictRouteNeedsTunIPv6: strictRouteNeedsTunIPv6,
    lanNamesViaSystemDns: lanNamesViaSystemDns,
    tunExcludeAddresses: appendUnique(
      tunExcludeAddresses,
      extraTunExcludeAddresses,
    ),
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'schema': SettingsStore.schema,
    'tun_enabled': tunEnabled,
    'tun_strict_route': tunStrictRoute,
    'system_proxy_enabled': systemProxyEnabled,
    'mixed_port': mixedPort,
    'allow_lan': allowLan,
    'ipv6_enabled': ipv6Enabled,
    'region': region,
    'log_level': logLevel.label,
    'route_mode': routeMode,
    'auto_connect': autoConnect,
    'launch_at_login': launchAtLogin,
    'close_to_tray': closeToTray,
    'theme_mode': themeMode.name,
    'locale': locale,
    'system_proxy_bypass': systemProxyBypass,
    'tun_exclude_addresses': tunExcludeAddresses,
    'hotkeys': <String, dynamic>{
      for (final MapEntry<HotkeyAction, Hotkey> entry in hotkeys.entries)
        entry.key.id: entry.value.toJson(),
    },
    'hotkeys_global': hotkeysGlobal,
  };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    const AppSettings fallback = AppSettings.defaults();
    return AppSettings(
      tunEnabled: json['tun_enabled'] as bool? ?? fallback.tunEnabled,
      tunStrictRoute:
          json['tun_strict_route'] as bool? ?? fallback.tunStrictRoute,
      systemProxyEnabled:
          json['system_proxy_enabled'] as bool? ?? fallback.systemProxyEnabled,
      mixedPort: (json['mixed_port'] as num?)?.toInt() ?? fallback.mixedPort,
      allowLan: json['allow_lan'] as bool? ?? fallback.allowLan,
      ipv6Enabled: json['ipv6_enabled'] as bool? ?? fallback.ipv6Enabled,
      region: json['region'] == regionOverseas ? regionOverseas : regionChina,
      logLevel: LogLevel.values.firstWhere(
        (LogLevel level) => level.label == json['log_level'],
        orElse: () => fallback.logLevel,
      ),
      routeMode: _routeMode(json['route_mode'], fallback.routeMode),
      autoConnect: json['auto_connect'] as bool? ?? fallback.autoConnect,
      launchAtLogin: json['launch_at_login'] as bool? ?? fallback.launchAtLogin,
      closeToTray: json['close_to_tray'] as bool? ?? fallback.closeToTray,
      themeMode: ThemeMode.values.firstWhere(
        (ThemeMode mode) => mode.name == json['theme_mode'],
        orElse: () => fallback.themeMode,
      ),
      locale: json['locale'] as String? ?? fallback.locale,
      systemProxyBypass:
          (json['system_proxy_bypass'] as List<dynamic>?)?.cast<String>() ??
          fallback.systemProxyBypass,
      tunExcludeAddresses:
          (json['tun_exclude_addresses'] as List<dynamic>?)?.cast<String>() ??
          fallback.tunExcludeAddresses,
      hotkeys: _hotkeys(json['hotkeys']),
      hotkeysGlobal: json['hotkeys_global'] as bool? ?? fallback.hotkeysGlobal,
    );
  }

  // 没有该字段时用预设键位；有则按文件为准，用户清除过的动作不再补回预设。
  // 同一键位只留先出现的动作：手改文件造成的重复交给原生会有一个注册失败
  static Map<HotkeyAction, Hotkey> _hotkeys(Object? raw) {
    final Map<HotkeyAction, Hotkey> hotkeys = <HotkeyAction, Hotkey>{};
    if (raw == null) {
      return Hotkey.defaults;
    }
    if (raw is! Map<String, dynamic>) {
      return hotkeys;
    }
    for (final HotkeyAction action in HotkeyAction.values) {
      final Hotkey? hotkey = Hotkey.fromJson(raw[action.id]);
      if (hotkey != null && !hotkeys.containsValue(hotkey)) {
        hotkeys[action] = hotkey;
      }
    }
    return hotkeys;
  }

  static const String regionChina = 'cn';
  static const String regionOverseas = 'overseas';

  static const Set<String> _routeModes = <String>{'rule', 'global', 'direct'};

  static String _routeMode(Object? raw, String fallback) {
    if (raw is String && _routeModes.contains(raw)) {
      return raw;
    }
    return fallback;
  }
}

class SettingsStore {
  SettingsStore() : _store = JsonFileStore(AppPaths.settings, 'settings');

  static const int schema = 2;

  final JsonFileStore _store;

  bool get hasPersistedSettings => _store.read().isNotEmpty;

  DateTime? get savedAt {
    final File file = _store.file;
    return file.existsSync() ? file.lastModifiedSync() : null;
  }

  AppSettings load() {
    final Map<String, dynamic> data = _store.read();
    if (data.isEmpty) {
      return const AppSettings.defaults();
    }

    final Object? version = data['schema'];
    if (version == schema) {
      return AppSettings.fromJson(data);
    }
    // schema 1 把 tun_strict_route 默认成开，迁移只丢这一键回落新默认
    if (version == 1) {
      return AppSettings.fromJson(data..remove('tun_strict_route'));
    }
    // 无 schema 的预发布文件整份丢弃
    return const AppSettings.defaults();
  }

  void save(AppSettings settings) => _store.write(settings.toJson());
}
