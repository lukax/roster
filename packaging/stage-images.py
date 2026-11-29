"""Stage a flat, relocatable Mach-O closure for the runtime's known entry images."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


BREW_SSL = re.compile(r'/opt/homebrew/(?:opt/openssl@\d+|Cellar/openssl@\d+/[^/]+)/lib/(lib(?:ssl|crypto)\.\d+\.dylib)')
SSL_NAME = re.compile(r'lib(?:ssl|crypto)\.\d+\.dylib')


def commands(image, portable):
    text = subprocess.check_output(['/usr/bin/otool', '-arch', 'arm64', '-l', image], text=True)
    for block in text.split('Load command ')[1:]:
        cmd = re.search(r'^\s*cmd (LC_\w+)\s*$', block, re.M).group(1)
        if portable and cmd == 'LC_BUILD_VERSION':
            minimum = re.search(r'^\s*minos (\S+)', block, re.M)
            if not minimum or (tuple(map(int, minimum[1].split('.'))) + (0, 0))[:3] > (14, 0, 0):
                raise SystemExit(f'{image} does not support macOS 14.0')
        if cmd == 'LC_RPATH' or cmd.endswith('DYLIB'):
            value = re.search(r'^\s*(?:path|name) (.+) \(offset \d+\)$', block, re.M)
            if not value:
                raise SystemExit(f'Cannot read {cmd} in {image}')
            yield cmd, value.group(1)


def stage(source, helpers, licenses, host_only, names):
    images = {name: source / name for name in names}
    queue = list(images)
    if (source / 'libggml-rpc.1.dylib').exists():
        queue.append('libggml-rpc.1.dylib')
        images[queue[-1]] = source / queue[-1]
    for name in queue:
        original = images[name]
        image = helpers / name
        shutil.copyfile(original, image)
        image.chmod(0o755)
        subprocess.run(['/usr/bin/lipo', image, '-verify_arch', 'arm64'], check=True)
        edits = []
        loader_path = False
        for cmd, value in commands(image, not host_only):
            if cmd == 'LC_RPATH':
                if value == '@loader_path':
                    loader_path = True
                elif host_only:
                    edits += ['-delete_rpath', value]
                else:
                    raise SystemExit(f'Nonportable runpath in {name}: {value}')
            elif cmd == 'LC_ID_DYLIB':
                if value != '@rpath/' + name:
                    if not host_only:
                        raise SystemExit(f'Nonportable install name in {name}: {value}')
                    edits += ['-id', '@rpath/' + name]
            elif value.startswith(('/usr/lib/', '/System/Library/')):
                continue
            elif value.startswith(('@rpath/', '@loader_path/')):
                dep = value.split('/', 1)[1]
                if dep not in images:
                    if not (host_only and SSL_NAME.fullmatch(dep)):
                        raise SystemExit(f'Missing bundled dependency of {name}: {value}')
                    images[dep] = source / dep
                    queue.append(dep)
            else:
                # A legacy local build may link Homebrew OpenSSL. Vendor only
                # this known dependency and license, never arbitrary host files.
                match = BREW_SSL.fullmatch(value) if host_only else None
                if not match:
                    raise SystemExit(f'Unbundled dependency of {name}: {value}')
                dep = match[1]
                path = Path(value).resolve(strict=True)
                if dep in images and not images[dep].samefile(path):
                    raise SystemExit(f'Conflicting libraries for {dep}')
                if dep not in images:
                    images[dep] = path
                    queue.append(dep)
                shutil.copyfile(path.parent.parent / 'LICENSE.txt', licenses / 'OpenSSL-LICENSE.txt')
                edits += ['-change', value, '@rpath/' + dep]
        if not loader_path:
            if not host_only:
                raise SystemExit(f'Missing @loader_path runpath in {name}')
            edits += ['-add_rpath', '@loader_path']
        if edits:
            subprocess.run(['/usr/bin/install_name_tool', *edits, image], check=True)
        for cmd, value in commands(image, not host_only):
            if cmd == 'LC_RPATH':
                valid = value == '@loader_path'
            else:
                valid = value.startswith(('/usr/lib/', '/System/Library/')) or (
                    value.startswith(('@rpath/', '@loader_path/')) and value.split('/', 1)[1] in images)
            if not valid:
                raise SystemExit(f'Nonportable final linkage in {name}: {value}')
        signer = os.environ.get('CODESIGN_IDENTITY') or '-'
        args = [] if signer == '-' else ['--options', 'runtime']
        if os.environ.get('timestamp') == '--timestamp=none':
            args.append('--timestamp=none')
        subprocess.run(['/usr/bin/codesign', '--force', *args, '--sign', signer, image], check=True)
    if any(SSL_NAME.fullmatch(name) for name in queue) and not (licenses / 'OpenSSL-LICENSE.txt').is_file():
        raise SystemExit('Missing OpenSSL license for bundled libraries')


if __name__ == '__main__':
    source, helpers, licenses, mode, *names = sys.argv[1:]
    stage(Path(source), Path(helpers), Path(licenses), mode == 'host-only', names)
