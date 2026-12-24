#!/usr/bin/env python3
"""Собирает три одиночных файла (NeonMonitor.bat, NeonEditor.bat, NeonTools.bat) из src/ в dist/.

Шаблоны src/*.bat.in содержат строки вида  @@include modules/pc/ui.ps1@@ :
такая строка целиком заменяется содержимым файла из src/. Результат пишется с переводами строк CRLF,
как требует cmd.exe для .bat-файлов.

Запуск:  python tools/build.py
"""
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / 'src'
DIST = ROOT / 'dist'
INCLUDE = re.compile(r'^@@include ([\w./-]+)@@$')


def read_text(path):
    raw = path.read_bytes()
    if raw.startswith(b'\xef\xbb\xbf'):
        raise SystemExit('%s: файл не должен начинаться с BOM' % path)
    return raw.decode('utf-8').replace('\r\n', '\n')


def expand(template_path):
    out = []
    for number, line in enumerate(read_text(template_path).split('\n'), 1):
        m = INCLUDE.match(line)
        if not m:
            out.append(line)
            continue
        target = (SRC / m.group(1)).resolve()
        if SRC.resolve() not in target.parents:
            raise SystemExit('%s:%d: путь вне src/: %s' % (template_path.name, number, m.group(1)))
        if not target.is_file():
            raise SystemExit('%s:%d: нет файла %s' % (template_path.name, number, m.group(1)))
        out.append(read_text(target).rstrip('\n'))
    text = '\n'.join(out)
    if '@@include' in text:
        raise SystemExit('%s: остались неразобранные @@include' % template_path.name)
    return text


def main():
    DIST.mkdir(exist_ok=True)
    templates = sorted(SRC.glob('*.bat.in'))
    if not templates:
        raise SystemExit('в src/ нет шаблонов *.bat.in')
    for template in templates:
        data = expand(template).replace('\n', '\r\n').encode('utf-8')
        name = template.name[:-3]  # NeonMonitor.bat.in -> NeonMonitor.bat
        (DIST / name).write_bytes(data)
        print('%-18s %8d байт  sha256 %s' % (name, len(data), hashlib.sha256(data).hexdigest()[:16]))
    return 0


if __name__ == '__main__':
    sys.exit(main())
