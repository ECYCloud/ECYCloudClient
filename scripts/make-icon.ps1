#requires -Version 5.1
<#
.SYNOPSIS
    从主图 assets/icon/app_icon.png 生成各端应用图标、登录页图标与安装器向导图；
    从安装包主图 assets/icon/installer_icon.png 生成 Windows 安装包图标。

.DESCRIPTION
    换图标时只改主图，跑一遍本脚本重新生成，不要手工塞二进制。
    Windows：ICO 各尺寸以 PNG 负载嵌入（Vista 起支持），保留透明通道；安装包图标是盾牌从盒子中升起的
    合成图，与应用图标同色系，应用主图改动后需按同一版式重做安装包主图；
    向导图按 Inno Setup 的缩放档位输出 24 位 BMP，白底以贴合向导页背景。
    macOS：macOS 26 起走分层图标 AppIcon.icon，本脚本只出其中的扁平图形，底色与材质由
    icon.json 描述、系统渲染；AppIcon.appiconset 是 macOS 25 及以下的回退，白底画满整块画布、
    只裁四角圆角，留白或透明底会被系统缩小塞进灰色方块；菜单栏 MenuBarIcon.imageset 是透明底
    纯图形，与 Windows / Linux 托盘同一张；Android：按 mipmap 密度输出 Android 7 用的整图，
    以及 Android 8 起自适应图标的前景层与单色层（白底由 mipmap-anydpi-v26/ic_launcher.xml 指定），
    并生成 Android TV 主屏 banner（`drawable-*/ic_banner.png`，xhdpi 为 320×180）；
    Linux：按 hicolor 档位输出，随 deb 装进 /usr/share/icons。
    Apple 原生（ECYCloud/）：AppIcon.appiconset 的 macOS 档位与 Flutter macOS 同图，iOS 用白底画满整块画布、不带透明通道的主图
    （App Store 拒收带 alpha 的 iOS 图标，圆角由系统遮罩）；
    tvOS 的 TVAppIcon.brandassets 输出纯色背景层、图形前景层与 Top Shelf 横幅（与 Android TV banner 同版式）；
    visionOS 的 VisionAppIcon.solidimagestack 按同一底色与占比输出 1024 px 背景层与前景层。
#>
[CmdletBinding()]
param(
    [string]$Source,
    [string]$Output,
    [string]$WizardDir,
    [string]$InstallerSource,
    [string]$InstallerOutput
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir

if (-not $Source) { $Source = Join-Path $rootDir 'assets\icon\app_icon.png' }
if (-not $Output) { $Output = Join-Path $rootDir 'app\windows\runner\resources\app_icon.ico' }
if (-not $WizardDir) { $WizardDir = Join-Path $scriptDir 'installer\wizard' }
if (-not $InstallerSource) { $InstallerSource = Join-Path $rootDir 'assets\icon\installer_icon.png' }
if (-not $InstallerOutput) { $InstallerOutput = Join-Path $scriptDir 'installer\installer_icon.ico' }

foreach ($path in @($Source, $InstallerSource)) {
    if (-not (Test-Path $path)) {
        throw "未找到主图：$path"
    }
}

$flutterIcon = Join-Path $rootDir 'app\assets\app_icon.png'
Copy-Item -LiteralPath $Source -Destination $flutterIcon -Force

function New-Square {
    param(
        [System.Drawing.Image]$Image,
        [int]$Size,
        [System.Drawing.Color]$Background,
        [System.Drawing.Imaging.PixelFormat]$Format
    )

    $bitmap = New-Object System.Drawing.Bitmap($Size, $Size, $Format)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
        $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.Clear($Background)
        $graphics.DrawImage($Image, (New-Object System.Drawing.Rectangle(0, 0, $Size, $Size)))
    }
    finally {
        $graphics.Dispose()
    }
    return $bitmap
}

function Save-Banner {
    param(
        [System.Drawing.Image]$Image,
        [int]$BannerWidth,
        [int]$BannerHeight,
        [string]$Path,
        [string]$Label,
        [System.Drawing.Imaging.PixelFormat]$Format = [System.Drawing.Imaging.PixelFormat]::Format32bppArgb
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    $bitmap = New-Object System.Drawing.Bitmap($BannerWidth, $BannerHeight, $Format)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
        $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $graphics.Clear($bannerColor)
        $iconSize = [int][Math]::Floor($BannerHeight * 0.48)
        $iconTop = [int][Math]::Floor($BannerHeight * 0.14)
        $iconLeft = [int][Math]::Floor(($BannerWidth - $iconSize) / 2)
        $graphics.DrawImage($Image, (New-Object System.Drawing.Rectangle($iconLeft, $iconTop, $iconSize, $iconSize)))
        $fontSize = [Math]::Max(10, [int][Math]::Floor($BannerHeight * 0.13))
        $font = New-Object System.Drawing.Font('Segoe UI', $fontSize, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $textFormat = New-Object System.Drawing.StringFormat
        $textFormat.Alignment = [System.Drawing.StringAlignment]::Center
        $textFormat.LineAlignment = [System.Drawing.StringAlignment]::Center
        $textTop = [int]($iconTop + $iconSize)
        $textRect = New-Object System.Drawing.RectangleF(0, $textTop, $BannerWidth, ($BannerHeight - $textTop))
        try {
            $graphics.DrawString($Label, $font, $brush, $textRect, $textFormat)
        }
        finally {
            $textFormat.Dispose()
            $brush.Dispose()
            $font.Dispose()
        }
    }
    finally {
        $graphics.Dispose()
    }
    try {
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

function Save-MacPng {
    param(
        [System.Drawing.Image]$Image,
        [int]$Size,
        [string]$Path
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    $bitmap = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $shape = $null
    $brush = $null
    try {
        $graphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
        $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.Clear([System.Drawing.Color]::Transparent)
        $diameter = [single][Math]::Min($Size, [Math]::Max(2, $Size * 0.4474))
        $shape = New-Object System.Drawing.Drawing2D.GraphicsPath
        $shape.AddArc(0, 0, $diameter, $diameter, 180, 90)
        $shape.AddArc(($Size - $diameter), 0, $diameter, $diameter, 270, 90)
        $shape.AddArc(($Size - $diameter), ($Size - $diameter), $diameter, $diameter, 0, 90)
        $shape.AddArc(0, ($Size - $diameter), $diameter, $diameter, 90, 90)
        $shape.CloseFigure()
        $brush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
        $graphics.FillPath($brush, $shape)
        $graphics.SetClip($shape)
        $graphics.DrawImage($Image, (New-Object System.Drawing.Rectangle(0, 0, $Size, $Size)))
    }
    finally {
        if ($brush) { $brush.Dispose() }
        if ($shape) { $shape.Dispose() }
        $graphics.Dispose()
    }
    try {
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

# Icon Composer 图层：画布固定 1024，图形按占比居中缩放，四周留白由系统的圆角遮罩吃掉。
# 底色、圆角、高光、阴影都由 icon.json 交给系统渲染，这里只出扁平图形。
function Save-IconLayerPng {
    param(
        [System.Drawing.Image]$Image,
        [int]$Size,
        [double]$Coverage,
        [string]$Path,
        [int]$Height = $Size,
        [System.Drawing.Imaging.ImageAttributes]$Attributes
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    $bitmap = New-Object System.Drawing.Bitmap($Size, $Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
        $graphics.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $graphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.Clear([System.Drawing.Color]::Transparent)
        $inner = [int][Math]::Round($Height * $Coverage)
        $left = [int][Math]::Round(($Size - $inner) / 2)
        $top = [int][Math]::Round(($Height - $inner) / 2)
        $rect = New-Object System.Drawing.Rectangle($left, $top, $inner, $inner)
        if ($Attributes) {
            $graphics.DrawImage($Image, $rect, 0, 0, $Image.Width, $Image.Height, [System.Drawing.GraphicsUnit]::Pixel, $Attributes)
        }
        else {
            $graphics.DrawImage($Image, $rect)
        }
    }
    finally {
        $graphics.Dispose()
    }
    try {
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

# tvOS 图标背景层必须不透明
function Save-SolidPng {
    param(
        [int]$Width,
        [int]$Height,
        [System.Drawing.Color]$Color,
        [string]$Path
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    $bitmap = New-Object System.Drawing.Bitmap($Width, $Height, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.Clear($Color)
    }
    finally {
        $graphics.Dispose()
    }
    try {
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

function Save-Png {
    param(
        [System.Drawing.Image]$Image,
        [int]$Size,
        [string]$Path,
        [System.Drawing.Color]$Background = [System.Drawing.Color]::Transparent
    )

    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    $bitmap = New-Square -Image $Image -Size $Size `
        -Background $Background `
        -Format ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $bitmap.Dispose()
    }
}

function Save-Ico {
    param(
        [System.Drawing.Image]$Image,
        [int[]]$Sizes,
        [string]$Path
    )

    $payloads = New-Object 'System.Collections.Generic.List[byte[]]'
    foreach ($size in $Sizes) {
        $bitmap = New-Square -Image $Image -Size $size `
            -Background ([System.Drawing.Color]::Transparent) `
            -Format ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $stream = New-Object System.IO.MemoryStream
        try {
            $bitmap.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
            $payloads.Add($stream.ToArray())
        }
        finally {
            $stream.Dispose()
            $bitmap.Dispose()
        }
    }

    $file = [System.IO.File]::Create($Path)
    $writer = New-Object System.IO.BinaryWriter($file)
    try {
        $writer.Write([uint16]0)
        $writer.Write([uint16]1)
        $writer.Write([uint16]$Sizes.Count)

        # ICONDIRENTRY 定长 16 字节，图像数据紧随目录
        $offset = 6 + 16 * $Sizes.Count
        for ($i = 0; $i -lt $Sizes.Count; $i++) {
            $size = $Sizes[$i]
            # 256 在单字节字段里记作 0
            $writer.Write([byte]($size % 256))
            $writer.Write([byte]($size % 256))
            $writer.Write([byte]0)
            $writer.Write([byte]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([uint32]$payloads[$i].Length)
            $writer.Write([uint32]$offset)
            $offset += $payloads[$i].Length
        }

        foreach ($payload in $payloads) {
            $writer.Write($payload)
        }
    }
    finally {
        $writer.Dispose()
        $file.Dispose()
    }
}

$sizes = @(16, 20, 24, 32, 48, 64, 128, 256)
# Inno Setup 7 向导小图区域：100/125/150/175/200/225/250% 依次为前七档，挑面积最接近的再拉伸；192 供更高缩放
$wizardSizes = @(58, 77, 97, 116, 124, 143, 159, 192)
# 与 app/macos/Runner/Assets.xcassets/AppIcon.appiconset/Contents.json 的档位一致
$macSizes = @(16, 32, 64, 128, 256, 512, 1024)
# 菜单栏按 18pt 画，1x / 2x 与 MenuBarIcon.imageset/Contents.json 的 filename 一致
$macMenuBarSizes = @(18, 36)
$linuxSizes = @(16, 32, 48, 64, 128, 256)
$androidSizes = [ordered]@{ mdpi = 48; hdpi = 72; xhdpi = 96; xxhdpi = 144; xxxhdpi = 192 }
# 自适应图标画布 108dp，桌面圆形遮罩只保证直径 66dp 内可见；盾牌上角离中心约 0.54 倍边长，占比超过 0.56 会被切
$androidAdaptiveCoverage = 0.54
# 单色层只取 alpha：白色字母越白越透明，蓝色盾身保持不透明，系统主题图标据此着色
$androidMonochrome = New-Object System.Drawing.Imaging.ColorMatrix
$androidMonochrome.Matrix00 = 0
$androidMonochrome.Matrix11 = 0
$androidMonochrome.Matrix22 = 0
$androidMonochrome.Matrix40 = 1
$androidMonochrome.Matrix41 = 1
$androidMonochrome.Matrix42 = 1
$androidMonochrome.Matrix03 = -1.5
$androidMonochrome.Matrix33 = 1.5
$androidMonochromeAttributes = New-Object System.Drawing.Imaging.ImageAttributes
$androidMonochromeAttributes.SetColorMatrix($androidMonochrome)
# Android TV banner：官方规格是 xhdpi 320×180，其余密度按 160dpi 基线等比
$androidBanners = @(
    @{ Density = 'mdpi'; Width = 160; Height = 90 }
    @{ Density = 'hdpi'; Width = 240; Height = 135 }
    @{ Density = 'xhdpi'; Width = 320; Height = 180 }
    @{ Density = 'xxhdpi'; Width = 480; Height = 270 }
    @{ Density = 'xxxhdpi'; Width = 640; Height = 360 }
)
$bannerColor = [System.Drawing.Color]::FromArgb(255, 47, 107, 255)
$stringsFile = Join-Path $rootDir 'app\android\app\src\main\res\values\strings.xml'
$bannerLabel = 'ECY Cloud'
if (Test-Path $stringsFile) {
    $match = Select-String -Path $stringsFile -Pattern '<string name="app_name">([^<]+)</string>'
    if ($match) {
        $bannerLabel = $match.Matches[0].Groups[1].Value
    }
}

$macIconDir = Join-Path $rootDir 'app\macos\Runner\Assets.xcassets\AppIcon.appiconset'
$macMenuBarDir = Join-Path $rootDir 'app\macos\Runner\Assets.xcassets\MenuBarIcon.imageset'
$macGlassDir = Join-Path $rootDir 'app\macos\Runner\AppIcon.icon'
# 主图铺满画布会略顶圆角遮罩，收 8% 留一圈边
$macGlassCoverage = 0.92
$androidResDir = Join-Path $rootDir 'app\android\app\src\main\res'
$appleAssetsDir = Join-Path $rootDir 'ECYCloud\ECYCloud\Assets.xcassets'
$appleIconDir = Join-Path $appleAssetsDir 'AppIcon.appiconset'
$tvIconDir = Join-Path $appleAssetsDir 'TVAppIcon.brandassets'
$visionIconDir = Join-Path $appleAssetsDir 'VisionAppIcon.solidimagestack'
# 与 TVAppIcon.brandassets 各 Contents.json 的 filename 一致
$tvIconStacks = @(
    @{ Stack = 'App Icon.imagestack'; Sizes = @(@(400, 240), @(800, 480)) }
    @{ Stack = 'App Icon - App Store.imagestack'; Sizes = @(, @(1280, 768)) }
)
$tvTopShelves = @(
    @{ Set = 'Top Shelf Image.imageset'; Sizes = @(@(1920, 720), @(3840, 1440)) }
    @{ Set = 'Top Shelf Image Wide.imageset'; Sizes = @(@(2320, 720), @(4640, 1440)) }
)
$tvIconCoverage = 0.62
$linuxIconDir = Join-Path $scriptDir 'installer\linux\icons'

$master = [System.Drawing.Image]::FromFile($Source)

try {
    Save-Ico -Image $master -Sizes $sizes -Path $Output

    New-Item -ItemType Directory -Force -Path $WizardDir | Out-Null
    foreach ($size in $wizardSizes) {
        $bitmap = New-Square -Image $master -Size $size `
            -Background ([System.Drawing.Color]::White) `
            -Format ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        try {
            $bitmap.Save((Join-Path $WizardDir "shield-$size.bmp"), [System.Drawing.Imaging.ImageFormat]::Bmp)
        }
        finally {
            $bitmap.Dispose()
        }
    }

    foreach ($size in $macSizes) {
        foreach ($dir in @($macIconDir, $appleIconDir)) {
            Save-MacPng -Image $master -Size $size -Path (Join-Path $dir "app_icon_$size.png")
        }
    }
    $iosIcon = New-Square -Image $master -Size 1024 `
        -Background ([System.Drawing.Color]::White) `
        -Format ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    try {
        $iosIcon.Save((Join-Path $appleIconDir 'app_icon_ios.png'), [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        $iosIcon.Dispose()
    }
    foreach ($stack in $tvIconStacks) {
        foreach ($size in $stack.Sizes) {
            $name = "$($size[0])x$($size[1]).png"
            Save-IconLayerPng -Image $master -Size $size[0] -Height $size[1] -Coverage $tvIconCoverage `
                -Path (Join-Path $tvIconDir "$($stack.Stack)\Front.imagestacklayer\Content.imageset\front_$name")
            Save-SolidPng -Width $size[0] -Height $size[1] -Color $bannerColor `
                -Path (Join-Path $tvIconDir "$($stack.Stack)\Back.imagestacklayer\Content.imageset\back_$name")
        }
    }
    Save-IconLayerPng -Image $master -Size 1024 -Coverage $tvIconCoverage `
        -Path (Join-Path $visionIconDir 'Front.solidimagestacklayer\Content.imageset\front_1024.png')
    Save-SolidPng -Width 1024 -Height 1024 -Color $bannerColor `
        -Path (Join-Path $visionIconDir 'Back.solidimagestacklayer\Content.imageset\back_1024.png')
    foreach ($shelf in $tvTopShelves) {
        foreach ($size in $shelf.Sizes) {
            Save-Banner -Image $master -BannerWidth $size[0] -BannerHeight $size[1] `
                -Path (Join-Path $tvIconDir "$($shelf.Set)\top_shelf_$($size[0])x$($size[1]).png") `
                -Label $bannerLabel -Format ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        }
    }
    foreach ($size in $macMenuBarSizes) {
        Save-Png -Image $master -Size $size -Path (Join-Path $macMenuBarDir "menu_bar_icon_$size.png")
    }
    Save-IconLayerPng -Image $master -Size 1024 -Coverage $macGlassCoverage `
        -Path (Join-Path $macGlassDir 'Assets\Shield.png')
    foreach ($size in $linuxSizes) {
        Save-Png -Image $master -Size $size -Path (Join-Path $linuxIconDir "$size.png")
    }
    foreach ($density in $androidSizes.Keys) {
        Save-Png -Image $master -Size $androidSizes[$density] `
            -Path (Join-Path $androidResDir "mipmap-$density\ic_launcher.png")
        $adaptiveSize = $androidSizes[$density] * 108 / 48
        Save-IconLayerPng -Image $master -Size $adaptiveSize -Coverage $androidAdaptiveCoverage `
            -Path (Join-Path $androidResDir "mipmap-$density\ic_launcher_foreground.png")
        Save-IconLayerPng -Image $master -Size $adaptiveSize -Coverage $androidAdaptiveCoverage `
            -Attributes $androidMonochromeAttributes `
            -Path (Join-Path $androidResDir "mipmap-$density\ic_launcher_monochrome.png")
    }
    foreach ($banner in $androidBanners) {
        Save-Banner -Image $master -BannerWidth ([int]$banner.Width) -BannerHeight ([int]$banner.Height) `
            -Path (Join-Path $androidResDir "drawable-$($banner.Density)\ic_banner.png") `
            -Label $bannerLabel
    }
}
finally {
    $master.Dispose()
    $androidMonochromeAttributes.Dispose()
}

$installerMaster = [System.Drawing.Image]::FromFile($InstallerSource)
try {
    Save-Ico -Image $installerMaster -Sizes $sizes -Path $InstallerOutput
}
finally {
    $installerMaster.Dispose()
}

Write-Host "登录页图标已复制：$flutterIcon"
Write-Host "图标已生成：$Output（$($sizes -join '/') px，$([math]::Round((Get-Item $Output).Length / 1KB, 1)) KB）"
Write-Host "安装包图标已生成：$InstallerOutput（$($sizes -join '/') px）"
Write-Host "向导图已生成：$WizardDir（$($wizardSizes -join '/') px）"
Write-Host "macOS 图标已生成：$macIconDir（$($macSizes -join '/') px）"
Write-Host "macOS 菜单栏图标已生成：$macMenuBarDir（$($macMenuBarSizes -join '/') px）"
Write-Host "macOS 分层图标图形已生成：$macGlassDir（1024 px，占比 $macGlassCoverage）"
Write-Host "Linux 图标已生成：$linuxIconDir（$($linuxSizes -join '/') px）"
Write-Host "Android 图标已生成：$androidResDir（$($androidSizes.Values -join '/') px，自适应前景层与单色层 108dp，占比 $androidAdaptiveCoverage）"
Write-Host "Android TV banner 已生成：$androidResDir（xhdpi 320x180）"
Write-Host "Apple 原生图标已生成：$appleIconDir（macOS $($macSizes -join '/') px，iOS 1024 px 白底不透明）"
Write-Host "tvOS 图标与 Top Shelf 已生成：$tvIconDir"
Write-Host "visionOS 分层图标已生成：$visionIconDir"
