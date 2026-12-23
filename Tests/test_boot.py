"""Sends commands and files to VMs that are still booting: make test-boot.

They must reach the root disk, not the initrd. Needs guest/ (or an installed release) and a Mac that can run VMs.
"""
import os, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

VM_TR = os.path.abspath(sys.argv[1])
tmp = tempfile.mkdtemp(prefix='vmtr-boot-test.')


def vm_tr(*args):
    return subprocess.run([VM_TR, *args], cwd=tmp, capture_output=True, text=True, timeout=40)


def create(vm):
    r = vm_tr('init', vm, '--alpine')
    assert r.returncode == 0, r.stderr


def boot(vm, *options):
    log = open(f'{tmp}/{vm}.log', 'a')
    return subprocess.Popen([VM_TR, 'run', vm, *options, '--headless', '--memory', '512'],
                            cwd=tmp, stdin=subprocess.DEVNULL, stdout=log, stderr=log)


def first_answer(run, *args):
    """The first result that comes from the guest: until the agent is up there is none."""
    deadline = time.time() + 30
    while time.time() < deadline and run.poll() is None:
        r = vm_tr(*args)
        if r.returncode == 0:
            return r
        time.sleep(0.01)
    with open(f'{tmp}/{args[1].split(":")[0]}.log' if args[0] == 'exec' else os.devnull) as log:
        raise AssertionError(f'no answer to {args}: {r.stdout}{r.stderr}{log.read()[-500:]}')


def stop(vm, run):
    vm_tr('stop', vm)
    run.wait(20)


def check(kind, n):
    vm = f'{kind}{n}.vmtr'
    create(vm)
    run = boot(vm)
    try:
        if kind == 'exec':
            out = first_answer(run, 'exec', vm, '--', 'echo kept > /root/f; sync; cat /proc/mounts').stdout
            assert ' / ext4 ' in out, f'ran in the initrd:\n{out}'
        else:
            with open(f'{tmp}/{vm}.txt', 'w') as f:
                f.write('kept\n')
            first_answer(run, 'cp', f'{vm}.txt', f'{vm}:/root/f')
        stop(vm, run)
        run = boot(vm)
        # The first command after a boot reads the disk, too.
        out = first_answer(run, 'exec', vm, '--', 'cat /root/f || echo lost').stdout
        assert out == 'kept\n', f'the file is gone: {out}'
    finally:
        stop(vm, run)


def check_init(_, n):
    """With --init there is no root disk to wait for."""
    vm = f'init{n}.vmtr'
    os.mkdir(f'{tmp}/ctl')
    with open(f'{tmp}/ctl/init.sh', 'w') as f:
        f.write('trap "poweroff -f" TERM\nwhile :; do sleep 0.1; done\n')
    create(vm)
    run = boot(vm, '--mount', f'{tmp}/ctl:/ctl', '--init', '/ctl/init.sh')
    try:
        began = time.time()
        first_answer(run, 'exec', vm, '--', 'test -f /ctl/init.sh')
        assert time.time() - began < 15, 'exec waited for a root disk'
    finally:
        stop(vm, run)


guest = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'guest')
for var, name in [('VM_TR_KERNEL', 'vmlinuz'), ('VM_TR_INITRD', 'initrd.img')]:
    if os.path.exists(f'{guest}/{name}'):
        os.environ.setdefault(var, f'{guest}/{name}')
if 'VM_TR_ALPINE' not in os.environ and os.path.exists(f'{guest}/rootfs.raw'):  # make-guest.sh leaves no template
    r = vm_tr('import', f'{guest}/rootfs.raw', 'alpine.vmtr')
    assert r.returncode == 0, r.stderr
    os.environ['VM_TR_ALPINE'] = f'{tmp}/alpine.vmtr'

tests = [(check, 'exec', n) for n in range(3)] + [(check, 'cp', n) for n in range(3)] + [(check_init, 'init', 0)]
failed = 0
with ThreadPoolExecutor(3) as pool:
    jobs = [(f'{kind} {n}', pool.submit(f, kind, n)) for f, kind, n in tests]
    for name, job in jobs:
        try:
            job.result()
            print(f'PASS: {name}')
        except Exception as e:
            failed += 1
            print(f'FAIL: {name}: {e}')
shutil.rmtree(tmp)
sys.exit(failed > 0)
