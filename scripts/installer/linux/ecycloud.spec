# 载荷是构建好的二进制，交给 rpm 再跑一遍 strip 与 debuginfo 提取只会破坏 Flutter 产物
%global __os_install_post %{nil}
%global debug_package %{nil}

Name:           ecycloud
Version:        %{app_version}
Release:        1
Summary:        ECY Cloud
License:        GPL-3.0-or-later
URL:            https://github.com/ECYCloud/ECYCloudClient
# 各发行版的 GTK 与托盘包名不一致，按 SONAME 声明才能同时满足 Fedora 系与 openSUSE
AutoReqProv:    no
Requires:       libgtk-3.so.0()(64bit)
Requires:       libayatana-appindicator3.so.1()(64bit)
Requires:       libsecret-1.so.0()(64bit)
Requires:       (iproute or iproute2)
# 系统代理默认开启，读写的 org.gnome.system.proxy 由它提供，GTK3 并不带
Requires:       gsettings-desktop-schemas
# media_kit_video 链 libmpv.so.1；仅有 so.2 时 %post 在 /opt/ecycloud/lib 补兼容名
Requires:       (libmpv.so.2()(64bit) or libmpv.so.1()(64bit))
# Flutter 引擎运行时 dlopen libGLESv2.so.2，有显卡驱动却缺它时 GUI 直接中止；dlopen 的库不会被自动依赖扫到
Requires:       libGLESv2.so.2()(64bit)

%description
基于 mihomo 内核的 ECY Cloud 客户端，含特权后台服务。

%install
cp -a %{payload}/. %{buildroot}/

%files
/opt/ecycloud
/usr/share/applications/com.ecycloud.client.desktop
/usr/share/icons/hicolor/*/apps/com.ecycloud.client.png

%pre
set -e
if [ -x /opt/ecycloud/ecycloud-helper ]; then
    state="$(systemctl show --property=LoadState --value ecycloud-helper.service)"
    if [ "$state" != not-found ]; then
        systemctl stop ecycloud-helper.service
    fi
    /opt/ecycloud/ecycloud-helper uninstall
fi

%post
set -e
if [ -x /opt/ecycloud/link-libmpv.sh ]; then
    /opt/ecycloud/link-libmpv.sh
fi
/opt/ecycloud/ecycloud-helper install
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t /usr/share/icons/hicolor || true
fi

%preun
set -e
# %post 补的 libmpv 兼容名不归 rpm 管，卸包时不删会留下 /opt/ecycloud/lib
if [ "$1" = 0 ]; then
    rm -f /opt/ecycloud/lib/libmpv.so.1
fi
# 升级时 $1 为 1，此刻新包的安装脚本已经跑过，不判断就会把刚注册好的服务停掉
# 卸包默认保留数据；要清数据须先 sudo /opt/ecycloud/purge-data.sh
if [ "$1" = 0 ] && [ -x /opt/ecycloud/ecycloud-helper ]; then
    state="$(systemctl show --property=LoadState --value ecycloud-helper.service)"
    if [ "$state" != not-found ]; then
        systemctl stop ecycloud-helper.service
    fi
    /opt/ecycloud/ecycloud-helper uninstall
fi
