#!/usr/bin/env python3
"""Builds the mod's IPA on Codemagic, over several builds if one is not long enough (see codemagic.yaml).

Codemagic keeps the cache of a successful build only. So this ends without an error also when the time ran out or the
code did not compile, and says what happened in out/RESULT.txt. The IPA holds the api_hash: only its encrypted copy
goes to out/, and the secrets are cut out of everything that is written there.
"""
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HOME = os.path.expanduser('~')
BAZEL_CACHE = os.path.join(HOME, 'telegram-bazel-cache')
SAVED_CACHE = os.path.join(HOME, 'mod-cache')
PACKED_CACHE = os.path.join(SAVED_CACHE, 'bazel.tar.zst')
OUT = 'out'
IPA = 'bazel-bin/Telegram/Telegram.ipa'
PROFILES = 'build-system/fake-codesigning/profiles'

# From the start of the build: packing and uploading the cache must fit into what is left of 120 minutes.
BUILD_UNTIL_MINUTES = float(os.environ.get('MOD_BUILD_UNTIL_MINUTES', '97'))
MAX_PACKED_BYTES = 2_900_000_000


def started_at():
    try:
        with open(os.path.join(HOME, 'mod-started')) as file:
            return float(file.read())
    except (OSError, ValueError):
        return time.time()


def redact(text):
    for name in ('TG_API_HASH', 'IPA_PASSWORD', 'TG_API_ID'):
        value = os.environ.get(name, '').strip()
        if value:
            text = text.replace(value, '***')
    return text


def unpack_cache():
    os.makedirs(BAZEL_CACHE, exist_ok=True)
    os.makedirs(SAVED_CACHE, exist_ok=True)
    if not os.path.exists(PACKED_CACHE):
        print('No saved cache: building from the beginning')
        return
    print('Saved cache: {} MB'.format(os.path.getsize(PACKED_CACHE) // 1_000_000))
    result = subprocess.run(['/bin/bash', '-o', 'pipefail', '-c', 'zstd -dc "$0" | tar -xf - -C "$1"', PACKED_CACHE, BAZEL_CACHE])
    if result.returncode != 0:
        print('The saved cache is damaged: building from the beginning')
        shutil.rmtree(BAZEL_CACHE)
        os.makedirs(BAZEL_CACHE)


def pack_cache():
    """The largest files go first when the whole does not fit; bazel builds again what is missing."""
    files = []
    for directory, subdirectories, names in os.walk(BAZEL_CACHE):
        if directory == BAZEL_CACHE:
            # Bazel's own unfinished files.
            subdirectories[:] = [name for name in subdirectories if name not in ('tmp', 'gc')]
        for name in names:
            path = os.path.join(directory, name)
            if not os.path.islink(path):
                files.append((os.path.getsize(path), os.path.relpath(path, BAZEL_CACHE)))
    print('Cache: {} files, {} MB'.format(len(files), sum(size for size, _ in files) // 1_000_000))
    file_list = os.path.join(HOME, 'mod-cache-files')
    packed = PACKED_CACHE + '.new'
    for limit in (None, 100_000_000, 30_000_000, 10_000_000, 3_000_000):
        with open(file_list, 'w') as file:
            file.writelines(path + '\n' for size, path in files if limit is None or size <= limit)
        result = subprocess.run(['/bin/bash', '-o', 'pipefail', '-c', 'tar -cf - -C "$0" -T "$1" | zstd -T0 -6 -q -f -o "$2"', BAZEL_CACHE, file_list, packed])
        size = os.path.getsize(packed) if os.path.exists(packed) else 0
        print('Packed (files up to {}): {} MB, exit code {}'.format(limit, size // 1_000_000, result.returncode))
        if result.returncode == 0 and size <= MAX_PACKED_BYTES:
            os.replace(packed, PACKED_CACHE)
            return
    if os.path.exists(packed):
        os.remove(packed)
    print('The cache was not saved')


def write_configuration(path):
    with open('build-system/appstore-configuration.json') as file:
        configuration = json.load(file)
    configuration.update({
        'api_id': os.environ['TG_API_ID'].strip(),
        'api_hash': os.environ['TG_API_HASH'].strip(),
        'is_internal_build': 'false',
        'is_appstore_build': 'false',
        'appstore_id': '0',
        'premium_iap_product_id': '',
        'enable_siri': False,
        'enable_icloud': False,
    })
    with open(path, 'w') as file:
        json.dump(configuration, file)


METAL_TEST = 'kernel void mod_test(device float *data [[buffer(0)]], uint i [[thread_position_in_grid]]) { data[i] += 1.0; }'


def metal_works():
    """Compiles a shader eight times at once with the bare environment that bazel gives its actions."""
    directory = tempfile.mkdtemp()
    source = os.path.join(directory, 'test.metal')
    with open(source, 'w') as file:
        file.write(METAL_TEST + '\n')
    developer_dir = subprocess.run(['xcode-select', '-p'], capture_output=True, text=True).stdout.strip()
    environment = {'PATH': '/bin:/usr/bin:/usr/local/bin', 'DEVELOPER_DIR': os.environ.get('DEVELOPER_DIR', developer_dir)}
    runs = [subprocess.Popen(
        ['/usr/bin/xcrun', '--sdk', 'iphoneos', 'metal', '-target', 'air64-apple-ios15.0', '-c', source, '-o', os.path.join(directory, '{}.air'.format(i))],
        env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    ) for i in range(8)]
    outputs = [run.communicate()[0] for run in runs]
    failed = [output for run, output in zip(runs, outputs) if run.returncode != 0]
    if failed:
        print('metal: {} of 8 failed: {}'.format(len(failed), failed[0].strip()))
    return not failed


def prepare_metal():
    """Xcode comes without the Metal compiler since version 26; the shaders need it."""
    if metal_works():
        return True
    subprocess.run(['xcodebuild', '-downloadComponent', 'MetalToolchain'])
    if metal_works():
        return True
    # As in build-system/Make/TartBuild.py: mount the toolchain and put its `metal` in place of Xcode's stub.
    subprocess.run(['/bin/bash', '-c', '''
        if [ ! -d /Volumes/MetalToolchainCryptex ]; then
            DMG="$(ls -t /System/Library/AssetsV2/com_apple_MobileAsset_MetalToolchain/*.asset/AssetData/Restore/*.dmg 2>/dev/null | head -n 1)"
            [ -n "$DMG" ] && sudo hdiutil attach "$DMG" -mountpoint /Volumes/MetalToolchainCryptex -nobrowse -quiet
        fi
        REAL=/Volumes/MetalToolchainCryptex/Metal.xctoolchain/usr/bin/metal
        [ -x "$REAL" ] && sudo ln -sf "$REAL" "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/bin/metal"
    '''])
    return metal_works()


def signing_works():
    """The test identity must be able to sign, and no test profile may have expired."""
    for name in sorted(os.listdir(PROFILES)):
        decoded = subprocess.run(['security', 'cms', '-D', '-i', os.path.join(PROFILES, name)], capture_output=True)
        if decoded.returncode != 0:
            print('{} cannot be read: {}'.format(name, decoded.stderr.decode('utf-8', 'replace')))
            return False
        profile = plistlib.loads(decoded.stdout)
        if profile['ExpirationDate'] < datetime.datetime.now():
            print('{} expired on {}'.format(name, profile['ExpirationDate']))
            return False
    identity = hashlib.sha1(profile['DeveloperCertificates'][0]).hexdigest().upper()
    test = os.path.join(tempfile.mkdtemp(), 'test')
    shutil.copyfile('/bin/ls', test)
    os.chmod(test, 0o755)
    return subprocess.run(['codesign', '--force', '--sign', identity, '--timestamp=none', test]).returncode == 0


def build(configuration_path, deadline):
    """Returns the exit code (None when the time ran out) and the build's output."""
    command = [
        sys.executable, '-u', 'build-system/Make/Make.py',
        '--overrideXcodeVersion',
        '--cacheDir=' + BAZEL_CACHE,
        'build',
        '--configurationPath=' + configuration_path,
        '--codesigningInformationPath=build-system/fake-codesigning',
        '--configuration=release_arm64',
        '--continueOnError',
        '--buildNumber={}'.format(200000 + int(os.environ.get('PROJECT_BUILD_NUMBER') or '0')),
    ]
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    timed_out = threading.Event()

    def stop():
        timed_out.set()
        print('The time for this build is over, stopping bazel')
        # Bazel finishes or drops what is running and exits; what is finished is in the cache already.
        for stop_signal, seconds in ((signal.SIGINT, 90), (signal.SIGTERM, 30), (signal.SIGKILL, 0)):
            try:
                os.killpg(process.pid, stop_signal)
            except ProcessLookupError:
                return
            time.sleep(seconds)

    timer = threading.Timer(max(1.0, deadline - time.time()), stop)
    timer.daemon = True
    timer.start()
    lines = []
    for raw in process.stdout:
        line = redact(raw.decode('utf-8', 'replace'))
        lines.append(line)
        sys.stdout.write(line)
        sys.stdout.flush()
    code = process.wait()
    timer.cancel()
    return (None if timed_out.is_set() else code), lines


def finish(result, start):
    result += '\n{:.0f} minutes'.format((time.time() - start) / 60.0)
    with open(os.path.join(OUT, 'RESULT.txt'), 'w') as file:
        file.write(result + '\n')
    print('=' * 60 + '\n' + result)


def main():
    start = started_at()
    os.makedirs(OUT, exist_ok=True)
    subprocess.run(['xcodebuild', '-version'])
    subprocess.run(['df', '-h', '/'])
    if shutil.which('zstd') is None:
        subprocess.run(['brew', 'install', 'zstd'], check=True)

    subprocess.run([sys.executable, 'build-system/Make/ImportCertificates.py', '--path', 'build-system/fake-codesigning/certs'], check=True)
    # What cannot work is found here, in the first minutes, and not after an hour of compiling.
    missing = [name for name, works in (('metal', prepare_metal()), ('signing', signing_works())) if not works]
    if missing:
        finish('NOT STARTED: this Mac is not ready: ' + ', '.join(missing), start)
        return

    unpack_cache()
    configuration_path = os.path.join(HOME, 'mod-configuration.json')
    write_configuration(configuration_path)
    # Extensions are left out: a free Apple ID has few app ids, and one app is simpler to sign again.
    # Through .bazelrc, because Make.py takes --bazelArguments and never uses it.
    with open('.bazelrc', 'a') as file:
        file.write('\nbuild --//Telegram:disableExtensions\n')

    code, lines = build(configuration_path, start + BUILD_UNTIL_MINUTES * 60.0)
    with open(os.path.join(OUT, 'build.log'), 'w') as file:
        file.writelines(lines)
    errors = [line for line in lines if re.search(r'\berror:|^ERROR|Undefined symbols|command not found|\*\*\* \[', line)]
    if errors:
        with open(os.path.join(OUT, 'errors.txt'), 'w') as file:
            file.writelines(dict.fromkeys(errors))

    if code == 0 and os.path.exists(IPA):
        subprocess.run([
            'openssl', 'enc', '-aes-256-cbc', '-pbkdf2', '-iter', '600000', '-salt',
            '-in', IPA, '-out', os.path.join(OUT, 'mod.ipa.enc'), '-pass', 'env:IPA_PASSWORD'
        ], check=True)
        result = 'READY: the IPA is in mod.ipa.enc'
    elif code is None and not errors:
        result = 'NOT FINISHED: the time ran out, start the build again to go on'
    elif code is None:
        result = 'NOT FINISHED: the time ran out, and there are errors (errors.txt)'
    else:
        result = 'FAILED: exit code {}, see errors.txt'.format(code)

    pack_cache()
    # Once more at the end, because Codemagic shows the end of a long log first.
    print('=' * 60)
    sys.stdout.writelines(list(dict.fromkeys(errors))[:200])
    finish(result, start)


if __name__ == '__main__':
    main()
