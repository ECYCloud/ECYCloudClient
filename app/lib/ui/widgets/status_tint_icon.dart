import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/platform/platform_service.dart';

// 与原生托盘同口径：TUN 优先，其次系统代理
int statusTintOf(TrayState? tray) {
  if (tray == null) {
    return 0;
  }
  return tray.tunEnabled ? 2 : (tray.systemProxyEnabled ? 1 : 0);
}

// 标准橙 #FF9500（系统代理）与标准绿 #34C759（TUN），与各平台原生托盘一致
({double h, double s, double l})? statusTintColor(int tint) => switch (tint) {
  1 => _hsl(1, 0x95 / 255, 0),
  2 => _hsl(0x34 / 255, 0xC7 / 255, 0x59 / 255),
  _ => null,
};

// 主图蓝色的中位明度：明度按它平移，原图渐变保留，主色正好落在标准色上
const double iconBaseLightness = 0.516;

// 与原生托盘同一套换色；pixels 是预乘透明度的 RGBA
void recolorPremultipliedRgba(
  Uint8List pixels,
  ({double h, double s, double l}) color,
) {
  for (int i = 0; i + 3 < pixels.length; i += 4) {
    final int a = pixels[i + 3];
    if (a == 0) {
      continue;
    }
    final double alpha = a / 255;
    final ({double h, double s, double l}) source = _hsl(
      math.min(pixels[i] / 255 / alpha, 1),
      math.min(pixels[i + 1] / 255 / alpha, 1),
      math.min(pixels[i + 2] / 255 / alpha, 1),
    );
    if (source.s <= 0.12 || source.h < 170 || source.h > 270) {
      continue;
    }
    final (double nr, double ng, double nb) = _hslToRgb(
      color.h,
      color.s,
      (source.l + color.l - iconBaseLightness).clamp(0, 1),
    );
    pixels[i] = (nr * alpha * 255).round();
    pixels[i + 1] = (ng * alpha * 255).round();
    pixels[i + 2] = (nb * alpha * 255).round();
  }
}

({double h, double s, double l}) _hsl(double r, double g, double b) {
  final double high = math.max(r, math.max(g, b));
  final double low = math.min(r, math.min(g, b));
  final double lightness = (high + low) / 2;
  if (high == low) {
    return (h: 0, s: 0, l: lightness);
  }
  final double delta = high - low;
  final double saturation = lightness > 0.5
      ? delta / (2 - high - low)
      : delta / (high + low);
  double hue;
  if (high == r) {
    hue = (g - b) / delta + (g < b ? 6 : 0);
  } else if (high == g) {
    hue = (b - r) / delta + 2;
  } else {
    hue = (r - g) / delta + 4;
  }
  return (h: hue * 60, s: saturation, l: lightness);
}

(double, double, double) _hslToRgb(double h, double s, double l) {
  final double q = l < 0.5 ? l * (1 + s) : l + s - l * s;
  final double p = 2 * l - q;
  double channel(double t) {
    if (t < 0) {
      t += 1;
    }
    if (t > 1) {
      t -= 1;
    }
    if (t < 1 / 6) {
      return p + (q - p) * 6 * t;
    }
    if (t < 0.5) {
      return q;
    }
    if (t < 2 / 3) {
      return p + (q - p) * (2 / 3 - t) * 6;
    }
    return p;
  }

  final double k = h / 360;
  return (channel(k + 1 / 3), channel(k), channel(k - 1 / 3));
}

const String _appIconAsset = 'assets/app_icon.png';
final Map<(int, int), Future<ui.Image>> _tinted =
    <(int, int), Future<ui.Image>>{};

Future<ui.Image> _tintedAppIcon(int tint, int pixels) {
  return _tinted.putIfAbsent((tint, pixels), () async {
    final ByteData data = await rootBundle.load(_appIconAsset);
    final ui.Codec codec = await ui.instantiateImageCodec(
      data.buffer.asUint8List(),
      targetWidth: pixels,
      targetHeight: pixels,
    );
    final ui.Image source = (await codec.getNextFrame()).image;
    final ByteData? raw = await source.toByteData();
    source.dispose();
    codec.dispose();
    final Uint8List rgba = raw!.buffer.asUint8List();
    recolorPremultipliedRgba(rgba, statusTintColor(tint)!);
    final Completer<ui.Image> done = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba,
      pixels,
      pixels,
      ui.PixelFormat.rgba8888,
      done.complete,
    );
    return done.future;
  });
}

class StatusTintIcon extends StatelessWidget {
  const StatusTintIcon({super.key, required this.tint, required this.size});

  final int tint;
  final double size;

  @override
  Widget build(BuildContext context) {
    final Widget original = Image(
      image: const AssetImage(_appIconAsset),
      width: size,
      height: size,
      filterQuality: FilterQuality.medium,
      excludeFromSemantics: true,
    );
    if (statusTintColor(tint) == null) {
      return original;
    }
    final int pixels = (size * MediaQuery.devicePixelRatioOf(context)).ceil();
    return FutureBuilder<ui.Image>(
      future: _tintedAppIcon(tint, pixels),
      builder: (BuildContext context, AsyncSnapshot<ui.Image> snapshot) {
        final ui.Image? image = snapshot.data;
        if (image == null) {
          return original;
        }
        return RawImage(
          image: image,
          width: size,
          height: size,
          filterQuality: FilterQuality.medium,
        );
      },
    );
  }
}
