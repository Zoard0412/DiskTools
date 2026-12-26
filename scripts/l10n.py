#!/usr/bin/env python3
"""A fordítások ellenőrzése: minden L("…") szövegnek meg kell lennie minden nyelven, azonos számú behelyettesítéssel.

  scripts/l10n.py            ellenőrzés (hiány esetén hibakóddal lép ki)
  scripts/l10n.py --keys     az összes fordítandó szöveg kiírása (JSON)
"""
import glob, json, os, plistlib, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ESCAPES = {"n": "\n", "t": "\t", '"': '"', "\\": "\\", "r": "\r", "0": "\0", "'": "'", "\n": ""}


def literals(src):
    """A Swift-forrás szövegkonstansai: (kezdet, vég, kulcs, L()-ben van-e). Az interpolációk helyén %@ áll."""
    out = []

    def string(i):
        quote = '"""' if src.startswith('"""', i) else '"'
        j, key = i + len(quote), ""
        while not src.startswith(quote, j):
            c = src[j]
            if c != "\\":
                key += c
                j += 1
            elif src[j + 1] == "(":
                j = code(j + 2, True)
                key += "%@"
            elif src[j + 1] == "u":
                end = src.index("}", j)
                key += chr(int(src[j + 3:end], 16))
                j = end + 1
            else:
                key += ESCAPES[src[j + 1]]
                j += 2
        end = j + len(quote)
        wrapped = src[max(0, i - 2):i] == "L(" and not re.match(r"\w", src[i - 3:i - 2] or " ")
        out.append((i, end, key, wrapped))
        return end

    def code(i, nested):
        depth = 0
        while i < len(src):
            if src.startswith("//", i):
                i = src.find("\n", i)
                if i < 0:
                    return len(src)
            elif src.startswith("/*", i):
                i = src.index("*/", i) + 2
            elif src.startswith('#"', i):
                i = src.index('"#', i + 2) + 2
            elif src[i] == '"':
                i = string(i)
            else:
                if src[i] == "(":
                    depth += 1
                elif src[i] == ")":
                    if nested and depth == 0:
                        return i + 1
                    depth -= 1
                i += 1
        return i

    code(0, False)
    return out


def keys():
    found = {}
    for path in sorted(glob.glob(f"{ROOT}/Sources/**/*.swift", recursive=True)):
        for _, _, key, wrapped in literals(open(path, encoding="utf-8").read()):
            if wrapped:
                found.setdefault(key, os.path.relpath(path, ROOT))
    return found


def table(path):
    xml = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", path], capture_output=True, check=True).stdout
    return plistlib.loads(xml)


def placeholders(text):
    return len(re.findall(r"%(?:\d\$)?@", text))


def main():
    wanted = keys()
    if "--keys" in sys.argv:
        print(json.dumps(wanted, ensure_ascii=False, indent=1))
        return 0
    problems = 0
    languages = sorted(os.path.dirname(p) for p in glob.glob(f"{ROOT}/Resources/*.lproj/Localizable.strings"))
    for folder in languages:
        name, have = os.path.basename(folder), table(f"{folder}/Localizable.strings")
        for key, where in wanted.items():
            if key not in have:
                print(f"{name}: hiányzik ({where}): {key!r}")
                problems += 1
            elif placeholders(have[key]) != placeholders(key):
                print(f"{name}: eltérő behelyettesítés: {key!r} -> {have[key]!r}")
                problems += 1
        for key in have.keys() - wanted.keys():
            print(f"{name}: már nem használt: {key!r}")
            problems += 1
    print(f"{len(wanted)} szöveg, {len(languages)} fordítás, {problems} hiba.")
    return 1 if problems or not languages else 0


if __name__ == "__main__":
    sys.exit(main())
