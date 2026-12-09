"""Joins the manual's Markdown chapters into one HTML file for printing."""
import re
import sys
from pathlib import Path

import markdown

src, out = Path(sys.argv[1]), Path(sys.argv[2])
chapters = [src / "README.md"] + sorted(p for p in src.glob("[0-9][0-9]-*.md"))
names = {p.name for p in chapters}


def link(match):
    target = match.group(1)
    name, _, anchor = target.partition("#")
    if name in names:
        return 'href="#%s"' % (anchor or "file-" + name[:-3])
    return match.group(0)


parts = []
for path in chapters:
    md = markdown.Markdown(extensions=["tables", "fenced_code", "toc", "sane_lists", "attr_list"])
    html = md.convert(path.read_text(encoding="utf-8"))
    html = re.sub(r'href="([^"]+)"', link, html)
    html = re.sub(r'src="img/([^"]+)\.png"', r'src="img/\1.jpg"', html)
    parts.append('<section id="file-%s">%s</section>' % (path.stem, html))

css = """
@page { size: A4; margin: 18mm 16mm 20mm 16mm; }
body { font: 10.5pt/1.45 -apple-system, "Helvetica Neue", Arial, sans-serif; color: #111; }
section { break-before: page; } section:first-of-type { break-before: auto; }
h1 { font-size: 22pt; margin: 0 0 10pt; } h2 { font-size: 15pt; margin: 18pt 0 6pt; }
h3 { font-size: 12pt; margin: 14pt 0 4pt; } h1, h2, h3, h4 { break-after: avoid; }
p, li { orphans: 3; widows: 3; }
img { max-width: 100%; max-height: 150mm; display: block; margin: 8pt auto; break-inside: avoid; }
table { border-collapse: collapse; width: 100%; font-size: 9pt; margin: 8pt 0; }
th, td { border: 0.5pt solid #999; padding: 3pt 5pt; text-align: left; vertical-align: top; }
th { background: #eee; } tr { break-inside: avoid; }
code { font: 9pt Menlo, monospace; background: #f2f2f2; padding: 0 2pt; }
pre { background: #f2f2f2; padding: 6pt; white-space: pre-wrap; word-break: break-word; break-inside: avoid; }
pre code { padding: 0; } a { color: #0b57a4; text-decoration: none; }
blockquote { border-left: 2pt solid #bbb; margin: 8pt 0; padding: 0 8pt; color: #333; }
"""
out.write_text(
    '<!doctype html><html lang="en"><head><meta charset="utf-8"><title>RadarView manual</title>'
    "<style>%s</style></head><body>%s</body></html>" % (css, "\n".join(parts)),
    encoding="utf-8",
)
