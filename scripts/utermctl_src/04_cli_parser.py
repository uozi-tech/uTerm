def build_parser():
    # --format 在子命令前后都能写：父解析器用 SUPPRESS 做默认值，没写就不覆盖顶层的值。
    shared = argparse.ArgumentParser(add_help=False)
    shared.add_argument("--format", choices=FORMATS, default=argparse.SUPPRESS)

    parser = argparse.ArgumentParser(
        prog="utermctl",
        parents=[shared],
        description=_("通过正在运行的 uTerm 使用其已保存的主机执行命令、读写文件、启停转发"),
    )
    # 别在这里 set_defaults(format=…)：argparse 会把默认值写回**共享的** action 对象，
    # 于是每个子解析器都拿到一个真实默认值，反手把顶层给的 --format 覆盖掉。
    sub = parser.add_subparsers(dest="action", required=True)

    def add(name, help_text, host=False, hosts=False):
        p = sub.add_parser(name, parents=[shared], help=help_text)
        if host:
            p.add_argument("--host", "-H", required=True, help=_("主机名或 UUID"))
        if hosts:
            p.add_argument("--host", "-H", action="append", required=True,
                           help=_("主机名或 UUID，可重复"))
        return p

    add("ping", _("探活并报告版本与两个开关的状态"))
    hosts = add("hosts", _("列出已保存的主机，以及 Provider 列出的目标（同样用 -H 指定）"))
    # `hosts` 不带子命令时照旧是列表；`hosts add` 新建一台。
    hosts_sub = hosts.add_subparsers(dest="hosts_action")
    p = hosts_sub.add_parser("add", parents=[shared],
                             help=_("新建一台主机（不收密码与私钥：密码在 uTerm 里填，私钥引用密钥管理里已有的）"))
    p.add_argument("--name", "-n", required=True, help=_("主机名（不能与已有主机重名）"))
    p.add_argument("--address", "-a", required=True, help=_("地址：域名或 IP"))
    p.add_argument("--port", "-p", type=int, help=_("端口，默认 22"))
    p.add_argument("--user", "-u", required=True, help=_("登录用户名"))
    p.add_argument("--auth", choices=("password", "privateKey"),
                   help=_("认证方式；缺省时给了 --key 就是 privateKey，否则 password"))
    p.add_argument("--key", "-k", help=_("密钥管理里的密钥：名字、UUID 或 SHA256: 指纹（`utermctl keys` 列出）"))
    p.add_argument("--group", "-g", help=_("分组名"))
    p.add_argument("--jump-host", "-J", help=_("跳板机：已保存主机的名字或 UUID"))
    p.add_argument("--sftp-only", action="store_true", help=_("仅 SFTP：只传文件，不开终端、不执行命令"))
    add("keys", _("列出密钥管理里的密钥（不含私钥）"))
    add("host-key", _("查一台主机在信任库里的记录"), host=True)

    p = add("trust", _("按指纹钉住一台主机的密钥"), host=True)
    p.add_argument("--fingerprint", required=True, help=_("必须与当前挑战一致的 SHA256:… 指纹"))

    def with_command(p):
        p.add_argument("--command", "-c", help=_("整串 shell 命令（与 -- 之后的 argv 二选一）"))
        p.add_argument("--timeout", type=int,
                       help=_("静默超时（秒）：连续这么久没有任何输出就终止命令；默认 60，封顶 1800"))
        p.add_argument("--max-duration", type=int,
                       help=_("总时长上限（秒）：不管有没有输出，跑满就终止；默认 3600，封顶 21600"))
        p.add_argument("--max-lines", type=int, help=_("输出行数上限，默认 200"))
        p.add_argument("--max-bytes", type=int, help=_("输出字节上限，默认 16000，封顶 1 MiB"))
        p.add_argument("--sudo", action="store_true", help=_("用 sudo 执行：密码由 uTerm 从钥匙串自动输入，调用方拿不到（这台主机要先在 uTerm 里打开「命令行自动 sudo」）"))
        p.add_argument("argv", nargs="*", help=_("-- 之后的命令与参数（原样拼成一条命令）"))
        return p

    with_command(add("run", _("在一台主机上跑一条命令"), host=True))
    with_command(add("run-many", _("在多台主机上并行跑同一条命令"), hosts=True))

    add("quick-commands", _("列出快捷命令"))
    p = sub.add_parser("quick-run", parents=[shared], help=_("跑一条已保存的快捷命令"))
    p.add_argument("name", help=_("快捷命令的名字或 UUID"))
    p.add_argument("--host", "-H", action="append", help=_("覆盖目标主机，可重复"))
    p.add_argument("--timeout", type=int, help=_("静默超时（秒），同 run"))
    p.add_argument("--max-duration", type=int, help=_("总时长上限（秒），同 run"))
    p.add_argument("--sudo", action="store_true", help=_("用 sudo 执行：密码由 uTerm 从钥匙串自动输入，调用方拿不到（这台主机要先在 uTerm 里打开「命令行自动 sudo」）"))

    # --- sftp ---
    sftp = sub.add_parser("sftp", parents=[shared], help=_("远程文件操作"))
    sftp_sub = sftp.add_subparsers(dest="sftp_action", required=True)

    def sftp_add(name, help_text):
        p = sftp_sub.add_parser(name, parents=[shared], help=help_text)
        p.add_argument("--host", "-H", required=True, help=_("主机名或 UUID"))
        return p

    p = sftp_add("ls", _("列目录"))
    p.add_argument("path", nargs="?", default=".")

    p = sftp_add("stat", _("看一个文件的类型、大小、权限与修改时间"))
    p.add_argument("path")

    p = sftp_add("cat", _("打印一个文本文件（上限 1 MiB，超限回 file_too_large，改用 get）"))
    p.add_argument("path")
    p.add_argument("--max-bytes", type=int)

    p = sftp_add("get", _("下载一个文件到本地（uTerm 多通道并行，大小不限）"))
    p.add_argument("path")
    p.add_argument("local", help=_("本地落盘路径"))
    transfer_options(p, _("覆盖已存在的本地文件"))

    p = sftp_add("put", _("上传一个本地文件（uTerm 多通道并行，大小不限）"))
    p.add_argument("local", help=_("本地文件路径"))
    p.add_argument("path", help=_("远端目标路径"))
    transfer_options(p, _("覆盖已存在的远端文件"))

    for name, help_text in (
        ("mkdir", _("建目录")),
        ("rm", _("删文件")),
        ("rmdir", _("删空目录")),
    ):
        sftp_add(name, help_text).add_argument("path")

    p = sftp_add("mv", _("改名 / 移动"))
    p.add_argument("path")
    p.add_argument("new_path", metavar="new-path")

    p = sftp_add("chmod", _("改权限"))
    p.add_argument("path")
    p.add_argument("mode", help=_("八进制，如 644"))

    # --- forward ---
    forward = sub.add_parser("forward", parents=[shared], help=_("端口转发规则的增删与启停"))
    forward_sub = forward.add_subparsers(dest="forward_action", required=True)
    p = forward_sub.add_parser("list", parents=[shared], help=_("列出规则与运行状态"))
    p.add_argument("--host", "-H", help=_("只列这台主机的规则"))
    for name, help_text in (
        ("start", _("启动一条规则")),
        ("stop", _("停掉一条规则")),
        ("remove", _("删一条规则（在跑就先停；自启的规则拒绝）")),
    ):
        p = forward_sub.add_parser(name, parents=[shared], help=help_text)
        p.add_argument("--rule", "-r", required=True, help=_("规则名或 UUID"))
        p.add_argument("--host", "-H", help=_("只在这台主机的规则里找（同名规则跨主机时用）"))

    p = forward_sub.add_parser("add", parents=[shared], help=_("在一台主机上新建一条规则（不启动）"))
    p.add_argument("--host", "-H", required=True, help=_("主机名或 UUID"))
    p.add_argument("--name", "-n", required=True, help=_("规则名（同一台主机上不能重名）"))
    p.add_argument("--kind", "-k", required=True, choices=("local", "remote", "dynamic"),
                   help=_("local = -L，remote = -R，dynamic = -D（SOCKS5）"))
    p.add_argument("--listen", "-l", required=True, metavar="[HOST:]PORT",
                   help=_("监听地址。local / dynamic 开在本机，remote 开在服务器上；HOST 缺省 127.0.0.1"))
    p.add_argument("--dest", "-d", metavar="HOST:PORT",
                   help=_("目标地址：local 是服务器能到的地址，remote 是本机能到的地址；dynamic 不给"))

    # --- terminal ---
    add("terminals", _("列出所有窗口里的终端会话"))
    terminal = sub.add_parser("terminal", parents=[shared], help=_("终端会话读屏 / 注入 / 开窗"))
    terminal_sub = terminal.add_subparsers(dest="terminal_action", required=True)

    p = terminal_sub.add_parser("read", parents=[shared], help=_("读一个会话的当前屏幕（快照）"))
    p.add_argument("--terminal", "-t", required=True, help=_("会话 id 或其唯一前缀"))
    p.add_argument("--lines", type=int, help=_("行数，默认 80"))

    p = terminal_sub.add_parser("send", parents=[shared], help=_("往一个会话注入文本"))
    p.add_argument("--terminal", "-t", required=True, help=_("会话 id 或其唯一前缀"))
    p.add_argument("text", help=_("要写入 PTY 的文本"))
    p.add_argument("--enter", action="store_true", help=_("末尾追加回车"))

    p = terminal_sub.add_parser("open", parents=[shared],
                                help=_("给一台主机开一个新终端标签页；给了命令就在里面跑它（用户可在里面交互）"))
    p.add_argument("--host", "-H", required=True, help=_("主机名或 UUID"))
    p.add_argument("--command", "-c", help=_("连上后在窗口里跑的整串命令（与 -- 之后的 argv 二选一）"))
    p.add_argument("argv", nargs="*", help=_("-- 之后的命令与参数"))

    p = terminal_sub.add_parser("wait", parents=[shared],
                                help=_("等 terminal open -- <命令> 跑的那条命令结束，拿退出码与输出"))
    p.add_argument("--terminal", "-t", required=True, help=_("会话 id 或其唯一前缀"))
    p.add_argument("--wait", type=float, help=_("最多等几秒，默认 90，封顶 1800；没跑完回 state=running"))

    # --- relay ---
    relay = sub.add_parser("relay", parents=[shared], help=_("自建中继：安装命令、导入配置、测试连通"))
    relay_sub = relay.add_subparsers(dest="relay_action", required=True)
    p = relay_sub.add_parser("import", parents=[shared],
                             help=_("让 uTerm 经 SFTP 读主机上安装脚本写的设备配置并存进钥匙串（密钥不经过本客户端）"))
    p.add_argument("--host", "-H", required=True, help=_("装着中继的主机名或 UUID"))
    p.add_argument("--path", help=_("设备配置在远端的路径，默认 ~/.config/uterm-relay/client.json"))
    p.add_argument("--replace", action="store_true", help=_("已经导入了另一台中继时换成这一台"))
    relay_sub.add_parser("check", parents=[shared],
                         help=_("从这台 Mac 测已导入的中继：TCP、成员认证、UDP，附带版本"))
    p = relay_sub.add_parser("install-command", parents=[shared],
                             help=_("打印在服务器上安装 / 更新中继的那一行命令（安装脚本放在哪由这个 uTerm 构建决定）"))
    p.add_argument("--interactive", action="store_true",
                   help=_("给要输 sudo 密码的终端用（curl … | sudo sh）；缺省是 root 直接跑、其他用户 sudo -n 的版本"))
    p.add_argument("argv", nargs="*", help=_("-- 之后是安装脚本的参数，缺省 install；例：-- update"))

    # --- provider ---
    provider = sub.add_parser("provider", parents=[shared], help=_("Provider（列出可远程控制的设备的网络服务）：列出、添加、移除"))
    provider_sub = provider.add_subparsers(dest="provider_action", required=True)
    provider_sub.add_parser("list", parents=[shared], help=_("列出添加过的 Provider 与授权状态"))
    p = provider_sub.add_parser("add", parents=[shared],
                                help=_("添加 Provider：在 uTerm 里确认主机，再到浏览器里批准这台设备"))
    p.add_argument("provider", metavar="address", help=_("Provider 的 https:// 地址，或 uterm://provider 链接"))
    p.add_argument("--no-wait", action="store_true", help=_("拿到核对码就返回，不等浏览器里批准"))
    p = provider_sub.add_parser("wait", parents=[shared], help=_("等正在进行的添加在浏览器里批准"))
    p.add_argument("--wait", type=float, help=_("最多等几秒，默认 60，封顶 600"))
    p = provider_sub.add_parser("remove", parents=[shared], help=_("撤销这台设备的授权并移除 Provider"))
    p.add_argument("provider", metavar="provider", help=_("Provider 的地址、名字或 id"))

    p = add("disconnect", _("松开命令行连接池对主机的持有"))
    p.add_argument("--host", "-H", help=_("不给就释放全部"))

    # --- mac ---
    add("macs", _("列出配对过的 Mac 与 Provider 列出的 Mac（访问它们的文件、跑命令，不需要 SSH）"))
    build_mac_parser(sub, shared)
    build_compute_dock_parser(sub, shared)

    return parser


def build_mac_parser(sub, shared):
    mac = sub.add_parser("mac", parents=[shared], help=_("配对过的 Mac：读写文件、搜代码、跑命令"))
    mac_sub = mac.add_subparsers(dest="mac_action", required=True)

    def mac_add(name, help_text):
        p = mac_sub.add_parser(name, parents=[shared], help=help_text)
        p.add_argument("--mac", "-M",
                       help=_("Mac 的名字或 id（见 utermctl macs）。不写 = 此刻正在用这个终端的那台设备"
                              "（只在被别的设备远程控制着的 uTerm 终端里有意义）"))
        return p

    def walk_flags(p):
        p.add_argument("--hidden", action="store_true", help=_("连隐藏文件一起"))
        p.add_argument("--no-ignore", action="store_true", help=_("不按 .gitignore 过滤"))

    p = mac_add("ls", _("列目录"))
    p.add_argument("path", nargs="?", default="~")

    p = mac_add("stat", _("看一个文件的类型、大小、权限与修改时间"))
    p.add_argument("path")

    p = mac_add("cat", _("打印一个文本文件（上限 1 MiB；更大的用 read 读一段或 get 下载）"))
    p.add_argument("path")
    p.add_argument("--max-bytes", type=int)

    p = mac_add("read", _("读文件的一段：按行（--lines / --head / --tail）或按字节（--offset / --length）"))
    p.add_argument("path")
    p.add_argument("--lines", dest="line_range", metavar="A:B", help=_("第 A 行到第 B 行（从 1 起，两端都含；B 可省）"))
    p.add_argument("--head", type=int, metavar="N", help=_("开头 N 行"))
    p.add_argument("--tail", type=int, metavar="N", help=_("最后 N 行"))
    p.add_argument("--offset", type=int, help=_("按字节读：起点"))
    p.add_argument("--length", type=int, help=_("按字节读：长度，封顶 1 MiB"))
    p.add_argument("--max-bytes", type=int, help=_("按行读时内容的字节上限，默认 256 KiB"))

    p = mac_add("grep", _("在目录里搜文件内容（正则；默认跳过 .gitignore 里的和二进制文件）"))
    p.add_argument("pattern")
    p.add_argument("path", nargs="?", default="~")
    p.add_argument("--ignore-case", "-i", action="store_true")
    p.add_argument("--fixed", "-F", action="store_true", help=_("按字面量搜，不当正则"))
    p.add_argument("--include", action="append", metavar="GLOB", help=_("只搜名字匹配的文件，可重复"))
    p.add_argument("--exclude", action="append", metavar="GLOB", help=_("跳过名字匹配的文件，可重复"))
    p.add_argument("--context", "-C", type=int, metavar="N", help=_("每处匹配前后各带 N 行"))
    p.add_argument("--limit", type=int, help=_("最多回多少处，默认 200，封顶 2000"))
    walk_flags(p)

    p = mac_add("find", _("按名字找文件 / 目录"))
    p.add_argument("path", nargs="?", default="~")
    p.add_argument("--name", metavar="GLOB", help=_("名字的通配符，如 '*.swift'"))
    p.add_argument("--type", choices=["f", "d"], help=_("只要文件（f）或只要目录（d）"))
    p.add_argument("--depth", type=int, help=_("最多往下几层"))
    p.add_argument("--newer", type=float, metavar="SECONDS", help=_("只要最近这么多秒内改过的"))
    p.add_argument("--hash", action="store_true", help=_("每个文件带 sha256"))
    p.add_argument("--exclude", action="append", metavar="GLOB")
    p.add_argument("--ignore-case", "-i", action="store_true")
    p.add_argument("--limit", type=int, help=_("最多回多少项，默认 500，封顶 5000"))
    walk_flags(p)

    p = mac_add("tree", _("目录树（文本）"))
    p.add_argument("path", nargs="?", default="~")
    p.add_argument("--depth", type=int, help=_("层数，默认 3"))
    p.add_argument("--limit", type=int, help=_("最多多少项，默认 400"))
    walk_flags(p)

    p = mac_add("hash", _("算一个文件的 sha256"))
    p.add_argument("path")
    p = mac_add("du", _("一个目录占多少空间"))
    p.add_argument("path", nargs="?", default="~")
    p = mac_add("df", _("所在磁盘的可用空间"))
    p.add_argument("path", nargs="?", default="~")

    p = mac_add("get", _("下载一个文件（-r 下载整个目录）"))
    p.add_argument("path")
    p.add_argument("local", help=_("本地落盘路径"))
    p.add_argument("--recursive", "-r", action="store_true", help=_("下载整个目录"))
    transfer_options(p, _("覆盖已存在的本地文件"))

    p = mac_add("put", _("上传一个本地文件（-r 上传整个目录）"))
    p.add_argument("local", help=_("本地文件路径"))
    p.add_argument("path", help=_("那台 Mac 上的目标路径"))
    p.add_argument("--recursive", "-r", action="store_true", help=_("上传整个目录"))
    transfer_options(p, _("覆盖已存在的远端文件"))

    p = mac_add("sync", _("把一个目录同步过去 / 同步回来：只传大小或修改时间不一样的文件"))
    p.add_argument("direction", choices=["up", "down"], help=_("up：本地 → 那台 Mac；down：反过来"))
    p.add_argument("local", help=_("本地目录"))
    p.add_argument("path", help=_("那台 Mac 上的目录"))
    p.add_argument("--delete", action="store_true", help=_("目标里多出来的文件删掉（up 时移进那台 Mac 的废纸篓）"))
    p.add_argument("--checksum", action="store_true", help=_("大小相同、时间不同的文件先比 sha256，一样就不传"))
    p.add_argument("--dry-run", action="store_true", help=_("只列要做什么，不动文件"))
    p.add_argument("--exclude", action="append", metavar="GLOB", help=_("跳过名字匹配的文件或目录，可重复"))
    p.add_argument("--parallel", type=int, default=DEFAULT_PARALLEL)
    p.add_argument("--quiet", action="store_true")

    p = mac_add("mkdir", _("建目录"))
    p.add_argument("path")
    p.add_argument("--parents", "-p", action="store_true", help=_("连上级目录一起建；已存在不算错"))

    p = mac_add("rm", _("删文件（-r 删整个目录；想留后路用 trash）"))
    p.add_argument("path")
    p.add_argument("--recursive", "-r", action="store_true")

    mac_add("rmdir", _("删空目录")).add_argument("path")
    mac_add("trash", _("移到废纸篓（能从废纸篓放回）")).add_argument("path")

    for name, help_text in (("mv", _("改名 / 移动")), ("cp", _("复制（目录整个复制）"))):
        p = mac_add(name, help_text)
        p.add_argument("path")
        p.add_argument("new_path", metavar="new-path")
        p.add_argument("--force", action="store_true", help=_("目标已存在时覆盖"))

    p = mac_add("chmod", _("改权限"))
    p.add_argument("path")
    p.add_argument("mode", help=_("八进制，如 644"))
    p.add_argument("--recursive", "-R", action="store_true")

    p = mac_add("ln", _("建符号链接"))
    p.add_argument("target", help=_("链接指向哪里"))
    p.add_argument("path", help=_("链接放在哪里"))
    p.add_argument("--force", action="store_true", help=_("已存在时替换"))
    mac_add("readlink", _("看符号链接指向哪里")).add_argument("path")

    p = mac_add("touch", _("建空文件 / 更新修改时间"))
    p.add_argument("path")

    p = mac_add("write", _("写一个文本文件（内容来自 --text、--file 或标准输入）；默认只肯新建"))
    p.add_argument("path")
    p.add_argument("--text", help=_("要写的内容"))
    p.add_argument("--file", dest="source", help=_("从这个本地文件读内容"))
    p.add_argument("--force", action="store_true", help=_("覆盖已存在的文件"))
    p.add_argument("--if-match", metavar="SHA256", help=_("只有文件现在的 sha256 是这个才写（防止盖掉别人的改动）"))
    p.add_argument("--mode", help=_("新文件的权限，八进制"))

    p = mac_add("edit", _("把文件里的一段文字换成另一段（要换的文字必须只出现一次，除非 --all）"))
    p.add_argument("path")
    p.add_argument("--old", required=True, help=_("原文，一字不差"))
    p.add_argument("--new", required=True, help=_("换成什么"))
    p.add_argument("--all", action="store_true", help=_("出现几次换几次"))
    p.add_argument("--if-match", metavar="SHA256")

    p = mac_add("patch", _("打一个 unified diff（来自 --file 或标准输入）"))
    p.add_argument("path", nargs="?", default="~", help=_("在哪个目录下打，默认主目录"))
    p.add_argument("--file", dest="source", help=_("本地的 diff 文件"))
    p.add_argument("--strip", "-p", type=int, help=_("去掉路径前几段，同 patch -p，默认 1"))
    p.add_argument("--dry-run", action="store_true", help=_("只检查能不能打上"))

    p = mac_add("xattr", _("扩展属性：list / get / set / remove"))
    p.add_argument("path")
    p.add_argument("attribute_action", nargs="?", default="list", choices=["list", "get", "set", "remove"])
    p.add_argument("attribute", nargs="?")
    p.add_argument("value", nargs="?")

    mac_add("shares", _("那台设备给这台 Mac 开放了哪些目录（整台 Mac，还是几个共享文件夹）"))

    p = mac_add("wait-change", _("等一个文件或目录有变化"))
    p.add_argument("path")
    p.add_argument("--wait", type=float, help=_("最多等几秒，默认 30，封顶 600"))

    p = mac_add("run", _("在那台 Mac 上跑一条命令（登录 shell，没有 stdin）"))
    p.add_argument("--cwd", help=_("在哪个目录下跑，默认主目录"))
    p.add_argument("--command", "-c", help=_("整串 shell 命令（与 -- 之后的 argv 二选一）"))
    p.add_argument("--timeout", type=int, help=_("静默超时（秒），默认 60，封顶 1800"))
    p.add_argument("--max-duration", type=int, help=_("总时长上限（秒），默认 3600，封顶 21600"))
    p.add_argument("--max-lines", type=int, help=_("输出行数上限，默认 200"))
    p.add_argument("--max-bytes", type=int, help=_("输出字节上限，默认 16000，封顶 1 MiB"))
    p.add_argument("argv", nargs="*", help=_("-- 之后的命令与参数"))

    build_mac_screen_parser(mac_add)


def build_mac_screen_parser(mac_add):
    """屏幕（computer use）：截图、看窗口、点按、打字。每次会话第一次用时，坐在这台 Mac 前的人要在 uTerm 里点「允许」。"""

    def screen_add(name, help_text, act=True, shots=True):
        p = mac_add(name, help_text)
        p.add_argument("--window", type=int, metavar="ID",
                       help=_("只操作这个窗口（`mac windows` 列出的 id）；不写是整块显示器"))
        p.add_argument("--display", type=int, metavar="ID", help=_("哪块显示器；不写是主显示器"))
        p.add_argument("--agent", help=_("授权面板上显示的程序自称（只作参考）；缺省取环境变量 UTERM_AGENT_NAME"))
        if act:
            p.add_argument("--norm", action="store_true", help=_("坐标是 0 到 1 的比例，不是截图像素"))
            p.add_argument("--shot", action="store_true", help=_("做完顺带截一张图"))
            p.add_argument("--settle", type=int, metavar="MS", help=_("做完等多久再回（毫秒），默认 250"))
        if shots:
            p.add_argument("--out", metavar="FILE", help=_("截图写到这里；缺省写进临时目录的 uterm-screens/"))
            p.add_argument("--jpeg", action="store_true", help=_("截图用 JPEG（默认 PNG，太大时自动换 JPEG）"))
            p.add_argument("--max", type=int, metavar="PX", help=_("截图长边的像素上限，默认 1456"))
            p.add_argument("--no-cursor", action="store_true", help=_("截图里不画鼠标指针"))
            p.add_argument("--base64", action="store_true", help=_("不写文件，把图片原文（base64）放进 JSON"))
        return p

    def point(p):
        p.add_argument("x", type=float, help=_("横坐标（最近一次截图的像素）"))
        p.add_argument("y", type=float, help=_("纵坐标（最近一次截图的像素）"))

    def button(p):
        group = p.add_mutually_exclusive_group()
        group.add_argument("--right", action="store_const", dest="button", const="right", help=_("用右键"))
        group.add_argument("--middle", action="store_const", dest="button", const="middle", help=_("用中键"))

    def modifiers(p):
        p.add_argument("--mods", metavar="KEYS", help=_("同时按住的修饰键，逗号分隔：cmd,shift,option,control,fn"))

    p = screen_add("screen", _("截一张图（第一次用要在 uTerm 里点「允许」）"), act=False)
    p.add_argument("--region", metavar="X,Y,W,H",
                   help=_("只截这一块放大看（最近一次整屏截图的像素）；坐标基准不变"))
    p.add_argument("--norm", action="store_true", help=_("--region 用 0 到 1 的比例"))
    screen_add("windows", _("列出那台 Mac 上的窗口（id、App、标题、大小）"), act=False, shots=False)
    screen_add("cursor", _("鼠标指针在哪"), act=False, shots=False)

    p = screen_add("click", _("点一下"))
    point(p)
    button(p)
    clicks = p.add_mutually_exclusive_group()
    clicks.add_argument("--double", action="store_const", dest="count", const=2, help=_("双击"))
    clicks.add_argument("--triple", action="store_const", dest="count", const=3, help=_("三击"))
    modifiers(p)

    p = screen_add("move", _("把鼠标挪过去"))
    point(p)
    for name, help_text in (("down", _("按下鼠标键（不松开）")), ("up", _("松开鼠标键"))):
        p = screen_add(name, help_text)
        point(p)
        button(p)

    p = screen_add("drag", _("按住拖过一串点：X1 Y1 X2 Y2 [X3 Y3 …]"))
    p.add_argument("points", nargs="+", type=float, metavar="X Y")
    p.add_argument("--duration", type=int, metavar="MS", help=_("拖多久（毫秒），默认 300"))
    button(p)
    modifiers(p)

    p = screen_add("scroll", _("在某处滚动"))
    point(p)
    direction = p.add_mutually_exclusive_group(required=True)
    for name in ("up", "down", "left", "right"):
        direction.add_argument("--" + name, action="store_const", dest="direction", const=name)
    p.add_argument("amount", nargs="?", type=float, default=3, help=_("滚几格，默认 3"))
    p.add_argument("--pixels", action="store_true", help=_("按点滚，不按格"))
    modifiers(p)

    p = screen_add("key", _("按键或组合键：return、cmd+shift+t、ctrl+c"))
    p.add_argument("combo")
    p.add_argument("--repeat", type=int, metavar="N", help=_("连按几次"))
    p.add_argument("--hold", type=int, metavar="MS", help=_("按住多久（毫秒）"))

    p = screen_add("type", _("输入一段文字（来自参数或 --stdin）"))
    p.add_argument("text", nargs="?")
    p.add_argument("--stdin", action="store_true", help=_("从标准输入读要输入的文字"))

    p = screen_add("focus", _("把一个窗口切到最前面"))
    p.add_argument("window_id", type=int, metavar="WINDOW_ID")

    p = screen_add("wait", _("等一会儿（毫秒），可以顺带截图"))
    p.add_argument("millis", type=int, metavar="MS")

    mac_add("release", _("放掉到那台 Mac 的连接，并结束程序操作屏幕的授权"))


def transfer_options(p, force_help):
    """`sftp get` / `sftp put` 共用的传输选项。

    `--force`（整份重来、覆盖目标）与 `--resume`（补没传完的区间）是互相矛盾的两件事，
    放进同一个互斥组：一起给就是 argparse 报错、退出码 2。
    """
    exclusive = p.add_mutually_exclusive_group()
    exclusive.add_argument("--force", action="store_true", help=force_help)
    exclusive.add_argument("--resume", action="store_true",
                           help=_("断点续传：按续传状态文件补没传完的区间（与 --force 互斥）"))
    p.add_argument("--parallel", type=int, default=DEFAULT_PARALLEL,
                   help=_("uTerm 用几条 SFTP 通道并行传，1–{max}，默认 {default}").format(
                       max=MAX_PARALLEL, default=DEFAULT_PARALLEL))
    p.add_argument("--no-verify", dest="verify", action="store_false", default=True,
                   help=_("传完不比对 sha256（默认对 8 MiB 以上的文件校验）"))
    p.add_argument("--quiet", action="store_true",
                   help=_("不刷进度行（结束仍打一行汇总到 stderr）"))
    return p


def parse_endpoint(text, flag, need_host):
    """`PORT` / `HOST:PORT` / `[IPv6]:PORT` → (host 或 None, port)。"""
    text = (text or "").strip()
    host = None
    port_text = text
    if text.startswith("["):
        close = text.find("]")
        if close < 0 or text[close + 1:close + 2] != ":":
            fail(_("{flag} 写成 [IPv6]:PORT：{text}").format(flag=flag, text=text))
        host, port_text = text[1:close], text[close + 2:]
    elif ":" in text:
        if text.count(":") > 1:
            fail(_("{flag} 里的 IPv6 地址要加方括号，如 [::1]:8080：{text}").format(flag=flag, text=text))
        host, port_text = text.rsplit(":", 1)
    if not port_text.isdigit() or not 1 <= int(port_text) <= 65535:
        fail(_("{flag} 的端口需在 1–65535 之间：{text}").format(flag=flag, text=text))
    if need_host and not host:
        fail(_("{flag} 要写成 HOST:PORT：{text}").format(flag=flag, text=text))
    return host or None, int(port_text)


def forward_spec(args):
    listen_host, listen_port = parse_endpoint(args.listen, "--listen", need_host=False)
    spec = {"kind": args.kind, "listenPort": listen_port}
    if listen_host:
        spec["listenHost"] = listen_host
    if args.kind == "dynamic":
        if args.dest:
            fail(_("dynamic（SOCKS5）规则没有固定目标，不要给 --dest"))
        return spec
    if not args.dest:
        fail(_("{kind} 规则需要 --dest HOST:PORT").format(kind=args.kind))
    dest_host, dest_port = parse_endpoint(args.dest, "--dest", need_host=True)
    spec["destHost"] = dest_host
    spec["destPort"] = dest_port
    return spec


def host_spec(args):
    spec = {"name": args.name, "address": args.address, "username": args.user}
    if args.port is not None:
        spec["port"] = args.port
    for field, key in (("auth", "auth"), ("key", "key"), ("group", "group"), ("jump_host", "jumpHost")):
        value = getattr(args, field, None)
        if value:
            spec[key] = value
    if args.sftp_only:
        spec["sftpOnly"] = True
    return spec


def resolved_action(args):
    """把 `sftp ls` / `forward list` / `terminal read` / `workspace sync` 拼成协议里的 kebab action。"""
    for group in ("hosts", "sftp", "forward", "terminal", "relay", "provider", "mac", "workspace"):
        leaf = getattr(args, group + "_action", None)
        if args.action == group and leaf:
            return "%s-%s" % (group, leaf)
    return args.action


def command_string(args, optional=False):
    inline = getattr(args, "command", None)
    argv = list(getattr(args, "argv", []))
    # `--` 是命令的一部分，**不能过滤**：`run -H h -- grep -- --include f` 里那个
    # `--` 是 grep 的参数分隔符，滤掉就变成了另一条命令。
    # 实测 argparse（本机 3.9.6 / 3.10.21 / 3.13.15 / 3.14.7，含子解析器）只吃掉
    # 分隔用的**第一个** `--`，不会留在 argv 里；下面这行只是防御：万一某个版本把它
    # 留下，也只去掉开头那一个。
    if argv[:1] == ["--"]:
        argv = argv[1:]
    if inline and argv:
        fail(_("-c 与 -- 之后的命令只能给一个"))
    if inline:
        return inline
    if argv:
        return shlex.join(argv)
    if optional:
        return None
    fail(_("缺少命令：用 -c \"…\" 或在 -- 之后写命令"))


def make_request(args):
    action = resolved_action(args)
    request = {"id": str(uuid.uuid4()), "action": action}

    # `macs` 也带上「我在哪个终端里」：列表里才标得出此刻正在用这个终端的那台设备。
    if action == "macs" and os.environ.get(ENV_SESSION):
        request["mac"] = {"session": os.environ[ENV_SESSION]}

    host = getattr(args, "host", None)
    if isinstance(host, list):
        request["hosts"] = host
    elif host:
        request["host"] = host

    if action in ("run", "run-many"):
        request["command"] = command_string(args)
    if action == "terminal-open":
        command = command_string(args, optional=True)
        if command is not None:
            request["command"] = command
    if action == "forward-add":
        request["name"] = args.name
        request["forward"] = forward_spec(args)
    if action == "hosts-add":
        request["profile"] = host_spec(args)
    if action == "quick-run":
        # 协议里 `name` 是按名字指定的显式入口，`command` 也接受「快捷命令的名字 / id」。
        # 两个都填，服务端读哪个都对。
        request["name"] = args.name
        request["command"] = args.name

    for field, key in (
        ("timeout", "timeoutSeconds"),
        ("max_duration", "maxDurationSeconds"),
        ("max_lines", "maxLines"),
        ("max_bytes", "maxBytes"),
        ("lines", "lines"),
        ("path", "path"),
        ("new_path", "newPath"),
        ("mode", "mode"),
        ("rule", "rule"),
        ("terminal", "terminal"),
        ("text", "text"),
        ("fingerprint", "fingerprint"),
        ("wait", "waitSeconds"),
        ("provider", "provider"),
    ):
        value = getattr(args, field, None)
        if value is not None and value != "":
            request[key] = value

    if getattr(args, "enter", False):
        request["enter"] = True
    if action in ("run", "run-many", "quick-run") and getattr(args, "sudo", False):
        request["sudo"] = True
    if action == "relay-import" and getattr(args, "replace", False):
        request["force"] = True
    if action == "relay-install-command":
        argv = list(getattr(args, "argv", []) or [])
        if argv[:1] == ["--"]:
            argv = argv[1:]
        if argv:
            request["args"] = argv
        if getattr(args, "interactive", False):
            request["mode"] = "interactive"

    return request
