"""Pulls images from a registry on 127.0.0.1 and looks at them in a VM: make test-pull.

Needs the guest's kernel and initrd (guest/ or an installed release) and a Mac that can run VMs.
The images hold no programs: their shell is the busybox that `vm-tr pull` adds.
"""
import gzip, hashlib, io, json, os, shutil, subprocess, sys, tarfile, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VM_TR = os.path.abspath(sys.argv[1])
MANIFEST = 'application/vnd.oci.image.manifest.v1+json'
INDEX = 'application/vnd.oci.image.index.v1+json'
LAYER = 'application/vnd.oci.image.layer.v1.tar'
blobs, tags = {}, {}


def add(data):
    digest = 'sha256:' + hashlib.sha256(data).hexdigest()
    blobs[digest] = data
    return digest


def tar(*entries):
    """(path, content); None: a directory; ('path', '->target'): a symbolic link."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w') as t:
        for path, content in entries:
            e = tarfile.TarInfo(path)
            e.mode = 0o755
            if content is None:
                e.type = tarfile.DIRTYPE
            elif content.startswith('->'):
                e.type, e.linkname = tarfile.SYMTYPE, content[2:]
            else:
                e.size = len(content)
            t.addfile(e, io.BytesIO((content or '').encode()) if e.isreg() else None)
    return out.getvalue()


def image(*digests, media=LAYER + '+gzip'):
    config = add(json.dumps({'os': 'linux', 'architecture': 'arm64', 'config': {'Env': ["GREETING=it's here"]}}).encode())
    return json.dumps({'schemaVersion': 2, 'mediaType': MANIFEST, 'config': {'digest': config},
                       'layers': [{'mediaType': media, 'digest': d} for d in digests]}).encode()


base = add(gzip.compress(tar(
    ('bin', None), ('bin/sh', '->/sbin/vmtr/busybox'), ('gone', 'lower'), ('kept', 'lower'),
    ('opaque', None), ('opaque/old', 'lower'), ('opaque/both', 'lower'), ('opaque/.hidden', 'lower'),
    ('readded', None), ('readded/x', 'lower'), ('a file', 'lower'), ('dir-to-file', None), ('dir-to-file/x', 'lower'),
    ('file-to-dir', 'lower'), ('real', None), ('real/lower', 'lower'), ('link', '->real'))))
top = tar(
    ('opaque', None), ('opaque/new', 'upper'), ('opaque/both', 'upper'), ('opaque/.wh..wh..opq', ''),
    ('.wh.gone', ''), ('.wh.a file', ''), ('readded/x', 'upper'), ('readded/.wh.x', ''),
    ('dir-to-file', 'upper'), ('file-to-dir', None), ('file-to-dir/x', 'upper'), ('link', None), ('link/upper', 'upper'))
tags['layers'] = image(base, add(gzip.compress(top)))
tags['plain'] = image(base, add(top), media=LAYER)
tags['index'] = json.dumps({'schemaVersion': 2, 'mediaType': INDEX, 'manifests': [
    {'digest': add(b'{}'), 'platform': {'os': 'linux', 'architecture': 'amd64'}},
    {'digest': add(tags['layers']), 'platform': {'os': 'linux', 'architecture': 'arm64'}}]}).encode()
wrong = 'sha256:' + hashlib.sha256(b'something else').hexdigest()
blobs[wrong] = gzip.compress(tar(('tampered', 'yes')))
tags['tampered'] = image(base, wrong)
tags['truncated'] = image(base, add(gzip.compress(os.urandom(200000))[:100000]))
tags['large'] = image(base, add(gzip.compress(tar(('large', 'x' * 20_000_000)))))
zstd = shutil.which('zstd')
tags['zstd'] = image(base, add(subprocess.run(['zstd', '-c'], input=top, stdout=subprocess.PIPE, check=True).stdout)
                     if zstd else add(b'\x28\xb5\x2f\xfd rest'), media=LAYER + '+zstd')

tokens = {'given': 0, 'uses': 0}


class Registry(BaseHTTPRequestHandler):
    def do_GET(self):
        key = self.path.rsplit('/', 1)[-1]
        if self.path.startswith('/token'):
            tokens.update(given=tokens['given'] + 1, uses=0)
            return self.answer(200, json.dumps({'token': f"t{tokens['given']}"}).encode())
        if self.path.startswith('/v2/private/'):
            tokens['uses'] += 1  # each token is good for two requests
            if self.headers.get('Authorization') != f"Bearer t{tokens['given']}" or tokens['uses'] > 2:
                return self.answer(401, b'')
        body = (tags.get(key) or blobs.get(key)) if '/manifests/' in self.path else blobs.get(key)
        self.answer(200 if body is not None else 404, body or b'')

    def answer(self, status, body):
        self.send_response(status)
        if status == 401:
            self.send_header('WWW-Authenticate', f'Bearer realm="http://{HOST}/token",service="test"')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(('127.0.0.1', 0), Registry)
HOST = f'localhost:{server.server_port}'
threading.Thread(target=server.serve_forever, daemon=True).start()
work = tempfile.mkdtemp(prefix='vmtr-pull-test.', dir='/tmp')

LOOK = ('cd /; BB=/sbin/vmtr/busybox; . /etc/vmtr-env.sh; echo "$GREETING"; $BB find opaque readded dir-to-file file-to-dir link real '
        '-type f | $BB sort | while read f; do echo "$f=$($BB cat $f)"; done; $BB cat kept; echo; $BB ls -d gone "a file" tampered 2>/dev/null; '
        '$BB find / -xdev -name ".wh.*"; echo end')
# As in Docker, a directory replaces a link to one.
EXPECTED = """it's here
dir-to-file=upper
file-to-dir/x=upper
link/upper=upper
opaque/both=upper
opaque/new=upper
readded/x=upper
real/lower=lower
lower
end
"""


def run(*args, timeout=40):
    r = subprocess.run([VM_TR, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    return r.returncode, r.stdout.decode(errors='replace')


def works(name, ref):
    file = f'{work}/{name}.vmtr'
    code, out = run('pull', f'{HOST}/{ref}', file, '--size', '64M')
    if code != 0:
        return f'pull failed: {out}'
    vm = subprocess.Popen([VM_TR, 'run', file, '--headless', '--memory', '512'], stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if run('exec', file, 'read -r a < /etc/hostname && [ $$ -gt 1 ] && /sbin/vmtr/busybox grep -q " / ext4" /proc/mounts')[0] == 0:
                break
            time.sleep(0.1)
        got = run('exec', file, LOOK)[1]
        run('stop', file)
        vm.wait(10)
    finally:
        if vm.poll() is None:
            vm.kill()
    return None if got == EXPECTED else f'got:\n{got}'


def fails(name, ref, message, size='64M'):
    file = f'{work}/{name}.vmtr'
    code, out = run('pull', f'{HOST}/{ref}', file, '--size', size)
    last = out.strip().splitlines()[-1]
    if code == 0 or message not in last:
        return f'exit {code}, {last!r} does not say {message!r}'
    return 'left its file behind' if os.path.exists(file) else None


digest = 'sha256:' + hashlib.sha256(tags['layers']).hexdigest()
CASES = {
    'whiteouts and replaced entries': lambda: works('layers', 'img:layers'),
    'uncompressed layers': lambda: works('plain', 'img:plain'),
    'multi-platform index': lambda: works('index', 'img:index'),
    'tag with a digest': lambda: works('digest', f'img:nonsense@{digest}'),
    'tokens that expire': lambda: works('private', 'private/img:layers'),
    'zstd layers': lambda: works('zstd', 'img:zstd') if zstd else fails('zstd', 'img:zstd', 'install zstd'),
    'tampered layer': lambda: fails('tampered', 'img:tampered', 'layer 2/2 is damaged'),
    'damaged archive': lambda: fails('truncated', 'img:truncated', 'building the disk failed: '),
    'image larger than the disk': lambda: fails('large', 'img:large', 'the image needs more than --size 16M', '16M'),
    'unknown tag': lambda: fails('none', 'img:none', 'HTTP 404'),
}
try:
    with ThreadPoolExecutor(3) as pool:
        results = {name: pool.submit(case) for name, case in CASES.items()}
    bad = 0
    for name, result in results.items():
        problem = result.exception() or result.result()
        bad += problem is not None
        print(f"{'FAIL' if problem else 'PASS'}: {name}" + (f'\n{problem}' if problem else ''))
finally:
    shutil.rmtree(work)
sys.exit(1 if bad else 0)
