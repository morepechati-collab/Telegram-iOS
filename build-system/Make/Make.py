import os, sys, time
cache = [a.split('=', 1)[1] for a in sys.argv if a.startswith('--cacheDir=')][0]
mode = os.environ['FAKE']
assert 'disableExtensions' in open('.bazelrc').read()
print('hash', os.environ['TG_API_HASH'], sys.argv[-1])
if mode == 'slow':
    os.makedirs(cache + '/cas/ab', exist_ok=True); os.makedirs(cache + '/tmp', exist_ok=True)
    open(cache + '/cas/ab/one two', 'wb').write(os.urandom(5000000)); open(cache + '/tmp/x', 'w').write('x')
    time.sleep(600)
assert os.path.getsize(cache + '/cas/ab/one two') == 5000000
if mode == 'error':
    print('Foo.swift:1:2: error: cannot find x'); sys.exit(1)
os.makedirs('bazel-bin/Telegram', exist_ok=True); open('bazel-bin/Telegram/Telegram.ipa', 'w').write('the ipa')
