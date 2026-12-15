#!/usr/bin/env python3
"""Build Tests/HostSoak and run it on the acceptance device as a long-running
IcliKit host. Uses the same SSH settings as scripts/acceptance.py."""
import argparse, json, plistlib, runpy, subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[1]; scratch = root / '.build/host-soak'
p = argparse.ArgumentParser(description=__doc__)
for fl, kw in (('--iterations', dict(type=int, default=150)), ('--root', dict(action='store_true', help='Run as root, the way a launch daemon does.')), ('--report', dict(default='.build/host-soak.json'))):
    p.add_argument(fl, **kw)
args = p.parse_args()
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
cmd = ['swift', 'build', '--package-path', str(root / 'Tests/HostSoak'), '--scratch-path', str(scratch), '-c', 'release', '--triple', 'arm64-apple-ios15.0', '--sdk', sdk, '--product', 'IcliHostSoak']
subprocess.run(cmd, check=True)
signed = scratch / 'IcliHostSoak'
signed.write_bytes((Path(subprocess.check_output(cmd + ['--show-bin-path'], text=True).strip()) / 'IcliHostSoak').read_bytes()); signed.chmod(0o755)
ent = plistlib.loads((root / 'Resources/icli.entitlements').read_bytes())
ent['application-identifier'] = ent['com.apple.application-identifier'] = 'dev.owngoal.icli.HostSoak'
(scratch / 'soak.entitlements').write_bytes(plistlib.dumps(ent))
subprocess.run(['ldid', f'-S{scratch}/soak.entitlements', str(signed)], check=True)
device, folder = runpy.run_path(str(root / 'scripts/acceptance.py'))['Device'](), '/var/tmp/icli-host-soak'
# RootHide binaries find the jbroot through a .jbroot link beside them.
device.ok(f'rm -rf {folder} && mkdir {folder} && if [ -L /usr/bin/.jbroot ]; then ln -s ../../../.jbroot {folder}/.jbroot; fi')
device.upload(signed, folder + '/IcliHostSoak')
try: r = device.run(f'SOAK_ITERATIONS={args.iterations} {folder}/IcliHostSoak', timeout=1800, sudo=args.root)
finally: device.run(['rm', '-rf', folder], sudo=args.root)
print(r.stdout)
if r.stderr: print(r.stderr)
report = (json.loads(r.stdout) if r.stdout.strip().startswith('{') else {'stderr': r.stderr}) | {'exit': r.returncode}
(root / args.report).write_text(json.dumps(report, indent=2) + '\n')
raise SystemExit(r.returncode)
