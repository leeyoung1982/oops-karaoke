#!/bin/bash
# 重新编译并安装 oOps karaoke.app 到“应用程序”文件夹
# （改了 Sources/main.swift 或 web/ 里的文件之后运行；运行前先退出正在运行的 oOps karaoke）
# 在系统临时目录里编译和签名，再覆盖安装，不删除任何东西
# 图标：改 make-icon.swift 后重新生成 AppIcon.png，再转成 AppIcon.icns 和 web/oops.png
set -e
cd "$(dirname "$0")"
APP="${TMPDIR:-/tmp/}oopsktv-build/oOps karaoke.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 Sources/main.swift -o "$APP/Contents/MacOS/HomeKTV"
cp Info.plist "$APP/Contents/Info.plist"
cp web/index.html web/oops.png web/oops-head.svg "$APP/Contents/Resources/"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
xattr -cr "$APP"
codesign --force -s - "$APP"
ditto --norsrc "$APP" "/Applications/oOps karaoke.app"
touch "/Applications/oOps karaoke.app"
echo "已安装到 /Applications/oOps karaoke.app"
