#!/usr/bin/env python3
"""同一个目录里只差大小写的名字：「应用程序」所在的磁盘一般不区分大小写，拷过去只剩一个，图标会错，签好的名也失效。
有就列出来并报错。scripts/build-tolo.sh、build-tolo-ui.sh 会自动查。

  scripts/check-case-names.py <目录>…
"""
import collections, os, sys

found = []
for root in sys.argv[1:]:
    if not os.path.isdir(root):
        sys.exit(f"没有这个目录：{root}")
    for folder, folders, files in os.walk(root):
        names = collections.defaultdict(list)
        for name in folders + files:
            names[name.casefold()].append(name)
        found += [os.path.join(folder, "{" + ", ".join(sorted(same)) + "}") for same in names.values() if len(same) > 1]
if found:
    sys.exit("只差大小写的同名文件，放进不区分大小写的磁盘会丢：\n  " + "\n  ".join(found))
print("没有只差大小写的同名文件")
