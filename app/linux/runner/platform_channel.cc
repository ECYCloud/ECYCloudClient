#include "platform_channel.h"

#include <algorithm>

#include <glib-unix.h>
#include <libayatana-appindicator/app-indicator.h>
#include <libsecret/secret.h>

namespace {

constexpr const char kChannelName[] = "ecycloud/platform";
constexpr const char kIndicatorId[] = "ecycloud-client";
constexpr const char kIndicatorIcon[] = "com.ecycloud.client";
constexpr const char kActionKey[] = "ecycloud-action";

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
};

static void update_menu(PlatformChannel* self);
static void apply_icons(PlatformChannel* self);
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
}

// 直接销毁窗口会让进程当场结束，Dart 来不及断开连接并还原 gsettings 里的系统代理；
// 走窗口关闭请求，引擎会先问 Dart（didRequestAppExit）再退出
static void request_quit(PlatformChannel* self) {
  self->quitting = TRUE;
  remove_tray(self);
  gtk_window_close(self->window);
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
  // radio 取消选中也会发 activate，只上报新选中的那项
  if (GTK_IS_RADIO_MENU_ITEM(item) &&
      !gtk_check_menu_item_get_active(GTK_CHECK_MENU_ITEM(item))) {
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

static void append_item(PlatformChannel* self, GtkMenuShell* menu,
                        const gchar* label, const gchar* action) {
  GtkWidget* item = gtk_menu_item_new_with_label(label);
  g_object_set_data_full(G_OBJECT(item), kActionKey, g_strdup(action), g_free);
  g_signal_connect(item, "activate", G_CALLBACK(on_menu_item_activate), self);
  gtk_menu_shell_append(menu, item);
}

// gtk_check_menu_item_set_active 会顺带发一次 activate，必须先设状态再接信号
static void append_check_item(PlatformChannel* self, GtkMenuShell* menu,
                              const gchar* label, const gchar* action,
                              gboolean checked, gboolean enabled) {
  GtkWidget* item = gtk_check_menu_item_new_with_label(label);
  gtk_check_menu_item_set_active(GTK_CHECK_MENU_ITEM(item), checked);
  gtk_widget_set_sensitive(item, enabled);
  g_object_set_data_full(G_OBJECT(item), kActionKey, g_strdup(action), g_free);
  g_signal_connect(item, "activate", G_CALLBACK(on_menu_item_activate), self);
  gtk_menu_shell_append(menu, item);
}

static GtkWidget* append_radio_item(GtkMenuShell* menu, GSList** group,
                                    const gchar* label, const gchar* action,
                                    gboolean enabled) {
  GtkWidget* item = gtk_radio_menu_item_new_with_label(*group, label);
  *group = gtk_radio_menu_item_get_group(GTK_RADIO_MENU_ITEM(item));
  gtk_widget_set_sensitive(item, enabled);
  g_object_set_data_full(G_OBJECT(item), kActionKey, g_strdup(action), g_free);
  gtk_menu_shell_append(menu, item);
  return item;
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

  append_check_item(
      self, shell,
      self->label_system_proxy != nullptr ? self->label_system_proxy : "系统代理",
      "system_proxy", self->system_proxy, self->connected);
  append_check_item(self, shell,
                    self->label_tun != nullptr ? self->label_tun : "TUN 模式",
                    "tun", self->tun, self->connected);

  gtk_menu_shell_append(shell, gtk_separator_menu_item_new());
  const gchar* mode = self->route_mode != nullptr ? self->route_mode : "rule";
  const gboolean mode_global = g_strcmp0(mode, "global") == 0;
  const gboolean mode_direct = g_strcmp0(mode, "direct") == 0;
  GSList* group = nullptr;
  GtkWidget* rule_item = append_radio_item(
      shell, &group,
      self->label_rule != nullptr ? self->label_rule : "规则", "mode_rule",
      self->mode_enabled);
  GtkWidget* global_item = append_radio_item(
      shell, &group,
      self->label_global != nullptr ? self->label_global : "全局",
      "mode_global", self->mode_enabled);
  GtkWidget* direct_item = append_radio_item(
      shell, &group,
      self->label_direct != nullptr ? self->label_direct : "直连",
      "mode_direct", self->mode_enabled);
  gtk_check_menu_item_set_active(
      GTK_CHECK_MENU_ITEM(mode_direct ? direct_item
                                      : (mode_global ? global_item : rule_item)),
      TRUE);
  g_signal_connect(rule_item, "activate", G_CALLBACK(on_menu_item_activate),
                   self);
  g_signal_connect(global_item, "activate", G_CALLBACK(on_menu_item_activate),
                   self);
  g_signal_connect(direct_item, "activate", G_CALLBACK(on_menu_item_activate),
                   self);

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

static void hue_shift_pixbuf(GdkPixbuf* buf, float target_hue) {
  if (buf == nullptr || !gdk_pixbuf_get_has_alpha(buf) ||
      gdk_pixbuf_get_colorspace(buf) != GDK_COLORSPACE_RGB ||
      gdk_pixbuf_get_n_channels(buf) != 4) {
    return;
  }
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
      hsl_to_rgb(target_hue, s, l, &nr, &ng, &nb);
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
    hue_shift_pixbuf(icon, want == 2 ? 145.f : 28.f);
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

  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "tray.install") == 0) {
    install_tray(self);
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
  g_clear_pointer(&self->cursors, g_hash_table_unref);
  g_free(self);
}
