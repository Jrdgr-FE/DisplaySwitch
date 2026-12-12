"""Integration check for an existing installation. Does not change display settings."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=25).stdout


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def verify():
    app = Path('/Applications/DisplaySwitch.app')
    binary = app / 'Contents/MacOS/DisplaySwitch'
    cli = Path.home() / '.local/bin/display-switch'
    config = Path.home() / '.config/display-switch'
    with (app / 'Contents/Info.plist').open('rb') as f:
        metadata = plistlib.load(f)
    version = metadata['CFBundleShortVersionString']
    require(cli.resolve() == binary, 'CLI 和安装路径不一致')
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    require(f'DisplaySwitch v{version})' in run(cli, '--help'), 'CLI 版本不匹配')
    for path in (config, config / 'state.json', config / 'control.sock'):
        stat = path.stat()
        require(stat.st_uid == os.getuid() and stat.st_mode & 0o077 == 0, f'访问权限异常 {path}')
    with (config / 'state.json').open() as f:
        state = json.load(f)
    count = len(state.get('locationProfiles') or {})
    unit = run(cli, '--unit-test')
    print(f"版本 {version} ({metadata['CFBundleVersion']})，验签、CLI、配置权限通过，保留 {count} 个工位")
    print('离线测试通过', unit.count('  ✅'))
    print(run(cli, '--self-test-all').rstrip())
    reports = [json.loads(run(cli, 'doctor', '--json')) for _ in range(2)]
    pid = int((config / 'gui.lock').read_text())
    require(all(r['version'] == version and r['pid'] == pid for r in reports), '常驻版本或 PID 不一致')
    require(run('/usr/bin/pgrep', '-fx', binary).split() == [str(pid)], '常驻进程数量异常')
    latest = reports[-1]
    screens = latest['screens']
    require(len({s['id'] for s in screens}) == len(screens), '发现重复屏号')
    require(all(s['binding'] in ('native', 'inactive') for s in screens if s['builtin']), '内屏分配到 DDC 总线')
    pipes = [s['pipe'] for s in screens if s['binding'] in ('pipe', 'pipe+edid')]
    require(len(set(pipes)) == len(pipes), '多屏指向同一硬件写入通道')
    power = json.loads(run(cli, 'power', '--json'))
    require(power['combinedTicks'] <= min(power['sensorTicks'], power['watchdogTicks']), '定时计数异常')
    require(power['sensorInterval'] in (0, 1.5, 4, 8, 16, 30) and
            power['watchdogInterval'] in (0, 8, 30), '出现意外的定时周期')
    print('硬件路由', [(s['id'], s['binding'], s.get('pipe')) for s in screens], '定时器计数检查通过')
    require(latest['sleeping'] or latest['active'], '没有点亮的屏幕')
    print('常驻进程与诊断回读通过，后台亮度键', latest['mediaKeys'])
    for row in latest['backlights']:
        print(row['name'], row['mode'], row['sliderPercent'], row.get('targetPercent'),
              row.get('measuredPercent'), row['result'])
        require(row['result'] != 'mismatch', '硬件背光与应用设置不一致')


if __name__ == '__main__':
    try:
        verify()
    except subprocess.CalledProcessError as exc:
        print(exc.stdout, exc.stderr, file=sys.stderr)
        raise
