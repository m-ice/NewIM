#!/usr/bin/env python3
"""Explicit verified source preparation and offline native compilation."""
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
LOCK = json.loads((HERE / 'source-lock.json').read_text())
CACHE = ROOT / 'target' / 'newim-sqlite'
SOURCE = CACHE / LOCK['archive_sha256']
MSVC_TARGET = 'x86_64-pc-windows-msvc'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def command(args, **kwargs):
    print('+', ' '.join(map(str, args)), flush=True)
    return subprocess.run(args, check=True, timeout=180, **kwargs)


def prepare():
    CACHE.mkdir(parents=True, exist_ok=True)
    if SOURCE.exists():
        verify_source()
        print('verified cached SQLite source')
        return
    with urllib.request.urlopen(LOCK['url'], timeout=60) as response:
        archive = response.read(8 * 1024 * 1024 + 1)
    if hashlib.sha256(archive).hexdigest() != LOCK['archive_sha256']:
        raise RuntimeError('SQLite archive checksum mismatch')
    with tempfile.TemporaryDirectory(prefix='prepare-', dir=CACHE) as directory:
        tmp = Path(directory)
        with zipfile.ZipFile(io.BytesIO(archive)) as bundle:
            for name in ['sqlite3.c', 'sqlite3.h', 'sqlite3ext.h']:
                data = bundle.read('sqlite-amalgamation-3530400/' + name)
                (tmp / name).write_bytes(data)
        if hashlib.sha3_256((tmp / 'sqlite3.c').read_bytes()).hexdigest() != LOCK['sqlite3_c_sha3_256']:
            raise RuntimeError('SQLite source checksum mismatch')
        manifest = {name: digest(tmp / name) for name in ['sqlite3.c', 'sqlite3.h', 'sqlite3ext.h']}
        if manifest != LOCK['files_sha256']:
            raise RuntimeError('SQLite headers/source checksum mismatch')
        (tmp / 'files.json').write_text(json.dumps(manifest, sort_keys=True))
        # An exclusive destination avoids replacing another preparer's source.
        os.rename(tmp, SOURCE)
    verify_source()


def verify_source():
    if not SOURCE.is_dir():
        raise RuntimeError('SQLite source missing; run make store-prepare explicitly')
    for name, expected in LOCK['files_sha256'].items():
        if name not in {'sqlite3.c', 'sqlite3.h', 'sqlite3ext.h'} or digest(SOURCE / name) != expected:
            raise RuntimeError('SQLite source cache checksum mismatch')
    if hashlib.sha3_256((SOURCE / 'sqlite3.c').read_bytes()).hexdigest() != LOCK['sqlite3_c_sha3_256']:
        raise RuntimeError('SQLite source identity mismatch')


def configuration():
    system = platform.system()
    if system not in {'Darwin', 'Linux', 'Windows'}:
        raise RuntimeError('Native toolchain not verified for this host')
    target = subprocess.check_output(['rustc', '-vV'], text=True, timeout=10).split('host: ', 1)[1].splitlines()[0]
    if system == 'Windows':
        if target != MSVC_TARGET:
            raise RuntimeError(f'Use the {MSVC_TARGET} Rust toolchain')
        cc, ar = msvc_tools()
        compiler = msvc_version(cc)
    else:
        cc, ar = Path('/usr/bin/cc'), Path('/usr/bin/ar')
        if not cc.exists() or not ar.exists():
            raise RuntimeError('C compiler and archiver required')
        compiler = subprocess.check_output([str(cc), '--version'], text=True, timeout=10)
    config = {'target': target, 'compiler': compiler, 'compiler_path': str(cc.resolve()), 'flags': LOCK['flags'], 'source': LOCK['archive_sha256']}
    if system == 'Windows':
        config['archiver'] = msvc_version(ar)
        config['archiver_path'] = str(ar.resolve())
        config['target_flags'] = ['/nologo', '/utf-8', '/O2', '/MD', '/std:c11']
        driver_flags = {'-O2', '-fPIC'}
        locked_defines = [flag for flag in LOCK['flags'] if flag not in driver_flags]
        if not driver_flags.issubset(LOCK['flags']) or any(not flag.startswith('-D') for flag in locked_defines):
            raise RuntimeError('Unsupported MSVC equivalent of a locked SQLite flag')
        config['defines'] = ['/D' + flag[2:] for flag in locked_defines]
        config['sdk_version'] = os.environ.get('WindowsSDKVersion', '').rstrip('\\/')
        config['toolset_version'] = os.environ.get('VCToolsVersion', '')
        if not config['sdk_version'] or not config['toolset_version']:
            raise RuntimeError('Load the Visual Studio x64 developer environment')
    if system == 'Darwin':
        arch = {'aarch64-apple-darwin': 'arm64', 'x86_64-apple-darwin': 'x86_64'}.get(target)
        if arch is None:
            raise RuntimeError('Unsupported macOS Rust host')
        target_flags = ['-arch', arch]
        minimum = os.environ.get('MACOSX_DEPLOYMENT_TARGET')
        if minimum:
            target_flags.append('-mmacosx-version-min=' + minimum)
        config['target_flags'] = target_flags
    key = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
    return CACHE / target / key, config, cc, ar


def msvc_tools():
    # CL and LINK read options from the environment as well as the command line.
    overrides = [name for name in ('CL', '_CL_', 'LINK', '_LINK_') if os.environ.get(name)]
    if overrides:
        raise RuntimeError('Clear MSVC option overrides before building: ' + ', '.join(overrides))
    cc, ar = shutil.which('cl.exe'), shutil.which('lib.exe')
    if not cc or not ar:
        raise RuntimeError('Use the Visual Studio x64 developer environment with cl.exe and lib.exe')
    target = os.environ.get('VSCMD_ARG_TGT_ARCH', '').lower()
    if target != 'x64':
        raise RuntimeError('The Visual Studio developer environment must target x64')
    return Path(cc), Path(ar)


def msvc_version(tool):
    librarian = tool.name.lower() == 'lib.exe'
    args = [str(tool)] if librarian else [str(tool), '/?']
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            env=dict(os.environ, VSLANG='1033'), text=True, errors='replace', timeout=10)
    lines = result.stdout.splitlines()
    if librarian:
        # LIB prints its version and usage without input. The usage exit status
        # does not determine whether its version banner is present.
        for line in (line.strip() for line in lines):
            if re.fullmatch(r'Microsoft (?:\(R\)|®) Library Manager Version \d+(?:\.\d+){2,3}', line):
                return line
    elif result.returncode == 0 and lines:
        return lines[0].strip()
    detail = result.stdout.strip()[:400] or 'no tool output'
    raise RuntimeError(f'Could not identify {tool.name} (exit {result.returncode}): {detail}')


def build():
    verify_source()
    dest, config, cc, ar = configuration()
    if (dest / 'engine.json').exists():
        verify_engine(dest)
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='compile-', dir=dest.parent) as temporary:
        stage = Path(temporary)
        compile_engine(stage, config, cc, ar)
        try:
            os.rename(stage, dest)
        except OSError as error:
            if error.errno not in (errno.EEXIST, errno.ENOTEMPTY) and not (
                config['target'] == MSVC_TARGET and getattr(error, 'winerror', None) == 183
            ):
                raise
            verify_engine(dest)


def engine_outputs(target):
    return ('sqlite3.lib', 'probe.exe') if target == MSVC_TARGET else ('libsqlite3.a', 'probe')


def compile_engine(dest, config, cc, ar):
    target_flags = config.get('target_flags', [])
    archive_name, probe_name = engine_outputs(config['target'])
    archive = dest / archive_name
    probe_binary = dest / probe_name
    probe = dest / 'probe.c'
    probe.write_text('#include "sqlite3.h"\n#include <string.h>\n#include <stdio.h>\nint main(void) {\n'
        'if(sqlite3_libversion_number()!=3053004 || strcmp(sqlite3_sourceid(),'+json.dumps(LOCK['source_id'])+')) return 1;\n'
        'if(!sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") || !sqlite3_compileoption_used("THREADSAFE=1") || !sqlite3_compileoption_used("DQS=0")) return 2;\n'
        'printf("SQLite %s %s\\n",sqlite3_libversion(),sqlite3_sourceid()); return 0; }\n')
    if config['target'] == MSVC_TARGET:
        sqlite_obj = dest / 'sqlite3.obj'
        command([str(cc), *target_flags, *config['defines'], '/c', str(SOURCE / 'sqlite3.c'),
                 f'/Fo{sqlite_obj}'], cwd=dest)
        command([str(ar), '/nologo', f'/OUT:{archive}', str(sqlite_obj)], cwd=dest)
        command([str(cc), *target_flags, f'/I{SOURCE}', str(probe), str(archive),
                 f'/Fe{probe_binary}'], cwd=dest)
    else:
        sqlite_obj = dest / 'sqlite3.o'
        command([str(cc), *target_flags, *LOCK['flags'], '-c', str(SOURCE / 'sqlite3.c'), '-o', str(sqlite_obj)])
        command([str(ar), 'crs', str(archive), str(sqlite_obj)])
        command([str(cc), *target_flags, '-O2', '-I', str(SOURCE), str(probe), str(archive),
                 '-lm', '-lpthread', '-o', str(probe_binary)])
    command([str(probe_binary)])
    config['files'] = {name: digest(dest / name) for name in (archive_name, probe_name)}
    (dest / 'engine.json').write_text(json.dumps(config, sort_keys=True, indent=2)+'\n')
    (dest / 'identity').write_text(LOCK['source_id']+'\n')


def verify_engine(dest):
    if not (dest / 'engine.json').is_file():
        raise RuntimeError('Native SQLite engine missing; run make store-engine explicitly')
    record = json.loads((dest / 'engine.json').read_text())
    archive, probe = engine_outputs(record['target'])
    for name in (archive, probe):
        if digest(dest / name) != record['files'][name]:
            raise RuntimeError('Native SQLite cache checksum mismatch')
    command([str(dest / probe)])


def cargo_environment(dest):
    env = {key: value for key, value in os.environ.items() if not key.startswith(('SQLITE3_', 'SQLCIPHER_', 'LIBSQLITE3_'))}
    env.update(SQLITE3_LIB_DIR=str(dest), SQLITE3_INCLUDE_DIR=str(SOURCE), SQLITE3_STATIC='1', SQLITE3_NO_PKG_CONFIG='1', NEWIM_SQLITE_ENGINE=str(dest))
    return env


def run(args):
    verify_source()
    dest, _, _, _ = configuration()
    verify_engine(dest)
    if not args or args[0] != 'cargo' or '--locked' not in args or '--offline' not in args:
        raise RuntimeError('Native runner requires cargo --locked --offline')
    # No shell interpolation and no network fetch in this path.
    command(args, cwd=ROOT, env=cargo_environment(dest))


if __name__ == '__main__':
    try:
        mode = sys.argv[1]
        if mode == 'prepare': prepare()
        elif mode == 'build': build()
        elif mode == 'run': run(sys.argv[2:])
        else: raise RuntimeError('expected prepare, build or run')
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print('SQLite build failed:', str(error), file=sys.stderr)
        sys.exit(1)
