"""给 AppIcon 补齐 iPad 尺寸，并把 TARGETED_DEVICE_FAMILY 改成通用 App。

只写 "1"（iPhone）时 iPad 走兼容模式，方向锁死竖屏，
Info.plist 里写多少方向都没用 —— 这是本次「iPad 转不过来」的第一层原因。
第二层原因才是缺 UISupportedInterfaceOrientations~ipad。
"""
import io
import json
import os
import sys

from PIL import Image

sys.stdout.reconfigure(encoding="utf-8", errors="replace")

BASE = r'D:\.dsh-wd\ios-trollstore-starter\Sources\Assets.xcassets\AppIcon.appiconset'
SRC = os.path.join(BASE, 'icon-1024x1024@1x.png')

# iPad 需要的尺寸（point × scale = 像素）
# 20pt@1x/2x、29pt@1x/2x、40pt@1x/2x、76pt@1x/2x、83.5pt@2x
IPAD_SIZES = [
    ('20x20', '1x', 20),
    ('20x20', '2x', 40),
    ('29x29', '1x', 29),
    ('29x29', '2x', 58),
    ('40x40', '1x', 40),
    ('40x40', '2x', 80),
    ('76x76', '1x', 76),
    ('76x76', '2x', 152),
    ('83.5x83.5', '2x', 167),
]

src = Image.open(SRC).convert('RGB')
print('源图: %s' % (src.size,))

created = []
for size, scale, px in IPAD_SIZES:
    name = 'icon-%s@%s-ipad.png' % (size, scale)
    dst = os.path.join(BASE, name)
    src.resize((px, px), Image.LANCZOS).save(dst, 'PNG')
    created.append((size, scale, name))
    print('  生成 %-18s %dx%d px' % (name, px, px))

# 更新 Contents.json
cj = os.path.join(BASE, 'Contents.json')
d = json.load(io.open(cj, encoding='utf-8'))

# 去掉旧的 ipad 项（如果有），保留 iphone + marketing
d['images'] = [im for im in d['images'] if im.get('idiom') != 'ipad']

for size, scale, name in created:
    d['images'].append({
        'idiom': 'ipad',
        'size': size,
        'scale': scale,
        'filename': name,
    })

with io.open(cj, 'w', encoding='utf-8', newline='\n') as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
    f.write('\n')

print()
print('Contents.json 现在 %d 项：' % len(d['images']))
for im in d['images']:
    print('  %-11s %-9s %-3s %s' % (im.get('idiom'), im.get('size'),
                                    im.get('scale'), im.get('filename', '(空)')))
