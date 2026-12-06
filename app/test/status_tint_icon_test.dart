import 'dart:math' as math;

import 'package:ecycloud_client/domain/platform/platform_service.dart';
import 'package:ecycloud_client/ui/widgets/status_tint_icon.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

TrayState _tray({required bool proxy, required bool tun}) => TrayState(
  connected: true,
  busy: false,
  systemProxyEnabled: proxy,
  tunEnabled: tun,
  routeMode: 'rule',
  modeEnabled: true,
  statusTip: '',
  darkMenu: false,
  labels: const TrayLabels(
    connect: '',
    disconnect: '',
    cancel: '',
    systemProxy: '',
    tun: '',
    rule: '',
    global: '',
    direct: '',
    show: '',
    quit: '',
  ),
);

double _lightness(int r, int g, int b) =>
    (math.max(r, math.max(g, b)) + math.min(r, math.min(g, b))) / 510;

double _hue(int r, int g, int b) {
  final double rf = r / 255, gf = g / 255, bf = b / 255;
  final double high = math.max(rf, math.max(gf, bf));
  final double low = math.min(rf, math.min(gf, bf));
  final double d = high - low;
  double h;
  if (high == rf) {
    h = (gf - bf) / d + (gf < bf ? 6 : 0);
  } else if (high == gf) {
    h = (bf - rf) / d + 2;
  } else {
    h = (rf - gf) / d + 4;
  }
  return h * 60;
}

void main() {
  test('状态色与托盘同口径：TUN 优先，其次系统代理，无托盘不换色', () {
    expect(statusTintOf(null), 0);
    expect(statusTintOf(_tray(proxy: false, tun: false)), 0);
    expect(statusTintOf(_tray(proxy: true, tun: false)), 1);
    expect(statusTintOf(_tray(proxy: false, tun: true)), 2);
    expect(statusTintOf(_tray(proxy: true, tun: true)), 2);
  });

  test('状态色是标准橙与标准绿，各平台一致', () {
    expect(statusTintColor(0), isNull);
    final ({double h, double s, double l}) orange = statusTintColor(1)!;
    final ({double h, double s, double l}) green = statusTintColor(2)!;
    expect(orange.h, closeTo(35.06, 0.1));
    expect(orange.s, closeTo(1, 0.001));
    expect(orange.l, closeTo(0.5, 0.001));
    expect(green.h, closeTo(135.1, 0.2));
  });

  test('主图主色换成标准色，渐变明暗按原图保留', () {
    // 明度正好约为主图中位明度的蓝色，以及渐变两端
    final Uint8List pixels = Uint8List.fromList(<int>[
      16,
      116,
      248,
      255,
      16,
      80,
      216,
      255,
      24,
      176,
      248,
      255,
    ]);
    recolorPremultipliedRgba(pixels, statusTintColor(1)!);
    expect(pixels[0], closeTo(255, 3));
    expect(pixels[1], closeTo(149, 3));
    expect(pixels[2], closeTo(0, 3));
    for (final (int index, List<int> source) in <(int, List<int>)>[
      (4, <int>[16, 80, 216]),
      (8, <int>[24, 176, 248]),
    ]) {
      final double expected =
          _lightness(source[0], source[1], source[2]) + 0.5 - iconBaseLightness;
      expect(
        _lightness(pixels[index], pixels[index + 1], pixels[index + 2]),
        closeTo(expected, 0.01),
      );
      expect(
        _hue(pixels[index], pixels[index + 1], pixels[index + 2]),
        closeTo(35, 2),
      );
    }
  });

  test('白色、透明与非蓝色像素不动', () {
    final Uint8List pixels = Uint8List.fromList(<int>[
      255,
      255,
      255,
      255,
      0,
      0,
      0,
      0,
      220,
      40,
      40,
      255,
    ]);
    recolorPremultipliedRgba(pixels, statusTintColor(2)!);
    expect(pixels, <int>[255, 255, 255, 255, 0, 0, 0, 0, 220, 40, 40, 255]);
  });

  test('半透明边缘按预乘处理，还原后色相正确且透明度不变', () {
    final Uint8List pixels = Uint8List.fromList(<int>[8, 58, 124, 128]);
    recolorPremultipliedRgba(pixels, statusTintColor(2)!);
    expect(pixels[3], 128);
    final int r = (pixels[0] * 255 / 128).round();
    final int g = (pixels[1] * 255 / 128).round();
    final int b = (pixels[2] * 255 / 128).round();
    expect(_hue(r, g, b), closeTo(135, 3));
  });
}
