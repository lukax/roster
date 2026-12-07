"""Build-time inventory of the *staged* server and its embedded Llama Chat UI."""
import gzip
import hashlib
from html.parser import HTMLParser
from http.client import HTTPConnection
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import urljoin, urlsplit


class ProbeError(ValueError):
    pass


def local_path(parent, ref):
    # Never let a proxy, redirect, <base>, or absolute asset URL leave the probe.
    ref = ref.strip()
    if not ref or urlsplit(ref).scheme or ref.startswith('//') or '\\' in ref:
        raise ProbeError(f'non-local or empty bootstrap reference in {parent}: {ref!r}')
    return urljoin(parent, ref).split('#', 1)[0]


# The pinned dist contains generated Rollup modules, not paths to a node_modules tree.
STATIC_IMPORT = re.compile(r'''(?:^|(?<=[;}]))\s*(?:import\s*(?:[\w$*{},\s]+?\bfrom\s*)?|export\s*(?:\*|\{[^}]*\})\s*from\s*)["']([^"']+)["']''', re.M)
DYNAMIC_IMPORT = re.compile(r'''\bimport\s*\(\s*["']([^"']+)["']\s*\)''')
CSS_REF = re.compile(r'''(?:\burl\(\s*["']?([^)'"\s]+)|@import\s+["']([^"']+))''', re.I)


class Index(HTMLParser):
    def __init__(self):
        super().__init__()
        self.assets = []
        self.entry = False
        self.base = '/'
        self.tag = None
        self.closed = set()

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tag = tag
        if tag == 'base' and 'href' in attrs:
            self.base = local_path('/', attrs['href'])
        elif tag == 'meta' and attrs.get('http-equiv', '').lower() == 'refresh':
            raise ProbeError('unexpected redirect in embedded index')
        elif tag == 'link' and 'href' in attrs:
            rel = set(attrs.get('rel', '').lower().split())
            kind = attrs.get('as', '')
            if 'modulepreload' in rel:
                kind = 'js'
            elif 'stylesheet' in rel:
                kind = 'css'
            elif 'manifest' in rel:
                kind = 'manifest'
            elif rel & {'icon', 'apple-touch-icon', 'apple-touch-startup-image'}:
                kind = 'image'
            self.assets.append((attrs['href'], kind))
        elif 'src' in attrs:
            self.assets.append((attrs['src'], 'entry' if tag == 'script' else ''))
            self.entry |= tag == 'script'

    def handle_endtag(self, tag):
        self.closed.add(tag)
        self.tag = None

    def handle_data(self, data):
        if self.tag == 'script':
            # The SvelteKit SPA shell starts by importing its entry modules inline.
            if re.search(r'''https?://|["'`]//''', data, re.I):
                raise ProbeError('non-local URL in inline bootstrap script')
            imports = DYNAMIC_IMPORT.findall(data)
            if len(imports) != len(re.findall(r'\bimport\s*\(', data)):
                raise ProbeError('unrecognized computed import in inline bootstrap script')
            imports.extend(STATIC_IMPORT.findall(data))
            self.assets.extend((ref, 'entry') for ref in imports)
            self.entry |= bool(imports)
        elif self.tag == 'style':
            self.assets.extend(css_assets(data))


def css_assets(text):
    for url, imported in CSS_REF.findall(text):
        ref = url or imported
        if not ref.startswith(('data:', '#')):
            yield ref, 'css' if imported else ''


def fetch(http, path):
    # http.client does not honor HTTP proxy env vars or automatically follow redirects.
    http.request('GET', path, headers={'Accept-Encoding': 'gzip'})
    res = http.getresponse()
    body = res.read()
    if res.status != 200:
        raise ProbeError(f'{path}: HTTP {res.status}')
    encoding = res.getheader('Content-Encoding', 'identity').lower()
    if encoding == 'gzip':
        body = gzip.decompress(body)
    elif encoding != 'identity':
        raise ProbeError(f'{path}: unexpected encoding {encoding}')
    if not body.strip():
        raise ProbeError(f'{path}: empty response')
    return res.headers.get_content_type(), body


def inspect_ui(http):
    mime, body = fetch(http, '/')
    index = Index()
    text = body.decode('utf-8')
    index.feed(text)
    index.close()
    if mime != 'text/html' or not {'html', 'body'} <= index.closed or not index.entry:
        raise ProbeError('root is not a Llama Chat HTML document with a JavaScript entry point')
    identified = bool(re.search(r'llama chat|llama\.cpp', text, re.I))
    digests = {'/': hashlib.sha256(body).digest()}
    queue = [(local_path(index.base, ref), kind) for ref, kind in index.assets]
    seen = set()
    while queue:
        path, kind = queue.pop()
        if (path, kind) in seen:
            continue
        seen.add((path, kind))
        mime, body = fetch(http, path)
        digests[path] = hashlib.sha256(body).digest()
        if mime == 'text/html' or body.lstrip().startswith((b'<!doctype html', b'<html')):
            raise ProbeError(f'{path}: got an HTML page instead of an asset')
        refs = []
        if kind in ('entry', 'js', 'script') or urlsplit(path).path.endswith(('.js', '.mjs')):
            if mime not in ('text/javascript', 'application/javascript'):
                raise ProbeError(f'{path}: not JavaScript ({mime})')
            source = body.decode('utf-8')
            imports = STATIC_IMPORT.findall(source)
            # SvelteKit's split entry also imports its generated route nodes.
            # Other modules may lazily load optional tools that aren't bootstrap code.
            if kind == 'entry' or '/immutable/entry/' in path:
                imports.extend(DYNAMIC_IMPORT.findall(source))
                # Vite puts JS/CSS dependencies of its entry imports into a path
                # table; the HTML's modulepreload links don't include route CSS.
                table = re.search(r'\b__vite__mapDeps\s*=[^;\n]*?\.f\s*=\s*(\[[^\]\n]*\])', source)
                if table:
                    for dependency in json.loads(table[1]):
                        refs.append((dependency, ''))
            refs.extend((ref, 'js') for ref in imports)
        elif kind in ('css', 'style') or mime == 'text/css':
            if mime != 'text/css':
                raise ProbeError(f'{path}: not CSS ({mime})')
            refs = css_assets(body.decode('utf-8'))
        elif kind == 'manifest':
            manifest = json.loads(body)
            identified |= bool(re.search(r'llama chat|llama\.cpp', manifest['name'], re.I))
            refs = [(icon['src'], 'image') for icon in manifest.get('icons', [])]
        elif kind == 'image' and not mime.startswith('image/'):
            raise ProbeError(f'{path}: not an image ({mime})')
        for ref, asset_kind in refs:
            queue.append((local_path(path, ref), asset_kind))
    if not identified:
        raise ProbeError('embedded frontend does not identify itself as Llama Chat')

    for path in ('/_app/version.json', '/version.json'):
        try:
            _, body = fetch(http, path)
            data = json.loads(body)
            version = data.get('version') if isinstance(data, dict) else None
            if type(version) in (str, int) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+:-]{0,127}', str(version)):
                return f'build {version}'
        except (ValueError, gzip.BadGzipFile, EOFError):
            pass  # No usable version in this distribution. Identify the verified contents instead.
    digest = hashlib.sha256()
    for path in sorted(digests):
        digest.update(path.encode() + b'\0' + digests[path])
    return 'bootstrap SHA-256 ' + digest.hexdigest()


def inventory(server, home, release):
    # The probe reads versions only. Skipping Metal avoids a first-run GPU initialization
    # that exceeds the startup deadline on virtualized CI Macs without a real GPU.
    env = {'HOME': str(home), 'TMPDIR': str(home), 'PATH': '/usr/bin:/bin', 'LC_ALL': 'C', 'GGML_METAL_DEVICES': '0'}
    output = subprocess.check_output([server, '--version'], env=env, cwd=home,
                                     stderr=subprocess.STDOUT, text=True, timeout=15)
    version = re.search(r'^version: ([0-9][^\r\n]{0,159})$', output, re.M)
    if not version or not version[1].isprintable():
        raise ProbeError('staged llama-server did not report its version')
    # Before semantic versions, llama-server printed "<build> (<commit>)".
    build = re.search(r'\(build ([0-9]+), commit ', version[1]) or re.fullmatch(r'([0-9]+) \([^()]+\)', version[1])
    if not build:
        raise ProbeError('staged llama-server did not identify its build number')
    actual = 'b' + build[1]
    if actual != release:
        raise ProbeError(f'Expected {release}, but the staged runtime reports {actual}.')
    models = home / 'models'
    models.mkdir()
    args = [server, '--offline', '--host', '127.0.0.1', '--port', '0', '--threads-http', '2',
            '--models-dir', str(models), '--no-models-autoload', '--ui', '--path', '']
    log = home / 'probe.log'
    with log.open('wb') as out:
        proc = subprocess.Popen(args, env=env, cwd=home, stdout=out, stderr=out, stdin=subprocess.DEVNULL)
    try:
        # Ask the OS to assign the server a port. Never probe an existing listener.
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline and proc.poll() is None:
            address = re.search(rb'listening on http://127\.0\.0\.1:([0-9]+)\b', log.read_bytes())
            if address:
                http = HTTPConnection('127.0.0.1', int(address[1]), timeout=5)
                try:
                    return {'llamaVersion': version[1], 'webVersion': inspect_ui(http)}
                finally:
                    http.close()
            time.sleep(0.05)
        raise ProbeError('staged server did not start on loopback:\n' + log.read_text(errors='replace')[-2048:])
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


if __name__ == '__main__':
    server, destination, work = map(Path, sys.argv[1:4])
    try:
        with tempfile.TemporaryDirectory(dir=work) as home:
            result = inventory(server.resolve(), Path(home).resolve(), sys.argv[4])
        destination.write_bytes(plistlib.dumps(result))
    except (ValueError, OSError, EOFError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f'Cannot inventory the bundled llama.cpp and Llama Chat: {exc}')
