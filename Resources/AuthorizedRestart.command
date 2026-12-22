#!/bin/sh
set -eu
# This file is opened locally in Apple's Terminal. No arguments or secrets from the app.
if [ "$#" -ne 0 ] || [ ! -t 0 ] || [ ! -t 1 ]; then exit 64; fi
/usr/bin/printf '%s\n' 'DeskBlend · 仅本次授权重启' \
    '请先保存文件。授权后这台 Mac 将立即重启，期间 FileVault 保护会暂时降低。' \
    '系统会在终端内请求本机认证。不要在此确认行输入任何密码。'
/usr/bin/printf '%s' '输入 RESTART 并回车以继续，直接回车取消  '
IFS= read -r confirmation
if [ "$confirmation" != 'RESTART' ]; then exit 0; fi
unset confirmation
exec /usr/bin/sudo -k -- /usr/bin/fdesetup authrestart
