"""Static check: a variable declared `local` must not be read by an EXIT trap (directly or via a
function the trap calls). bash 3.2 unsets function locals before the trap runs on `exit`.
Usage: trap_locals.py FILE... ; prints offenders, exits 1 when any."""
import re
import sys

bad = []
for path in sys.argv[1:]:
    lines = open(path).read().split("\n")
    locals_ = set()
    for ln in lines:
        m = re.search(r"(?:^|[;{(])\s*local\s+([^;]*)", ln)
        if m:
            for tok in re.split(r"\s+", m.group(1).split("#")[0].split(";")[0].strip()):
                name = tok.split("=")[0]
                if re.fullmatch(r"[A-Za-z_]\w*", name):
                    locals_.add(name)
    for i, ln in enumerate(lines):
        m = re.search(r"\btrap\s+(['\"])(.*?)\1\s+[A-Z]*EXIT", ln)
        if not m:
            continue
        refs = set(re.findall(r"\$\{?([A-Za-z_]\w*)", m.group(2)))
        for fn in re.findall(r"[A-Za-z_]\w*", m.group(2)):
            for j, l2 in enumerate(lines):
                fm = re.match(r"(\s*)" + re.escape(fn) + r"\(\)\s*\{", l2)
                if fm:
                    own = set()
                    refs |= set(re.findall(r"\$\{?([A-Za-z_]\w*)", l2))
                    if re.search(r"\}\s*$", l2):
                        continue
                    for l3 in lines[j + 1:]:
                        if re.match(fm.group(1) + r"\}", l3):
                            break
                        refs |= set(re.findall(r"\$\{?([A-Za-z_]\w*)", l3))
                        lm = re.match(r"\s*local\s+(.*)", l3)
                        if lm:
                            own |= {t.split("=")[0] for t in lm.group(1).split()}
                    # variables the function declares local itself are fine (its own scope)
                    refs -= own
        for v in sorted(refs & locals_):
            # only an offender when declared local somewhere in the file; the trap line number helps triage
            bad.append(f"{path}:{i + 1}: '{v}' is declared local and read by an EXIT trap")
print("\n".join(bad))
sys.exit(1 if bad else 0)
