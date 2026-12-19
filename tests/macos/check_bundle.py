"""校验实际交付的应用，不启动被控端。用法为 check_bundle.py 路径 版本号。"""
import os
import plistlib
import sys
from pathlib import Path


def check_bundle(app, version):
    contents = app / 'Contents'
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    expected = {
        'CFBundleIdentifier': 'com.ifccod.lanremote',
        'CFBundleName': 'LanRemote',
        'CFBundleDisplayName': 'CC 远程',
        'CFBundleExecutable': 'LanRemote',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': version,
    }
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f'{key} = {info.get(key)!r}, 预期为 {value!r}')
    binary = 'Contents/MacOS/LanRemote'
    if app.name not in ('LanRemote.app', 'CC远程.app') or not (app / binary).is_file() or not os.access(app / binary, os.X_OK):
        raise ValueError(f'应用名称或可执行文件异常 {app}')
    label = 'com.ifccod.lanremote.daemon'
    path = contents / 'Library' / 'LaunchDaemons' / f'{label}.plist'
    daemon = plistlib.loads(path.read_bytes())
    if (daemon['Label'], daemon['BundleProgram'], daemon['ProgramArguments']) != (label, binary, [binary, '--daemon']):
        raise ValueError(f'后台服务与应用不匹配 {path}')
    print(f'{app.name} {version} 应用和后台服务校验通过')


if __name__ == '__main__':
    check_bundle(Path(sys.argv[1]), sys.argv[2])
