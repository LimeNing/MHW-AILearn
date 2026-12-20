import difflib, os, sys
old = r"C:\Users\12981\Desktop\怪猎AI出招学习\mhwAI6.6\Lua\ai"
new = r"C:\Users\12981\Desktop\怪猎AI出招学习\mhwAI6.5\MHW-AILearn\scripts\ai"
out_path = r"C:\Users\12981\Desktop\怪猎AI出招学习\mhwAI6.5\MHW-AILearn\build\diff_old_new.txt"
files = sys.argv[1:]
out = open(out_path, "w", encoding="utf-8")
for f in files:
    ap = os.path.join(old, f)
    bp = os.path.join(new, f)
    if not os.path.exists(ap) or not os.path.exists(bp):
        out.write(f"===== {f} MISSING =====\n")
        continue
    a = open(ap, encoding="utf-8").read().splitlines()
    b = open(bp, encoding="utf-8").read().splitlines()
    out.write(f"===== {f} ({len(a)} -> {len(b)}) =====\n")
    for line in difflib.unified_diff(a, b, fromfile="6.6/" + f, tofile="6.5/" + f, lineterm="", n=2):
        out.write(line + "\n")
out.close()
print("written", out_path)
