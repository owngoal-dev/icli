#!/usr/bin/env python3
"""tvOS acceptance tests through a vphone guest's control socket.

Run on the Mac hosting the VM beside .build/icli-tvos and .build/tvos-fixtures:
    python3 scripts/tvos-acceptance.py --vm tvhd [--respring]
"""
import argparse, json, plistlib, re, runpy, socket, tempfile, time, traceback
from contextlib import ExitStack
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_ACC = runpy.run_path(str(Path(__file__).with_name('acceptance.py')))
chk, poll, run_probes, PROBE_TAIL = _ACC['chk'], _ACC['poll'], _ACC['run_probes'], _ACC['PROBE_TAIL']
WORK, APPS = '/var/root/icli-acceptance', '/var/mobile/icli-tvtest'
BINARY, APP = WORK + '/icli', APPS + '/IcliTVTestHost.app'
TEST_APP, CONTAINER_APP = 'dev.owngoal.icli.TVTestHost', 'dev.owngoal.icli.TVTestHost.Container'
LABEL, SCREEN_SAVER, SELECT, DOWN, MENU = 'dev.owngoal.icli.tvtest.kickstart', 'com.apple.IdleScreen', '65', '67', '70'
CASES = []

def case(name):
    def register(fn): CASES.append((name, fn)); return fn
    return register

class Guest:
    def __init__(self, vm):
        self.socket, self.trace, self.defer = Path(f'~/.vphone/machines/{vm}/vphone.sock').expanduser(), [], None
    def call(self, request, timeout=600):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout); conn.connect(str(self.socket)); conn.sendall((json.dumps(request) + '\n').encode())
            data = b''
            while chunk := conn.recv(1 << 20):
                data += chunk
                try: return json.loads(data)
                except ValueError: continue
        return json.loads(data)
    def push(self, local, path, mode='644'):
        r = self.call({'t': 'push', 'local': str(Path(local).resolve()), 'path': path, 'mode': mode})
        assert r.get('ok'), f'push {local} -> {path}: {r}'
    def proc(self, program, args, stdin='', timeout=180):
        src = f'proc.run({json.dumps(program)}, {json.dumps(args)}, {json.dumps(stdin)})'
        r = self.call({'t': 'rpc', 'method': 'script.eval', 'params': {'source': src, 'timeout': timeout}}, timeout + 30)
        val = (r.get('result') or {}).get('result')
        run = json.loads(val) if isinstance(val, str) else val
        assert isinstance(run, dict), f'{program} {args}: no result: {r}'; return run
    def cli(self, *args, expected=0, stdin=''):
        run = self.proc(BINARY, list(args), stdin)
        self.trace.append({'args': list(args), 'status': run.get('status'), 'stdout': run.get('stdout', '')[:4000], 'stderr': run.get('stderr', '')[:1000]})
        if expected is not None and run.get('status') != expected:
            raise AssertionError(f"icli {' '.join(args)} exited {run.get('status')} (signal {run.get('signal')}), expected {expected}: {run.get('stdout', '')[:500]} {run.get('stderr', '')[:300]}")
        try: return json.loads(run.get('stdout', ''))
        except ValueError: return run.get('stdout', '')
    def sub(self, *prefix): return lambda *a, **kw: self.cli(*prefix, *a, **kw)
    def read(self, path): return self.cli('fs', 'read', path)['content']
    def wait_for(self, text, timeout=8): return self.cli('ui', 'wait', text, '--timeout', str(timeout))
    def press(self, usage): self.cli('input', 'hid', '12', usage); time.sleep(0.8)
    def poll(self, check, seconds=10): return poll(check, seconds, 0.5)

@case('environment')
def environment(g):
    assert re.fullmatch(r'\d+\.\d+\.\d+', g.cli('--version').strip())
    assert chk(g.cli('env', 'info'), layout=None, euid=0)['external_tools_used'] in ({}, [])
    dev, sc = g.cli('device', 'info'), g.cli('screen', 'info')
    assert dev['model'].startswith('AppleTV') and dev['battery']['fraction'] == -1 and sc['width'] > sc['height'] > 0, (dev, sc)
@case('read_only_commands')
def read_only_commands(g):
    for cmd in (
        'button wake', 'device jetsam', 'device brightness get', 'device volume get', 'device rotation get', 'device rotation lock get',
        'device network', 'device ioreg', 'device display modes', 'device display hardware', 'device input-devices',
        'device accessibility get', 'location services get', 'device low-power get', 'device timezone get', 'screen describe', 'app search Settings',
        'app schemes', 'app binary com.apple.TVSettings', 'app data com.apple.TVSettings', 'fs ls /System/Library/CoreServices',
        'fs find /System/Library/CoreServices SystemVersion', 'fs plist /System/Library/CoreServices/SystemVersion.plist',
        'log syslog --seconds 2 --max-lines 20', 'log crashes', 'pkg repos', 'pkg tweaks', 'sb system-apps get',
        'svc print-disabled', 'svc print com.apple.lsd', 'svc paths /System/Library/LaunchDaemons/com.apple.lsd.plist',
        'svc getenv PATH', 'sec keychain list --group icli.test', 'sec keychain database',
        'prefs read .GlobalPreferences AppleLanguages', 'notify get com.apple.springboard.lockstate',
    ): g.cli(*cmd.split())
    assert g.cli('pkg', 'compare', '1.0', '1.0.1')['relation'] == 'lt'
    assert {'com.apple.TVSettings', 'com.apple.HeadBoard', 'com.apple.PineBoard'} <= {a['bundle_id'] for a in g.cli('app', 'list')['apps']}
    chk(g.cli('app', 'frontmost'), verified=True, source='runningboard')
    assert g.cli('app', 'running')['source'] == 'runningboard' and g.cli('app', 'info', 'com.apple.TVSettings')['bundle_path'] == '/Applications/TVSettings.app'
    assert g.cli('app', 'handlers', 'http')['count'] >= 1 and g.cli('svc', 'list')['count'] > 100
    dump = g.cli('svc', 'dump'); assert dump['described'] == dump['count'] and not dump['errors'], dump['errors']
    assert chk(g.cli('svc', 'status', 'com.apple.PineBoard'), loaded=True, running=True)['pid'] > 0 and g.cli('proc', 'list', '--filter', 'PineBoard')['count'] == 1
    shot = g.cli('screen', 'shot', '--output', WORK + '/shot.jpg')
    assert shot['width'] == g.cli('screen', 'info')['width'] and shot['bytes'] > 10000 and g.cli('tests')['failed'] == 0, shot
@case('unavailable_on_tvos')
def unavailable_on_tvos(g):
    for cmd in (
        'clipboard get', 'clipboard set x', 'screen tap 10 10', 'screen double-tap 10 10', 'screen long-press 10 10',
        'screen swipe --from-x 10 --from-y 10 --to-x 20 --to-y 20', 'screen drag --points [{"x":10,"y":10},{"x":20,"y":20}]',
        'screen touch down 10 10', 'screen click 10 10', 'screen scroll 10 10', 'ui tap anything',
        'screen two-finger-touch down 10 10 20 20', 'device unlock', 'device auto-lock get', 'device auto-lock set 60', 'fs save-to-files /etc/hosts',
        'device rotation set 0', 'device rotation lock set on', 'app network get com.apple.TVSettings',
    ): assert g.cli(*cmd.split(), expected=1)['error'] == 'unavailable', cmd
@case('launchd_lifecycle')
def launchd_lifecycle(g, fixtures):
    svc, daemon, state, plist = g.sub('svc'), WORK + '/kickstart-daemon', WORK + '/kickstart.state', WORK + f'/{LABEL}.plist'
    g.push(fixtures / 'kickstart-daemon-1', daemon, '755')
    with tempfile.NamedTemporaryFile(suffix='.plist') as local:
        local.write(plistlib.dumps({'Label': LABEL, 'ProgramArguments': [daemon, state], 'RunAtLoad': False, 'KeepAlive': False}))
        local.flush(); g.push(local.name, plist)
    for a in (('unsetenv', 'ICLI_TVTEST'), ('enable', LABEL), ('bootout', plist)): g.defer(svc, *a, expected=None)
    assert not svc('paths', plist)['errors'] and svc('bootstrap', plist)['loaded']
    st = svc('status', LABEL); assert st['loaded'] and not st.get('running') and svc('start', LABEL)['accepted'], st
    running = g.poll(lambda: (s := svc('status', LABEL)).get('running') and s); assert running and running['pid'] > 0, running
    first = g.poll(lambda: g.read(state).strip()); assert first == f"1 {running['pid']}", first
    g.push(fixtures / 'kickstart-daemon-2', daemon + '.new', '755')
    g.cli('fs', 'rm', daemon, '--force'); g.cli('fs', 'move', daemon + '.new', daemon)
    svc('kickstart', LABEL); assert g.read(state).strip() == first
    restarted = svc('kickstart', '--kill', LABEL); assert restarted['pid'] and restarted['pid'] != running['pid'], restarted
    assert g.poll(lambda: g.read(state).strip() == f"2 {restarted['pid']}")
    svc('kill', 'KILL', LABEL); assert g.poll(lambda: not svc('status', LABEL).get('running'))
    assert not svc('disable', LABEL)['enabled'] and LABEL in json.dumps(svc('print-disabled')) and svc('enable', LABEL)['enabled']
    for a, k, v in ((('bootout', plist), 'loaded', False), (('status', LABEL), 'loaded', False), (('load', plist), 'loaded', True),
                    (('unload', plist), 'loaded', False), (('bootstrap', plist), 'loaded', True)): assert bool(svc(*a)[k]) is v, a
    svc('remove', LABEL); assert g.poll(lambda: not svc('status', LABEL)['loaded'])
    assert svc('setenv', 'ICLI_TVTEST', 'tv')['verified'] and svc('getenv', 'ICLI_TVTEST')['value'] == 'tv'
    assert svc('unsetenv', 'ICLI_TVTEST')['verified'] and not svc('getenv', 'ICLI_TVTEST')['exists']
@case('uicache_register_launch_refresh')
def uicache_register_launch_refresh(g, fixtures):
    app, fs = g.sub('app'), g.sub('fs')
    for p in (APPS, APP): fs('mkdir', p, expected=None)
    for name, mode in (('Info.plist', '644'), ('IcliTVTestHost', '755')): g.push(fixtures / 'IcliTVTestHost.app' / name, f'{APP}/{name}', mode)
    g.defer(fs, 'rm', APPS, '--recursive', '--force', expected=None); g.defer(app, 'unregister', APP, '--force', expected=None); g.defer(app, 'kill', '--force', TEST_APP, expected=None)
    reg = chk(app('register', APP), registered=True, type='User')  # PineBoard disables unprovisioned system apps.
    assert reg['data_path'] and 'group.dev.owngoal.icli.tvtest' in reg['group_containers'], reg
    ref_has = lambda k: any(p.endswith('/IcliTVTestHost.app') for p in app('refresh', '--directory', APPS)[k])
    assert ref_has('unchanged') and TEST_APP in [a['bundle_id'] for a in app('handlers', 'icli-tvtest')['apps']] and app('launch', TEST_APP)['frontmost']
    chk(app('frontmost'), bundle_id=TEST_APP, verified=True)
    assert {'screen.title', 'status', 'button.press', 'input.text'} <= {e['identifier'] for e in g.cli('ui', 'tree')['elements']}
    g.wait_for('Ready'); g.press(SELECT); g.wait_for('Pressed'); g.press(DOWN); g.press(SELECT)
    g.cli('input', 'type', 'icli tv'); g.cli('input', 'key', 'return'); g.wait_for('Typed: icli tv')
    for cmd in (('app', 'open', 'icli-tvtest://app'), ('url', 'open', 'icli-tvtest://url'), ('app', 'open', 'icli-tvtest://bundle', '--bundle', TEST_APP)):
        g.cli(*cmd); g.wait_for('Opened ' + cmd[2])
    assert app('kill', '--force', TEST_APP)['pids'] and app('frontmost')['bundle_id'] != TEST_APP
    fs('plist-set', APP + '/Info.plist', 'CFBundleVersion', '"2"')
    assert ref_has('registered') and app('info', TEST_APP)['build'] == '2'
    fs('rm', APP, '--recursive', '--force'); assert ref_has('unregistered'); app('info', TEST_APP, expected=1)
@case('container_install')
def container_install(g, fixtures):
    app, ipa = g.sub('app'), WORK + '/IcliTVTestHostContainer.ipa'; g.push(fixtures / 'IcliTVTestHostContainer.ipa', ipa)
    g.defer(app, 'uninstall', CONTAINER_APP, '--force', expected=None)
    inst = chk(app('install', ipa, '--container'), bundle_id=CONTAINER_APP, registration='user')
    assert inst['bundle_container'].startswith('/private/var/containers/Bundle/Application/') and app('launch', CONTAINER_APP)['frontmost'], inst
    g.wait_for('Ready'); app('kill', '--force', CONTAINER_APP); app('uninstall', CONTAINER_APP, '--force'); app('info', CONTAINER_APP, expected=1)
@case('files_preferences_keychain')
def files_preferences_keychain(g):
    fs, prefs, kc, folder = g.sub('fs'), g.sub('prefs'), g.sub('sec', 'keychain'), WORK + '/files'
    g.defer(fs, 'rm', folder, '--recursive', '--force', expected=None)
    fs('mkdir', folder); fs('write', folder + '/a.txt', 'tvOS 中文 🌱'); assert fs('read', folder + '/a.txt')['content'] == 'tvOS 中文 🌱'
    fs('copy', folder + '/a.txt', folder + '/b.txt'); fs('move', folder + '/b.txt', folder + '/c.txt')
    assert fs('link', folder + '/a.txt', folder + '/l.txt')['resolved'].endswith('/a.txt')
    fs('chmod', folder + '/a.txt', '600'); fs('chown', folder + '/a.txt', '501:501')
    assert {e['name'] for e in fs('ls', folder)['entries']} == {'a.txt', 'c.txt', 'l.txt'}
    domain = 'dev.owngoal.icli.tvtest'
    assert prefs('write', domain, 'Count', '42', '--type', 'int')['value'] == 42 and prefs('read', domain, 'Count')['value'] == 42
    assert prefs('delete', domain, 'Count')['removed'] and g.cli('notify', 'post', domain, '--state', '7')['delivered']
    sel = ('--group', 'icli.test', '--service', 'tvtest', '--account', 'acceptance'); g.defer(kc, 'delete', *sel, '--force', expected=None)
    assert kc('add', *sel, '--data', 'one')['ok'] and kc('get', *sel)['count'] == 1
    kc('update', *sel, '--data', 'two'); assert kc('delete', *sel, '--force')['deleted']
@case('device_controls')
def device_controls(g):
    zone, vol = g.cli('device', 'timezone', 'get')['identifier'], g.cli('device', 'volume', 'get')['volume']
    g.defer(g.cli, 'device', 'volume', 'set', str(vol), expected=None); g.defer(g.cli, 'device', 'timezone', 'set', zone, expected=None)
    assert g.cli('device', 'timezone', 'set', 'America/New_York')['identifier'] == 'America/New_York'
    assert abs(g.cli('device', 'volume', 'set', '0.3')['volume'] - 0.3) < 0.01
    assert g.cli('button', 'volume-up')['method'] in ('hid', 'audio_control')
    assert g.cli('net', 'capture', '--seconds', '1', '--output', WORK + '/capture.pcap')['interface']
@case('screen_saver')
def screen_saver(g):
    g.cli('button', 'wake')
    assert any((g.press(MENU), g.poll(lambda: g.cli('app', 'frontmost')['bundle_id'] == SCREEN_SAVER, 3))[1] for _ in range(4)), g.cli('app', 'frontmost')
    chk(g.cli('app', 'frontmost'), verified=True, source='runningboard'); chk(g.cli('button', 'wake'), locked=False, screen_off=False)
    chk(g.cli('app', 'frontmost'), bundle_id='com.apple.HeadBoard', verified=True)
@case('probe')
def probe(g):
    run_probes(g.cli, (
        ('1 + 2', True, '3', None), ("ObjC.use('NSProcessInfo').processInfo().processName()", True, True, None),
        ("console.log('tv probe'); 7", True, '7', 'tv probe\n'), ("api('env.info').spawns_processes", True, 'false', None),
        ("api('svc.list').count > 100", True, 'true', None), ("api('device.info').model", True, lambda s: 'AppleTV' in s, None),
        ("ObjC.use('NSProcessInfo').processInfo().operatingSystemVersionString()", True, True, None),
        ("throw new Error('tvboom')", False, 'tvboom', None), *PROBE_TAIL,
    ), missing=True)
@case('respring')
def respring(g):
    before = g.cli('svc', 'status', 'com.apple.PineBoard')['pid']
    assert chk(g.cli('sb', 'respring'), restarted=True)['pid'] != before
    g.cli('button', 'wake'); assert g.poll(lambda: g.cli('app', 'frontmost')['verified'], 20)

def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for fl, kw in (('--vm', dict(default='tvhd')), ('--binary', dict(type=Path, default=ROOT / '.build/icli-tvos')),
                   ('--fixtures', dict(type=Path, default=ROOT / '.build/tvos-fixtures')), ('--respring', dict(action='store_true', help='Also restart PineBoard.')),
                   ('--report', dict(type=Path, default=ROOT / '.build/tvos-acceptance.json')), ('--case', dict(action='append', help='Run only this case (repeatable).'))):
        p.add_argument(fl, **kw)
    args = p.parse_args(); g, results = Guest(args.vm), []; g.push(args.binary, BINARY, '755')
    for name, fn in CASES:
        if (name == 'respring' and not args.respring) or (args.case and name not in args.case): continue
        t0 = time.time()
        try:
            with ExitStack() as stack:
                g.defer = stack.callback
                fn(g, args.fixtures) if fn.__code__.co_argcount == 2 else fn(g)
            results.append({'case': name, 'passed': True, 'seconds': round(time.time() - t0, 1)}); print(f'PASS {name}')
        except Exception as e:
            results.append({'case': name, 'passed': False, 'error': f'{type(e).__name__}: {e}', 'traceback': traceback.format_exc()})
            print(f'FAIL {name}: {type(e).__name__}: {str(e)[:600]}')
    passed, dev = sum(r['passed'] for r in results), g.cli('device', 'info')
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps({'vm': args.vm, 'model': dev.get('model'), 'os': dev.get('ios_version'), 'passed': passed, 'total': len(results), 'results': results, 'trace': g.trace}, indent=1, ensure_ascii=False) + '\n')
    print(f'{passed}/{len(results)} passed on {dev.get("model")} tvOS {dev.get("ios_version")}; report {args.report}')
    raise SystemExit(0 if passed == len(results) else 1)

if __name__ == '__main__': main()
