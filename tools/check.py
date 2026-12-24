"""Статические проверки собранных файлов в dist/ и модулей в src/ (Windows для них не нужен).

Что проверяется: переводы строк CRLF, ASCII-заголовок, XAML, баланс скобок, функции без определения,
дубли функций, ключи настроек. Это НЕ запуск программы: PowerShell и WPF здесь не выполняются.

Запуск (после python tools/build.py):  python tools/check.py
"""
import pathlib
import re
import sys
import xml.dom.minidom as md

ROOT = pathlib.Path(__file__).resolve().parent.parent
files = [str(ROOT / 'dist' / n) for n in ('NeonMonitor.bat', 'NeonEditor.bat', 'NeonTools.bat')]
ok = True

def fail(msg):
    global ok
    ok = False
    print('FAIL:', msg)

def strip_code(text):
    """Return text with here-strings, strings and comments blanked out (same length)."""
    out = []
    i, n = 0, len(text)
    line_start = True
    while i < n:
        c = text[i]
        # here-string
        if c == '@' and i + 1 < n and text[i+1] in '\'"' and re.match(r'@[\'"][ \t]*\r?\n', text[i:i+6]):
            q = text[i+1]
            m = re.compile(r'\r?\n' + q + '@').search(text, i)
            if not m:
                fail('unterminated here-string at %d' % i)
                return ''.join(out)
            end = m.end()
            out.append(re.sub(r'[^\n]', ' ', text[i:end]))
            i = end
            continue
        if c == '<' and text.startswith('<#', i):
            j = text.find('#>', i + 2)
            if j < 0:
                fail('unterminated block comment')
                return ''.join(out)
            out.append(re.sub(r'[^\n]', ' ', text[i:j+2]))
            i = j + 2
            continue
        if c == '#':
            j = text.find('\n', i)
            if j < 0: j = n
            out.append(' ' * (j - i))
            i = j
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j+1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            out.append(re.sub(r'[^\n]', ' ', text[i:j+1]))
            i = j + 1
            continue
        if c == '"':
            j = i + 1
            while j < n:
                if text[j] == '`':
                    j += 2
                    continue
                if text[j] == '"':
                    if j + 1 < n and text[j+1] == '"':
                        j += 2
                        continue
                    break
                j += 1
            out.append(re.sub(r'[^\n]', ' ', text[i:j+1]))
            i = j + 1
            continue
        out.append(c)
        i += 1
    return ''.join(out)

def here_strings(text, kind):
    return re.findall(r'@' + kind + r'[ \t]*\r?\n(.*?)\r?\n' + kind + '@', text, re.S)

texts = {}
for f in files:
    raw = open(f, 'rb').read()
    print('==', f, len(raw), 'bytes')
    if b'\r' in raw and raw.count(b'\r\n') != raw.count(b'\r') or (b'\r\n' in raw and raw.count(b'\n') != raw.count(b'\r\n')):
        fail('mixed line endings')
    crlf = b'\r\n' in raw
    print('CRLF' if crlf else 'LF')
    text = raw.decode('utf-8').replace('\r\n', '\n')
    texts[f] = text
    # header must be ASCII
    head = text.split('#>', 1)[0]
    try:
        head.encode('ascii')
    except UnicodeEncodeError:
        fail('non-ascii header')
    # XAML parse
    xamls = re.findall(r'\[xml\]\$xaml = @\'\n(.*?)\n\'@', text, re.S)
    if len(xamls) != 1:
        fail('xaml count %d' % len(xamls))
    else:
        try:
            doc = md.parseString(xamls[0].encode('utf-8'))
        except Exception as e:
            fail('xaml parse: %s' % e)
            continue
        names = set(re.findall(r'x:Name="([^"]+)"', xamls[0]))
        used = set(re.findall(r"FindName\('([^']+)'\)", text))
        if used - names:
            fail('FindName without x:Name: %s' % (used - names))
        if names - used:
            print('note: x:Name never looked up:', names - used)
    # brackets
    code = strip_code(text)
    stack = []
    line = 1
    pairs = {')': '(', ']': '[', '}': '{'}
    for ch in code:
        if ch == '\n':
            line += 1
        elif ch in '([{':
            stack.append((ch, line))
        elif ch in ')]}':
            if not stack or stack[-1][0] != pairs[ch]:
                fail('bracket mismatch %s at line %d (stack top %s)' % (ch, line, stack[-1] if stack else None))
                break
            stack.pop()
    if stack:
        fail('unclosed brackets: %s' % stack[-3:])
    # functions
    defined = set(re.findall(r'^\s*function\s+([A-Za-z][\w-]*)', code, re.M))
    called = set(re.findall(r'(?<![\w$.\'"-])([A-Z][a-z]+-[A-Z][A-Za-z]+)\b', code))
    builtin = {'New-Object', 'Add-Type', 'Get-WmiObject', 'Get-Date', 'Join-Path', 'Test-Path', 'Select-Object',
               'Where-Object', 'Start-Process', 'Start-Sleep', 'Set-Content', 'Get-Content', 'Remove-Item', 'New-Item',
               'Get-Process', 'Sort-Object', 'ForEach-Object', 'Get-ItemProperty', 'Out-Null', 'Get-Member',
               'Get-Variable', 'Get-Random', 'Get-Command', 'Group-Object', 'Measure-Object'}
    missing = sorted(c for c in called if c not in defined and c not in builtin)
    print('called but not defined (функции из модулей определяются внутри here-string, это нормально):', missing)
    # duplicate function definitions
    dup = [d for d in defined if len(re.findall(r'^\s*function\s+' + re.escape(d) + r'\b', code, re.M)) > 1]
    if dup:
        fail('duplicate functions %s' % dup)

# ключи $ui, которые проверяются через ContainsKey, должны где-то присваиваться (иначе блок молча не обновляется)
for f in files:
    checked = set(re.findall(r"\$ui\.ContainsKey\('(\w+)'\)", texts[f]))
    assigned = set(re.findall(r"\$ui\.(\w+)\s*=", texts[f])) | set(re.findall(r"\$ui\['(\w+)'\]\s*=", texts[f]))
    for key in sorted(checked - assigned):
        fail("%s: ключ \"%s\" проверяется через ContainsKey, но нигде не присваивается" % (f, key))

# shared block must match between files
def shared(t):
    a = t.index('    $blockKeys    =')
    b = t.index('        return $list.ToArray()\n    }\n', a)
    return t[a:b]
ws, es = shared(texts[files[0]]), shared(texts[files[1]])  # tools has no shared block
if ws != es:
    fail('shared settings block differs')
else:
    print('shared block identical (%d chars)' % len(ws))

# style keys used by code must be in $styleKeys
keys = re.search(r"\$styleKeys\s*=\s*(.*)", texts[files[0]]).group(1)
keys = set(re.findall(r"'(\w+)'", keys))
for f in files[:2]:
    used = set(re.findall(r'(?:Style|\$s|\$fresh)\.(Title|Theme|Custom|Opacity|Scale|OnTop|Topmost|Clock|Order|Hidden|Compact|Alert\w+|ForceOff)\b', texts[f]))
    if used - keys:
        fail('%s uses unknown style keys %s' % (f, used - keys))
# модули: баланс скобок в каждом .ps1 и отсутствие неразобранных include в сборке
for module in sorted((ROOT / 'src' / 'modules').rglob('*.ps1')):
    code = strip_code(module.read_text(encoding='utf-8'))
    stack = []
    pairs = {')': '(', ']': '[', '}': '{'}
    for ch in code:
        if ch in '([{':
            stack.append(ch)
        elif ch in ')]}':
            if not stack or stack[-1] != pairs[ch]:
                fail('баланс скобок нарушен в %s' % module.relative_to(ROOT))
                break
            stack.pop()
    else:
        if stack:
            fail('не закрыты скобки в %s' % module.relative_to(ROOT))
for f in files:
    if '@@include' in texts[f]:
        fail('в %s остались @@include' % f)
print('OK' if ok else 'PROBLEMS')
sys.exit(0 if ok else 1)
