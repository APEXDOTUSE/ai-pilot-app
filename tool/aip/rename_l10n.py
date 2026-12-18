# 把各语言文案里指“这个应用”的 Kelivo 换成我们的应用名。
# 只改每个 arb 顶层键的值（不改键名、不改 @key 里的说明），之后运行 flutter gen-l10n 重新生成 Dart 文件。
# 用法：python tool/aip/rename_l10n.py
import io
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
L10N = os.path.join(ROOT, 'lib', 'l10n')
NAMES = {
    'app_zh.arb': 'AI Pilot',
    'app_zh_Hans.arb': 'AI Pilot',
    'app_zh_Hant.arb': 'AI Pilot',
}
DEFAULT = 'AI Pilot'
# 顶层键：两个空格缩进，键名不以 @ 开头
LINE = re.compile(r'^(  "(?!@)[^"]+": ")(.*)("\s*,?\s*)$')

for name in sorted(os.listdir(L10N)):
    if not name.endswith('.arb'):
        continue
    path = os.path.join(L10N, name)
    app = NAMES.get(name, DEFAULT)
    out = []
    changed = 0
    for line in io.open(path, encoding='utf-8', newline='').read().split('\n'):
        m = LINE.match(line)
        if m and 'Kelivo' in m.group(2):
            value = m.group(2).replace('KelivoIN', '\0').replace('Kelivo', app).replace('\0', 'KelivoIN')
            line = m.group(1) + value + m.group(3)
            changed += 1
        out.append(line)
    io.open(path, 'w', encoding='utf-8', newline='').write('\n'.join(out))
    print(name, changed)
