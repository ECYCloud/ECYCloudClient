// 用 /bin/sh 写的假 gsettings 代替系统命令，Windows 上跑不了
@TestOn('!windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:ecycloud_client/core/app_paths.dart';
import 'package:ecycloud_client/data/store/settings_store.dart';
import 'package:ecycloud_client/platform/linux/linux_platform_service.dart';

const String _fakeGsettings = r'''#!/bin/sh
file="$GSETTINGS_STATE/$2 $3"
case "$1" in
  get)
    [ -f "$file" ] || exit 1
    cat "$file"
    ;;
  set)
    printf '%s' "$4" > "$file"
    echo "$2 $3 $4" >> "$GSETTINGS_STATE/log"
    ;;
esac
''';

const Map<String, String> _original = <String, String>{
  'org.gnome.system.proxy mode': "'none'",
  'org.gnome.system.proxy ignore-hosts': "['localhost', '127.0.0.0/8']",
  'org.gnome.system.proxy.http host': "''",
  'org.gnome.system.proxy.http port': '0',
  'org.gnome.system.proxy.https host': "''",
  'org.gnome.system.proxy.https port': '0',
  'org.gnome.system.proxy.socks host': "''",
  'org.gnome.system.proxy.socks port': '0',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Directory state;
  late Map<String, String> env;
  late List<Process> guards;
  late LinuxPlatformService service;

  LinuxPlatformService create() => LinuxPlatformService(
    run: (String executable, List<String> arguments) =>
        Process.run(executable, arguments, environment: env),
    start:
        (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          final Process process = await Process.start(
            executable,
            arguments,
            mode: mode,
            environment: env,
          );
          guards.add(process);
          return process;
        },
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('ecy-proxy-guard-');
    state = Directory('${dir.path}/state')..createSync();
    final File gsettings = File('${dir.path}/bin/gsettings')
      ..createSync(recursive: true)
      ..writeAsStringSync(_fakeGsettings);
    Process.runSync('chmod', <String>['755', gsettings.path]);
    _original.forEach(
      (String key, String value) =>
          File('${state.path}/$key').writeAsStringSync(value),
    );
    env = <String, String>{
      'PATH': '${gsettings.parent.path}:${Platform.environment['PATH']}',
      'GSETTINGS_STATE': state.path,
    };
    guards = <Process>[];
    service = create();
    if (AppPaths.proxySnapshot.existsSync()) {
      AppPaths.proxySnapshot.deleteSync();
    }
  });

  tearDown(() async {
    for (final Process guard in guards) {
      guard.kill(ProcessSignal.sigkill);
    }
    if (AppPaths.proxySnapshot.existsSync()) {
      AppPaths.proxySnapshot.deleteSync();
    }
    dir.deleteSync(recursive: true);
  });

  String read(String key) => File('${state.path}/$key').readAsStringSync();

  Future<void> exited(Process guard) async {
    final Stopwatch watch = Stopwatch()..start();
    while (Process.runSync('kill', <String>['-0', '${guard.pid}']).exitCode ==
        0) {
      if (watch.elapsed > const Duration(seconds: 10)) {
        fail('守护进程 ${guard.pid} 未退出');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('界面没还原就退出（强杀时 stdin 随进程关闭）：守护按快照还原并删掉快照', () async {
    await service.setSystemProxy(port: 7890, bypass: const <String>[]);
    await service.setSystemProxy(port: 7891, bypass: const <String>[]);
    expect(guards, hasLength(2));
    await exited(guards.first);
    expect(read('org.gnome.system.proxy mode'), "'manual'");
    expect(read('org.gnome.system.proxy.http port'), '7891');

    await guards.last.stdin.close();
    await exited(guards.last);

    _original.forEach(
      (String key, String value) => expect(read(key), value, reason: key),
    );
    expect(AppPaths.proxySnapshot.existsSync(), isFalse);
  });

  test('正常还原后守护直接退出，不再改动系统代理', () async {
    await service.setSystemProxy(port: 7890, bypass: const <String>[]);
    await service.restoreSystemProxy();
    final String log = File('${state.path}/log').readAsStringSync();

    await exited(guards.single);

    expect(File('${state.path}/log').readAsStringSync(), log);
    expect(read('org.gnome.system.proxy mode'), "'none'");
  });

  test('系统代理已被别的程序改掉时守护什么都不做', () async {
    await service.setSystemProxy(port: 7890, bypass: const <String>[]);
    File('${state.path}/org.gnome.system.proxy.http port')
        .writeAsStringSync('8080');
    final String log = File('${state.path}/log').readAsStringSync();

    await guards.single.stdin.close();
    await exited(guards.single);

    expect(File('${state.path}/log').readAsStringSync(), log);
    expect(read('org.gnome.system.proxy.http port'), '8080');
    expect(read('org.gnome.system.proxy mode'), "'manual'");
    expect(AppPaths.proxySnapshot.existsSync(), isTrue);
  });

  test('重开后自检：代理仍是本客户端按设置端口写的，按快照还原', () async {
    await service.setSystemProxy(
      port: SettingsStore().load().mixedPort,
      bypass: const <String>[],
    );
    guards.single.kill(ProcessSignal.sigkill);
    await exited(guards.single);

    expect(await create().restoreLeftoverProxy(), isTrue);

    _original.forEach(
      (String key, String value) => expect(read(key), value, reason: key),
    );
    expect(AppPaths.proxySnapshot.existsSync(), isFalse);
  });

  test('重开后自检：代理已被别的程序改掉时只删快照，不覆盖', () async {
    await service.setSystemProxy(port: 7890, bypass: const <String>[]);
    File('${state.path}/org.gnome.system.proxy.http port')
        .writeAsStringSync('8080');
    await guards.single.stdin.close();
    await exited(guards.single);
    final String log = File('${state.path}/log').readAsStringSync();

    expect(await create().restoreLeftoverProxy(), isFalse);

    expect(File('${state.path}/log').readAsStringSync(), log);
    expect(read('org.gnome.system.proxy.http port'), '8080');
    expect(read('org.gnome.system.proxy mode'), "'manual'");
    expect(AppPaths.proxySnapshot.existsSync(), isFalse);
  });

  group('连接前系统代理已指向本机端口', () {
    late ServerSocket listener;

    setUp(() async {
      listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    });
    tearDown(() => listener.close());

    void configure(String host, int port) {
      File('${state.path}/org.gnome.system.proxy mode')
          .writeAsStringSync("'manual'");
      for (final String scheme in <String>['http', 'https']) {
        File('${state.path}/org.gnome.system.proxy.$scheme host')
            .writeAsStringSync("'$host'");
        File('${state.path}/org.gnome.system.proxy.$scheme port')
            .writeAsStringSync('$port');
      }
    }

    Future<String> modeAfterRoundTrip({
      int own = 7890,
      Future<void> Function()? whileConnected,
    }) async {
      await service.setSystemProxy(port: own, bypass: const <String>[]);
      await whileConnected?.call();
      await service.restoreSystemProxy();
      return read('org.gnome.system.proxy mode');
    }

    test('没有程序监听时断开按关闭还原，地址保留', () async {
      final int port = listener.port;
      await listener.close();
      configure('127.0.0.1', port);
      expect(await modeAfterRoundTrip(), "'none'");
      expect(read('org.gnome.system.proxy.http port'), '$port');
    });

    test('连接期间原代理软件退出，断开按关闭还原', () async {
      configure('127.0.0.1', listener.port);
      expect(
        await modeAfterRoundTrip(whileConnected: () => listener.close()),
        "'none'",
      );
    });

    // 守护靠 /proc/net 判断监听，只有 Linux 有
    test('强杀时守护也不写回已失效的本机代理，仍在监听的照旧', () async {
      Future<String> modeAfterKill({required bool close}) async {
        configure('127.0.0.1', listener.port);
        await create().setSystemProxy(port: 7890, bypass: const <String>[]);
        if (close) {
          await listener.close();
        }
        await guards.last.stdin.close();
        await exited(guards.last);
        expect(AppPaths.proxySnapshot.existsSync(), isFalse);
        return read('org.gnome.system.proxy mode');
      }

      expect(await modeAfterKill(close: false), "'manual'");
      expect(await modeAfterKill(close: true), "'none'");
    }, skip: !Platform.isLinux);

    test('自己残留的端口即使内核仍在监听也按关闭还原', () async {
      configure('127.0.0.1', listener.port);
      expect(await modeAfterRoundTrip(own: listener.port), "'none'");
    });

    test('仍在运行的本机代理与远程代理原样还原', () async {
      configure('127.0.0.1', listener.port);
      expect(await modeAfterRoundTrip(), "'manual'");
      configure('192.0.2.1', 8080);
      expect(await modeAfterRoundTrip(), "'manual'");
      expect(read('org.gnome.system.proxy.http host'), "'192.0.2.1'");
    });
  });
}
