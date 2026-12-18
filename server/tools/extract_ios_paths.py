"""Signal-iOS 소스에서 REST 경로를 뽑는다. 호환성 점검(docs/COMPATIBILITY.md 4.2)용.
사용: python3 -I server/tools/extract_ios_paths.py <Signal-iOS 루트> > server/docs/ios_api_paths.txt
한계: 정규식 기반. libsignal 내부 호출과 동적으로 조립된 경로는 빠진다. 테스트 폴더는 제외.
"""
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
paths = set()
array_re = re.compile(r'\[\s*"(v[12])"\s*((?:,\s*(?:"[^"]*"|[A-Za-z_][\w.()]*)\s*)*)\]')
string_re = re.compile(r'"/?(v[12]/[A-Za-z0-9_/\-{}\\().%]+)')
for f in root.glob("Signal*/**/*.swift"):
    if "Tests" in str(f):
        continue
    text = f.read_text(errors="ignore")
    for m in array_re.finditer(text):
        parts = [m.group(1)]
        for lit, ident in re.findall(r'"([^"]*)"|([A-Za-z_][\w.()]*)', m.group(2)):
            parts.append(lit if lit else "{" + ident + "}")
        paths.add("/".join(parts))
    for m in string_re.finditer(text):
        paths.add(re.sub(r"\\\([^)]*\)", "{x}", m.group(1)).rstrip("/"))
print("\n".join(sorted({re.sub(r"\{[^}]*\}", "{x}", p) for p in paths})))
