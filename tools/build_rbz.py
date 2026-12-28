# encoding: utf-8
"""打包 RBZ（含 icons）并可选安装到 SketchUp Plugins 目录，带 SHA-256 校验。

用法：
    python tools/build_rbz.py            # 只打包
    python tools/build_rbz.py --install  # 打包 + 安装到 Plugins
"""
import hashlib
import os
import shutil
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLUGINS = os.path.join(os.environ.get('APPDATA', ''), 'SketchUp', 'SketchUp 2026',
                       'SketchUp', 'Plugins')

SOURCES = [
    'board_round_corner.rb',
    'board_round_corner/version.rb',
    'board_round_corner/geometry.rb',
    'board_round_corner/core.rb',
    'board_round_corner/tool.rb',
    'board_round_corner/main.rb',
]
ICONS = [
    'board_round_corner/icons/single_corner_24.png',
    'board_round_corner/icons/single_corner_32.png',
    'board_round_corner/icons/single_corner_48.png',
    'board_round_corner/icons/batch_corner_24.png',
    'board_round_corner/icons/batch_corner_32.png',
    'board_round_corner/icons/batch_corner_48.png',
]


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read_version():
    with open(os.path.join(ROOT, 'board_round_corner', 'version.rb'), encoding='utf-8') as f:
        text = f.read()
    for token in text.replace("'", ' ').replace('"', ' ').split():
        if token.count('.') == 2 and token[0].isdigit():
            return token
    raise RuntimeError('cannot find VERSION')


def main():
    version = read_version()
    files = SOURCES + ICONS
    out = os.path.join(ROOT, 'BoardRoundCorner_v%s.rbz' % version)
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for rel in files:
            z.write(os.path.join(ROOT, rel), rel)
    print('packed', out, os.path.getsize(out), 'bytes')
    with zipfile.ZipFile(out) as z:
        for rel in files:
            ok = sha256(open(os.path.join(ROOT, rel), 'rb').read()) == sha256(z.read(rel))
            print('OK ' if ok else 'BAD', rel)
            if not ok:
                raise RuntimeError('hash mismatch: ' + rel)

    if '--install' in sys.argv:
        for rel in files:
            src = os.path.join(ROOT, rel)
            dst = os.path.join(PLUGINS, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
            ok = sha256(open(src, 'rb').read()) == sha256(open(dst, 'rb').read())
            print('INSTALLED' if ok else 'MISMATCH', rel)
            if not ok:
                raise RuntimeError('install mismatch: ' + rel)


if __name__ == '__main__':
    main()
