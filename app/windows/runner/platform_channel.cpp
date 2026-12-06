#include "platform_channel.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <imm.h>
#include <propkey.h>
#include <shellapi.h>
#include <shlobj.h>
#include <uxtheme.h>

#include <algorithm>
#include <cstring>
#include <string>
#include <vector>

#include "resource.h"
#include "utils.h"

// 用 \u 转义而不是直接写汉字：源码字符集依赖构建配置，转义在哪都不会串码。
// 版本号取编译期注入的 ECYCLOUD_DISPLAY_VERSION（见 runner/CMakeLists.txt），
// 与 Dart 侧 AppConfig.appVersion 同源，Pre 通道带前缀。
#define WIDEN_(x) L##x
#define WIDEN(x) WIDEN_(x)
const wchar_t kWindowTitle[] =
    L"ECY Cloud " WIDEN(ECYCLOUD_DISPLAY_VERSION);
const wchar_t kAppUserModelId[] = L"ECYCloud.Client";

namespace {

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_TEXT_COLOR
#define DWMWA_TEXT_COLOR 36
#endif
constexpr DWORD kImmersiveDarkModeLegacy = 19;

constexpr UINT kTrayCallbackMessage = WM_APP + 1;
constexpr UINT kPinnedChangedMessage = WM_APP + 3;  // WM_APP + 2 是显卡重建消息
constexpr UINT_PTR kPinnedTimerId = 0xEC01;
constexpr UINT_PTR kRebindTimerId = 0xEC02;
constexpr UINT kTrayIconId = 1;
constexpr UINT kMenuCommandShow = 40001;
constexpr UINT kMenuCommandExit = 40002;
constexpr UINT kMenuCommandConnect = 40003;
constexpr UINT kMenuCommandDisconnect = 40004;
constexpr UINT kMenuCommandSystemProxy = 40005;
constexpr UINT kMenuCommandTun = 40006;
constexpr UINT kMenuCommandModeRule = 40007;
constexpr UINT kMenuCommandModeGlobal = 40008;
constexpr UINT kMenuCommandModeDirect = 40009;

constexpr const wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr const wchar_t kRunValue[] = L"ECY Cloud";

std::wstring WideFromUtf8(const std::string& text);

bool ReadBool(const flutter::EncodableMap& arguments, const char* key) {
  auto entry = arguments.find(flutter::EncodableValue(key));
  return entry != arguments.end() &&
         std::holds_alternative<bool>(entry->second) &&
         std::get<bool>(entry->second);
}

std::wstring g_label_connect = L"\u8fde\u63a5";
std::wstring g_label_disconnect = L"\u65ad\u5f00\u8fde\u63a5";
std::wstring g_label_cancel = L"\u53d6\u6d88\u8fde\u63a5";
std::wstring g_label_system_proxy = L"\u7cfb\u7edf\u4ee3\u7406";
std::wstring g_label_tun = L"TUN \u6a21\u5f0f";
std::wstring g_label_rule = L"\u89c4\u5219";
std::wstring g_label_global = L"\u5168\u5c40";
std::wstring g_label_direct = L"\u76f4\u8fde";
std::wstring g_label_show = L"\u663e\u793a\u4e3b\u754c\u9762";
std::wstring g_label_quit = L"\u9000\u51fa";

std::string ReadUtf8(const flutter::EncodableMap& arguments,
                     const char* key,
                     const std::string& fallback) {
  auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end() ||
      !std::holds_alternative<std::string>(entry->second)) {
    return fallback;
  }
  const std::string& text = std::get<std::string>(entry->second);
  return text.empty() ? fallback : text;
}

void AppendRadioItem(HMENU menu,
                     UINT id,
                     const std::wstring& label,
                     bool checked,
                     bool enabled) {
  MENUITEMINFOW info = {};
  info.cbSize = sizeof(info);
  info.fMask = MIIM_FTYPE | MIIM_ID | MIIM_STRING | MIIM_STATE;
  info.fType = MFT_STRING | MFT_RADIOCHECK;
  info.wID = id;
  info.dwTypeData = const_cast<LPWSTR>(label.c_str());
  info.cch = static_cast<UINT>(label.size());
  info.fState = (checked ? MFS_CHECKED : 0) | (enabled ? 0 : MFS_GRAYED);
  ::InsertMenuItemW(menu, static_cast<UINT>(::GetMenuItemCount(menu)), TRUE,
                    &info);
}

void RgbToHsl(float r, float g, float b, float* h, float* s, float* l) {
  const float max = std::max({r, g, b});
  const float min = std::min({r, g, b});
  *l = (max + min) / 2.f;
  if (max == min) {
    *h = 0;
    *s = 0;
    return;
  }
  const float d = max - min;
  *s = *l > 0.5f ? d / (2.f - max - min) : d / (max + min);
  if (max == r) {
    *h = (g - b) / d + (g < b ? 6.f : 0);
  } else if (max == g) {
    *h = (b - r) / d + 2.f;
  } else {
    *h = (r - g) / d + 4.f;
  }
  *h *= 60.f;
}

float HueToChannel(float p, float q, float t) {
  if (t < 0) {
    t += 1.f;
  }
  if (t > 1.f) {
    t -= 1.f;
  }
  if (t < 1.f / 6.f) {
    return p + (q - p) * 6.f * t;
  }
  if (t < 0.5f) {
    return q;
  }
  if (t < 2.f / 3.f) {
    return p + (q - p) * (2.f / 3.f - t) * 6.f;
  }
  return p;
}

void HslToRgb(float h, float s, float l, float* r, float* g, float* b) {
  if (s == 0) {
    *r = *g = *b = l;
    return;
  }
  const float q = l < 0.5f ? l * (1.f + s) : l + s - l * s;
  const float p = 2.f * l - q;
  const float hk = h / 360.f;
  *r = HueToChannel(p, q, hk + 1.f / 3.f);
  *g = HueToChannel(p, q, hk);
  *b = HueToChannel(p, q, hk - 1.f / 3.f);
}

// 状态色是标准橙 #FF9500（系统代理）与标准绿 #34C759（TUN），各端一致；明度按主图蓝色的
// 中位明度平移，原图渐变保留，主色正好落在标准色上
constexpr float kIconBaseLightness = 0.516f;

void TintColor(int tint, float* h, float* s, float* l) {
  if (tint == 2) {
    RgbToHsl(0x34 / 255.f, 0xC7 / 255.f, 0x59 / 255.f, h, s, l);
  } else {
    RgbToHsl(1.f, 0x95 / 255.f, 0.f, h, s, l);
  }
}

HICON CreateTintedIcon(HICON source, int tint, int size) {
  if (source == nullptr || size <= 0) {
    return nullptr;
  }
  float th = 0;
  float ts = 0;
  float tl = 0;
  TintColor(tint, &th, &ts, &tl);
  HICON sized = static_cast<HICON>(
      ::CopyImage(source, IMAGE_ICON, size, size, 0));
  if (sized == nullptr) {
    return nullptr;
  }

  ICONINFO info = {};
  if (!::GetIconInfo(sized, &info) || info.hbmColor == nullptr) {
    ::DestroyIcon(sized);
    return nullptr;
  }

  BITMAP bm = {};
  ::GetObject(info.hbmColor, sizeof(bm), &bm);
  const int width = bm.bmWidth;
  const int height = bm.bmHeight;
  if (width <= 0 || height <= 0) {
    ::DeleteObject(info.hbmColor);
    if (info.hbmMask != nullptr) {
      ::DeleteObject(info.hbmMask);
    }
    ::DestroyIcon(sized);
    return nullptr;
  }

  BITMAPINFO bmi = {};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = width;
  bmi.bmiHeader.biHeight = -height;
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  std::vector<UINT32> pixels(static_cast<size_t>(width) * height);
  HDC dc = ::GetDC(nullptr);
  const int copied = ::GetDIBits(dc, info.hbmColor, 0, height, pixels.data(),
                                 &bmi, DIB_RGB_COLORS);
  if (copied != height) {
    ::ReleaseDC(nullptr, dc);
    ::DeleteObject(info.hbmColor);
    if (info.hbmMask != nullptr) {
      ::DeleteObject(info.hbmMask);
    }
    ::DestroyIcon(sized);
    return nullptr;
  }

  for (UINT32& pixel : pixels) {
    const BYTE a = static_cast<BYTE>((pixel >> 24) & 0xFF);
    if (a == 0) {
      continue;
    }
    const float r = static_cast<float>((pixel >> 16) & 0xFF) / 255.f;
    const float g = static_cast<float>((pixel >> 8) & 0xFF) / 255.f;
    const float b = static_cast<float>(pixel & 0xFF) / 255.f;
    float h = 0;
    float s = 0;
    float l = 0;
    RgbToHsl(r, g, b, &h, &s, &l);
    if (s <= 0.12f || h < 170.f || h > 270.f) {
      continue;
    }
    float nr = 0;
    float ng = 0;
    float nb = 0;
    HslToRgb(th, ts, std::clamp(l + tl - kIconBaseLightness, 0.f, 1.f), &nr,
             &ng, &nb);
    pixel = (static_cast<UINT32>(a) << 24) |
            (static_cast<UINT32>(nr * 255.f + 0.5f) << 16) |
            (static_cast<UINT32>(ng * 255.f + 0.5f) << 8) |
            static_cast<UINT32>(nb * 255.f + 0.5f);
  }

  void* bits = nullptr;
  HBITMAP color =
      ::CreateDIBSection(dc, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (color == nullptr || bits == nullptr) {
    ::ReleaseDC(nullptr, dc);
    ::DeleteObject(info.hbmColor);
    if (info.hbmMask != nullptr) {
      ::DeleteObject(info.hbmMask);
    }
    ::DestroyIcon(sized);
    return nullptr;
  }
  std::memcpy(bits, pixels.data(), pixels.size() * sizeof(UINT32));

  HBITMAP mask = ::CreateBitmap(width, height, 1, 1, nullptr);
  ICONINFO out = {};
  out.fIcon = TRUE;
  out.hbmMask = mask;
  out.hbmColor = color;
  HICON result = ::CreateIconIndirect(&out);

  ::DeleteObject(color);
  if (mask != nullptr) {
    ::DeleteObject(mask);
  }
  ::DeleteObject(info.hbmColor);
  if (info.hbmMask != nullptr) {
    ::DeleteObject(info.hbmMask);
  }
  ::ReleaseDC(nullptr, dc);
  ::DestroyIcon(sized);
  return result;
}

std::wstring PinnedIconPath(int tint) {
  wchar_t appdata[MAX_PATH];
  const DWORD n = ::GetEnvironmentVariableW(L"APPDATA", appdata, MAX_PATH);
  if (n == 0 || n >= MAX_PATH) {
    return {};
  }
  return std::wstring(appdata) + L"\\ECYCloud\\taskbar-" +
         (tint == 2 ? L"tun" : L"proxy") + L".ico";
}

// 各尺寸各一帧 32 位位图，任务栏按缩放挑最接近的一帧，不用自己从 256 缩小
bool WriteTintedIco(HICON source, int tint, const std::wstring& path) {
  constexpr int kSizes[] = {16, 24, 32, 48, 256};
  std::vector<std::vector<BYTE>> frames;
  for (const int size : kSizes) {
    // 按尺寸从资源重取原图：把 32 像素的窗口图标直接放大到 256 会糊
    HICON sized = static_cast<HICON>(
        ::CopyImage(source, IMAGE_ICON, size, size, LR_COPYFROMRESOURCE));
    HICON icon = CreateTintedIcon(sized, tint, size);
    if (sized != nullptr) {
      ::DestroyIcon(sized);
    }
    ICONINFO info = {};
    if (icon == nullptr || !::GetIconInfo(icon, &info)) {
      if (icon != nullptr) {
        ::DestroyIcon(icon);
      }
      return false;
    }
    BITMAPINFOHEADER header = {};
    header.biSize = sizeof(header);
    header.biWidth = size;
    header.biHeight = size;
    header.biPlanes = 1;
    header.biBitCount = 32;
    header.biCompression = BI_RGB;
    const size_t pixel_bytes = static_cast<size_t>(size) * size * 4;
    const size_t mask_bytes = static_cast<size_t>((size + 31) / 32 * 4) * size;
    std::vector<BYTE> frame(sizeof(header) + pixel_bytes + mask_bytes, 0);
    HDC dc = ::GetDC(nullptr);
    // 自下而上取像素正合 ICO 帧的行序，AND 掩码全 0 交给 alpha
    const int copied = ::GetDIBits(dc, info.hbmColor, 0, size,
                                   frame.data() + sizeof(header),
                                   reinterpret_cast<BITMAPINFO*>(&header),
                                   DIB_RGB_COLORS);
    ::ReleaseDC(nullptr, dc);
    ::DeleteObject(info.hbmColor);
    if (info.hbmMask != nullptr) {
      ::DeleteObject(info.hbmMask);
    }
    ::DestroyIcon(icon);
    if (copied != size) {
      return false;
    }
    header.biHeight = size * 2;
    std::memcpy(frame.data(), &header, sizeof(header));
    frames.push_back(std::move(frame));
  }

  std::vector<BYTE> data(6 + 16 * frames.size());
  const WORD file_header[3] = {0, 1, static_cast<WORD>(frames.size())};
  std::memcpy(data.data(), file_header, sizeof(file_header));
  for (size_t i = 0; i < frames.size(); ++i) {
    BYTE* entry = data.data() + 6 + 16 * i;
    entry[0] = entry[1] = static_cast<BYTE>(kSizes[i] & 0xFF);
    const WORD planes = 1;
    const WORD bits = 32;
    const DWORD size = static_cast<DWORD>(frames[i].size());
    const DWORD offset = static_cast<DWORD>(data.size());
    std::memcpy(entry + 4, &planes, 2);
    std::memcpy(entry + 6, &bits, 2);
    std::memcpy(entry + 8, &size, 4);
    std::memcpy(entry + 12, &offset, 4);
    data.insert(data.end(), frames[i].begin(), frames[i].end());
  }
  const std::wstring dir = path.substr(0, path.rfind(L'\\'));
  ::CreateDirectoryW(dir.c_str(), nullptr);
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                              CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return false;
  }
  DWORD written = 0;
  const BOOL ok = ::WriteFile(file, data.data(), static_cast<DWORD>(data.size()),
                              &written, nullptr);
  ::CloseHandle(file);
  return ok && written == data.size();
}

std::wstring PinnedShortcutDir() {
  wchar_t appdata[MAX_PATH];
  const DWORD n = ::GetEnvironmentVariableW(L"APPDATA", appdata, MAX_PATH);
  if (n == 0 || n >= MAX_PATH) {
    return {};
  }
  return std::wstring(appdata) +
         L"\\Microsoft\\Internet Explorer\\Quick Launch\\User Pinned\\TaskBar\\";
}

// 老版本客户端或从开始菜单固定的快捷方式不带应用 ID，与设置了应用 ID 的窗口会分成两个按钮
bool EnsureLinkAppId(IShellLinkW* link) {
  IPropertyStore* store = nullptr;
  if (FAILED(link->QueryInterface(IID_PPV_ARGS(&store)))) {
    return false;
  }
  const PROPERTYKEY key = INIT_PKEY_AppUserModel_ID;
  PROPVARIANT value;
  PropVariantInit(&value);
  const bool same = SUCCEEDED(store->GetValue(key, &value)) &&
                    value.vt == VT_LPWSTR &&
                    wcscmp(value.pwszVal, kAppUserModelId) == 0;
  ::PropVariantClear(&value);
  bool written = false;
  if (!same) {
    PROPVARIANT id;
    PropVariantInit(&id);
    id.vt = VT_LPWSTR;
    id.pwszVal = const_cast<wchar_t*>(kAppUserModelId);
    written = SUCCEEDED(store->SetValue(key, id)) && SUCCEEDED(store->Commit());
  }
  store->Release();
  return written;
}

// 固定到任务栏的按钮只画固定快捷方式的图标，不看窗口图标：换色时把指向本程序的固定快捷方式
// 改指同色 .ico，复原时清回默认。任务栏只认全局图标刷新通知，单项更新通知实测最多生效一次
bool UpdatePinnedShortcuts(HICON source, int tint) {
  wchar_t exe[MAX_PATH];
  const std::wstring pins = PinnedShortcutDir();
  if (::GetModuleFileNameW(nullptr, exe, MAX_PATH) == 0 || pins.empty()) {
    return false;
  }
  const std::wstring tinted[] = {PinnedIconPath(1), PinnedIconPath(2)};
  const std::wstring want = tint > 0 ? tinted[tint - 1] : std::wstring();
  WIN32_FIND_DATAW found;
  HANDLE find = ::FindFirstFileW((pins + L"*.lnk").c_str(), &found);
  if (find == INVALID_HANDLE_VALUE) {
    return false;
  }
  bool pinned = false;
  bool written = false;
  bool changed = false;
  do {
    const std::wstring path = pins + found.cFileName;
    IShellLinkW* link = nullptr;
    IPersistFile* file = nullptr;
    if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&link)))) {
      continue;
    }
    wchar_t target[MAX_PATH] = {};
    wchar_t current[MAX_PATH] = {};
    int index = 0;
    if (SUCCEEDED(link->QueryInterface(IID_PPV_ARGS(&file))) &&
        SUCCEEDED(file->Load(path.c_str(), STGM_READWRITE)) &&
        SUCCEEDED(link->GetPath(target, MAX_PATH, nullptr, 0)) &&
        _wcsicmp(target, exe) == 0 &&
        SUCCEEDED(link->GetIconLocation(current, MAX_PATH, &index))) {
      pinned = true;
      const bool ours = _wcsicmp(current, tinted[0].c_str()) == 0 ||
                        _wcsicmp(current, tinted[1].c_str()) == 0;
      bool dirty = EnsureLinkAppId(link);
      if ((tint > 0 || ours) && _wcsicmp(current, want.c_str()) != 0) {
        if (tint > 0 && !written) {
          written = WriteTintedIco(source, tint, want);
        }
        dirty = ((tint == 0 || written) &&
                 SUCCEEDED(link->SetIconLocation(want.c_str(), 0))) ||
                dirty;
      }
      if (dirty && SUCCEEDED(file->Save(path.c_str(), TRUE))) {
        changed = true;
      }
    }
    if (file != nullptr) {
      file->Release();
    }
    link->Release();
  } while (::FindNextFileW(find, &found));
  ::FindClose(find);
  if (changed) {
    ::SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
  }
  return pinned;
}

// 运行中取消固定后，任务栏按钮停在固定快捷方式当时的图标上、不再跟随窗口图标，也固定不回去；
// 隐藏再显示窗口才会重建按钮。实测取消固定后 1 秒内重建会变成空白图标，2 秒起正常；
// ITaskbarList 删掉再加回的按钮会丢掉应用关联
void RebindTaskbarButton(HWND window) {
  if (::IsWindowVisible(window)) {
    ::ShowWindow(window, SW_HIDE);
    ::ShowWindow(window, SW_SHOWNA);
  }
}

std::wstring ReadLabel(const flutter::EncodableMap& arguments,
                       const char* key,
                       const std::wstring& fallback) {
  auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end() ||
      !std::holds_alternative<std::string>(entry->second)) {
    return fallback;
  }
  const std::string& text = std::get<std::string>(entry->second);
  return text.empty() ? fallback : WideFromUtf8(text);
}

// 托盘菜单由 uxtheme 画，不受 Flutter 主题影响。135/136 号导出无头文件：
// 1809 是 AllowDarkModeForApp(BOOL)，1903 起是 SetPreferredAppMode(枚举)
enum PreferredAppMode { kAppModeDefault = 0, kAppModeForceLight = 3, kAppModeForceDark = 2 };

COLORREF ColorRefFromArgb(int argb) {
  const unsigned value = static_cast<unsigned>(argb);
  return RGB((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF);
}

int ReadInt(const flutter::EncodableMap& arguments, const char* key) {
  auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end()) {
    return 0;
  }
  if (std::holds_alternative<int32_t>(entry->second)) {
    return std::get<int32_t>(entry->second);
  }
  if (std::holds_alternative<int64_t>(entry->second)) {
    return static_cast<int>(std::get<int64_t>(entry->second));
  }
  return 0;
}

// 只是不画标题文字与图标，窗口标题不能清空：任务栏、Alt+Tab 与读屏还要用
void HideCaption(HWND window) {
  WTA_OPTIONS options = {WTNCA_NODRAWCAPTION | WTNCA_NODRAWICON,
                         WTNCA_NODRAWCAPTION | WTNCA_NODRAWICON};
  ::SetWindowThemeAttribute(window, WTA_NONCLIENT, &options, sizeof(options));
}

void ApplyTitleBar(HWND window, bool dark, int caption_argb, int text_argb) {
  if (!window) {
    return;
  }
  BOOL enable_dark = dark ? TRUE : FALSE;
  // 1903 起是 20，之前是 19。改完属性 DWM 自己会重画标题栏，
  // 不能再强制重算窗口框：那会连客户区一起重绘，切主题时闪一下
  if (FAILED(DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                   &enable_dark, sizeof(enable_dark)))) {
    DwmSetWindowAttribute(window, kImmersiveDarkModeLegacy, &enable_dark,
                          sizeof(enable_dark));
  }
  // 标题栏底色与文字取客户端主题色，与界面同时换色（Win11 才支持，旧版忽略）
  if (caption_argb != 0) {
    COLORREF caption = ColorRefFromArgb(caption_argb);
    DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &caption,
                          sizeof(caption));
  }
  if (text_argb != 0) {
    COLORREF text = ColorRefFromArgb(text_argb);
    DwmSetWindowAttribute(window, DWMWA_TEXT_COLOR, &text, sizeof(text));
  }
}

void ApplyMenuTheme(bool dark) {
  using SetPreferredAppModeProc = int(WINAPI*)(int);
  using FlushMenuThemesProc = void(WINAPI*)();

  static bool resolved = false;
  static SetPreferredAppModeProc set_mode = nullptr;
  static FlushMenuThemesProc flush = nullptr;
  static bool legacy_bool_arg = false;

  if (!resolved) {
    resolved = true;
    // GetVersionEx 受清单兼容性垫片影响会谎报版本，取 ntdll 的真实版本号；
    // 该导出无头文件声明，只能动态取
    using RtlGetNtVersionNumbersProc = void(WINAPI*)(DWORD*, DWORD*, DWORD*);
    DWORD major = 0, minor = 0, build = 0;
    if (HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll")) {
      if (auto version = reinterpret_cast<RtlGetNtVersionNumbersProc>(
              ::GetProcAddress(ntdll, "RtlGetNtVersionNumbers"))) {
        version(&major, &minor, &build);
        build &= ~0xF0000000;
      }
    }
    if (major >= 10 && build >= 17763) {
      if (HMODULE uxtheme = ::GetModuleHandleW(L"uxtheme.dll")) {
        set_mode = reinterpret_cast<SetPreferredAppModeProc>(
            ::GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
        flush = reinterpret_cast<FlushMenuThemesProc>(
            ::GetProcAddress(uxtheme, MAKEINTRESOURCEA(136)));
        legacy_bool_arg = build < 18362;
      }
    }
  }

  if (set_mode == nullptr) {
    return;
  }

  if (legacy_bool_arg) {
    set_mode(dark ? TRUE : FALSE);
  } else {
    set_mode(dark ? kAppModeForceDark : kAppModeForceLight);
  }
  if (flush != nullptr) {
    flush();
  }
}

// 系统没有「默认等宽字体」这种设置项，只能问设备装了哪些：取系统枚举到的第一个
// 矢量等宽字族。点阵字体（Terminal / Fixedsys）放大后全是锯齿，排除掉
int CALLBACK PickFixedPitch(const LOGFONTW* font,
                            const TEXTMETRICW*,
                            DWORD type,
                            LPARAM param) {
  if ((type & TRUETYPE_FONTTYPE) == 0 ||
      (font->lfPitchAndFamily & 0x03) != FIXED_PITCH ||
      font->lfFaceName[0] == L'@') {  // @ 开头是竖排版本，不是独立字族
    return 1;
  }
  *reinterpret_cast<std::wstring*>(param) = font->lfFaceName;
  return 0;
}

std::wstring SystemFixedPitchFamily() {
  std::wstring face;
  HDC dc = ::GetDC(nullptr);
  if (dc == nullptr) {
    return face;
  }
  LOGFONTW query{};
  query.lfCharSet = DEFAULT_CHARSET;
  ::EnumFontFamiliesExW(dc, &query, PickFixedPitch,
                        reinterpret_cast<LPARAM>(&face), 0);
  ::ReleaseDC(nullptr, dc);
  return face;
}

std::wstring WideFromUtf8(const std::string& text) {
  if (text.empty()) {
    return std::wstring();
  }
  int size = ::MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                   static_cast<int>(text.size()), nullptr, 0);
  std::wstring wide(size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                        wide.data(), size);
  return wide;
}

// 安装包清单要求管理员权限，CreateProcess 会直接失败（ERROR_ELEVATION_REQUIRED），
// 只能由 ShellExecuteEx 弹 UAC；返回 false 即用户拒绝提权
bool RunElevated(const std::wstring& path) {
  SHELLEXECUTEINFOW info = {};
  info.cbSize = sizeof(info);
  info.fMask = SEE_MASK_NOASYNC;
  info.lpVerb = L"runas";
  info.lpFile = path.c_str();
  info.nShow = SW_SHOWNORMAL;
  return ::ShellExecuteExW(&info) != FALSE;
}

std::wstring ExecutablePath() {
  wchar_t buffer[MAX_PATH] = {};
  DWORD length = ::GetModuleFileNameW(nullptr, buffer, MAX_PATH);
  return std::wstring(buffer, length);
}

bool AutostartEnabled() {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_QUERY_VALUE, &key) !=
      ERROR_SUCCESS) {
    return false;
  }
  LSTATUS status = ::RegQueryValueExW(key, kRunValue, nullptr, nullptr, nullptr,
                                      nullptr);
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

bool SetAutostart(bool enabled) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kRunKey, 0, nullptr, 0,
                        KEY_SET_VALUE, nullptr, &key,
                        nullptr) != ERROR_SUCCESS) {
    return false;
  }

  LSTATUS status = ERROR_SUCCESS;
  if (enabled) {
    std::wstring command = L"\"" + ExecutablePath() + L"\"";
    status = ::RegSetValueExW(
        key, kRunValue, 0, REG_SZ,
        reinterpret_cast<const BYTE*>(command.c_str()),
        static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
  } else {
    status = ::RegDeleteValueW(key, kRunValue);
    if (status == ERROR_FILE_NOT_FOUND) {
      status = ERROR_SUCCESS;
    }
  }
  ::RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

}  // namespace

UINT ShowWindowMessageId() {
  static const UINT id = ::RegisterWindowMessageW(L"ECYCloud.ShowWindow");
  return id;
}

namespace {

// Explorer 重启（崩溃恢复、清理图标缓存等）会丢掉所有托盘图标，
// 并向各顶层窗口广播这条消息，收到后必须自行重新添加
UINT TaskbarCreatedMessageId() {
  static const UINT id = ::RegisterWindowMessageW(L"TaskbarCreated");
  return id;
}

// 关窗口只是缩到托盘，安装/卸载程序无法用 WM_CLOSE 让客户端腾出被占用的 exe 与 dll；
// 由它广播这条消息触发与托盘「退出」相同的收尾（摘图标后销毁窗口）
UINT QuitMessageId() {
  static const UINT id = ::RegisterWindowMessageW(L"ECYCloud.Quit");
  return id;
}

}  // namespace

PlatformChannel::PlatformChannel(flutter::BinaryMessenger* messenger,
                                 HWND window,
                                 HWND view)
    : window_(window) {
  HideCaption(window_);
  Attach(messenger, view);
  WatchPinnedShortcuts();
}

PlatformChannel::~PlatformChannel() {
  StopWatchingPinnedShortcuts();
  Detach();
  RemoveTray();
  DestroyTintedIcons();
}

void PlatformChannel::Attach(flutter::BinaryMessenger* messenger, HWND view) {
  view_ = view;
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "ecycloud/platform",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleMethodCall(call, std::move(result));
      });
  if (view_ != nullptr) {
    ::SetWindowSubclass(view_, ViewSubclassProc, 1,
                        reinterpret_cast<DWORD_PTR>(this));
  }
}

void PlatformChannel::Detach() {
  if (view_ != nullptr) {
    ::RemoveWindowSubclass(view_, ViewSubclassProc, 1);
    view_ = nullptr;
  }
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
}

// 换色只在连接状态变化时改固定快捷方式，之后才固定的按钮要等这里补上
void PlatformChannel::WatchPinnedShortcuts() {
  const std::wstring pins = PinnedShortcutDir();
  if (pins.empty()) {
    return;
  }
  pin_change_ = ::FindFirstChangeNotificationW(
      pins.c_str(), FALSE,
      FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE);
  if (pin_change_ == INVALID_HANDLE_VALUE) {
    pin_change_ = nullptr;
    return;
  }
  if (!::RegisterWaitForSingleObject(
          &pin_wait_, pin_change_,
          [](PVOID context, BOOLEAN) {
            auto* self = static_cast<PlatformChannel*>(context);
            ::FindNextChangeNotification(self->pin_change_);
            ::PostMessageW(self->window_, kPinnedChangedMessage, 0, 0);
          },
          this, INFINITE, WT_EXECUTEDEFAULT)) {
    pin_wait_ = nullptr;
  }
}

void PlatformChannel::StopWatchingPinnedShortcuts() {
  if (pin_wait_ != nullptr) {
    ::UnregisterWaitEx(pin_wait_, INVALID_HANDLE_VALUE);
    pin_wait_ = nullptr;
  }
  if (pin_change_ != nullptr) {
    ::FindCloseChangeNotification(pin_change_);
    pin_change_ = nullptr;
  }
}

HICON PlatformChannel::DefaultIcon() {
  if (default_icon_ == nullptr) {
    default_icon_ = ::LoadIconW(::GetModuleHandleW(nullptr),
                                MAKEINTRESOURCEW(IDI_APP_ICON));
  }
  return default_icon_;
}

void PlatformChannel::DestroyTintedIcons() {
  if (small_icon_ != nullptr && small_icon_ != default_icon_) {
    ::DestroyIcon(small_icon_);
  }
  if (big_icon_ != nullptr && big_icon_ != default_icon_ &&
      big_icon_ != small_icon_) {
    ::DestroyIcon(big_icon_);
  }
  small_icon_ = nullptr;
  big_icon_ = nullptr;
  icon_tint_ = -1;
}

void PlatformChannel::EnsureStatusIcons() {
  const int want = tun_ ? 2 : (system_proxy_ ? 1 : 0);
  if (want == icon_tint_ && small_icon_ != nullptr && big_icon_ != nullptr) {
    return;
  }

  DestroyTintedIcons();
  HICON source = DefaultIcon();
  pinned_ = UpdatePinnedShortcuts(source, want);
  if (want == 0) {
    small_icon_ = source;
    big_icon_ = source;
    icon_tint_ = want;
    return;
  }

  small_icon_ =
      CreateTintedIcon(source, want, ::GetSystemMetrics(SM_CXSMICON));
  big_icon_ = CreateTintedIcon(source, want, ::GetSystemMetrics(SM_CXICON));
  if (small_icon_ == nullptr) {
    small_icon_ = source;
  }
  if (big_icon_ == nullptr) {
    big_icon_ = source;
  }
  icon_tint_ = want;
}

std::wstring PlatformChannel::TrayTip() const {
  std::wstring tip = kWindowTitle;
  if (!status_tip_.empty()) {
    tip += L'\n';
    tip += status_tip_;
  }
  return tip;
}

void PlatformChannel::ApplyStatusIcons() {
  EnsureStatusIcons();
  ::SendMessageW(window_, WM_SETICON, ICON_SMALL,
                 reinterpret_cast<LPARAM>(small_icon_));
  ::SendMessageW(window_, WM_SETICON, ICON_BIG,
                 reinterpret_cast<LPARAM>(big_icon_));
  if (!tray_installed_) {
    return;
  }
  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_ICON | NIF_TIP;
  data.hIcon = small_icon_;
  wcsncpy_s(data.szTip, TrayTip().c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

void PlatformChannel::SetImeEnabled(bool enabled) {
  if (view_ == nullptr) {
    return;
  }
  if (!enabled) {
    HIMC himc = ::ImmGetContext(view_);
    if (himc != nullptr) {
      ::ImmNotifyIME(himc, NI_COMPOSITIONSTR, CPS_CANCEL, 0);
      ::ImmReleaseContext(view_, himc);
    }
  }
  ::ImmAssociateContextEx(view_, nullptr, enabled ? IACE_DEFAULT : 0);
}

// Win11 剪贴板历史用 SendInput 合成 Ctrl+V，扫描码为 0。引擎把这类按键映射坏，
// 焦点字段收不到 PasteTextIntent，只能在壳层拦下来交给 Dart 走同一条粘贴动作。
bool PlatformChannel::HandleViewMessage(UINT message,
                                        WPARAM wparam,
                                        LPARAM lparam) {
  if (message != WM_KEYDOWN || wparam != 'V') {
    return false;
  }
  if ((::GetKeyState(VK_CONTROL) & 0x8000) == 0) {
    return false;
  }
  if (((lparam >> 16) & 0xFF) != 0) {
    return false;
  }
  channel_->InvokeMethod("clipboard.paste", nullptr);
  return true;
}

LRESULT CALLBACK PlatformChannel::ViewSubclassProc(HWND hwnd,
                                                   UINT message,
                                                   WPARAM wparam,
                                                   LPARAM lparam,
                                                   UINT_PTR subclass_id,
                                                   DWORD_PTR ref_data) {
  auto* self = reinterpret_cast<PlatformChannel*>(ref_data);
  if (self != nullptr && self->HandleViewMessage(message, wparam, lparam)) {
    return 0;
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

void PlatformChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();

  if (method == "tray.install") {
    // 加不上不算失败：TaskbarCreated 会重试。报错会让 Dart 侧 initialize() 抛出，
    // 连同一个 try 里的 syncPlatformSettings() 一起跳过，整个会话的平台设置不同步
    InstallTray();
    result->Success();
    return;
  }

  if (method == "tray.remove") {
    RemoveTray();
    result->Success();
    return;
  }

  if (method == "tray.closeToTray") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    auto entry = arguments->find(flutter::EncodableValue("enabled"));
    if (entry == arguments->end() ||
        !std::holds_alternative<bool>(entry->second)) {
      result->Error("argument", "缺少 enabled");
      return;
    }
    close_to_tray_ = std::get<bool>(entry->second);
    result->Success();
    return;
  }

  if (method == "tray.state") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    connected_ = ReadBool(*arguments, "connected");
    busy_ = ReadBool(*arguments, "busy");
    system_proxy_ = ReadBool(*arguments, "system_proxy");
    tun_ = ReadBool(*arguments, "tun");
    mode_enabled_ = ReadBool(*arguments, "mode_enabled");
    route_mode_ = ReadUtf8(*arguments, "route_mode", route_mode_);
    status_tip_ = ReadLabel(*arguments, "status_tip", status_tip_);
    g_label_connect = ReadLabel(*arguments, "label_connect", g_label_connect);
    g_label_disconnect =
        ReadLabel(*arguments, "label_disconnect", g_label_disconnect);
    g_label_cancel = ReadLabel(*arguments, "label_cancel", g_label_cancel);
    g_label_system_proxy =
        ReadLabel(*arguments, "label_system_proxy", g_label_system_proxy);
    g_label_tun = ReadLabel(*arguments, "label_tun", g_label_tun);
    g_label_rule = ReadLabel(*arguments, "label_rule", g_label_rule);
    g_label_global = ReadLabel(*arguments, "label_global", g_label_global);
    g_label_direct = ReadLabel(*arguments, "label_direct", g_label_direct);
    g_label_show = ReadLabel(*arguments, "label_show", g_label_show);
    g_label_quit = ReadLabel(*arguments, "label_quit", g_label_quit);
    // 标题栏由 window.setDark 负责，这里只管 Win32 弹出菜单
    ApplyMenuTheme(ReadBool(*arguments, "dark"));
    ApplyStatusIcons();
    result->Success();
    return;
  }

  if (method == "hotkey.set") {
    const auto* hotkeys = std::get_if<flutter::EncodableList>(call.arguments());
    if (hotkeys == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    result->Success(flutter::EncodableValue(SetHotkeys(*hotkeys)));
    return;
  }

  if (method == "window.toggle") {
    ToggleMainWindow();
    result->Success();
    return;
  }

  if (method == "window.setDark") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    ApplyTitleBar(window_, ReadBool(*arguments, "dark"),
                  ReadInt(*arguments, "caption"), ReadInt(*arguments, "text"));
    result->Success();
    return;
  }

  if (method == "ime.setEnabled") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    SetImeEnabled(ReadBool(*arguments, "enabled"));
    result->Success();
    return;
  }

  if (method == "installer.run") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    auto entry = arguments->find(flutter::EncodableValue("path"));
    if (entry == arguments->end() ||
        !std::holds_alternative<std::string>(entry->second)) {
      result->Error("argument", "缺少 path");
      return;
    }
    result->Success(flutter::EncodableValue(
        RunElevated(WideFromUtf8(std::get<std::string>(entry->second)))));
    return;
  }

  // 字体不在客户端写死：界面字体取系统自己的消息框字体（中文系统是雅黑 UI、英文
  // 系统是 Segoe UI，用户在个性化里换过就是换过的那个），与其它 Win32 程序同源；
  // 等宽字体取设备上枚举到的第一个
  if (method == "ui.fonts") {
    NONCLIENTMETRICSW metrics{};
    metrics.cbSize = sizeof(metrics);
    if (!::SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(metrics),
                                 &metrics, 0)) {
      result->Error("ui.fonts", "读取系统界面字体失败");
      return;
    }
    result->Success(flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("ui"),
         flutter::EncodableValue(
             Utf8FromUtf16(metrics.lfMessageFont.lfFaceName))},
        {flutter::EncodableValue("mono"),
         flutter::EncodableValue(
             Utf8FromUtf16(SystemFixedPitchFamily().c_str()))},
    }));
    return;
  }

  if (method == "autostart.get") {
    result->Success(flutter::EncodableValue(AutostartEnabled()));
    return;
  }

  if (method == "autostart.set") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("argument", "缺少参数");
      return;
    }
    auto entry = arguments->find(flutter::EncodableValue("enabled"));
    if (entry == arguments->end() ||
        !std::holds_alternative<bool>(entry->second)) {
      result->Error("argument", "缺少 enabled");
      return;
    }
    if (!SetAutostart(std::get<bool>(entry->second))) {
      result->Error("autostart", "写入开机自启项失败");
      return;
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}

bool PlatformChannel::InstallTray() {
  if (tray_installed_) {
    return true;
  }

  // Shell_NotifyIcon 在通知区未就绪时会堵几秒消息循环；窗口要等第一帧才 Show，先探测再交给 TaskbarCreated
  if (::FindWindowW(L"Shell_TrayWnd", nullptr) == nullptr) {
    return false;
  }

  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  data.uCallbackMessage = kTrayCallbackMessage;
  EnsureStatusIcons();
  data.hIcon = small_icon_;
  wcsncpy_s(data.szTip, TrayTip().c_str(), _TRUNCATE);

  // Windows 10 起主屏 DPI 变化也会广播 TaskbarCreated，此时图标仍在，NIM_ADD 对已存在的图标返回失败
  tray_installed_ = ::Shell_NotifyIconW(NIM_ADD, &data) != FALSE ||
                    ::Shell_NotifyIconW(NIM_MODIFY, &data) != FALSE;
  ::SendMessageW(window_, WM_SETICON, ICON_SMALL,
                 reinterpret_cast<LPARAM>(small_icon_));
  ::SendMessageW(window_, WM_SETICON, ICON_BIG,
                 reinterpret_cast<LPARAM>(big_icon_));
  return tray_installed_;
}

void PlatformChannel::RemoveTray() {
  if (!tray_installed_) {
    return;
  }

  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &data);
  tray_installed_ = false;
  DestroyTintedIcons();
  HICON icon = DefaultIcon();
  pinned_ = UpdatePinnedShortcuts(icon, 0);
  ::SendMessageW(window_, WM_SETICON, ICON_SMALL,
                 reinterpret_cast<LPARAM>(icon));
  ::SendMessageW(window_, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(icon));
}

void PlatformChannel::ShowTrayMenu() {
  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }

  if (busy_) {
    ::AppendMenuW(menu, MF_STRING, kMenuCommandDisconnect,
                  g_label_cancel.c_str());
  } else if (connected_) {
    ::AppendMenuW(menu, MF_STRING, kMenuCommandDisconnect,
                  g_label_disconnect.c_str());
  } else {
    ::AppendMenuW(menu, MF_STRING, kMenuCommandConnect, g_label_connect.c_str());
  }
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  const UINT proxy_state = connected_ ? 0 : MF_GRAYED;
  ::AppendMenuW(menu,
                MF_STRING | proxy_state |
                    (system_proxy_ ? MF_CHECKED : MF_UNCHECKED),
                kMenuCommandSystemProxy, g_label_system_proxy.c_str());
  ::AppendMenuW(menu,
                MF_STRING | proxy_state | (tun_ ? MF_CHECKED : MF_UNCHECKED),
                kMenuCommandTun, g_label_tun.c_str());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  const std::string& mode =
      (route_mode_ == "global" || route_mode_ == "direct") ? route_mode_
                                                          : "rule";
  AppendRadioItem(menu, kMenuCommandModeRule, g_label_rule, mode == "rule",
                  mode_enabled_);
  AppendRadioItem(menu, kMenuCommandModeGlobal, g_label_global,
                  mode == "global", mode_enabled_);
  AppendRadioItem(menu, kMenuCommandModeDirect, g_label_direct,
                  mode == "direct", mode_enabled_);
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuCommandShow, g_label_show.c_str());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuCommandExit, g_label_quit.c_str());

  POINT cursor = {};
  ::GetCursorPos(&cursor);
  // 不置前台会导致菜单在点击别处时不消失
  ::SetForegroundWindow(window_);
  ::TrackPopupMenu(menu, TPM_RIGHTBUTTON, cursor.x, cursor.y, 0, window_,
                   nullptr);
  ::DestroyMenu(menu);
}

void PlatformChannel::QuitApp() {
  RemoveTray();
  ::DestroyWindow(window_);
}

void PlatformChannel::RestoreMainWindow() {
  ::ShowWindow(window_, ::IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(window_);
}

void PlatformChannel::ToggleMainWindow() {
  if (!::IsWindowVisible(window_) || ::IsIconic(window_) ||
      ::GetForegroundWindow() != window_) {
    RestoreMainWindow();
    return;
  }
  ::ShowWindow(window_,
               close_to_tray_ && tray_installed_ ? SW_HIDE : SW_MINIMIZE);
}

flutter::EncodableList PlatformChannel::SetHotkeys(
    const flutter::EncodableList& hotkeys) {
  for (size_t i = 0; i < hotkey_actions_.size(); i++) {
    ::UnregisterHotKey(window_, static_cast<int>(i) + 1);
  }
  hotkey_actions_.clear();

  flutter::EncodableList failed;
  for (const auto& entry : hotkeys) {
    const auto* hotkey = std::get_if<flutter::EncodableMap>(&entry);
    if (hotkey == nullptr) {
      continue;
    }
    const std::string action = ReadUtf8(*hotkey, "action", "");
    const int modifiers = ReadInt(*hotkey, "modifiers");
    // Dart 侧 Hotkey 的修饰键位：1 Ctrl、2 Alt、4 Shift、8 Win
    const UINT flags = MOD_NOREPEAT | ((modifiers & 1) ? MOD_CONTROL : 0) |
                       ((modifiers & 2) ? MOD_ALT : 0) |
                       ((modifiers & 4) ? MOD_SHIFT : 0) |
                       ((modifiers & 8) ? MOD_WIN : 0);
    hotkey_actions_.push_back(action);
    if (!::RegisterHotKey(window_, static_cast<int>(hotkey_actions_.size()),
                          flags, static_cast<UINT>(ReadInt(*hotkey, "code")))) {
      failed.push_back(flutter::EncodableValue(action));
    }
  }
  return failed;
}

void PlatformChannel::EmitTrayAction(const char* action) {
  if (!channel_) {
    return;
  }
  channel_->InvokeMethod(
      "tray.action",
      std::make_unique<flutter::EncodableValue>(std::string(action)));
}

bool PlatformChannel::HandleWindowMessage(UINT message,
                                          WPARAM wparam,
                                          LPARAM lparam,
                                          LRESULT* result) {
  if (message == ShowWindowMessageId()) {
    RestoreMainWindow();
    *result = 0;
    return true;
  }

  if (message == QuitMessageId()) {
    QuitApp();
    *result = 0;
    return true;
  }

  if (message == TaskbarCreatedMessageId()) {
    // 首次因通知区未就绪而跳过时 tray_installed_ 也是 false，必须无条件重试
    tray_installed_ = false;
    InstallTray();
    return false;
  }

  switch (message) {
    case kPinnedChangedMessage:
      ::SetTimer(window_, kPinnedTimerId, 500, nullptr);
      *result = 0;
      return true;

    case WM_TIMER:
      if (wparam == kPinnedTimerId) {
        ::KillTimer(window_, kPinnedTimerId);
        const bool pinned = UpdatePinnedShortcuts(
            DefaultIcon(), icon_tint_ > 0 ? icon_tint_ : 0);
        if (pinned_ && !pinned) {
          ::SetTimer(window_, kRebindTimerId, 3500, nullptr);
        }
        pinned_ = pinned;
      } else if (wparam == kRebindTimerId) {
        ::KillTimer(window_, kRebindTimerId);
        if (!pinned_) {
          RebindTaskbarButton(window_);
        }
      } else {
        return false;
      }
      *result = 0;
      return true;

    case kTrayCallbackMessage:
      if (LOWORD(lparam) == WM_LBUTTONDBLCLK ||
          LOWORD(lparam) == WM_LBUTTONUP) {
        RestoreMainWindow();
      } else if (LOWORD(lparam) == WM_RBUTTONUP) {
        ShowTrayMenu();
      }
      *result = 0;
      return true;

    case WM_COMMAND:
      switch (LOWORD(wparam)) {
        case kMenuCommandShow:
          RestoreMainWindow();
          break;
        case kMenuCommandExit:
          QuitApp();
          break;
        case kMenuCommandConnect:
          EmitTrayAction("connect");
          break;
        case kMenuCommandDisconnect:
          EmitTrayAction("disconnect");
          break;
        case kMenuCommandSystemProxy:
          EmitTrayAction("system_proxy");
          break;
        case kMenuCommandTun:
          EmitTrayAction("tun");
          break;
        case kMenuCommandModeRule:
          EmitTrayAction("mode_rule");
          break;
        case kMenuCommandModeGlobal:
          EmitTrayAction("mode_global");
          break;
        case kMenuCommandModeDirect:
          EmitTrayAction("mode_direct");
          break;
        default:
          return false;
      }
      *result = 0;
      return true;

    case WM_HOTKEY: {
      const size_t index = static_cast<size_t>(wparam) - 1;
      if (index >= hotkey_actions_.size()) {
        return false;
      }
      if (hotkey_actions_[index] == "window") {
        ToggleMainWindow();
      } else {
        EmitTrayAction(hotkey_actions_[index].c_str());
      }
      *result = 0;
      return true;
    }

    case WM_CLOSE:
      // 托盘不可用时不能吞掉关闭，否则窗口再也关不掉
      if (close_to_tray_ && tray_installed_) {
        ::ShowWindow(window_, SW_HIDE);
        *result = 0;
        return true;
      }
      return false;

    default:
      return false;
  }
}
