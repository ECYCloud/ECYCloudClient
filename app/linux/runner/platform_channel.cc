#include "platform_channel.h"

#include <algorithm>
#include <cstring>

#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <gdk/gdkwayland.h>
#include <gdk/gdkx.h>
#include <glib-unix.h>
#include <glib/gstdio.h>
#include <libayatana-appindicator/app-indicator.h>
#include <libsecret/secret.h>
#include <utime.h>

namespace {

constexpr const char kChannelName[] = "ecycloud/platform";
constexpr const char kIndicatorId[] = "ecycloud-client";
constexpr const char kIndicatorIcon[] = "com.ecycloud.client";
// 下标与 apply_icons 的状态一致：默认、系统代理、TUN
constexpr const char* kTintAppIds[] = {APPLICATION_ID, APPLICATION_ID ".proxy",
                                       APPLICATION_ID ".tun"};
// 与安装包放进 hicolor 的尺寸一致，少一档 GNOME 就会挑到系统里那档蓝色原图
constexpr int kThemeIconSizes[] = {16, 32, 48, 64, 128, 256};
constexpr const char kTintMarker[] = "X-ECYCloud-Tint";
constexpr const char kActionKey[] = "ecycloud-action";
constexpr const char kPortalName[] = "org.freedesktop.portal.Desktop";
constexpr const char kPortalPath[] = "/org/freedesktop/portal/desktop";
constexpr const char kPortalShortcuts[] = "org.freedesktop.portal.GlobalShortcuts";
// Plasma 5.27 以「应用 ID + 会话 token」登记快捷键组件，非沙盒程序应用 ID 为空，
// token 就是系统设置里显示的组件名；每次换 token 会留下旧组件占着同样的键
constexpr const char kPortalSessionToken[] = "ECYCloud";
constexpr guint kLockMasks[] = {0, LockMask, Mod2Mask, LockMask | Mod2Mask};
constexpr guint kHotkeyMasks = ControlMask | Mod1Mask | ShiftMask | Mod4Mask;

struct Hotkey {
  gchar* action;
  gchar* label;
  guint modifiers;
  guint keysym;
  guint keycode;
};

void free_hotkey(gpointer data) {
  Hotkey* hotkey = static_cast<Hotkey*>(data);
  g_free(hotkey->action);
  g_free(hotkey->label);
  g_free(hotkey);
}

const SecretSchema kRememberedSchema = {
    "com.ecycloud.client.RememberedLogin",
    SECRET_SCHEMA_NONE,
    {
        {"account", SECRET_SCHEMA_ATTRIBUTE_STRING},
        {nullptr, static_cast<SecretSchemaAttributeType>(0)},
    },
};

}  // namespace

struct _PlatformChannel {
  FlMethodChannel* channel;
  FlView* view;
  GtkWindow* window;
  GHashTable* cursors;
  AppIndicator* indicator;
  gboolean close_to_tray;
  gboolean quitting;
  gboolean connected;
  gboolean busy;
  gboolean system_proxy;
  gboolean tun;
  gboolean mode_enabled;
  gchar* route_mode;
  gchar* label_connect;
  gchar* label_disconnect;
  gchar* label_cancel;
  gchar* label_system_proxy;
  gchar* label_tun;
  gchar* label_rule;
  gchar* label_global;
  gchar* label_direct;
  gchar* label_show;
  gchar* label_quit;
  gchar* status_tip;
  GdkPixbuf* default_icon;
  gint icon_tint;
  gboolean tint_entries;
  GdkPixbuf* theme_source;
  GKeyFile* override_entry;
  gboolean cinnamon;
  guint cinnamon_nudge;
  GPtrArray* hotkeys;
  guint32 hotkey_time;
  guint hotkey_keycode;
  GDBusConnection* portal;
  gchar* portal_session;
  guint portal_activated;
  guint portal_serial;
  guint portal_generation;
};

static void update_menu(PlatformChannel* self);
static void apply_icons(PlatformChannel* self);
static void apply_app_id(PlatformChannel* self);
static void apply_override_entry(PlatformChannel* self);
static void apply_theme_icons(PlatformChannel* self);
static void apply_title(PlatformChannel* self);

static const gchar* lookup_string(FlValue* arguments, const gchar* key) {
  if (arguments == nullptr ||
      fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  FlValue* value = fl_value_lookup_string(arguments, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  return fl_value_get_string(value);
}

static gboolean lookup_bool(FlValue* arguments, const gchar* key) {
  if (arguments == nullptr ||
      fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    return FALSE;
  }
  FlValue* value = fl_value_lookup_string(arguments, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
         fl_value_get_bool(value);
}

static FlValue* lookup_value(FlValue* arguments, const gchar* key) {
  if (arguments == nullptr ||
      fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(arguments, key);
}

static gint64 lookup_int(FlValue* arguments, const gchar* key) {
  FlValue* value = lookup_value(arguments, key);
  if (value == nullptr) {
    return 0;
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return fl_value_get_int(value);
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<gint64>(fl_value_get_float(value));
  }
  return 0;
}

static gdouble lookup_double(FlValue* arguments, const gchar* key) {
  FlValue* value = lookup_value(arguments, key);
  if (value == nullptr) {
    return 0;
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(value);
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return static_cast<gdouble>(fl_value_get_int(value));
  }
  return 0;
}

static void free_pixbuf_pixels(guchar* pixels, gpointer) {
  g_free(pixels);
}

static void apply_named_cursor(PlatformChannel* self, const gchar* name) {
  GdkCursor* cursor = static_cast<GdkCursor*>(
      g_hash_table_lookup(self->cursors, name));
  if (cursor == nullptr) {
    return;
  }
  // Flutter 把指针设在 FlView 上，设到 GtkWindow 会被子控件盖掉
  GtkWidget* widget =
      self->view != nullptr ? GTK_WIDGET(self->view) : GTK_WIDGET(self->window);
  GdkWindow* gdk_window = gtk_widget_get_window(widget);
  if (gdk_window != nullptr) {
    gdk_window_set_cursor(gdk_window, cursor);
  }
}

static gboolean create_named_cursor(PlatformChannel* self, FlValue* arguments) {
  const gchar* name = lookup_string(arguments, "name");
  FlValue* buffer = lookup_value(arguments, "buffer");
  const gint width = static_cast<gint>(lookup_int(arguments, "width"));
  const gint height = static_cast<gint>(lookup_int(arguments, "height"));
  if (name == nullptr || buffer == nullptr ||
      fl_value_get_type(buffer) != FL_VALUE_TYPE_UINT8_LIST || width <= 0 ||
      height <= 0) {
    return FALSE;
  }
  const size_t length = fl_value_get_length(buffer);
  const size_t need = static_cast<size_t>(width) * static_cast<size_t>(height) * 4;
  if (length < need) {
    return FALSE;
  }
  guchar* pixels = static_cast<guchar*>(
      g_memdup2(fl_value_get_uint8_list(buffer), need));
  GdkPixbuf* pixbuf = gdk_pixbuf_new_from_data(
      pixels, GDK_COLORSPACE_RGB, TRUE, 8, width, height, width * 4,
      free_pixbuf_pixels, nullptr);
  if (pixbuf == nullptr) {
    g_free(pixels);
    return FALSE;
  }
  GdkDisplay* display = gtk_widget_get_display(
      self->view != nullptr ? GTK_WIDGET(self->view) : GTK_WIDGET(self->window));
  gint hot_x = static_cast<gint>(lookup_double(arguments, "hotX"));
  gint hot_y = static_cast<gint>(lookup_double(arguments, "hotY"));
  if (hot_x < 0) {
    hot_x = 0;
  } else if (hot_x > width - 1) {
    hot_x = width - 1;
  }
  if (hot_y < 0) {
    hot_y = 0;
  } else if (hot_y > height - 1) {
    hot_y = height - 1;
  }
  GdkCursor* cursor = gdk_cursor_new_from_pixbuf(display, pixbuf, hot_x, hot_y);
  g_object_unref(pixbuf);
  if (cursor == nullptr) {
    return FALSE;
  }
  g_hash_table_insert(self->cursors, g_strdup(name), cursor);
  return TRUE;
}

static void restore_main_window(PlatformChannel* self) {
  gtk_widget_show(GTK_WIDGET(self->window));
  gtk_window_present(self->window);
}

static void remove_tray(PlatformChannel* self) {
  if (self->indicator == nullptr) {
    return;
  }
  app_indicator_set_status(self->indicator, APP_INDICATOR_STATUS_PASSIVE);
  g_clear_object(&self->indicator);
  if (self->default_icon != nullptr) {
    gtk_window_set_icon(self->window, self->default_icon);
  }
  self->icon_tint = -1;
  apply_app_id(self);
  apply_override_entry(self);
  apply_theme_icons(self);
}

// 直接销毁窗口会让进程当场结束，Dart 来不及断开连接并还原 gsettings 里的系统代理；
// 走窗口关闭请求，引擎会先问 Dart（didRequestAppExit）再退出
static void request_quit(PlatformChannel* self) {
  self->quitting = TRUE;
  remove_tray(self);
  if (self->cinnamon_nudge == 0) {
    gtk_window_close(self->window);
    return;
  }
  // 隐藏到托盘时 Cinnamon 没有窗口可取图标，以最小化状态映射回来，由 nudge_cinnamon 关窗。
  // X11 可在映射前设好最小化，Wayland 只能最小化已映射的窗口
  if (!gtk_widget_get_visible(GTK_WIDGET(self->window))) {
    const gboolean wayland =
        GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(GTK_WIDGET(self->window)));
    if (!wayland) {
      gtk_window_iconify(self->window);
    }
    gtk_widget_show(GTK_WIDGET(self->window));
    if (wayland) {
      gtk_window_iconify(self->window);
    }
  }
}

static gboolean on_terminate_signal(gpointer user_data) {
  request_quit(static_cast<PlatformChannel*>(user_data));
  return G_SOURCE_REMOVE;
}

static void on_menu_item_activate(GtkMenuItem* item, gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  const gchar* action = static_cast<const gchar*>(
      g_object_get_data(G_OBJECT(item), kActionKey));
  if (action == nullptr) {
    return;
  }
  if (g_strcmp0(action, "show") == 0) {
    restore_main_window(self);
    return;
  }
  if (g_strcmp0(action, "quit") == 0) {
    request_quit(self);
    return;
  }

  g_autoptr(FlValue) arguments = fl_value_new_string(action);
  fl_method_channel_invoke_method(self->channel, "tray.action", arguments,
                                  nullptr, nullptr, nullptr);
}

// 选中状态写在文字后面，不用勾选 / 单选菜单项：GNOME 的托盘扩展只给选中的那项
// 留出标记位，未选中的不留，同组文字会左右错开
static void append_item(PlatformChannel* self, GtkMenuShell* menu,
                        const gchar* label, const gchar* action,
                        gboolean checked = FALSE, gboolean enabled = TRUE) {
  g_autofree gchar* marked = checked ? g_strdup_printf("%s  ✓", label) : nullptr;
  GtkWidget* item = gtk_menu_item_new_with_label(checked ? marked : label);
  gtk_widget_set_sensitive(item, enabled);
  g_object_set_data_full(G_OBJECT(item), kActionKey, g_strdup(action), g_free);
  g_signal_connect(item, "activate", G_CALLBACK(on_menu_item_activate), self);
  gtk_menu_shell_append(menu, item);
}

static GtkWidget* build_menu(PlatformChannel* self) {
  GtkWidget* menu = gtk_menu_new();
  GtkMenuShell* shell = GTK_MENU_SHELL(menu);

  if (self->busy) {
    append_item(self, shell,
                self->label_cancel != nullptr ? self->label_cancel : "取消连接",
                "disconnect");
  } else if (self->connected) {
    append_item(
        self, shell,
        self->label_disconnect != nullptr ? self->label_disconnect : "断开连接",
        "disconnect");
  } else {
    append_item(self, shell,
                self->label_connect != nullptr ? self->label_connect : "连接",
                "connect");
  }
  gtk_menu_shell_append(shell, gtk_separator_menu_item_new());

  append_item(
      self, shell,
      self->label_system_proxy != nullptr ? self->label_system_proxy : "系统代理",
      "system_proxy", self->system_proxy, self->connected);
  append_item(self, shell,
              self->label_tun != nullptr ? self->label_tun : "TUN 模式", "tun",
              self->tun, self->connected);

  gtk_menu_shell_append(shell, gtk_separator_menu_item_new());
  const gchar* mode = self->route_mode != nullptr ? self->route_mode : "rule";
  const gboolean mode_global = g_strcmp0(mode, "global") == 0;
  const gboolean mode_direct = g_strcmp0(mode, "direct") == 0;
  append_item(self, shell,
              self->label_rule != nullptr ? self->label_rule : "规则",
              "mode_rule", !mode_global && !mode_direct, self->mode_enabled);
  append_item(self, shell,
              self->label_global != nullptr ? self->label_global : "全局",
              "mode_global", mode_global, self->mode_enabled);
  append_item(self, shell,
              self->label_direct != nullptr ? self->label_direct : "直连",
              "mode_direct", mode_direct, self->mode_enabled);

  gtk_menu_shell_append(shell, gtk_separator_menu_item_new());
  append_item(self, shell,
              self->label_show != nullptr ? self->label_show : "显示主界面",
              "show");
  gtk_menu_shell_append(shell, gtk_separator_menu_item_new());
  append_item(self, shell,
              self->label_quit != nullptr ? self->label_quit : "退出", "quit");

  gtk_widget_show_all(menu);
  return menu;
}

static void rgb_to_hsl(float r, float g, float b, float* h, float* s,
                       float* l) {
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

static float hue_to_channel(float p, float q, float t) {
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

static void hsl_to_rgb(float h, float s, float l, float* r, float* g,
                       float* b) {
  if (s == 0) {
    *r = *g = *b = l;
    return;
  }
  const float q = l < 0.5f ? l * (1.f + s) : l + s - l * s;
  const float p = 2.f * l - q;
  const float hk = h / 360.f;
  *r = hue_to_channel(p, q, hk + 1.f / 3.f);
  *g = hue_to_channel(p, q, hk);
  *b = hue_to_channel(p, q, hk - 1.f / 3.f);
}

// 状态色是标准橙 #FF9500（系统代理）与标准绿 #34C759（TUN），各端一致；明度按主图蓝色的
// 中位明度平移，原图渐变保留，主色正好落在标准色上
constexpr float kIconBaseLightness = 0.516f;

static void tint_color(int want, float* h, float* s, float* l) {
  if (want == 2) {
    rgb_to_hsl(0x34 / 255.f, 0xC7 / 255.f, 0x59 / 255.f, h, s, l);
  } else {
    rgb_to_hsl(1.f, 0x95 / 255.f, 0.f, h, s, l);
  }
}

static void hue_shift_pixbuf(GdkPixbuf* buf, int want) {
  if (buf == nullptr || !gdk_pixbuf_get_has_alpha(buf) ||
      gdk_pixbuf_get_colorspace(buf) != GDK_COLORSPACE_RGB ||
      gdk_pixbuf_get_n_channels(buf) != 4) {
    return;
  }
  float th = 0;
  float ts = 0;
  float tl = 0;
  tint_color(want, &th, &ts, &tl);
  const int width = gdk_pixbuf_get_width(buf);
  const int height = gdk_pixbuf_get_height(buf);
  const int stride = gdk_pixbuf_get_rowstride(buf);
  guchar* pixels = gdk_pixbuf_get_pixels(buf);
  for (int y = 0; y < height; ++y) {
    guchar* row = pixels + y * stride;
    for (int x = 0; x < width; ++x) {
      guchar* p = row + x * 4;
      if (p[3] == 0) {
        continue;
      }
      float r = p[0] / 255.f;
      float g = p[1] / 255.f;
      float b = p[2] / 255.f;
      float h = 0;
      float s = 0;
      float l = 0;
      rgb_to_hsl(r, g, b, &h, &s, &l);
      if (s <= 0.12f || h < 170.f || h > 270.f) {
        continue;
      }
      float nr = 0;
      float ng = 0;
      float nb = 0;
      hsl_to_rgb(th, ts,
                 std::min(std::max(l + tl - kIconBaseLightness, 0.f), 1.f),
                 &nr, &ng, &nb);
      p[0] = static_cast<guchar>(nr * 255.f + 0.5f);
      p[1] = static_cast<guchar>(ng * 255.f + 0.5f);
      p[2] = static_cast<guchar>(nb * 255.f + 0.5f);
    }
  }
}

static GdkPixbuf* load_source_icon(PlatformChannel* self) {
  if (self->default_icon != nullptr) {
    return self->default_icon;
  }
  GdkPixbuf* icon = gtk_window_get_icon(self->window);
  if (icon != nullptr) {
    self->default_icon = GDK_PIXBUF(g_object_ref(icon));
    return self->default_icon;
  }
  GError* error = nullptr;
  icon = gtk_icon_theme_load_icon(gtk_icon_theme_get_default(), kIndicatorIcon,
                                  48, static_cast<GtkIconLookupFlags>(0),
                                  &error);
  if (error != nullptr) {
    g_error_free(error);
  }
  self->default_icon = icon;
  return self->default_icon;
}

static gboolean write_if_changed(const gchar* path, const gchar* data,
                                 gsize length) {
  g_autofree gchar* current = nullptr;
  gsize current_length = 0;
  if (g_file_get_contents(path, &current, &current_length, nullptr) &&
      current_length == length && memcmp(current, data, length) == 0) {
    return TRUE;
  }
  return g_file_set_contents(path, data, static_cast<gssize>(length), nullptr);
}

static gchar* theme_icon_path(int size) {
  g_autofree gchar* dir = g_strdup_printf("%dx%d", size, size);
  g_autofree gchar* name = g_strconcat(kIndicatorIcon, ".png", nullptr);
  return g_build_filename(g_get_user_data_dir(), "icons", "hicolor", dir, "apps",
                          name, nullptr);
}

// GNOME Shell 只在应用缓存刷新时重扫图标主题，缓存在应用目录变化 5 秒后才刷新：
// 图标写完先改主题目录的时间（重扫按它判断），再在用户应用目录建删一个文件
static void refresh_gnome_icons() {
  g_autofree gchar* theme =
      g_build_filename(g_get_user_data_dir(), "icons", "hicolor", nullptr);
  g_utime(theme, nullptr);
  g_autofree gchar* marker = g_build_filename(
      g_get_user_data_dir(), "applications", APPLICATION_ID ".refresh.desktop",
      nullptr);
  g_autofree gchar* entries = g_path_get_dirname(marker);
  g_mkdir_with_parents(entries, 0755);
  if (g_file_set_contents(marker, "", 0, nullptr)) {
    g_unlink(marker);
  }
}

// 换色时写用户图标主题里的同名图标，复原时删掉，退回系统里的原图
static void apply_theme_icons(PlatformChannel* self) {
  if (self->theme_source == nullptr) {
    return;
  }
  const int want = self->icon_tint > 0 ? self->icon_tint : 0;
  gboolean changed = want > 0;
  for (const int size : kThemeIconSizes) {
    g_autofree gchar* path = theme_icon_path(size);
    if (want == 0) {
      changed = g_unlink(path) == 0 || changed;
      continue;
    }
    g_autoptr(GdkPixbuf) icon = gdk_pixbuf_scale_simple(
        self->theme_source, size, size, GDK_INTERP_HYPER);
    if (icon == nullptr) {
      return;
    }
    hue_shift_pixbuf(icon, want);
    g_autofree gchar* dir = g_path_get_dirname(path);
    g_mkdir_with_parents(dir, 0755);
    gdk_pixbuf_save(icon, path, "png", nullptr, nullptr);
  }
  if (changed) {
    refresh_gnome_icons();
  }
}

static gchar* tint_png_path(int want) {
  g_autofree gchar* name = g_strconcat(kTintAppIds[want], ".png", nullptr);
  return g_build_filename(g_get_user_data_dir(), "icons", "hicolor", "256x256",
                          "apps", name, nullptr);
}

static gchar* override_entry_path() {
  g_autofree gchar* name = g_strconcat(kTintAppIds[0], ".desktop", nullptr);
  return g_build_filename(g_get_user_data_dir(), "applications", name, nullptr);
}

// Plasma 只在 sycoca 数据库重建后才重读条目，用户目录里的条目变了不会自动重建。
// 数据库换掉后若 Plasma 先查询过一次，KSycoca 会静默重开而不发 databaseChanged，
// 任务栏就不刷新：隔 2 秒再完整重建一次补发。Plasma 5 的 Wayland 任务列表不听
// databaseChanged，只在 taskmanagerrulesrc 变化时重取，最后再碰一下这个文件。
// 放在独立进程里，退出时也能跑完
static void rebuild_kde_sycoca() {
  gchar* argv[] = {
      const_cast<gchar*>("sh"), const_cast<gchar*>("-c"),
      const_cast<gchar*>("for t in kbuildsycoca6 kbuildsycoca5; do"
                         " command -v $t >/dev/null || continue;"
                         " $t; sleep 2; $t --noincremental; break; done;"
                         " f=${XDG_CONFIG_HOME:-$HOME/.config}/taskmanagerrulesrc;"
                         " if [ -e \"$f\" ]; then touch \"$f\";"
                         " else : > \"$f\"; sleep 1; rm -f \"$f\"; fi"),
      nullptr};
  g_spawn_async(nullptr, argv, nullptr,
                static_cast<GSpawnFlags>(G_SPAWN_SEARCH_PATH |
                                         G_SPAWN_STDOUT_TO_DEV_NULL |
                                         G_SPAWN_STDERR_TO_DEV_NULL),
                nullptr, nullptr, nullptr, nullptr);
}

// Cinnamon 任务栏只在窗口图标或应用 ID 变化时重取应用图标，不跟条目变化；最后一个窗口
// 消失后固定项停在最后取到的图标上。它在条目变化 100 毫秒后才重载，切色时那次窗口图标
// 变化赶不上，重载完再碰一次；退出时关窗也要等到这一次之后
static gboolean nudge_cinnamon(gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  self->cinnamon_nudge = 0;
  GdkWindow* window = gtk_widget_get_window(GTK_WIDGET(self->window));
  if (window != nullptr && GDK_IS_WAYLAND_WINDOW(window)) {
    gdk_wayland_window_set_application_id(window, kTintAppIds[0]);
  } else if (GdkPixbuf* icon = gtk_window_get_icon(self->window)) {
    g_object_ref(icon);
    gtk_window_set_icon(self->window, icon);
    g_object_unref(icon);
  }
  if (self->quitting) {
    gtk_window_close(self->window);
  }
  return G_SOURCE_REMOVE;
}

static void override_entry_changed(PlatformChannel* self) {
  if (!self->cinnamon) {
    rebuild_kde_sycoca();
    return;
  }
  g_clear_handle_id(&self->cinnamon_nudge, g_source_remove);
  self->cinnamon_nudge = g_timeout_add(1500, nudge_cinnamon, self);
}

// Wayland 下任务栏按窗口的应用 ID 找 .desktop 取图标，不读窗口图标：各状态色各备一份
// 隐藏条目，切状态时换应用 ID。条目要在切换前就让桌面读到，所以在装托盘时写好、退出不删。
// GNOME 不走这条：它只显示 should_show 的收藏项，NoDisplay 的同色条目顶替不了固定项，
// 改为在用户图标主题里放同名换色图标，窗口仍用原应用 ID，固定与否、窗口是否显示都跟着变。
// KDE 也不走：Plasma 6.8 先拿窗口的程序名比 StartupWMClass，窗口总归到基础条目，
// 改为变色时在用户目录放一份只换了 Icon 的同名条目；Cinnamon 同样按条目取图标。
// 这三家在 X11 下也按条目而不是窗口图标显示，其它 X11 任务栏读窗口图标，无需条目
static void prepare_tint_entries(PlatformChannel* self) {
  const gchar* desktop = g_getenv("XDG_CURRENT_DESKTOP");
  if (desktop != nullptr && strstr(desktop, "GNOME") != nullptr) {
    // 先清掉异常退出留下的换色图标，否则下面读到的原图就是上次的颜色
    gboolean stale = FALSE;
    for (const int size : kThemeIconSizes) {
      g_autofree gchar* path = theme_icon_path(size);
      stale = g_unlink(path) == 0 || stale;
    }
    if (stale) {
      refresh_gnome_icons();
      gtk_icon_theme_rescan_if_needed(gtk_icon_theme_get_default());
    }
    self->theme_source = gtk_icon_theme_load_icon(
        gtk_icon_theme_get_default(), kIndicatorIcon, 256,
        GTK_ICON_LOOKUP_FORCE_SIZE, nullptr);
    return;
  }
  const gboolean kde = desktop != nullptr && strstr(desktop, "KDE") != nullptr;
  self->cinnamon = desktop != nullptr && strstr(desktop, "Cinnamon") != nullptr;
  const gboolean override = kde || self->cinnamon;
  if (!override &&
      !GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(GTK_WIDGET(self->window)))) {
    return;
  }
  if (override) {
    // 清掉异常退出留下的同名条目；没有标记的是用户自己的条目，不动它
    g_autofree gchar* path = override_entry_path();
    g_autoptr(GKeyFile) current = g_key_file_new();
    if (g_key_file_load_from_file(current, path, G_KEY_FILE_NONE, nullptr)) {
      if (!g_key_file_has_key(current, G_KEY_FILE_DESKTOP_GROUP, kTintMarker,
                              nullptr)) {
        return;
      }
      g_unlink(path);
      override_entry_changed(self);
    }
  }
  g_autoptr(GKeyFile) base = g_key_file_new();
  g_autofree gchar* base_file =
      g_strconcat("applications/", kTintAppIds[0], ".desktop", nullptr);
  if (!g_key_file_load_from_data_dirs(
          base, base_file, nullptr,
          static_cast<GKeyFileFlags>(G_KEY_FILE_KEEP_COMMENTS |
                                     G_KEY_FILE_KEEP_TRANSLATIONS),
          nullptr)) {
    return;
  }
  g_autofree gchar* name = g_key_file_get_locale_string(
      base, G_KEY_FILE_DESKTOP_GROUP, G_KEY_FILE_DESKTOP_KEY_NAME, nullptr,
      nullptr);
  g_autofree gchar* exec = g_key_file_get_string(
      base, G_KEY_FILE_DESKTOP_GROUP, G_KEY_FILE_DESKTOP_KEY_EXEC, nullptr);
  g_autoptr(GdkPixbuf) source = gtk_icon_theme_load_icon(
      gtk_icon_theme_get_default(), kIndicatorIcon, 256,
      GTK_ICON_LOOKUP_FORCE_SIZE, nullptr);
  if (name == nullptr || exec == nullptr || source == nullptr) {
    return;
  }
  g_autofree gchar* first_png = tint_png_path(1);
  g_autofree gchar* icon_dir = g_path_get_dirname(first_png);
  g_autofree gchar* entry_dir =
      g_build_filename(g_get_user_data_dir(), "applications", nullptr);
  g_mkdir_with_parents(icon_dir, 0755);
  g_mkdir_with_parents(entry_dir, 0755);
  for (int want = 1; want <= 2; ++want) {
    g_autoptr(GdkPixbuf) icon = gdk_pixbuf_copy(source);
    if (icon == nullptr) {
      return;
    }
    hue_shift_pixbuf(icon, want);
    g_autofree gchar* png_data = nullptr;
    gsize png_length = 0;
    g_autofree gchar* png = tint_png_path(want);
    if (!gdk_pixbuf_save_to_buffer(icon, &png_data, &png_length, "png", nullptr,
                                   nullptr) ||
        !write_if_changed(png, png_data, png_length)) {
      return;
    }
    if (override) {
      continue;
    }
    g_autoptr(GKeyFile) entry = g_key_file_new();
    g_key_file_set_string(entry, G_KEY_FILE_DESKTOP_GROUP,
                          G_KEY_FILE_DESKTOP_KEY_TYPE,
                          G_KEY_FILE_DESKTOP_TYPE_APPLICATION);
    g_key_file_set_string(entry, G_KEY_FILE_DESKTOP_GROUP,
                          G_KEY_FILE_DESKTOP_KEY_NAME, name);
    g_key_file_set_string(entry, G_KEY_FILE_DESKTOP_GROUP,
                          G_KEY_FILE_DESKTOP_KEY_EXEC, exec);
    g_key_file_set_string(entry, G_KEY_FILE_DESKTOP_GROUP,
                          G_KEY_FILE_DESKTOP_KEY_ICON, png);
    g_key_file_set_boolean(entry, G_KEY_FILE_DESKTOP_GROUP,
                           G_KEY_FILE_DESKTOP_KEY_NO_DISPLAY, TRUE);
    g_key_file_set_boolean(entry, G_KEY_FILE_DESKTOP_GROUP,
                           G_KEY_FILE_DESKTOP_KEY_TERMINAL, FALSE);
    gsize entry_length = 0;
    g_autofree gchar* entry_data = g_key_file_to_data(entry, &entry_length, nullptr);
    g_autofree gchar* entry_name =
        g_strconcat(kTintAppIds[want], ".desktop", nullptr);
    g_autofree gchar* entry_path = g_build_filename(entry_dir, entry_name, nullptr);
    if (!write_if_changed(entry_path, entry_data, entry_length)) {
      return;
    }
  }
  if (override) {
    self->override_entry = g_key_file_ref(base);
    return;
  }
  self->tint_entries = TRUE;
}

// 窗口隐藏后再显示，GTK 会按程序名重建应用 ID，显示时要重新设一次
static void apply_app_id(PlatformChannel* self) {
  GdkWindow* window = gtk_widget_get_window(GTK_WIDGET(self->window));
  if (!self->tint_entries || window == nullptr ||
      !GDK_IS_WAYLAND_WINDOW(window)) {
    return;
  }
  gdk_wayland_window_set_application_id(
      window, kTintAppIds[self->icon_tint > 0 ? self->icon_tint : 0]);
}

// 变色时写只换了 Icon 的同名条目，复原时删掉，窗口与固定启动器都跟着这一条走
static void apply_override_entry(PlatformChannel* self) {
  if (self->override_entry == nullptr) {
    return;
  }
  const int want = self->icon_tint > 0 ? self->icon_tint : 0;
  g_autofree gchar* path = override_entry_path();
  gboolean changed = FALSE;
  if (want == 0) {
    changed = g_unlink(path) == 0;
  } else {
    g_autofree gchar* icon = tint_png_path(want);
    g_key_file_set_string(self->override_entry, G_KEY_FILE_DESKTOP_GROUP,
                          G_KEY_FILE_DESKTOP_KEY_ICON, icon);
    g_key_file_set_boolean(self->override_entry, G_KEY_FILE_DESKTOP_GROUP,
                           kTintMarker, TRUE);
    gsize length = 0;
    g_autofree gchar* data = g_key_file_to_data(self->override_entry, &length, nullptr);
    changed = g_file_set_contents(path, data, static_cast<gssize>(length), nullptr);
  }
  if (changed) {
    override_entry_changed(self);
  }
}

static void apply_icons(PlatformChannel* self) {
  const int want = self->tun ? 2 : (self->system_proxy ? 1 : 0);
  if (want == self->icon_tint) {
    return;
  }
  GdkPixbuf* source = load_source_icon(self);
  if (source == nullptr) {
    return;
  }
  GdkPixbuf* icon = gdk_pixbuf_copy(source);
  if (icon == nullptr) {
    return;
  }
  if (want != 0) {
    hue_shift_pixbuf(icon, want);
  }
  gtk_window_set_icon(self->window, icon);
  if (self->indicator != nullptr) {
    const gchar* runtime = g_get_user_runtime_dir();
    if (runtime == nullptr) {
      runtime = g_get_tmp_dir();
    }
    gchar* dir = g_build_filename(runtime, "ecycloud", nullptr);
    g_mkdir_with_parents(dir, 0700);
    const char* name =
        want == 2 ? "tray-green" : (want == 1 ? "tray-orange" : "tray-default");
    gchar* path = g_build_filename(dir, name, nullptr);
    gchar* png = g_strconcat(path, ".png", nullptr);
    if (gdk_pixbuf_save(icon, png, "png", nullptr, nullptr)) {
      app_indicator_set_icon_theme_path(self->indicator, dir);
      app_indicator_set_icon(self->indicator, name);
    }
    g_free(png);
    g_free(path);
    g_free(dir);
  }
  g_object_unref(icon);
  self->icon_tint = want;
  apply_app_id(self);
  apply_override_entry(self);
  apply_theme_icons(self);
}

static void update_menu(PlatformChannel* self) {
  if (self->indicator == nullptr) {
    return;
  }
  app_indicator_set_menu(self->indicator, GTK_MENU(build_menu(self)));
}

// AppIndicator 没有 tooltip 接口，标题是各桌面唯一会当悬浮提示显示的字段
static void apply_title(PlatformChannel* self) {
  if (self->indicator == nullptr) {
    return;
  }
  g_autofree gchar* title =
      self->status_tip != nullptr
          ? g_strconcat("ECY Cloud\n", self->status_tip, nullptr)
          : g_strdup("ECY Cloud");
  app_indicator_set_title(self->indicator, title);
}

// AppIndicator 只在托盘上暴露菜单，没有左键单击回调，还原窗口只能走菜单项
static void install_tray(PlatformChannel* self) {
  if (self->indicator != nullptr) {
    return;
  }
  self->indicator = app_indicator_new(kIndicatorId, kIndicatorIcon,
                                      APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
  app_indicator_set_status(self->indicator, APP_INDICATOR_STATUS_ACTIVE);
  apply_title(self);
  update_menu(self);
  prepare_tint_entries(self);
  apply_icons(self);
}

// 托盘对象建得出来不等于有地方显示它：原生 GNOME 没有托盘宿主，
// 只有注册到宿主之后 connected 才为真
static gboolean tray_hosted(PlatformChannel* self) {
  gboolean hosted = FALSE;
  if (self->indicator != nullptr) {
    g_object_get(self->indicator, "connected", &hosted, nullptr);
  }
  return hosted;
}

// X11 的按键抓取生效期间焦点暂时离开窗口，gtk_window_is_active 此刻恒为假，只能问窗口管理器
static gboolean window_in_front(PlatformChannel* self) {
  GtkWidget* widget = GTK_WIDGET(self->window);
  GdkDisplay* display = gtk_widget_get_display(widget);
  if (!gtk_widget_get_visible(widget) || !GDK_IS_X11_DISPLAY(display)) {
    return gtk_widget_get_visible(widget) && gtk_window_is_active(self->window);
  }
  Display* xdisplay = gdk_x11_display_get_xdisplay(display);
  Atom type = None;
  int format = 0;
  unsigned long count = 0;
  unsigned long rest = 0;
  unsigned char* data = nullptr;
  Window active = None;
  if (XGetWindowProperty(
          xdisplay, DefaultRootWindow(xdisplay),
          gdk_x11_get_xatom_by_name_for_display(display, "_NET_ACTIVE_WINDOW"),
          0, 1, False, XA_WINDOW, &type, &format, &count, &rest,
          &data) == Success &&
      data != nullptr) {
    if (count == 1) {
      active = *reinterpret_cast<Window*>(data);
    }
    XFree(data);
  }
  return active == GDK_WINDOW_XID(gtk_widget_get_window(widget));
}

// Wayland 下后台程序不能自己把窗口提到前面，要带上合成器随快捷键发来的激活令牌
static void toggle_main_window(PlatformChannel* self, guint32 time,
                               const gchar* token) {
  if (!window_in_front(self)) {
    GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(self->window));
    if (token != nullptr && GDK_IS_WAYLAND_DISPLAY(display)) {
      gdk_wayland_display_set_startup_notification_id(display, token);
    } else if (GDK_IS_WAYLAND_DISPLAY(display)) {
      // KDE 的门户不随快捷键发令牌，已显示的窗口提不上来；重新映射的窗口合成器会给焦点
      gtk_widget_hide(GTK_WIDGET(self->window));
    }
    gtk_widget_show(GTK_WIDGET(self->window));
    gtk_window_present_with_time(self->window, time);
  } else if (self->close_to_tray && tray_hosted(self)) {
    gtk_widget_hide(GTK_WIDGET(self->window));
  } else {
    gtk_window_iconify(self->window);
  }
}

static void dispatch_hotkey(PlatformChannel* self, const gchar* action,
                            guint32 time, const gchar* token) {
  if (g_strcmp0(action, "window") == 0) {
    toggle_main_window(self, time, token);
    return;
  }
  g_autoptr(FlValue) arguments = fl_value_new_string(action);
  fl_method_channel_invoke_method(self->channel, "tray.action", arguments,
                                  nullptr, nullptr, nullptr);
}

// Dart 侧 Hotkey 的修饰键位：1 Ctrl、2 Alt、4 Shift、8 Super
static guint x11_modifiers(guint modifiers) {
  return ((modifiers & 1) ? ControlMask : 0) | ((modifiers & 2) ? Mod1Mask : 0) |
         ((modifiers & 4) ? ShiftMask : 0) | ((modifiers & 8) ? Mod4Mask : 0);
}

static GdkFilterReturn on_x11_event(GdkXEvent* xevent, GdkEvent*,
                                    gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  XEvent* event = static_cast<XEvent*>(xevent);
  if (event->type != KeyPress ||
      event->xkey.window != DefaultRootWindow(event->xkey.display)) {
    return GDK_FILTER_CONTINUE;
  }
  // X11 没有 MOD_NOREPEAT：按住不放会连发 KeyPress，间隔远小于这里的门槛
  const gboolean repeated = event->xkey.keycode == self->hotkey_keycode &&
                            event->xkey.time - self->hotkey_time < 400;
  self->hotkey_time = event->xkey.time;
  self->hotkey_keycode = event->xkey.keycode;
  for (guint i = 0; !repeated && i < self->hotkeys->len; i++) {
    Hotkey* hotkey = static_cast<Hotkey*>(g_ptr_array_index(self->hotkeys, i));
    if (hotkey->keycode == event->xkey.keycode &&
        x11_modifiers(hotkey->modifiers) ==
            (event->xkey.state & kHotkeyMasks)) {
      dispatch_hotkey(self, hotkey->action, event->xkey.time, nullptr);
      break;
    }
  }
  return GDK_FILTER_REMOVE;
}

static void x11_ungrab(GdkDisplay* display, Hotkey* hotkey) {
  if (hotkey->keycode == 0) {
    return;
  }
  Display* xdisplay = gdk_x11_display_get_xdisplay(display);
  for (guint lock : kLockMasks) {
    XUngrabKey(xdisplay, hotkey->keycode, x11_modifiers(hotkey->modifiers) | lock,
               DefaultRootWindow(xdisplay));
  }
}

// 根窗口上的抓键与别的程序冲突时 X 服务器异步报 BadAccess，要夹在错误陷阱里同步取回
static FlValue* x11_set_hotkeys(PlatformChannel* self, GdkDisplay* display,
                                GPtrArray* wanted) {
  Display* xdisplay = gdk_x11_display_get_xdisplay(display);
  FlValue* failed = fl_value_new_list();
  for (guint i = 0; i < self->hotkeys->len; i++) {
    x11_ungrab(display,
               static_cast<Hotkey*>(g_ptr_array_index(self->hotkeys, i)));
  }
  g_ptr_array_set_size(self->hotkeys, 0);
  for (guint i = 0; i < wanted->len; i++) {
    Hotkey* hotkey = static_cast<Hotkey*>(g_ptr_array_index(wanted, i));
    hotkey->keycode = XKeysymToKeycode(xdisplay, hotkey->keysym);
    // 键码 0 在 XGrabKey 里是 AnyKey，会把带这组修饰键的所有按键都抓走
    if (hotkey->keycode == 0) {
      fl_value_append_take(failed, fl_value_new_string(hotkey->action));
      continue;
    }
    gdk_x11_display_error_trap_push(display);
    for (guint lock : kLockMasks) {
      XGrabKey(xdisplay, hotkey->keycode,
               x11_modifiers(hotkey->modifiers) | lock,
               DefaultRootWindow(xdisplay), False, GrabModeAsync,
               GrabModeAsync);
    }
    if (gdk_x11_display_error_trap_pop(display) != 0) {
      gdk_x11_display_error_trap_push(display);
      x11_ungrab(display, hotkey);
      gdk_x11_display_error_trap_pop_ignored(display);
      fl_value_append_take(failed, fl_value_new_string(hotkey->action));
    }
  }
  for (guint i = 0; i < wanted->len; i++) {
    g_ptr_array_add(self->hotkeys, g_ptr_array_index(wanted, i));
  }
  g_ptr_array_set_free_func(wanted, nullptr);
  return failed;
}

// Wayland 下程序不能自己抓键，只能经 org.freedesktop.portal.GlobalShortcuts 请合成器代为绑定。
// GNOME 按快捷键 id 记住用户确认过的键位，同一 id 再请求别的键位会被忽略，所以 id 里带上键位：
// 改键即换 id，由系统重新弹框确认；它的记录每次以本次列表整组替换，旧 id 不会留下
struct PortalRequest {
  PlatformChannel* self;
  FlMethodCall* call;
  GPtrArray* wanted;
  guint serial;
  guint response;
};

static gchar* portal_trigger(Hotkey* hotkey) {
  return g_strdup_printf(
      "%s%s%s%s%s", (hotkey->modifiers & 1) ? "CTRL+" : "",
      (hotkey->modifiers & 2) ? "ALT+" : "",
      (hotkey->modifiers & 4) ? "SHIFT+" : "",
      (hotkey->modifiers & 8) ? "LOGO+" : "", gdk_keyval_name(hotkey->keysym));
}

// 用户可以在系统的确认框或系统设置里改成别的键位。trigger_description 是给人看的文字，
// GNOME 的写法是「Press <Control><Alt>k」；认不出就当作与请求一致
static gchar* portal_replaced_label(Hotkey* hotkey, const gchar* description) {
  g_auto(GStrv) words = g_strsplit(description, " ", -1);
  for (gchar** word = words; *word != nullptr; word++) {
    guint keyval = 0;
    GdkModifierType mods = static_cast<GdkModifierType>(0);
    gtk_accelerator_parse(*word, &keyval, &mods);
    if (keyval == 0) {
      continue;
    }
    const guint modifiers =
        ((mods & GDK_CONTROL_MASK) ? 1 : 0) | ((mods & GDK_MOD1_MASK) ? 2 : 0) |
        ((mods & GDK_SHIFT_MASK) ? 4 : 0) |
        ((mods & (GDK_SUPER_MASK | GDK_META_MASK)) ? 8 : 0);
    if (gdk_keyval_to_lower(keyval) == gdk_keyval_to_lower(hotkey->keysym) &&
        modifiers == hotkey->modifiers) {
      return nullptr;
    }
    return gtk_accelerator_get_label(keyval, mods);
  }
  return nullptr;
}

// declined：用户在系统确认框里点了取消、桌面没有全局快捷键门户，或系统把每一项都登记成没有按键
static void portal_finish(PortalRequest* request, GVariant* bound,
                          gboolean declined = FALSE) {
  PlatformChannel* self = request->self;
  g_autoptr(FlValue) reply = fl_value_new_map();
  guint keyless = 0;
  FlValue* failed = fl_value_new_list();
  FlValue* replaced = fl_value_new_map();
  fl_value_set_string_take(reply, "failed", failed);
  fl_value_set_string_take(reply, "replaced", replaced);
  for (guint i = 0; i < request->wanted->len; i++) {
    Hotkey* hotkey = static_cast<Hotkey*>(g_ptr_array_index(request->wanted, i));
    g_autofree gchar* trigger = portal_trigger(hotkey);
    g_autofree gchar* wanted_id = g_strconcat(hotkey->action, ":", trigger, nullptr);
    gboolean found = FALSE;
    GVariantIter iter;
    const gchar* id = nullptr;
    GVariant* properties = nullptr;
    if (bound != nullptr) {
      g_variant_iter_init(&iter, bound);
      while (g_variant_iter_next(&iter, "(&s@a{sv})", &id, &properties)) {
        const gchar* description = nullptr;
        if (g_strcmp0(id, wanted_id) == 0) {
          found = TRUE;
          if (g_variant_lookup(properties, "trigger_description", "&s",
                               &description)) {
            // KDE 记住用户点过取消后，再申请时不弹框，静默回一份没有按键的登记
            if (description[0] == '\0') {
              found = FALSE;
              keyless++;
            }
            g_autofree gchar* label = portal_replaced_label(hotkey, description);
            if (label != nullptr) {
              fl_value_set_string_take(replaced, hotkey->action,
                                       fl_value_new_string(label));
            }
          }
        }
        g_variant_unref(properties);
      }
    }
    if (!found) {
      fl_value_append_take(failed, fl_value_new_string(hotkey->action));
    }
  }
  declined = declined || (request->wanted->len > 0 && keyless == request->wanted->len);
  fl_value_set_string_take(reply, "declined", fl_value_new_bool(declined));
  fl_method_call_respond_success(request->call, reply, nullptr);
  if (request->response != 0) {
    g_dbus_connection_signal_unsubscribe(self->portal, request->response);
  }
  g_object_unref(request->call);
  g_ptr_array_unref(request->wanted);
  g_free(request);
}

static void on_portal_activated(GDBusConnection*, const gchar*, const gchar*,
                                const gchar*, const gchar*, GVariant* parameters,
                                gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  const gchar* session = nullptr;
  const gchar* id = nullptr;
  g_autoptr(GVariant) options = nullptr;
  g_variant_get(parameters, "(&o&st@a{sv})", &session, &id, nullptr, &options);
  if (g_strcmp0(session, self->portal_session) == 0) {
    const gchar* token = nullptr;
    g_variant_lookup(options, "activation_token", "&s", &token);
    g_auto(GStrv) parts = g_strsplit(id, ":", 2);
    dispatch_hotkey(self, parts[0], GDK_CURRENT_TIME, token);
  }
}

static void on_portal_bound(GDBusConnection*, const gchar*, const gchar*,
                            const gchar*, const gchar*, GVariant* parameters,
                            gpointer user_data) {
  PortalRequest* request = static_cast<PortalRequest*>(user_data);
  guint32 code = 0;
  g_autoptr(GVariant) results = nullptr;
  g_variant_get(parameters, "(u@a{sv})", &code, &results);
  g_autoptr(GVariant) bound =
      code == 0 ? g_variant_lookup_value(results, "shortcuts",
                                         G_VARIANT_TYPE("a(sa{sv})"))
                : nullptr;
  // GNOME 50 的确认框点取消回的是 2 而不是规范里的 1
  portal_finish(request, bound, code != 0);
}

// 请求对象的路径由调用方的总线名与自选 token 拼出，必须先订阅再发请求，否则应答可能先到
static gchar* portal_subscribe(PortalRequest* request, GDBusSignalCallback done) {
  PlatformChannel* self = request->self;
  g_autofree gchar* sender =
      g_strdup(g_dbus_connection_get_unique_name(self->portal) + 1);
  g_strdelimit(sender, ".", '_');
  gchar* token = g_strdup_printf("ecycloud%u", ++self->portal_serial);
  g_autofree gchar* path = g_strdup_printf(
      "/org/freedesktop/portal/desktop/request/%s/%s", sender, token);
  if (request->response != 0) {
    g_dbus_connection_signal_unsubscribe(self->portal, request->response);
  }
  request->response = g_dbus_connection_signal_subscribe(
      self->portal, kPortalName, "org.freedesktop.portal.Request", "Response",
      path, nullptr, G_DBUS_SIGNAL_FLAGS_NONE, done, request, nullptr);
  return token;
}

static void on_portal_call(GObject* source, GAsyncResult* result,
                           gpointer user_data) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply =
      g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
  if (reply == nullptr) {
    // GNOME 48 之前等桌面没有这个门户
    const gboolean missing =
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_SERVICE_UNKNOWN) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_INTERFACE) ||
        g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_OBJECT);
    portal_finish(static_cast<PortalRequest*>(user_data), nullptr, missing);
  }
}

static GVariant* portal_shortcuts(GPtrArray* wanted) {
  GVariantBuilder shortcuts;
  g_variant_builder_init(&shortcuts, G_VARIANT_TYPE("a(sa{sv})"));
  for (guint i = 0; i < wanted->len; i++) {
    Hotkey* hotkey = static_cast<Hotkey*>(g_ptr_array_index(wanted, i));
    g_autofree gchar* trigger = portal_trigger(hotkey);
    g_autofree gchar* id = g_strconcat(hotkey->action, ":", trigger, nullptr);
    GVariantBuilder properties;
    g_variant_builder_init(&properties, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&properties, "{sv}", "description",
                          g_variant_new_string(hotkey->label));
    g_variant_builder_add(&properties, "{sv}", "preferred_trigger",
                          g_variant_new_string(trigger));
    g_variant_builder_add(&shortcuts, "(sa{sv})", id, &properties);
  }
  return g_variant_builder_end(&shortcuts);
}

static void on_portal_session(GDBusConnection*, const gchar*, const gchar*,
                              const gchar*, const gchar*, GVariant* parameters,
                              gpointer user_data) {
  PortalRequest* request = static_cast<PortalRequest*>(user_data);
  PlatformChannel* self = request->self;
  guint32 code = 0;
  g_autoptr(GVariant) results = nullptr;
  g_variant_get(parameters, "(u@a{sv})", &code, &results);
  const gchar* session = nullptr;
  if (code != 0 || request->serial != self->portal_generation ||
      !g_variant_lookup(results, "session_handle", "&s", &session)) {
    portal_finish(request, nullptr, code == 1);
    return;
  }
  g_free(self->portal_session);
  self->portal_session = g_strdup(session);

  // xdg-desktop-portal 1.17 之前把建会话时带的快捷键交给后端，Plasma 5.27 据此直接登记并回传；
  // 它的 BindShortcuts 不登记任何键，只会每次打开系统设置，所以拿到登记结果就不再调用
  g_autoptr(GVariant) registered = g_variant_lookup_value(
      results, "shortcuts", G_VARIANT_TYPE("a(sa{sv})"));
  if (registered != nullptr) {
    portal_finish(request, registered);
    return;
  }
  g_autofree gchar* token = portal_subscribe(request, on_portal_bound);
  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&options, "{sv}", "handle_token",
                        g_variant_new_string(token));
  g_dbus_connection_call(
      self->portal, kPortalName, kPortalPath, kPortalShortcuts, "BindShortcuts",
      g_variant_new("(o@a(sa{sv})sa{sv})", self->portal_session,
                    portal_shortcuts(request->wanted), "", &options),
      nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, on_portal_call, request);
}

static void portal_set_hotkeys(PlatformChannel* self, FlMethodCall* call,
                               GPtrArray* wanted) {
  PortalRequest* request = g_new0(PortalRequest, 1);
  request->self = self;
  request->call = FL_METHOD_CALL(g_object_ref(call));
  request->wanted = wanted;
  if (self->portal == nullptr) {
    self->portal = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  }
  if (self->portal == nullptr) {
    portal_finish(request, nullptr);
    return;
  }
  if (self->portal_session != nullptr) {
    g_dbus_connection_call(self->portal, kPortalName, self->portal_session,
                           "org.freedesktop.portal.Session", "Close", nullptr,
                           nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr,
                           nullptr);
    g_clear_pointer(&self->portal_session, g_free);
  }
  request->serial = ++self->portal_generation;
  if (wanted->len == 0) {
    portal_finish(request, nullptr);
    return;
  }
  if (self->portal_activated == 0) {
    self->portal_activated = g_dbus_connection_signal_subscribe(
        self->portal, kPortalName, kPortalShortcuts, "Activated", kPortalPath,
        nullptr, G_DBUS_SIGNAL_FLAGS_NONE, on_portal_activated, self, nullptr);
  }
  g_autofree gchar* token = portal_subscribe(request, on_portal_session);
  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&options, "{sv}", "handle_token",
                        g_variant_new_string(token));
  g_variant_builder_add(&options, "{sv}", "session_handle_token",
                        g_variant_new_string(kPortalSessionToken));
  // 新版门户只认上面两项，多出的这项会被丢掉，不影响 GNOME 与 Plasma 6
  g_variant_builder_add(&options, "{sv}", "shortcuts",
                        portal_shortcuts(wanted));
  g_dbus_connection_call(self->portal, kPortalName, kPortalPath,
                         kPortalShortcuts, "CreateSession",
                         g_variant_new("(a{sv})", &options), nullptr,
                         G_DBUS_CALL_FLAGS_NONE, -1, nullptr, on_portal_call,
                         request);
}

static void set_hotkeys(PlatformChannel* self, FlMethodCall* call,
                        FlValue* arguments) {
  GPtrArray* wanted = g_ptr_array_new_with_free_func(free_hotkey);
  for (size_t i = 0; arguments != nullptr &&
                     fl_value_get_type(arguments) == FL_VALUE_TYPE_LIST &&
                     i < fl_value_get_length(arguments);
       i++) {
    FlValue* entry = fl_value_get_list_value(arguments, i);
    const gchar* action = lookup_string(entry, "action");
    if (action == nullptr) {
      continue;
    }
    Hotkey* hotkey = g_new0(Hotkey, 1);
    hotkey->action = g_strdup(action);
    hotkey->label = g_strdup(lookup_string(entry, "label"));
    hotkey->modifiers = static_cast<guint>(lookup_int(entry, "modifiers"));
    hotkey->keysym = static_cast<guint>(lookup_int(entry, "code"));
    g_ptr_array_add(wanted, hotkey);
  }
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(self->window));
  if (!GDK_IS_X11_DISPLAY(display)) {
    portal_set_hotkeys(self, call, wanted);
    return;
  }
  g_autoptr(FlValue) failed = x11_set_hotkeys(self, display, wanted);
  g_ptr_array_unref(wanted);
  fl_method_call_respond_success(call, failed, nullptr);
}

// Flutter 的 Linux arm64 引擎不做缺字回退：只给回退链的话，拉丁字母也会落到链上第一个字族，
// 所以把桌面设置的界面字体作为主字族一并给出，其余文字经 Pango 问出实际该用的字族。
// 系统语言排最前，同一个汉字才落到用户语言对应的字形
static FlValue* system_fonts(PlatformChannel* self) {
  static const struct {
    const char* language;
    gunichar sample;
  } kScripts[] = {{nullptr, 0x4E2D},  {"zh-cn", 0x4E2D}, {"zh-tw", 0x4E2D},
                  {"ja", 0x3042},     {"ko", 0xAC00},    {"und-zsye", 0x1F600}};
  FlValue* fonts = fl_value_new_map();
  g_autofree gchar* ui_font = nullptr;
  g_object_get(gtk_settings_get_default(), "gtk-font-name", &ui_font, nullptr);
  g_autoptr(PangoFontDescription) wanted = pango_font_description_from_string(
      ui_font == nullptr ? "sans-serif" : ui_font);
  const char* ui_family = pango_font_description_get_family(wanted);
  if (ui_font != nullptr && ui_family != nullptr) {
    fl_value_set_string_take(fonts, "ui", fl_value_new_string(ui_family));
  }
  FlValue* families = fl_value_new_list();
  fl_value_set_string_take(fonts, "fallback", families);
  PangoContext* context =
      gtk_widget_get_pango_context(GTK_WIDGET(self->window));
  PangoFontMap* map = pango_context_get_font_map(context);
  for (const auto& script : kScripts) {
    PangoLanguage* language = script.language == nullptr
                                  ? pango_language_get_default()
                                  : pango_language_from_string(script.language);
    PangoFontset* fontset =
        pango_font_map_load_fontset(map, context, wanted, language);
    if (fontset == nullptr) {
      continue;
    }
    g_autoptr(PangoFont) font = pango_fontset_get_font(fontset, script.sample);
    g_object_unref(fontset);
    if (font == nullptr || !pango_font_has_char(font, script.sample)) {
      continue;
    }
    g_autoptr(PangoFontDescription) found = pango_font_describe(font);
    const char* family = pango_font_description_get_family(found);
    if (family == nullptr) {
      continue;
    }
    gboolean listed = FALSE;
    for (size_t i = 0; i < fl_value_get_length(families); i++) {
      if (g_strcmp0(fl_value_get_string(fl_value_get_list_value(families, i)),
                    family) == 0) {
        listed = TRUE;
        break;
      }
    }
    if (!listed) {
      fl_value_append_take(families, fl_value_new_string(family));
    }
  }
  return fonts;
}

static void on_window_map(GtkWidget*, gpointer user_data) {
  apply_app_id(static_cast<PlatformChannel*>(user_data));
}

static gboolean on_window_delete(GtkWidget* widget, GdkEvent* event,
                                 gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  // 托盘不可用时不能吞掉关闭，否则窗口再也关不掉
  if (self->quitting || !self->close_to_tray || !tray_hosted(self)) {
    return FALSE;
  }
  gtk_widget_hide(widget);
  return TRUE;
}

static void method_call_cb(FlMethodChannel* channel, FlMethodCall* method_call,
                           gpointer user_data) {
  PlatformChannel* self = static_cast<PlatformChannel*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* arguments = fl_method_call_get_args(method_call);

  if (g_strcmp0(method, "hotkey.set") == 0) {
    set_hotkeys(self, method_call, arguments);
    return;
  }

  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "tray.install") == 0) {
    install_tray(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "window.toggle") == 0) {
    toggle_main_window(self, GDK_CURRENT_TIME, nullptr);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "tray.remove") == 0) {
    remove_tray(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "tray.closeToTray") == 0) {
    self->close_to_tray = lookup_bool(arguments, "enabled");
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "tray.state") == 0) {
    self->connected = lookup_bool(arguments, "connected");
    self->busy = lookup_bool(arguments, "busy");
    self->system_proxy = lookup_bool(arguments, "system_proxy");
    self->tun = lookup_bool(arguments, "tun");
    self->mode_enabled = lookup_bool(arguments, "mode_enabled");
    const gchar* connect = lookup_string(arguments, "label_connect");
    const gchar* disconnect = lookup_string(arguments, "label_disconnect");
    const gchar* cancel = lookup_string(arguments, "label_cancel");
    const gchar* system_proxy = lookup_string(arguments, "label_system_proxy");
    const gchar* tun = lookup_string(arguments, "label_tun");
    const gchar* rule = lookup_string(arguments, "label_rule");
    const gchar* global = lookup_string(arguments, "label_global");
    const gchar* direct = lookup_string(arguments, "label_direct");
    const gchar* show = lookup_string(arguments, "label_show");
    const gchar* quit = lookup_string(arguments, "label_quit");
    const gchar* route_mode = lookup_string(arguments, "route_mode");
    const gchar* status_tip = lookup_string(arguments, "status_tip");
    if (connect != nullptr) {
      g_free(self->label_connect);
      self->label_connect = g_strdup(connect);
    }
    if (disconnect != nullptr) {
      g_free(self->label_disconnect);
      self->label_disconnect = g_strdup(disconnect);
    }
    if (cancel != nullptr) {
      g_free(self->label_cancel);
      self->label_cancel = g_strdup(cancel);
    }
    if (system_proxy != nullptr) {
      g_free(self->label_system_proxy);
      self->label_system_proxy = g_strdup(system_proxy);
    }
    if (tun != nullptr) {
      g_free(self->label_tun);
      self->label_tun = g_strdup(tun);
    }
    if (rule != nullptr) {
      g_free(self->label_rule);
      self->label_rule = g_strdup(rule);
    }
    if (global != nullptr) {
      g_free(self->label_global);
      self->label_global = g_strdup(global);
    }
    if (direct != nullptr) {
      g_free(self->label_direct);
      self->label_direct = g_strdup(direct);
    }
    if (show != nullptr) {
      g_free(self->label_show);
      self->label_show = g_strdup(show);
    }
    if (quit != nullptr) {
      g_free(self->label_quit);
      self->label_quit = g_strdup(quit);
    }
    if (route_mode != nullptr) {
      g_free(self->route_mode);
      self->route_mode = g_strdup(route_mode);
    }
    if (status_tip != nullptr) {
      g_free(self->status_tip);
      self->status_tip = g_strdup(status_tip);
    }
    update_menu(self);
    apply_icons(self);
    apply_title(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "secret.protect") == 0) {
    const gchar* name = lookup_string(arguments, "name");
    const gchar* value = lookup_string(arguments, "value");
    if (name == nullptr || value == nullptr) {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("argument", "缺少参数", nullptr));
    } else {
      g_autoptr(GError) store_error = nullptr;
      if (secret_password_store_sync(
              &kRememberedSchema, SECRET_COLLECTION_DEFAULT, "ECY Cloud",
              value, nullptr, &store_error, "account", name, nullptr)) {
        response = FL_METHOD_RESPONSE(
            fl_method_success_response_new(fl_value_new_string("")));
      } else {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "secret",
            store_error != nullptr ? store_error->message : "无法保护凭据",
            nullptr));
      }
    }
  } else if (g_strcmp0(method, "secret.unprotect") == 0) {
    const gchar* name = lookup_string(arguments, "name");
    if (name == nullptr) {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("argument", "缺少参数", nullptr));
    } else {
      g_autoptr(GError) lookup_error = nullptr;
      gchar* password = secret_password_lookup_sync(
          &kRememberedSchema, nullptr, &lookup_error, "account", name, nullptr);
      if (password != nullptr) {
        response = FL_METHOD_RESPONSE(
            fl_method_success_response_new(fl_value_new_string(password)));
        secret_password_free(password);
      } else if (lookup_error != nullptr) {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "secret", lookup_error->message, nullptr));
      } else {
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
      }
    }
  } else if (g_strcmp0(method, "secret.delete") == 0) {
    const gchar* name = lookup_string(arguments, "name");
    if (name == nullptr) {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("argument", "缺少参数", nullptr));
    } else {
      g_autoptr(GError) clear_error = nullptr;
      secret_password_clear_sync(&kRememberedSchema, nullptr, &clear_error,
                                 "account", name, nullptr);
      if (clear_error != nullptr) {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "secret", clear_error->message, nullptr));
      } else {
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
      }
    }
  } else if (g_strcmp0(method, "secret.available") == 0) {
    // 查一个从不写入的条目：没有 Secret Service 时报错，有则返回空且不会弹解锁框
    g_autoptr(GError) probe_error = nullptr;
    gchar* probe = secret_password_lookup_sync(&kRememberedSchema, nullptr,
                                               &probe_error, "account", "",
                                               nullptr);
    secret_password_free(probe);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(
        fl_value_new_bool(probe_error == nullptr)));
  } else if (g_strcmp0(method, "ui.fonts") == 0) {
    g_autoptr(FlValue) fonts = system_fonts(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(fonts));
  } else if (g_strcmp0(method, "cursor.create") == 0) {
    if (create_named_cursor(self, arguments)) {
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("argument", "缺少参数", nullptr));
    }
  } else if (g_strcmp0(method, "cursor.set") == 0) {
    const gchar* name = lookup_string(arguments, "name");
    if (name == nullptr ||
        g_hash_table_lookup(self->cursors, name) == nullptr) {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("argument", "缺少参数", nullptr));
    } else {
      apply_named_cursor(self, name);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("应答 %s 失败: %s", method, error->message);
  }
}

PlatformChannel* platform_channel_new(FlView* view, GtkWindow* window) {
  PlatformChannel* self = g_new0(PlatformChannel, 1);
  self->view = view;
  self->window = window;
  self->cursors = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
                                        g_object_unref);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), kChannelName,
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb, self,
                                            nullptr);

  g_signal_connect(window, "delete-event", G_CALLBACK(on_window_delete), self);
  g_signal_connect_after(window, "map", G_CALLBACK(on_window_map), self);
  self->hotkeys = g_ptr_array_new_with_free_func(free_hotkey);
  if (GDK_IS_X11_DISPLAY(gtk_widget_get_display(GTK_WIDGET(window)))) {
    gdk_window_add_filter(nullptr, on_x11_event, self);
  }
  // 注销 / 关机时会话管理器发 SIGTERM，同样要走完整退出
  g_unix_signal_add(SIGTERM, on_terminate_signal, self);
  self->icon_tint = -1;
  return self;
}

void platform_channel_free(PlatformChannel* self) {
  if (self == nullptr) {
    return;
  }
  remove_tray(self);
  g_clear_object(&self->channel);
  g_free(self->label_connect);
  g_free(self->label_disconnect);
  g_free(self->label_cancel);
  g_free(self->label_system_proxy);
  g_free(self->label_tun);
  g_free(self->label_rule);
  g_free(self->label_global);
  g_free(self->label_direct);
  g_free(self->label_show);
  g_free(self->label_quit);
  g_free(self->route_mode);
  g_free(self->status_tip);
  g_clear_object(&self->default_icon);
  g_clear_object(&self->theme_source);
  g_clear_pointer(&self->override_entry, g_key_file_unref);
  g_clear_handle_id(&self->cinnamon_nudge, g_source_remove);
  g_clear_pointer(&self->cursors, g_hash_table_unref);
  gdk_window_remove_filter(nullptr, on_x11_event, self);
  g_clear_pointer(&self->hotkeys, g_ptr_array_unref);
  if (self->portal != nullptr && self->portal_activated != 0) {
    g_dbus_connection_signal_unsubscribe(self->portal, self->portal_activated);
  }
  g_clear_object(&self->portal);
  g_free(self->portal_session);
  g_free(self);
}
