#!/usr/bin/env python3
"""Device acceptance tests. Set ICLI_SSH_PASSWORD or use an SSH key.

The TestHost is a separate, test-only app and is not shipped in icli packages.
Results describe observed behavior; a command returning success is not an oracle.
"""
import argparse, base64, hashlib, json, os, plistlib, re, shlex, struct, subprocess, sys, tempfile, time, uuid, zlib
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLE, INSTALL_ID, PKG_ID = 'dev.owngoal.icli.TestHost', 'dev.owngoal.icli.InstallFixture', 'dev.owngoal.icli.installtest'
STATE, SB_PLIST = '/var/mobile/Library/Caches/icli-testhost/state.json', '/var/mobile/Library/Preferences/com.apple.springboard.plist'
DEB, IPA, MARKER = '/tmp/icli-install-fixture.deb', '/tmp/icli-install-fixture.ipa', '/var/mobile/Library/Caches/icli-install-test/marker.txt'
BINARIES = {'rootless': '/var/jb/usr/bin/icli', 'roothide': '/usr/bin/icli', 'rootful': '/usr/bin/icli'}  # RootHide shell sees jbroot as /
ARCHES = {'rootless': 'iphoneos-arm64', 'roothide': 'iphoneos-arm64e', 'rootful': 'iphoneos-arm'}
GROUPS = 'all runtime ax gestures input screen logs apps controls install packages security network system location reboot'.split()
PROBE_TAIL = (
    ("api('env.info', {n: NaN, d: new Date(0)}).spawns_processes", True, 'false', None),
    ("fs.stat('')", False, 'Invalid argument', None),
    ("console.log('kept'); console.log('\\ud83d'); 1", True, '1', 'kept\n\ufffd\n'),
    ("for (var i = 0; i < 20000; i++) ObjC.use('NSObject').alloc().init();var junk = []; for (var j = 0; j < 300000; j++) junk.push({j: j}); 'owned'", True, 'owned', None),
    ("ObjC.use('NSMutableArray').arrayWithObject_('x').enumerateObjectsUsingBlock_(function () {})", False, 'block argument', None),
    ("ObjC.use('NSObject').new()._isDeallocating()", True, 'false', None),
)
CASES = []

def case(name, group, tools, fixture=None):
    def register(fn):
        def wrapped(d):
            with ExitStack() as stack:
                d.defer = stack.callback
                if fixture: d.fixture('reset' if fixture is True else fixture)
                fn(d)
        CASES.append((name, group, tools, wrapped))
        return wrapped
    return register

def sha(data): return hashlib.sha256(data.read_bytes() if isinstance(data, Path) else data).hexdigest()
def tmp(tag, suffix=''): return f'/tmp/icli-{tag}-{uuid.uuid4().hex}{suffix}'
def onoff(v): return 'on' if v else 'off'
def awake(info): return info.get('locked') is False and info.get('screen_off') is False
def chk(obj, **kw):
    for k, v in kw.items(): assert (obj[k] is v if isinstance(v, bool) or v is None else obj[k] == v), obj
    return obj

def poll(fn, timeout=5, interval=0.3, pred=bool, msg=None, sleep_first=False):
    deadline = time.monotonic() + timeout
    while True:
        if sleep_first: time.sleep(interval)
        val = fn()
        if pred(val): return val
        if time.monotonic() >= deadline:
            if msg is None: return val
            raise AssertionError(msg(val) if callable(msg) else msg)
        if not sleep_first: time.sleep(interval)

def retry(fn, done):
    for attempt in range(4):
        if done(r := fn()): return r
        time.sleep(1 + attempt)
    return r

def check_probe(r, want, out=None, ok=True):
    assert (r['ok'] if ok else not r['ok']), r
    assert (want in r['error'] if not ok else (want(r['result']) if callable(want) else (r['result'] if want is True else r['result'] == want))), r
    if out is not None: assert r['output'] == out, r

def run_probes(cli, specs, missing=False):
    for expr, ok, want, out in specs: check_probe(cli('probe', '-e', expr, expected=0 if ok else 1), want, out, ok)
    if missing: check_probe(cli('probe', '/no/such/icli-probe-script.js', expected=1), 'cannot read script', '', False)

class Device:
    def __init__(self, layout='rootless'):
        self.env = os.environ.copy()
        self.password = self.env.get('ICLI_SSH_PASSWORD', '')
        self.prefix = ['sshpass', '-e'] if self.password else []
        if self.password: self.env['SSHPASS'] = self.password
        self.host, self.port, self.user = (self.env.get(k, v) for k, v in (('ICLI_SSH_HOST', '127.0.0.1'), ('ICLI_SSH_PORT', '2333'), ('ICLI_SSH_USER', 'mobile')))
        self.binary = self.env.get('ICLI_BINARY') or BINARIES[layout]
        self.options = ['-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new', '-o', f'UserKnownHostsFile={ROOT}/.build/acceptance-known-hosts']
        self.trace, self.observations, self.layout, self.jbroot, self.demote, self.defer = [], [], layout, '/var/jb', None, None
    def ssh(self, cmd, *, user=None, extra=(), env=None, prefix=None, **kw):
        p, e = (self.prefix if prefix is None else prefix), (self.env if env is None else env)
        return subprocess.run([*p, 'ssh', '-p', self.port, *extra, *self.options, f'{user or self.user}@{self.host}', cmd], env=e, **kw)
    def scp(self, local, remote, *extra, **kw):
        return subprocess.run([*self.prefix, 'scp', *extra, '-P', self.port, *self.options, str(local), f'{self.user}@{self.host}:{remote}'], env=self.env, **kw)
    def configure(self):
        # icli uses physical paths; a RootHide shell sees jbroot as / and physical root under /rootfs.
        self.jbroot = self.cli('env')['jbroot'].rstrip('/') or '/'
        if self.user == 'root':
            for demote in ('sudo -n -H -u mobile', 'su mobile -c'):
                self.demote = demote
                if self.run('id -u', unprivileged=True).stdout.strip() == '501': break
                self.demote = None
    @property
    def can_drop_privileges(self): return self.user != 'root' or self.demote is not None
    @property
    def install_prefix(self): return self.jbroot if self.layout == 'roothide' else ''
    def jb(self, path): return path if self.jbroot == '/' else self.jbroot + path
    def sh(self, path):
        if self.layout != 'roothide': return path
        if path == self.jbroot or path.startswith(self.jbroot + '/'): return path[len(self.jbroot):] or '/'
        for alias in ('/private/var/containers/', '/var/containers/'):
            if self.jbroot.startswith('/var/containers/') and path.startswith(alias):
                if (stripped := '/var/containers/' + path[len(alias):]).startswith(self.jbroot + '/'): return stripped[len(self.jbroot):]
        return '/rootfs' + path
    def run(self, command, timeout=35, sudo=False, unprivileged=False, input=None):
        command = shlex.join(command) if isinstance(command, list) else command
        if sudo and self.user != 'root': command, input = 'sudo -S -p "" ' + command, self.password + '\n' + (input or '')
        if unprivileged and self.user == 'root':
            assert self.demote, 'a root login found no sudo or su to run a command as mobile'
            command = f'{self.demote} {shlex.quote(command) if self.demote.startswith("su ") else command}'
        t0 = time.monotonic()
        r = retry(lambda: self.ssh(command, input=input or '', capture_output=True, text=True, timeout=timeout),
                  lambda r: not (r.returncode == 255 and ('Permission denied' in r.stderr or 'Connection' in r.stderr)))  # Retry transient SSH drops.
        trace = {'command': command, 'exit': r.returncode, 'seconds': round(time.monotonic() - t0, 3), 'stdout': r.stdout[:12000], 'stderr': r.stderr[:2000]}
        self.trace.append(trace); r.icli_trace = trace
        return r
    def ok(self, cmd, **kw):
        assert (r := self.run(cmd, **kw)).returncode == 0, r.stdout + r.stderr
        return r
    def cli(self, *arguments, expected=0, timeout=35, sudo=False, unprivileged=False, input=None):
        r = self.run([self.binary, *arguments], timeout=timeout, sudo=sudo, unprivileged=unprivileged, input=input)
        r.icli_trace['cli_arguments'] = list(arguments)
        assert expected is None or r.returncode == expected, f'exit {r.returncode}, expected {expected}: {r.stdout[:1000]} {r.stderr[:500]}'
        try: return json.loads(r.stdout)
        except json.JSONDecodeError as e: raise AssertionError(f'not JSON: {r.stdout[:1000]}') from e
    def sub(self, *prefix, **defaults): return lambda *a, **kw: self.cli(*prefix, *a, **{**defaults, **kw})
    def fail(self, *calls, prefix=(), expected=1, **kw):
        for c in calls: self.cli(*prefix, *(c.split() if isinstance(c, str) else c), expected=expected, **kw)
    def upload(self, local, remote): retry(lambda: self.scp(local, self.sh(remote), '-q', '-r'), lambda r: r.returncode == 0).check_returncode()
    def rm(self, *paths, sudo=False, recursive=False, check=False):
        r = self.run(['rm', '-rf' if recursive else '-f', *(self.sh(p) for p in paths)], sudo=sudo)
        assert not check or r.returncode == 0, r.stderr
    def test(self, flag, path, sudo=False): return self.run(['test', flag, self.sh(path)], sudo=sudo).returncode == 0
    def stat(self, fmt, path, sudo=False): return self.run(['stat', '-c', fmt, self.sh(path)], sudo=sudo).stdout.strip()
    def b64read(self, path, *extra, **kw): return base64.b64decode(self.cli('fs', 'read', path, '--binary', *extra, **kw)['content'])
    def b64write(self, path, data): return self.cli('fs', 'write', path, base64.b64encode(data).decode(), '--encoding', 'base64')
    def state(self): return json.loads(self.ok(['cat', self.sh(STATE)]).stdout)
    def open(self, action, wait=0, **kw): self.cli('url', 'open', 'icli-test://' + action, **kw); wait and time.sleep(wait)
    def fixture(self, action='reset'): self.cli('app', 'launch', BUNDLE); time.sleep(0.3); self.open(action, 0.3)
    def after(self, wait, *args, **kw): self.cli(*args, **kw); time.sleep(wait); return self.state()
    def text_after(self, text, *args, **kw):
        """Runs icli and gives TestHost time for `text`: the keyboard's first use on a new device is slow."""
        self.cli(*args, **kw); return poll(self.state, 5, 0.25, pred=lambda s: s['text'] == text)
    def paste(self, text):
        """cmd+V. From iOS 16 on the system asks before an app may read what another one copied."""
        self.cli('input', 'key', 'cmd+v')
        def done():
            if self.state()['text'] == text: return True
            question = [e for e in self.cli('ui', 'tree', expected=None).get('elements', []) if e.get('system') and e['label'] == 'Allow Paste']
            if question:
                chk(self.cli('ui', 'at', str(question[0]['x']), str(question[0]['y']))['element'], label='Allow Paste', system=True)
                self.cli('ui', 'tap', 'Allow Paste', '--match', 'exact')
                self.observations.append('The system asked whether TestHost may paste; icli saw the question over the app and tapped Allow Paste.')
            return False
        poll(done, 10, 0.5); return self.state()
    def frontmost(self): return self.cli('app', 'frontmost')
    def running(self): return self.cli('app', 'running')['apps']
    def pids(self, name, **kw): return [p['pid'] for p in self.cli('proc', 'list', '--filter', name, **kw).get('processes', []) if p['name'] == name]
    def both(self, *args, **kw): return ((s, self.cli(*args, sudo=s, unprivileged=not s and self.can_drop_privileges, **kw)) for s in (False, True))
    def passcode_enabled(self): return self.cli('device', 'info')['lock']['passcode_enabled']
    def unlock_wait(self): return float(self.env.get('ICLI_UNLOCK_WAIT', '0'))
    def check_passcode(self, detail):
        if (pc := self.passcode_enabled()) and not self.unlock_wait():
            self.observations.append('The device has a passcode and ICLI_UNLOCK_WAIT is unset, so ' + detail); return None
        return pc
    def wake_until(self, timeout, interval=1, unlocked_only=False, msg=None):
        pred = (lambda i: i.get('locked') is False) if unlocked_only else awake
        return poll(lambda: (self.cli('button', 'wake', expected=None), self.cli('screen', 'info', expected=None))[1], timeout, interval, pred, msg)
    def wait_unlocked(self, reason):
        wait = max(self.unlock_wait(), 30)
        print(f'[{reason}] waiting up to {int(wait)} s for the device to be unlocked', flush=True)
        return self.wake_until(wait, 2, msg=f'device still locked after {reason}')
    def install(self):
        version = plistlib.loads((ROOT / 'Resources/Info.plist').read_bytes())['CFBundleShortVersionString']
        subprocess.run([str(ROOT / 'packaging/build-deb.sh'), self.layout], cwd=ROOT, check=True)
        self.scp(ROOT / f'.build/com.icli.icli_{version}_{ARCHES[self.layout]}.deb', '/tmp/icli-acceptance.deb', check=True)  # Shell-local /tmp for dpkg.
        self.ok(['dpkg', '-i', '/tmp/icli-acceptance.deb'], sudo=True)

def refused_unprivileged(d, *arguments, input=None):
    if not d.can_drop_privileges:
        return d.observations.append(f'icli {" ".join(arguments[:3])} was not checked unprivileged: the root login has neither sudo nor su to run it as mobile.')
    return d.cli(*arguments, expected=1, unprivileged=True, input=input)

def scroll_xy(d):
    s = d.cli('screen', 'info')  # Stay inside the visible part of TestHost's scroll view (y 550-650) on 320x568 screens.
    return min(180, s['width'] / 2), (550 + min(650, s['height'])) / 2

def pointer_answers(d):
    if d.cli('device', 'info').get('model', '').startswith('iPad'): return True
    d.observations.append('The pointer cases checked only that the virtual pointer is created: this is not an iPad.'); return False

def in_testhost(d, body):
    for attempt in range(2):  # Retry once if another client on a shared device steals focus or resets TestHost.
        d.fixture()
        try: assert d.frontmost()['bundle_id'] == BUNDLE, 'TestHost is not frontmost'; return body()
        except AssertionError:
            if attempt == 1: raise

@contextmanager
def focused(d, expected=0):
    d.open('focus', 0.4); ok = False
    try: yield; ok = True
    finally: d.open('blur', expected=expected if ok else None)

def digitizer_point(screen, x, y):
    fw, fh = sorted((screen['width'], screen['height']))
    fx, fy = {0: (x, y), 90: (y, fh - x), 180: (fw - x, fh - y), 270: (fw - y, x)}[screen['orientation']]
    return fx / fw, fy / fh

def make_png(w, h):
    rows = b''.join(b'\x00' + b''.join(bytes((x * 255 // w, y * 255 // h, 128, 255)) for x in range(w)) for y in range(h))
    chunk = lambda k, b: struct.pack('>I', len(b)) + k + b + struct.pack('>I', zlib.crc32(k + b))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')

def decode_png(data):
    assert data.startswith(b'\x89PNG\r\n\x1a\n'), 'not a PNG signature'
    off, chunks, pixels = 8, {}, b''
    while off < len(data):
        n, kind = struct.unpack('>I4s', data[off:off + 8]); body = data[off + 8:off + 8 + n]
        assert struct.unpack('>I', data[off + 8 + n:off + 12 + n])[0] == zlib.crc32(kind + body), f'bad CRC in {kind}'
        chunks.setdefault(kind, body); pixels += body if kind == b'IDAT' else b''; off += 12 + n
    w, h, depth, color, _, _, interlace = struct.unpack('>IIBBBBB', chunks[b'IHDR'])
    assert interlace != 0 or len(zlib.decompress(pixels)) == h * (1 + (w * {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color] * depth + 7) // 8), 'pixel data size mismatch'
    return w, h

def check_jpeg(shot):
    data = base64.b64decode(shot['data'])
    assert data.startswith(b'\xff\xd8') and data.endswith(b'\xff\xd9') and shot['bytes'] == len(data), shot
    return data

def check_toggle(fn, values, key, rd, bad=None, repeat_all=False):
    for v in values:
        chk(fn(onoff(v)), **{key: v, 'changed': True}); assert rd()[key] is v
        if repeat_all: assert fn(onoff(v))['changed'] is False
    if not repeat_all: assert fn(onoff(values[-1]))['changed'] is False
    if bad is not None: fn(bad, expected=1)

def redact(entries):
    for e in entries:
        e['stdout'] = e['stderr'] = '[redacted: real location]'
        if 'location set' in e['command']: e['command'] = e['command'].split(' location set ')[0] + ' location set [redacted]'

@case('device_snapshot', 'runtime', ['device info', 'screen info'])
def device_snapshot(d):
    info, sc = d.cli('device', 'info'), d.cli('screen', 'info')
    assert info['jailbreak']['layout'] == d.layout and info['memory_bytes'] > 0 and info['processor_count'] > 0
    assert sc['width'] > 0 and sc['height'] > 0 and sc['scale'] >= 1

@case('file_roundtrip', 'runtime', ['fs write', 'fs read', 'fs ls'])
def files(d):
    fs, p, data = d.sub('fs'), '/tmp/icli-acceptance', bytes(range(256))
    b = p + '/binary.bin'
    fs('write', p + '/text.txt', 'icli 中文 🌱\nsecond line')
    assert fs('read', p + '/text.txt')['content'] == 'icli 中文 🌱\nsecond line'
    d.b64write(b, data)
    assert d.b64read(b) == data and fs('read', b, '--limit', '8')['truncated']
    for extra, want, trunc in ((('--offset', '250'), data[250:], False), (('--offset', '10', '--limit', '4'), data[10:14], True)):
        r = fs('read', b, '--binary', *extra); assert base64.b64decode(r['content']) == want and bool(r['truncated']) is trunc, r
    chk(fs('read', b, '--binary', '--offset', '999'), content='', truncated=False, size=256)
    assert {e['name'] for e in fs('ls', p)['entries']} >= {'text.txt', 'binary.bin'}
    d.fail(('read', p + '/missing'), ('read', b, '--offset=-1'), ('write', p + '/bad.bin', '%%%invalid', '--encoding', 'base64'),
           ('read', p + '/text.txt', '--limit=-1'), ('write', p + '/bad.txt', 'text', '--encoding', 'unknown'), prefix=('fs',))

@case('probe_script', 'runtime', ['probe'])
def probe_script(d):
    run_probes(d.cli, (
        ('1 + 2', True, '3', ''), ("ObjC.use('NSProcessInfo').processInfo().processName()", True, True, None),
        ("ObjC.use('NSString').$isClass + ',' + ObjC.classes.NSFileManager.$isClass", True, 'true,true', None),
        ("console.log('hi from probe'); 42", True, '42', 'hi from probe\n'),
        ("api('env.info').spawns_processes", True, 'false', None), ("api('svc.list').count > 0", True, 'true', None),
    ))
    check_probe(d.cli('probe', '-', input="'from ' + 'stdin'"), 'from stdin')
    pf = '/tmp/icli-probe-acceptance.txt'; d.defer(d.rm, pf)
    check_probe(d.cli('probe', '-e', f"fs.write({pf!r}, 'probed'); fs.read({pf!r})"), 'probed')
    run_probes(d.cli, (("throw new Error('boom')", False, 'boom', None),
                       ("ObjC.use('NSProcessInfo').processInfo().noSuchSelector()", False, 'does not respond to', None), *PROBE_TAIL), missing=True)
    d.observations.append('icli probe evaluates JavaScript inline in the icli process: the ObjC bridge, fs and api() into icli all work, console output is captured into the result, and a thrown script is a nonzero answer rather than a crash.')

@case('ax_tree_and_tap', 'ax', ['ui tree', 'ui tap'], fixture=True)
def ax_tree(d):
    # The first query after a restart turns accessibility on, and the app then loads it: one query can take 8 s.
    poll(lambda: d.cli('ui', 'tree', expected=None), 20, pred=lambda r: any(e.get('identifier') == 'counter.increment' for e in r.get('elements', [])), msg=lambda r: f'TestHost accessibility did not become ready: {r}')
    tree = chk(d.cli('ui', 'tree'), source='ax')
    assert tree['count'] > 3 and any(e.get('label') == 'Increment' for e in tree['elements'])
    assert d.after(0.2, 'ui', 'tap', 'Increment', '--match', 'exact')['counter'] == 1
    d.cli('ui', 'tap', 'no-such-element', expected=1)
@case('ax_identifier', 'ax', ['ui tap'], fixture=True)
def ax_identifier(d): assert d.after(0.2, 'ui', 'tap', '--identifier', 'counter.increment')['counter'] == 1
@case('ax_hit_test', 'ax', ['ui at'], fixture=True)
def ax_hit(d):
    assert d.cli('ui', 'at', '100', '245')['element']['label'] == 'Increment'
    d.cli('ui', 'at', '--', '-1', '245', expected=1)
@case('ax_waits', 'ax', ['ui wait', 'ui wait-gone'], fixture=True)
def ax_waits(d):
    for cmd, key, vis in (('wait', 'found', True), ('wait-gone', 'disappeared', False)):
        d.open('toggle'); assert d.cli('ui', cmd, 'Ready element', '--timeout', '4')[key] and bool(d.state()['delayed_visible']) is vis
    d.cli('ui', 'wait', 'Never appears', '--timeout', '0.2', expected=1)
    # The switches icli turns on to read the elements go back also when a signal ends it.
    switches = lambda: [d.cli('prefs', 'read', 'com.apple.Accessibility', key).get('value') or 0 for key in ('ApplicationAccessibilityEnabled', 'AutomationEnabled')]
    if switches() != [0, 0]: return d.observations.append('Accessibility was on before the case, so it does not show whether icli turns it off after a signal.')
    ended = d.run(f"{d.binary} ui wait 'Never appears' --timeout 20 >/dev/null 2>&1 & p=$!; sleep 2; {d.binary} prefs read com.apple.Accessibility AutomationEnabled; kill -TERM $p; wait $p; echo status $?").stdout
    assert '"value" : 1' in ended and 'status 143' in ended, ended
    assert switches() == [0, 0], 'icli left the accessibility switches on after SIGTERM'
@case('touch_tap', 'gestures', ['screen tap'], fixture=True)
def touch_tap(d): assert d.after(0.2, 'screen', 'tap', '100', '245')['counter'] == 1
@case('touch_double_and_long', 'gestures', ['screen double-tap', 'screen long-press'], fixture=True)
def touch_double(d):
    assert d.after(0.2, 'screen', 'double-tap', '150', '390').get('double_taps') == 1
    assert d.after(0.2, 'screen', 'long-press', '150', '390', '--seconds', '0.6').get('long_presses') == 1
@case('touch_swipe', 'gestures', ['screen swipe'], fixture=True)
def touch_swipe(d):
    x, y = scroll_xy(d)
    assert d.after(0.3, 'screen', 'swipe', '--from-x', str(x), '--from-y', str(y), '--to-x', str(x), '--to-y', str(y - 65), '--seconds', '0.4').get('scroll_y', 0) > 20
@case('touch_drag_path', 'gestures', ['screen drag'], fixture=True)
def touch_drag(d):
    st = d.after(0.3, 'screen', 'drag', '--points', '[{"x":54,"y":500},{"x":140,"y":480},{"x":240,"y":500}]', '--hold', '0.5', '--seconds', '0.6', '--steps', '30')
    assert st.get('drag_events', 0) > 3 and st['drag_x'] > 180
@case('pointer_click', 'gestures', ['screen click'], fixture=True)
def pointer_click(d):
    chk(d.cli('screen', 'click', '100', '245'), button=1, count=1); time.sleep(0.2)
    if pointer_answers(d): assert d.state()['counter'] == 1
@case('pointer_scroll', 'gestures', ['screen scroll'], fixture=True)
def pointer_scroll(d):
    x, y = scroll_xy(d); chk(d.cli('screen', 'scroll', str(x), str(y), '--dy', '120'), dy=120); time.sleep(0.3)
    if pointer_answers(d): assert d.state().get('scroll_y', 0) > 20

@case('raw_touch_events', 'gestures', ['screen touch', 'screen touch-sequence'])
def raw_touch_events(d):
    touch = d.sub('screen', 'touch')
    def body():
        try:
            down = touch('down', '100', '245'); time.sleep(0.4)
            assert d.after(0.2, 'screen', 'touch', 'up', '100', '245')['counter'] == 1
            exp = digitizer_point(d.cli('screen', 'info'), 100, 245)
            assert abs(down['digitizer_x'] - exp[0]) < 1e-6 and abs(down['digitizer_y'] - exp[1]) < 1e-6, down
            touch('down', str(exp[0]), str(exp[1]), '--normalized')
            assert d.after(0.2, 'screen', 'touch', 'up', str(exp[0]), str(exp[1]), '--normalized')['counter'] == 2
            touch('down', '150', '390'); time.sleep(0.8)
            assert d.state().get('long_presses') == 1, 'long press did not begin while the finger was held'
            touch('up', '150', '390'); touch('down', '54', '500'); time.sleep(0.3)
            for x in range(70, 250, 20): touch('move', str(x), '500')
            st = d.after(0.3, 'screen', 'touch', 'up', '240', '500')
            assert st.get('drag_events', 0) > 3 and st['drag_x'] > 180, st
            back = [{'phase': 'down', 'x': st['drag_x'], 'y': 500, 'delay_ms': 300},
                    *({'phase': 'move', 'x': x, 'y': 500, 'delay_ms': 16} for x in range(int(st['drag_x']) - 10, 50, -10)),
                    {'phase': 'up', 'x': 60, 'y': 500}]
            chk(d.cli('screen', 'touch-sequence', '--events', json.dumps(back)), events=len(back), finger_down=False)
            time.sleep(0.3); assert (st := d.state())['drag_x'] < 100, st
        finally: touch('up', '0.5', '0.5', '--normalized', expected=None)
    in_testhost(d, body)
    d.fail('hover 10 10', 'down 1.5 0.5 --normalized', 'down 99999 10', prefix=('screen', 'touch'))
    d.fail('[]', '[{"phase":"down","x":10}]', '[{"phase":"up","x":10,"y":10,"delay_ms":-1}]', prefix=('screen', 'touch-sequence', '--events'))

@case('two_finger_touch', 'gestures', ['screen two-finger-touch'])
def two_finger_touch(d):
    touch = lambda phase, x1, x2, *a, **kw: d.cli('screen', 'two-finger-touch', phase, str(x1), '400', str(x2), '400', *a, **kw)
    def body():
        try:
            down, screen = touch('down', 130, 170), d.cli('screen', 'info')
            for finger, x in zip(down['fingers'], (130, 170)):
                want = digitizer_point(screen, x, 400)
                assert finger['x'] == x and abs(finger['digitizer_x'] - want[0]) < 1e-6 and abs(finger['digitizer_y'] - want[1]) < 1e-6, down
            for step in range(10, 80, 10): touch('move', 130 - step, 170 + step)
            touch('up', 60, 240); time.sleep(0.3); st = d.state()
            assert st.get('pinches') == 1 and st['pinch_scale'] > 2 and 'long_presses' not in st, st
        finally: touch('up', 60, 240, expected=None)
    in_testhost(d, body)
    d.fail('hover 10 10 20 20', 'down 0.5 0.5 1.5 0.5 --normalized', 'down 10 10 99999 10', prefix=('screen', 'two-finger-touch'))

@case('unicode_input', 'input', ['input paste', 'input type', 'input key'], fixture='reset')
def unicode_input(d):
    with focused(d):
        assert (st := d.text_after('AbC 123 !@# 中文 🌱', 'input', 'paste', 'AbC 123 !@# 中文 🌱'))['text'] == 'AbC 123 !@# 中文 🌱', st
        d.cli('input', 'key', 'cmd+a')
        assert d.after(0.2, 'input', 'key', 'backspace')['text'] == ''
        assert (st := d.text_after('XyZ!? 中文', 'input', 'type', 'XyZ!? 中文', '--delay-ms', '20'))['text'] == 'XyZ!? 中文', st
        assert d.after(0.2, 'input', 'key', 'enter')['text'].endswith('\n')

@case('raw_hid_events', 'input', ['input hid'])
def raw_hid_events(d):
    hid = d.sub('input', 'hid')
    def body():
        with focused(d, expected=None):
            try:
                for a in ('7 4', '0x07 0xE1 --down', '7 5', '7 0xe1 --up', '7 6 --down', '7 6 --up'): hid(*a.split())
                time.sleep(0.3); assert (st := d.state())['text'] == 'aBc', st
            finally: hid('7', '0xE1', '--up', expected=None)
    in_testhost(d, body)
    vol = lambda: d.cli('device', 'volume', 'get')['volume']
    before = vol(); first, second = ('0xEA', '0xE9') if before >= 1 else ('0xE9', '0xEA')
    d.defer(d.cli, 'device', 'volume', 'set', str(before), expected=None)
    def press(usage):
        """The key's lines in SpringBoard's log: it changes no volume on a device without an audio route."""
        with ThreadPoolExecutor(1) as pool:
            log = pool.submit(d.cli, 'log', 'syslog', '--seconds', '3', '--process', 'SpringBoard', '--message-contains', 'olume')
            time.sleep(1.2); hid('0x0C' if usage == first else '12', usage); return ' '.join(e['message'] for e in log.result()['entries'])
    said = press(first)
    if vol() == before and 'only if the current route has volume control' in said:
        assert 'volumeIncreasePress down:YES' in said or 'volumeDecreasePress down:YES' in said, said
        d.observations.append('SpringBoard received the volume key and refused the change: this device has no audio route.')
    else:
        assert vol() != before, f'volume stayed at {before}'
        press(second); assert abs(vol() - before) < 0.01
    d.fail('0 4', '7 0x10000', '7 zz', '7 4 --down --up', prefix=('input', 'hid'))

@case('clipboard_roundtrip', 'input', ['clipboard get', 'clipboard set'])
def clipboard(d):
    cb = d.sub('clipboard'); d.defer(cb, 'set', cb('get')['text'])  # Restore for Universal Clipboard.
    d.fixture('clipboard-set')
    assert cb('get')['text'] == 'TestHost clipboard 中文 🌱' and d.frontmost()['bundle_id'] == BUNDLE
    for text in ('clipboard 中文 🌱', ''):
        cb('set', text); assert cb('get')['text'] == text and d.frontmost()['bundle_id'] == BUNDLE
        time.sleep(0.3); d.fixture()
        with focused(d): assert (st := d.paste(text))['text'] == text, st

@case('clipboard_image_and_metadata', 'input', ['clipboard get', 'clipboard set'])
def clipboard_image(d):
    cb, tok = d.sub('clipboard'), uuid.uuid4().hex[:8]
    orig, src, out, local = cb('get'), f'/tmp/icli-clip-{tok}.png', f'/tmp/icli-clip-{tok}-out.png', ROOT / f'.build/icli-clip-{tok}.png'
    local.write_bytes(make_png(37, 23))
    try:
        d.upload(local, src); before = cb('get')
        assert isinstance(before['change_count'], int) and isinstance(before['types'], list) and 'image_path' not in before, before
        copied = chk(cb('set', '--image', src), has_image=True, has_text=False)
        assert copied['change_count'] > before['change_count'] and copied['image']['width'] == 37 and copied['image']['height'] == 23 and 'public.png' in copied['types'], copied
        for _, seen in d.both('clipboard', 'get'): chk(seen, has_image=True, image=copied['image'], text='', items=1)
        written, png = cb('get', '--image-output', out), d.b64read(out)
        chk(written, image_path=out, image_bytes=len(png)); assert decode_png(png) == (37, 23)
        text = 'clipboard metadata 中文 ' + tok
        rep = chk(cb('set', text), text=text, has_text=True, has_image=False)
        assert 'image' not in rep and rep['change_count'] > copied['change_count'] and 'public.utf8-plain-text' in rep['types'], rep
        assert cb('get', sudo=True)['text'] == text
        cb('get', '--image-output', out + '.none', expected=1); assert not d.test('-e', out + '.none')
        d.fail(('set',), ('set', 'text', '--image', src), prefix=('clipboard',))
        d.cli('fs', 'write', src, 'not an image'); cb('set', '--image', src, expected=1)
        assert cb('get')['text'] == text, 'a rejected image replaced the clipboard'
    finally: local.unlink(missing_ok=True); d.rm(src, out); cb('set', orig['text'])
    assert cb('get')['text'] == orig['text']

@case('app_lifecycle_and_metadata', 'apps', ['app list', 'app launch', 'app kill', 'app running', 'app frontmost', 'app info', 'url open'])
def app_lifecycle(d):
    app = d.sub('app')
    assert any(a['bundle_id'] == BUNDLE for a in app('list')['apps'])
    d.fixture(); assert d.frontmost()['bundle_id'] == BUNDLE and any(a['bundle_id'] == BUNDLE and a['pid'] > 0 for a in d.running())
    info = chk(app('info', BUNDLE), encrypted=False)
    assert info['entitlements']['application-identifier'] == BUNDLE and info['executable'].endswith('IcliTestHost'), info
    assert app('kill', BUNDLE, expected=1)['error'] == 'force_required'
    assert (k := chk(app('kill', BUNDLE, '--force'), already_stopped=False, sigkill=False))['pids'], k
    assert all(a['bundle_id'] != BUNDLE for a in d.running())
    chk(app('kill', BUNDLE, '--force'), already_stopped=True, sigkill=False)
    app('launch', BUNDLE); app('launch', 'icli.nonexistent.app', expected=1); d.open('reset')
    assert d.state()['last_url'] == 'icli-test://reset'

@case('app_kill_sigkill', 'apps', ['app kill'], fixture=True)
def app_kill_sigkill(d):
    d.open('ignore-sigterm')
    poll(d.state, 5, pred=lambda s: s.get('last_url') == 'icli-test://ignore-sigterm', msg=lambda s: f'TestHost did not handle icli-test://ignore-sigterm: {s}')
    t0 = time.monotonic(); killed, elapsed = d.cli('app', 'kill', BUNDLE, '--force'), time.monotonic() - t0
    assert killed['sigkill'] is True and elapsed >= 5, (killed, elapsed)
    assert all(a['bundle_id'] != BUNDLE for a in d.running()); d.fixture()

@case('brightness_and_volume', 'controls', ['device brightness get', 'device brightness set', 'device volume get', 'device volume set'], fixture=True)
def brightness_volume(d):
    br, vol = d.sub('device', 'brightness'), d.sub('device', 'volume')
    reading, orig_v = br('get'), vol('get')['volume']
    orig_b, auto, backlight = reading['brightness'], reading.get('auto_brightness', False), True
    d.defer(vol, 'set', str(orig_v)); d.defer(lambda: backlight and br('set', str(orig_b)))
    if auto: d.observations.append('Auto-brightness is on, so the level read back after brightness set is not asserted: the ambient-light controller may move it within seconds.')
    for v in (0.25, 0.65):
        if backlight:
            res = br('set', str(v), expected=None)
            if res.get('error') == 'unavailable' and 'auto_brightness' not in reading:
                backlight = False
                d.observations.append(f'brightness set reported unavailable and brightness get has no auto_brightness field, so the display has no backlight to set ({res["message"]}); only volume was tested.')
            else:
                assert res.get('brightness') == v and res.get('auto_brightness', False) == auto, res
                assert d.frontmost()['bundle_id'] == BUNDLE; time.sleep(0.2)
                if not auto: assert abs(br('get')['brightness'] - v) < 0.03
        vol('set', str(v)); time.sleep(0.2); assert abs(vol('get')['volume'] - v) < 0.03
    br('set', '1.1', expected=1); vol('set', 'nan', expected=1)

@case('install_remove_deb', 'install', ['app install', 'app uninstall'])
def install_deb(d):
    marker = d.install_prefix + MARKER
    d.cli('app', 'install', DEB, sudo=True); assert d.cli('fs', 'read', marker)['content'] == 'icli installation verified\n'
    d.cli('app', 'uninstall', PKG_ID, '--package', '--force', sudo=True)
    d.cli('fs', 'read', marker, expected=1); d.cli('app', 'install', '/tmp/icli-no-such-package.deb', expected=1)

@case('install_remove_ipa', 'install', ['app install', 'app uninstall'])
def install_ipa(d):
    app, apps = d.sub('app'), d.sub('app', sudo=True)
    apps('install', IPA, timeout=150); assert app('info', INSTALL_ID)['bundle_id'] == INSTALL_ID
    app('launch', INSTALL_ID); assert apps('install', IPA, timeout=150)['upgraded']
    app('launch', INSTALL_ID); apps('uninstall', INSTALL_ID, '--force'); app('info', INSTALL_ID, expected=1); d.fixture()

@case('install_remove_ipa_container', 'install', ['app install', 'app uninstall'])
def install_ipa_container(d):
    app, apps = d.sub('app'), d.sub('app', sudo=True)
    apps('install', IPA, '--registration', 'user', expected=1)
    # Container fixture includes a plug-in; LaunchServices must register it at its installed path (Lakr233/vphone-cli#546).
    for pkg, bid, plugins in ((IPA, INSTALL_ID, []), ('/tmp/icli-container-fixture.ipa', 'dev.owngoal.icli.ContainerFixture', ['dev.owngoal.icli.ContainerFixture.Tunnel'])):
        inst = apps('install', pkg, '--container', timeout=150)
        try:
            chk(inst, bundle_id=bid, upgraded=False, plugins=plugins, unregistered_plugins=[])
            ctr, data, bp = inst['bundle_container'], inst['data_container'], inst['bundle_path']
            assert ctr.removeprefix('/private').startswith('/var/containers/Bundle/Application/') and bp.startswith(ctr + '/') and data.removeprefix('/private').startswith('/var/mobile/Containers/Data/Application/'), inst
            info = chk(app('info', bid), bundle_path=bp, type='User')
            if inst['containerized']: assert info['data_path'] == data, info
            assert (owner := d.run(['ls', '-ldn', d.sh(bp)], sudo=True).stdout.split())[2:4] == ['33', '33'], owner
            assert d.test('-f', ctr + '/_icli'), 'no _icli marker'
            assert d.test('-d', data, sudo=True), 'no data container'
            apps('install', pkg, expected=1)  # Bootstrap install must not clobber a container app.
            launch = d.run([d.binary, 'app', 'launch', bid])
            if launch.returncode == 0: assert any(a['bundle_id'] == bid for a in d.running()), 'launched app is not running'
            else:
                msg = json.loads(launch.stdout)['message']
                assert 'did not become frontmost' in msg or msg.startswith('launch refused: ' + bid), launch.stdout
                d.observations.append(f'{bid} installed and registered but did not launch ({msg}): this device does not run its ad-hoc signature from an app container (where this was diagnosed, the kernel log named the CMS blob). The same binary launches from the bootstrap install.')
            chk(apps('install', pkg, '--container', '--registration', 'system', timeout=150), upgraded=True, bundle_container=ctr, data_container=data, plugins=plugins, unregistered_plugins=[])
            assert app('info', bid)['type'] == 'System'
        finally: rem = apps('uninstall', bid, '--force')
        assert rem['method'] == 'container' and {ctr, data} <= set(rem['removed_containers']), rem
        app('info', bid, expected=1)
        for p in (ctr, data):
            if not d.test('-e', p, sudo=True): continue
            # SpringBoard may write the picture of a launch only now, and makes the folder for it again.
            left = [f for f in d.ok(['find', d.sh(p), '-type', 'f'], sudo=True).stdout.splitlines() if '/Library/SplashBoard/' not in f]
            assert p == data and not left, f'{p} still exists: {left}'
            d.rm(p, sudo=True, recursive=True); d.observations.append('SpringBoard wrote its launch picture into the data container after icli had removed it.')
    d.fixture()

@case('crash_report_roundtrip', 'logs', ['log crashes', 'log crash'], fixture=True)
def crash_report(d):
    crashes = lambda: set(d.cli('log', 'crashes', '--bundle-id', BUNDLE)['crashes'])
    old = crashes(); d.open('crash')
    path = sorted(poll(lambda: crashes() - old, 35, 1, msg='no new TestHost crash report'))[0]
    rep = d.cli('log', 'crash', path); assert not rep['truncated'] and 'IcliTestHost' in rep['content']
    assert (head := chk(d.cli('log', 'crash', path, '--max-bytes', '64'), truncated=True, size=rep['size']))['bytes'] <= 64, head
    d.cli('log', 'crash', '/tmp/icli-missing.ips', expected=1); d.fixture()

@case('home_power_wake', 'controls', ['button home', 'button power', 'button wake'], fixture=True)
def home_power(d):
    d.cli('button', 'home')
    poll(d.frontmost, 5, pred=lambda f: f.get('bundle_id') == 'com.apple.springboard' and f.get('verified') is True and f.get('source') == 'runningboard', msg=lambda f: f'button home left {f} in front')
    if (pc := d.check_passcode('button power and button wake were not run: after locking, only an operator can unlock the device.')) is None: return d.fixture()
    d.cli('button', 'power')
    try:
        poll(lambda: d.cli('screen', 'info')['screen_off'], 3, msg='screen did not turn off after button power')
        d.cli('screen', 'tap', '100', '245', expected=2); assert d.cli('screen', 'shot', '--base64')['data']
        d.cli('button', 'wake'); time.sleep(0.4); info = d.cli('screen', 'info')
        assert not info['screen_off'] and bool(info['locked']) is pc, info
        if pc: d.wait_unlocked('button power')
    finally:
        if not pc and not awake(d.cli('screen', 'info', expected=None)): d.wake_until(3, 0.3)
    d.fixture()

@case('lock_screen_unlock', 'controls', ['device unlock'], fixture=True)
def lock_screen_unlock(d):
    unlock = d.sub('device', 'unlock')
    unlock('--timeout', '0.5', expected=1)
    t0 = time.monotonic(); chk(unlock(), locked=False, screen_off=False, was_locked=False, was_screen_off=False)
    d.observations.append(f'device unlock on a lit, unlocked device took {time.monotonic() - t0:.1f} s.')
    if (pc := d.check_passcode('device unlock ran only on the unlocked device.')) is None: return
    try:
        assert d.cli('button', 'power')['screen_off'], 'button power returned before the screen was off'
        poll(lambda: (i := d.cli('screen', 'info'))['screen_off'] and i['locked'], 5, msg='the device did not turn off and lock after button power')
        if pc:
            assert unlock(expected=2)['error'] == 'device_locked' and d.cli('screen', 'info')['locked']
            return d.wait_unlocked('button power')
        chk(unlock(), locked=False, screen_off=False, was_locked=True, was_screen_off=True)
        assert awake(d.cli('screen', 'info'))
    finally:
        if not pc and not awake(d.cli('screen', 'info', expected=None)): d.wake_until(3, 0.3)
    d.fixture(); assert d.frontmost()['bundle_id'] == BUNDLE

@case('auto_lock', 'controls', ['device auto-lock get', 'device auto-lock set'])
def auto_lock(d):
    al, prefs, never = d.sub('device', 'auto-lock'), d.sub('prefs'), 2**31 - 1
    orig = al('get'); assert orig['auto_lock_seconds'], orig
    key, minimum = ('com.apple.springboard', 'SBMinimumLockscreenIdleTime'), orig['lock_screen_minimum_seconds']
    d.defer(lambda: chk(al('get'), **orig))
    d.defer(prefs, *(('delete', *key) if minimum is None else ('write', *key, str(minimum), '--type', 'int')), expected=None)
    d.defer(al, 'set', 'never' if orig['never'] else str(orig['auto_lock_seconds']), expected=None)
    for seconds in (60, 180): chk(al('set', str(seconds)), auto_lock_seconds=seconds, never=False); assert al('get')['auto_lock_seconds'] == seconds
    for change, want in (('never', dict(auto_lock_seconds=never, never=True, lock_screen_minimum_seconds=never)),
                         ('120', dict(auto_lock_seconds=120, never=False, lock_screen_minimum_seconds=None))):
        chk(al('set', change), **want); chk(al('get'), **want)
    d.fail('0', 'soon', str(2**31), prefix=('device', 'auto-lock', 'set')); assert al('get')['auto_lock_seconds'] == 120

@case('accessibility_settings', 'controls', ['device accessibility get', 'device accessibility set'], fixture=True)
def accessibility_settings(d):
    ax, prefs = d.sub('device', 'accessibility'), d.sub('prefs')
    orig = ax('get'); features = orig['features']
    assert set(features) | set(orig['unavailable']) == {'voiceover', 'assistive_touch', 'switch_control', 'reduce_motion', 'full_keyboard_access', 'text_size'}, orig
    if orig['unavailable']: d.observations.append(f'This system does not have {", ".join(orig["unavailable"])}.')
    d.defer(lambda: chk(ax('get')['features'], **features))
    asked = lambda: [e for e in d.cli('ui', 'tree', expected=None).get('elements', []) if e.get('system')]
    def answer():
        """On its first use VoiceOver explains its gestures (iOS 27.3), then asks whether it may send notifications.
        Left there, either takes the touches of the next cases."""
        for _ in range(2):
            shown = asked()
            buttons = sorted((e for e in shown if e['role'] == 'button'), key=lambda e: (e['y'], e['x']))
            if len(buttons) not in (1, 2): return
            d.cli('ui', 'tap', buttons[0]['label'], '--match', 'exact')
            labels = [e['label'] for e in shown]
            poll(asked, 5, 0.5, pred=lambda now: [e['label'] for e in now] != labels, msg=lambda now: f'the alert stays: {now}')
            d.observations.append(f'VoiceOver showed "{labels[0]}"; the case answered {buttons[0]["label"]}.')
            time.sleep(1.5)
    if not asked(): d.defer(answer)
    # The first use is confirmed on the user's behalf, so take that back too.
    for key in (('com.apple.AssistiveTouch', 'AXSAssistiveTouchSwitchUsageConfirmedPreference'), ('com.apple.Accessibility', 'VoiceOverTouchUsageConfirmed')):
        if not prefs('read', *key)['exists']: d.defer(prefs, 'delete', *key, expected=None)
    for name, value in features.items():
        other, back = ('ax2' if value != 'ax2' else 'l', value) if name == 'text_size' else (onoff(not value), onoff(value))
        d.defer(ax, 'set', name, back, expected=None)
        for want in (other, back):
            stored = want if name == 'text_size' else want == 'on'
            assert ax('set', name, want) == {'feature': name, 'value': stored} and ax('get')['features'][name] == stored
    d.fail('zoom on', 'reduce_motion maybe', 'text_size huge', prefix=('device', 'accessibility', 'set'))

@case('audio_buttons', 'controls', ['button volume-up', 'button volume-down', 'button mute'], fixture='audio-start')
def audio_buttons(d):
    vget = lambda: d.cli('device', 'volume', 'get')
    if not d.state()['audio_playing']:
        # iOS 15 starts no sound on a virtual device without an audio device; later systems pretend to.
        assert 0 <= vget()['volume'] <= 1; return d.observations.append('iOS let TestHost play no sound, so there was no active volume for the buttons to change.')
    d.defer(d.open, 'audio-stop'); d.defer(d.cli, 'device', 'volume', 'set', str(vget()['volume']))
    d.cli('device', 'volume', 'set', '0.5'); d.cli('button', 'volume-up')
    assert (inc := vget()['active_volume']) > 0.5, inc
    d.cli('button', 'volume-down'); assert vget()['active_volume'] < inc
    before = vget()['active_muted']
    for want in (not before, before): d.cli('button', 'mute'); assert vget()['active_muted'] == want

@case('screenshot_coordinates', 'screen', ['screen shot', 'screen info'], fixture=True)
def screenshot(d):
    info, shot = d.cli('screen', 'info'), d.cli('screen', 'shot', '--base64')
    data = check_jpeg(shot); chk(shot, width=info['width'], height=info['height'], coordinate_scale=1)
    native = d.cli('screen', 'shot', '--native-resolution', '--base64'); check_jpeg(native)
    assert native['width'] >= info['width'] and native['height'] >= info['height'] and abs(native['coordinate_scale'] - native['width'] / info['width']) < 0.01
    (ROOT / '.build/testhost.jpg').write_bytes(data)

@case('display_reports', 'screen', ['device display modes', 'device display layout', 'device display metrics', 'device display capture', 'device display hardware', 'device input-devices'], fixture=True)
def display_reports(d):
    show, info = d.sub('device', 'display'), d.cli('screen', 'info')
    modes = show('modes'); assert modes['count'] == len(modes['displays']) > 0 and any(row.get('name') and row.get('current_mode') for row in modes['displays']), modes
    layout = show('layout')
    if layout['missing_methods']: d.observations.append(f'This system lacks {layout["missing_methods"]}.')
    main = chk(layout['monitors'][0], geometry_available=True); assert len(layout['monitors']) == 1 and layout['cadisplays'], layout
    assert main['elements'] and all(isinstance(name, str) for name in main['elements']), main
    metrics = chk(show('metrics'), display_id=main['display_id'], bounds=main['bounds'], reference_bounds=main['reference_bounds'], point_scale=info['scale'])
    size = lambda r: sorted((r['width'], r['height']))
    assert size(metrics['reference_bounds']) == size(info), (metrics, info)
    shot = show('capture', '--base64'); png = base64.b64decode(shot['data'])
    assert 'path' not in shot and len(png) == shot['bytes'] and decode_png(png) == (shot['width'], shot['height']), {**shot, 'data': None}
    native = d.cli('screen', 'shot', '--native-resolution'); d.defer(d.rm, native['path'], sudo=True); assert size(native) == size(shot), native
    (ROOT / '.build/testhost-display.png').write_bytes(png)
    path = tmp('display', '.png'); d.defer(d.rm, path, sudo=True); assert show('capture', '--output', path)['path'] == path and d.b64read(path).startswith(b'\x89PNG')
    hardware, devices = show('hardware'), d.cli('device', 'input-devices')
    assert hardware['count'] == len(hardware['displays']) > 0 and all(row['class'] for row in hardware['displays']), hardware
    assert devices['count'] >= len(devices['devices']) > 0 and any(row['properties'] for row in devices['devices']), devices

@case('raster_ocr_and_description', 'screen', ['screen ocr', 'screen describe'], fixture=True)
def raster_ocr(d):
    res, desc = d.cli('screen', 'ocr', expected=None), d.cli('screen', 'describe')
    assert desc['frontmost']['bundle_id'] == BUNDLE and desc['elements']['source'] == 'ax'
    if 'error' in res:
        assert res['error'] == 'unavailable' and res['message'] and desc['ocr']['error'] == 'unavailable', (res, desc['ocr'])
        d.open('ocr'); oracle = poll(d.state, 30, 0.25, pred=lambda s: 'ocr' in s, msg='TestHost did not finish its independent OCR request')['ocr']
        assert not oracle['texts'], oracle  # Vision can fail without NSError when text models are missing.
        d.observations.append('System Vision OCR is unavailable; direct OCR and screen description report it explicitly, independently confirmed by TestHost (ok=%s, error=%r).' % (oracle['ok'], oracle['error']))
    elif d.cli('screen', 'info')['height'] < 750:  # OCR sample sits at y 670-750, below a 568pt screen.
        assert res['engine'] == 'vision', res
        d.observations.append("The screen is shorter than TestHost's OCR sample (y 670-750), so the recognized text and its positions were not checked; OCR itself ran.")
    else:
        assert res['engine'] == 'vision'
        for text, y in (('HELLO 123', 691), ('中文测试', 726)):
            blk = next(b for b in res['blocks'] if b['text'] == text)
            assert abs(blk['y'] - y) < 15 and blk['confidence'] > 0.7, blk
        assert any(b['text'] == '中文测试' for b in desc['ocr']['blocks'])
    assert not desc['context_changed'] and base64.b64decode(desc['screenshot']['data']).startswith(b'\xff\xd8')
    d.cli('screen', 'ocr', '--min-confidence', '2', expected=1)

@case('invalid_gesture_parameters', 'gestures', ['screen tap', 'screen swipe', 'screen drag', 'screen long-press', 'screen double-tap'])
def invalid_gestures(d):
    d.fail('tap nan 10', 'tap 99999 10', 'long-press 10 10 --seconds 0', 'double-tap 10 10 --interval nan',
           'drag --points [{"x":10}]', 'swipe --from-x 10 --from-y 10 --to-x 20 --to-y 20 --seconds 0', prefix=('screen',))

@case('unified_log_events', 'logs', ['log syslog'], fixture=True)
def unified_log(d):
    r = chk(d.cli('log', 'syslog', '--seconds', '3', '--process', 'IcliTestHost', '--level', 'error'), source='unified_log')
    assert any('icli-testhost-heartbeat' in e['message'] for e in r['entries']) and all(e['level'] in ('error', 'fault') for e in r['entries']), r
    m = d.cli('log', 'syslog', '--seconds', '3', '--message-contains', 'icli-testhost-heartbeat', '--max-lines', '3')
    assert m['entries'] and all('icli-testhost-heartbeat' in e['message'] for e in m['entries']), m

@case('extended_files', 'runtime', ['fs find', 'fs plist'])
def extended_files(d):
    p = '/tmp/icli-acceptance/sample.plist'
    d.cli('fs', 'write', p, plistlib.dumps({'name': 'icli', 'count': 3}).decode())
    found = chk(d.cli('fs', 'find', '/tmp/icli-acceptance', '.plist'), truncated=False)
    assert p in found['matches'] and d.cli('fs', 'plist', p)['plist'] == {'name': 'icli', 'count': 3}
    assert len(chk(d.cli('fs', 'find', '/System/Library', 'a'), truncated=True)['matches']) == 500

@case('filesystem_maintenance', 'runtime', ['fs mkdir', 'fs rm', 'fs link', 'fs chmod', 'fs chown', 'fs copy', 'fs move', 'fs plist-set'])
def filesystem_maintenance(d):
    fs, folder = d.sub('fs'), tmp('fs'); d.defer(d.rm, folder, sudo=True, recursive=True, check=True)
    src, copied, moved, link = (f'{folder}/{n}' for n in ('source', 'copied', 'moved', 'link'))
    assert fs('mkdir', folder, '--mode', '750')['created'] and d.stat('%a', folder) == '750' and not fs('mkdir', folder)['created']
    fs('write', src, 'filesystem fixture 中文'); fs('copy', src, copied); d.ok(['cmp', d.sh(src), d.sh(copied)]); fs('copy', src, copied, expected=1)
    fs('move', copied, moved); assert not d.test('-e', copied) and d.run(['cat', d.sh(moved)]).stdout == 'filesystem fixture 中文'
    fs('link', src, link); assert d.run(['readlink', d.sh(link)]).stdout.strip() == d.sh(src)
    fs('link', moved, link, expected=1); fs('link', moved, link, '--replace')
    assert d.run(['readlink', d.sh(link)]).stdout.strip() == d.sh(moved)
    fs('chmod', src, '640'); assert d.stat('%a', src) == '640'; fs('chmod', src, '888', expected=1)
    for owner, want in (('0:0', '0:0'), ('mobile:mobile', '501:501')): fs('chown', src, owner, sudo=True); assert d.stat('%u:%g', src) == want
    for fmt in (plistlib.FMT_XML, plistlib.FMT_BINARY):
        p = folder + '/settings.plist'; d.b64write(p, plistlib.dumps({'keep': ['original'], 'flag': False}, fmt=fmt))
        for a in (('flag', 'true'), ('count', '42'), ('flag', '--remove')): fs('plist-set', p, *a)
        actual = d.b64read(p)
        assert plistlib.loads(actual) == {'keep': ['original'], 'count': 42} and actual.startswith(b'bplist00') == (fmt == plistlib.FMT_BINARY)
        fs('plist-set', p, 'count', 'invalid-json', expected=1); assert d.b64read(p) == actual
    fs('rm', src, expected=1); assert d.test('-f', src); fs('rm', folder, '--force', expected=1)
    fs('rm', link, '--force'); assert d.test('-f', moved); fs('rm', folder, '--recursive', '--force')
    assert not d.test('-e', folder) and not fs('rm', folder, '--force')['removed']

@case('process_usage', 'runtime', ['proc list'], fixture=True)
def process_usage(d):
    rows = d.cli('proc', 'list', sudo=True)['processes']; by_pid = {r['pid']: r for r in rows}
    assert all({'pid', 'name', 'executable', 'ppid', 'uid'} <= set(r) for r in rows), rows[:3]
    chk(by_pid[1], name='launchd', ppid=0, uid=0)
    host = next(r for r in rows if r['name'] == 'IcliTestHost'); chk(host, ppid=1, uid=501)
    assert host['cpu_seconds'] > 0 and host['age_seconds'] > 0 and min(host['footprint_bytes'], host['resident_bytes']) > 1 << 20, host
    later = next(r for r in d.cli('proc', 'list', '--filter', 'IcliTestHost')['processes'] if r['pid'] == host['pid'])
    assert later['cpu_seconds'] >= host['cpu_seconds'] and later['age_seconds'] > host['age_seconds'], (host, later)

@case('files_app', 'runtime', ['fs save-to-files'])
def files_app(d):
    save, src, folder = d.sub('fs', 'save-to-files', sudo=True), tmp('files', '.txt'), f'icli-acceptance-{uuid.uuid4().hex[:8]}'
    d.b64write(src, (data := 'Files 中文'.encode())); d.defer(d.rm, src, sudo=True)
    if (first := save(src, '--folder', folder, '--name', 'note.txt', expected=None)).get('error') == 'unavailable':
        d.cli('app', 'launch', 'com.apple.DocumentsApp'); time.sleep(3); d.cli('button', 'home')
        d.observations.append('The Files app had made no storage yet, so it was opened once.'); first = save(src, '--folder', folder, '--name', 'note.txt')
    path = first['path']; assert path.endswith(f'/File Provider Storage/{folder}/note.txt'), first
    d.defer(d.rm, path.rsplit('/', 1)[0], sudo=True, recursive=True, check=True)
    chk(save(src, '--folder', folder, '--name', 'note.txt'), name='note 2.txt', folder=folder)
    for p, want in ((path, '501:501:644'), (path.replace('note.txt', 'note 2.txt'), '501:501:644'), (path.rsplit('/', 1)[0], '501:501:755')):
        assert d.stat('%u:%g:%a', p, sudo=True) == want, p
    assert d.b64read(path, sudo=True) == data and d.b64read(src) == data
    assert len(d.cli('fs', 'ls', path.rsplit('/', 1)[0], sudo=True)['entries']) == 2
    d.fail(f'{src} --name a/b', f'{src} --folder ..', '/tmp', prefix=('fs', 'save-to-files'), sudo=True)
    # mobile can put a link there; root must not write or change anything behind it.
    storage, behind, link = path.rsplit('/', 2)[0], tmp('files-behind'), folder + '-link'
    d.ok(['mkdir', '-m', '700', d.sh(behind)], sudo=True); d.defer(d.rm, behind, storage + '/' + link, sudo=True, recursive=True)
    d.ok(['ln', '-s', d.sh(behind), d.sh(storage + '/' + link)], sudo=True); assert d.test('-d', storage + '/' + link, sudo=True), 'the link leads nowhere'
    save(src, '--folder', link, expected=1); assert d.stat('%u:%a', behind, sudo=True) == '0:700' and d.ok(['ls', '-A', d.sh(behind)], sudo=True).stdout == ''

@case('extended_app_metadata', 'apps', ['app search', 'app open', 'app handlers', 'app schemes', 'app binary', 'app data', 'proc list'], fixture=True)
def extended_apps(d):
    app = d.sub('app')
    assert any(a['bundle_id'] == BUNDLE for a in app('search', 'TestHost')['apps'])
    app('open', 'icli-test://reset', '--bundle', BUNDLE); time.sleep(0.3); assert d.state()['last_url'] == 'icli-test://reset'
    assert BUNDLE in json.dumps(app('handlers', 'icli-test://reset')) and 'icli-test' in app('schemes')['schemes'][BUNDLE]
    assert chk(app('binary', BUNDLE), encrypted=False)['executable'].endswith('IcliTestHost')
    chk(app('data', BUNDLE), bundle_id=BUNDLE); assert any(pid > 0 for pid in d.pids('IcliTestHost'))
    # A URL no app declares, given to an app by name: the system opens the app, or icli says why it did not.
    app('open', 'prefs:root=General', '--bundle', 'com.apple.Preferences'); d.defer(d.fixture)
    poll(d.frontmost, 5, pred=lambda front: front['bundle_id'] == 'com.apple.Preferences', msg='Settings did not open the URL it was given')
    assert 'no.such.app did not open' in app('open', 'icli-test://reset', '--bundle', 'no.such.app', expected=1)['message']

@case('rotation_and_lock', 'controls', ['device rotation get', 'device rotation set', 'device rotation lock get', 'device rotation lock set'], fixture=True)
def rotation(d):
    rot, lock = d.sub('device', 'rotation'), d.sub('device', 'rotation', 'lock'); orig = rot('get')
    d.defer(lock, 'set', onoff(orig['locked'])); d.defer(rot, 'set', str(orig['degrees'])); d.defer(lock, 'set', 'off')
    lock('set', 'off'); assert lock('get')['locked'] is False
    for val, deg in (('landscape-left', 90), ('portrait', 0)): rot('set', val); time.sleep(0.5); assert rot('get')['degrees'] == deg
    lock('set', 'on'); assert lock('get')['locked'] is True
    rot('set', 'diagonal', expected=1); lock('set', 'invalid', expected=1)

@case('developer_mode', 'controls', ['device devmode get', 'device devmode enable'])
def developer_mode(d):
    dm, st = d.sub('device', 'devmode'), d.cli('device', 'devmode', 'get')
    assert all(isinstance(st[k], bool) for k in ('enabled', 'armed', 'writable')), st
    if (major := int(d.cli('device', 'info')['ios_version'].split('.')[0])) < 16:
        assert st == {'enabled': True, 'armed': False, 'writable': False} and dm('get', sudo=True) == st, st
    else:
        k = d.ok([d.sh(d.jb('/usr/sbin/sysctl')), '-n', 'security.mac.amfi.developer_mode_status'])
        assert st['enabled'] == (k.stdout.strip() == '1') and dm('get', sudo=True) == st, (st, k.stdout)
        if not st['enabled']: return d.observations.append('Developer Mode is off, so devmode enable was not run.')
    chk(dm('enable'), enabled=True, already_enabled=True, restart_required=False)
    if major >= 16: assert dm('get') == st

@case('low_power_mode', 'controls', ['device low-power get', 'device low-power set'])
def low_power_mode(d):
    lp = d.sub('device', 'low-power'); orig = chk(lp('get'), method='powerd')
    d.defer(lambda: chk(lp('get'), enabled=orig['enabled'])); d.defer(lp, 'set', onoff(orig['enabled']), expected=None)
    check_toggle(lambda v, **kw: lp('set', v, **kw), [not orig['enabled'], orig['enabled']], 'enabled', lambda: lp('get'), 'maybe')

@case('time_zone', 'controls', ['device timezone get', 'device timezone set', 'device timezone automatic'])
def time_zone(d):
    tz = d.sub('device', 'timezone'); orig = tz('get')
    assert orig['identifier'] and isinstance(orig['automatic'], bool), orig
    zones = [z for z in ('Asia/Tokyo', 'America/New_York', 'Europe/Paris') if z != orig['identifier']][:2]
    d.defer(lambda: chk(tz('get'), identifier=orig['identifier'], automatic=orig['automatic']))
    if orig['automatic']: d.defer(tz, 'automatic', 'on', expected=None)
    d.defer(tz, 'set', orig['identifier'], expected=None)
    for z in zones: chk(tz('set', z), identifier=z, automatic=False, changed=True); assert tz('get')['identifier'] == z
    assert tz('set', zones[-1])['changed'] is False
    d.fail('Mars/Olympus', '../etc/passwd', 'Asia', prefix=('device', 'timezone', 'set'))
    assert tz('get')['identifier'] == zones[-1]
    check_toggle(lambda v, **kw: tz('automatic', v, **kw), [True, False], 'automatic', lambda: tz('get'), 'maybe', repeat_all=True)

@case('darwin_notifications', 'controls', ['notify post', 'notify get'])
def darwin_notifications(d):
    ntf, name = d.sub('notify'), f'dev.owngoal.icli.acceptance.{os.getpid()}'
    assert ntf('post', name) == {'name': name, 'posted': True, 'delivered': True}
    for v in (1, 2**64 - 1, 0): chk(ntf('post', name, '--state', str(v)), delivered=True, state=v)
    assert ntf('get', name) == {'name': name, 'state': 0} and ntf('get', 'com.apple.springboard.lockstate')['state'] == 0
    for v in ('-1', str(2**64)): assert d.run([d.binary, 'notify', 'post', name, '--state', v]).returncode == 64
    assert ntf('post', '', expected=1)['error'] == 'failed'
    sr = ntf('post', 'com.apple.system.icli.acceptance', '--state', '1', expected=None, unprivileged=d.can_drop_privileges)
    assert sr.get('error') == 'unavailable' or sr['posted'], sr
    assert ntf('post', 'com.apple.system.icli.acceptance', sudo=True)['delivered']

@case('location_simulation', 'location', ['location set', 'location clear', 'location get'])
def location_simulation(d):
    loc = d.sub('location')
    at = lambda r, lat, lon: abs(r['latitude'] - lat) < 1e-6 and abs(r['longitude'] - lon) < 1e-6
    def fresh(pt, r=None):
        r = loc('get', '--timeout', '5') if r is None else r
        assert r['fresh'] and r['simulated'] and at(r, *pt), r
        return r
    d.fail('91 10', '-90.5 10', '10 -180.5', 'nan 10', '10 inf', '10', '10 20 30',
           '10 10 --horizontal-accuracy=-1', '10 10 --speed=-1', '10 10 --course 360', '10 10 --altitude nan', prefix=('location', 'set'))
    loc('get', '--timeout', '0', expected=1)
    priv = len(d.trace)
    try: before, off_exit = loc('get', '--timeout', '5', expected=None), d.trace[-1]['exit']
    finally: redact(d.trace[priv:])
    if before.get('message') == 'Location Services are turned off':
        t0 = time.monotonic()
        assert loc('set', '-33.861234', '151.209876', expected=off_exit) == {'error': before['error'], 'message': before['message']}
        assert time.monotonic() - t0 < 5, 'location set did not fail fast with Location Services off'
        loc('services', 'set', 'on'); d.defer(loc, 'services', 'set', 'off', expected=None)
        d.observations.append('Location Services were turned off on this device; the case turned them on for the round trip and off again.')
        priv = len(d.trace)
        try: before = loc('get', '--timeout', '5', expected=None)
        finally: redact(d.trace[priv:])
    real = None if before.get('error') or before['simulated'] else (before['latitude'], before['longitude'])
    try:
        first, second = (-33.861234, 151.209876), (48.851234, 2.351234)
        ap = loc('set', *map(str, first), '--altitude=-12.5', '--horizontal-accuracy', '7', '--vertical-accuracy', '4', '--speed', '3', '--course', '135')
        assert ap['simulating'] and at(ap['location'], *first), ap
        for _, r in d.both('location', 'get', '--timeout', '5'):
            fresh(first, r); assert (r['altitude'], r['horizontal_accuracy'], r['vertical_accuracy'], r['speed'], r['course']) == (-12.5, 7, 4, 3, 135), r
        time.sleep(15); fresh(first)
        assert at(loc('set', *map(str, second))['location'], *second)
        chk(fresh(second), speed=-1, course=-1)
        cl = chk(loc('clear'), simulating=False); assert not (cl['location']['fresh'] and cl['location']['simulated']), cl
        r = loc('get', '--timeout', '3'); assert not (r['fresh'] and r['simulated']), r
        if r['simulated']: d.observations.append(f'After clear, locationd reported the last simulated location as stale ({r["age_seconds"]:.0f} s old).')
    finally:
        if real:  # Hand back real fix so Wi-Fi-only locationd does not reject real fixes for ~15 min.
            priv = len(d.trace); d.run([d.binary, 'location', 'set', *map(str, real), '--horizontal-accuracy', '30']); redact(d.trace[priv:])
        loc('clear')
    if real: d.observations.append('The real location was handed back before the final clear.')

@case('location_services_switch', 'location', ['location services get', 'location services set'])
def location_services_switch(d):
    sw = d.sub('location', 'services'); orig = sw('get')['enabled']
    d.defer(lambda: chk(sw('get'), enabled=orig)); d.defer(sw, 'set', onoff(orig), expected=None)
    for want in (not orig, orig):
        assert sw('set', onoff(want)) == {'enabled': want} == sw('get')
        if not want: assert d.cli('location', 'get', expected=1)['message'] == 'Location Services are turned off'
    sw('set', 'maybe', expected=1)

@case('package_commands', 'packages', ['pkg list', 'pkg install', 'pkg remove', 'pkg tweaks', 'pkg status'])
def packages(d):
    pkg, pkgs, marker = d.sub('pkg'), d.sub('pkg', sudo=True), d.install_prefix + MARKER
    assert pkg('status', PKG_ID)['installed'] is False
    try:
        chk(pkgs('install', DEB, timeout=150), result='installed', version='1.0')
        chk(pkg('status', PKG_ID), installed=True, version='1.0', status='install ok installed')
        assert any(p['package'] == PKG_ID for p in pkg('list', '--filter', PKG_ID)['packages'])
        assert d.cli('fs', 'read', marker)['content'] == 'icli installation verified\n'
        chk(pkgs('install', DEB, timeout=150), result='reinstalled', previous_version='1.0')
    finally: rem = pkgs('remove', PKG_ID)
    chk(rem, removed=True, previous_version='1.0')
    assert pkgs('remove', PKG_ID)['removed'] is False and pkg('status', PKG_ID)['installed'] is False
    d.cli('fs', 'read', marker, expected=1); pkgs('install', '/tmp/icli-no-such-package.deb', expected=1)
    assert 'error' in pkgs('install', 'icli.no.such.package', expected=None)
    pkg('status', 'Bad Name', expected=1); assert isinstance(pkg('tweaks')['tweaks'], list)

@case('package_metadata_native', 'packages', ['pkg info', 'pkg extract', 'pkg compare'])
def package_metadata(d):
    pkg, stage = d.sub('pkg'), tmp('extract'); info = chk(pkg('info', DEB), format='2.0', extracted=False)
    assert info['control']['Package'] == PKG_ID and info['control']['Version'] == '1.0' and info['data_member'].startswith('data.tar'), info
    assert any(f['path'].endswith('icli-install-test/marker.txt') and f['type'] == 'file' for f in info['files']), info['files']
    d.defer(d.rm, stage, recursive=True)
    assert pkg('extract', DEB, stage)['extracted'] is True
    assert d.cli('fs', 'read', stage + MARKER)['content'] == 'icli installation verified\n'
    assert f'Package: {PKG_ID}' in d.cli('fs', 'read', stage + '/DEBIAN/control')['content']
    pkg('extract', DEB, stage, expected=1)
    d.fail('/tmp/icli-no-such-package.deb', IPA, prefix=('pkg', 'info'))
    for l, r, rel in (('1.0', '1:0.9', 'lt'), ('1.0~beta', '1.0', 'lt'), ('2.0.6', '0:2.0.6:compat', 'lt'), ('1.0-2', '1.0-1', 'gt'), ('1.0', '1.0', 'eq')):
        assert pkg('compare', l, r)['relation'] == rel, (l, r)
    pkg('compare', 'not a version', '1', expected=1)

@case('launchd_services', 'system', [
    'svc bootstrap', 'svc bootout', 'svc load', 'svc unload', 'svc enable', 'svc disable', 'svc start', 'svc stop', 'svc kill',
    'svc remove', 'svc list', 'svc print', 'svc print-disabled', 'svc getenv', 'svc setenv', 'svc unsetenv', 'svc status', 'svc paths',
])
def launchd_services(d):
    svc, svcs, label = d.sub('svc'), d.sub('svc', sudo=True), 'dev.owngoal.icli.testdaemon'
    plist, folder = d.jb(f'/Library/LaunchDaemons/{label}.plist'), tmp('daemons')
    chk(svc('status', label), enabled=True, loaded=False, running=False)
    svc('status', 'bad label!', expected=1); svcs('load', '/tmp/icli-no-such-daemon.plist', expected=1)
    job = {'Label': label, 'ProgramArguments': [d.jb('/usr/bin/sleep'), '3600'], 'KeepAlive': True, 'RunAtLoad': True}
    d.cli('fs', 'write', '/tmp/icli-daemon.plist', plistlib.dumps(job).decode())
    staged, target, copies = d.sh('/tmp/icli-daemon.plist'), d.sh(plist), d.sh(folder)
    d.ok(['sh', '-c', f'cp {staged} {target} && chown root:wheel {target} && chmod 644 {target} && mkdir -p {copies} && cp {target} {copies}/'], sudo=True)
    try:
        chk(svc('paths', plist)['plists'][0]['paths'][0], launchd=d.jb('/usr/bin/sleep'), exists=True)
        chk(svcs('bootout', plist), verified=True, unchanged=True)  # The first install does this before anything is loaded.
        loaded = chk(svcs('bootstrap', plist), verified=True)
        assert loaded['services'][0]['label'] == label and ('patched' in loaded) == (d.layout == 'roothide'), loaded
        time.sleep(1); st = chk(svc('status', label), loaded=True, running=True, program=d.jb('/usr/bin/sleep'))
        # launchd names the pid before the program has replaced its own helper in it.
        assert st['pid'] > 0; poll(lambda: d.pids('sleep'), 15, 0.5, pred=lambda pids: st['pid'] in pids, msg=lambda pids: f"launchd pid {st['pid']} is not a live process: {pids}")
        assert svc('list', label)['pid'] == st['pid'] and any(r['label'] == label for r in svc('list')['services'])
        assert label in chk(svc('print', label), label=label)['description'] and isinstance(svc('print-disabled')['disabled'], dict)
        svcs('kill', 'TERM', label)
        # KeepAlive waits out launchd's 10 s minimum runtime before restarting.
        ks = poll(lambda: svc('status', label), 15, 1, pred=lambda s: s['running'], sleep_first=True)
        assert ks['running'] and ks['pid'] != st['pid'], ks
        # A service of the system, which starts again when it is next needed; a signal it ignores by default.
        system = next(r for r in svc('list')['services'] if r['label'] == 'com.apple.cfprefsd.xpc.daemon' and r.get('pid', 0) > 0)
        chk(sent := svcs('kill', 'WINCH', system['label']), accepted=True, signal=28, unchanged=False); assert svc('status', system['label'])['pid'] == system['pid']
        assert sent['method'] in ('launchd', 'kill') and 'not permitted' not in sent['message'], sent
        svcs('kill', 'WINCH', 'dev.owngoal.icli.no-such-service', expected=1)
        assert svcs('stop', label)['accepted'] is True; time.sleep(1); assert svcs('start', label)['accepted'] is True
        ek = 'ICLI_ACCEPTANCE_' + uuid.uuid4().hex.upper()
        for fn, a, w in (
            (svc, ('getenv', ek), {'exists': False}), (svcs, ('setenv', ek, 'launchd-value'), {'verified': True}),
            (svc, ('getenv', ek), {'value': 'launchd-value'}), (svcs, ('unsetenv', ek), {'verified': True}),
            (svc, ('getenv', ek), {'exists': False}), (svcs, ('load', plist), {'unchanged': True}),
            (svcs, ('disable', label), {'changed': True}), (svc, ('status', label), {'enabled': False, 'override': True}),
            (svcs, ('disable', label), {'changed': False}), (svcs, ('enable', label), {'changed': True}),
            (svc, ('status', label), {'enabled': True}),
        ): chk(fn(*a), **w)
        refused_unprivileged(d, 'svc', 'disable', label)
        assert svcs('remove', label)['accepted'] is True; time.sleep(0.5); chk(svc('status', label), loaded=False, running=False)
        assert st['pid'] not in d.pids('sleep'), 'daemon process survived unload'
        chk(svcs('remove', label), accepted=True, unchanged=True)  # Maintainer scripts call it again until nothing is loaded.
        assert svcs('bootstrap', plist)['verified'] is True
        assert chk(svcs('bootout', plist), verified=True, errors={})['services'][0]['loaded'] is False and svcs('unload', plist)['unchanged'] is True
        assert chk(svcs('load', folder), verified=True)['services'][0]['path'] == f'{folder}/{label}.plist'
        time.sleep(1); assert svc('status', label)['running'] is True and svcs('unload', folder)['verified'] is True
        # They also enter the folder and name the file alone, and take exit 0 of bootout to mean that the old job is gone.
        def inside(*a): return d.run(['sh', '-c', 'cd "$1" && shift && exec "$@"', 'sh', copies, d.binary, 'svc', *a], sudo=True)
        svcs('disable', label); r = inside('load', '--enable', f'{label}.plist'); assert r.returncode == 0, r.stdout + r.stderr
        assert json.loads(r.stdout)['services'][0]['path'].endswith(f'/{label}.plist'); chk(svc('status', label), loaded=True, enabled=True)
        for name in (plist, f'./{label}.plist', f'{label}.plist'):  # The first is another file with the same label.
            r = inside('bootout', name); assert (r.returncode == 0) == (svc('status', label)['loaded'] is False), (name, r.stdout + r.stderr)
        assert r.returncode == 0 and inside('bootout', 'no-such.plist').returncode != 0, r.stdout + r.stderr
        # A job in the system's domain alone. With a user in front, a shell is in the user's domain and launchd does not find the job from there.
        d.cli('fs', 'write', '/tmp/icli-daemon.plist', plistlib.dumps({**job, 'LimitLoadToSessionType': 'System'}).decode())
        d.ok(['sh', '-c', f'cat {staged} > {target}'], sudo=True)
        for a in (('remove', label), ('bootout', plist), ('unload', plist)):
            chk(svcs('bootstrap', plist), verified=True); chk(svc('status', label), loaded=True, domains=['system']); assert svcs('load', plist)['unchanged'] is True
            svcs(*a); assert poll(lambda: svc('status', label), 5, 0.5, pred=lambda s: not s['loaded'])['loaded'] is False, a
    finally: svcs('enable', label, expected=None); svcs('unload', plist, expected=None); d.rm(plist, folder, '/tmp/icli-daemon.plist', sudo=True, recursive=True)
    assert svc('status', label)['loaded'] is False

@case('service_exit_time', 'system', ['svc load', 'svc unload', 'svc kill', 'svc status'])
def service_exit_time(d):
    # What a job does with SIGTERM and its ExitTimeOut decide how it ends, not icli's patience.
    svcs, label = d.sub('svc', sudo=True), 'dev.owngoal.icli.slowdaemon'
    plist, mark, sleep = d.jb(f'/Library/LaunchDaemons/{label}.plist'), tmp('ended'), d.sh(d.jb('/usr/bin/sleep'))
    def load(on_term, limit):
        # A job that supports transactions, the default for a daemon on iOS 27, starts with SIGTERM ignored and gets SIGKILL at once when idle.
        job = {'Label': label, 'RunAtLoad': True, 'ExitTimeOut': limit, 'EnableTransactions': False, 'EnablePressuredExit': False,
               'ProgramArguments': [d.jb('/bin/sh'), '-c', f"trap '{on_term}' TERM; while :; do {sleep} 0.2; done"]}
        d.cli('fs', 'write', '/tmp/icli-slow.plist', plistlib.dumps(job).decode())
        d.ok(['sh', '-c', f"cp {d.sh('/tmp/icli-slow.plist')} {d.sh(plist)} && chown root:wheel {d.sh(plist)} && chmod 644 {d.sh(plist)}"], sudo=True)
        chk(svcs('load', plist), verified=True); time.sleep(1); return chk(svcs('status', label), running=True)['pid']
    def unload():
        t0 = time.monotonic(); chk(svcs('unload', plist, timeout=60), verified=True, errors={}); return time.monotonic() - t0
    try:
        for limit, need in ((15, 5), (30, 9)):
            d.rm(mark, sudo=True); load(f'{sleep} {need}; echo ended > {d.sh(mark)}; exit 0', limit); took = unload()
            assert d.cli('fs', 'read', mark, sudo=True, expected=None).get('content', '').strip() == 'ended', f'a job that needs {need} s of its {limit} s was killed after {took:.1f} s'
            assert need <= took < limit, took
        pid = load('', 4); svcs('kill', 'TERM', label); time.sleep(1.5); assert svcs('status', label)['pid'] == pid, 'the job does not ignore SIGTERM'
        took = unload(); assert took < 15, took; assert svcs('status', label)['loaded'] is False and pid not in d.pids('sh'), 'a job that ignores SIGTERM survived'
        d.observations.append(f'A job that ignores SIGTERM, with ExitTimeOut 4, was gone after {took:.1f} s.')
    finally: svcs('unload', plist, expected=None, timeout=60); d.rm(plist, mark, '/tmp/icli-slow.plist', sudo=True)

@case('shutdown_refusals', 'system', ['device shutdown'])
def shutdown_refusals(d):
    boot = d.cli('device', 'info')['boot_session_uuid']
    assert d.cli('device', 'shutdown', sudo=True, expected=1)['error'] == 'force_required'; refused_unprivileged(d, 'device', 'shutdown', '--force')
    time.sleep(3); assert d.cli('device', 'info')['boot_session_uuid'] == boot
    d.observations.append('device shutdown was only refused: a device that is shut down does not come back by itself.')

@case('launchd_kickstart_upgrade', 'system', ['svc kickstart'])
def launchd_kickstart_upgrade(d):
    svc, svcs, label = d.sub('svc'), d.sub('svc', sudo=True), 'dev.owngoal.icli.kickstarttest'
    folder, plist = d.jb('/var/tmp/icli-kickstart-' + uuid.uuid4().hex), d.jb(f'/Library/LaunchDaemons/{label}.plist')
    prog, marker = folder + '/daemon', folder + '/version.txt'
    assert not svc('status', label)['loaded']; d.ok(['mkdir', d.sh(folder)])
    try:
        for v in (1, 2): d.upload(ROOT / f'.build/install-fixtures/kickstart-daemon-{v}', f'{folder}/daemon-{v}')
        d.ok(['chown', '-R', 'root:wheel', d.sh(folder)], sudo=True); d.ok(['cp', d.sh(folder + '/daemon-1'), d.sh(prog)], sudo=True)
        d.cli('fs', 'write', plist, plistlib.dumps({'Label': label, 'ProgramArguments': [prog, marker], 'RunAtLoad': True, 'ThrottleInterval': 1}).decode(), sudo=True)
        svcs('bootstrap', plist)
        def observed(ver, prev=None):
            def check():
                r = d.run(['cat', d.sh(marker)]); w = r.stdout.split()
                if r.returncode == 0 and len(w) == 2 and w[0] == str(ver) and (pid := int(w[1])) > 0 and pid != prev:
                    chk(svc('status', label), running=True, pid=pid); return pid
                return (None, r.stdout)
            return poll(check, 15, 0.25, pred=lambda x: isinstance(x, int), msg=lambda x: f'daemon version {ver} did not start: {x[1]}')
        first = observed(1); chk(svcs('kickstart', label), accepted=True, unchanged=True); assert observed(1) == first
        d.ok(['mv', d.sh(folder + '/daemon-2'), d.sh(prog)], sudo=True)  # Atomic swap keeps running image until -k.
        assert svcs('start', label)['accepted'] and observed(1) == first and svcs('kickstart', label)['unchanged'] and observed(1) == first
        restarted = chk(svcs('kickstart', '-k', label), accepted=True, kill=True); second = observed(2, first)
        assert restarted['pid'] == second, restarted
        d.observations.append({'old_pid': first, 'new_pid': second, 'running_version': 2})
        refused_unprivileged(d, 'svc', 'kickstart', '-k', label)
        d.fail(('bad label!',), (label + '.missing',), prefix=('svc', 'kickstart'), sudo=True)
    finally: svcs('bootout', plist, expected=None); d.rm(plist, folder, sudo=True, recursive=True)
    assert not svc('status', label)['loaded']

@case('app_registration_refresh', 'apps', ['app refresh', 'app unregister-dir', 'app register', 'app unregister'])
def app_refresh(d):
    app, folder = d.sub('app'), tmp('apps')
    bundle, canon, src = folder + '/IcliInstallFixture.app', folder.replace('/tmp/', '/var/tmp/') + '/IcliInstallFixture.app', ROOT / '.build/install-fixtures/Payload/IcliInstallFixture.app'
    gone = lambda: (app('info', INSTALL_ID, expected=1), chk(app('unregister', bundle, '--force'), unregistered=False))
    ref = lambda: app('refresh', '--directory', folder)
    d.ok(['mkdir', '-p', d.sh(folder)]); d.upload(src, bundle)
    try:
        chk(app('register', bundle), registered=True, bundle_id=INSTALL_ID)
        assert app('info', INSTALL_ID)['bundle_path'].endswith('/IcliInstallFixture.app')
        app('register', folder + '/missing.app', expected=1); app('unregister', bundle, expected=1)
        assert app('unregister', bundle, '--force')['unregistered'] is True and d.test('-f', bundle + '/Info.plist'), 'unregister deleted the app bundle'
        gone(); app('register', bundle)
        chk(ref(), registered=[], unchanged=[canon], failed=[], unverified=[])
        d.rm(bundle, recursive=True)  # Missing bundles must retain LaunchServices' original directory URL.
        assert app('unregister', bundle, '--force')['unregistered'] is True; gone()
        d.upload(src, bundle); app('register', bundle); d.rm(bundle, recursive=True)
        assert len(chk(ref(), registered=[], unverified=[])['unregistered']) == 1
        app('info', INSTALL_ID, expected=1); app('refresh', '--directory', folder + '/nonexistent', expected=1)
        d.upload(src, bundle); assert ref()['registered'] == [canon]
        app('unregister-dir', folder, expected=1)
        assert chk(app('unregister-dir', folder, '--force'), failed=[], unverified=[])['unregistered']; gone()
        path = d.jb('/Applications/IcliTestHost.app'); app('unregister', path, expected=1)
        assert app('unregister', path, '--force', sudo=True)['unregistered'] is True and BUNDLE not in json.dumps(app('handlers', 'icli-test://reset'))
    finally:
        app('unregister-dir', folder, '--force', expected=None); d.rm(folder, recursive=True)
        restored = d.cli('sb', 'uicache', sudo=True, timeout=90)
    assert any(p.endswith('/IcliTestHost.app') for p in restored['registered']) and not restored['failed'], restored
    assert BUNDLE in json.dumps(app('handlers', 'icli-test://reset')); d.fixture()

@case('app_network_policy', 'apps', ['app network get', 'app network repair'])
def app_network(d):
    net = d.sub('app', 'network')
    if not d.cli('svc', 'status', 'com.apple.CommCenter')['loaded']:
        assert 'CoreTelephony' in net('get', BUNDLE, expected=1)['message']; return d.observations.append('CommCenter, which keeps the network policy of apps, does not run on this device.')
    # On a virtual device without a modem CommCenter of iOS 27.3 answers both requests with EAGAIN, 35 in the POSIX domain (1).
    refused = f'(status {35 << 32 | 1})'
    if refused in (before := net('get', BUNDLE, expected=None)).get('message', ''):
        for command in ('get', 'repair'): assert refused in net(command, BUNDLE, sudo=True, expected=1)['message']
        return d.observations.append('CommCenter answers EAGAIN: this device has no network policy service. icli reports that; app network repair was not tested.')
    assert before['bundle_id'] == BUNDLE and isinstance(before['allowed'], bool) and 'kCTWiFiDataUsagePolicy' in before['policy'], before
    chk(net('repair', BUNDLE, sudo=True), allowed=True, changed=not before['allowed'])
    pol = net('get', BUNDLE)['policy']
    assert pol['kCTCellularDataUsagePolicy'] == pol['kCTWiFiDataUsagePolicy'] == 'kCTCellularDataUsagePolicyAlwaysAllow'
    net('get', 'not a bundle id', expected=1); d.fixture(); d.open('network-probe')
    assert d.state()['network_bytes'] > 0, 'TestHost could not use the network after the repair'
    # The probe can make iOS ask about the local network. Left there, the question takes the touches of whatever runs next.
    asked = lambda: [e['label'] for e in d.cli('ui', 'tree', expected=None).get('elements', []) if e.get('system') and e['role'] == 'button']
    if yes := next((label for label in poll(asked, 3, 0.5) if label in ('OK', 'Allow')), None):
        d.cli('ui', 'tap', yes, '--match', 'exact'); poll(asked, 5, 0.5, pred=lambda shown: not shown, msg=lambda shown: f'the question stays: {shown}')

@case('system_apps_visibility', 'system', ['sb system-apps get', 'sb system-apps set'])
def system_apps(d):
    sa = d.sub('sb', 'system-apps'); orig = sa('get')
    assert isinstance(orig['visible'], bool) and isinstance(orig['configured'], bool)
    flipped = not orig['visible']
    try:
        chk(sa('set', onoff(flipped), sudo=True), changed=True, visible=flipped, requires_respring=True)
        assert sa('get')['visible'] is flipped and sa('set', onoff(flipped), sudo=True)['changed'] is False
        # cfprefsd acknowledges sync before flushing to disk.
        poll(lambda: d.cli('fs', 'plist', SB_PLIST, sudo=True)['plist'].get('SBShowNonDefaultSystemApps') is flipped, 15, 0.5, msg='preference not persisted on disk')
        sa('set', 'maybe', sudo=True, expected=1)
    finally: sa('set', onoff(orig['visible']), sudo=True)
    assert sa('get')['visible'] is orig['visible']
    if not orig['configured']: d.observations.append('SBShowNonDefaultSystemApps was absent before the test; it is now stored explicitly as false, which is the same default.')

@case('preferences_roundtrip', 'system', ['prefs read', 'prefs write', 'prefs delete'])
def preferences_roundtrip(d):
    prefs, domain, tok, b64 = d.sub('prefs'), 'dev.owngoal.icli.prefs-test', uuid.uuid4().hex[:8], base64.b64encode(b'\x00icli').decode()
    values = {'string': ('text 中文', 'text 中文'), 'int': ('-7', -7), 'float': ('2.5', 2.5), 'bool': ('yes', True),
              'date': ('2024-01-02T03:04:05Z', '2024-01-02T03:04:05Z'), 'data': (b64, b64),
              'json': ('{"list": [1, true, "x"], "ratio": 1.5}', {'list': [1, True, 'x'], 'ratio': 1.5})}
    keys, rtype = {k: f'{k}-{tok}' for k in values}, lambda k: 'dictionary' if k == 'json' else k
    # Bootstrap cfprefsd stores non-Apple and /tmp path domains inside jbroot; elsewhere at physical paths.
    cands = lambda p: list(dict.fromkeys([d.sh(d.jb(p)), d.sh(p)]))
    mobile_plists, root_plists = (cands(f'{h}/Library/Preferences/{domain}.plist') for h in ('/var/mobile', '/var/root'))
    path_domain = f'/tmp/icli-prefs-{tok}.plist'; path_files = cands(path_domain)
    def on_disk(paths, sudo=False):
        for p in paths:
            if (r := d.run(['base64', p], sudo=sudo)).returncode == 0 and r.stdout.strip(): return p, plistlib.loads(base64.b64decode(r.stdout))
        return None, {}
    wait_disk = lambda paths, fn, sudo=False: poll(lambda: on_disk(paths, sudo), 15, 0.5, pred=lambda x: fn(x[1]), msg=lambda x: f'preferences not flushed to disk: {x[1]}')
    def cleanup():
        for k in keys.values(): prefs('delete', domain, k, expected=None)
        prefs('delete', domain, 'root-' + tok, '--user', 'root', expected=None, sudo=True)
        d.run(['rm', '-f', *path_files])
        for paths, sudo in ((mobile_plists, False), (root_plists, True)):
            for p in paths:
                dl = time.monotonic() + 5
                while d.run(['test', '-e', p], sudo=sudo).returncode == 0:
                    _, st = on_disk([p], sudo)
                    if not st: d.run(['rm', '-f', p], sudo=sudo)
                    elif time.monotonic() > dl: d.observations.append(f'{p} still holds {sorted(st)} and was left in place.'); break
                    if time.monotonic() > dl: d.observations.append(f'{p} could not be removed.'); break
                    time.sleep(0.5)
    d.defer(cleanup)
    for k, (text, exp) in values.items(): chk(prefs('write', '--type', k, domain, keys[k], '--', text), value=exp, type=rtype(k), user='mobile')
    for sudo, listed in d.both('prefs', 'read', domain):
        assert listed['user'] == 'mobile', listed
        for k, (_, exp) in values.items(): assert listed['values'][keys[k]] == {'value': exp, 'type': rtype(k)}, (k, listed)
        chk(prefs('read', domain, keys['int'], sudo=sudo), exists=True, value=-7, type='int')
    p, stored = wait_disk(mobile_plists, lambda s: all(k in s for k in keys.values()))
    assert stored[keys['date']] == datetime(2024, 1, 2, 3, 4, 5) and stored[keys['data']] == b'\x00icli' and stored[keys['bool']] is True, stored
    d.observations.append(f'mobile preferences for {domain} were flushed to {p}')
    chk(prefs('write', domain, keys['int'], '1700000000.25', '--type', 'date', '--notify', domain + '.changed', sudo=True), type='date', value='2023-11-14T22:13:20.250Z', notified=domain + '.changed')
    assert prefs('read', domain, keys['int'])['type'] == 'date'
    rk = 'root-' + tok; prefs('write', domain, rk, 'root only', '--user', 'root', sudo=True)
    assert prefs('read', domain, rk, '--user', 'root')['value'] == 'root only' and not prefs('read', domain, rk, sudo=True)['exists'] and prefs('delete', domain, rk, '--user', 'root', sudo=True)['removed']
    prefs('write', path_domain, 'answer', '42', '--type', 'int')
    assert prefs('read', path_domain)['values'] == {'answer': {'value': 42, 'type': 'int'}}
    if (at := wait_disk(path_files, lambda s: s == {'answer': 42})[0]) != d.sh(path_domain): d.observations.append(f'The path domain {path_domain} was flushed to {at}')
    for k, key in keys.items(): chk(prefs('delete', domain, key, sudo=k == 'int'), removed=True, exists=False)
    assert not prefs('delete', domain, keys['int'])['removed'] and not any(k in prefs('read', domain, sudo=True)['values'] for k in keys.values())
    wait_disk(mobile_plists, lambda s: not any(k in s for k in keys.values()))
    d.fail(*(('write', domain, 'bad', v, '--type', t) for v, t in (('12x', 'int'), ('1', 'integer'), ('[null]', 'json'), ('"x"', 'json'), ('maybe', 'bool'), ('%%', 'data'))),
           ('read', domain, '--user', 'nobody'), ('read', '/tmp/not-a-plist'), prefix=('prefs',))
    assert 'bad' not in prefs('read', domain)['values']
    sb = prefs('read', 'com.apple.springboard')
    assert sb['count'] > 0 and sb['count'] == len(sb['values']) and set(prefs('read', 'com.apple.springboard', sudo=True)['values']) == set(sb['values']), sb
    disk = d.cli('fs', 'plist', SB_PLIST, sudo=True)['plist']
    assert len(set(disk) & set(sb['values'])) >= len(disk) // 2, 'com.apple.springboard does not match its plist'

@case('passcode_commands', 'system', ['device passcode status', 'device passcode unlock', 'device passcode forget'])
def passcode_commands(d):
    pc = d.sub('device', 'passcode')
    before = pc('status'); assert before['ledger_path'].startswith('/') and before['attempts_remaining'] >= 0, before
    assert d.run([d.binary, 'device', 'passcode', 'unlock', '--passcode-stdin', '--passcode-file', '/dev/null']).returncode != 0
    pc('unlock', expected=1); pc('unlock', '--passcode-file', '/tmp/icli-no-such-passcode', expected=1)
    pc('unlock', '--passcode-stdin', input='\n', expected=1); pc('unlock', '--passcode-stdin', '--max-failures', '0', input='0\n', expected=1)
    # The keybag is unlocked while the screen is, so no attempt is ever made and no failure counted.
    assert awake(d.cli('screen', 'info')), 'the device is locked; this case never tries a passcode'
    r = chk(pc('unlock', '--passcode-stdin', '--check', input='icli-acceptance\n'), attempted=False, already_unlocked=True, result='unlocked', status=0)
    assert 'icli-acceptance' not in json.dumps(r)
    chk(pc('forget', expected=1), error='force_required')
    if before['ledger_failures']: return d.observations.append('The ledger holds rejected passcodes of this device, so `device passcode forget` was refused without --force and not run.')
    chk(pc('forget', '--force'), cleared=0); chk(pc('status'), ledger_failures=0)

@case('account_password', 'system', ['account set-password'])
def account_password(d):
    pw = d.password if d.user == 'mobile' else d.env.get('ICLI_MOBILE_PASSWORD', '')
    assert pw, "account_password needs mobile's current password to log in with the new value and restore the original: ICLI_SSH_PASSWORD for a mobile login, ICLI_MOBILE_PASSWORD otherwise"
    temporary, passwd = 'icli-acceptance-' + uuid.uuid4().hex[:12], d.sh(d.jb('/etc/master.passwd'))
    grep_pw = f'grep ^mobile: {passwd} | cut -d: -f2'
    login = lambda secret, cmd='id -u', inp=None: d.ssh(cmd, user='mobile', prefix=['sshpass', '-e'], extra=('-o', 'NumberOfPasswordPrompts=1', '-o', 'PubkeyAuthentication=no'), env=dict(d.env, SSHPASS=secret), input=inp or '', capture_output=True, text=True, timeout=60)
    first = login(pw); assert first.returncode == 0 and first.stdout.strip() == '501', 'mobile does not log in with the password the case would restore: ' + first.stderr
    snap = d.run(['sh', '-c', grep_pw], sudo=True); before = snap.stdout.strip(); snap.icli_trace['stdout'] = '<redacted account hash>'
    setuid = 'nosuid' not in login(pw, 'sudo -n true').stderr
    if not setuid: d.observations.append('The bootstrap is on a volume that ignores setuid, so sudo works for nobody here; the new password was checked by sshd alone.')
    des = re.fullmatch(r'[./0-9A-Za-z]{13}', before) is not None  # Stock iOS uses 13-char DES; Procursus uses sha512-crypt.
    assert before.startswith('$6$') or des, 'expected a sha512-crypt or DES hash for mobile'
    refused_unprivileged(d, 'account', 'set-password', 'mobile', input=pw + '\n')
    assert d.run([d.binary, 'account', 'set-password', 'nobody-here'], sudo=True, input=pw + '\n').returncode == 1
    asks = d.user != 'root' and d.run('sudo -n -k true').returncode != 0  # -k forces sudo to consume the first stdin line.
    def change(cur, new):
        cmd = ('sudo -S -k -p "" ' if d.user != 'root' else '') + shlex.join([d.binary, 'account', 'set-password', 'mobile'])
        r = d.ssh(cmd, env=dict(d.env, SSHPASS=cur) if d.user == 'mobile' else d.env, input=(cur + '\n' if asks else '') + new + '\n', capture_output=True, text=True, timeout=60)
        d.trace.append({'command': 'account set-password mobile (stdin)', 'cli_arguments': ['account', 'set-password', 'mobile'], 'exit': r.returncode, 'seconds': 0, 'stdout': r.stdout[:2000], 'stderr': r.stderr[:500]})
        assert r.returncode == 0, r.stdout + r.stderr; return json.loads(r.stdout)
    restored = None
    try:
        changed = chk(change(pw, temporary), user='mobile', spwd_db_records=3, scheme='sha512crypt')
        if setuid:
            check = login(temporary, f'sudo -S -p "" sh -c "id -u; {grep_pw}"', temporary + '\n')
            assert check.returncode == 0 and check.stdout.splitlines()[0] == '0', 'new password rejected by sshd or sudo: ' + check.stderr
            stored = check.stdout.splitlines()[1]
        else:
            check = login(temporary); assert check.returncode == 0 and check.stdout.strip() == '501', 'new password rejected by sshd: ' + check.stderr
            read = d.run(['sh', '-c', grep_pw], sudo=True); stored = read.stdout.strip(); read.icli_trace['stdout'] = '<redacted account hash>'
        assert stored != before and re.fullmatch(r'\$6\$[./0-9A-Za-z]{16}\$[./0-9A-Za-z]{86}', stored) and stored.split('$')[2] == changed['salt'], 'stored hash is not the sha512-crypt set-password reported'
        assert temporary not in json.dumps(d.trace), 'password leaked into the trace'
    finally:
        for cur in (temporary, pw):
            try: restored = change(cur, pw); break
            except (AssertionError, ValueError, subprocess.TimeoutExpired): pass
        if restored is None or (back := login(pw)).returncode != 0 or back.stdout.strip() != '501':
            print(f"[account_password] could not restore mobile's password; it may still be {temporary}", file=sys.stderr, flush=True)
            raise AssertionError("mobile's original password no longer logs in; the temporary password is on the runner's console")
    chk(restored, spwd_db_records=3)
    d.observations.append('The new password is read from stdin and never appears in argv or the trace; the rootfs account database is untouched, so the stock system password remains valid for iOS itself.')
    if des: d.observations.append('mobile had a DES hash; set-password always writes sha512-crypt, so mobile now has a sha512-crypt hash of the same password rather than the original DES string.')

@case('environment_report', 'runtime', ['env info', 'env basebin'])
def environment(d):
    env = chk(d.cli('env'), layout=d.layout, jbroot=d.jbroot, platform_binary=True, external_tools_used={}, spawns_processes=False)
    assert env['bootstrap_tools_present']['dpkg'] is True and isinstance(env['roothide_runtime_active'], bool) and d.cli('env', 'info', sudo=True)['euid'] == 0
    inst, ver = d.cli('env', 'basebin'), d.run(['cat', d.sh(d.jb('/basebin/.version'))])
    assert 'bundled' not in inst, inst
    if ver.returncode == 0: chk(inst, installed_present=True, installed=ver.stdout.strip())
    else: chk(inst, installed_present=False); d.observations.append('This device has no BaseBin version file; the installed side of the comparison reports installed_present=false.')
    archive = tmp('basebin', '.tar'); d.defer(d.rm, archive)
    d.ok(['sh', '-c', f'rm -rf /tmp/icli-bb && mkdir -p /tmp/icli-bb/basebin && printf "2.3.4\\n" > /tmp/icli-bb/basebin/.version && tar -C /tmp/icli-bb -cf {d.sh(archive)} basebin && rm -rf /tmp/icli-bb'])
    chk(d.cli('env', 'basebin', '--bundled', archive), bundled='2.3.4', bundled_present=True, matches=False, update_available=True)
    d.cli('env', 'basebin', '--bundled', '/tmp/icli-no-such.tar', expected=1)

@case('boot_logo_render', 'system', ['device bootlogo'])
def boot_logo(d):
    mark, out = tmp('mark', '.jpg'), tmp('bootlogo', '.jp2'); d.defer(d.rm, mark, out)
    d.cli('screen', 'shot', '--output', mark); sc = d.cli('screen', 'info')
    # The boot logo has the panel's pixels. These two phones draw at 1125 x 2436 and scale down to theirs.
    scale, (short, long) = sc['scale'], sorted((round(sc['width'] * sc['scale']), round(sc['height'] * sc['scale'])))
    if d.cli('device', 'info')['model'] in ('iPhone13,1', 'iPhone14,4'): scale, short, long = 2.88, 1080, 2340
    for dark in (True, False):
        r = chk(d.cli('device', 'bootlogo', '--mark', mark, '--output', out, *(['--dark'] if dark else [])), format='public.jpeg-2000', width=short, height=long)
        assert r['bytes'] > 1000 and max(r['mark_pixels']) == round(128 * scale), r
        assert (head := d.b64read(out, '--limit', '12')) == b'\x00\x00\x00\x0cjP  \r\n\x87\n', head
    custom = chk(d.cli('device', 'bootlogo', '--mark', mark, '--output', out, '--width', '640', '--height', '480', '--mark-points', '64'), width=640, height=480)
    assert max(custom['mark_pixels']) == round(64 * scale), custom
    d.cli('device', 'bootlogo', '--mark', '/tmp/icli-no-mark.png', '--output', out, expected=1)

def wait_for_reconnect(d, seconds):
    def ping():
        try: return d.run(['true'], timeout=15).returncode == 0
        except subprocess.TimeoutExpired: return False
    return bool(poll(ping, seconds, 3))
def wait_usable(d, seconds):
    poll(lambda: (d.cli('button', 'wake', expected=None), d.cli('env', expected=None).get('layout') == d.layout and d.cli('screen', 'info', expected=None).get('locked') is False)[1], seconds, 3)
def request_reboot(d, userspace=False):
    args = ['device', 'reboot', *(['--userspace'] if userspace else []), '--force']
    try: r = d.run([d.binary, *args], sudo=True)
    except subprocess.TimeoutExpired:
        d.trace.append({'command': ' '.join(args), 'cli_arguments': args, 'exit': None, 'seconds': 35, 'stdout': '', 'stderr': 'ssh timed out'})
        return d.observations.append('SSH hung during the reboot call until its timeout; completion is checked after reconnecting, not inferred from the timeout.')
    r.icli_trace['cli_arguments'] = args
    if r.returncode == 0: chk(json.loads(r.stdout), accepted=True, kind='userspace' if userspace else 'full')
    else: assert r.returncode == 255, r.stdout + r.stderr; d.observations.append('SSH disconnected during the reboot call before a JSON response; completion is checked after reconnecting, not inferred from the disconnect.')

@case('userspace_reboot', 'reboot', ['device reboot'])
def userspace_reboot(d):
    d.cli('device', 'reboot', '--userspace', sudo=True, expected=1); refused_unprivileged(d, 'device', 'reboot', '--userspace', '--force')
    before, names = d.cli('device', 'info'), ('logd', 'notifyd', 'SpringBoard')
    def svc_pids():
        pids = {p['name']: p['pid'] for p in d.cli('proc', 'list')['processes'] if p['name'] in names}
        assert set(pids) == set(names), pids; return pids
    pids_before = svc_pids(); request_reboot(d, userspace=True); time.sleep(20)
    assert wait_for_reconnect(d, 240), 'device did not come back after the userspace reboot'
    after = d.cli('device', 'info')
    assert after['boot_session_uuid'] == before['boot_session_uuid'], 'kernel boot session changed: this was a full reboot'
    assert abs(after['boot_time'] - before['boot_time']) < 5, 'kernel boot time changed: this was a full reboot'  # Allow minor NTP drift.
    assert after['uptime_seconds'] > before['uptime_seconds'], 'kernel uptime restarted: this was a full reboot'
    wait_usable(d, max(120, d.unlock_wait())); assert d.cli('env')['platform_binary'] is True
    pids_after = svc_pids(); assert all(pids_after[n] != pids_before[n] for n in names), (pids_before, pids_after)
    d.observations.append(f'Userspace restart replaced system and UI services: {pids_before} -> {pids_after}; kernel boot time and boot session UUID remained unchanged.')
    if d.run([d.binary, 'app', 'launch', BUNDLE]).returncode:
        chk(d.cli('app', 'launch', 'com.apple.Preferences'), frontmost=True)
        # iOS 15 and 16 forget the apps outside their own folders here; a jailbreak registers them again, a bare test system does not.
        d.cli('app', 'register', d.jb('/Applications/IcliTestHost.app'), sudo=True)
        d.observations.append('SpringBoard no longer knew TestHost after the userspace restart; `app register` brought it back.')
    d.fixture(); assert d.frontmost()['bundle_id'] == BUNDLE

@case('device_reboot', 'reboot', ['device reboot'])
def device_reboot(d):
    boot = d.cli('device', 'info')['boot_time']; d.cli('fs', 'write', '/tmp/icli-reboot-marker', 'before-reboot', sudo=True)
    request_reboot(d); time.sleep(30); assert wait_for_reconnect(d, 420), 'device did not come back after the reboot'
    assert d.cli('device', 'info')['boot_time'] != boot, 'kernel boot time unchanged: the device did not reboot'
    wait_usable(d, 180); assert d.cli('env')['platform_binary'] is True and d.cli('svc', 'status', 'com.openssh.sshd')['loaded']
    assert d.cli('fs', 'read', '/tmp/icli-reboot-marker', expected=1).get('error'), '/tmp survived the full reboot'
    d.observations.append('A full reboot clears /tmp, so the install fixtures and TestHost must be uploaded again before rerunning other groups.')

@case('repository_configuration', 'packages', ['pkg repos', 'pkg add-repo'])
def repositories(d):
    path, backup, url = d.sh(d.jb('/etc/apt/sources.list.d/icli.list')), tmp('repo-backup'), 'https://icli-acceptance.invalid/' + uuid.uuid4().hex
    saved = d.run(['test', '-e', path]).returncode == 0
    if saved: d.ok(['cp', '-p', path, backup], sudo=True)
    d.defer(d.ok, ['mv', backup, path] if saved else ['rm', '-f', path], sudo=True)
    assert d.cli('pkg', 'add-repo', url, sudo=True)['added'] is True and d.cli('pkg', 'add-repo', url, sudo=True)['added'] is False
    assert url in json.dumps(d.cli('pkg', 'repos'))
    d.cli('pkg', 'add-repo', 'invalid\nrepository', sudo=True, expected=1)

@case('system_dumps', 'system', ['device jetsam', 'svc dump', 'sec keychain database'])
def system_dumps(d):
    unpriv = d.cli('device', 'jetsam', unprivileged=d.can_drop_privileges)
    assert unpriv['memory'].get('hw_memsize', 0) > 0 and ('priorities' in unpriv or unpriv.get('priorities_error')), sorted(unpriv)
    priv = d.cli('device', 'jetsam', sudo=True); rows = priv.get('priorities', [])
    assert len(rows) > 10 and all(isinstance(r['name'], str) for r in rows), priv.get('priorities_error')
    assert any(r['name'] == 'SpringBoard' for r in rows), 'SpringBoard is not in a jetsam band'
    dump = d.cli('svc', 'dump', timeout=180)
    assert dump['count'] > 50 and dump['described'] + len(dump['errors']) >= dump['count'], {k: dump[k] for k in ('count', 'described')}
    refused_unprivileged(d, 'sec', 'keychain', 'database')
    kc = chk(d.cli('sec', 'keychain', 'database', sudo=True), source='database')
    assert kc['count'] == len(kc['items']) and all(i['protectedMetadata'] is True for i in kc['items']), sorted(kc)

@case('keychain_fixture', 'security', ['sec keychain list', 'sec keychain get', 'sec keychain add', 'sec keychain update', 'sec keychain delete'])
def keychain(d):
    kc, sel = d.sub('sec', 'keychain'), ('--class', 'generic_password', '--service', 'icli.acceptance.' + uuid.uuid4().hex, '--account', 'acceptance', '--group', 'icli.test')
    assert kc('list', *sel)['count'] == 0
    try:
        kc('add', *sel, '--data', 'fixture-before'); assert 'data' not in chk(kc('list', *sel), count=1)['items'][0]
        assert kc('get', *sel)['items'][0]['data'] == 'fixture-before'
        kc('update', *sel, '--data', 'fixture-after'); assert kc('get', *sel)['items'][0]['data'] == 'fixture-after'
        kc('delete', *sel, expected=1)
    finally: kc('delete', *sel, '--force')
    assert kc('list', *sel)['count'] == 0; kc('get', *sel, expected=1)

@case('trusted_roots', 'security', ['sec ca list', 'sec ca install', 'sec ca remove'])
def trusted_roots(d):
    ca, subject, path = d.sub('sec', 'ca', sudo=True), 'icli acceptance ' + uuid.uuid4().hex[:8], tmp('ca', '.pem')
    with tempfile.TemporaryDirectory() as work:  # The key goes with the folder, so nothing can ever be signed with this root.
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=' + subject,
                        '-keyout', work + '/key.pem', '-out', work + '/ca.pem'], check=True, capture_output=True)
        pem = Path(work, 'ca.pem').read_text()
    digest = sha(base64.b64decode(''.join(pem.split('-----')[2].split())))
    anchors = lambda: sorted(ca('list')['anchors'], key=lambda a: a['sha256'])
    d.defer(d.rm, path, path + '.bad'); d.b64write(path, pem.encode()); d.b64write(path + '.bad', pem.replace('CERTIFICATE', 'NOTHING').encode())
    before = anchors(); after = sorted([*before, {'sha256': digest, 'subject': subject}], key=lambda a: a['sha256'])
    d.defer(ca, 'remove', digest, '--force', expected=None)
    chk(ca('install', path), sha256=digest, subject=subject, domain='user'); assert anchors() == after
    chk(ca('install', '-', input=pem), sha256=digest); assert anchors() == after, 'installing it again changed the list'
    admin = ca('install', path, '--admin', expected=None)
    if admin.get('error') == 'unavailable': d.observations.append('This system has no admin trust domain: ' + admin['message'])
    else: chk(admin, sha256=digest, domain='admin'); assert anchors() == after
    assert ca('remove', digest, expected=1)['error'] == 'force_required' and anchors() == after
    chk(ca('remove', digest, '--force'), removed=True, sha256=digest); assert anchors() == before
    d.fail(('remove', digest, '--force'), ('remove', 'zz', '--force'), ('install', path + '.bad'), ('install', path + '.missing'), prefix=('sec', 'ca'), sudo=True)
    assert anchors() == before

@case('apfs_snapshots', 'system', ['fs snapshots list', 'fs snapshots delete'])
def apfs_snapshots(d):
    snaps, name = d.sub('fs', 'snapshots', sudo=True), 'orig-fs.disabled.rn-icli-acceptance-' + uuid.uuid4().hex
    before = chk(snaps('list'), mount='/'); assert all(isinstance(n, str) and n for n in before['snapshots']), before
    assert isinstance(snaps('list', '--mount', '/private/var')['snapshots'], list)
    assert snaps('delete', '--name', name, expected=1)['error'] == 'force_required'
    # A deleted snapshot cannot be put back, so the kernel is asked for one that does not exist.
    rest = dict(before=before['snapshots'], after=before['snapshots'], deleted=[], remaining=[])
    chk(snaps('delete', '--name', name, '--force'), already_deleted=[name], **rest)
    chk(snaps('delete', '--prefix', name, '--force'), already_deleted=[], **rest)
    d.fail(('--name', 'com.apple.os.update-' + name), ('--prefix', 'com.apple.'), ('--name', name, '--prefix', name), ('--name', name, '--mount', 'private/var'),
           ('--name', name, '--mount', '/no/such/folder'), prefix=('fs', 'snapshots', 'delete', '--force'), sudo=True)
    assert snaps('list') == before
    d.observations.append('No snapshot was deleted: the deletion was checked with a name that does not exist.')

@case('system_inspection', 'runtime', ['device network', 'device ioreg', 'sec ssl-killswitch'])
def system_inspection(d):
    assert any('127.0.0.1' in v for v in d.cli('device', 'network')['addresses'])
    assert (reg := d.cli('device', 'ioreg')), reg; assert isinstance(d.cli('sec', 'ssl-killswitch')['present'], bool)

@case('on_device_self_tests', 'runtime', ['tests'], fixture=True)
def on_device_self_tests(d):
    ocr = d.cli('screen', 'ocr', expected=None); unavail = ocr.get('error') == 'unavailable'
    exp_fail = {'ocr'} if ocr.get('error') and not unavail else set()
    def verify(rep, skipped, extra=()):
        fails, skipped = exp_fail | set(extra), skipped + unavail
        assert {r['name'] for r in rep['tests'] if r['result'] == 'failed'} == fails, rep
        assert next(r for r in rep['tests'] if r['name'] == 'ocr')['result'] == ('skipped' if unavail else 'passed' if 'ocr' not in fails else 'failed'), rep
        chk(rep, status=1 if fails else 0, failed=len(fails), skipped=skipped, complete=not fails and skipped == 0)
        assert rep['passed'] + rep['failed'] + rep['skipped'] == len(rep['tests']), rep
    assert 'no tests were run' in d.cli('tests', '--expect-layout', 'rootful' if d.layout != 'rootful' else 'rootless', expected=1)['message']
    inv = d.run([d.binary, 'tests', '--expect-layout', 'invalid']); assert inv.returncode != 0 and 'Expected layout must be' in inv.stderr, inv.stderr
    partial = d.cli('tests', '--expect-layout', d.layout, timeout=120, expected=1 if exp_fail else 0); verify(partial, 1)
    assert any(r['name'] == 'app_registration_refresh' and r['result'] == 'skipped' for r in partial['tests'])
    fixture = tmp('selftest-source', '.app'); d.upload(ROOT / '.build/install-fixtures/SelfTestFixture.app', fixture); d.defer(d.rm, fixture, recursive=True)
    res = d.cli('tests', '--expect-layout', d.layout, '--registration-fixture', fixture, timeout=120, expected=1 if exp_fail else 0)
    (ROOT / f'.build/selftest-{d.layout}.json').write_text(json.dumps(res, indent=2) + '\n'); verify(res, 0)
    verify(d.cli('tests', '--registration-fixture', fixture + '/missing.app', timeout=120, expected=1), 0, ('app_registration_refresh',))

@case('icon_cache', 'system', ['sb uicache'], fixture=True)
def icon_cache(d):
    pid = lambda: next(a['pid'] for a in d.running() if a['bundle_id'] == BUNDLE); before = pid()
    ref = chk(d.cli('sb', 'uicache', sudo=True, timeout=90), failed=[], unverified=[])
    assert ref['directory'].endswith('/Applications') and any(p.endswith('/IcliTestHost.app') for p in ref['unchanged']), ref
    assert before == pid(), 'refresh terminated or restarted an unchanged app'; assert d.frontmost()['bundle_id'] == BUNDLE

@case('loopback_packet_capture', 'network', ['net capture'])
def network_capture(d):
    for v in ('nan', '-1', '0', '61'): d.cli('net', 'capture', '--seconds=' + v, expected=1)
    d.fixture(); t0 = time.monotonic()
    with ThreadPoolExecutor(max_workers=1) as pool:
        cap = pool.submit(d.cli, 'net', 'capture', '--seconds', '3', '--interface', 'lo0', '--filter', 'udp port 54321', sudo=True)
        time.sleep(0.5); d.open('network-probe'); assert d.state()['network_bytes'] > 0; res = cap.result()
    assert 2 <= time.monotonic() - t0 < 8; d.defer(d.rm, res['path'], sudo=True, check=True)
    assert res['bytes'] > 24 and res['interface'] == 'lo0'
    assert 54321 in udp_ports(d.b64read(res['path'], sudo=True)), 'no UDP packet for port 54321 in the capture'

@case('network_ipv4', 'network', ['net ipv4 get', 'net ipv4 set manual', 'net ipv4 set dhcp'])
def network_ipv4(d):
    ip, ips = d.sub('net', 'ipv4'), d.sub('net', 'ipv4', 'set', sudo=True)
    fields = lambda a, m, r, *dns: ('--address', a, '--subnet-mask', m, '--router', r, *(x for s in dns for x in ('--dns', s)))
    d.fail(('get', '--interface', 'en0;x'), ('get', '--interface', 'icli99'), ('set', 'dhcp', '--interface', 'icli99'), ('set', 'manual', *fields('192.0.2', '255.255.255.0', '192.0.2.1')),
           ('set', 'manual', *fields('192.0.2.7', '255.0.255.0', '192.0.2.1')), ('set', 'manual', *fields('192.0.2.7', '255.255.255.0', '192.0.2.1', '::1')), prefix=('net', 'ipv4'), sudo=True)
    before = ip('get', expected=None); active = before.get('active', {})
    if before.get('method') != 'dhcp' or not all(active.get(k) for k in ('address', 'subnet_mask', 'router')):
        return d.observations.append(f'en0 has no address from DHCP that a fixed one could repeat, so its settings were not changed: {before}')
    assert before['managed'] is False, before
    assert any(a == 'en0 ' + active['address'] for a in d.cli('device', 'network')['addresses']), active
    def settled(what, pred):  # The interface takes its address anew, which can end the connection that carries an answer.
        def look():
            try: return ip('get', expected=None)
            except (AssertionError, subprocess.TimeoutExpired): return {}
        return poll(look, 60, 1, pred=lambda r: pred(r) and r.get('active', {}).get('address') == active['address'], msg=lambda r: f'en0 did not settle on {what}: {r}')
    def change(*args):
        try: return ips(*args, expected=None)
        except (AssertionError, subprocess.TimeoutExpired): d.observations.append(f'The connection ended during net ipv4 set {args[0]}; the settings were read back.')
    def back(): change('dhcp'); return settled('DHCP', lambda r: r.get('method') == 'dhcp')
    d.defer(back)
    # The address it has already, so that the device stays where it is.
    change('manual', *fields(active['address'], active['subnet_mask'], active['router'], *active['dns']))
    now = settled('a fixed address', lambda r: r.get('method') == 'manual')
    chk(now, managed=True, service=before['service'], dns=active['dns'], **{k: active[k] for k in ('address', 'subnet_mask', 'router')})
    after = back()
    assert {k: v for k, v in after.items() if k != 'active'} == {k: v for k, v in before.items() if k != 'active'}, (before, after)
    assert chk(ips('dhcp'), changed=False)['method'] == 'dhcp'

@case('local_host_name', 'network', ['net hostname get', 'net hostname set'])
def local_host_name(d):
    get, put = d.sub('net', 'hostname', 'get'), d.sub('net', 'hostname', 'set', sudo=True)
    d.fail(('bad_name',), ('bad.name',), ('bad-',), ('x' * 64,), (), ('name', '--restore'), prefix=('net', 'hostname', 'set'), sudo=True)
    before = get()
    if before['managed']: return d.observations.append(f'icli changed the host name before this run and it was not put back, so the case left it alone: {before}')
    d.defer(lambda: chk(get(), **before)); d.defer(put, '--restore', expected=None)
    for name in ('icli-' + uuid.uuid4().hex[:8] for _ in range(2)):
        assert put(name) == {'local_host_name': name, 'managed': True, 'changed': True} and get() == {'local_host_name': name, 'managed': True}
    assert put(name)['changed'] is False
    assert put('--restore') == {**before, 'changed': True} and get() == before and put('--restore')['changed'] is False

@case('static_host_names', 'network', ['net static-names'])
def static_host_names(d):
    names = d.sub('net', 'static-names'); first, second = (f'icli-{uuid.uuid4().hex[:8]}.local' for _ in range(2))
    d.fail(('192.0.2.7',), ('::1=' + first,), ('192.0.2.7=a b.local',), ('192.0.2.7=' + first + ',',), ('192.0.2.7=' + first, '--seconds=-1'), prefix=('net', 'static-names'))
    t0 = time.monotonic()
    held = names(f'192.0.2.7={first},{second}', '--seconds', '3', sudo=True); assert time.monotonic() - t0 >= 3, held
    chk(held, changed=True, entries=[{'address': '192.0.2.7', 'names': [first, second]}], resolved={first: ['192.0.2.7'], second: ['192.0.2.7']})
    # The first address went with the command that held it.
    chk(names('192.0.2.8=' + first, '--seconds', '0', sudo=True), resolved={first: ['192.0.2.8']})
    mobile = names('192.0.2.9=' + first, '--seconds', '0', expected=None, unprivileged=d.can_drop_privileges)
    if mobile.get('resolved') != {first: ['192.0.2.9']}: d.observations.append(f'net static-names works as root only on this system: {mobile}')

def udp_ports(capture):
    endian = '<' if capture[:4] in (b'\xd4\xc3\xb2\xa1', b'\x4d\x3c\xb2\xa1') else '>'
    link, ports, off = struct.unpack(endian + 'I', capture[20:24])[0], set(), 24
    while off + 16 <= len(capture):
        n = struct.unpack(endian + 'I', capture[off + 8:off + 12])[0]; frame = capture[off + 16:off + 16 + n]; off += 16 + n
        pkt = frame[4:] if link in (0, 108) else frame[14:]  # DLT_NULL/DLT_LOOP use 4-byte family header.
        if pkt[:1] and pkt[0] >> 4 == 4 and len(pkt) >= 20 and pkt[9] == 17:
            h = (pkt[0] & 0x0f) * 4; ports |= set(struct.unpack('>HH', pkt[h:h + 4]))
        elif pkt[:1] and pkt[0] >> 4 == 6 and len(pkt) >= 48 and pkt[6] == 17: ports |= set(struct.unpack('>HH', pkt[40:44]))
    return ports

@case('springboard_restart', 'system', ['sb respring'])
def springboard_restart(d):
    assert (before := d.pids('SpringBoard')), 'SpringBoard is not running'
    if (pc := d.check_passcode('sb respring was not run: SpringBoard restarts on the lock screen, and only an operator can unlock it.')) is None: return
    def trigger(prev, reason, pause=0, **kw):
        r = chk(d.cli('sb', 'respring', timeout=30, **kw), restarted=True, previous_pid=prev[0])
        assert r['pid'] != prev[0], r; pause and time.sleep(pause)
        if pc: d.wait_unlocked(reason)
        return r
    chk(trigger(before, 'sb respring', 3), method='frontboard_relaunch')
    poll(lambda: (d.cli('button', 'wake', expected=None), time.sleep(1), d.pids('SpringBoard', expected=None))[2], 30, 0, pred=lambda a: a and a != before, msg='SpringBoard did not restart')
    def settled():
        """iOS 26 and later answer "unlocked" for some seconds, until the new SpringBoard shows its lock screen."""
        d.wake_until(30, 1, unlocked_only=True); time.sleep(4); return d.cli('screen', 'info')
    poll(settled, 60, 0, pred=awake, msg='the device does not wake after sb respring')
    trigger(d.pids('SpringBoard'), 'sb respring as root', sudo=True)
    poll(settled, 60, 0, pred=lambda i: i['locked'] is False, msg='the device stays locked after sb respring as root')

def unsigned_code(binary):
    magic, _, _, _, count, _, _, _ = struct.unpack('<8I', binary[:32])
    assert magic == 0xfeedfacf, 'not a thin 64-bit Mach-O'
    data, off, end = bytearray(binary), 32, len(binary)
    for _ in range(count):
        cmd, size = struct.unpack('<2I', binary[off:off + 8])
        if cmd == 0x19:  # LC_SEGMENT_64: blank RootHide's section segname padding.
            for i in range(struct.unpack('<I', binary[off + 64:off + 68])[0]):
                h = off + 72 + i * 80; n = len(binary[h + 16:h + 32].split(b'\0', 1)[0]); data[h + 16 + n:h + 32] = bytes(16 - n)
        elif cmd == 0x1d: end = struct.unpack('<I', binary[off + 8:off + 12])[0]  # LC_CODE_SIGNATURE
        off += size
    return bytes(data[:end])

def command_inventory(cmd, prefix=()):
    if ch := cmd.get('subcommands', []): return [n for c in ch for n in command_inventory(c, prefix + (c['commandName'],))]
    return [' '.join(prefix)] if prefix and prefix != ('help',) else []

def observed_commands(cases, inventory):
    pairs = [(cmd, cmd.split()) for cmd in inventory]
    return {cmd for c in cases for t in c['trace'] for cmd, w in pairs if t.get('cli_arguments', [])[:len(w)] == w}

def main():
    p = argparse.ArgumentParser(description=__doc__)
    for fl, kw in (('--group', dict(choices=GROUPS, default='all')), ('--install', dict(action='store_true')),
                   ('--skip-reboot', dict(action='store_true', help='Leave out the reboot group (the run is then not a full run).')),
                   ('--case', dict(action='append', dest='cases', help='Run only named cases (repeatable).')),
                   ('--report', dict(default='.build/acceptance.json')),
                   ('--layout', dict(choices=list(BINARIES), default='rootless', help='Bootstrap layout the device is expected to use.'))):
        p.add_argument(fl, **kw)
    args = p.parse_args(); (ROOT / '.build').mkdir(exist_ok=True); d = Device(args.layout)
    if args.install: d.install()
    local = (ROOT / '.build/icli').read_bytes(); local_hash, dev_hash = sha(local), d.ok(['sha256sum', d.binary]).stdout.split()[0]
    if dev_hash != local_hash:  # RootHide re-signs Mach-O and stamps a section marker; compare code bytes.
        assert args.layout == 'roothide', 'device binary differs from local build'
        assert unsigned_code(d.ssh(shlex.join(['cat', d.binary]), capture_output=True, timeout=60, check=True).stdout) == unsigned_code(local), 'device binary differs from local build beyond RootHide signing'
    d.configure()
    fixtures = ('icli-install-fixture.deb', 'icli-install-fixture.ipa', 'icli-container-fixture.ipa')
    for name in fixtures:
        if (f := ROOT / '.build/install-fixtures' / name).exists(): d.upload(f, '/tmp/' + name)
    version = d.run([d.binary, '--version']).stdout.strip()
    inventory = command_inventory(json.loads(d.ok([d.binary, '--experimental-dump-help']).stdout)['command'])
    if args.cases and (unknown := set(args.cases) - {c[0] for c in CASES}): p.error('Unknown cases: ' + ', '.join(sorted(unknown)))
    ordered = [c for c in CASES if c[1] != 'reboot'] + [c for c in CASES if c[1] == 'reboot']
    selected = [c for c in ordered if args.group in ('all', c[1]) and (not args.cases or c[0] in args.cases) and not (args.skip_reboot and c[1] == 'reboot')]
    report = {'environment': args.layout, 'binary_sha256': local_hash, 'installed_binary_sha256': dev_hash, 'runner_sha256': sha(Path(__file__)),
              'version': version, 'device': d.cli('device', 'info'), 'cases': [], 'command_inventory': inventory,
              'full_run': args.group == 'all' and not args.cases and not args.skip_reboot, 'tested_at': datetime.now(timezone.utc).isoformat(),
              'planned_cases': [c[0] for c in selected]}
    try:
        for name, _, tools, test in selected:
            d.trace, d.observations, t0 = [], [], time.monotonic()
            try: test(d); res = {'name': name, 'tools': tools, 'passed': True}
            except Exception as e: res = {'name': name, 'tools': tools, 'passed': False, 'error': str(e)}
            res.update(seconds=round(time.monotonic() - t0, 3), trace=d.trace, observations=d.observations)
            report['cases'].append(res); report['completed_run'] = len(report['cases']) == len(report['planned_cases'])
            print(f"{'PASS' if res['passed'] else 'FAIL'} {name} {res.get('error', '')}", flush=True)
            report['untested_commands'] = sorted(set(inventory) - observed_commands(report['cases'], inventory))
            Path(args.report).write_text(json.dumps(report, ensure_ascii=False, indent=2))
    finally:
        d.trace = []
        try: d.rm('/var/tmp/icli-acceptance', *('/tmp/' + n for n in fixtures), sudo=True, recursive=True)
        except subprocess.TimeoutExpired: print('could not remove /var/tmp/icli-acceptance and the fixtures from the device', flush=True)
    return 0 if report['cases'] and (not report['full_run'] or not report['untested_commands']) and all(c['passed'] for c in report['cases']) else 1

if __name__ == '__main__': raise SystemExit(main())
